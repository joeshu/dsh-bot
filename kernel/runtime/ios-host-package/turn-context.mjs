/**
 * Shared session/turn resolution and Cordis 4.x safe service helpers for iOS host tools.
 *
 * Ensures that:
 * 1. Reading optional Cordis services never throws `cannot get property "<name>" without inject`.
 * 2. Subagents spawned from an owning native iOS Bot session (`ios:main`) walk
 *    `session.header.parentSession` (up to 8 hops via `ctx.get('sessions')`) and inherit the
 *    parent's active turn context for native tool bridging and approvals.
 * 3. Standalone Web Workbench sessions (`session-*`) and their subagents receive a structured
 *    web bridge context (`surface: 'web'`) so controlled end-side tools work uniformly.
 */

const WEB_SESSION_RE = /^session-[A-Za-z0-9_-]{1,120}$/

export function getOptionalService(ctx, name) {
  if (!ctx || typeof name !== 'string' || !name) return undefined
  if (typeof ctx.get === 'function') {
    try {
      return ctx.get(name)
    } catch {
      return undefined
    }
  }
  try {
    return ctx[name]
  } catch {
    return undefined
  }
}

export function isWebSessionId(sessionId) {
  return typeof sessionId === 'string' && WEB_SESSION_RE.test(sessionId)
}

export function rootBotIdFromSessionId(sessionId) {
  if (typeof sessionId !== 'string' || !sessionId.startsWith('ios:')) return undefined
  return sessionId.slice(4).split(':')[0] || undefined
}

export function isPrivateSession(runtime, sessionId) {
  const rootBotId = rootBotIdFromSessionId(sessionId)
  if (!rootBotId) return false
  return Boolean(runtime?.privateBotIds?.has?.(rootBotId))
}

/**
 * Walk `session.header.parentSession` up to 8 hops to find either:
 * - An owning native iOS Bot active turn (`surface: 'native'` or `'subagent'`)
 * - A standalone Web Workbench root session (`surface: 'web'`)
 * - Otherwise `undefined`
 */
export function resolveSessionBridgeContext(ctx, runtime, session) {
  const directId = typeof session?.id === 'string' ? session.id : ''
  const activeTurns = runtime?.activeTurns

  if (directId && activeTurns?.has?.(directId)) {
    const active = activeTurns.get(directId)
    if (active && !active.done) {
      const botId = active.botId ?? (directId.startsWith('ios:') ? directId.slice(4) : directId)
      return {
        surface: 'native',
        isSubagent: false,
        sessionId: directId,
        rootSessionId: directId,
        botId,
        turnId: active.turnId,
        isGroup: Boolean(active.isGroup),
        permissionMode: active.permissionMode ?? 'ask',
        active,
      }
    }
  }

  let cursor = session?.header?.parentSession
  let rootCandidate = directId
  const sessionsSvc = getOptionalService(ctx, 'sessions')
  let byId
  const getById = () => {
    if (byId !== undefined) return byId
    const rows = typeof sessionsSvc?.list === 'function' ? sessionsSvc.list() : []
    byId = new Map(rows.map((row) => [String(row?.id ?? row?.header?.id ?? ''), row]))
    return byId
  }

  const visited = new Set(directId ? [directId] : [])
  let isSubagent = typeof cursor === 'string' && cursor.length > 0

  for (let depth = 0; typeof cursor === 'string' && cursor && depth < 8 && !visited.has(cursor); depth += 1) {
    visited.add(cursor)
    rootCandidate = cursor
    const inherited = activeTurns?.get?.(cursor)
    if (inherited && !inherited.done) {
      const botId = inherited.botId ?? (cursor.startsWith('ios:') ? cursor.slice(4) : cursor)
      return {
        surface: 'subagent',
        isSubagent: true,
        sessionId: directId || cursor,
        rootSessionId: cursor,
        botId,
        turnId: inherited.turnId,
        isGroup: Boolean(inherited.isGroup),
        permissionMode: inherited.permissionMode ?? 'ask',
        active: inherited,
      }
    }
    const parentRow = getById().get(cursor)
    cursor = parentRow?.header?.parentSession
  }

  // Fallback for standalone Web Workbench sessions (and subagents spawned from them)
  const webRoot = isWebSessionId(rootCandidate)
    ? rootCandidate
    : (isWebSessionId(directId) ? directId : undefined)
  if (webRoot) {
    const mainPolicy = runtime?.botPolicies?.get?.('main')
    return {
      surface: 'web',
      isSubagent,
      sessionId: directId || webRoot,
      rootSessionId: webRoot,
      webSessionId: webRoot,
      botId: 'main',
      turnId: `web_${webRoot}`,
      isGroup: false,
      permissionMode: mainPolicy?.permissionMode ?? 'ask',
      active: undefined,
    }
  }

  // Fallback for ios:* session when no active turn exists (e.g. cold-resumed in Web UI)
  if (rootCandidate && rootCandidate.startsWith('ios:')) {
    const botId = rootCandidate.slice(4)
    const rootBotId = botId.split(':')[0]
    const policy = runtime?.botPolicies?.get?.(rootBotId)
    return {
      surface: 'web',
      isSubagent,
      sessionId: directId || rootCandidate,
      rootSessionId: rootCandidate,
      webSessionId: rootCandidate,
      botId,
      turnId: `web_${rootCandidate}`,
      isGroup: false,
      permissionMode: policy?.permissionMode ?? 'ask',
      active: undefined,
    }
  }

  return undefined
}
