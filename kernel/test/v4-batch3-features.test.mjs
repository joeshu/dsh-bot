import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { PrivacyAuditStore, redactSensitiveText } from '../runtime/privacy-audit-store.mjs'
import { DiagnosticsTelemetryStore } from '../runtime/diagnostics-telemetry-store.mjs'
import { scaffoldPluginTemplate, smokeTestLocalPlugin, preparePluginReleasePackage } from '../runtime/plugin-dev-kit.mjs'
import { BackupRestoreManager } from '../runtime/backup-restore-manager.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '..', '..')
const read = (rel) => readFileSync(path.join(REPO_ROOT, rel), 'utf8')

test('Batch3-F1: PrivacyAuditStore redacts outbound secrets, audits permission toggles, exports JSON, and enforces double-confirm clear', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-priv-'))
  const dbPath = path.join(dir, 'priv.sqlite')
  try {
    const p1 = new PrivacyAuditStore(dbPath)
    p1.setPermission('networkOutbound', false)
    assert.equal(p1.getPermissions().networkOutbound, false)
    assert.equal(p1.listAudits().length, 1)

    const prev = p1.recordOutboundPreview({
      sessionId: 's1',
      providerId: 'openai',
      model: 'gpt-4o',
      rawSummary: 'Call with sk-1234567890abcdef1234567890 and Bearer abcdefghijklmnopqrst',
      tokenEstimate: 120,
    })
    assert.ok(!prev.redactedSummary.includes('sk-1234567890'))
    assert.ok(prev.redactedSummary.includes('[secret:REDACTED]'))
    assert.equal(redactSensitiveText('ghp_1234567890abcdefghij123456'), '[secret:REDACTED]')

    const json = p1.exportPersonalDataJSON()
    assert.ok(json.includes('"secretsExcluded": true'))
    assert.throws(() => p1.clearData({ scope: 'all', confirmPhrase: 'wrong' }), /CONFIRM_CLEAR/)
    assert.equal(p1.clearData({ scope: 'previews', confirmPhrase: 'CONFIRM_CLEAR' }).cleared, true)
    assert.equal(p1.listOutboundPreviews().length, 0)
    p1.close()

    const p2 = new PrivacyAuditStore(dbPath)
    assert.equal(p2.getPermissions().networkOutbound, false)
    p2.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch3-F2: DiagnosticsTelemetryStore tracks engine health, memory curve, tool latency ranking, and exports secret-free support bundle', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-diag-'))
  const dbPath = path.join(dir, 'diag.sqlite')
  try {
    const d1 = new DiagnosticsTelemetryStore(dbPath)
    d1.updateEngineHealth({ engine: 'ish', status: 'running', incrementedRestart: true })
    d1.recordMemorySample({ footprintMB: 210.5, availableMB: 480.2, tier: 'normal' })
    d1.recordMemorySample({ footprintMB: 340.1, availableMB: 350.0, tier: 'warning' })
    d1.recordToolMetric({ toolName: 'ripgrep', durationMs: 42, success: true })
    d1.recordToolMetric({ toolName: 'python_ptc', durationMs: 420, success: false })
    d1.recordError({ source: 'ish', message: 'Failed with sk-secretkey1234567890abcdef', detail: 'stack trace' })

    const bundle = d1.exportSupportBundle({ appVersion: '0.2.3-alpha.2' })
    assert.ok(!bundle.content.includes('sk-secretkey1234567890abcdef'))
    assert.ok(bundle.content.includes('[secret:REDACTED]'))
    assert.equal(d1.getMemorySeries().length, 2)
    assert.equal(d1.getToolLatencyRanking()[0].toolName, 'python_ptc')
    assert.equal(d1.getToolLatencyRanking()[0].failureRate, 1)
    d1.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch3-F3: PluginDevKit scaffolds pure-JS plugin, passes in-app smoke test, and packages SHA-512 release bundle', async () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-pdev-'))
  const pluginDir = path.join(dir, 'demo-plugin')
  try {
    const scaffolded = scaffoldPluginTemplate({
      name: 'demo-ios-plugin',
      description: 'Demo test plugin',
      version: '1.0.0',
      tools: ['alpha_tool', 'beta_tool'],
      outputDir: pluginDir,
    })
    assert.equal(scaffolded.tools.length, 2)

    const smoke = await smokeTestLocalPlugin(pluginDir)
    assert.equal(smoke.passed, true)
    assert.deepEqual(smoke.registeredTools, ['alpha_tool', 'beta_tool'])

    const pkg = preparePluginReleasePackage(pluginDir)
    assert.ok(pkg.integrity.startsWith('sha512-'))
    assert.equal(pkg.marketplaceEndpoint, null)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch3-F4: BackupRestoreManager encrypts with AES-256-GCM, verifies SHA-256 integrity, blocks wrong password/tampering, and tracks history', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-bk-'))
  const dbPath = path.join(dir, 'bk.sqlite')
  try {
    const mgr = new BackupRestoreManager(dbPath)
    const created = mgr.createBackup({
      sessions: [{ sessionId: 's1', title: 'Test' }],
      memories: [{ title: 'Mem1', content: 'Value' }],
      settings: { toolsEnabled: true },
      knowledgeDocs: [{ id: 'd1', title: 'Doc1' }],
      destination: 'icloud',
      passphrase: 'strong-passphrase-2026',
    })
    assert.equal(created.record.encrypted, true)
    assert.equal(mgr.listHistory().length, 1)

    // Wrong passphrase fails decryption
    assert.throws(
      () => mgr.inspectAndValidateBackup(created.bundleJSON, { passphrase: 'wrong-password' }),
    )

    // Correct passphrase passes AES-256-GCM + SHA-256 integrity & returns overwrite preview
    const validated = mgr.inspectAndValidateBackup(created.bundleJSON, { passphrase: 'strong-passphrase-2026' })
    assert.equal(validated.valid, true)
    assert.equal(validated.overwritePreview.sessions, 1)
    assert.equal(validated.overwritePreview.memories, 1)

    // Tampered unencrypted backup fails SHA-256 check
    const plain = mgr.createBackup({ sessions: [{ sessionId: 's2' }], destination: 'local' })
    const tampered = plain.bundleJSON.replace('"s2"', '"s2-tampered"')
    assert.throws(() => mgr.inspectAndValidateBackup(tampered), /SHA-256 mismatch/)
    mgr.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch3-Audit: All 4 new SwiftUI files are wired (0 orphans), Keychain-only for backup password, brace-balanced, and free of TODOs', () => {
  const newSwift = [
    'ios/Sources/UI/PrivacyCenterView.swift',
    'ios/Sources/UI/DiagnosticsDashboardView.swift',
    'ios/Sources/UI/PluginDevStudioView.swift',
    'ios/Sources/UI/BackupRestoreView.swift',
  ]
  for (const rel of newSwift) {
    const src = read(rel)
    assert.ok(!/\bTODO\b|\bFIXME\b/i.test(src), `TODO/FIXME in ${rel}`)
    assert.equal((src.match(/\{/g) ?? []).length, (src.match(/\}/g) ?? []).length, `Unbalanced braces in ${rel}`)
  }

  const backupUI = read('ios/Sources/UI/BackupRestoreView.swift')
  assert.ok(backupUI.includes('keychain.setSecret('))
  assert.ok(backupUI.includes('host.applyBackupRestore('))
  assert.ok(!backupUI.includes('UserDefaults'))

  const settings = read('ios/Sources/UI/AgentSettingsView.swift')
  const plugins = read('ios/Sources/UI/PluginManagerView.swift')
  assert.ok(settings.includes('PrivacyCenterView(host: host)'))
  assert.ok(settings.includes('DiagnosticsDashboardView(host: host)'))
  assert.ok(settings.includes('BackupRestoreView(host: host)'))
  assert.ok(plugins.includes('PluginDevStudioView(host: host)'))
})
