import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import {
  SESSION_STATES,
  SessionLifecycleManager,
  SessionToolManifestStore,
  SessionToolRegistry,
  createSessionServiceProxy,
} from '../runtime/session-tool-registry.mjs'
import { LazyHydrator } from '../runtime/lazy-hydrator.mjs'
import {
  ToolSearchEngine,
  buildDeferredDeclarations,
  estimateDeclarationTokens,
} from '../runtime/tool-search.mjs'
import { IntentRouter } from '../runtime/intent-router.mjs'
import {
  CapabilityProvisioner,
  CapabilityRefTable,
} from '../runtime/capability-provisioner.mjs'
import { SkillDistiller } from '../runtime/skill-distiller.mjs'
import { SessionWorkspaceIsolator } from '../runtime/session-workspace-isolator.mjs'
import {
  RISK_TIERS,
  CapabilityLeaseStore,
  classifyRiskTier,
} from '../runtime/ios-host-package/approval.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '..', '..')

test('P0-1: SessionToolRegistry enforces DSH #10348 agent.ctx isolation and 4-state lifecycle', async () => {
  const rootCtx = { isRoot: true, plugin: () => ({ dispose() {} }) }
  const disposed = []
  const makeAgentCtx = (sid) => ({
    sessionId: sid,
    plugin(_def, cfg) {
      return {
        sessionId: cfg.sessionId,
        dispose() { disposed.push(`${sid}:${cfg.toolName}`) },
      }
    },
  })

  const releasedRefs = []
  const mgr = new SessionLifecycleManager({
    rootCtx,
    onReleaseRef: (pkgRef, sid, reason) => releasedRefs.push({ pkgRef, sid, reason }),
  })

  const regA = mgr.getOrCreate('sess-A')
  const regB = mgr.getOrCreate('sess-B')
  const ctxA = makeAgentCtx('sess-A')
  const ctxB = makeAgentCtx('sess-B')

  // Reject mounting dynamic tool on rootCtx (DSH #10348)
  await assert.rejects(
    () => regA.mount({ toolId: 'evil-global', plugin: {}, config: { toolName: 'evil' } }, rootCtx),
    /Scope violation/,
  )

  // Mount tool on session A only -> session B sees 0 bytes change
  await regA.mount({
    toolId: 'tool_search',
    name: 'tool_search',
    core: true,
    plugin: {},
    config: { toolName: 'tool_search' },
  }, ctxA)
  await regA.mount({
    toolId: 'jq-cli',
    name: 'jq',
    packageRef: 'apk:jq',
    deferLoading: true,
    plugin: {},
    config: { toolName: 'jq' },
  }, ctxA)

  assert.equal(regA.listVisibleSchemas().length, 2)
  assert.equal(regB.listVisibleSchemas().length, 0)

  // Hibernate session A: non-core fiber disposed, core retained, manifest persisted
  mgr.setForeground('sess-B')
  const hibernated = await mgr.hibernateIdle({ force: true })
  assert.deepEqual(hibernated, ['sess-A'])
  assert.equal(regA.state, SESSION_STATES.HIBERNATED)
  assert.equal(regA.activeFiberCount, 1)
  assert.ok(disposed.includes('sess-A:jq'))

  // Rehydrate session A transparently
  const restored = await regA.rehydrate(ctxA, (entry) => ({
    ...entry,
    plugin: {},
    config: { toolName: entry.name },
  }))
  assert.equal(restored, 1)
  assert.equal(regA.state, SESSION_STATES.ACTIVE)
  assert.equal(regA.activeFiberCount, 2)

  // Archive session A: all fibers disposed, refCount released
  const archiveCount = await mgr.archiveSession('sess-A')
  assert.equal(archiveCount, 2)
  assert.equal(releasedRefs.length, 1)
  assert.equal(releasedRefs[0].pkgRef, 'apk:jq')
  assert.equal(mgr.getStats().activeFibers, 0)
})

test('P0-1: Cordis L98 session service proxy injects sessionId without mutating global service', () => {
  const calls = []
  const globalSvc = {
    query(opts) {
      calls.push(opts)
      return opts.sessionId
    },
  }
  const proxy = createSessionServiceProxy(globalSvc, 'sess-isolated')
  assert.equal(proxy.__scopedSessionId, 'sess-isolated')
  assert.equal(proxy.query({ sql: 'SELECT 1' }), 'sess-isolated')
  assert.equal(calls[0].sql, 'SELECT 1')
})

test('P0-2: LazyHydrator splits Stage A fast boot from single-flight Stage B hydration', async () => {
  const hydrator = new LazyHydrator()
  let loadCount = 0
  hydrator.register('preset:ptc-python', async () => {
    loadCount += 1
    await new Promise((r) => setTimeout(r, 15))
    return { preset: 'ptc-python', ready: true }
  })

  const boot = await hydrator.bootCore([async () => {}])
  assert.equal(boot.ready, true)
  assert.ok(boot.stageATimingMs < 1500)
  assert.equal(hydrator.isHydrated('preset:ptc-python'), false)

  // Concurrent calls share single-flight promise
  const [r1, r2] = await Promise.all([
    hydrator.ensure('preset:ptc-python'),
    hydrator.ensure('preset:ptc-python'),
  ])
  assert.equal(loadCount, 1)
  assert.deepEqual(r1, r2)
  assert.equal(hydrator.isHydrated('preset:ptc-python'), true)
})

test('P0-2: ToolSearchEngine & buildDeferredDeclarations enforce DSH #10163 and cut token overhead >= 95%', () => {
  const bigTools = Array.from({ length: 150 }, (_, i) => ({
    name: `ext_tool_${i}`,
    description: `Extended capability number ${i} with detailed schema documentation and usage notes for mobile agent workflows.`,
    input_schema: {
      type: 'object',
      properties: {
        targetPath: { type: 'string', description: 'Workspace-scoped path' },
        options: { type: 'object', description: 'Execution options' },
      },
      required: ['targetPath'],
    },
    defer_loading: true,
  }))

  const deferredDecls = buildDeferredDeclarations(bigTools)
  const nonDeferredCount = deferredDecls.filter((d) => d.defer_loading === false).length
  assert.ok(nonDeferredCount >= 1, 'Must keep >= 1 non-deferred tool (DSH #10163)')

  const eagerTokens = estimateDeclarationTokens(bigTools.map((t) => ({ ...t, defer_loading: false })))
  const deferredTokens = estimateDeclarationTokens(deferredDecls)
  const reduction = 1 - deferredTokens / eagerTokens
  assert.ok(reduction >= 0.95, `Expected >= 95% reduction, got ${(reduction * 100).toFixed(2)}%`)

  const engine = new ToolSearchEngine()
  const res = engine.search('jq json', {
    installedTools: [{ name: 'ext_tool_1', description: 'misc' }],
    apkCatalog: [{ name: 'jq', description: 'Lightweight JSON processor', installable: false, riskTier: 'L0' }],
  })
  assert.equal(res.installCandidates.length, 1)
  assert.equal(res.installCandidates[0].name, 'jq')
})

test('P1-2: IntentRouter & CapabilityProvisioner enforce fail-closed APK verification and refCount eviction', async () => {
  const router = new IntentRouter()
  const routed = router.route({
    prompt: '请帮我用 jq 解析这个 JSON 日志并用 rg 搜索错误',
    workspaceExtensions: ['.json', '.swift'],
  })
  const names = routed.map((r) => r.name)
  assert.ok(names.includes('jq'))
  assert.ok(names.includes('ripgrep'))

  const catalog = JSON.parse(
    readFileSync(path.join(REPO_ROOT, 'scripts/alpine-apk-catalog.json'), 'utf8'),
  )
  assert.equal(catalog.schemaVersion, 2)

  const refTable = new CapabilityRefTable()
  const provisioner = new CapabilityProvisioner({
    offlinePacks: [{ name: 'offline-jq', verified: true, estimatedDiskMB: 1.2 }],
    apkCatalog: catalog,
    refTable,
  })

  // All 5 pinned APKs in scripts/alpine-apk-catalog.json must pass fail-closed verification
  for (const pkg of catalog.packages) {
    const resolved = provisioner.resolveSource(pkg.name)
    assert.equal(resolved.source, 'alpine-apk')
    assert.equal(resolved.signatureVerified, true, `Expected ${pkg.name} to pass fail-closed signature check`)
    const res = await provisioner.provision({ name: pkg.name, sessionId: 's1' })
    assert.equal(res.status, 'mounted', `Expected pinned APK ${pkg.name} to mount`)
  }

  // Synthetic unpinned APK must still be fail-closed blocked
  const unpinnedProvisioner = new CapabilityProvisioner({
    apkCatalog: { packages: [{ name: 'unpinned-pkg', installable: false, sha256: null, alpineRsaKeyId: null }] },
  })
  const blocked = await unpinnedProvisioner.provision({ name: 'unpinned-pkg', sessionId: 's1' })
  assert.equal(blocked.status, 'blocked')

  // Verified offline pack mounts with zero network & tracks refCount
  const mounted1 = await provisioner.provision({ name: 'offline-jq', sessionId: 's1' })
  const mounted2 = await provisioner.provision({ name: 'offline-jq', sessionId: 's2' })
  assert.equal(mounted1.status, 'mounted')
  assert.equal(mounted2.refCount, 2)

  provisioner.releaseForSession(mounted1.pkgKey, 's1')
  assert.equal(refTable.refCount(mounted1.pkgKey), 1)
  provisioner.releaseForSession(mounted1.pkgKey, 's2')
  assert.equal(refTable.refCount(mounted1.pkgKey), 0)

  const evicted = await provisioner.evictUnused({ force: true })
  assert.equal(evicted.length, 1)
  assert.equal(evicted[0].pkgKey, mounted1.pkgKey)
})

test('P1-3: Three-tier risk classification & CapabilityLeaseStore enforce L0/L1/L2 rules', () => {
  assert.equal(classifyRiskTier({ toolName: 'read', path: '/workspace/a.txt' }), RISK_TIERS.L0)
  assert.equal(classifyRiskTier({ toolName: 'write', path: '/workspace/a.txt' }), RISK_TIERS.L1)
  assert.equal(classifyRiskTier({ toolName: 'write', path: '/etc/passwd' }), RISK_TIERS.L2)
  assert.equal(classifyRiskTier({ toolName: 'write', path: '/workspace/../secret' }), RISK_TIERS.L2)
  assert.equal(classifyRiskTier({ toolName: 'capability.provision', isSupplyChain: true }), RISK_TIERS.L2)

  const store = new CapabilityLeaseStore()
  assert.throws(
    () => store.grant({ sessionId: 's1', toolPattern: 'apk.install', riskTier: RISK_TIERS.L2 }),
    /cannot be granted/,
  )

  const now = 1_000_000
  store.grant({
    sessionId: 's1',
    toolPattern: 'write',
    riskTier: RISK_TIERS.L1,
    allowedPathPrefixes: ['/workspace/sessions/s1'],
    maxCalls: 2,
    ttlMs: 60_000,
    now,
  })

  // L0 auto-allows
  assert.equal(
    store.evaluate({ sessionId: 's1', toolName: 'read', riskTier: RISK_TIERS.L0, now }).decision,
    'auto-allow',
  )
  // L1 inside allowed prefix uses lease
  const hit1 = store.evaluate({
    sessionId: 's1',
    toolName: 'write',
    targetPath: '/workspace/sessions/s1/out.md',
    riskTier: RISK_TIERS.L1,
    now: now + 1000,
  })
  assert.equal(hit1.decision, 'allow-by-lease')
  assert.equal(hit1.remainingCalls, 1)

  // L1 outside allowed prefix is denied silent reuse
  const escaped = store.evaluate({
    sessionId: 's1',
    toolName: 'write',
    targetPath: '/workspace/sessions/s2/other.md',
    riskTier: RISK_TIERS.L1,
    now: now + 1000,
  })
  assert.equal(escaped.decision, 'require-approval')

  // L2 always requires explicit approval
  assert.equal(
    store.evaluate({ sessionId: 's1', toolName: 'apk.install', riskTier: RISK_TIERS.L2, now }).decision,
    'require-explicit-approval',
  )
})

test('P2-2: SkillDistiller extracts recurring tool chains while excluding private sessions', () => {
  const distiller = new SkillDistiller({ minChainLength: 2, minOccurrences: 2 })
  const events = [
    { type: 'tool/call', data: { callId: 'c1', name: 'ripgrep', arguments: { pattern: 'foo' } } },
    { type: 'tool/result', data: { callId: 'c1', isError: false } },
    { type: 'tool/call', data: { callId: 'c2', name: 'python_ptc', arguments: { code: 'x=1' } } },
    { type: 'tool/result', data: { callId: 'c2', isError: false } },
  ]
  const skills = distiller.distill([
    { sessionId: 's1', isPrivate: false, events },
    { sessionId: 's2', isPrivate: false, events },
    { sessionId: 'priv1', isPrivate: true, events },
  ])
  assert.equal(skills.length, 1)
  assert.equal(skills[0].occurrences, 2)
  assert.equal(skills[0].sourceSessionCount, 2)
  assert.equal(skills[0].requiresUserConfirmation, true)
})

test('P2-2: SessionWorkspaceIsolator fences paths and serializes concurrent profile mutations', async () => {
  const iso = new SessionWorkspaceIsolator({ maxBackgroundConcurrent: 1 })
  assert.equal(iso.resolveScopedPath('sess-1', 'notes/a.md'), '/workspace/sessions/sess-1/notes/a.md')
  assert.throws(() => iso.resolveScopedPath('sess-1', '../../etc/hosts'), /Path escape blocked/)

  assert.equal(iso.admitTurn('bg-1', { isForeground: false }).admitted, true)
  assert.equal(iso.admitTurn('bg-2', { isForeground: false }).admitted, false)
  assert.equal(iso.admitTurn('fg-1', { isForeground: true }).admitted, true)

  const order = []
  await Promise.all([
    iso.withMutationLock(async () => {
      order.push('start-1')
      await new Promise((r) => setTimeout(r, 20))
      order.push('end-1')
    }),
    iso.withMutationLock(async () => {
      order.push('start-2')
      order.push('end-2')
    }),
  ])
  assert.deepEqual(order, ['start-1', 'end-1', 'start-2', 'end-2'])
})

test('P0/P1/P2 Swift & JS integration markers exist cleanly', () => {
  const arbiter = readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/TriEngineMemoryArbiter.swift'), 'utf8')
  assert.ok(arbiter.includes('enforcePressureLadder'))
  const ptyProto = readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/ARM64GuestPTYProtocol.swift'), 'utf8')
  assert.ok(ptyProto.includes('case windowUpdate = 0x06'))
  assert.ok(ptyProto.includes('case pipeStdout = 0x87'))
  const subprocess = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-host-package/ios-subprocess.mjs'), 'utf8')
  assert.ok(subprocess.includes('native.guest_subprocess.window_update'))
  assert.ok(subprocess.includes('native.guest_subprocess.chunk'))
  const store = new SessionToolManifestStore()
  store.save('s-test', SESSION_STATES.ACTIVE, [{ toolId: 't1' }])
  assert.equal(store.load('s-test').tools.length, 1)
})

import { EventEmitter } from 'node:events'
import { IPCRpcEndpoint, encodeFrame } from '../runtime/ipc-protocol.mjs'

test('Audit-1: every relative .mjs imported by dsh-ios-entry.mjs is bundled in prepare-dsh-runtime.py & verify-unsigned-ipa.py', () => {
  const entrySrc = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const prepSrc = readFileSync(path.join(REPO_ROOT, 'scripts/prepare-dsh-runtime.py'), 'utf8')
  const verifySrc = readFileSync(path.join(REPO_ROOT, 'scripts/verify-unsigned-ipa.py'), 'utf8')
  const relImports = [...entrySrc.matchAll(/from\s+['"]\.\/([a-zA-Z0-9._-]+\.mjs)['"]/g)].map((m) => m[1])
  assert.ok(relImports.length >= 9, `Expected >=9 relative imports, got ${relImports.length}`)
  for (const mod of relImports) {
    assert.ok(prepSrc.includes(mod), `prepare-dsh-runtime.py missing ${mod}`)
    assert.ok(verifySrc.includes(mod), `verify-unsigned-ipa.py missing ${mod}`)
  }
})

test('Audit-2: IPCRpcEndpoint.onNotification 1-arg contract works cleanly with chunk streaming notifications', async () => {
  const transport = new EventEmitter()
  const sent = []
  transport.write = (buf) => sent.push(buf)
  const rpc = new IPCRpcEndpoint(transport)

  const received = []
  const unsub = rpc.onNotification((method, params) => {
    if (method === 'native.guest_subprocess.chunk') received.push(params)
  })
  assert.equal(typeof unsub, 'function')

  transport.emit('data', encodeFrame({
    jsonrpc: '2.0',
    method: 'native.guest_subprocess.chunk',
    params: { processId: 'p1', stream: 'stdout', dataBase64: Buffer.from('hello').toString('base64') },
  }))

  assert.equal(received.length, 1)
  assert.equal(received[0].processId, 'p1')
  assert.equal(Buffer.from(received[0].dataBase64, 'base64').toString('utf8'), 'hello')
  unsub()
  rpc.close()
})

test('Audit-3: approval.mjs apply(ctx) wires classifyRiskTier & CapabilityLeaseStore into fs/write-intent', () => {
  const src = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-host-package/approval.mjs'), 'utf8')
  assert.ok(src.includes('const riskTier = classifyRiskTier('))
  assert.ok(src.includes('runtime.capabilityLeases.evaluate('))
  assert.ok(src.includes('riskTier !== RISK_TIERS.L2'))
  assert.ok(src.includes("outcome === 'allowed-session'"))
})

test('Audit-4: v4 services are constructed AFTER ctx exists (ordering bug fixed)', () => {
  const src = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  // Old bug: top-level `const v4Lifecycle = new SessionLifecycleManager({ rootCtx: ctx })`
  // ran at module evaluation, when ctx was still undefined, silently killing
  // the DSH #10348 rootCtx guard.
  assert.ok(!src.includes('const v4Lifecycle = new SessionLifecycleManager'), 'v4Lifecycle must not be constructed at module top-level')
  assert.ok(src.includes('let v4Lifecycle'), 'v4 services must be let-declared for late wiring')
  assert.ok(src.includes('async function wireV4Services()'), 'wireV4Services must exist')
  assert.ok(src.includes('new SessionLifecycleManager({ rootCtx: ctx })'), 'SessionLifecycleManager must receive the live ctx')
  const ctxAssign = src.indexOf('ctx = application.ctx')
  const wireCall = src.indexOf('await wireV4Services()')
  assert.ok(ctxAssign > 0 && wireCall > ctxAssign, 'wireV4Services() must be called after ctx is assigned in boot()')
  const readyIdx = src.indexOf("await rpc.request('runtime.ready'")
  assert.ok(wireCall < readyIdx, 'v4 services must be wired before runtime.ready is signalled')
})

test('Audit-5: Stage-B preset loaders are real checks, not dummy stubs', () => {
  const src = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  // Old stubs returned fake `{ preset, hydratedAt }` without touching ctx.
  assert.ok(!src.includes("async () => ({ preset: 'creator', hydratedAt: Date.now() })"), 'creator loader must not be a dummy stub')
  assert.ok(!src.includes("async () => ({ preset: 'ptc-python', hydratedAt: Date.now() })"), 'ptc-python loader must not be a dummy stub')
  assert.ok(!src.includes('void v4Hydrator.bootCore([])'), 'bootCore must be awaited with a real core task')
  assert.ok(src.includes('await v4Hydrator.bootCore(['), 'bootCore must run a real core check')
  assert.ok(src.includes('const hydratePreset = async (presetId) =>'), 'preset loaders must verify via the live registry')
  assert.ok(src.includes('await ctx.agentPresets.list()'), 'loaders must query ctx.agentPresets.list()')
  assert.ok(src.includes("v4Hydrator.register('preset:standard'"), 'standard preset must have a real loader')
  assert.ok(src.includes("v4Hydrator.register('preset:minimal'"), 'minimal preset must have a real loader')
  assert.ok(src.includes("v4Hydrator.register('preset:redteam'"), 'redteam loader must ensure the preset is registered')
  assert.ok(src.includes('ensureRedteamPresetRegistered()'), 'redteam loader must call ensureRedteamPresetRegistered')
  assert.ok(src.includes("hostRPC.request('native.ish.status'"), 'ish-rootfs loader must probe the real host bridge')
  assert.ok(src.includes('hydratePresetForSession(agentPreset)'), 'setupAgent must hydrate the session preset on demand')
  assert.ok(src.includes('hydratePresetForSession(presetId)'), 'agent/created must warm the hydration cache')
})

test('Audit-6: two-stage boot split + iosHost import are wired', () => {
  const src = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  // iosHost() was used by 5 terminal handlers but never imported (latent ReferenceError).
  assert.ok(src.includes("import { configureIOSHost, iosHost } from '@dsbot/dsh-ios-host'"), 'iosHost must be imported')
  assert.ok(src.includes("bootLifecycle: 'v4-two-stage'"), 'runtimeInfo must report the v4 two-stage lifecycle')
  assert.ok(!src.includes("bootLifecycle: 'official-runProfile'"), 'old bootLifecycle label must be gone')
  assert.ok(src.includes('async function runPostReadyMaintenance('), 'Stage B maintenance must exist')
  assert.ok(src.includes('async function migrateStaleIOSWorkspaces()'), 'stale workspace migration must exist as Stage B')
  const readyIdx = src.indexOf("await rpc.request('runtime.ready'")
  const stageBIdx = src.indexOf('await runPostReadyMaintenance(')
  assert.ok(readyIdx > 0 && stageBIdx > readyIdx, 'runtime.ready must be signalled BEFORE Stage B maintenance runs')
  assert.ok(src.includes('await wireV4Services()'), 'boot() must wire v4 services in Stage A')
  // runProfile() is REMOVED (not retained): the vendored wrapper is
  // incompatible with the installed dsh-app-boot (its profileContext lacks
  // `overlayPaths`, so boot crashed). The entry must boot via the local
  // v4-profile-boot.mjs instead, and the removal reason must be documented.
  assert.ok(!src.includes("from './vendor/dsh-profile-boot/lib/profile-boot.js'"), 'entry must not import the vendored runProfile')
  assert.ok(!src.includes('await runProfile('), 'entry must not call the vendored runProfile')
  assert.ok(src.includes("import { runV4Profile } from './v4-profile-boot.mjs'"), 'entry must import runV4Profile')
  assert.ok(src.includes('await runV4Profile('), 'boot() must call runV4Profile')
  assert.ok(src.includes('vendored runProfile() is REMOVED'), 'runProfile removal must be documented at the call site')
  const v4boot = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/v4-profile-boot.mjs'), 'utf8')
  assert.ok(v4boot.includes('export async function runV4Profile'), 'v4-profile-boot.mjs must export runV4Profile')
  assert.ok(v4boot.includes('overlayPaths:'), 'v4 boot must set overlayPaths in profileContext')
  assert.ok(v4boot.includes('readProfilePatches(NAME, profileContext, profile)'), 'v4 boot must compose patches via the installed readProfilePatches')
  // The agent/created handler must fall back to the default preset when
  // presetForSession() returns null (fresh session: mount() records no
  // selection). Without the fallback, hydration silently no-ops and the
  // handler's tool mounting mis-fires for fresh standard sessions.
  assert.ok(src.includes('presetForSession?.(agent?.session)'), 'agent/created must read the session preset')
  assert.ok(src.includes('?? ctx?.agentPresets?.defaultId'), 'agent/created must fall back to the default preset when none was selected')
})
