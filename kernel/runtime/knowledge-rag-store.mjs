/**
 * Batch 2 — Feature 2: Long-Term Memory Timeline & Local Document RAG Knowledge Base
 *
 * - Long-term memories with source attribution, session linkage, edit/forget lifecycle,
 *   and chronological timeline (created / updated / forgotten).
 * - Local RAG knowledge base for Markdown / PDF-extracted text / plain text with
 *   overlapping chunking and lexical relevance scoring for grounded citations.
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

function tokenize(text) {
  return String(text ?? '')
    .toLowerCase()
    .split(/[^a-z0-9\u4e00-\u9fff]+/u)
    .filter((t) => t.length >= 2 || /[\u4e00-\u9fff]/u.test(t))
}

export function chunkDocument(content, { chunkSize = 480, overlap = 80 } = {}) {
  const clean = String(content ?? '').replace(/\r\n/g, '\n').trim()
  if (!clean) return []
  const chunks = []
  let offset = 0
  let index = 0
  while (offset < clean.length) {
    const slice = clean.slice(offset, offset + chunkSize).trim()
    if (slice) {
      chunks.push({ index: index++, text: slice })
    }
    if (offset + chunkSize >= clean.length) break
    offset += Math.max(1, chunkSize - overlap)
  }
  return chunks
}

export class KnowledgeRagStore {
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

    if (this.db) this.#initSqlSchema()
    else this.state = this.#loadFallbackState()
  }

  #initSqlSchema() {
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS long_term_memories (
        id TEXT PRIMARY KEY,
        bot_id TEXT NOT NULL,
        session_id TEXT,
        title TEXT NOT NULL,
        content TEXT NOT NULL,
        source_label TEXT NOT NULL DEFAULT '对话沉淀',
        status TEXT NOT NULL DEFAULT 'active',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS memory_timeline_events (
        id TEXT PRIMARY KEY,
        memory_id TEXT NOT NULL,
        bot_id TEXT NOT NULL,
        event_type TEXT NOT NULL,
        summary TEXT NOT NULL,
        session_id TEXT,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS kb_documents (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        kind TEXT NOT NULL,
        session_id TEXT,
        chunk_count INTEGER NOT NULL DEFAULT 0,
        byte_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS kb_chunks (
        id TEXT PRIMARY KEY,
        doc_id TEXT NOT NULL,
        chunk_index INTEGER NOT NULL,
        text TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_kb_chunks_doc ON kb_chunks(doc_id, chunk_index);
    `)
  }

  #fallbackPath() {
    return this.filePath ? `${this.filePath}.knowledge.json` : null
  }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    return { memories: [], timeline: [], documents: [], chunks: [] }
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
    if (this.ownsDb && this.db && typeof this.db.close === 'function') this.db.close()
    else if (!this.db) this.#saveFallbackState()
  }

  // MARK: Long-Term Memory + Timeline
  addMemory({ id = randomUUID(), botId = 'main', sessionId = null, title, content, sourceLabel = '对话沉淀' }) {
    const now = Date.now()
    const rec = {
      id,
      botId: String(botId),
      sessionId: sessionId ? String(sessionId) : null,
      title: String(title || '未命名记忆'),
      content: String(content || ''),
      sourceLabel: String(sourceLabel || '对话沉淀'),
      status: 'active',
      createdAt: now,
      updatedAt: now,
    }
    if (this.db) {
      this.db.prepare(`
        INSERT INTO long_term_memories (id, bot_id, session_id, title, content, source_label, status, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, 'active', ?, ?)
      `).run(rec.id, rec.botId, rec.sessionId, rec.title, rec.content, rec.sourceLabel, now, now)
    } else {
      this.state.memories.push(rec)
    }
    this.#recordTimeline({ memoryId: rec.id, botId: rec.botId, eventType: 'created', summary: `新增记忆：${rec.title}`, sessionId: rec.sessionId })
    return rec
  }

  updateMemory({ id, title, content }) {
    const now = Date.now()
    const existing = this.listMemories({ includeForgotten: true }).find((m) => m.id === id)
    if (!existing) throw new Error(`Memory ${id} not found`)
    const nextTitle = title !== undefined ? String(title) : existing.title
    const nextContent = content !== undefined ? String(content) : existing.content
    if (this.db) {
      this.db.prepare('UPDATE long_term_memories SET title = ?, content = ?, updated_at = ? WHERE id = ?').run(nextTitle, nextContent, now, id)
    } else {
      const m = this.state.memories.find((x) => x.id === id)
      if (m) {
        m.title = nextTitle
        m.content = nextContent
        m.updatedAt = now
      }
    }
    this.#recordTimeline({ memoryId: id, botId: existing.botId, eventType: 'updated', summary: `更新记忆：${nextTitle}`, sessionId: existing.sessionId })
    return { ...existing, title: nextTitle, content: nextContent, updatedAt: now }
  }

  forgetMemory(id, reason = '用户手动遗忘') {
    const now = Date.now()
    const existing = this.listMemories({ includeForgotten: true }).find((m) => m.id === id)
    if (!existing) return false
    if (this.db) {
      this.db.prepare("UPDATE long_term_memories SET status = 'forgotten', updated_at = ? WHERE id = ?").run(now, id)
    } else {
      const m = this.state.memories.find((x) => x.id === id)
      if (m) { m.status = 'forgotten'; m.updatedAt = now }
    }
    this.#recordTimeline({ memoryId: id, botId: existing.botId, eventType: 'forgotten', summary: `遗忘记忆：${existing.title}（${reason}）`, sessionId: existing.sessionId })
    return true
  }

  listMemories({ botId = undefined, includeForgotten = false } = {}) {
    const rows = this.db
      ? this.db.prepare(`
          SELECT id, bot_id AS botId, session_id AS sessionId, title, content, source_label AS sourceLabel, status,
            created_at AS createdAt, updated_at AS updatedAt
          FROM long_term_memories ORDER BY updated_at DESC
        `).all()
      : [...this.state.memories].sort((a, b) => b.updatedAt - a.updatedAt)
    return rows
      .filter((m) => (botId ? m.botId === botId : true))
      .filter((m) => (includeForgotten ? true : m.status === 'active'))
  }

  getTimeline({ botId = undefined, limit = 50 } = {}) {
    const rows = this.db
      ? this.db.prepare(`
          SELECT id, memory_id AS memoryId, bot_id AS botId, event_type AS eventType, summary, session_id AS sessionId, created_at AS createdAt
          FROM memory_timeline_events ORDER BY created_at DESC LIMIT ?
        `).all(limit)
      : [...this.state.timeline].sort((a, b) => b.createdAt - a.createdAt).slice(0, limit)
    return rows.filter((e) => (botId ? e.botId === botId : true))
  }

  #recordTimeline({ memoryId, botId, eventType, summary, sessionId }) {
    const ev = { id: randomUUID(), memoryId, botId, eventType, summary, sessionId: sessionId ?? null, createdAt: Date.now() }
    if (this.db) {
      this.db.prepare(`
        INSERT INTO memory_timeline_events (id, memory_id, bot_id, event_type, summary, session_id, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(ev.id, ev.memoryId, ev.botId, ev.eventType, ev.summary, ev.sessionId, ev.createdAt)
    } else {
      this.state.timeline.push(ev)
      this.#saveFallbackState()
    }
  }

  // MARK: Knowledge Base RAG
  ingestDocument({ id = randomUUID(), title, kind = 'markdown', content, sessionId = null }) {
    const cleanTitle = String(title ?? '').trim()
    if (!cleanTitle) throw new Error('Document title is required')
    const chunks = chunkDocument(content)
    const byteCount = Buffer.byteLength(String(content ?? ''), 'utf8')
    const now = Date.now()
    const doc = { id, title: cleanTitle, kind: String(kind), sessionId, chunkCount: chunks.length, byteCount, createdAt: now }

    if (this.db) {
      this.db.prepare(`
        INSERT INTO kb_documents (id, title, kind, session_id, chunk_count, byte_count, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(doc.id, doc.title, doc.kind, doc.sessionId, doc.chunkCount, doc.byteCount, now)
      const ins = this.db.prepare('INSERT INTO kb_chunks (id, doc_id, chunk_index, text) VALUES (?, ?, ?, ?)')
      for (const ch of chunks) ins.run(randomUUID(), doc.id, ch.index, ch.text)
    } else {
      this.state.documents.push(doc)
      for (const ch of chunks) this.state.chunks.push({ id: randomUUID(), docId: doc.id, chunkIndex: ch.index, text: ch.text })
      this.#saveFallbackState()
    }
    return doc
  }

  listDocuments() {
    if (this.db) {
      return this.db.prepare(`
        SELECT id, title, kind, session_id AS sessionId, chunk_count AS chunkCount, byte_count AS byteCount, created_at AS createdAt
        FROM kb_documents ORDER BY created_at DESC
      `).all()
    }
    return [...this.state.documents].sort((a, b) => b.createdAt - a.createdAt)
  }

  deleteDocument(docId) {
    if (this.db) {
      this.db.prepare('DELETE FROM kb_chunks WHERE doc_id = ?').run(docId)
      return this.db.prepare('DELETE FROM kb_documents WHERE id = ?').run(docId).changes > 0
    }
    const before = this.state.documents.length
    this.state.documents = this.state.documents.filter((d) => d.id !== docId)
    this.state.chunks = this.state.chunks.filter((c) => c.docId !== docId)
    this.#saveFallbackState()
    return this.state.documents.length < before
  }

  queryKnowledge({ query = '', topK = 5 } = {}) {
    const qTokens = tokenize(query)
    if (qTokens.length === 0) return []
    const docs = new Map(this.listDocuments().map((d) => [d.id, d]))
    const chunks = this.db
      ? this.db.prepare('SELECT id, doc_id AS docId, chunk_index AS chunkIndex, text FROM kb_chunks').all()
      : this.state.chunks

    const scored = []
    for (const ch of chunks) {
      const lower = ch.text.toLowerCase()
      let score = 0
      for (const tok of qTokens) {
        if (lower.includes(tok)) score += 1
      }
      if (score > 0) {
        const doc = docs.get(ch.docId)
        scored.push({
          docId: ch.docId,
          title: doc?.title ?? ch.docId,
          kind: doc?.kind ?? 'text',
          chunkIndex: ch.chunkIndex,
          score,
          excerpt: ch.text.slice(0, 260),
        })
      }
    }
    return scored.sort((a, b) => b.score - a.score || a.chunkIndex - b.chunkIndex).slice(0, topK)
  }
}
