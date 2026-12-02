import path from 'node:path'
import { Worker } from 'node:worker_threads'
import { defineTool } from '@deepseek-ai/dsh-tools'
import { iosHost } from './index.mjs'
import {
  acquireIOSNodeWorker,
  claimIOSNodeWorker,
  registerActiveNodeWorker,
  terminateAllActiveNodeWorkers,
} from './node-worker-gate.mjs'
import { getOptionalService, isPrivateSession, resolveSessionBridgeContext } from './turn-context.mjs'
import {
  appendArtifactSummary,
  diffWorkspaceArtifacts,
  snapshotWorkspaceArtifacts,
} from './workspace-artifacts.mjs'

export { terminateAllActiveNodeWorkers }

const MAX_CODE_CHARS = 32_000
const MAX_CODE_BYTES = 96_000
const DEFAULT_SYNC_TIMEOUT_SECONDS = 30
const MIN_SYNC_TIMEOUT_SECONDS = 5
const MAX_SYNC_TIMEOUT_SECONDS = 90
const DEFAULT_JOB_TIMEOUT_SECONDS = 120
const MIN_JOB_TIMEOUT_SECONDS = 10
const MAX_JOB_TIMEOUT_SECONDS = 300
const MAX_SYNC_OUTPUT_CHARS = 48_000
const MAX_JOB_OUTPUT_BYTES = 131_072

const WORKER_RESOURCE_LIMITS = {
  maxOldGenerationSizeMb: 64,
  maxYoungGenerationSizeMb: 16,
  stackSizeMb: 4,
}

const syncOutputSchema = {
  type: 'object',
  properties: { output: { type: 'string', required: true } },
  additionalProperties: false,
}

const jobOutputSchema = {
  type: 'object',
  additionalProperties: false,
  properties: {
    jobId: { type: 'string', required: true },
    kind: { type: 'string', required: true },
    label: { type: 'string', required: true },
    status: { type: 'string', required: true },
  },
}

function resolveFilesDirectory() {
  try {
    const host = iosHost()
    const base = host?.workspace || process.env.DS_BOT_WORKSPACE || process.env.DSH_HOME || ''
    if (!base) return ''
    return path.basename(base) === 'files' ? base : path.join(base, 'files')
  } catch {
    const base = process.env.DS_BOT_WORKSPACE || process.env.DSH_HOME || ''
    if (!base) return ''
    return path.basename(base) === 'files' ? base : path.join(base, 'files')
  }
}

function validateNodeCode(code) {
  if (typeof code !== 'string' || !code.trim() || code.length > MAX_CODE_CHARS
      || Buffer.byteLength(code, 'utf8') > MAX_CODE_BYTES || code.includes('\u0000')) {
    throw new TypeError(`Node.js source must be non-empty, contain no NUL, and fit within ${MAX_CODE_CHARS} characters.`)
  }
}

function normalizeLanguage(lang) {
  const v = String(lang ?? 'js').trim().toLowerCase()
  return (v === 'ts' || v === 'typescript') ? 'ts' : 'js'
}

export async function executeIOSNodeSandbox({
  code,
  language = 'js',
  timeoutSeconds = DEFAULT_SYNC_TIMEOUT_SECONDS,
  allowNetwork = false,
  readOnly = false,
  workspaceDir = resolveFilesDirectory(),
  signal,
  onChunk,
}) {
  validateNodeCode(code)
  if (signal?.aborted) throw new Error('Node.js sandbox execution was aborted.')
  const releaseSlot = await acquireIOSNodeWorker({ timeoutMs: 20_000 })
  if (!releaseSlot) throw new Error('本机 Node.js 沙盒正忙，请稍后重试或取消其他 JS 任务。')
  if (signal?.aborted) {
    releaseSlot()
    throw new Error('Node.js sandbox execution was aborted.')
  }

  const boundedTimeoutMs = Math.max(MIN_SYNC_TIMEOUT_SECONDS, Math.min(MAX_SYNC_TIMEOUT_SECONDS, Math.floor(timeoutSeconds))) * 1_000
  const beforeArtifacts = snapshotWorkspaceArtifacts(workspaceDir)

  return new Promise((resolve, reject) => {
    let worker
    try {
      worker = new Worker(new URL('./node-sandbox-worker.mjs', import.meta.url), {
        workerData: {
          code,
          language: normalizeLanguage(language),
          workspaceDir,
          readOnly: Boolean(readOnly),
          allowNetwork: Boolean(allowNetwork),
          maxOutputChars: MAX_SYNC_OUTPUT_CHARS,
        },
        resourceLimits: WORKER_RESOURCE_LIMITS,
      })
    } catch (error) {
      releaseSlot()
      reject(error)
      return
    }

    let settled = false
    let timer
    let unregister = () => {}

    const settle = (error, output) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      unregister()
      signal?.removeEventListener?.('abort', onAbort)
      void worker.terminate().catch(() => {}).finally(() => {
        releaseSlot()
        if (error) {
          reject(error)
        } else {
          const changed = diffWorkspaceArtifacts(workspaceDir, beforeArtifacts)
          resolve({ output: appendArtifactSummary(output, changed), artifacts: changed })
        }
      })
    }

    const onAbort = () => settle(new Error('Node.js sandbox execution was aborted.'))
    unregister = registerActiveNodeWorker((reason) => settle(new Error(`Node.js sandbox terminated: ${reason}`)))
    signal?.addEventListener?.('abort', onAbort, { once: true })

    worker.on('message', (msg) => {
      if (msg?.type === 'chunk') {
        try { onChunk?.(msg.text, msg.channel || 'stdout') } catch {}
        return
      }
      if (msg?.type === 'completed') {
        if (msg.error) {
          const combined = msg.output ? `${msg.output}\n${msg.error.message}` : String(msg.error.message)
          settle(new Error(combined))
        } else {
          settle(undefined, String(msg.output ?? ''))
        }
      }
    })
    worker.once('error', (error) => settle(error))
    worker.once('exit', (exitCode) => {
      if (!settled) settle(new Error(`Node.js sandbox worker exited unexpectedly (code ${exitCode}).`))
    })
    timer = setTimeout(() => settle(new Error(`Node.js sandbox exceeded its ${Math.floor(boundedTimeoutMs / 1000)}-second timeout.`)), boundedTimeoutMs)
    timer.unref?.()
  })
}

function createNodeBackgroundJob(job, { code, language, timeoutSeconds, allowNetwork, readOnly, workspaceDir }) {
  const releaseSlot = claimIOSNodeWorker()
  if (!releaseSlot) throw new Error('本机 Node.js 沙盒正忙，请等待或取消其他任务后重试。')
  const beforeArtifacts = snapshotWorkspaceArtifacts(workspaceDir)

  let worker
  try {
    worker = new Worker(new URL('./node-sandbox-worker.mjs', import.meta.url), {
      workerData: {
        code,
        language: normalizeLanguage(language),
        workspaceDir,
        readOnly: Boolean(readOnly),
        allowNetwork: Boolean(allowNetwork),
        maxOutputChars: MAX_JOB_OUTPUT_BYTES,
      },
      resourceLimits: WORKER_RESOURCE_LIMITS,
    })
  } catch (error) {
    releaseSlot()
    throw error
  }

  let settled = false
  let timer
  let resolveDone
  const done = new Promise((resolve) => { resolveDone = resolve })
  let unregister = () => {}

  const settle = (outcome, trailingError = '') => {
    if (settled) return
    settled = true
    clearTimeout(timer)
    unregister()
    if (trailingError) job.append(`\n${trailingError}`, { channel: 'stderr' })
    const changed = diffWorkspaceArtifacts(workspaceDir, beforeArtifacts)
    if (changed.length > 0) {
      job.append(appendArtifactSummary('', changed), { channel: 'stdout' })
    }
    void worker.terminate().catch(() => {}).finally(() => {
      releaseSlot()
      resolveDone(outcome)
    })
  }

  unregister = registerActiveNodeWorker((reason) => settle({ status: 'killed', detail: `Terminated: ${reason}` }))
  job.updateProgress(`Node.js 24 (${normalizeLanguage(language).toUpperCase()}) 沙盒后台运行中`)

  worker.on('message', (msg) => {
    if (msg?.type === 'chunk') {
      job.append(String(msg.text ?? ''), { channel: msg.channel === 'stderr' ? 'stderr' : 'stdout' })
      return
    }
    if (msg?.type === 'completed') {
      if (msg.error) {
        settle({ status: 'failed', detail: String(msg.error.message ?? 'Node.js job failed.') }, String(msg.error.message ?? ''))
      } else {
        settle({ status: 'completed', detail: 'Node.js sandbox job completed.' })
      }
    }
  })
  worker.once('error', (error) => settle({ status: 'failed', detail: error.message }, error.message))
  worker.once('exit', (exitCode) => {
    if (!settled) settle({ status: 'failed', detail: `Node.js worker exited unexpectedly (${exitCode}).` })
  })
  timer = setTimeout(() => settle({ status: 'failed', detail: `Node.js job exceeded its ${timeoutSeconds}s timeout.` }), timeoutSeconds * 1_000)
  timer.unref?.()

  return {
    cancel() {
      settle({ status: 'killed', detail: 'Node.js job cancelled.' })
    },
    done,
  }
}

export function mountIOSNodeTools(ctx) {
  const removeSync = ctx.tools.register(defineTool({
    name: 'node_exec',
    description: 'Run JavaScript or TypeScript (Node.js 24 native strip-types) inside an isolated Worker Thread (64 MiB V8 JS heap limit; ESM/top-level await, no `require()`). Provides scoped `workspace` (`files/`) API: `read`/`readText`/`readBytes`/`readJSON`/`write`/`writeText`/`writeBytes`/`writeJSON`/`list`/`exists`/`mkdir`/`remove`/`root`, plus `openSQLite()` (`node:sqlite` DatabaseSync: use `db.exec(sql)` and `db.prepare(sql).run()/get()/all()`, NOT `db.run()`), WebCrypto, and automatic artifact detection. Offline by default (`allowNetwork: false`; for HTTPS behind iOS proxies prefer `web_fetch` or `python_exec`). For tiny pure calculations without IO, prefer `js_eval`.',
    parameters: {
      code: { type: 'string', required: true, description: 'JavaScript or TypeScript code (async body; top-level await & return supported; no require(); up to 32,000 chars).' },
      language: { type: 'string', description: 'Optional language: "js" (default) or "ts" (Node 24 native TypeScript type stripping).' },
      timeoutSeconds: { type: 'number', description: 'Optional timeout in seconds (5–90, default 30).' },
      allowNetwork: { type: 'boolean', description: 'Optional flag to enable global fetch() (default false; requires approval, disabled in private sessions; note that iOS MITM proxies may still block Worker fetch—prefer web_fetch or python_exec for outbound HTTP/HTTPS).' },
    },
    output: { schema: syncOutputSchema, render: (_args, value) => [{ type: 'text', text: value.output }] },
    timeoutMs: 110_000,
    async execute(args, exec) {
      const { runtime } = iosHost()
      const session = exec?.agent?.session
      const bridgeCtx = resolveSessionBridgeContext(ctx, runtime, session)
      const privateMode = Boolean(bridgeCtx && isPrivateSession(runtime, bridgeCtx.rootSessionId))
      if (privateMode) {
        throw new Error('私密会话已禁止执行 node_exec。')
      }
      if (bridgeCtx?.permissionMode === 'readOnly') {
        throw new Error('只读保护模式已拦截 node_exec。')
      }
      const code = String(args?.code ?? '')
      validateNodeCode(code)
      const language = normalizeLanguage(args?.language)
      const allowNetwork = Boolean(args?.allowNetwork)
      const rawTimeout = Number(args?.timeoutSeconds ?? DEFAULT_SYNC_TIMEOUT_SECONDS)
      const timeoutSeconds = Number.isFinite(rawTimeout)
        ? Math.max(MIN_SYNC_TIMEOUT_SECONDS, Math.min(MAX_SYNC_TIMEOUT_SECONDS, Math.floor(rawTimeout)))
        : DEFAULT_SYNC_TIMEOUT_SECONDS

      const approvalService = getOptionalService(ctx, 'approval')
      const needsApproval = allowNetwork || bridgeCtx?.permissionMode !== 'autoReview'
      if (needsApproval && approvalService && typeof approvalService.request === 'function') {
        const outcome = await approvalService.request({
          agent: exec.agent,
          toolName: 'node_exec',
          ...(exec.callId ? { callId: exec.callId } : {}),
          reason: `Run Node.js 24 (${language.toUpperCase()}) sandbox script (${code.length} chars${allowNetwork ? ', network enabled' : ''})`,
          displayReason: `允许在 Node.js 24 隔离 Worker 沙盒（64 MiB）运行以下 ${language.toUpperCase()} 脚本${allowNetwork ? '（开启联网 fetch）' : '（离线工作区模式）'}？\n\n${code.slice(0, 4000)}`,
          signal: exec.signal,
        })
        if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
          throw new Error('User did not approve node_exec')
        }
      }

      const res = await executeIOSNodeSandbox({
        code,
        language,
        timeoutSeconds,
        allowNetwork,
        readOnly: false,
        signal: exec.signal,
      })
      return { output: res.output }
    },
  }))

  const removeJob = ctx.tools.register(defineTool({
    name: 'node_job_start',
    description: 'Start a long-running JavaScript/TypeScript task in an isolated Node.js 24 Worker Thread (10–300s, 64 MiB heap limit, real-time streaming output via job_output).',
    parameters: {
      description: { type: 'string', required: true, description: 'Short purpose shown in job_list (1–160 chars).' },
      code: { type: 'string', required: true, description: 'JavaScript or TypeScript code (up to 32,000 chars).' },
      language: { type: 'string', description: 'Optional language: "js" (default) or "ts".' },
      timeoutSeconds: { type: 'number', description: 'Optional timeout in seconds (10–300, default 120).' },
      allowNetwork: { type: 'boolean', description: 'Optional flag to enable fetch() (default false).' },
    },
    output: {
      schema: jobOutputSchema,
      render: (_args, value) => [{ type: 'text', text: `已启动 Node.js 24 后台沙盒任务 ${value.jobId}（${value.status}）。用 job_output 实时读取日志，job_list 查看，job_kill 取消。` }],
    },
    async execute(args, exec) {
      const { runtime } = iosHost()
      const session = exec?.agent?.session
      const bridgeCtx = resolveSessionBridgeContext(ctx, runtime, session)
      if (!bridgeCtx) {
        throw new Error('Node.js background jobs require an active iOS Bot, subagent, or Web Workbench session.')
      }
      if (isPrivateSession(runtime, bridgeCtx.rootSessionId)) {
        throw new Error('Node.js background jobs are disabled for private Bot sessions.')
      }
      if (bridgeCtx.permissionMode === 'readOnly') {
        throw new Error('只读保护模式已拦截 node_job_start。')
      }
      validateNodeCode(args?.code)
      if (typeof args?.description !== 'string' || !args.description.trim() || args.description.length > 160) {
        throw new TypeError('Node.js job description must contain 1–160 characters.')
      }
      const language = normalizeLanguage(args?.language)
      const allowNetwork = Boolean(args?.allowNetwork)
      const rawTimeout = Number(args?.timeoutSeconds ?? DEFAULT_JOB_TIMEOUT_SECONDS)
      const timeoutSeconds = Number.isFinite(rawTimeout)
        ? Math.max(MIN_JOB_TIMEOUT_SECONDS, Math.min(MAX_JOB_TIMEOUT_SECONDS, Math.floor(rawTimeout)))
        : DEFAULT_JOB_TIMEOUT_SECONDS
      const label = args.description.trim().replace(/[\r\n\t]+/g, ' ').slice(0, 160)

      const approvalService = getOptionalService(ctx, 'approval')
      if (!approvalService || typeof approvalService.request !== 'function') {
        throw new Error('Node.js background job approval service is unavailable.')
      }
      const outcome = await approvalService.request({
        agent: exec.agent,
        toolName: 'node_job_start',
        callId: exec.callId,
        reason: `Start Node.js 24 (${language.toUpperCase()}) background job (${timeoutSeconds}s): ${label}`,
        displayReason: {
          zh: `允许启动 Node.js 24 后台沙盒任务（${language.toUpperCase()}，超时 ${timeoutSeconds} 秒）？\n用途：${label}\n\n${args.code.slice(0, 4000)}`,
          en: `Start Node.js 24 background sandbox job (${language.toUpperCase()}, ${timeoutSeconds}s)?\nPurpose: ${label}\n\n${args.code.slice(0, 4000)}`,
        },
        signal: exec.signal,
      })
      if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
        throw new Error('Node.js background job was not approved.')
      }
      exec.signal?.throwIfAborted?.()

      const jobsService = getOptionalService(ctx, 'jobs')
      if (!jobsService || typeof jobsService.start !== 'function') {
        throw new Error('Background jobs service is unavailable.')
      }
      const jobId = jobsService.start({
        kind: 'node',
        label,
        owner: bridgeCtx.rootSessionId,
        outputLimitBytes: MAX_JOB_OUTPUT_BYTES,
        ...(exec.callId ? { toolCall: { callId: exec.callId, rootCallId: exec.rootCallId ?? exec.callId } } : {}),
        run: (job) => createNodeBackgroundJob(job, {
          code: args.code,
          language,
          timeoutSeconds,
          allowNetwork,
          readOnly: false,
          workspaceDir: resolveFilesDirectory(),
        }),
      })
      return { jobId, kind: 'node', label, status: 'running' }
    },
  }))

  ctx.effect(() => () => {
    removeSync?.()
    removeJob?.()
  }, 'dsbot-ios.node-tools')
}

export const name = 'dsbot-ios-node-tools'
export const inject = ['tools', 'approval', 'jobs']

export function apply(ctx) {
  mountIOSNodeTools(ctx)
}

export default { name, inject, apply }
