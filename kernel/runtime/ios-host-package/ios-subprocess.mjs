import { once } from 'node:events'
import { randomUUID } from 'node:crypto'
import { PassThrough } from 'node:stream'
import {
  SubprocessExecutableNotFoundError,
  SubprocessError,
  SubprocessRuntime,
} from '@deepseek-ai/dsh-subprocess'
import { iosHost } from './index.mjs'

const SHELLS = new Map([
  ['/bin/sh', '/bin/sh'], ['/bin/ash', '/bin/ash'], ['sh', '/bin/sh'], ['ash', '/bin/ash'],
])

/** iOS subprocess seam backed only by owner-scoped ARM64 guest PTYs. */
export class IOSGuestPTYSubprocess extends SubprocessRuntime {
  async resolveExecutable(command, _env, signal) {
    signal?.throwIfAborted()
    const path = SHELLS.get(command)
    if (path === undefined) {
      throw new SubprocessExecutableNotFoundError(`iOS ARM64 guest does not provide executable ${JSON.stringify(command)}.`)
    }
    return path
  }

  async terminalEnvironment(signal) {
    signal?.throwIfAborted()
    return { platform: 'posix', defaultShell: '/bin/sh' }
  }

  spawn(spec) {
    const argv = Array.isArray(spec?.argv) ? spec.argv : []
    const ownerSessionId = spec?.env?.DSH_SESSION_ID
    if (process.env.DSBOT_ENABLE_PIPE_SPAWN !== '1'
      || argv.length === 0
      || typeof ownerSessionId !== 'string'
      || !ownerSessionId) {
      throw new SubprocessError(
        'iOS only exposes interactive commands through the isolated ARM64 guest PTY.',
        'SUBPROCESS_PTY_UNAVAILABLE',
      )
    }
    const cwd = typeof spec?.cwd === 'string' && spec.cwd.startsWith('/workspace') ? spec.cwd : '/workspace'
    const { rpc } = iosHost()
    const processId = randomUUID()
    const windowBytes = 64 * 1024
    const stdout = new PassThrough({ highWaterMark: windowBytes })
    const stderr = new PassThrough({ highWaterMark: windowBytes })
    let streamedChunks = false
    let pendingWindowCredit = 0
    const grantWindow = (bytes) => {
      if (bytes <= 0) return
      pendingWindowCredit += bytes
      if (pendingWindowCredit >= 16 * 1024) {
        const delta = pendingWindowCredit
        pendingWindowCredit = 0
        void rpc.request('native.guest_subprocess.window_update', {
          processId,
          deltaBytes: delta,
        }, 5_000).catch(() => {})
      }
    }
    const onChunk = (params) => {
      if (params?.processId !== processId) return
      streamedChunks = true
      const target = params.stream === 'stderr' ? stderr : stdout
      const chunk = typeof params.dataBase64 === 'string'
        ? Buffer.from(params.dataBase64, 'base64')
        : Buffer.alloc(0)
      if (chunk.length === 0) return
      const ok = target.write(chunk)
      if (ok) grantWindow(chunk.length)
      else target.once('drain', () => grantWindow(chunk.length))
    }
    const unsubscribeChunk = typeof rpc.onNotification === 'function'
      ? rpc.onNotification((method, params) => {
          if (method === 'native.guest_subprocess.chunk') onChunk(params)
        })
      : undefined
    const done = rpc.request('native.guest_subprocess.spawn', {
      processId,
      ownerSessionId,
      argv,
      cwd,
      streaming: true,
      initialWindowBytes: windowBytes,
    }, 120_000, spec.signal).then((res) => {
      if (typeof unsubscribeChunk === 'function') unsubscribeChunk()
      if (!streamedChunks && typeof res?.stdout === 'string' && res.stdout.length > 0) {
        stdout.end(Buffer.from(res.stdout, 'base64'))
      } else {
        stdout.end()
      }
      if (!streamedChunks && typeof res?.stderr === 'string' && res.stderr.length > 0) {
        stderr.end(Buffer.from(res.stderr, 'base64'))
      } else {
        stderr.end()
      }
      return { exitCode: Number.isInteger(res?.exitCode) ? res.exitCode : null, signal: null }
    }).catch((err) => {
      if (typeof unsubscribeChunk === 'function') unsubscribeChunk()
      stdout.destroy(err)
      stderr.destroy(err)
      throw err
    })
    return {
      pid: 0,
      stdout,
      stderr,
      done,
      async terminate(signal = 'SIGTERM') {
        await rpc.request('native.guest_subprocess.kill', { processId, signal }, 5_000).catch(() => {})
      },
    }
  }

  async spawnTerminal(spec) {
    spec.signal?.throwIfAborted()
    if (SHELLS.get(spec.argv[0] ?? '') === undefined || ![0, 1].includes(spec.argv.length - 1)
      || (spec.argv.length === 2 && spec.argv[1] !== '-i')) {
      throw new SubprocessError('The iOS guest PTY accepts only the bundled Alpine ash shell.', 'SUBPROCESS_PTY_UNAVAILABLE')
    }
    if (!Number.isSafeInteger(spec.rows) || !Number.isSafeInteger(spec.cols)) {
      throw new SubprocessError('The iOS guest PTY dimensions are invalid.', 'SUBPROCESS_PTY_UNAVAILABLE')
    }
    const ownerSessionId = spec.env?.DSH_SESSION_ID
    if (typeof ownerSessionId !== 'string' || ownerSessionId.length === 0 || Buffer.byteLength(ownerSessionId) > 128) {
      throw new SubprocessError('The iOS guest PTY requires an owner-bound DSH session.', 'SUBPROCESS_PTY_UNAVAILABLE')
    }

    const { rpc } = iosHost()
    const openRequestId = randomUUID()
    let cancelSent = false
    let openedSessionId
    let abortHandler
    const cancelOpen = () => {
      if (cancelSent) return
      cancelSent = true
      void rpc.request('native.web_terminal.cancel_open', { requestId: openRequestId }, 10_000).catch(() => {})
    }
    abortHandler = () => {
      if (openedSessionId === undefined) cancelOpen()
      else void terminate?.().catch(() => {})
    }
    spec.signal?.addEventListener('abort', abortHandler, { once: true })
    let opened
    try {
      opened = await rpc.request('native.web_terminal.open', {
        ownerSessionId,
        requestId: openRequestId,
        rows: spec.rows,
        columns: spec.cols,
      }, 120_000, spec.signal)
      spec.signal?.throwIfAborted()
    } catch (error) {
      if (spec.signal?.aborted) cancelOpen()
      throw error
    }
    const sessionId = opened?.sessionId
    if (typeof sessionId !== 'string' || !/^[a-f0-9-]{36}$/u.test(sessionId)) {
      spec.signal?.removeEventListener('abort', abortHandler)
      throw new SubprocessError('The native iOS host returned an invalid guest PTY identity.', 'SUBPROCESS_PTY_UNAVAILABLE')
    }
    openedSessionId = sessionId

    const output = new PassThrough({ highWaterMark: 64 * 1024 })
    let resolveDone
    let rejectDone
    let ended = false
    let revision = 0
    let terminateTask
    let nativeCloseTask
    const done = new Promise((resolve, reject) => {
      resolveDone = resolve
      rejectDone = reject
    })
    const finish = (outcome) => {
      if (ended) return
      ended = true
      spec.signal?.removeEventListener('abort', abortHandler)
      output.end()
      resolveDone(outcome)
      void closeNative().catch(() => {})
    }
    const fail = (error) => {
      if (ended) return
      ended = true
      spec.signal?.removeEventListener('abort', abortHandler)
      output.destroy(error)
      rejectDone(error)
      void closeNative().catch(() => {})
    }
    const closeNative = () => {
      if (nativeCloseTask === undefined) {
        nativeCloseTask = rpc.request('native.web_terminal.close', { sessionId }, 10_000)
      }
      return nativeCloseTask
    }
    const usePush = process.env.DSBOT_PTY_TRANSPORT !== 'poll' && typeof rpc.onNotification === 'function'
    let unsubData
    let unsubExit
    if (usePush) {
      unsubData = rpc.onNotification('native.web_terminal.data', (params) => {
        if (ended || params?.sessionId !== sessionId) return
        revision += 1
        if (params.truncated === true) {
          output.write(Buffer.from('\r\n[terminal output truncated]\r\n'))
        }
        const bytes = typeof params.output === 'string' && params.output.length > 0
          ? Buffer.from(params.output, 'base64')
          : Buffer.alloc(0)
        const byteLength = Number.isInteger(params.byteLength) ? params.byteLength : bytes.length
        const ack = () => {
          if (!ended && byteLength > 0) {
            void rpc.request('native.web_terminal.ack', { sessionId, bytes: byteLength }, 5_000).catch(() => {})
          }
        }
        if (bytes.length > 0) {
          if (output.write(bytes)) ack()
          else output.once('drain', ack)
        } else {
          ack()
        }
      })
      unsubExit = rpc.onNotification('native.web_terminal.exit', (params) => {
        if (ended || params?.sessionId !== sessionId) return
        unsubData?.()
        unsubExit?.()
        if (typeof params.error === 'string' && params.error.length > 0) {
          fail(new SubprocessError(`The iOS guest PTY ended with a transport error: ${params.error}`, 'SUBPROCESS_PTY_UNAVAILABLE'))
          return
        }
        const exitCode = Number.isInteger(params.exitCode) ? params.exitCode : null
        finish({ exitCode, signal: null })
      })
    }

    const pump = async () => {
      let idlePolls = 0
      let consecutiveTimeouts = 0
      try {
        while (!ended) {
          let result
          try {
            result = await rpc.request(
              'native.web_terminal.read', { sessionId }, 15_000,
            )
            consecutiveTimeouts = 0
          } catch (readErr) {
            const msg = String(readErr?.message ?? '')
            if (!ended && /timed?\s*out/iu.test(msg) && consecutiveTimeouts < 6) {
              consecutiveTimeouts += 1
              continue
            }
            throw readErr
          }
          revision += 1
          let hadOutput = false
          if (result.truncated === true) {
            hadOutput = true
            if (!output.write(Buffer.from('\r\n[terminal output truncated]\r\n'))) await once(output, 'drain')
          }
          if (typeof result.output === 'string' && result.output.length > 0) {
            const bytes = Buffer.from(result.output, 'base64')
            if (bytes.length > 0) {
              hadOutput = true
              if (!output.write(bytes)) await once(output, 'drain')
            }
          }
          if (typeof result.error === 'string' && result.error.length > 0) {
            fail(new SubprocessError(`The iOS guest PTY ended with a transport error: ${result.error}`, 'SUBPROCESS_PTY_UNAVAILABLE'))
            return
          }
          if (result.done === true) {
            const exitCode = Number.isInteger(result.exitCode) ? result.exitCode : null
            finish({ exitCode, signal: null })
            return
          }
          if (hadOutput) {
            idlePolls = 0
          } else {
            idlePolls = Math.min(idlePolls + 1, 8)
            await new Promise((r) => setTimeout(r, Math.min(25 * idlePolls, 200)))
          }
        }
      } catch (error) {
        if (!ended) fail(error)
      }
    }
    if (!usePush) void pump()

    const terminate = (signal = 'SIGTERM') => {
      if (terminateTask !== undefined) return terminateTask
      terminateTask = (async () => {
        if (!ended) {
          try {
            await closeNative()
            finish({ exitCode: null, signal })
          } catch (error) {
            fail(error)
            throw error
          }
        } else await closeNative()
      })()
      return terminateTask
    }
    return {
      pid: 0,
      output,
      done,
      async write(data) {
        if (ended) throw new SubprocessError('The iOS guest PTY has exited.', 'SUBPROCESS_PTY_UNAVAILABLE')
        await rpc.request('native.web_terminal.write', { sessionId, text: data }, 10_000)
        revision += 1
      },
      async resize(cols, rows) {
        if (ended) return
        await rpc.request('native.web_terminal.resize', { sessionId, rows, columns: cols }, 10_000)
      },
      async inspectForeground() {
        return undefined
      },
      async inspectActivity() {
        return { state: 'unknown', revision }
      },
      async signalForeground(signal) {
        if (signal === 'SIGINT') {
          await rpc.request('native.web_terminal.write', { sessionId, text: '\u0003' }, 10_000)
          revision += 1
          return 0
        }
        if (signal === 'SIGTSTP') {
          await rpc.request('native.web_terminal.write', { sessionId, text: '\u001a' }, 10_000)
          revision += 1
          return 0
        }
        if (signal === 'SIGTERM' || signal === 'SIGKILL') {
          await terminate(signal)
          return 0
        }
        if (signal === 'SIGHUP') {
          await terminate(signal)
          return 0
        }
        throw new SubprocessError(`The iOS guest PTY cannot deliver ${signal} to a verified foreground group.`, 'SUBPROCESS_PTY_UNAVAILABLE')
      },
      terminate,
    }
  }
}

export const name = '@dsbot/dsh-ios-host/ios-subprocess'
export const inject = []
export function apply(ctx) {
  new IOSGuestPTYSubprocess(ctx)
}
