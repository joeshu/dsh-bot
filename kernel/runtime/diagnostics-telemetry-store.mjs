/**
 * Batch 3 — Feature 2: Diagnostics & Telemetry Store
 *
 * Tracks tri-engine health (DSH / iSH / Pyodide uptime & restarts), time-series
 * memory footprint curve from v4 MemoryGovernor/Arbiter, tool latency & failure
 * rankings, recent error logs, and secret-free support diagnostics bundle export.
 */

import { randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import path from 'node:path'
import { redactSensitiveText } from './privacy-audit-store.mjs'

let DatabaseSync = null
try { ({ DatabaseSync } = await import('node:sqlite')) } catch { DatabaseSync = null }

export class DiagnosticsTelemetryStore {
  constructor(dbOrPath = ':memory:') {
    this.filePath = typeof dbOrPath === 'string' && dbOrPath !== ':memory:' ? dbOrPath : null
    this.bootStartedAt = Date.now()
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
      CREATE TABLE IF NOT EXISTS diag_engine_health (
        engine TEXT PRIMARY KEY,
        status TEXT NOT NULL,
        started_at INTEGER NOT NULL,
        restart_count INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS diag_memory_samples (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        footprint_mb REAL NOT NULL,
        available_mb REAL NOT NULL,
        tier TEXT NOT NULL,
        sampled_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS diag_tool_metrics (
        id TEXT PRIMARY KEY,
        tool_name TEXT NOT NULL,
        duration_ms INTEGER NOT NULL,
        success INTEGER NOT NULL,
        recorded_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS diag_error_logs (
        id TEXT PRIMARY KEY,
        source TEXT NOT NULL,
        message TEXT NOT NULL,
        detail TEXT NOT NULL,
        recorded_at INTEGER NOT NULL
      );
    `)
  }

  #fallbackPath() { return this.filePath ? `${this.filePath}.diagnostics.json` : null }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    const now = Date.now()
    return {
      engines: {
        dsh: { engine: 'dsh', status: 'running', startedAt: now, restartCount: 0, updatedAt: now },
        ish: { engine: 'ish', status: 'standby', startedAt: now, restartCount: 0, updatedAt: now },
        pyodide: { engine: 'pyodide', status: 'standby', startedAt: now, restartCount: 0, updatedAt: now },
      },
      memorySamples: [],
      toolMetrics: [],
      errorLogs: [],
    }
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

  updateEngineHealth({ engine, status = 'running', incrementedRestart = false }) {
    const key = String(engine).toLowerCase()
    const now = Date.now()
    if (this.db) {
      const existing = this.db.prepare('SELECT * FROM diag_engine_health WHERE engine = ?').get(key)
      const restarts = (existing?.restart_count ?? 0) + (incrementedRestart ? 1 : 0)
      const startedAt = existing?.started_at ?? now
      this.db.prepare(`
        INSERT INTO diag_engine_health (engine, status, started_at, restart_count, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(engine) DO UPDATE SET status = excluded.status, restart_count = excluded.restart_count, updated_at = excluded.updated_at
      `).run(key, String(status), startedAt, restarts, now)
      return { engine: key, status: String(status), uptimeSeconds: Math.max(0, Math.floor((now - startedAt) / 1000)), restartCount: restarts }
    }
    const prev = this.state.engines[key] ?? { engine: key, status: 'standby', startedAt: now, restartCount: 0, updatedAt: now }
    prev.status = String(status)
    if (incrementedRestart) prev.restartCount += 1
    prev.updatedAt = now
    this.state.engines[key] = prev
    this.#saveFallbackState()
    return { engine: key, status: prev.status, uptimeSeconds: Math.max(0, Math.floor((now - prev.startedAt) / 1000)), restartCount: prev.restartCount }
  }

  getEngineHealthSnapshot(now = Date.now()) {
    const defaults = ['dsh', 'ish', 'pyodide']
    if (this.db) {
      const rows = this.db.prepare('SELECT * FROM diag_engine_health').all()
      const map = new Map(rows.map((r) => [r.engine, r]))
      return defaults.map((k) => {
        const r = map.get(k)
        const started = r?.started_at ?? this.bootStartedAt
        return {
          engine: k,
          status: r?.status ?? (k === 'dsh' ? 'running' : 'standby'),
          uptimeSeconds: Math.max(0, Math.floor((now - started) / 1000)),
          restartCount: r?.restart_count ?? 0,
        }
      })
    }
    return defaults.map((k) => {
      const r = this.state.engines[k] ?? { status: 'standby', startedAt: this.bootStartedAt, restartCount: 0 }
      return {
        engine: k,
        status: r.status,
        uptimeSeconds: Math.max(0, Math.floor((now - r.startedAt) / 1000)),
        restartCount: r.restartCount,
      }
    })
  }

  recordMemorySample({ footprintMB, availableMB, tier = 'normal', sampledAt = Date.now() }) {
    const rec = {
      footprintMB: Math.round((Number(footprintMB) || 0) * 10) / 10,
      availableMB: Math.round((Number(availableMB) || 0) * 10) / 10,
      tier: String(tier),
      sampledAt,
    }
    if (this.db) {
      this.db.prepare('INSERT INTO diag_memory_samples (footprint_mb, available_mb, tier, sampled_at) VALUES (?, ?, ?, ?)').run(rec.footprintMB, rec.availableMB, rec.tier, rec.sampledAt)
    } else {
      this.state.memorySamples.push(rec)
      if (this.state.memorySamples.length > 200) this.state.memorySamples = this.state.memorySamples.slice(-200)
      this.#saveFallbackState()
    }
    return rec
  }

  getMemorySeries(limit = 60) {
    if (this.db) {
      return this.db.prepare(`
        SELECT footprint_mb AS footprintMB, available_mb AS availableMB, tier, sampled_at AS sampledAt
        FROM diag_memory_samples ORDER BY sampled_at DESC LIMIT ?
      `).all(limit).reverse()
    }
    return this.state.memorySamples.slice(-limit)
  }

  recordToolMetric({ toolName, durationMs, success = true }) {
    const rec = {
      id: randomUUID(),
      toolName: String(toolName),
      durationMs: Math.max(0, Math.trunc(Number(durationMs) || 0)),
      success: Boolean(success),
      recordedAt: Date.now(),
    }
    if (this.db) {
      this.db.prepare('INSERT INTO diag_tool_metrics (id, tool_name, duration_ms, success, recorded_at) VALUES (?, ?, ?, ?, ?)').run(rec.id, rec.toolName, rec.durationMs, rec.success ? 1 : 0, rec.recordedAt)
    } else {
      this.state.toolMetrics.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  getToolLatencyRanking(limit = 15) {
    const rows = this.db
      ? this.db.prepare('SELECT tool_name AS toolName, duration_ms AS durationMs, success FROM diag_tool_metrics').all()
      : this.state.toolMetrics
    const agg = new Map()
    for (const r of rows) {
      let item = agg.get(r.toolName)
      if (!item) {
        item = { toolName: r.toolName, calls: 0, failures: 0, totalMs: 0, maxMs: 0 }
        agg.set(r.toolName, item)
      }
      item.calls += 1
      if (!r.success) item.failures += 1
      item.totalMs += r.durationMs
      if (r.durationMs > item.maxMs) item.maxMs = r.durationMs
    }
    return Array.from(agg.values())
      .map((x) => ({
        toolName: x.toolName,
        calls: x.calls,
        avgDurationMs: Math.round(x.totalMs / Math.max(1, x.calls)),
        maxDurationMs: x.maxMs,
        failureRate: Math.round((x.failures / Math.max(1, x.calls)) * 1000) / 1000,
      }))
      .sort((a, b) => b.avgDurationMs - a.avgDurationMs)
      .slice(0, limit)
  }

  recordError({ source = 'kernel', message, detail = '' }) {
    const rec = {
      id: randomUUID(),
      source: String(source),
      message: redactSensitiveText(message),
      detail: redactSensitiveText(detail),
      recordedAt: Date.now(),
    }
    if (this.db) {
      this.db.prepare('INSERT INTO diag_error_logs (id, source, message, detail, recorded_at) VALUES (?, ?, ?, ?, ?)').run(rec.id, rec.source, rec.message, rec.detail, rec.recordedAt)
    } else {
      this.state.errorLogs.push(rec)
      this.#saveFallbackState()
    }
    return rec
  }

  listErrors(limit = 30) {
    if (this.db) {
      return this.db.prepare('SELECT id, source, message, detail, recorded_at AS recordedAt FROM diag_error_logs ORDER BY recorded_at DESC LIMIT ?').all(limit)
    }
    return [...this.state.errorLogs].sort((a, b) => b.recordedAt - a.recordedAt).slice(0, limit)
  }

  /**
   * Exports a sanitized diagnostics bundle (redacted, zero API keys/secrets)
   * suitable for zipping & sharing with support.
   */
  exportSupportBundle({ appVersion = '0.2.3-alpha.2', extraMetadata = {} } = {}) {
    const payload = {
      generatedAt: new Date().toISOString(),
      appVersion,
      nodeVersion: process.version,
      secretsRedacted: true,
      engines: this.getEngineHealthSnapshot(),
      memorySeries: this.getMemorySeries(60),
      toolRanking: this.getToolLatencyRanking(20),
      recentErrors: this.listErrors(50),
      metadata: extraMetadata,
    }
    return {
      filename: `dsh-bot-diagnostics-${Date.now()}.json`,
      content: redactSensitiveText(JSON.stringify(payload, null, 2)),
    }
  }
}
