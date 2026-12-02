import path from 'node:path'
import { defineTool } from '@deepseek-ai/dsh-tools'
import { iosHost } from './index.mjs'
import { cancelIOSPythonExecution, executeIOSPython, cancelAllIOSPythonExecutions } from './python-execution.mjs'
import { getOptionalService, isPrivateSession, resolveSessionBridgeContext } from './turn-context.mjs'
import { appendArtifactSummary, diffWorkspaceArtifacts, snapshotWorkspaceArtifacts } from './workspace-artifacts.mjs'

export { cancelIOSPythonExecution, executeIOSPython, cancelAllIOSPythonExecutions }

const outputSchema = {
  type: 'object',
  properties: { output: { type: 'string', required: true } },
  additionalProperties: false,
}

function resolveFilesDir() {
  try {
    const base = iosHost()?.workspace || process.env.DS_BOT_WORKSPACE || process.env.DSH_HOME || ''
    if (!base) return ''
    return path.basename(base) === 'files' ? base : path.join(base, 'files')
  } catch {
    return ''
  }
}

export function mountIOSPythonTool(ctx) {
  const remove = ctx.tools.register(defineTool({
    name: 'python_exec',
    description: 'Run in-process native CPython 3.15 (Route C) on iOS with working directory set to the host `files/` folder (`os.getcwd()` / `os.environ["WORKSPACE"]`; note: `/workspace` is iSH-only, not Python). Pre-installs pure-Python `dsbot_toolkit` (`import dsbot_toolkit as dt` for `dt.http_request` — returns a `dict` with `r["status"]`/`r["body"]`/`r["headers"]`/`r["ok"]`, NOT a Response object — plus `dt.dns_resolve`, `dt.tcp_probe`, `dt.resolve_path`, `dt.local_time`). Supports persistent pure-Python `site-packages` (`python_pkg`), AST final-expression auto-printing, stateful session REPL (`stateful=true` default, `reset=true` to clear), and outbound HTTP/HTTPS sockets (pass `insecureTls: true` if behind a local iOS MITM proxy such as 198.18.x.x). Note: executes inside the iOS app sandbox (not restricted by DSH file-tool workspace fences).',
    parameters: {
      code: { type: 'string', required: true, description: 'Python source code, up to 16,000 characters.' },
      timeoutSeconds: { type: 'number', description: 'Optional execution timeout in seconds (5–90, default 45).' },
      stateful: { type: 'boolean', description: 'Keep Python REPL variables across turns in this session (default true).' },
      reset: { type: 'boolean', description: 'Reset this session REPL namespace before running (default false).' },
      insecureTls: { type: 'boolean', description: 'Optional flag to disable SSL certificate verification for this call (useful behind a local iOS MITM proxy; default false).' },
    },
    output: { schema: outputSchema, render: (_args, value) => [{ type: 'text', text: value.output }] },
    timeoutMs: 115_000,
    async execute(args, exec) {
      const { rpc, runtime } = iosHost()
      const session = exec?.agent?.session
      const sessionId = session?.id ?? ''
      const bridgeCtx = resolveSessionBridgeContext(ctx, runtime, session)
      if (bridgeCtx && isPrivateSession(runtime, bridgeCtx.rootSessionId)) {
        throw new Error('私密会话已禁止执行 Python 代码。')
      }
      if (bridgeCtx?.permissionMode === 'readOnly') {
        throw new Error('只读保护模式已拦截 python_exec。')
      }
      const filesDir = resolveFilesDir()
      const beforeArtifacts = snapshotWorkspaceArtifacts(filesDir)
      const rawTimeout = Number(args?.timeoutSeconds ?? 45)
      const timeoutMs = Number.isFinite(rawTimeout)
        ? Math.max(5, Math.min(90, Math.floor(rawTimeout))) * 1_000
        : 45_000
      const stateful = args?.stateful !== false
      const reset = Boolean(args?.reset)
      const insecureTls = Boolean(args?.insecureTls)
      const rawCode = String(args?.code ?? '')
      if (!rawCode.trim() || rawCode.length > 16_000 || rawCode.includes('\u0000')) {
        throw new Error('Python source must be non-empty and within 16,000 characters.')
      }
      const code = insecureTls
        ? `import ssl as _dsbot_ssl\n_dsbot_ssl._create_default_https_context = _dsbot_ssl._create_unverified_context\n${rawCode}`
        : rawCode

      if (bridgeCtx?.active && !bridgeCtx.active.done) {
        const result = await rpc.request('native.tool.execute', {
          name: 'python_exec',
          args: { ...args, code, timeoutSeconds: Math.floor(timeoutMs / 1000), stateful, reset },
          botId: bridgeCtx.botId,
          sessionId: bridgeCtx.botId,
          turnId: bridgeCtx.turnId,
          isGroup: bridgeCtx.isGroup,
        }, timeoutMs + 25_000, exec.signal)
        const changed = diffWorkspaceArtifacts(filesDir, beforeArtifacts)
        return { output: appendArtifactSummary(String(result.output ?? ''), changed) }
      }
      const approvalService = getOptionalService(ctx, 'approval')
      const needsApproval = bridgeCtx?.permissionMode !== 'autoReview'
      if (needsApproval && approvalService && typeof approvalService.request === 'function') {
        const outcome = await approvalService.request({
          agent: exec.agent,
          toolName: 'python_exec',
          ...(exec.callId ? { callId: exec.callId } : {}),
          reason: `Run native CPython 3.15 code (${code.length} chars)`,
          displayReason: `允许在本机 CPython 3.15 沙盒运行以下 Python 代码？\n\n${code.slice(0, 4000)}`,
          signal: exec.signal,
        })
        if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
          throw new Error('User did not approve python_exec')
        }
      }
      const res = await executeIOSPython({
        code,
        botId: bridgeCtx?.botId ?? sessionId,
        turnId: exec.callId || `web_${Date.now()}`,
        timeoutMs,
        stateful,
        reset,
        signal: exec.signal,
      })
      const changed = diffWorkspaceArtifacts(filesDir, beforeArtifacts)
      return { output: appendArtifactSummary(String(res?.output ?? ''), changed) }
    },
  }))
  ctx.effect(() => () => remove?.(), 'dsbot-ios.python-tool')
}
