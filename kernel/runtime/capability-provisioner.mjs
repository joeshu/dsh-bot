/**
 * P1-2b: Unified Capability Provisioner & Reference-Counted Eviction Table
 *
 * Resolves capabilities in strict priority order:
 *   1. Local verified Offline Packs (zero network, zero latency)
 *   2. Signed Alpine ARM64 APK catalog v2 (RSA key + SHA-256 required, fail-closed)
 *   3. Remote `dsh-market` / `dshfind` pure-JS NPM plugins (SHA-512 verified)
 *
 * Tracks cross-session `refCount` so shared read-only packages stay mounted
 * while in use and can be cleanly evicted once `refCount === 0` & TTL expires.
 */

const SHA256_RE = /^[0-9a-f]{64}$/i

export class CapabilityRefTable {
  constructor() {
    this.entries = new Map() // pkgKey -> { sessions: Set<string>, lastUsedAt: number, kind, diskMB }
  }

  acquire(pkgKey, sessionId, { kind = 'unknown', diskMB = 0 } = {}) {
    let entry = this.entries.get(pkgKey)
    if (!entry) {
      entry = { sessions: new Set(), lastUsedAt: Date.now(), kind, diskMB }
      this.entries.set(pkgKey, entry)
    }
    entry.sessions.add(sessionId)
    entry.lastUsedAt = Date.now()
    return entry.sessions.size
  }

  release(pkgKey, sessionId) {
    const entry = this.entries.get(pkgKey)
    if (!entry) return 0
    entry.sessions.delete(sessionId)
    entry.lastUsedAt = Date.now()
    return entry.sessions.size
  }

  refCount(pkgKey) {
    return this.entries.get(pkgKey)?.sessions.size ?? 0
  }

  /**
   * Returns all zero-ref packages eligible for cache/overlay eviction.
   */
  collectEvictable({ ttlMs = 300_000, now = Date.now(), force = false } = {}) {
    const evictable = []
    for (const [pkgKey, entry] of this.entries.entries()) {
      if (entry.sessions.size > 0) continue
      if (force || now - entry.lastUsedAt >= ttlMs) {
        evictable.push({ pkgKey, kind: entry.kind, diskMB: entry.diskMB })
      }
    }
    return evictable
  }

  remove(pkgKey) {
    return this.entries.delete(pkgKey)
  }
}

export class CapabilityProvisioner {
  constructor({
    offlinePacks = [],
    apkCatalog = null,
    pluginInstaller = null,
    apkOverlayInstaller = null,
    approvalGate = null,
    refTable = null,
  } = {}) {
    this.offlinePacks = Array.isArray(offlinePacks) ? offlinePacks : []
    this.apkCatalog = apkCatalog
    this.pluginInstaller = pluginInstaller
    this.apkOverlayInstaller = apkOverlayInstaller
    this.approvalGate = approvalGate
    this.refTable = refTable ?? new CapabilityRefTable()
  }

  /**
   * Resolves the highest-priority source for a requested capability name.
   */
  resolveSource(name) {
    const offline = this.offlinePacks.find((p) => p.name === name && p.verified === true)
    if (offline) {
      return { source: 'offline-pack', entry: offline, requiresNetwork: false }
    }

    const apk = this.apkCatalog?.packages?.find((p) => p.name === name)
    if (apk) {
      const hasValidSig =
        apk.installable === true
        && typeof apk.sha256 === 'string'
        && SHA256_RE.test(apk.sha256)
        && typeof apk.alpineRsaKeyId === 'string'
        && apk.alpineRsaKeyId.trim().length > 0
      return {
        source: 'alpine-apk',
        entry: apk,
        requiresNetwork: true,
        signatureVerified: hasValidSig,
      }
    }

    return { source: 'npm-plugin', entry: { name }, requiresNetwork: true }
  }

  /**
   * Provisions a capability for `sessionId` with fail-closed verification and
   * reference-count tracking.
   */
  async provision({ name, sessionId }) {
    if (!name || !sessionId) {
      throw new TypeError('provision() requires both name and sessionId')
    }

    const resolved = this.resolveSource(name)

    if (resolved.source === 'offline-pack') {
      const refs = this.refTable.acquire(`offline:${name}`, sessionId, {
        kind: 'offline-pack',
        diskMB: resolved.entry.estimatedDiskMB ?? 0,
      })
      return { status: 'mounted', source: 'offline-pack', pkgKey: `offline:${name}`, refCount: refs }
    }

    if (resolved.source === 'alpine-apk') {
      if (this.apkCatalog?.installEnabled === false) {
        return {
          status: 'blocked',
          source: 'alpine-apk',
          reason: `APK "${name}" installation is disabled in catalog (installEnabled: false).`,
        }
      }
      if (!resolved.signatureVerified) {
        return {
          status: 'blocked',
          source: 'alpine-apk',
          reason: `APK "${name}" is pending signature pin (requires valid sha256 + alpineRsaKeyId).`,
        }
      }
      const riskTier = resolved.entry.riskTier ?? 'L2'
      if (this.approvalGate && riskTier === 'L2') {
        const approved = await this.approvalGate({
          sessionId,
          tool: 'capability.provision',
          riskTier,
          name,
          version: resolved.entry.version ?? 'pinned',
          summary: `Install signed Alpine APK ${name}@${resolved.entry.version ?? 'latest'}`,
          digest: resolved.entry.sha256,
          signer: resolved.entry.alpineRsaKeyId,
        })
        if (!approved) {
          return { status: 'denied', source: 'alpine-apk', reason: 'User denied L2 APK installation.' }
        }
      }
      if (typeof this.apkOverlayInstaller === 'function') {
        await this.apkOverlayInstaller(resolved.entry, sessionId)
      }
      const pkgKey = `apk:${name}@${resolved.entry.version ?? 'pinned'}`
      const refs = this.refTable.acquire(pkgKey, sessionId, {
        kind: 'alpine-apk',
        diskMB: resolved.entry.estimatedDiskMB ?? 2,
      })
      return { status: 'mounted', source: 'alpine-apk', pkgKey, refCount: refs }
    }

    // Remote pure-JS NPM plugin path
    if (this.approvalGate) {
      const approved = await this.approvalGate({
        sessionId,
        tool: 'capability.provision',
        riskTier: 'L2',
        name,
        version: 'pinned',
        summary: `Install pure-JS DSH plugin ${name}`,
      })
      if (!approved) {
        return { status: 'denied', source: 'npm-plugin', reason: 'User denied L2 plugin installation.' }
      }
    }
    if (typeof this.pluginInstaller === 'function') {
      await this.pluginInstaller(name, sessionId)
    }
    const pkgKey = `npm:${name}`
    const refs = this.refTable.acquire(pkgKey, sessionId, { kind: 'npm-plugin', diskMB: 4 })
    return { status: 'mounted', source: 'npm-plugin', pkgKey, refCount: refs }
  }

  releaseForSession(pkgKey, sessionId) {
    return this.refTable.release(pkgKey, sessionId)
  }

  async evictUnused({ ttlMs = 300_000, force = false, onEvict = null } = {}) {
    const targets = this.refTable.collectEvictable({ ttlMs, force })
    for (const item of targets) {
      if (typeof onEvict === 'function') {
        await onEvict(item)
      }
      this.refTable.remove(item.pkgKey)
    }
    return targets
  }
}
