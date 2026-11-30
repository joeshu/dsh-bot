import test from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import net from 'node:net'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { buildSelfCheckDiagnostics } from '../runtime/selfcheck-evaluators.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

const FRONTEND_REQUIRED_ENTRIES = [
  '@deepseek-ai/dsh-client-modules',
  '@deepseek-ai/dsh-api-session-controller',
  '@deepseek-ai/dsh-client-ui-renderer',
  '@deepseek-ai/dsh-client-ui-layout',
  '@deepseek-ai/dsh-client-ui-session',
  '@deepseek-ai/dsh-client-ui-session-status',
  '@deepseek-ai/dsh-client-ui-chat',
  '@deepseek-ai/dsh-client-ui-sidebar',
]

test('Fix2618-A: cordis.patch.yml mounts all 8 frontend required entries (incl. ui-session-status) and auditWebBootRequiredEntries reports missing entries by name', () => {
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

test('Fix2618-D: build-unsigned-ipa.sh wires .so signing + resign-ios-ipa.sh and ios-ipa-build.yml runs D2 signature gate', () => {
  const buildSh = fs.readFileSync(path.join(REPO_ROOT, 'scripts/build-unsigned-ipa.sh'), 'utf8')
  assert.ok(buildSh.includes('lib-dynload') && buildSh.includes('codesign --force --sign -'))
  assert.ok(buildSh.includes('scripts/resign-ios-ipa.sh'))

  const workflow = fs.readFileSync(path.join(REPO_ROOT, '.github/workflows/ios-ipa-build.yml'), 'utf8')
  assert.ok(workflow.includes('Verify Python lib-dynload .so code signatures'))
  assert.ok(workflow.includes('codesign --verify --strict'))

  const verifyPy = fs.readFileSync(path.join(REPO_ROOT, 'scripts/verify-unsigned-ipa.py'), 'utf8')
  assert.ok(verifyPy.includes('def macho_has_code_signature('))
  assert.ok(verifyPy.includes('missing code signature'))
})

test('Fix2618-E: flushPendingDeltas flushes buffered tail deltas with final:true when active.done is set', () => {
  const entrySrc = fs.readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const fnMatch = entrySrc.match(/function flushPendingDeltas\(forceFinal = false\) \{[\s\S]*?\n    \}/)
  assert.ok(fnMatch, 'flushPendingDeltas(forceFinal = false) must exist')
  assert.ok(entrySrc.includes('activeTurn.flushDelta?.(true)'), 'chat.abort must flush before cancel')
  assert.ok(entrySrc.includes('>= 512') && entrySrc.includes(', 24)'), '512-char / 24ms flush behavior preserved')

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
