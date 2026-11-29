/**
 * Batch 3 — Feature 4: Backup & Restore Manager (Integrity SHA-256 + Optional AES-256-GCM Encryption)
 *
 * Packages sessions, memories, settings, and knowledge base into a single portable
 * `.dsbotbackup` JSON/encrypted envelope, validates version & SHA-256 integrity before
 * restore, previews what will be overwritten, and records backup history.
 *
 * SECURITY: Optional encryption passphrase is never stored in backup history; on iOS
 * it lives exclusively in `KeychainBridge`.
 */

import { createCipheriv, createDecipheriv, createHash, randomBytes, randomUUID, scryptSync } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import path from 'node:path'

let DatabaseSync = null
try { ({ DatabaseSync } = await import('node:sqlite')) } catch { DatabaseSync = null }

export const BACKUP_SCHEMA_VERSION = 1

function sha256Hex(str) {
  return createHash('sha256').update(str, 'utf8').digest('hex')
}

function encryptPayload(plaintext, passphrase) {
  const salt = randomBytes(16)
  const iv = randomBytes(12)
  const key = scryptSync(String(passphrase), salt, 32)
  const cipher = createCipheriv('aes-256-gcm', key, iv)
  const encrypted = Buffer.concat([cipher.update(plaintext, 'utf8'), cipher.final()])
  const authTag = cipher.getAuthTag()
  return {
    algorithm: 'aes-256-gcm',
    kdf: 'scrypt',
    saltBase64: salt.toString('base64'),
    ivBase64: iv.toString('base64'),
    authTagBase64: authTag.toString('base64'),
    ciphertextBase64: encrypted.toString('base64'),
  }
}

function decryptPayload(enc, passphrase) {
  const salt = Buffer.from(enc.saltBase64, 'base64')
  const iv = Buffer.from(enc.ivBase64, 'base64')
  const authTag = Buffer.from(enc.authTagBase64, 'base64')
  const ciphertext = Buffer.from(enc.ciphertextBase64, 'base64')
  const key = scryptSync(String(passphrase), salt, 32)
  const decipher = createDecipheriv('aes-256-gcm', key, iv)
  decipher.setAuthTag(authTag)
  return Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString('utf8')
}

export class BackupRestoreManager {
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
      CREATE TABLE IF NOT EXISTS backup_history (
        id TEXT PRIMARY KEY,
        filename TEXT NOT NULL,
        destination TEXT NOT NULL,
        encrypted INTEGER NOT NULL DEFAULT 0,
        byte_count INTEGER NOT NULL,
        sha256 TEXT NOT NULL,
        summary_json TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );
    `)
  }

  #fallbackPath() { return this.filePath ? `${this.filePath}.backups.json` : null }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    return { history: [] }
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

  createBackup({
    sessions = [],
    memories = [],
    settings = {},
    knowledgeDocs = [],
    destination = 'local',
    passphrase = null,
  } = {}) {
    const body = {
      sessions,
      memories,
      settings,
      knowledgeDocs,
    }
    const plaintext = JSON.stringify(body)
    const checksum = sha256Hex(plaintext)
    const encrypted = typeof passphrase === 'string' && passphrase.length > 0

    const envelope = {
      schemaVersion: BACKUP_SCHEMA_VERSION,
      createdAt: new Date().toISOString(),
      destination,
      encrypted,
      sha256: checksum,
      counts: {
        sessions: sessions.length,
        memories: memories.length,
        knowledgeDocs: knowledgeDocs.length,
        settingsKeys: Object.keys(settings).length,
      },
      payload: encrypted ? encryptPayload(plaintext, passphrase) : body,
    }

    const serialized = JSON.stringify(envelope, null, 2)
    const byteCount = Buffer.byteLength(serialized, 'utf8')
    const id = randomUUID()
    const filename = `dsh-bot-backup-${Date.now()}.dsbotbackup`
    const rec = {
      id,
      filename,
      destination,
      encrypted,
      byteCount,
      sha256: checksum,
      counts: envelope.counts,
      createdAt: Date.now(),
    }

    if (this.db) {
      this.db.prepare(`
        INSERT INTO backup_history (id, filename, destination, encrypted, byte_count, sha256, summary_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      `).run(rec.id, rec.filename, rec.destination, encrypted ? 1 : 0, rec.byteCount, rec.sha256, JSON.stringify(rec.counts), rec.createdAt)
    } else {
      this.state.history.push(rec)
      this.#saveFallbackState()
    }

    return { record: rec, bundleJSON: serialized }
  }

  /**
   * Validates backup schema version, decrypts (if encrypted), verifies SHA-256
   * integrity, and returns a dry-run overwrite preview before committing restore.
   */
  inspectAndValidateBackup(bundleJSON, { passphrase = null } = {}) {
    const envelope = JSON.parse(String(bundleJSON ?? ''))
    if (envelope.schemaVersion !== BACKUP_SCHEMA_VERSION) {
      throw new Error(`Unsupported backup schemaVersion: ${envelope.schemaVersion}`)
    }
    let plaintext
    if (envelope.encrypted) {
      if (!passphrase) throw new Error('Backup is encrypted; passphrase from Keychain is required.')
      plaintext = decryptPayload(envelope.payload, passphrase)
    } else {
      plaintext = JSON.stringify(envelope.payload)
    }
    const actualHash = sha256Hex(plaintext)
    if (actualHash !== envelope.sha256) {
      throw new Error('Backup integrity check failed (SHA-256 mismatch).')
    }
    const data = JSON.parse(plaintext)
    return {
      valid: true,
      schemaVersion: envelope.schemaVersion,
      encrypted: Boolean(envelope.encrypted),
      sha256: actualHash,
      overwritePreview: {
        sessions: Array.isArray(data.sessions) ? data.sessions.length : 0,
        memories: Array.isArray(data.memories) ? data.memories.length : 0,
        knowledgeDocs: Array.isArray(data.knowledgeDocs) ? data.knowledgeDocs.length : 0,
        settingsKeys: data.settings && typeof data.settings === 'object' ? Object.keys(data.settings).length : 0,
      },
      data,
    }
  }

  listHistory(limit = 20) {
    if (this.db) {
      return this.db.prepare(`
        SELECT id, filename, destination, encrypted, byte_count AS byteCount, sha256, summary_json AS summaryJson, created_at AS createdAt
        FROM backup_history ORDER BY created_at DESC LIMIT ?
      `).all(limit).map((r) => ({
        id: r.id,
        filename: r.filename,
        destination: r.destination,
        encrypted: Boolean(r.encrypted),
        byteCount: r.byteCount,
        sha256: r.sha256,
        counts: JSON.parse(r.summaryJson),
        createdAt: r.createdAt,
      }))
    }
    return [...this.state.history].sort((a, b) => b.createdAt - a.createdAt).slice(0, limit)
  }
}
