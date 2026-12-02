import test from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

import {
  buildSelfCheckDiagnostics,
  evaluateExpandedCheck,
  classifyModelProbeOutcome,
} from '../runtime/selfcheck-evaluators.mjs'
import {
  builtinsRecord,
  enableBuiltins,
  readBuiltinsState,
  setBuiltinUserDisabled,
} from '../runtime/ios-host-package/builtins.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

test('Fix2616-1: cordis.patch.yml mounts @deepseek-ai/dsh-host-authentication-token and webUiInfo reports zero-listener A:0 cleanly', () => {
  const patchYml = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-profile-package/cordis.patch.yml'), 'utf8')
  const connIdx = patchYml.indexOf("name: '@deepseek-ai/dsh-client-connection'")
  const authIdx = patchYml.indexOf("name: '@deepseek-ai/dsh-host-authentication-token'")
  assert.ok(connIdx > 0, 'connection row must exist')
  assert.ok(authIdx > connIdx, 'authentication-token row must be mounted after connection')

  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const fnMatch = entrySrc.match(/const webUiInfo = \(\) => \{[\s\S]*?\n\}/)
  assert.ok(fnMatch, 'webUiInfo definition must exist')
  const makeWebUiInfo = new Function('ctx', `${fnMatch[0]}; return webUiInfo`)

  const noListenerCtx = {
    webServer: { port: 59102 },
    emit() {},
  }
  const info = makeWebUiInfo(noListenerCtx)()
  assert.equal(info.ready, true)
  assert.equal(info.authenticated, false)
  assert.equal(info.entryUrlListenerCount, 0)
  assert.equal(info.authenticatedUrlFallbackUsed, false)
  assert.equal(info.reason, 'no-entry-url-listener')

  const hostSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  assert.ok(hostSwift.includes('if !isAuthenticated {'), 'resolveLoopbackWebSession must short-circuit persistent A:0')
  assert.ok(hostSwift.includes('token-not-issued'), 'resolveLoopbackWebSession must report token-not-issued')

  const webViewSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/UI/DSHWebUIView.swift'), 'utf8')
  assert.ok(webViewSwift.includes('webDiag.contains("token-not-issued")'), 'handleAuthFailure must short-circuit A:0')
})

test('Fix2616-2: buildSelfCheckDiagnostics survives every store throwing and T01 discriminates empty cache (WARN) vs missing core tools (FAIL)', () => {
  const boom = (label) => () => { throw new Error(`${label} exploded`) }
  const snap = buildSelfCheckDiagnostics({
    dshHome: '',
    nativeToolNames: ['tool_a', 'tool_b'],
    developerToolNames: ['dev_a'],
    toolDefinitions: [],
    toolDefinitionsError: 'ctx.tools.definitions threw',
    diagnosticsStore: {
      getToolLatencyRanking: boom('latency'),
      listErrors: boom('errors'),
      exportSupportBundle: () => ({}),
    },
    knowledgeStore: {
      listMemories: boom('memories'),
      listDocuments: boom('docs'),
      getTimeline: boom('timeline'),
    },
    providerRouter: { listProviders: boom('providers') },
    costTracker: { evaluateBudget: boom('budget') },
    automationStore: {
      listTasks: boom('tasks'),
      getAgenda: boom('agenda'),
      listUnreadFailures: boom('unread'),
    },
    backupStore: { listHistory: boom('backup') },
    terminalStore: { searchHistory: boom('terminal') },
  })
  assert.ok(snap && typeof snap === 'object')
  assert.equal(snap.sectionErrors.toolRegistry, 'ctx.tools.definitions threw')
  assert.ok(snap.sectionErrors.diagnosticsErrors.includes('errors exploded'))
  assert.ok(snap.sectionErrors.knowledgeMemories.includes('memories exploded'))
  assert.ok(snap.sectionErrors.automationTasks.includes('tasks exploded'))
  assert.ok(snap.sectionErrors.backupHistory.includes('backup exploded'))
  assert.ok(snap.sectionErrors.costTracker.includes('budget exploded'))

  // T01 WARN-vs-FAIL discriminator
  const t01MissingSnap = evaluateExpandedCheck('T01', { snapshotMissing: true })
  assert.equal(t01MissingSnap.status, 'warn')
  const t01EmptyReg = evaluateExpandedCheck('T01', { snapshotMissing: false, total: 0, coreMissing: ['tool_a', 'tool_b'] })
  assert.equal(t01EmptyReg.status, 'fail')
})

test('Fix2616-3: Redteam mountError, Swift/kernel switch divergence, and policy-layer preservation', () => {
  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  assert.ok(entrySrc.includes('mountError: redteamMountError'), 'redteamStatus must expose mountError')
  assert.ok(entrySrc.includes('mountAttempted: redteamMountAttempted'), 'redteamStatus must expose mountAttempted')
  assert.ok(entrySrc.includes('REDTEAM_BINDING_TOOL_NAMES'), 'policy layer REDTEAM_BINDING_TOOL_NAMES preserved')
  assert.ok(entrySrc.includes("permissionMode: 'ask'"), 'policy layer ask approval preserved')

  const t04MountFail = evaluateExpandedCheck('T04', {
    redteamModeEnabled: true,
    mainSessionBindingAllowed: false,
    toolCount: 0,
    mountError: 'ERR_MODULE_NOT_FOUND tools.js',
    hostEnabled: true,
  })
  assert.equal(t04MountFail.status, 'fail')
  assert.ok(t04MountFail.evidence.includes('ERR_MODULE_NOT_FOUND tools.js'))

  const t04Diverged = evaluateExpandedCheck('T04', {
    redteamModeEnabled: true,
    mainSessionBindingAllowed: false,
    toolCount: 0,
    mountError: '',
    hostEnabled: false,
  })
  assert.equal(t04Diverged.status, 'fail')
  assert.ok(t04Diverged.evidence.includes('分叉'))

  const modelsSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/AgentModels.swift'), 'utf8')
  assert.ok(modelsSwift.includes('public var mountError: String'))
  assert.ok(modelsSwift.includes('public var mountDurationMs: Int'))
  assert.ok(modelsSwift.includes('public var mountAttempted: Bool'))
})

test('Fix2616-4: Route C Python PEP 730 embed, bridge search paths, loud prune failure, and honest T03/C05', () => {
  const projectYml = fs.readFileSync(path.join(REPO_ROOT, 'ios/project.yml'), 'utf8')
  assert.ok(projectYml.includes('py_stdlib="$py_xc/lib/python3.15"'))
  assert.ok(projectYml.includes('encodings/__init__.py'))
  assert.ok(projectYml.includes('lib-dynload'))

  const bridgeC = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/EmbeddedPythonBridge.c'), 'utf8')
  assert.ok(bridgeC.includes('config.isolated = 1'))
  assert.ok(bridgeC.includes('config.install_signal_handlers = 0'))
  assert.ok(bridgeC.includes('config.module_search_paths_set = 1'))
  assert.ok(bridgeC.includes('/lib/python3.15/lib-dynload'))

  // Verify prepare-python-xcframework.py prunes real PEP 730 layout and fails loudly when missing
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-py730-'))
  try {
    const goodXc = path.join(tmpDir, 'good')
    fs.mkdirSync(path.join(goodXc, 'lib/python3.15/encodings'), { recursive: true })
    fs.mkdirSync(path.join(goodXc, 'lib/python3.15/tkinter'), { recursive: true })
    fs.writeFileSync(path.join(goodXc, 'lib/python3.15/encodings/__init__.py'), '# ok\n')
    fs.writeFileSync(path.join(goodXc, 'lib/python3.15/tkinter/__init__.py'), 'x'.repeat(1024))

    const out = execFileSync('python3', [
      '-c',
      `import sys; sys.path.insert(0, ${JSON.stringify(path.join(REPO_ROOT, 'scripts'))}); import importlib.util; spec = importlib.util.spec_from_file_location('p', ${JSON.stringify(path.join(REPO_ROOT, 'scripts/prepare-python-xcframework.py'))}); mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); from pathlib import Path; print(mod.prune_stdlib(Path(${JSON.stringify(goodXc)})))`,
    ], { encoding: 'utf8' }).trim()
    assert.ok(Number(out) >= 1024, `expected >=1024 pruned bytes, got ${out}`)
    assert.equal(fs.existsSync(path.join(goodXc, 'lib/python3.15/tkinter')), false)
    assert.equal(fs.existsSync(path.join(goodXc, 'lib/python3.15/encodings/__init__.py')), true)

    const badXc = path.join(tmpDir, 'bad')
    fs.mkdirSync(badXc, { recursive: true })
    assert.throws(() => {
      execFileSync('python3', [
        '-c',
        `import importlib.util; spec = importlib.util.spec_from_file_location('p', ${JSON.stringify(path.join(REPO_ROOT, 'scripts/prepare-python-xcframework.py'))}); mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); from pathlib import Path; mod.prune_stdlib(Path(${JSON.stringify(badXc)}))`,
      ], { encoding: 'utf8', stdio: 'pipe' })
    }, 'prune_stdlib must fail loudly when PEP 730 stdlib is missing')
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }

  // Honest T03: linked but probe failed must NOT pass
  const t03Broken = evaluateExpandedCheck('T03', {
    nativeRouteC: true,
    nativeProbePassed: false,
    nativeProbeError: 'Failed to import encodings module',
    pyodideSandbox: false,
  })
  assert.equal(t03Broken.status, 'fail')
  assert.ok(t03Broken.evidence.includes('已链接但探针失败'))
})

test('Fix2616-5: M10 probe request shape uses provider.modelFields + max_tokens=64 and distinguishes reasoning-only vs length truncation vs empty stream', () => {
  const engineSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckEngine.swift'), 'utf8')
  assert.ok(engineSwift.includes('provider.modelFields(target.modelId)'), 'M10 probe must reuse provider.modelFields')
  assert.ok(engineSwift.includes('payload["max_tokens"] = 64'), 'M10 probe must use max_tokens=64')
  assert.ok(engineSwift.includes('finish_reason'), 'M10 probe must report finish_reason')

  // (a) reasoning-only stream must NOT report "上游返回空内容"
  const reasoningOnly = classifyModelProbeOutcome({
    isDefault: true,
    parsedChunks: 18,
    nonEmptyContentChars: 0,
    sawReasoningContent: true,
    finishReason: 'length',
    reasoningOnlyChunks: 17,
    emptyDeltaChunks: 1,
  })
  assert.equal(reasoningOnly.kind, 'reasoning_only')
  assert.ok(reasoningOnly.evidence.includes('仅返回 reasoning_content'))
  assert.ok(!reasoningOnly.evidence.includes('上游返回空内容'))

  // (b) finish_reason=length empty delta stream -> truncation hint
  const lengthTrunc = classifyModelProbeOutcome({
    isDefault: true,
    parsedChunks: 4,
    nonEmptyContentChars: 0,
    sawReasoningContent: false,
    finishReason: 'length',
    emptyDeltaChunks: 4,
  })
  assert.equal(lengthTrunc.kind, 'truncated_length')
  assert.ok(lengthTrunc.evidence.includes('length 截断'))

  // (c) normal content stream -> PASS
  const okRes = classifyModelProbeOutcome({
    isDefault: true,
    parsedChunks: 3,
    nonEmptyContentChars: 5,
    ttftMs: 420,
  })
  assert.equal(okRes.status, 'pass')
})

test('Fix2616-6: Builtins reconciliation re-adds missing bundles, respects userDisabled, logs failures, and S03 warns when disabled', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-builtins-reconcile-'))
  try {
    const bundles = new Set()
    const manager = {
      async setBundleEnabled(name, flag) {
        if (flag) bundles.add(name)
        else bundles.delete(name)
      },
    }
    // 1. First boot auto-enables both builtins
    const first = await enableBuiltins(manager, tmpDir, { currentBundles: [...bundles] })
    assert.deepEqual(first, ['dsh-image-gen', 'ds-bot'])
    assert.equal(bundles.has('ds-bot'), true)
    assert.equal(bundles.has('dsh-image-gen'), true)

    // 2. Simulate manifest rollback losing bundles while builtins.json still exists
    bundles.clear()
    let report2 = null
    const second = await enableBuiltins(manager, tmpDir, {
      currentBundles: [...bundles],
      onReport: (r) => { report2 = r },
    })
    assert.deepEqual(second, ['dsh-image-gen', 'ds-bot'])
    assert.deepEqual(report2.reconciled, ['dsh-image-gen', 'ds-bot'])

    // 3. Explicit user disable persists userDisabled and NEVER re-enables on future boots
    await setBuiltinUserDisabled(tmpDir, 'ds-bot', true)
    bundles.delete('ds-bot')
    const third = await enableBuiltins(manager, tmpDir, { currentBundles: [...bundles] })
    assert.deepEqual(third, [])
    assert.equal(bundles.has('ds-bot'), false)
    assert.equal(readBuiltinsState(tmpDir).userDisabled['ds-bot'], true)

    // 4. Failing setBundleEnabled logs warning and does NOT write record
    const failDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-builtins-fail-'))
    try {
      const warnings = []
      let failReport = null
      const res = await enableBuiltins({
        async setBundleEnabled(name) { throw new Error(`${name} missing in node_modules`) },
      }, failDir, {
        currentBundles: [],
        warn: (m) => warnings.push(m),
        onReport: (r) => { failReport = r },
      })
      assert.deepEqual(res, [])
      assert.equal(warnings.length, 2)
      assert.equal(fs.existsSync(builtinsRecord(failDir)), false)
      assert.ok(failReport.errors['ds-bot'].includes('missing in node_modules'))
    } finally {
      fs.rmSync(failDir, { recursive: true, force: true })
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }

  // S03 warns when pinned builtin is disabled; PluginManagerView exposes builtin toggle
  const engineSwift = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckEngine.swift'), 'utf8')
  assert.ok(engineSwift.includes('if !b.enabled {') && engineSwift.includes('warnings.append('))
  const pmView = fs.readFileSync(path.join(REPO_ROOT, 'ios/Sources/UI/PluginManagerView.swift'), 'utf8')
  assert.ok(pmView.includes('内置插件') && pmView.includes('setBuiltinPluginEnabled'))
})

test('Fix2616-8: Legacy flat builtins.json migrates to autoEnabledOnce, never to userDisabled', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-builtins-legacy-'))
  try {
    // Pre-patch record format: flat {name: version} map, no nested objects.
    fs.writeFileSync(builtinsRecord(tmpDir), JSON.stringify({ 'ds-bot': '0.3.8', 'dsh-image-gen': '0.11.4' }))
    const state = readBuiltinsState(tmpDir)
    assert.equal(state.autoEnabledOnce['ds-bot'], '0.3.8')
    assert.equal(state.autoEnabledOnce['dsh-image-gen'], '0.11.4')
    assert.deepEqual(state.userDisabled, {})

    // A migrated record must still auto-enable on a boot with empty bundles.
    const bundles = new Set()
    const manager = {
      async setBundleEnabled(name, flag) {
        if (flag) bundles.add(name)
        else bundles.delete(name)
      },
    }
    const enabled = await enableBuiltins(manager, tmpDir, { currentBundles: [...bundles] })
    assert.deepEqual(enabled, ['dsh-image-gen', 'ds-bot'])
    assert.equal(bundles.has('ds-bot'), true)
    assert.equal(bundles.has('dsh-image-gen'), true)
    assert.deepEqual(readBuiltinsState(tmpDir).userDisabled, {})
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }
})

test('Fix2616-7: Version lock 2.6.27/81 preserved and all modified Swift files have balanced braces', () => {
  const projectYml = fs.readFileSync(path.join(REPO_ROOT, 'ios/project.yml'), 'utf8')
  assert.ok(projectYml.includes('MARKETING_VERSION: "2.6.27"'))
  assert.ok(projectYml.includes('CURRENT_PROJECT_VERSION: "81"'))

  for (const rel of [
    'ios/Sources/Runtime/AgentModels.swift',
    'ios/Sources/Runtime/LocalAgentHost.swift',
    'ios/Sources/Runtime/EmbeddedPythonRunner.swift',
    'ios/Sources/Runtime/AppSelfCheckEngine.swift',
    'ios/Sources/Runtime/AppSelfCheckExpandedChecks.swift',
    'ios/Sources/UI/DSHWebUIView.swift',
    'ios/Sources/UI/PluginManagerView.swift',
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
