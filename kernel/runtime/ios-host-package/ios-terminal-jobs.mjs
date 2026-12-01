import { defineTool } from '@deepseek-ai/dsh-tools'
import { iosHost } from './index.mjs'
import { getOptionalService, isPrivateSession, resolveSessionBridgeContext } from './turn-context.mjs'

const MAX_COMMAND_CHARS = 8_000
const MAX_OUTPUT_BYTES = 131_072
const DEFAULT_TIMEOUT_SECONDS = 300
const MIN_TIMEOUT_SECONDS = 10
const MAX_TIMEOUT_SECONDS = 600

const outputSchema = {
  type: 'object',
  additionalProperties: false,
  properties: {
    jobId: { type: 'string', required: true },
    kind: { type: 'string', required: true },
    label: { type: 'string', required: true },
    status: { type: 'string', required: true },
  },
}

function renderJob(value) {
  return [{
    type: 'text',
    text: `已启动 Alpine Linux 后台终端任务 ${value.jobId}（${value.status}）。用 job_output 读取输出，用 job_list 查看任务，用 job_kill 取消。`,
  }]
}

const activeChunkSinks = new Map()

export function dispatchTerminalJobChunk(params) {
  const turnId = String(params?.turnId ?? '')
  if (!turnId) return false
  const sink = activeChunkSinks.get(turnId)
  if (!sink) return false
  const text = String(params?.chunk ?? '')
  if (!text) return false
  try {
    sink(text, params?.channel === 'stderr' ? 'stderr' : 'stdout')
    return true
  } catch {
    return false
  }
}

function createTerminalBackgroundJob(job, { command, timeoutSeconds, cwd, env, bridgeCtx }) {
  const { rpc } = iosHost()
  if (!rpc || typeof rpc.request !== 'function') {
    throw new Error('iOS terminal background job bridge is unavailable.')
  }
  const jobTurnId = `termjob_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`
  const ac = new AbortController()
  let receivedChunks = false
  activeChunkSinks.set(jobTurnId, (chunk, channel) => {
    receivedChunks = true
    job.append(chunk, { channel })
  })
  job.updateProgress(`Alpine ARM64 后台终端执行中（超时上限 ${timeoutSeconds}s）`)

  const done = rpc.request('native.terminal.execute_background', {
    command,
    ...(cwd ? { cwd } : {}),
    ...(env ? { env } : {}),
    botId: bridgeCtx.botId,
    sessionId: bridgeCtx.webSessionId ?? bridgeCtx.botId,
    webSessionId: bridgeCtx.webSessionId,
    surface: bridgeCtx.surface,
    turnId: jobTurnId,
    timeoutSeconds,
  }, (timeoutSeconds + 20) * 1_000, ac.signal).then((res) => {
    const exitCode = Number.isInteger(res?.exitCode) ? res.exitCode : 0
    if (!receivedChunks) {
      const text = String(res?.output ?? '')
      if (text) job.append(text, { channel: 'stdout' })
    } else {
      job.append(`\n[exit ${exitCode}]${res?.truncated ? '\n[输出已截断，最多显示 128 KiB]' : ''}`, { channel: 'stdout' })
    }
    return {
      status: exitCode === 0 ? 'completed' : 'failed',
      detail: `Alpine terminal job exited with code ${exitCode}.`,
    }
  }).catch((error) => {
    if (ac.signal.aborted) return { status: 'killed', detail: 'Terminal job cancelled.' }
    const msg = error?.message ?? String(error)
    job.append(msg, { channel: 'stderr' })
    return { status: 'failed', detail: msg }
  }).finally(() => {
    activeChunkSinks.delete(jobTurnId)
  })

  return {
    cancel() {
      ac.abort()
      activeChunkSinks.delete(jobTurnId)
      void rpc.request('native.terminal.cancel_background', {
        botId: bridgeCtx.botId,
        sessionId: bridgeCtx.webSessionId ?? bridgeCtx.botId,
        turnId: jobTurnId,
      }, 5_000).catch(() => {})
    },
    done,
  }
}

export function mountIOSTerminalJobTool(ctx) {
  const remove = ctx.tools.register(defineTool({
    name: 'terminal_job_start',
    description: 'Start a long-running ARM64 Alpine Linux shell command as a bounded background job (10–600 seconds, up to 128 KiB retained output with live streaming logs via job_output). Supports optional `cwd` (relative to /workspace) and `env`. Ideal for package installs (`apk add`), scans, builds, or downloads.',
    parameters: {
      description: { type: 'string', required: true, description: 'Short purpose shown in the job list, up to 160 characters.' },
      command: { type: 'string', required: true, description: 'POSIX shell command to run inside the Alpine Linux guest (up to 8,000 characters).' },
      timeoutSeconds: { type: 'number', description: 'Optional timeout in seconds (10–600, default 300).' },
      cwd: { type: 'string', description: 'Optional working directory relative to /workspace.' },
      env: { type: 'json', description: 'Optional object of custom environment variables (e.g. {"FOO":"bar"}).' },
    },
    output: { schema: outputSchema, render: (_args, value) => renderJob(value) },
    async execute(args, exec) {
      const { runtime } = iosHost()
      const session = exec?.agent?.session
      const bridgeCtx = resolveSessionBridgeContext(ctx, runtime, session)
      if (!bridgeCtx) {
        throw new Error('Terminal background jobs require an active iOS Bot, subagent, or Web Workbench session.')
      }
      if (isPrivateSession(runtime, bridgeCtx.rootSessionId)) {
        throw new Error('Terminal background jobs are disabled for private Bot sessions.')
      }
      if (bridgeCtx.permissionMode === 'readOnly') {
        throw new Error('只读保护模式已拦截 terminal_job_start。')
      }
      if (bridgeCtx.active && bridgeCtx.active.toolsEnabled === false) {
        throw new Error('Terminal background jobs require tools to be enabled for the current session.')
      }
      if (typeof args?.command !== 'string' || !args.command.trim() || args.command.length > MAX_COMMAND_CHARS || args.command.includes('\u0000')) {
        throw new TypeError(`Shell command must be non-empty, contain no NUL, and fit within ${MAX_COMMAND_CHARS} characters.`)
      }
      if (typeof args?.description !== 'string' || !args.description.trim() || args.description.length > 160) {
        throw new TypeError('Terminal job description must contain 1–160 characters.')
      }
      const rawTimeout = Number(args?.timeoutSeconds ?? DEFAULT_TIMEOUT_SECONDS)
      const timeoutSeconds = Number.isFinite(rawTimeout)
        ? Math.max(MIN_TIMEOUT_SECONDS, Math.min(MAX_TIMEOUT_SECONDS, Math.floor(rawTimeout)))
        : DEFAULT_TIMEOUT_SECONDS
      const label = args.description.trim().replace(/[\r\n\t]+/g, ' ').slice(0, 160)
      const cwd = typeof args?.cwd === 'string' && args.cwd.trim() ? args.cwd.trim() : undefined
      const env = args?.env && typeof args.env === 'object' && !Array.isArray(args.env)
        ? Object.fromEntries(Object.entries(args.env).map(([k, v]) => [String(k), String(v ?? '')]))
        : undefined

      const approvalService = getOptionalService(ctx, 'approval')
      if (!approvalService || typeof approvalService.request !== 'function') {
        throw new Error('Terminal background job approval service is unavailable.')
      }
      const outcome = await approvalService.request({
        agent: exec.agent,
        toolName: 'terminal_job_start',
        callId: exec.callId,
        reason: `Start background Alpine Linux shell job (${timeoutSeconds}s timeout): ${label}\n${args.command}`,
        displayReason: {
          zh: `允许启动 Alpine Linux 后台终端任务（超时 ${timeoutSeconds} 秒）？\n用途：${label}\n命令：\n${args.command}`,
          en: `Start background Alpine Linux shell job (timeout ${timeoutSeconds}s)?\nPurpose: ${label}\nCommand:\n${args.command}`,
        },
        signal: exec.signal,
      })
      if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
        throw new Error('Terminal background job was not approved.')
      }
      exec.signal?.throwIfAborted?.()

      const jobsService = getOptionalService(ctx, 'jobs')
      if (!jobsService || typeof jobsService.start !== 'function') {
        throw new Error('Background jobs service is unavailable.')
      }
      const jobId = jobsService.start({
        kind: 'terminal',
        label,
        owner: bridgeCtx.rootSessionId,
        outputLimitBytes: MAX_OUTPUT_BYTES,
        ...(exec.callId ? { toolCall: { callId: exec.callId, rootCallId: exec.rootCallId ?? exec.callId } } : {}),
        run: (job) => createTerminalBackgroundJob(job, {
          command: args.command,
          timeoutSeconds,
          cwd,
          env,
          bridgeCtx,
        }),
      })
      return { jobId, kind: 'terminal', label, status: 'running' }
    },
  }))
  ctx.effect(() => () => remove?.(), 'dsbot-ios.terminal-job-tool')
}

export const name = 'dsbot-ios-terminal-jobs'
export const inject = ['tools', 'approval', 'jobs']

export function apply(ctx) {
  mountIOSTerminalJobTool(ctx)
}

export default { name, inject, apply }
