import { realpathSync } from 'node:fs'
import { basename, dirname, isAbsolute, relative, resolve, sep } from 'node:path'
import { iosHost } from './index.mjs'

const APPROVAL_TIMEOUT_MS = 10 * 60 * 1000

function canonicalize(targetPath) {
  let current = resolve(targetPath)
  const suffix = []
  for (let depth = 0; depth < 64; depth++) {
    try {
      const real = realpathSync(current)
      return suffix.length ? resolve(real, ...suffix) : real
    } catch {
      const parent = dirname(current)
      if (parent === current) break
      suffix.unshift(basename(current))
      current = parent
    }
  }
  return resolve(targetPath)
}

function workspacePath(host, target) {
  const root = canonicalize(resolve(host.workspace, 'files'))
  const absolute = canonicalize(String(target?.displayPath ?? ''))
  const path = relative(root, absolute)
  if (!path || path === '..' || path.startsWith(`..${sep}`) || isAbsolute(path)) {
    throw new Error('DSH file tools may only modify files inside the iOS files/ workspace')
  }
  return path.split(sep).join('/')
}

function resolveActiveTurn(ctx, runtime, session) {
  const directId = session?.id
  if (typeof directId === 'string') {
    const direct = runtime.activeTurns.get(directId)
    if (direct) return direct
  }
  let cursor = session?.header?.parentSession
  if (typeof cursor !== 'string' || !cursor) return undefined
  const sessionsSvc = ctx?.get?.('sessions')
  const allRows = typeof sessionsSvc?.list === 'function' ? sessionsSvc.list() : []
  const byId = new Map(allRows.map((row) => [String(row?.id ?? row?.header?.id ?? ''), row]))
  const visited = new Set(typeof directId === 'string' ? [directId] : [])
  for (let depth = 0; cursor && depth < 8 && !visited.has(cursor); depth += 1) {
    visited.add(cursor)
    const inherited = runtime.activeTurns.get(cursor)
    if (inherited) return inherited
    cursor = byId.get(cursor)?.header?.parentSession
  }
  return undefined
}

function apply(ctx) {
  const intent = (operation) => async (target, exec, next) => {
    const { runtime } = iosHost()
    const active = resolveActiveTurn(ctx, runtime, exec?.agent?.session)
    const path = workspacePath(iosHost(), target)
    const sid = String(exec?.agent?.session?.id ?? active?.botId ?? 'default')
    const targetPath = typeof target === 'string' && target.startsWith('/') ? target : `/workspace/${path}`
    const riskTier = classifyRiskTier({ toolName: operation, operation, path: targetPath })
    if (!runtime.capabilityLeases) {
      runtime.capabilityLeases = new CapabilityLeaseStore()
    }
    if (active) {
      if (active.done) throw new Error('The DSH turn is already closed')
      if (active.permissionMode === 'readOnly') {
        throw new Error(`只读保护模式已拦截 ${operation}（files/${path}）`)
      }
      // L2 high-risk/cross-directory writes are NEVER silently bypassed by autoReview.
      if (active.permissionMode === 'autoReview' && riskTier !== RISK_TIERS.L2) {
        return next()
      }
    } else {
      if (sid.startsWith('ios:')) {
        const rootBotId = sid.slice(4).split(':')[0]
        const botPolicy = runtime.botPolicies?.get(rootBotId)
        if (botPolicy?.permissionMode === 'readOnly') {
          throw new Error(`只读保护模式已拦截 ${operation}（files/${path}）`)
        }
      }
    }
    const leaseEval = runtime.capabilityLeases.evaluate({
      sessionId: sid,
      toolName: operation,
      targetPath,
      riskTier,
    })
    if (leaseEval.decision === 'auto-allow' || leaseEval.decision === 'allow-by-lease') {
      return next()
    }
    const outcome = await ctx.approval.request({
      agent: exec.agent,
      toolName: operation,
      ...(exec.callId ? { callId: exec.callId } : {}),
      reason: `[${riskTier}] The DSH ${operation} tool will modify files/${path}.`,
      displayReason: `[${riskTier}] 允许 DSH ${operation} 修改工作区文件 files/${path}？`,
      signal: exec.signal,
    })
    if (outcome === 'allowed-session' && riskTier === RISK_TIERS.L1) {
      runtime.capabilityLeases.grant({
        sessionId: sid,
        toolPattern: operation,
        riskTier: RISK_TIERS.L1,
        allowedPathPrefixes: ['/workspace'],
      })
      return next()
    }
    if (outcome !== 'allowed-once') throw new Error(`The user did not approve DSH ${operation} for files/${path}`)
    return next()
  }

  const disposers = [
    ctx.on('tools/pre-execute', async (execution, next) => {
      const downstream = typeof next === 'function' ? await next() : { kind: 'allow' }
      if (String(execution?.name ?? '') !== 'web_search' || downstream?.kind && downstream.kind !== 'allow') {
        return downstream ?? { kind: 'allow' }
      }

      const { runtime } = iosHost()
      const active = resolveActiveTurn(ctx, runtime, execution?.agent?.session)
      // Browser sessions keep their own approval UI. Native Bot turns (and their
      // subagents) are confirmed here before the official DSH search provider can make a request.
      if (!active) return downstream ?? { kind: 'allow' }
      if (active.done || !active.webSearchEnabled) {
        return { kind: 'deny', reason: 'Web search is disabled for this iOS turn.' }
      }
      if (!runtime.webSearchConfigSynced) {
        return { kind: 'deny', reason: 'Web search settings are not synchronized with the iOS host.' }
      }

      const queries = execution.arguments?.queries
      if (!Array.isArray(queries) || queries.length < 1 || queries.length > 5
        || queries.some((query) => typeof query !== 'string' || query.trim().length === 0
          || [...query].length > 300 || /[\x00-\x1f\x7f]/.test(query))) {
        return { kind: 'deny', reason: 'Use 1–5 non-empty web search queries, each at most 300 characters.' }
      }

      const exactQueries = JSON.stringify(queries, null, 2)
      return {
        kind: 'ask',
        reason: `The official DeepSeek Search API will receive exactly these queries; the original user prompt is not sent: ${exactQueries}`,
        displayReason: {
          en: `Allow the official DeepSeek Search API to receive exactly these queries? The original prompt is not sent.\n${exactQueries}`,
          zh: `允许 DeepSeek 官方搜索 API 接收以下准确查询词吗？不会发送原始提问。\n${exactQueries}`,
        },
      }
    }, { global: true, prepend: true }),
    ctx.on('fs/write-intent', intent('write')),
    ctx.on('fs/edit-intent', intent('edit')),
    ctx.on('fs/delete-intent', intent('delete')),
    ctx.on('approval/request', (request, next) => {
      const { rpc, runtime } = iosHost()
      const active = resolveActiveTurn(ctx, runtime, request?.agent?.session)
      const toolName = String(request?.toolName ?? '')

      const dispatchNativeApproval = ({ sessionId, turnId, source, permissionMode }) => {
        if (permissionMode === 'readOnly' && toolName !== 'run_code') return 'rejected'
        if (!rpc || typeof rpc.notify !== 'function') return 'rejected'

        const approvalId = `dsh_${Date.now()}_${Math.random().toString(36).slice(2)}`
        const display = request.displayReason
        const localized = typeof display === 'string' ? display : display?.zh ?? display?.en
        const maxSummary = toolName === 'run_code' ? 20_000 : (toolName === 'terminal_exec' || toolName === 'terminal_job_start') ? 8_500 : 4_000
        const summary = String(localized ?? request.reason ?? `DSH 需要执行 ${toolName || 'DSH 工具'}。`).slice(0, maxSummary)
        let settle
        let timeoutHandle
        const answer = new Promise((resolveAnswer) => { settle = resolveAnswer })
        const pending = { sessionId, turnId, settle }
        runtime.pendingDshApprovals.set(approvalId, pending)
        const cleanup = () => {
          if (runtime.pendingDshApprovals.get(approvalId) !== pending) return
          if (timeoutHandle !== undefined) {
            clearTimeout(timeoutHandle)
            timeoutHandle = undefined
          }
          runtime.pendingDshApprovals.delete(approvalId)
          request.signal?.removeEventListener('abort', abort)
          rpc.notify('approval.closed', { approvalId })
        }
        const close = (outcome) => {
          cleanup()
          settle(outcome)
        }
        const abort = () => close('cancelled')
        if (request.signal?.aborted) abort()
        else {
          timeoutHandle = setTimeout(() => close('cancelled'), APPROVAL_TIMEOUT_MS)
          timeoutHandle.unref?.()
          request.signal?.addEventListener('abort', abort, { once: true })
          rpc.notify('approval.request', {
            source, approvalId, sessionId, turnId,
            tool: toolName || 'DSH 工具', summary,
          })
        }
        return answer.finally(cleanup)
      }

      if (!active || active.done) {
        // Give the DSH Web client answerer first chance; if no Web answerer is attached
        // (e.g., Web standalone session without inline approval drawer or Web subagent),
        // route to the native iOS host approval channel (fail-closed if RPC unavailable).
        return Promise.resolve(next()).then((result) => {
          if (result !== undefined) return result
          const sid = String(request?.agent?.session?.id ?? '')
          if (!sid) return 'rejected'
          const mainPolicy = runtime.botPolicies?.get?.('main')
          return dispatchNativeApproval({
            sessionId: 'main',
            turnId: `web_${sid}`,
            source: 'dsh-web',
            permissionMode: mainPolicy?.permissionMode ?? 'ask',
          })
        })
      }

      return dispatchNativeApproval({
        sessionId: active.botId,
        turnId: active.turnId,
        source: 'dsh',
        permissionMode: active.permissionMode ?? 'ask',
      })
    }, { global: true, prepend: true }),
  ]
  ctx.effect(() => () => disposers.reverse().forEach((dispose) => dispose()), 'dsbot-ios.approval')
}

export default { name: 'dsbot-ios-approval', inject: ['approval'], apply }

// P1-3: Three-tier risk matrix & session-scoped CapabilityLeaseStore
export const RISK_TIERS = Object.freeze({
  L0: 'L0',
  L1: 'L1',
  L2: 'L2',
})

const L0_READONLY_TOOLS = new Set([
  'read', 'glob', 'grep', 'ls', 'find', 'tool_search', 'jq', 'ripgrep', 'rg', 'sqlite_read',
])

const L2_SUPPLY_CHAIN_OR_HIGH_RISK = new Set([
  'capability.provision', 'plugin.install', 'apk.install', 'shell.dangerous', 'curl', 'http.write',
])

export function classifyRiskTier({
  toolName = '',
  operation = '',
  path = '',
  workspaceRoot = '/workspace',
  isSupplyChain = false,
} = {}) {
  const name = String(toolName).toLowerCase()
  const op = String(operation).toLowerCase()
  if (isSupplyChain || L2_SUPPLY_CHAIN_OR_HIGH_RISK.has(name)) {
    return RISK_TIERS.L2
  }
  if (typeof path === 'string' && path.trim()) {
    const normalized = path.replace(/\\/g, '/')
    const root = workspaceRoot.replace(/\/$/, '')
    const outsideWorkspace =
      normalized.startsWith('/') && normalized !== root && !normalized.startsWith(root + '/')
    const hasTraversal = normalized.split('/').includes('..')
    if (outsideWorkspace || hasTraversal) {
      return RISK_TIERS.L2
    }
  }
  if (L0_READONLY_TOOLS.has(name) || op === 'read' || op === 'search' || op === 'list') {
    return RISK_TIERS.L0
  }
  return RISK_TIERS.L1
}

export class CapabilityLeaseStore {
  constructor() {
    this.leases = new Map() // sessionId -> Map<leaseId, lease>
  }

  grant({
    sessionId,
    toolPattern,
    riskTier = RISK_TIERS.L1,
    allowedPathPrefixes = ['/workspace'],
    maxCalls = 25,
    ttlMs = 30 * 60 * 1000,
    now = Date.now(),
  }) {
    if (riskTier === RISK_TIERS.L2) {
      throw new Error('L2 high-risk/supply-chain operations cannot be granted a silent session lease.')
    }
    const leaseId = `lease-${sessionId}-${now}-${Math.random().toString(36).slice(2, 8)}`
    const lease = {
      leaseId,
      sessionId,
      toolPattern,
      riskTier,
      allowedPathPrefixes: Array.isArray(allowedPathPrefixes) ? allowedPathPrefixes : ['/workspace'],
      maxCalls,
      usedCalls: 0,
      expiresAt: now + ttlMs,
    }
    if (!this.leases.has(sessionId)) this.leases.set(sessionId, new Map())
    this.leases.get(sessionId).set(leaseId, lease)
    return lease
  }

  evaluate({ sessionId, toolName, targetPath = '', riskTier, now = Date.now() }) {
    if (riskTier === RISK_TIERS.L0) {
      return { decision: 'auto-allow', reason: 'L0 read-only/idempotent tool' }
    }
    if (riskTier === RISK_TIERS.L2) {
      return { decision: 'require-explicit-approval', reason: 'L2 high-risk/supply-chain requires explicit user approval' }
    }
    const sessionLeases = this.leases.get(sessionId)
    if (!sessionLeases) {
      return { decision: 'require-approval', reason: 'No active L1 session lease' }
    }
    for (const lease of sessionLeases.values()) {
      if (now >= lease.expiresAt || lease.usedCalls >= lease.maxCalls) continue
      const toolMatches =
        lease.toolPattern === '*'
        || lease.toolPattern === toolName
        || toolName.startsWith(lease.toolPattern)
      if (!toolMatches) continue
      if (targetPath && lease.allowedPathPrefixes.length > 0) {
        const pathAllowed = lease.allowedPathPrefixes.some((prefix) => {
          const clean = prefix.endsWith('/') ? prefix : `${prefix}/`
          return targetPath === prefix || targetPath.startsWith(clean)
        })
        if (!pathAllowed) continue
      }
      lease.usedCalls += 1
      return { decision: 'allow-by-lease', leaseId: lease.leaseId, remainingCalls: lease.maxCalls - lease.usedCalls }
    }
    return { decision: 'require-approval', reason: 'No matching valid L1 session lease' }
  }

  revokeSession(sessionId) {
    this.leases.delete(sessionId)
  }
}
