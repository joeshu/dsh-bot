/**
 * Batch 3 — Feature 1: Security & Privacy Center Store
 *
 * Tracks where user data lives (SQLite / Keychain / iCloud), logs redacted
 * outbound LLM request previews, manages tool/file/network permission switches
 * and audit trail, and supports full personal-data JSON export & confirmed wipe.
 */

import { randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import path from 'node:path'

let DatabaseSync = null
try { ({ DatabaseSync } = await import('node:sqlite')) } catch { DatabaseSync = null }

const SECRET_PATTERNS = [
  /sk-[A-Za-z0-9_-]{16,}/g,
  /gh[pousr]_[A-Za-z0-9]{20,}/g,
  /AKIA[0-9A-Z]{16}/g,
  /Bearer\s+[A-Za-z0-9._-]{16,}/g,
  /-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g,
]

export function redactSensitiveText(text) {
  let out = String(text ?? '')
  for (const re of SECRET_PATTERNS) out = out.replace(re, '[secret:REDACTED]')
  return out
}

const DEFAULT_PERMISSIONS = Object.freeze({
  toolsEnabled: true,
  workspaceFileWrite: true,
  networkOutbound: true,
  icloudBackupSync: false,
})

export class PrivacyAuditStore {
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
      CREATE TABLE IF NOT EXISTS privacy_permissions (
        key TEXT PRIMARY KEY,
        enabled INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS privacy_outbound_previews (
        id TEXT PRIMARY KEY,
        session_id TEXT NOT NULL,
        provider_id TEXT NOT NULL,
        model TEXT NOT NULL,
        redacted_summary TEXT NOT NULL,
        token_estimate INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS privacy_audit_log (
        id TEXT PRIMARY KEY,
        category TEXT NOT NULL,
        action TEXT NOT NULL,
        detail TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );
    `)
  }

  #fallbackPath() { return this.filePath ? `${this.filePath}.privacy.json` : null }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    return { permissions: { ...DEFAULT_PERMISSIONS }, previews: [], audits: [] }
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

  getDataInventory() {
    return [
      { location: '本地 SQLite (WAL)', contents: '会话记录、文件夹/标签、长期记忆、知识库分块、用量账本、定时任务', encryptedAtRest: 'iOS Data Protection' },
      { location: 'iOS 系统 Keychain', contents: '全部模型厂商 API Key、外部连接器凭证、可选备份包加密口令（绝不落明文库）', encryptedAtRest: 'Hardware Secure Enclave' },
      { location: 'iCloud Drive（仅用户开启）', contents: '用户主动导出的加密/标准备份归档包', encryptedAtRest: this.getPermissions().icloudBackupSync ? '已开启' : '未开启' },
    ]
  }

  getPermissions() {
    if (this.db) {
      const rows = this.db.prepare('SELECT key, enabled FROM privacy_permissions').all()
      const merged = { ...DEFAULT_PERMISSIONS }
      for (const r of rows) merged[r.key] = Boolean(r.enabled)
      return merged
    }
    return { ...DEFAULT_PERMISSIONS, ...this.state.permissions }
  }

  setPermission(key, enabled) {
    if (!(key in DEFAULT_PERMISSIONS)) throw new Error(`Unknown permission key: ${key}`)
    const now = Date.now()
    if (this.db) {
      this.db.prepare(`
        INSERT INTO privacy_permissions (key, enabled, updated_at) VALUES (?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET enabled = excluded.enabled, updated_at = excluded.updated_at
      `).run(key, enabled ? 1 : 0, now)
    } else {
      this.state.permissions[key] = Boolean(enabled)
      this.#saveFallbackState()
    }
    this.recordAudit({ category: 'permission', action: key, detail: enabled ? '已开启' : '已关闭' })
    return this.getPermissions()
  }

  recordOutboundPreview({ sessionId = 'main', providerId = 'deepseek', model = 'deepseek-chat', rawSummary = '', tokenEstimate = 0 }) {
    const rec = {
      id: randomUUID(),
      sessionId: String(sessionId),
      providerId: String(providerId),
      model: String(model),
      redactedSummary: redactSensitiveText(rawSummary).slice(0, 320),
      tokenEstimate: Math.max(0, Math.trunc(Number(tokenEstimate) || 0)),
      createdAt: Date.now(),
    }
    if (this.db) {
      this.db.prepare(`
        INSERT INTO privacy_outbound_previews (id, session_id, provider_id, model, redacted_summary, token_estimate, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      `).run(rec.id, rec.sessionId, rec.providerId, rec.model, rec.redactedSummary, rec.tokenEstimate, rec.createdAt)
    } else {
      this.state.previews.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  listOutboundPreviews(limit = 30) {
    if (this.db) {
      return this.db.prepare(`
        SELECT id, session_id AS sessionId, provider_id AS providerId, model,
          redacted_summary AS redactedSummary, token_estimate AS tokenEstimate, created_at AS createdAt
        FROM privacy_outbound_previews ORDER BY created_at DESC LIMIT ?
      `).all(limit)
    }
    return [...this.state.previews].sort((a, b) => b.createdAt - a.createdAt).slice(0, limit)
  }

  recordAudit({ category = 'general', action, detail = '' }) {
    const rec = {
      id: randomUUID(),
      category: String(category),
      action: String(action),
      detail: redactSensitiveText(detail),
      createdAt: Date.now(),
    }
    if (this.db) {
      this.db.prepare('INSERT INTO privacy_audit_log (id, category, action, detail, created_at) VALUES (?, ?, ?, ?, ?)').run(rec.id, rec.category, rec.action, rec.detail, rec.createdAt)
    } else {
      this.state.audits.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  listAudits(limit = 40) {
    if (this.db) {
      return this.db.prepare('SELECT id, category, action, detail, created_at AS createdAt FROM privacy_audit_log ORDER BY created_at DESC LIMIT ?').all(limit)
    }
    return [...this.state.audits].sort((a, b) => b.createdAt - a.createdAt).slice(0, limit)
  }

  exportPersonalDataJSON({ extraSnapshots = {} } = {}) {
    return JSON.stringify({
      exportedAt: new Date().toISOString(),
      schemaVersion: 1,
      secretsExcluded: true,
      inventory: this.getDataInventory(),
      permissions: this.getPermissions(),
      outboundPreviews: this.listOutboundPreviews(100),
      auditLog: this.listAudits(100),
      ...extraSnapshots,
    }, null, 2)
  }

  clearData({ scope = 'all', confirmPhrase = '' } = {}) {
    if (confirmPhrase !== 'CONFIRM_CLEAR') {
      throw new Error('Destructive data clear requires explicit confirmation (CONFIRM_CLEAR).')
    }
    if (this.db) {
      if (scope === 'all' || scope === 'previews') this.db.prepare('DELETE FROM privacy_outbound_previews').run()
      if (scope === 'all' || scope === 'audits') this.db.prepare('DELETE FROM privacy_audit_log').run()
    } else {
      if (scope === 'all' || scope === 'previews') this.state.previews = []
      if (scope === 'all' || scope === 'audits') this.state.audits = []
      this.#saveFallbackState()
    }
    this.recordAudit({ category: 'wipe', action: `clear:${scope}`, detail: '用户二次确认已清除指定隐私记录' })
    return { cleared: true, scope }
  }
}
