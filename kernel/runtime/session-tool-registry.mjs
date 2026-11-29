/**
 * P0-1: Session-Scoped Tool Registry & Four-State Lifecycle Manager
 *
 * Enforces DSH #10348 agent-scope isolation: dynamic tools, prompt sections,
 * and listeners MUST mount on `agentCtx` (never `rootCtx`), guaranteeing
 * 0-byte KV-cache / prompt-rewrite impact on sibling sessions.
 *
 * Also enforces DSH #10163: `listVisibleSchemas()` guarantees at least one
 * tool carries `defer_loading: false` so DeepSeek Messages never returns 400.
 */

export const SESSION_STATES = Object.freeze({
  CREATED: 'created',
  ACTIVE: 'active',
  HIBERNATED: 'hibernated',
  ARCHIVED: 'archived',
})

/**
 * Cordis L98 proxy wrapper: wraps a process-global service so every method
 * invocation receives explicit `sessionId` scoping context without mutating
 * global state for other sessions.
 */
export function createSessionServiceProxy(globalService, sessionId) {
  if (!globalService || typeof globalService !== 'object') {
    throw new TypeError('globalService must be an object')
  }
  if (typeof sessionId !== 'string' || !sessionId.trim()) {
    throw new TypeError('sessionId must be a non-empty string')
  }
  return new Proxy(globalService, {
    get(target, prop, receiver) {
      if (prop === '__scopedSessionId') return sessionId
      const value = Reflect.get(target, prop, receiver)
      if (typeof value !== 'function') return value
      return function scopedInvoke(...args) {
        if (args.length > 0 && args[0] && typeof args[0] === 'object' && !Array.isArray(args[0])) {
          return value.call(target, { ...args[0], sessionId }, ...args.slice(1))
        }
        return value.call(target, ...args)
      }
    },
  })
}

/**
 * Lightweight manifest persistence backed by SQLite (DatabaseSync) when
 * provided, or an in-memory Map for unit tests / ephemeral sessions.
 */
export class SessionToolManifestStore {
  constructor(db = null) {
    this.db = db
    this.memory = new Map()
    if (this.db && typeof this.db.exec === 'function') {
      this.db.exec(`
        CREATE TABLE IF NOT EXISTS session_tool_manifests (
          session_id TEXT PRIMARY KEY,
          state TEXT NOT NULL,
          manifest_json TEXT NOT NULL,
          updated_at INTEGER NOT NULL
        );
      `)
    }
  }

  save(sessionId, state, tools) {
    const record = {
      sessionId,
      state,
      tools: Array.isArray(tools) ? tools : [],
      updatedAt: Date.now(),
    }
    if (this.db && typeof this.db.prepare === 'function') {
      const stmt = this.db.prepare(`
        INSERT INTO session_tool_manifests (session_id, state, manifest_json, updated_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(session_id) DO UPDATE SET
          state = excluded.state,
          manifest_json = excluded.manifest_json,
          updated_at = excluded.updated_at
      `)
      stmt.run(sessionId, state, JSON.stringify(record.tools), record.updatedAt)
    } else {
      this.memory.set(sessionId, record)
    }
    return record
  }

  load(sessionId) {
    if (this.db && typeof this.db.prepare === 'function') {
      const row = this.db.prepare(
        'SELECT session_id, state, manifest_json, updated_at FROM session_tool_manifests WHERE session_id = ?',
      ).get(sessionId)
      if (!row) return null
      return {
        sessionId: row.session_id,
        state: row.state,
        tools: JSON.parse(row.manifest_json),
        updatedAt: row.updated_at,
      }
    }
    return this.memory.get(sessionId) ?? null
  }

  delete(sessionId) {
    if (this.db && typeof this.db.prepare === 'function') {
      this.db.prepare('DELETE FROM session_tool_manifests WHERE session_id = ?').run(sessionId)
    } else {
      this.memory.delete(sessionId)
    }
  }
}

export class SessionToolRegistry {
  constructor({
    sessionId,
    rootCtx = null,
    manifestStore = null,
    coreAnchorToolName = 'tool_search',
    onReleaseRef = null,
  }) {
    if (typeof sessionId !== 'string' || !sessionId.trim()) {
      throw new TypeError('SessionToolRegistry requires a non-empty sessionId')
    }
    this.sessionId = sessionId
    this.rootCtx = rootCtx
    this.manifestStore = manifestStore ?? new SessionToolManifestStore()
    this.coreAnchorToolName = coreAnchorToolName
    this.onReleaseRef = typeof onReleaseRef === 'function' ? onReleaseRef : null
    this.state = SESSION_STATES.CREATED
    this.handles = new Map()
    this.lastActivityAt = Date.now()
    this.manifestStore.save(this.sessionId, this.state, [])
  }

  /**
   * Mounts a tool/plugin strictly on the session's `agentCtx` (never `rootCtx`).
   */
  async mount(spec, agentCtx) {
    if (!spec || typeof spec.toolId !== 'string' || !spec.toolId.trim()) {
      throw new TypeError('ScopedToolSpec requires a valid toolId')
    }
    if (!agentCtx || typeof agentCtx !== 'object') {
      throw new TypeError('mount() requires a valid session-scoped agentCtx')
    }
    if (this.rootCtx && agentCtx === this.rootCtx) {
      throw new Error(
        `Scope violation (DSH #10348): refusing to mount dynamic tool "${spec.toolId}" on rootCtx; pass session agentCtx instead.`,
      )
    }
    if (this.state === SESSION_STATES.ARCHIVED) {
      throw new Error(`Cannot mount tool "${spec.toolId}" on archived session "${this.sessionId}".`)
    }

    if (this.handles.has(spec.toolId)) {
      const existing = this.handles.get(spec.toolId)
      existing.lastUsedAt = Date.now()
      this.lastActivityAt = existing.lastUsedAt
      return existing
    }

    let fiber = null
    if (typeof agentCtx.plugin === 'function' && spec.plugin) {
      fiber = await agentCtx.plugin(spec.plugin, {
        ...(spec.config ?? {}),
        sessionId: this.sessionId,
      })
    } else if (typeof spec.activate === 'function') {
      fiber = await spec.activate(agentCtx, this.sessionId)
    }

    const now = Date.now()
    const handle = {
      toolId: spec.toolId,
      name: spec.name ?? spec.toolId,
      description: spec.description ?? '',
      inputSchema: spec.inputSchema ?? { type: 'object', properties: {} },
      source: spec.source ?? 'session-dynamic',
      packageRef: spec.packageRef ?? null,
      core: Boolean(spec.core),
      deferLoading: spec.core ? false : (spec.deferLoading !== false),
      mountedAt: now,
      lastUsedAt: now,
      fiber,
    }
    this.handles.set(spec.toolId, handle)
    this.state = SESSION_STATES.ACTIVE
    this.lastActivityAt = now
    this.#persistManifest()
    return handle
  }

  async unmount(toolId, reason = 'user') {
    const handle = this.handles.get(toolId)
    if (!handle) return false
    await this.#disposeHandle(handle)
    this.handles.delete(toolId)
    if (handle.packageRef && this.onReleaseRef) {
      await this.onReleaseRef(handle.packageRef, this.sessionId, reason)
    }
    this.#persistManifest()
    return true
  }

  /**
   * Hibernates non-core tool fibers to reclaim V8 heap & listeners while
   * preserving a lightweight manifest for transparent rehydration.
   */
  async hibernate() {
    if (this.state === SESSION_STATES.ARCHIVED) return null
    const snapshot = this.#serializeManifest()
    for (const [toolId, handle] of Array.from(this.handles.entries())) {
      if (handle.core) continue
      await this.#disposeHandle(handle)
      this.handles.delete(toolId)
    }
    this.state = SESSION_STATES.HIBERNATED
    return this.manifestStore.save(this.sessionId, this.state, snapshot)
  }

  /**
   * Rehydrates previously hibernated tools onto a fresh `agentCtx`.
   */
  async rehydrate(agentCtx, resolveSpec) {
    if (this.state === SESSION_STATES.ARCHIVED) {
      throw new Error(`Cannot rehydrate archived session "${this.sessionId}".`)
    }
    const persisted = this.manifestStore.load(this.sessionId)
    const entries = persisted?.tools ?? []
    let restored = 0
    for (const entry of entries) {
      if (this.handles.has(entry.toolId)) continue
      const spec = typeof resolveSpec === 'function' ? await resolveSpec(entry) : entry
      if (!spec) continue
      await this.mount(spec, agentCtx)
      restored += 1
    }
    this.state = SESSION_STATES.ACTIVE
    this.lastActivityAt = Date.now()
    this.#persistManifest()
    return restored
  }

  /**
   * Archives the session: disposes ALL tool fibers (including core), releases
   * package ref counts, and deletes persisted manifest.
   */
  async archive() {
    let disposedCount = 0
    for (const handle of this.handles.values()) {
      await this.#disposeHandle(handle)
      disposedCount += 1
      if (handle.packageRef && this.onReleaseRef) {
        await this.onReleaseRef(handle.packageRef, this.sessionId, 'archive')
      }
    }
    this.handles.clear()
    this.state = SESSION_STATES.ARCHIVED
    this.manifestStore.delete(this.sessionId)
    return disposedCount
  }

  /**
   * Returns tool schemas visible strictly to THIS session, guaranteeing
   * DSH #10163 compliance (at least one tool with `defer_loading: false`).
   */
  listVisibleSchemas() {
    const schemas = []
    for (const handle of this.handles.values()) {
      schemas.push({
        name: handle.name,
        description: handle.description,
        input_schema: handle.inputSchema,
        defer_loading: Boolean(handle.deferLoading),
      })
    }
    if (schemas.length > 0 && schemas.every((s) => s.defer_loading === true)) {
      const anchor = schemas.find((s) => s.name === this.coreAnchorToolName) ?? schemas[0]
      anchor.defer_loading = false
    }
    return schemas
  }

  get activeFiberCount() {
    return this.handles.size
  }

  async #disposeHandle(handle) {
    try {
      if (handle?.fiber && typeof handle.fiber.dispose === 'function') {
        await handle.fiber.dispose()
      } else if (typeof handle?.fiber === 'function') {
        await handle.fiber()
      }
    } catch {
      // Disposal must not leave zombie entries in the session map.
    }
  }

  #serializeManifest() {
    return Array.from(this.handles.values()).map((h) => ({
      toolId: h.toolId,
      name: h.name,
      description: h.description,
      source: h.source,
      packageRef: h.packageRef,
      core: h.core,
      deferLoading: h.deferLoading,
    }))
  }

  #persistManifest() {
    this.manifestStore.save(this.sessionId, this.state, this.#serializeManifest())
  }
}

export class SessionLifecycleManager {
  constructor({ rootCtx = null, manifestStore = null, onReleaseRef = null } = {}) {
    this.rootCtx = rootCtx
    this.manifestStore = manifestStore ?? new SessionToolManifestStore()
    this.onReleaseRef = onReleaseRef
    this.sessions = new Map()
    this.foregroundSessionId = null
  }

  getOrCreate(sessionId) {
    let reg = this.sessions.get(sessionId)
    if (!reg) {
      reg = new SessionToolRegistry({
        sessionId,
        rootCtx: this.rootCtx,
        manifestStore: this.manifestStore,
        onReleaseRef: this.onReleaseRef,
      })
      this.sessions.set(sessionId, reg)
    }
    return reg
  }

  setForeground(sessionId) {
    this.foregroundSessionId = sessionId
    const reg = this.sessions.get(sessionId)
    if (reg) reg.lastActivityAt = Date.now()
  }

  /**
   * Hibernates background sessions that have been idle longer than `idleMs`
   * (or immediately when `force = true` under memory pressure).
   */
  async hibernateIdle({ idleMs = 120_000, force = false, preserveSessionIds = [] } = {}) {
    const keep = new Set(preserveSessionIds)
    if (this.foregroundSessionId) keep.add(this.foregroundSessionId)
    const now = Date.now()
    const hibernated = []
    for (const [sid, reg] of this.sessions.entries()) {
      if (keep.has(sid)) continue
      if (reg.state !== SESSION_STATES.ACTIVE) continue
      if (!force && now - reg.lastActivityAt < idleMs) continue
      await reg.hibernate()
      hibernated.push(sid)
    }
    return hibernated
  }

  async archiveSession(sessionId) {
    const reg = this.sessions.get(sessionId)
    if (!reg) return 0
    const disposed = await reg.archive()
    this.sessions.delete(sessionId)
    if (this.foregroundSessionId === sessionId) this.foregroundSessionId = null
    return disposed
  }

  getStats() {
    let activeFibers = 0
    let hibernatedSessions = 0
    for (const reg of this.sessions.values()) {
      activeFibers += reg.activeFiberCount
      if (reg.state === SESSION_STATES.HIBERNATED) hibernatedSessions += 1
    }
    return {
      totalSessions: this.sessions.size,
      activeFibers,
      hibernatedSessions,
      foregroundSessionId: this.foregroundSessionId,
    }
  }
}
