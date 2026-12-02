import test from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import net from 'node:net'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import os from 'node:os'
import { buildSelfCheckDiagnostics } from '../runtime/selfcheck-evaluators.mjs'
import {
  REQUIRED_WEB_ROSTER_ENTRIES,
  appendMissingRosterEntriesToYaml,
  parseActivePatchNames,
  reconcileProfileWebRoster,
} from '../runtime/web-roster-repair.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

const FRONTEND_REQUIRED_ENTRIES = [
  '@deepseek-ai/dsh-client-modules',
  '@deepseek-ai/dsh-api-session-controller',
  '@deepseek-ai/dsh-client-ui-renderer',
  '@deepseek-ai/dsh-client-ui-layout',
  '@deepseek-ai/dsh-client-ui-session',
  '@deepseek-ai/dsh-client-ui-session-status',
  '@deepseek-ai/dsh-client-ui-session-panel',
  '@deepseek-ai/dsh-client-ui-plugin-manager',
  '@deepseek-ai/dsh-client-ui-chat',
  '@deepseek-ai/dsh-client-ui-sidebar',
]

test('Fix2618-A: cordis.patch.yml mounts all 10 frontend required entries (incl. ui-session-status) and auditWebBootRequiredEntries reports missing entries by name', () => {
  const patchYml = fs.readFileSync(
    path.join(REPO_ROOT, 'kernel/runtime/ios-profile-package/cordis.patch.yml'),
    'utf8'
  )
  // Strip YAML comments so comment mentions (like line 5) never fool the check
  const activeLines = patchYml
    .split('\n')
    .filter((line) => !line.trim().startsWith('#'))
    .join('\n')
  for (const pkg of FRONTEND_REQUIRED_ENTRIES) {
    assert.ok(
      activeLines.includes(`name: '${pkg}'`) || activeLines.includes(`name: "${pkg}"`) || activeLines.includes(`name: ${pkg}`),
      `cordis.patch.yml must mount required frontend entry ${pkg}`
    )
  }

  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const reqMatch = entrySrc.match(/const REQUIRED_WEB_BOOT_ENTRIES = \[[\s\S]*?\]/)
  const auditMatch = entrySrc.match(/function auditWebBootRequiredEntries\(targetCtx\) \{[\s\S]*?\n\}/)
  assert.ok(reqMatch && auditMatch, 'auditWebBootRequiredEntries must exist')
  const auditFn = new Function(`${reqMatch[0]}; ${auditMatch[0]}; return auditWebBootRequiredEntries`)()

  const partialCtx = {
    loader: {
      entries: () => FRONTEND_REQUIRED_ENTRIES
        .filter((n) => n !== '@deepseek-ai/dsh-client-ui-session-status')
        .map((name) => ({ options: { name } })),
    },
  }
  const audit = auditFn(partialCtx)
  assert.deepEqual(audit.missingEntries, ['@deepseek-ai/dsh-client-ui-session-status'])
  assert.deepEqual(audit.diagnostics, ['missing entry: @deepseek-ai/dsh-client-ui-session-status'])
})

test('Fix2618-B: S02 observability propagates real URLError codes and webUiInfo verifies loopback TCP + bindHost', async () => {
  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const probeMatch = entrySrc.match(/function probeLoopbackTcp\(port, timeoutMs = 1500\) \{[\s\S]*?\n\}/)
  assert.ok(probeMatch, 'probeLoopbackTcp must exist')
  const probeLoopbackTcp = new Function('net', `${probeMatch[0]}; return probeLoopbackTcp`)(net)

  // Live TCP server -> ok: true
  const srv = net.createServer()
  await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve))
  const port = srv.address().port
  try {
    const okRes = await probeLoopbackTcp(port, 1000)
    assert.equal(okRes.ok, true)
  } finally {
    await new Promise((resolve) => srv.close(resolve))
  }
  // Closed port -> ok: false
  const failRes = await probeLoopbackTcp(port, 1000)
  assert.equal(failRes.ok, false)
  assert.ok(failRes.error.length > 0)

  const engineSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckEngine.swift'), 'utf8')
  assert.ok(engineSwift.includes('(statusCode: Int, cookieCount: Int, urlErrorCode: Int?)'))
  assert.ok(engineSwift.includes('(error as? URLError)?.errorCode'))

  const hostSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  assert.ok(hostSwift.includes('lastLoopbackExchangeStatus'))
  assert.ok(hostSwift.includes('(error as? URLError)?.errorCode'))

  const webViewSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/UI/DSHWebUIView.swift'), 'utf8')
  assert.ok(webViewSwift.includes('if session.exchangeStatusCode < 0'))
})

test('Fix2618-C: diagnostics serialization precheck, INSTALL_DIR, live activePlugins, routingBudget error, and Swift prefetch retry', () => {
  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  assert.ok(entrySrc.includes("const INSTALL_DIR = fileURLToPath(new URL('./', import.meta.url))"))
  assert.ok(entrySrc.includes("join(INSTALL_DIR, 'node_modules', name, 'package.json')"))

  const sanMatch = entrySrc.match(/function sanitizeJsonValue\([\s\S]*?\n\}/)
  const preMatch = entrySrc.match(/function precheckDiagnosticsSerialization\(snapshot\) \{[\s\S]*?\n\}/)
  assert.ok(sanMatch && preMatch, 'precheckDiagnosticsSerialization must exist')
  const precheck = new Function(`${sanMatch[0]}; ${preMatch[0]}; return precheckDiagnosticsSerialization`)()

  const badObj = { ok: 1, big: 42n, sectionErrors: {} }
  badObj.self = badObj
  const cleaned = precheck(badObj)
  assert.doesNotThrow(() => JSON.stringify(cleaned))
  assert.ok(typeof cleaned.sectionErrors.serialization === 'string' && cleaned.sectionErrors.serialization.length > 0)
  assert.equal(cleaned.self, '[unserializable:circular]')

  // C4 + C5 + C6 in buildSelfCheckDiagnostics
  const pkgFileAnchor = path.join(REPO_ROOT, 'kernel/runtime/package.json')
  const snap = buildSelfCheckDiagnostics({
    installAnchor: pkgFileAnchor,
    costTracker: null,
    activePlugins: ['ds-bot', 'dsh-image-gen'],
    profileLayers: [],
  })
  assert.equal(snap.customEndpointCompat.adapterLoaded, true, 'C4: file-path installAnchor must resolve directory')
  assert.deepEqual(snap.activePlugins, ['ds-bot', 'dsh-image-gen'], 'C5: activePlugins returned directly')
  assert.equal(snap.sectionErrors.routingBudget, 'costTracker unavailable', 'C6: null budget sets sectionErrors.routingBudget')

  const expandedSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckExpandedChecks.swift'), 'utf8')
  assert.ok(expandedSwift.includes('prefetchRetry=1'))
  assert.ok(expandedSwift.includes('diagPrefetchErr='))
  assert.ok(expandedSwift.includes('记录缺失≠未激活'))
})

test('Fix2618-D: build-unsigned-ipa.sh wires PEP 730 framework packaging + resign-ios-ipa.sh and ios-ipa-build.yml runs D2 gate', () => {
  const buildSh = fs.readFileSync(path.join(REPO_ROOT, 'scripts/build-unsigned-ipa.sh'), 'utf8')
  assert.ok(buildSh.includes('lib-dynload') && buildSh.includes('package-python-ios-frameworks.py'))
  assert.ok(buildSh.includes('scripts/resign-ios-ipa.sh'))

  const workflow = fs.readFileSync(path.join(REPO_ROOT, '.github/workflows/ios-ipa-build.yml'), 'utf8')
  assert.ok(workflow.includes('Verify Python PEP 730 lib-dynload .fwork + Frameworks layout'))
  assert.ok(workflow.includes('pyext_*.framework'))

  const verifyPy = fs.readFileSync(path.join(REPO_ROOT, 'scripts/verify-unsigned-ipa.py'), 'utf8')
  assert.ok(verifyPy.includes('def macho_has_code_signature('))
  assert.ok(verifyPy.includes('dynloadPep730FrameworksVerified'))
})

test('Fix2618-E: flushPendingDeltas flushes buffered tail deltas with final:true when active.done is set', () => {
  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const fnMatch = entrySrc.match(/function flushPendingDeltas\(forceFinal = false\) \{[\s\S]*?\n    \}/)
  assert.ok(fnMatch, 'flushPendingDeltas(forceFinal = false) must exist')
  assert.ok(entrySrc.includes('activeTurn.flushDelta?.(true)'), 'chat.abort must flush before cancel')
  assert.ok(
    (entrySrc.includes('>= 96') && entrySrc.includes(', 16)')) || (entrySrc.includes('>= 512') && entrySrc.includes(', 24)')),
    'low-latency delta flush behavior preserved'
  )

  const notified = []
  const harness = new Function('rpc', 'runtime', 'id', 'botId', `
    let pendingContent = 'tail text'
    let pendingReasoning = ''
    let pendingTurnId = 't-1'
    let deltaFlushTimer = null
    ${fnMatch[0]}
    flushPendingDeltas(true)
    flushPendingDeltas(false)
  `)
  const active = { turnId: 't-1', done: true }
  const runtime = { activeTurns: new Map([['s-1', active]]) }
  harness({ notify: (method, payload) => notified.push({ method, payload }) }, runtime, 's-1', 'bot-1')
  assert.equal(notified.length, 1)
  assert.equal(notified[0].method, 'chat.delta')
  assert.equal(notified[0].payload.content, 'tail text')
  assert.equal(notified[0].payload.final, true)
})

test('Fix2618-F & G: python_exec describes native CPython 3.15 Route C, iSH PTY ensures local /etc/resolv.conf, and Swift braces balance', () => {
  const pyTool = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-host-package/ios-python-tool.mjs'), 'utf8')
  assert.ok(pyTool.includes('CPython 3.15') && !pyTool.includes('WebAssembly worker'))

  const engineSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentEngine.swift'), 'utf8')
  assert.ok(engineSwift.includes('native CPython 3.15 (Route C)'))
  assert.ok(!engineSwift.includes('local WebAssembly worker'))

  const ptySwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/ARM64GuestPTYCommandRunner.swift'), 'utf8')
  assert.ok(ptySwift.includes('/etc/resolv.conf') && ptySwift.includes('nameserver 1.1.1.1'))
  assert.ok(!/kali|vps/i.test(ptySwift), 'Terminal must stay strictly local-only')

  for (const rel of [
    'ios/Sources/Runtime/AppSelfCheckEngine.swift',
    'ios/Sources/Runtime/AppSelfCheckExpandedChecks.swift',
    'ios/Sources/Runtime/LocalAgentHost.swift',
    'ios/Sources/Runtime/LocalAgentEngine.swift',
    'ios/Sources/Runtime/ARM64GuestPTYCommandRunner.swift',
    'ios/Sources/UI/DSHWebUIView.swift',
    'ios/Sources/UI/ConnectorMarketplaceView.swift',
  ]) {
    const src = fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8')
    let depth = 0
    for (const ch of src) {
      if (ch === '{') depth += 1
      else if (ch === '}') depth -= 1
    }
    assert.equal(depth, 0, `Unbalanced braces in ${rel}: delta=${depth}`)
  }
})

test('WebBoot-FullAudit-1: every @deepseek-ai/* package mounted in ios-profile-package/cordis.patch.yml exists in package-lock.json (zero ghost packages)', () => {
  const lock = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/package-lock.json'), 'utf8'))
  const lockPkgs = new Set(
    Object.keys(lock.packages ?? {})
      .filter((k) => k.startsWith('node_modules/'))
      .map((k) => k.slice('node_modules/'.length)),
  )
  const patchYml = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-profile-package/cordis.patch.yml'), 'utf8')
  const mounted = parseActivePatchNames(patchYml)
  const ghostPackages = [...mounted].filter((pkg) => {
    if (!pkg.startsWith('@deepseek-ai/')) return false
    const basePkg = pkg.split('/').slice(0, 2).join('/')
    return !lockPkgs.has(basePkg)
  })
  assert.deepEqual(ghostPackages, [], `Ghost @deepseek-ai packages absent from package-lock.json: ${ghostPackages.join(', ')}`)
  assert.ok(!mounted.has('@deepseek-ai/dsh-client-ui-settings-plugins'))
  assert.ok(!mounted.has('@deepseek-ai/dsh-client-ui-settings-plugin-inventory'))
  assert.ok(mounted.has('@deepseek-ai/dsh-client-ui-session-panel'))
  assert.ok(mounted.has('@deepseek-ai/dsh-client-ui-plugin-manager'))
})

test('WebBoot-FullAudit-2: stale profile cordis.patch.yml is surgically healed without duplicating - insert: or touching approved patches', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-web-audit-'))
  try {
    const profileDir = path.join(tmp, 'profiles', 'dsbot-ios')
    const installDir = path.join(tmp, 'runtime')
    fs.mkdirSync(profileDir, { recursive: true })
    for (const entry of REQUIRED_WEB_ROSTER_ENTRIES) {
      const pkgDir = path.join(installDir, 'node_modules', entry.name)
      fs.mkdirSync(pkgDir, { recursive: true })
      fs.writeFileSync(path.join(pkgDir, 'package.json'), JSON.stringify({ name: entry.name, version: '0.2.3-alpha.2' }))
    }

    const staleBundlePath = path.join(tmp, 'stale-bundle.patch.yml')
    const staleBundleRows = REQUIRED_WEB_ROSTER_ENTRIES
      .filter((e) => !['ui-session-status', 'ui-session-panel', 'ui-plugin-manager'].includes(e.id))
      .map((e) => `    - id: ${e.id}\n      name: '${e.name}'`)
      .join('\n')
    fs.writeFileSync(staleBundlePath, `- insert:\n${staleBundleRows}\n`, 'utf8')

    const existingProfileYaml = [
      '# Approved user/plugin overrides (must stay byte-for-byte intact)',
      '- id: dsh-purge-safe',
      '  config:',
      '    personaApproved: true',
      '- insert:',
      '    - id: custom-user-plugin',
      "      name: 'my-custom-plugin'",
      '',
    ].join('\n')
    const profilePatchPath = path.join(profileDir, 'cordis.patch.yml')
    fs.writeFileSync(profilePatchPath, existingProfileYaml, 'utf8')

    const report = reconcileProfileWebRoster({ profileDir, installDir, bundlePatchPath: staleBundlePath })
    assert.equal(report.repaired, true)
    assert.deepEqual(report.added, [
      '@deepseek-ai/dsh-client-ui-session-status',
      '@deepseek-ai/dsh-client-ui-session-panel',
      '@deepseek-ai/dsh-client-ui-plugin-manager',
    ])

    const healed = fs.readFileSync(profilePatchPath, 'utf8')
    assert.ok(healed.includes('personaApproved: true'))
    assert.ok(healed.includes("name: 'my-custom-plugin'"))
    assert.equal((healed.match(/^- insert:/gm) ?? []).length, 1, 'Must never create a second top-level - insert: block')
    assert.ok(healed.includes('# Approved user/plugin overrides (must stay byte-for-byte intact)'))
    const active = parseActivePatchNames(healed)
    assert.ok(active.has('@deepseek-ai/dsh-client-ui-session-status'))
    assert.ok(active.has('@deepseek-ai/dsh-client-ui-session-panel'))
    assert.ok(active.has('@deepseek-ai/dsh-client-ui-plugin-manager'))
    // Packages absent from 0.2.3-alpha.2 must never be inserted
    assert.ok(!active.has('@deepseek-ai/dsh-client-ui-slots'))
    assert.ok(!active.has('@deepseek-ai/dsh-client-ui-primitives'))

    const second = reconcileProfileWebRoster({ profileDir, installDir, bundlePatchPath: staleBundlePath })
    assert.equal(second.repaired, false)
    assert.equal(fs.readFileSync(profilePatchPath, 'utf8'), healed)
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
})

test('WebBoot-FullAudit-3: healthy bundle leaves profile cordis.patch.yml untouched and skips uninstalled optional entries', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-web-healthy-'))
  try {
    const profileDir = path.join(tmp, 'profiles', 'dsbot-ios')
    const installDir = path.join(tmp, 'runtime')
    fs.mkdirSync(profileDir, { recursive: true })
    for (const entry of REQUIRED_WEB_ROSTER_ENTRIES) {
      const pkgDir = path.join(installDir, 'node_modules', entry.name)
      fs.mkdirSync(pkgDir, { recursive: true })
      fs.writeFileSync(path.join(pkgDir, 'package.json'), JSON.stringify({ name: entry.name }))
    }

    const original = '# untouched\n[]\n'
    const profilePatchPath = path.join(profileDir, 'cordis.patch.yml')
    fs.writeFileSync(profilePatchPath, original, 'utf8')

    const repoBundlePath = path.join(REPO_ROOT, 'kernel/runtime/ios-profile-package/cordis.patch.yml')
    const report = reconcileProfileWebRoster({ profileDir, installDir, bundlePatchPath: repoBundlePath })
    assert.equal(report.repaired, false)
    assert.deepEqual(report.added, [])
    assert.equal(fs.readFileSync(profilePatchPath, 'utf8'), original)

    // If a future DSH upgrade installs ui-slots into node_modules, it is healed automatically
    const slotsDir = path.join(installDir, 'node_modules', '@deepseek-ai/dsh-client-ui-slots')
    fs.mkdirSync(slotsDir, { recursive: true })
    fs.writeFileSync(path.join(slotsDir, 'package.json'), JSON.stringify({ name: '@deepseek-ai/dsh-client-ui-slots' }))

    const upgradeReport = reconcileProfileWebRoster({ profileDir, installDir, bundlePatchPath: repoBundlePath })
    assert.equal(upgradeReport.repaired, true)
    assert.deepEqual(upgradeReport.added, ['@deepseek-ai/dsh-client-ui-slots'])

    const appended = appendMissingRosterEntriesToYaml('# keep\n- id: custom\n  disabled: false\n', [
      { id: 'ui-session-status', name: '@deepseek-ai/dsh-client-ui-session-status' },
    ])
    assert.equal(appended.changed, true)
    assert.ok(appended.content.startsWith('# keep\n- id: custom\n  disabled: false\n'))
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
})

test('WebBoot-FullAudit-4: Swift loopback cookie cache guard, direct-token fallback, boot stall watchdog, and purge isolation', () => {
  const hostSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  assert.ok(!hostSwift.includes('(!cached.cookies.isEmpty || cached.exchangeStatusCode == 200)'), 'Must not cache 0-cookie sessions')

  const webViewSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/UI/DSHWebUIView.swift'), 'utf8')
  assert.ok(webViewSwift.includes('if session.authenticated && cookies.isEmpty'))
  assert.ok(webViewSwift.includes('direct-tok-fallback'))
  assert.ok(webViewSwift.includes('webBootStalled'))
  assert.ok(webViewSwift.includes('webBootResolved'))
  assert.ok(webViewSwift.includes('__DSH_BOOT_READY__'))

  const pmSrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8')
  assert.ok(pmSrc.includes("join(dshHome, 'dsh-purge-safe', 'writable-host', 'node_modules')"))
  assert.ok(pmSrc.includes('process.env.DSH_BASE = writableAiBase'))

  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const repairIdx = entrySrc.indexOf('reconcileProfileWebRoster({')
  const loadIdx = entrySrc.indexOf("loadProfileDirectory('dsh', PROFILE_DIR")
  assert.ok(repairIdx > 0 && loadIdx > repairIdx, 'reconcileProfileWebRoster must run before loadProfileDirectory in boot()')

  // preparePurgeSafeIOSOverlay writes ONLY .dsbot-ios-plugin-compat.patch.yml, never cordis.patch.yml
  const overlayMatch = entrySrc.match(/async function preparePurgeSafeIOSOverlay\(enabled\) \{[\s\S]*?\n\}/)
  assert.ok(overlayMatch, 'preparePurgeSafeIOSOverlay must exist')
  assert.ok(overlayMatch[0].includes('.dsbot-ios-plugin-compat.patch.yml'))
  assert.ok(!overlayMatch[0].includes('cordis.patch.yml'))
  assert.ok(!overlayMatch[0].includes('dsh-client-ui-'))
})
