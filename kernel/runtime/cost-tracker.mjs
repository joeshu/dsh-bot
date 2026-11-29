/**
 * Batch 1 — Feature 2: SQLite-Backed Token Usage & Cost Tracker
 *
 * Uses built-in `node:sqlite` (`DatabaseSync`) on NodeMobile 24.22.3+ / Node 22.5+,
 * with an atomic JSON file persistence fallback on Node 18/20 lightweight CI runners.
 */

import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import path from 'node:path'

let DatabaseSync = null
try {
  ({ DatabaseSync } = await import('node:sqlite'))
} catch {
  DatabaseSync = null
}

export const MODEL_PRICING_PER_1M = Object.freeze({
  'deepseek-chat': { input: 0.27, cacheRead: 0.07, output: 1.10 },
  'deepseek-flash': { input: 0.14, cacheRead: 0.035, output: 0.55 },
  'deepseek-flash-thinking': { input: 0.55, cacheRead: 0.14, output: 2.19 },
  'deepseek-reasoner': { input: 0.55, cacheRead: 0.14, output: 2.19 },
  'gpt-4o': { input: 2.50, cacheRead: 1.25, output: 10.00 },
  'gpt-4o-mini': { input: 0.15, cacheRead: 0.075, output: 0.60 },
  'o3-mini': { input: 1.10, cacheRead: 0.55, output: 4.40 },
  'claude-3-7-sonnet': { input: 3.00, cacheRead: 0.30, output: 15.00 },
  'claude-3-5-haiku': { input: 0.80, cacheRead: 0.08, output: 4.00 },
})

export function calculateCostUsd({ model, inputTokens = 0, cacheReadTokens = 0, outputTokens = 0 }) {
  const key = String(model ?? '').toLowerCase()
  const rate = MODEL_PRICING_PER_1M[key]
    ?? Object.entries(MODEL_PRICING_PER_1M).find(([k]) => key.startsWith(k))?.[1]
    ?? { input: 0.50, cacheRead: 0.10, output: 1.50 }
  const billableInput = Math.max(0, inputTokens - cacheReadTokens)
  const usd =
    (billableInput / 1_000_000) * rate.input
    + (Math.max(0, cacheReadTokens) / 1_000_000) * rate.cacheRead
    + (Math.max(0, outputTokens) / 1_000_000) * rate.output
  return Math.round(usd * 1_000_000) / 1_000_000
}

function dateKeys(timestampMs = Date.now()) {
  const d = new Date(timestampMs)
  const yyyy = d.getUTCFullYear()
  const mm = String(d.getUTCMonth() + 1).padStart(2, '0')
  const dd = String(d.getUTCDate()).padStart(2, '0')
  return { dayKey: `${yyyy}-${mm}-${dd}`, monthKey: `${yyyy}-${mm}` }
}

export class CostTracker {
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
      CREATE TABLE IF NOT EXISTS llm_usage_ledger (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id TEXT NOT NULL,
        provider_id TEXT NOT NULL,
        model TEXT NOT NULL,
        input_tokens INTEGER NOT NULL,
        cache_read_tokens INTEGER NOT NULL DEFAULT 0,
        output_tokens INTEGER NOT NULL,
        cost_usd REAL NOT NULL,
        day_key TEXT NOT NULL,
        month_key TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_usage_day ON llm_usage_ledger(day_key);
      CREATE INDEX IF NOT EXISTS idx_usage_month ON llm_usage_ledger(month_key);
      CREATE INDEX IF NOT EXISTS idx_usage_session ON llm_usage_ledger(session_id);
      CREATE TABLE IF NOT EXISTS budget_config (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        daily_budget_usd REAL NOT NULL DEFAULT 0,
        monthly_budget_usd REAL NOT NULL DEFAULT 0,
        warn_threshold_ratio REAL NOT NULL DEFAULT 0.8,
        block_on_exceed INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      );
    `)
  }

  #fallbackPath() {
    return this.filePath ? `${this.filePath}.cost.json` : null
  }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    return {
      ledger: [],
      budget: { dailyBudgetUsd: 0, monthlyBudgetUsd: 0, warnThresholdRatio: 0.8, blockOnExceed: false },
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
    if (this.ownsDb && this.db && typeof this.db.close === 'function') {
      this.db.close()
    } else if (!this.db) {
      this.#saveFallbackState()
    }
  }

  recordCall({
    sessionId,
    providerId = 'deepseek',
    model,
    inputTokens = 0,
    cacheReadTokens = 0,
    outputTokens = 0,
    timestamp = Date.now(),
  }) {
    const cleanInput = Math.max(0, Math.trunc(Number(inputTokens) || 0))
    const cleanCache = Math.max(0, Math.min(cleanInput, Math.trunc(Number(cacheReadTokens) || 0)))
    const cleanOutput = Math.max(0, Math.trunc(Number(outputTokens) || 0))
    const costUsd = calculateCostUsd({
      model,
      inputTokens: cleanInput,
      cacheReadTokens: cleanCache,
      outputTokens: cleanOutput,
    })
    const { dayKey, monthKey } = dateKeys(timestamp)
    const rec = {
      sessionId: String(sessionId || 'main'),
      providerId: String(providerId),
      model: String(model || 'unknown'),
      inputTokens: cleanInput,
      cacheReadTokens: cleanCache,
      outputTokens: cleanOutput,
      costUsd,
      dayKey,
      monthKey,
      createdAt: timestamp,
    }

    if (this.db) {
      this.db.prepare(`
        INSERT INTO llm_usage_ledger
          (session_id, provider_id, model, input_tokens, cache_read_tokens, output_tokens, cost_usd, day_key, month_key, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `).run(rec.sessionId, rec.providerId, rec.model, cleanInput, cleanCache, cleanOutput, costUsd, dayKey, monthKey, timestamp)
    } else {
      this.state.ledger.push(rec)
      this.#saveFallbackState()
    }

    return { ...rec, budgetStatus: this.evaluateBudget(timestamp) }
  }

  querySummary({ dimension = 'day', limit = 30 } = {}) {
    if (this.db) {
      const columnMap = { session: 'session_id', day: 'day_key', month: 'month_key', model: 'model' }
      const groupCol = columnMap[dimension] ?? 'day_key'
      const rows = this.db.prepare(`
        SELECT ${groupCol} AS bucket, COUNT(*) AS calls, SUM(input_tokens) AS inputTokens,
          SUM(cache_read_tokens) AS cacheReadTokens, SUM(output_tokens) AS outputTokens,
          SUM(input_tokens + output_tokens) AS totalTokens, ROUND(SUM(cost_usd), 6) AS costUsd
        FROM llm_usage_ledger GROUP BY ${groupCol} ORDER BY bucket DESC LIMIT ?
      `).all(limit)
      const totals = this.db.prepare(`
        SELECT COUNT(*) AS calls, COALESCE(SUM(input_tokens), 0) AS inputTokens,
          COALESCE(SUM(cache_read_tokens), 0) AS cacheReadTokens, COALESCE(SUM(output_tokens), 0) AS outputTokens,
          COALESCE(SUM(input_tokens + output_tokens), 0) AS totalTokens, ROUND(COALESCE(SUM(cost_usd), 0), 6) AS costUsd
        FROM llm_usage_ledger
      `).get()
      return { dimension, rows, totals, budget: this.getBudget() }
    }

    const keyMap = { session: 'sessionId', day: 'dayKey', month: 'monthKey', model: 'model' }
    const prop = keyMap[dimension] ?? 'dayKey'
    const map = new Map()
    const totals = { calls: 0, inputTokens: 0, cacheReadTokens: 0, outputTokens: 0, totalTokens: 0, costUsd: 0 }
    for (const r of this.state.ledger) {
      const k = r[prop]
      let b = map.get(k)
      if (!b) {
        b = { bucket: k, calls: 0, inputTokens: 0, cacheReadTokens: 0, outputTokens: 0, totalTokens: 0, costUsd: 0 }
        map.set(k, b)
      }
      b.calls += 1
      b.inputTokens += r.inputTokens
      b.cacheReadTokens += r.cacheReadTokens
      b.outputTokens += r.outputTokens
      b.totalTokens += r.inputTokens + r.outputTokens
      b.costUsd = Math.round((b.costUsd + r.costUsd) * 1_000_000) / 1_000_000

      totals.calls += 1
      totals.inputTokens += r.inputTokens
      totals.cacheReadTokens += r.cacheReadTokens
      totals.outputTokens += r.outputTokens
      totals.totalTokens += r.inputTokens + r.outputTokens
      totals.costUsd = Math.round((totals.costUsd + r.costUsd) * 1_000_000) / 1_000_000
    }
    const rows = Array.from(map.values()).sort((a, b) => b.bucket.localeCompare(a.bucket)).slice(0, limit)
    return { dimension, rows, totals, budget: this.getBudget() }
  }

  setBudget({ dailyBudgetUsd = 0, monthlyBudgetUsd = 0, warnThresholdRatio = 0.8, blockOnExceed = false } = {}) {
    const clean = {
      dailyBudgetUsd: Math.max(0, Number(dailyBudgetUsd) || 0),
      monthlyBudgetUsd: Math.max(0, Number(monthlyBudgetUsd) || 0),
      warnThresholdRatio: Math.min(1, Math.max(0.1, Number(warnThresholdRatio) || 0.8)),
      blockOnExceed: Boolean(blockOnExceed),
    }
    if (this.db) {
      this.db.prepare(`
        INSERT INTO budget_config (id, daily_budget_usd, monthly_budget_usd, warn_threshold_ratio, block_on_exceed, updated_at)
        VALUES (1, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          daily_budget_usd = excluded.daily_budget_usd,
          monthly_budget_usd = excluded.monthly_budget_usd,
          warn_threshold_ratio = excluded.warn_threshold_ratio,
          block_on_exceed = excluded.block_on_exceed,
          updated_at = excluded.updated_at
      `).run(clean.dailyBudgetUsd, clean.monthlyBudgetUsd, clean.warnThresholdRatio, clean.blockOnExceed ? 1 : 0, Date.now())
    } else {
      this.state.budget = clean
      this.#saveFallbackState()
    }
    return this.getBudget()
  }

  getBudget() {
    if (this.db) {
      const row = this.db.prepare('SELECT * FROM budget_config WHERE id = 1').get()
      if (!row) return { dailyBudgetUsd: 0, monthlyBudgetUsd: 0, warnThresholdRatio: 0.8, blockOnExceed: false }
      return {
        dailyBudgetUsd: row.daily_budget_usd,
        monthlyBudgetUsd: row.monthly_budget_usd,
        warnThresholdRatio: row.warn_threshold_ratio,
        blockOnExceed: Boolean(row.block_on_exceed),
      }
    }
    return { ...this.state.budget }
  }

  evaluateBudget(timestamp = Date.now()) {
    const cfg = this.getBudget()
    const { dayKey, monthKey } = dateKeys(timestamp)
    let dailySpendUsd = 0
    let monthlySpendUsd = 0
    if (this.db) {
      const dayRow = this.db.prepare('SELECT COALESCE(SUM(cost_usd), 0) AS usd FROM llm_usage_ledger WHERE day_key = ?').get(dayKey)
      const monthRow = this.db.prepare('SELECT COALESCE(SUM(cost_usd), 0) AS usd FROM llm_usage_ledger WHERE month_key = ?').get(monthKey)
      dailySpendUsd = Math.round((dayRow?.usd ?? 0) * 1_000_000) / 1_000_000
      monthlySpendUsd = Math.round((monthRow?.usd ?? 0) * 1_000_000) / 1_000_000
    } else {
      for (const r of this.state.ledger) {
        if (r.dayKey === dayKey) dailySpendUsd += r.costUsd
        if (r.monthKey === monthKey) monthlySpendUsd += r.costUsd
      }
      dailySpendUsd = Math.round(dailySpendUsd * 1_000_000) / 1_000_000
      monthlySpendUsd = Math.round(monthlySpendUsd * 1_000_000) / 1_000_000
    }

    const dailyExceeded = cfg.dailyBudgetUsd > 0 && dailySpendUsd >= cfg.dailyBudgetUsd
    const monthlyExceeded = cfg.monthlyBudgetUsd > 0 && monthlySpendUsd >= cfg.monthlyBudgetUsd
    if (dailyExceeded || monthlyExceeded) {
      const scope = dailyExceeded ? '日预算' : '月预算'
      return {
        status: cfg.blockOnExceed ? 'block' : 'warn',
        dailySpendUsd,
        monthlySpendUsd,
        ...cfg,
        message: `已超出${scope}上限（今日 $${dailySpendUsd.toFixed(4)} / 本月 $${monthlySpendUsd.toFixed(4)}）`,
      }
    }

    const dailyNear = cfg.dailyBudgetUsd > 0 && dailySpendUsd >= cfg.dailyBudgetUsd * cfg.warnThresholdRatio
    const monthlyNear = cfg.monthlyBudgetUsd > 0 && monthlySpendUsd >= cfg.monthlyBudgetUsd * cfg.warnThresholdRatio
    if (dailyNear || monthlyNear) {
      const scope = dailyNear ? '日预算' : '月预算'
      return {
        status: 'warn',
        dailySpendUsd,
        monthlySpendUsd,
        ...cfg,
        message: `接近${scope}警戒线（今日 $${dailySpendUsd.toFixed(4)} / 本月 $${monthlySpendUsd.toFixed(4)}）`,
      }
    }

    return { status: 'ok', dailySpendUsd, monthlySpendUsd, ...cfg, message: null }
  }
}
