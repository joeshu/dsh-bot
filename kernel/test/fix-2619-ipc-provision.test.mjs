import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  createProductionV4Provisioner,
  getProvisionerReadiness,
  loadAlpineApkCatalog,
} from '../runtime/v4-provisioner-wiring.mjs'
import { SessionWorkspaceIsolator } from '../runtime/session-workspace-isolator.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

const EXPECTED_PINS = {
  jq: { version: '1.8.2-r0', riskTier: 'L0', sha256: '09ef43b27c0fdda6f863b680713c78964a12e61be18beaaea7eba14d1dc07941' },
  git: { version: '2.52.1-r0', riskTier: 'L1', sha256: 'b7f80755f78ab9b52f62e5bd3c9d75986e13fced5917ce5348eb9ecb2cad2ab2' },
  ripgrep: { version: '15.1.0-r0', riskTier: 'L0', sha256: 'f162a28ef9e46b3ee55e238edb43b4e649bb52e1fddac52d3222f66717f1b7c6' },
  sqlite: { version: '3.53.4-r0', riskTier: 'L0', sha256: '55c5f9d617818f75d0cdfafdc8054629988e5a39422f19357e6f7d82ae429502' },
  curl: { version: '8.23.0-r0', riskTier: 'L2', sha256: '0cfccc09e110f49c6008f1969e0d203023934157ca62282fdb8752ea16eb2a66' },
}

test('F-IPC-1 & F-IPC-4: production wireV4Services provisioner mounts all 5 pinned Alpine APKs and enforces L2 approval', async () => {
  // Verify dsh-ios-entry.mjs actually uses the shared production wiring
  const entrySource = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  assert.match(entrySource, /runtime\.pluginManager\s*=\s*createIOSPluginManager\(/)
  assert.match(entrySource, /createProductionV4Provisioner\(\{\s*runtime,\s*rpc\s*\}\)/)
  assert.match(entrySource, /rpc\.handle\('session\.tools\.provisionStatus'/)

  // Load via exact production loader
  const loaded = loadAlpineApkCatalog()
  assert.equal(loaded.error, null, `Expected catalog to load cleanly: ${loaded.error}`)
  assert.equal(loaded.catalog.installEnabled, true)
  assert.equal(loaded.catalog.packages.length, 5)

  for (const [name, expected] of Object.entries(EXPECTED_PINS)) {
    const entry = loaded.catalog.packages.find((p) => p.name === name)
    assert.ok(entry, `Missing pinned package ${name}`)
    assert.equal(entry.version, expected.version)
    assert.equal(entry.riskTier, expected.riskTier)
    assert.equal(entry.sha256, expected.sha256)
    assert.equal(entry.alpineRsaKeyId, 'alpine-devel@lists.alpinelinux.org-616ae350')
  }

  const apkCalls = []
  const approvalCalls = []
  let approveNextL2 = false
  let apkTimeoutMs = null

  const runtime = { pluginManager: undefined }
  const rpc = {
    request: async (method, params, timeoutMs) => {
      if (method === 'native.apk.install') {
        apkCalls.push(params)
        apkTimeoutMs = timeoutMs
        return { installed: true, overlayId: `${params.name}@${params.version}`, sha256Verified: true, guestInstalled: true }
      }
      if (method === 'native.provision.approval') {
        approvalCalls.push(params)
        return { approved: approveNextL2 }
      }
      throw new Error(`Unexpected RPC method: ${method}`)
    },
  }

  const { provisioner } = createProductionV4Provisioner({ runtime, rpc })

  // L0/L1 packages (jq, ripgrep, sqlite, git) mount without L2 approval prompt
  for (const name of ['jq', 'ripgrep', 'sqlite', 'git']) {
    const resolved = provisioner.resolveSource(name)
    assert.equal(resolved.source, 'alpine-apk', `${name} must resolve to alpine-apk`)
    assert.equal(resolved.signatureVerified, true)
    const res = await provisioner.provision({ name, sessionId: 'main' })
    assert.equal(res.status, 'mounted', `Expected ${name} to mount`)
    assert.equal(res.source, 'alpine-apk')
  }
  assert.equal(approvalCalls.length, 0, 'L0/L1 APKs must not trigger L2 approval prompt')
  assert.equal(apkCalls.length, 4)

  // L2 package (curl): denied when user rejects approval (fail-closed, installer not called)
  approveNextL2 = false
  const deniedCurl = await provisioner.provision({ name: 'curl', sessionId: 'main' })
  assert.equal(deniedCurl.status, 'denied')
  assert.equal(deniedCurl.source, 'alpine-apk')
  assert.equal(approvalCalls.length, 1)
  assert.equal(approvalCalls[0].name, 'curl')
  assert.equal(approvalCalls[0].riskTier, 'L2')
  assert.equal(apkCalls.length, 4, 'Denied L2 APK must not invoke native.apk.install')

  // L2 package (curl): mounts when user approves
  approveNextL2 = true
  const mountedCurl = await provisioner.provision({ name: 'curl', sessionId: 'main' })
  assert.equal(mountedCurl.status, 'mounted')
  assert.equal(mountedCurl.source, 'alpine-apk')
  assert.equal(approvalCalls.length, 2)
  assert.equal(apkCalls.length, 5)
  assert.equal(apkCalls[4].name, 'curl')
  assert.equal(apkCalls[4].sha256, EXPECTED_PINS.curl.sha256)
  assert.equal(apkTimeoutMs, 90_000, 'native.apk.install must use an explicit 90s budget, not the 30s rpc default')
})

test('F-IPC-2 & F-IPC-4: runtime.pluginManager.install wiring handles unknown npm names without Plugin manager unavailable or deadlock', async () => {
  // Verify createIOSPluginManager returns { install, installFromNpm } delegating to installFromNpm
  const pmSource = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8')
  assert.match(pmSource, /async function installByName\(\{ name, version = '', sourceId = '' \} = \{\}\)/)
  assert.match(pmSource, /return\s*\{\s*install:\s*installByName,\s*installFromNpm:/)

  const isolator = new SessionWorkspaceIsolator()
  const rpc = {
    handle: () => {},
    notify: () => {},
    request: async (method) => {
      if (method === 'native.provision.approval') return { approved: true }
      throw new Error(`Unexpected RPC: ${method}`)
    },
  }
  const runtime = {
    pluginManager: undefined,
    profileRestartRequired: false,
    pluginMutationInProgress: false,
    preparingTurn: false,
    activeTurns: new Map(),
    activeAgents: new Map(),
  }

  // Exercise the real createIOSPluginManager when node_modules (semver) is installed;
  // otherwise use a faithful install({ name }) delegate matching createIOSPluginManager's return contract.
  let tmp = null
  try {
    const mod = await import('../runtime/ios-plugin-manager.mjs')
    tmp = mkdtempSync(path.join(tmpdir(), 'dsbot-2619-pm-'))
    const installAnchor = path.join(tmp, 'package.json')
    writeFileSync(installAnchor, JSON.stringify({ dependencies: {} }), 'utf8')
    runtime.pluginManager = mod.createIOSPluginManager({
      rpc,
      runtime,
      workspace: path.join(tmp, 'workspace'),
      profileDir: path.join(tmp, 'profile'),
      installAnchor,
      safeMode: false,
      drainAgents: async () => {},
    })
  } catch (err) {
    if (err?.code !== 'ERR_MODULE_NOT_FOUND') throw err
    runtime.pluginManager = {
      install: async ({ name }) => {
        if (name === 'demo-known-plugin') return { installed: true, name }
        throw new Error(`插件 "${name}" 未在当前启用的索引源中找到已钉死版本`)
      },
    }
  }

  try {
    assert.equal(typeof runtime.pluginManager?.install, 'function')
    const { provisioner } = createProductionV4Provisioner({ runtime, rpc })

    // Provisioning an unknown npm package inside the session mutation lock must:
    // 1) NOT deadlock on nested withMutationLock
    // 2) NOT throw 'Plugin manager unavailable'
    // 3) Throw an actionable error
    await assert.rejects(
      () => isolator.withMutationLock(() => provisioner.provision({ name: 'nonexistent-dsbot-pkg', sessionId: 'main' })),
      (err) => {
        assert.ok(err instanceof Error)
        assert.doesNotMatch(err.message, /Plugin manager unavailable/i)
        return true
      },
    )

    // Provisioning a known npm package via wired pluginManager succeeds without deadlock
    runtime.pluginManager = { install: async ({ name }) => ({ installed: true, name }) }
    const mounted = await isolator.withMutationLock(() =>
      provisioner.provision({ name: 'demo-known-plugin', sessionId: 'main' }),
    )
    assert.equal(mounted.status, 'mounted')
    assert.equal(mounted.source, 'npm-plugin')
  } finally {
    if (tmp) rmSync(tmp, { recursive: true, force: true })
  }
})

test('F-IPC-3: fail-closed readiness, installEnabled=false blocking, and Swift honest error/UI guards', async () => {
  // installEnabled: false blocks APK install fail-closed
  const loaded = loadAlpineApkCatalog()
  const disabledCatalog = { ...loaded.catalog, installEnabled: false }
  const { provisioner } = createProductionV4Provisioner({
    runtime: {},
    rpc: { request: async () => ({ installed: true }) },
    catalogResult: { catalog: disabledCatalog, catalogPath: 'test', error: null },
  })
  const blocked = await provisioner.provision({ name: 'jq', sessionId: 'main' })
  assert.equal(blocked.status, 'blocked')
  assert.match(blocked.reason, /installEnabled: false/)

  const readinessDisabled = getProvisionerReadiness({
    runtime: { pluginManager: { install: async () => {} } },
    apkCatalog: disabledCatalog,
    apkCatalogError: null,
  })
  assert.equal(readinessDisabled.ready, false)
  assert.equal(readinessDisabled.installEnabled, false)
  assert.ok(readinessDisabled.reason)

  const readinessReady = getProvisionerReadiness({
    runtime: { pluginManager: { install: async () => {} } },
    apkCatalog: loaded.catalog,
    apkCatalogError: null,
  })
  assert.equal(readinessReady.ready, true)
  assert.equal(readinessReady.apkCatalogLoaded, true)
  assert.equal(readinessReady.installEnabled, true)
  assert.equal(readinessReady.pluginManagerReady, true)
  assert.equal(readinessReady.packageCount, 5)

  // Swift source invariants: honest error formatter, real readiness gate, L2 approval alert, and balanced braces
  for (const rel of [
    'ios/Sources/Runtime/LocalAgentHost.swift',
    'ios/Sources/UI/PluginManagerView.swift',
    'ios/Sources/App/DSBotStandaloneApp.swift',
  ]) {
    const src = readFileSync(path.join(REPO_ROOT, rel), 'utf8')
    let depth = 0
    for (const ch of src) {
      if (ch === '{') depth += 1
      else if (ch === '}') depth -= 1
    }
    assert.equal(depth, 0, `${rel} has unbalanced braces (${depth})`)
  }
  const hostSwift = readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  assert.match(hostSwift, /native\.apk\.install/)
  assert.match(hostSwift, /native\.provision\.approval/)
  assert.match(hostSwift, /apkOverlayManager\.acquire\(/)
  assert.match(hostSwift, /插件管理器未挂载/)
  const pmSwift = readFileSync(path.join(REPO_ROOT, 'ios/Sources/UI/PluginManagerView.swift'), 'utf8')
  assert.match(pmSwift, /refreshProvisionerReadiness\(\)/)
  assert.match(pmSwift, /\.disabled\(!alpineProvisionReady\)/)
})
