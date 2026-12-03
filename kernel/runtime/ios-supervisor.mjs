import net from 'node:net'
import { Worker } from 'node:worker_threads'
import { FrameDecoder, encodeFrame } from './ipc-protocol.mjs'

const args = process.argv.slice(2)
const option = (name) => args.find((arg) => arg.startsWith('--' + name + '='))?.split('=').slice(1).join('=')
const workspace = option('workspace')
const fd = Number(option('ipc-fd'))
if (!workspace || !Number.isInteger(fd) || fd < 0) throw new Error('Invalid supervisor arguments')
process.chdir(workspace)
const socket = new net.Socket({ fd, readable: true, writable: true })
const decoder = new FrameDecoder()
const pending = new Map()
const maxPendingHostRequests = 64
const controlRequests = new Set(['chat.abort', 'chat.retry', 'approval.respond', 'user-question.respond', 'agent.suspend'])
const activeTurns = new Map()
let recoveringRevision = false
let unexpectedCrashCount = 0
let worker
let ready = false
let closed = false
let safeMode = args.includes('--safe-mode')
let restart
let stopTimer
let startupTimer
let stableReadyTimer
const stableReadyWindowMs = 60_000

function send(message) {
  if (!closed) socket.write(encodeFrame(message))
}

function fail(id, message, code = -32000) {
  send({ jsonrpc: '2.0', id, error: { code, message } })
}

function stopWorker() {
  worker.postMessage({ stop: true })
  const stopping = worker
  stopTimer = setTimeout(() => { void stopping.terminate() }, 7_000).unref()
}

const parsedWorkerHeapMB = Number(option('worker-heap-mb'))
const workerHeapMB = Number.isFinite(parsedWorkerHeapMB) && parsedWorkerHeapMB >= 256 && parsedWorkerHeapMB <= 1536
  ? Math.floor(parsedWorkerHeapMB)
  : 512

let lastBootError = ''

function launch() {
  const threadDecoder = new FrameDecoder()
  let bootError
  let failureKind = "worker_exit"
  const thread = new Worker(new URL('./dsh-ios-entry.mjs', import.meta.url), {
    argv: args,
    workerData: { supervised: true, safeMode, recoveringRevision, lastBootError: safeMode ? lastBootError : '' },
    trackUnmanagedFds: false,
    resourceLimits: {
      maxOldGenerationSizeMb: workerHeapMB,
      maxYoungGenerationSizeMb: 128,
    },
  })
  worker = thread
  startupTimer = setTimeout(() => {
    bootError = 'DSH 启动超时（>75s），已自动切入安全恢复模式'
    failureKind = 'startup_timeout'
    void thread.terminate()
  }, 75_000).unref()
  thread.on('message', ({ data }) => {
    if (!data || thread !== worker || closed) return
    for (const message of threadDecoder.push(data)) {
      if (message.method === 'runtime.failed') {
        bootError = message.params?.message
        continue
      }
      if (message.method === 'runtime.ready') {
        clearTimeout(startupTimer)
        ready = true
        clearTimeout(stableReadyTimer)
        stableReadyTimer = setTimeout(() => {
          if (thread === worker && ready) unexpectedCrashCount = 0
        }, stableReadyWindowMs).unref()
        const reportedBootError = (safeMode || recoveringRevision) ? lastBootError : ''
        if (!safeMode && !recoveringRevision) lastBootError = ''
        send(message)
        if (restart !== undefined) {
          send({ jsonrpc: '2.0', id: restart, result: { restarted: true, safeMode, rolledBack: recoveringRevision, bootError: reportedBootError } })
          restart = undefined
        }
        recoveringRevision = false
        continue
      } else if (!message.method) {
        const request = pending.get(message.id)
        if (request?.method === 'chat.send' && message.error && request.turnId) {
          const key = request.turnId
          if (activeTurns.get(key)?.requestId === message.id) activeTurns.delete(key)
        }
        pending.delete(message.id)
      }
      if (message.method === 'chat.done' && message.params?.turnId) {
        const key = String(message.params.turnId)
        if (activeTurns.get(key)?.sessionId === message.params.sessionId) activeTurns.delete(key)
      }
      send(message)
    }
  })
  thread.on('error', (error) => {
    bootError = error.message
    failureKind = error.code === 'ERR_WORKER_OUT_OF_MEMORY' ? 'worker_out_of_memory' : 'worker_error'
  })
  thread.on('exit', (exitCode) => {
    clearTimeout(startupTimer)
    clearTimeout(stopTimer)
    clearTimeout(stableReadyTimer)
    if (closed) return
    if (bootError) lastBootError = String(bootError)
    const wasReady = ready
    ready = false
    if (wasReady && restart === undefined) {
      send({ jsonrpc: '2.0', method: 'runtime.recovering',
        params: { kind: failureKind, exitCode, interruptedTurns: activeTurns.size } })
    }
    // Settle active turns first. A lost response is not evidence of non-delivery.
    for (const { sessionId, turnId } of activeTurns.values()) {
      send({ jsonrpc: '2.0', method: 'chat.done', params: {
        sessionId, turnId, status: 'error', error: 'DSH 引擎已停止，原回合不会自动重发。',
        interruptedByRuntime: true,
      } })
    }
    activeTurns.clear()
    for (const id of pending.keys()) fail(id, 'DSH engine stopped before completing the request', -32070)
    pending.clear()
    if (wasReady && restart !== undefined) {
      safeMode = false
      lastBootError = ''
      launch()
    } else if (wasReady && restart === undefined && unexpectedCrashCount < 2) {
      unexpectedCrashCount += 1
      setTimeout(() => { if (!closed) launch() }, 750).unref()
    } else if (restart !== undefined && !recoveringRevision && !safeMode) {
      recoveringRevision = true
      launch()
    } else if (!safeMode) {
      recoveringRevision = false
      safeMode = true
      setTimeout(() => { if (!closed) launch() }, 750).unref()
    } else {
      recoveringRevision = false
      if (restart !== undefined) fail(restart, 'DSH recovery failed')
      send({ jsonrpc: '2.0', method: 'runtime.failed', params: { message: bootError ?? 'DSH recovery failed' } })
    }
  })
}

socket.on('data', (buffer) => {
  let messages
  try { messages = decoder.push(buffer) } catch { socket.destroy(); return }
  for (const message of messages) {
    if (message.method === 'runtime.restart') {
      if (!ready || restart !== undefined || pending.size || activeTurns.size > 0) fail(message.id, 'DSH is busy')
      else {
        restart = message.id
        stopWorker()
      }
    } else if (ready && restart === undefined) {
      if (message.method && message.id !== undefined) {
        const limit = maxPendingHostRequests + (controlRequests.has(message.method) ? 8 : 0)
        if (pending.size >= limit) {
          fail(message.id, 'DSH has too many outstanding requests', -32072)
          continue
        }
        pending.set(message.id, {
          method: message.method, turnId: String(message.params?.turnId ?? ''),
        })
      }
      if (message.method === 'chat.send' && message.params?.turnId) {
        const { sessionId, turnId } = message.params
        if (!activeTurns.has(String(turnId))) {
          activeTurns.set(String(turnId), { sessionId, turnId, requestId: message.id })
        }
      }
      worker.postMessage({ data: encodeFrame(message) })
    } else if (message.method && message.id !== undefined) {
      fail(message.id, 'DSH is starting', -32071)
    }
  }
})
socket.on('error', () => socket.destroy())
socket.on('close', () => {
  closed = true
  if (worker && worker.threadId !== -1) stopWorker()
})
launch()
