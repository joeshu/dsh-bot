/**
 * Batch 1 — Feature 1: Session Organizer, Full-Text Search, Export (Markdown/HTML-PDF),
 * Message Edit-Regenerate Versioning, and Conversation Branch Tree Store.
 *
 * Uses built-in `node:sqlite` (`DatabaseSync`) on NodeMobile 24.22.3+ / Node 22.5+,
 * with an atomic JSON file persistence fallback on Node 18/20 lightweight CI runners.
 */

import { randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import path from 'node:path'

let DatabaseSync = null
try {
  ({ DatabaseSync } = await import('node:sqlite'))
} catch {
  DatabaseSync = null
}

function escapeHtml(text) {
  return String(text ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
}

function findHighlightRanges(text, query) {
  const haystack = String(text ?? '')
  const needle = String(query ?? '').trim().toLowerCase()
  if (!needle) return []
  const lower = haystack.toLowerCase()
  const ranges = []
  let pos = 0
  while (pos < lower.length && ranges.length < 10) {
    const idx = lower.indexOf(needle, pos)
    if (idx === -1) break
    ranges.push({ start: idx, end: idx + needle.length })
    pos = idx + needle.length
  }
  return ranges
}

export class SessionOrganizerStore {
  constructor(dbOrPath = ':memory:') {
    this.filePath = typeof dbOrPath === 'string' && dbOrPath !== ':memory:' ? dbOrPath : null
    if (dbOrPath && typeof dbOrPath === 'object' && typeof dbOrPath.prepare === 'function') {
      this.db = dbOrPath
      this.ownsDb = false
    } else if (DatabaseSync) {
      this.db = new DatabaseSync(typeof dbOrPath === 'string' ? dbOrPath : ':memory:')
      this.ownsDb = true
    } else {
      this.db = null
      this.ownsDb = false
    }

    if (this.db) {
      this.#initSqlSchema()
    } else {
      this.state = this.#loadFallbackState()
    }
  }

  #initSqlSchema() {
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS session_folders (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        icon TEXT NOT NULL DEFAULT 'folder.fill',
        color TEXT NOT NULL DEFAULT '#2563EB',
        sort_order INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS session_meta (
        session_id TEXT PRIMARY KEY,
        title TEXT NOT NULL DEFAULT '',
        folder_id TEXT,
        tags_json TEXT NOT NULL DEFAULT '[]',
        parent_session_id TEXT,
        fork_message_id TEXT,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS session_messages_index (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL,
        seq INTEGER NOT NULL,
        role TEXT NOT NULL,
        content TEXT NOT NULL,
        tool_calls_json TEXT NOT NULL DEFAULT '[]',
        version_group_id TEXT NOT NULL,
        version_index INTEGER NOT NULL DEFAULT 0,
        is_active INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_sess_msg_session_seq
        ON session_messages_index(session_id, seq, is_active);
      CREATE INDEX IF NOT EXISTS idx_sess_msg_vgroup
        ON session_messages_index(session_id, version_group_id, version_index);
    `)
  }

  #fallbackPath() {
    return this.filePath ? `${this.filePath}.organizer.json` : null
  }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try {
        return JSON.parse(readFileSync(p, 'utf8'))
      } catch {}
    }
    return { folders: [], sessions: [], messages: [] }
  }

  #saveFallbackState() {
    const p = this.#fallbackPath()
    if (!p) return
    mkdirSync(path.dirname(p), { recursive: true })
    const tmp = `${p}.tmp.${process.pid}`
    writeFileSync(tmp, JSON.stringify(this.state), 'utf8')
    renameSync(tmp, p)
  }

  close() {
    if (this.ownsDb && this.db && typeof this.db.close === 'function') {
      this.db.close()
    } else if (!this.db) {
      this.#saveFallbackState()
    }
  }

  createFolder({ id = randomUUID(), name, icon = 'folder.fill', color = '#2563EB', sortOrder = 0 }) {
    const cleanName = String(name ?? '').trim()
    if (!cleanName) throw new Error('Folder name is required')
    const now = Date.now()
    const record = { id, name: cleanName, icon, color, sortOrder, createdAt: now }
    if (this.db) {
      this.db.prepare(`
        INSERT INTO session_folders (id, name, icon, color, sort_order, created_at)
        VALUES (?, ?, ?, ?, ?, ?)
      `).run(id, cleanName, icon, color, sortOrder, now)
    } else {
      this.state.folders.push(record)
      this.#saveFallbackState()
    }
    return record
  }

  listFolders() {
    if (this.db) {
      return this.db.prepare(
        'SELECT id, name, icon, color, sort_order AS sortOrder, created_at AS createdAt FROM session_folders ORDER BY sort_order ASC, created_at ASC',
      ).all()
    }
    return [...this.state.folders].sort((a, b) => (a.sortOrder - b.sortOrder) || (a.createdAt - b.createdAt))
  }

  deleteFolder(folderId) {
    if (this.db) {
      this.db.prepare('UPDATE session_meta SET folder_id = NULL WHERE folder_id = ?').run(folderId)
      return this.db.prepare('DELETE FROM session_folders WHERE id = ?').run(folderId).changes > 0
    }
    for (const s of this.state.sessions) {
      if (s.folderId === folderId) s.folderId = null
    }
    const before = this.state.folders.length
    this.state.folders = this.state.folders.filter((f) => f.id !== folderId)
    this.#saveFallbackState()
    return this.state.folders.length < before
  }

  upsertSessionMeta({ sessionId, title = '', folderId = null, tags = [], parentSessionId = null, forkMessageId = null }) {
    if (!sessionId) throw new Error('sessionId is required')
    const cleanTags = Array.from(new Set((Array.isArray(tags) ? tags : []).map((t) => String(t).trim()).filter(Boolean)))
    const now = Date.now()
    if (this.db) {
      this.db.prepare(`
        INSERT INTO session_meta (session_id, title, folder_id, tags_json, parent_session_id, fork_message_id, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(session_id) DO UPDATE SET
          title = COALESCE(NULLIF(excluded.title, ''), session_meta.title),
          folder_id = excluded.folder_id,
          tags_json = excluded.tags_json,
          parent_session_id = COALESCE(excluded.parent_session_id, session_meta.parent_session_id),
          fork_message_id = COALESCE(excluded.fork_message_id, session_meta.fork_message_id),
          updated_at = excluded.updated_at
      `).run(sessionId, String(title), folderId, JSON.stringify(cleanTags), parentSessionId, forkMessageId, now)
      return this.getSessionMeta(sessionId)
    }
    const existing = this.state.sessions.find((s) => s.sessionId === sessionId)
    if (existing) {
      if (title) existing.title = String(title)
      existing.folderId = folderId
      existing.tags = cleanTags
      if (parentSessionId) existing.parentSessionId = parentSessionId
      if (forkMessageId) existing.forkMessageId = forkMessageId
      existing.updatedAt = now
    } else {
      this.state.sessions.push({
        sessionId,
        title: String(title),
        folderId,
        tags: cleanTags,
        parentSessionId,
        forkMessageId,
        updatedAt: now,
      })
    }
    this.#saveFallbackState()
    return this.getSessionMeta(sessionId)
  }

  getSessionMeta(sessionId) {
    if (this.db) {
      const row = this.db.prepare('SELECT * FROM session_meta WHERE session_id = ?').get(sessionId)
      if (!row) return null
      return {
        sessionId: row.session_id,
        title: row.title,
        folderId: row.folder_id,
        tags: JSON.parse(row.tags_json),
        parentSessionId: row.parent_session_id,
        forkMessageId: row.fork_message_id,
        updatedAt: row.updated_at,
      }
    }
    return this.state.sessions.find((s) => s.sessionId === sessionId) ?? null
  }

  assignFolder(sessionId, folderId) {
    const existing = this.getSessionMeta(sessionId) ?? { sessionId, title: sessionId, tags: [] }
    return this.upsertSessionMeta({ ...existing, folderId })
  }

  setTags(sessionId, tags) {
    const existing = this.getSessionMeta(sessionId) ?? { sessionId, title: sessionId, folderId: null }
    return this.upsertSessionMeta({ ...existing, tags })
  }

  listSessions({ folderId = undefined, tag = undefined } = {}) {
    const rows = this.db
      ? this.db.prepare('SELECT * FROM session_meta ORDER BY updated_at DESC').all().map((r) => ({
          sessionId: r.session_id,
          title: r.title,
          folderId: r.folder_id,
          tags: JSON.parse(r.tags_json),
          parentSessionId: r.parent_session_id,
          forkMessageId: r.fork_message_id,
          updatedAt: r.updated_at,
        }))
      : [...this.state.sessions].sort((a, b) => b.updatedAt - a.updatedAt)

    return rows
      .filter((s) => (folderId === undefined ? true : s.folderId === folderId))
      .filter((s) => (!tag ? true : s.tags.includes(tag)))
  }

  indexMessage({
    id = randomUUID(),
    sessionId,
    seq,
    role,
    content,
    toolCalls = [],
    versionGroupId = null,
    versionIndex = 0,
    isActive = true,
  }) {
    const now = Date.now()
    const vGroup = versionGroupId ?? id
    const rec = {
      id,
      sessionId,
      seq,
      role,
      content: String(content ?? ''),
      toolCalls,
      versionGroupId: vGroup,
      versionIndex,
      isActive: Boolean(isActive),
      createdAt: now,
    }
    if (this.db) {
      this.db.prepare(`
        INSERT OR REPLACE INTO session_messages_index
          (id, session_id, seq, role, content, tool_calls_json, version_group_id, version_index, is_active, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).run(id, sessionId, seq, role, rec.content, JSON.stringify(toolCalls), vGroup, versionIndex, isActive ? 1 : 0, now)
    } else {
      this.state.messages = this.state.messages.filter((m) => m.id !== id)
      this.state.messages.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  searchSessions({ query = '', folderId = undefined, tag = undefined, limit = 30 } = {}) {
    const needle = String(query ?? '').trim()
    if (!needle) return []
    const lowerNeedle = needle.toLowerCase()
    const hits = []
    const sessions = this.listSessions({ folderId, tag })
    const allowedIds = new Set(sessions.map((s) => s.sessionId))
    const byId = new Map(sessions.map((s) => [s.sessionId, s]))

    for (const s of sessions) {
      if ((s.title ?? '').toLowerCase().includes(lowerNeedle)) {
        hits.push({
          sessionId: s.sessionId,
          title: s.title,
          matchKind: 'title',
          sequence: 0,
          snippet: s.title,
          highlightRanges: findHighlightRanges(s.title, needle),
        })
      }
    }

    const activeMsgs = this.db
      ? this.db.prepare(`
          SELECT id, session_id AS sessionId, seq, role, content
          FROM session_messages_index
          WHERE is_active = 1 AND LOWER(content) LIKE ?
          ORDER BY created_at DESC LIMIT ?
        `).all(`%${lowerNeedle}%`, limit * 2)
      : this.state.messages
          .filter((m) => m.isActive && m.content.toLowerCase().includes(lowerNeedle))
          .sort((a, b) => b.createdAt - a.createdAt)

    for (const m of activeMsgs) {
      if ((folderId !== undefined || tag) && !allowedIds.has(m.sessionId)) continue
      const idx = m.content.toLowerCase().indexOf(lowerNeedle)
      const start = Math.max(0, idx - 32)
      const snippet = m.content.slice(start, start + 140)
      hits.push({
        sessionId: m.sessionId,
        title: byId.get(m.sessionId)?.title || m.sessionId,
        matchKind: 'message',
        messageId: m.id,
        sequence: m.seq,
        role: m.role,
        snippet,
        highlightRanges: findHighlightRanges(snippet, needle),
      })
    }
    return hits.slice(0, limit)
  }

  editMessageAndCreateVersion({ sessionId, messageId, newContent }) {
    const orig = this.db
      ? this.db.prepare('SELECT * FROM session_messages_index WHERE session_id = ? AND id = ?').get(sessionId, messageId)
      : this.state.messages.find((m) => m.sessionId === sessionId && m.id === messageId)
    if (!orig) throw new Error(`Message ${messageId} not found in session ${sessionId}`)

    const vGroup = orig.version_group_id ?? orig.versionGroupId
    const toolCalls = orig.tool_calls_json ? JSON.parse(orig.tool_calls_json) : (orig.toolCalls ?? [])
    const existingVersions = this.listMessageVersions(sessionId, vGroup)
    const nextIdx = existingVersions.reduce((acc, v) => Math.max(acc, v.versionIndex), -1) + 1

    if (this.db) {
      this.db.prepare('UPDATE session_messages_index SET is_active = 0 WHERE session_id = ? AND version_group_id = ?').run(sessionId, vGroup)
    } else {
      for (const m of this.state.messages) {
        if (m.sessionId === sessionId && m.versionGroupId === vGroup) m.isActive = false
      }
    }

    return this.indexMessage({
      id: randomUUID(),
      sessionId,
      seq: orig.seq,
      role: orig.role,
      content: newContent,
      toolCalls,
      versionGroupId: vGroup,
      versionIndex: nextIdx,
      isActive: true,
    })
  }

  switchMessageVersion({ sessionId, versionGroupId, versionIndex }) {
    const versions = this.listMessageVersions(sessionId, versionGroupId)
    const target = versions.find((v) => v.versionIndex === versionIndex)
    if (!target) throw new Error(`Version ${versionIndex} not found for group ${versionGroupId}`)
    if (this.db) {
      this.db.prepare('UPDATE session_messages_index SET is_active = 0 WHERE session_id = ? AND version_group_id = ?').run(sessionId, versionGroupId)
      this.db.prepare('UPDATE session_messages_index SET is_active = 1 WHERE id = ?').run(target.id)
    } else {
      for (const m of this.state.messages) {
        if (m.sessionId === sessionId && m.versionGroupId === versionGroupId) {
          m.isActive = (m.id === target.id)
        }
      }
      this.#saveFallbackState()
    }
    return { id: target.id, versionGroupId, versionIndex, content: target.content }
  }

  listMessageVersions(sessionId, versionGroupId) {
    if (this.db) {
      return this.db.prepare(`
        SELECT id, seq, role, content, version_index AS versionIndex, is_active AS isActive, created_at AS createdAt
        FROM session_messages_index
        WHERE session_id = ? AND version_group_id = ?
        ORDER BY version_index ASC
      `).all(sessionId, versionGroupId).map((r) => ({ ...r, isActive: Boolean(r.isActive) }))
    }
    return this.state.messages
      .filter((m) => m.sessionId === sessionId && m.versionGroupId === versionGroupId)
      .sort((a, b) => a.versionIndex - b.versionIndex)
      .map((m) => ({
        id: m.id,
        seq: m.seq,
        role: m.role,
        content: m.content,
        versionIndex: m.versionIndex,
        isActive: Boolean(m.isActive),
        createdAt: m.createdAt,
      }))
  }

  forkSession({ sourceSessionId, fromMessageId, newSessionId = `branch-${randomUUID().slice(0, 8)}`, title = '' }) {
    const anchor = this.db
      ? this.db.prepare('SELECT * FROM session_messages_index WHERE session_id = ? AND id = ?').get(sourceSessionId, fromMessageId)
      : this.state.messages.find((m) => m.sessionId === sourceSessionId && m.id === fromMessageId)
    if (!anchor) throw new Error(`Fork anchor message ${fromMessageId} not found in ${sourceSessionId}`)

    const sourceMeta = this.getSessionMeta(sourceSessionId)
    const branchTitle = title || `${sourceMeta?.title || sourceSessionId} · 分支`
    this.upsertSessionMeta({
      sessionId: newSessionId,
      title: branchTitle,
      folderId: sourceMeta?.folderId ?? null,
      tags: sourceMeta?.tags ?? [],
      parentSessionId: sourceSessionId,
      forkMessageId: fromMessageId,
    })

    const upstreamMsgs = this.db
      ? this.db.prepare(`
          SELECT * FROM session_messages_index
          WHERE session_id = ? AND is_active = 1 AND seq <= ?
          ORDER BY seq ASC
        `).all(sourceSessionId, anchor.seq)
      : this.state.messages
          .filter((m) => m.sessionId === sourceSessionId && m.isActive && m.seq <= anchor.seq)
          .sort((a, b) => a.seq - b.seq)

    for (const msg of upstreamMsgs) {
      this.indexMessage({
        id: randomUUID(),
        sessionId: newSessionId,
        seq: msg.seq,
        role: msg.role,
        content: msg.content,
        toolCalls: msg.tool_calls_json ? JSON.parse(msg.tool_calls_json) : (msg.toolCalls ?? []),
        versionIndex: 0,
        isActive: true,
      })
    }

    return {
      newSessionId,
      parentSessionId: sourceSessionId,
      forkMessageId: fromMessageId,
      copiedMessages: upstreamMsgs.length,
      title: branchTitle,
    }
  }

  getBranchTree(rootSessionId) {
    const all = this.listSessions()
    const byId = new Map(all.map((s) => [s.sessionId, s]))
    let rootId = rootSessionId
    const visited = new Set()
    while (byId.get(rootId)?.parentSessionId && !visited.has(rootId)) {
      visited.add(rootId)
      rootId = byId.get(rootId).parentSessionId
    }
    const buildNode = (sid) => {
      const meta = byId.get(sid) ?? { sessionId: sid, title: sid, forkMessageId: null }
      return {
        sessionId: sid,
        title: meta.title || sid,
        forkMessageId: meta.forkMessageId ?? null,
        children: all.filter((s) => s.parentSessionId === sid).map((c) => buildNode(c.sessionId)),
      }
    }
    return buildNode(rootId)
  }

  exportSession(sessionId, { format = 'markdown', includeToolCalls = true } = {}) {
    const meta = this.getSessionMeta(sessionId) ?? { sessionId, title: sessionId, tags: [] }
    const messages = this.db
      ? this.db.prepare('SELECT * FROM session_messages_index WHERE session_id = ? AND is_active = 1 ORDER BY seq ASC').all(sessionId)
      : this.state.messages.filter((m) => m.sessionId === sessionId && m.isActive).sort((a, b) => a.seq - b.seq)

    if (format === 'html-pdf') {
      const blocks = messages.map((m) => {
        const tools = includeToolCalls ? (m.tool_calls_json ? JSON.parse(m.tool_calls_json) : (m.toolCalls ?? [])) : []
        const toolHtml = tools.map((t) =>
          `<pre class="tool"><strong>[Tool: ${escapeHtml(t.name)}]</strong>\n${escapeHtml(t.output ?? t.arguments ?? '')}</pre>`,
        ).join('')
        return `<article><h3>${escapeHtml(m.role.toUpperCase())}</h3><p>${escapeHtml(m.content).replace(/\n/g, '<br>')}</p>${toolHtml}</article>`
      }).join('\n')
      return {
        format: 'html-pdf',
        filename: `${sessionId}.pdf`,
        content: `<!DOCTYPE html><html><head><meta charset="utf-8"><title>${escapeHtml(meta.title)}</title><style>body{font-family:-apple-system,sans-serif;padding:28px;color:#0B1120;line-height:1.6}pre.tool{background:#F3F5F8;padding:10px;border-radius:8px;font-family:ui-monospace,monospace;font-size:12px;white-space:pre-wrap}</style></head><body><h1>${escapeHtml(meta.title)}</h1>${blocks}</body></html>`,
      }
    }

    const lines = [`# ${meta.title || sessionId}`, '']
    if (meta.tags?.length) lines.push(`> Tags: ${meta.tags.join(', ')}`, '')
    for (const m of messages) {
      lines.push(`## ${m.role === 'user' ? 'User' : 'Assistant'} (#${m.seq})`, '', m.content, '')
      if (includeToolCalls) {
        const tools = m.tool_calls_json ? JSON.parse(m.tool_calls_json) : (m.toolCalls ?? [])
        for (const t of tools) {
          lines.push('```text', `[Tool: ${t.name}]`, String(t.output ?? t.arguments ?? ''), '```', '')
        }
      }
    }
    return { format: 'markdown', filename: `${sessionId}.md`, content: lines.join('\n') }
  }
}
