/**
 * Production CapabilityProvisioner wiring shared by `wireV4Services()` in
 * `dsh-ios-entry.mjs` and regression tests.
 *
 * Ownership split (explicit):
 * - JS (`CapabilityProvisioner` + this module): loads pinned `alpine-apk-catalog.json`,
 *   enforces fail-closed RSA key + SHA-256 policy, gates L2 installs via `approvalGate`,
 *   tracks session refCounts, and delegates npm installs to `runtime.pluginManager.install`.
 * - Swift (`LocalAgentHost` + `ApkOverlayManager` + `ARM64GuestPTYCommandRunner`):
 *   handles `native.apk.install` (downloads `.apk`, verifies SHA-256 via `ApkOverlayManager.acquire`,
 *   and installs into the live iSH Alpine guest via `apk add`) and `native.provision.approval`
 *   (presents explicit user approval UI for L2 installs).
 */

import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { CapabilityProvisioner } from './capability-provisioner.mjs'

const SHA256_RE = /^[0-9a-f]{64}$/

export function loadAlpineApkCatalog(candidateURLs = [
  new URL('./alpine-apk-catalog.json', import.meta.url),
  new URL('../../scripts/alpine-apk-catalog.json', import.meta.url),
]) {
  const tried = []
  for (const url of candidateURLs) {
    const filePath = typeof url === 'string' ? url : fileURLToPath(url)
    tried.push(filePath)
    try {
      const raw = readFileSync(filePath, 'utf8')
      const parsed = JSON.parse(raw)
      if (!parsed || typeof parsed !== 'object' || !Array.isArray(parsed.packages) || parsed.packages.length === 0) {
        return {
          catalog: null,
          catalogPath: filePath,
          error: 'APK catalog is malformed or contains no packages.',
        }
      }
      return { catalog: parsed, catalogPath: filePath, error: null }
    } catch (error) {
      if (error?.code === 'ENOENT') continue
      return {
        catalog: null,
        catalogPath: filePath,
        error: `Failed to load APK catalog: ${error?.message ?? String(error)}`,
      }
    }
  }
  return {
    catalog: null,
    catalogPath: null,
    error: `APK catalog not found (searched: ${tried.join(', ')})`,
  }
}

export function getProvisionerReadiness({ runtime, apkCatalog, apkCatalogError } = {}) {
  const packages = Array.isArray(apkCatalog?.packages) ? apkCatalog.packages : []
  const apkCatalogLoaded = packages.length > 0
  const installEnabled = apkCatalog?.installEnabled === true
  const pluginManagerReady = typeof runtime?.pluginManager?.install === 'function'
  const ready = apkCatalogLoaded && installEnabled
  let reason = null
  if (apkCatalogError) {
    reason = apkCatalogError
  } else if (!apkCatalogLoaded) {
    reason = 'APK 目录未加载'
  } else if (!installEnabled) {
    reason = 'APK 目录已禁用安装 (installEnabled: false)'
  }
  return {
    ready,
    apkCatalogLoaded,
    installEnabled,
    packageCount: packages.length,
    alpineRelease: apkCatalog?.alpineRelease ?? null,
    architecture: apkCatalog?.architecture ?? null,
    pluginManagerReady,
    approvalGateWired: true,
    apkOverlayInstallerWired: true,
    reason,
    packages: packages.map((pkg) => ({
      name: pkg.name,
      version: pkg.version ?? '',
      riskTier: pkg.riskTier ?? 'L2',
      estimatedDiskMB: pkg.estimatedDiskMB ?? 0,
      installable: pkg.installable === true,
      sha256Pinned: typeof pkg.sha256 === 'string' && SHA256_RE.test(pkg.sha256),
      signerPinned: typeof pkg.alpineRsaKeyId === 'string' && pkg.alpineRsaKeyId.trim().length > 0,
    })),
  }
}

export function createProductionV4Provisioner({
  runtime,
  rpc,
  catalogResult = loadAlpineApkCatalog(),
  apkOverlayInstaller = null,
  approvalGate = null,
  pluginInstaller = null,
  offlinePacks = [],
  refTable = undefined,
} = {}) {
  const apkCatalog = catalogResult?.catalog ?? null
  const apkCatalogError = catalogResult?.error ?? null

  if (runtime && typeof runtime === 'object') {
    runtime.apkCatalog = apkCatalog
    runtime.apkCatalogPath = catalogResult?.catalogPath ?? null
    runtime.apkCatalogError = apkCatalogError
  }

  const resolvedApkOverlayInstaller = typeof apkOverlayInstaller === 'function'
    ? apkOverlayInstaller
    : async (entry, sessionId) => {
        if (!rpc || typeof rpc.request !== 'function') {
          throw new Error('Native APK overlay installer unavailable (IPC rpc.request missing)')
        }
        // NOTE: explicit 90s budget (not the 30s rpc.request default), matching the
        // Swift-side 90s provision budget in provisionSessionTool. The install
        // downloads the .apk and runs a guest `apk add` that downloads again, so
        // the 30s default would fail slow networks while Swift is still waiting.
        // (With a slow L2 approval the 90s Swift budget is the binding constraint;
        // that path is fail-safe: the install finishes in the background and a
        // retry reuses the verified overlay.)
        const res = await rpc.request('native.apk.install', {
          sessionId,
          name: entry.name,
          version: entry.version,
          sha256: entry.sha256,
          alpineRsaKeyId: entry.alpineRsaKeyId,
          alpineRelease: apkCatalog?.alpineRelease ?? '3.23.8',
          architecture: apkCatalog?.architecture ?? 'aarch64',
          dependencies: Array.isArray(entry.dependencies) ? entry.dependencies : [],
          riskTier: entry.riskTier ?? 'L2',
          estimatedDiskMB: entry.estimatedDiskMB ?? 0,
        }, 90_000)
        if (!res || res.installed !== true) {
          throw new Error(res?.error || `Native APK overlay install failed for ${entry.name}`)
        }
        return res
      }

  const resolvedApprovalGate = typeof approvalGate === 'function'
    ? approvalGate
    : async (request) => {
        if (!rpc || typeof rpc.request !== 'function') {
          // Fail-closed: never auto-approve L2 installs when approval transport is absent.
          return false
        }
        try {
          const res = await rpc.request('native.provision.approval', {
            sessionId: request.sessionId,
            tool: request.tool,
            riskTier: request.riskTier ?? 'L2',
            name: request.name ?? '',
            version: request.version ?? '',
            summary: request.summary ?? '',
            digest: request.digest ?? null,
            signer: request.signer ?? null,
          })
          return res?.approved === true
        } catch {
          return false
        }
      }

  const resolvedPluginInstaller = typeof pluginInstaller === 'function'
    ? pluginInstaller
    : async (name, sessionId) => {
        if (!runtime?.pluginManager?.install) {
          throw new Error('Plugin manager unavailable')
        }
        // NOTE: Do NOT wrap in v4WorkspaceIsolator.withMutationLock here —
        // `session.tools.provision` already holds the non-reentrant mutation lock.
        return runtime.pluginManager.install({ name, sessionId })
      }

  const provisioner = new CapabilityProvisioner({
    offlinePacks,
    apkCatalog,
    apkOverlayInstaller: resolvedApkOverlayInstaller,
    approvalGate: resolvedApprovalGate,
    pluginInstaller: resolvedPluginInstaller,
    ...(refTable ? { refTable } : {}),
  })

  return {
    provisioner,
    apkCatalog,
    apkCatalogPath: catalogResult?.catalogPath ?? null,
    apkCatalogError,
  }
}
