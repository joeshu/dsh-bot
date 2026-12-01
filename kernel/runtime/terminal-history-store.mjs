/**
 * Batch 2 — Feature 1: Multi-Tab iSH Terminal History, Favorites & Workspace File Link Store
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

const FILE_REF_RE = /(?:\/workspace\/[A-Za-z0-9._/@+-]+|(?:^|[\s:'"(])([A-Za-z0-9._-]+\/(?:[A-Za-z0-9._-]+\/)*[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,8}))/g

export function extractWorkspaceFileRefs(outputText = '', workspaceRoot = '/workspace') {
  const text = String(outputText ?? '')
  const found = new Set()
  for (const match of text.matchAll(FILE_REF_RE)) {
    const raw = (match[1] ?? match[0]).trim().replace(/^['"(]+|[)'",.;:]+$/g, '')
    if (!raw || raw.includes('..')) continue
    if (raw.startsWith('/workspace/')) {
      found.add(raw.slice('/workspace/'.length))
    } else if (!raw.startsWith('/')) {
      found.add(raw)
    }
  }
  return Array.from(found).map((rel) => ({
    relativePath: rel,
    workspacePath: `${workspaceRoot.replace(/\/+$/, '')}/${rel}`,
  }))
}

export class TerminalHistoryStore {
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
      CREATE TABLE IF NOT EXISTS terminal_tabs (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        cwd TEXT NOT NULL DEFAULT '/workspace',
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS terminal_command_history (
        id TEXT PRIMARY KEY,
        tab_id TEXT NOT NULL,
        command TEXT NOT NULL,
        cwd TEXT NOT NULL DEFAULT '/workspace',
        exit_code INTEGER,
        is_favorite INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_term_hist_time ON terminal_command_history(created_at DESC);
    `)
    try {
      const cols = this.db.prepare('PRAGMA table_info(terminal_command_history)').all()
      if (Array.isArray(cols) && !cols.some((c) => c?.name === 'exit_code')) {
        this.db.exec('ALTER TABLE terminal_command_history ADD COLUMN exit_code INTEGER')
      }
    } catch {}
  }

  #fallbackPath() {
    return this.filePath ? `${this.filePath}.terminal.json` : null
  }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    return { tabs: [], history: [] }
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

  createTab({ id = randomUUID(), title = 'iSH Shell', cwd = '/workspace' } = {}) {
    const safeCwd = String(cwd || '/workspace').startsWith('/workspace') ? String(cwd) : '/workspace'
    const rec = { id, title: String(title || 'iSH Shell'), cwd: safeCwd, createdAt: Date.now() }
    if (this.db) {
      this.db.prepare('INSERT INTO terminal_tabs (id, title, cwd, created_at) VALUES (?, ?, ?, ?)').run(rec.id, rec.title, rec.cwd, rec.createdAt)
    } else {
      this.state.tabs.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  listTabs() {
    if (this.db) {
      return this.db.prepare('SELECT id, title, cwd, created_at AS createdAt FROM terminal_tabs ORDER BY created_at ASC').all()
    }
    return [...this.state.tabs].sort((a, b) => a.createdAt - b.createdAt)
  }

  updateTabCwd(tabId, cwd) {
    const safeCwd = String(cwd || '/workspace').startsWith('/workspace') ? String(cwd) : '/workspace'
    if (this.db) {
      this.db.prepare('UPDATE terminal_tabs SET cwd = ? WHERE id = ?').run(safeCwd, tabId)
    } else {
      const tab = this.state.tabs.find((t) => t.id === tabId)
      if (tab) tab.cwd = safeCwd
      this.#saveFallbackState()
    }
    return { tabId, cwd: safeCwd }
  }

  closeTab(tabId) {
    if (this.db) {
      return this.db.prepare('DELETE FROM terminal_tabs WHERE id = ?').run(tabId).changes > 0
    }
    const before = this.state.tabs.length
    this.state.tabs = this.state.tabs.filter((t) => t.id !== tabId)
    this.#saveFallbackState()
    return this.state.tabs.length < before
  }

  recordCommand({ tabId = 'default', command, cwd = '/workspace', exitCode = null, isFavorite = false }) {
    const clean = String(command ?? '').trim()
    if (!clean) throw new Error('Command cannot be empty')
    const normalizedExitCode = Number.isInteger(exitCode) ? exitCode : null
    const rec = {
      id: randomUUID(),
      tabId: String(tabId),
      command: clean,
      cwd: String(cwd || '/workspace'),
      exitCode: normalizedExitCode,
      isFavorite: Boolean(isFavorite),
      createdAt: Date.now(),
    }
    if (this.db) {
      this.db.prepare(`
        INSERT INTO terminal_command_history (id, tab_id, command, cwd, exit_code, is_favorite, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(rec.id, rec.tabId, rec.command, rec.cwd, rec.exitCode, rec.isFavorite ? 1 : 0, rec.createdAt)
    } else {
      this.state.history.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  searchHistory({ query = '', favoritesOnly = false, limit = 50 } = {}) {
    const q = String(query ?? '').trim().toLowerCase()
    if (this.db) {
      const where = []
      const params = []
      if (favoritesOnly) where.push('is_favorite = 1')
      if (q) {
        where.push('LOWER(command) LIKE ?')
        params.push(`%${q}%`)
      }
      const sql = `SELECT id, tab_id AS tabId, command, cwd, exit_code AS exitCode, is_favorite AS isFavorite, created_at AS createdAt
        FROM terminal_command_history ${where.length ? 'WHERE ' + where.join(' AND ') : ''}
        ORDER BY created_at DESC LIMIT ?`
      params.push(limit)
      return this.db.prepare(sql).all(...params).map((r) => ({ ...r, isFavorite: Boolean(r.isFavorite) }))
    }
    return [...this.state.history]
      .filter((r) => (!favoritesOnly || r.isFavorite))
      .filter((r) => (!q || r.command.toLowerCase().includes(q)))
      .sort((a, b) => b.createdAt - a.createdAt)
      .slice(0, limit)
  }

  toggleFavorite(historyId, isFavorite) {
    if (this.db) {
      this.db.prepare('UPDATE terminal_command_history SET is_favorite = ? WHERE id = ?').run(isFavorite ? 1 : 0, historyId)
    } else {
      const item = this.state.history.find((h) => h.id === historyId)
      if (item) item.isFavorite = Boolean(isFavorite)
      this.#saveFallbackState()
    }
    return { id: historyId, isFavorite: Boolean(isFavorite) }
  }
}
