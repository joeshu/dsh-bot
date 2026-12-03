/**
 * Batch 1 — Feature 3: Multi-Provider & Per-Session Model Router
 *
 * Uses built-in `node:sqlite` (`DatabaseSync`) on NodeMobile 24.22.3+ / Node 22.5+,
 * with an atomic JSON file persistence fallback on Node 18/20 lightweight CI runners.
 *
 * SECURITY INVARIANT: Plaintext API keys are NEVER accepted or stored; providers
 * reference only an iOS `KeychainBridge` account identifier.
 */

import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import path from 'node:path'

let DatabaseSync = null
try {
  ({ DatabaseSync } = await import('node:sqlite'))
} catch {
  DatabaseSync = null
}

const BUILTIN_PROVIDERS = [
  {
    id: 'deepseek',
    name: 'DeepSeek',
    protocol: 'deepseek',
    baseUrl: 'https://api.deepseek.com',
    keychainAccount: 'provider.api_key.deepseek',
    models: ['deepseek-chat', 'deepseek-reasoner', 'deepseek-flash', 'deepseek-flash-thinking'],
    isDefault: true,
  },
  {
    id: 'openai',
    name: 'OpenAI',
    protocol: 'openai',
    baseUrl: 'https://api.openai.com/v1',
    keychainAccount: 'provider.api_key.openai',
    models: ['gpt-4o', 'gpt-4o-mini', 'o3-mini'],
    isDefault: false,
  },
  {
    id: 'anthropic',
    name: 'Anthropic Claude',
    protocol: 'anthropic',
    baseUrl: 'https://api.anthropic.com/v1',
    keychainAccount: 'provider.api_key.anthropic',
    models: ['claude-3-7-sonnet', 'claude-3-5-haiku'],
    isDefault: false,
  },
]

const FORBIDDEN_SECRET_KEYS = new Set(['apiKey', 'api_key', 'secret', 'token', 'password', 'authorization'])

export class ProviderRouter {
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
    this.#seedBuiltins()
  }

  #initSqlSchema() {
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS llm_providers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        protocol TEXT NOT NULL,
        base_url TEXT NOT NULL,
        keychain_account TEXT NOT NULL,
        models_json TEXT NOT NULL,
        is_default INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS session_model_bindings (
        session_id TEXT PRIMARY KEY,
        provider_id TEXT NOT NULL,
        model TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
    `)
  }

  #fallbackPath() {
    return this.filePath ? `${this.filePath}.providers.json` : null
  }

  #loadFallbackState() {
    const p = this.#fallbackPath()
    if (p && existsSync(p)) {
      try { return JSON.parse(readFileSync(p, 'utf8')) } catch {}
    }
    return { providers: [], bindings: {} }
  }

  #saveFallbackState() {
    const p = this.#fallbackPath()
    if (!p) return
    mkdirSync(path.dirname(p), { recursive: true })
    const tmp = `${p}.tmp.${process.pid}`
    writeFileSync(tmp, JSON.stringify(this.state), 'utf8')
    renameSync(tmp, p)
  }

  #seedBuiltins() {
    if (this.listProviders().length > 0) return
    for (const p of BUILTIN_PROVIDERS) {
      this.upsertProvider(p)
    }
  }

  close() {
    if (this.ownsDb && this.db && typeof this.db.close === 'function') {
      this.db.close()
    } else if (!this.db) {
      this.#saveFallbackState()
    }
  }

  upsertProvider(spec) {
    if (!spec || typeof spec !== 'object') throw new TypeError('Provider spec must be an object')
    for (const key of Object.keys(spec)) {
      if (FORBIDDEN_SECRET_KEYS.has(key) && spec[key]) {
        throw new Error(
          `Security violation: refusing to persist plaintext "${key}" in SQLite; store API keys strictly in iOS KeychainBridge.`,
        )
      }
    }
    const id = String(spec.id ?? '').trim().toLowerCase()
    if (!/^[a-z0-9][a-z0-9._-]{0,63}$/.test(id)) {
      throw new Error(`Invalid provider id: ${JSON.stringify(spec.id)}`)
    }
    const baseUrl = String(spec.baseUrl ?? '').trim().replace(/\/+$/, '')
    if (!/^https?:\/\/[^/\s]+/i.test(baseUrl)) {
      throw new Error(`Invalid provider baseUrl: ${JSON.stringify(spec.baseUrl)}`)
    }
    const keychainAccount = String(spec.keychainAccount || `provider.api_key.${id}`).trim()
    const models = Array.from(new Set((Array.isArray(spec.models) ? spec.models : []).map((m) => String(m).trim()).filter(Boolean)))
    if (models.length === 0) throw new Error(`Provider "${id}" must declare at least one model`)

    const now = Date.now()
    if (this.db) {
      if (spec.isDefault) this.db.prepare('UPDATE llm_providers SET is_default = 0').run()
      this.db.prepare(`
        INSERT INTO llm_providers (id, name, protocol, base_url, keychain_account, models_json, is_default, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          name = excluded.name,
          protocol = excluded.protocol,
          base_url = excluded.base_url,
          keychain_account = excluded.keychain_account,
          models_json = excluded.models_json,
          is_default = excluded.is_default,
          updated_at = excluded.updated_at
      `).run(id, String(spec.name || id), String(spec.protocol || 'openai'), baseUrl, keychainAccount, JSON.stringify(models), spec.isDefault ? 1 : 0, now)
    } else {
      if (spec.isDefault) {
        for (const p of this.state.providers) p.isDefault = false
      }
      const next = { id, name: String(spec.name || id), protocol: String(spec.protocol || 'openai'), baseUrl, keychainAccount, models, isDefault: Boolean(spec.isDefault), updatedAt: now }
      this.state.providers = this.state.providers.filter((p) => p.id !== id)
      this.state.providers.push(next)
      this.#saveFallbackState()
    }
    return this.getProvider(id)
  }

  getProvider(id) {
    if (this.db) {
      const r = this.db.prepare('SELECT * FROM llm_providers WHERE id = ?').get(id)
      if (!r) return null
      return {
        id: r.id,
        name: r.name,
        protocol: r.protocol,
        baseUrl: r.base_url,
        keychainAccount: r.keychain_account,
        models: JSON.parse(r.models_json),
        isDefault: Boolean(r.is_default),
        updatedAt: r.updated_at,
      }
    }
    return this.state.providers.find((p) => p.id === id) ?? null
  }

  listProviders() {
    if (this.db) {
      return this.db.prepare('SELECT * FROM llm_providers ORDER BY is_default DESC, id ASC').all().map((r) => ({
        id: r.id,
        name: r.name,
        protocol: r.protocol,
        baseUrl: r.base_url,
        keychainAccount: r.keychain_account,
        models: JSON.parse(r.models_json),
        isDefault: Boolean(r.is_default),
        updatedAt: r.updated_at,
      }))
    }
    return [...this.state.providers].sort((a, b) => (Number(b.isDefault) - Number(a.isDefault)) || a.id.localeCompare(b.id))
  }

  deleteProvider(id) {
    if (id === 'deepseek') throw new Error('Cannot delete built-in default DeepSeek provider')
    if (this.db) {
      this.db.prepare('DELETE FROM session_model_bindings WHERE provider_id = ?').run(id)
      return this.db.prepare('DELETE FROM llm_providers WHERE id = ?').run(id).changes > 0
    }
    for (const [sid, b] of Object.entries(this.state.bindings)) {
      if (b.providerId === id) delete this.state.bindings[sid]
    }
    const before = this.state.providers.length
    this.state.providers = this.state.providers.filter((p) => p.id !== id)
    this.#saveFallbackState()
    return this.state.providers.length < before
  }

  bindSessionModel({ sessionId, providerId, model }) {
    const provider = this.getProvider(providerId)
    if (!provider) throw new Error(`Unknown provider: ${providerId}`)
    if (!provider.models.includes(model)) {
      throw new Error(`Model "${model}" is not registered under provider "${providerId}"`)
    }
    const now = Date.now()
    if (this.db) {
      this.db.prepare(`
        INSERT INTO session_model_bindings (session_id, provider_id, model, updated_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(session_id) DO UPDATE SET
          provider_id = excluded.provider_id,
          model = excluded.model,
          updated_at = excluded.updated_at
      `).run(sessionId, providerId, model, now)
    } else {
      this.state.bindings[sessionId] = { providerId, model, updatedAt: now }
      this.#saveFallbackState()
    }
    return this.resolveRoute(sessionId)
  }

  resolveRoute(sessionId) {
    const binding = sessionId
      ? (this.db
          ? this.db.prepare('SELECT provider_id AS providerId, model FROM session_model_bindings WHERE session_id = ?').get(sessionId)
          : this.state.bindings[sessionId])
      : null
    const boundProvider = binding && this.getProvider(binding.providerId)
    const isBound = Boolean(boundProvider?.models.includes(binding?.model))
    const provider = (isBound ? boundProvider : undefined)
      ?? this.listProviders().find((p) => p.isDefault)
      ?? this.listProviders()[0]
    const model = isBound ? binding.model : provider.models[0]
    return {
      sessionId: sessionId ?? null,
      isBound,
      providerId: provider.id,
      providerName: provider.name,
      protocol: provider.protocol,
      providerBaseURL: provider.baseUrl,
      keychainAccount: provider.keychainAccount,
      model,
    }
  }
}
