import { defineTool } from '@deepseek-ai/dsh-tools'
import { iosHost } from './index.mjs'
import { cancelIOSPythonExecution, executeIOSPython, cancelAllIOSPythonExecutions } from './python-execution.mjs'
import { getOptionalService, isPrivateSession, resolveSessionBridgeContext } from './turn-context.mjs'

export { cancelIOSPythonExecution, executeIOSPython, cancelAllIOSPythonExecutions }

const outputSchema = {
  type: 'object',
  properties: { output: { type: 'string', required: true } },
  additionalProperties: false,
}

export function mountIOSPythonTool(ctx) {
  const remove = ctx.tools.register(defineTool({
    name: 'python_exec',
    description: 'Run offline in-process native CPython 3.15 (Route C) on iOS with an isolated namespace per call (45s timeout, 32,000-character output limit). Note: executes in-process and can read files inside the app container; use standard file tools (`read`/`write`/`edit`) for structured file operations. Print results or leave a final expression. Works in native Bot sessions, subagents, and Web Workbench sessions.',
    parameters: {
      code: { type: 'string', required: true, description: 'Python source code, up to 16,000 characters.' },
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
      if (bridgeCtx?.active && !bridgeCtx.active.done) {
        const result = await rpc.request('native.tool.execute', {
          name: 'python_exec',
          args,
          botId: bridgeCtx.botId,
          sessionId: bridgeCtx.botId,
          turnId: bridgeCtx.turnId,
          isGroup: bridgeCtx.isGroup,
        }, 120_000, exec.signal)
        return { output: String(result.output ?? '') }
      }
      const code = String(args?.code ?? '')
      if (!code.trim() || code.length > 16_000 || code.includes('\u0000')) {
        throw new Error('Python source must be non-empty and within 16,000 characters.')
      }
      const approvalService = getOptionalService(ctx, 'approval')
      if (approvalService && typeof approvalService.request === 'function') {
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
        signal: exec.signal,
      })
      return { output: String(res?.output ?? '') }
    },
  }))
  ctx.effect(() => () => remove?.(), 'dsbot-ios.python-tool')
}
