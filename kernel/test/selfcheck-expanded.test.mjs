import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  buildSelfCheckDiagnostics,
  evaluateExpandedCheck,
  redactSelfCheckText,
} from '../runtime/selfcheck-evaluators.mjs'
import { CostTracker } from '../runtime/cost-tracker.mjs'
import { BackupRestoreManager } from '../runtime/backup-restore-manager.mjs'
import { DiagnosticsTelemetryStore } from '../runtime/diagnostics-telemetry-store.mjs'
import { KnowledgeRagStore } from '../runtime/knowledge-rag-store.mjs'
import { AutomationSchedulerStore } from '../runtime/automation-scheduler-store.mjs'
import { TerminalHistoryStore } from '../runtime/terminal-history-store.mjs'

const __dirname = dirname(fileURLToPath(import.meta.url))
const repoRoot = join(__dirname, '..', '..')
const readRepo = (rel) => readFileSync(join(repoRoot, rel), 'utf8')

test('1. ENV (E01-E05): PASS / WARN / FAIL assertions incl. F9 SPEC revision', () => {
  assert.equal(evaluateExpandedCheck('E01', { diskFreeMB: 5000, lowPowerMode: false }).status, 'pass')
  assert.equal(evaluateExpandedCheck('E01', { diskFreeMB: 1500, lowPowerMode: false }).status, 'warn')
  assert.equal(evaluateExpandedCheck('E01', { diskFreeMB: 300, lowPowerMode: false }).status, 'fail')

  assert.equal(evaluateExpandedCheck('E02', { networkType: 'wifi', vpnActive: false, dnsOk: true }).status, 'pass')
  assert.equal(evaluateExpandedCheck('E02', { networkType: 'cellular', vpnActive: true, dnsOk: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('E02', { networkType: 'none', vpnActive: false, dnsOk: false }).status, 'fail')

  assert.equal(evaluateExpandedCheck('E03', { timeZone: 'Asia/Shanghai', clockSkewSeconds: 12 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('E03', { timeZone: 'Asia/Shanghai', clockSkewSeconds: 600 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('E03', { timeZone: 'Asia/Shanghai', clockSkewSeconds: null }).status, 'warn')

  assert.equal(evaluateExpandedCheck('E04', { thermalState: 'nominal', lowPowerMode: false, backgroundRefresh: 'available' }).status, 'pass')
  assert.equal(evaluateExpandedCheck('E04', { thermalState: 'serious', lowPowerMode: false, backgroundRefresh: 'available' }).status, 'warn')

  // F9: AppGroup unavailable or bgModes missing -> WARN; fileSharingWritable=false -> FAIL
  assert.equal(evaluateExpandedCheck('E05', { appGroupReachable: true, fileSharingWritable: true, backgroundModesDeclared: true }).status, 'pass')
  assert.equal(evaluateExpandedCheck('E05', { appGroupReachable: false, fileSharingWritable: true, backgroundModesDeclared: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('E05', { appGroupReachable: true, fileSharingWritable: true, backgroundModesDeclared: false }).status, 'warn')
  assert.equal(evaluateExpandedCheck('E05', { appGroupReachable: false, fileSharingWritable: false, backgroundModesDeclared: true }).status, 'fail')
})

test('2. CFG (C01-C06): PASS / WARN / FAIL assertions with real CostTracker & Backup keys (B1/B2/B5)', () => {
  assert.equal(evaluateExpandedCheck('C01', { models: [{ name: 'deepseek-chat', isDefault: true, hasKey: true, validBaseURL: true }] }).status, 'pass')
  assert.equal(evaluateExpandedCheck('C01', { models: [{ name: 'deepseek-chat', isDefault: true, hasKey: true, validBaseURL: true }, { name: 'alt', isDefault: false, hasKey: false, validBaseURL: true }] }).status, 'warn')
  assert.equal(evaluateExpandedCheck('C01', { models: [{ name: 'deepseek-chat', isDefault: true, hasKey: false, validBaseURL: true }] }).status, 'fail')

  // B1: Real keys dailyBudgetUsd / monthlyBudgetUsd / monthlySpendUsd
  assert.equal(evaluateExpandedCheck('C02', { providerRuleCount: 2, budget: { dailyBudgetUsd: 5, monthlyBudgetUsd: 50, monthlySpendUsd: 1.2 } }).status, 'pass')
  assert.equal(evaluateExpandedCheck('C02', { providerRuleCount: 1, budget: { dailyBudgetUsd: 0, monthlyBudgetUsd: 0, monthlySpendUsd: 0 } }).status, 'warn')

  assert.equal(evaluateExpandedCheck('C03', { approvalWatchdogBuiltIn: true, tieredApprovalEnabled: true, sessionLeaseEnabled: true, sensitiveDoubleConfirm: true }).status, 'pass')
  assert.equal(evaluateExpandedCheck('C03', { approvalWatchdogBuiltIn: true, tieredApprovalEnabled: false, sessionLeaseEnabled: true, sensitiveDoubleConfirm: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('C03', { approvalWatchdogBuiltIn: false }).status, 'fail')

  assert.equal(evaluateExpandedCheck('C04', { switches: [{ name: 'googleNative', displayed: true, effective: true }] }).status, 'pass')
  const c04Warn = evaluateExpandedCheck('C04', { switches: [{ name: 'googleNative', displayed: true, effective: false }] })
  assert.equal(c04Warn.status, 'warn')
  assert.match(c04Warn.evidence, /googleNative/)

  assert.equal(evaluateExpandedCheck('C05', { ipcOk: true, dshHomeWritable: true, pythonNativeEnabled: true }).status, 'pass')
  assert.equal(evaluateExpandedCheck('C05', { ipcOk: true, dshHomeWritable: true, pythonNativeEnabled: false }).status, 'warn')
  assert.equal(evaluateExpandedCheck('C05', { ipcOk: false, dshHomeWritable: true, pythonNativeEnabled: true }).status, 'fail')

  // B2: Numeric ms lastBackupAtMs supported
  const now = Date.now()
  assert.equal(evaluateExpandedCheck('C06', { sqliteQuickCheck: { status: 'ok' }, lastBackupAtMs: now - 86_400_000, lastEncrypted: true, nowMs: now }).status, 'pass')
  assert.equal(evaluateExpandedCheck('C06', { sqliteQuickCheck: { status: 'ok' }, lastBackupAtMs: now - 40 * 86_400_000, lastEncrypted: true, nowMs: now }).status, 'warn')
  assert.equal(evaluateExpandedCheck('C06', { sqliteQuickCheck: { status: 'error' }, lastBackupAtMs: now, lastEncrypted: true, nowMs: now }).status, 'fail')
})

test('3. FEAT (F01-F08): PASS / WARN / FAIL assertions incl. B4/B7/F3', () => {
  assert.equal(evaluateExpandedCheck('F01', { historyPersistenceOk: true, streamingPipelineReady: true, daysSinceLastChat: 1 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F01', { historyPersistenceOk: true, streamingPipelineReady: true, daysSinceLastChat: 10 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F01', { historyPersistenceOk: false, streamingPipelineReady: true, daysSinceLastChat: 0 }).status, 'fail')

  assert.equal(evaluateExpandedCheck('F02', { ptyReady: true, terminalHistoryCount: 5, missingTools: [] }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F02', { ptyReady: true, terminalHistoryCount: 5, missingTools: ['curl'] }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F02', { ptyReady: false, terminalHistoryCount: 0, missingTools: [] }).status, 'fail')

  // B4 option (b): listening + S02 status only
  assert.equal(evaluateExpandedCheck('F03', { listening: true, s02Status: 'pass' }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F03', { listening: false, s02Status: 'fail' }).status, 'fail')

  assert.equal(evaluateExpandedCheck('F04', { workspaceWritable: true, recentFileErrors24h: 0 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F04', { workspaceWritable: true, recentFileErrors24h: 2 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F04', { workspaceWritable: false, recentFileErrors24h: 0 }).status, 'fail')

  assert.equal(evaluateExpandedCheck('F05', { failedPlugins: [], missingBuiltins: [] }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F05', { failedPlugins: [], missingBuiltins: ['ds-bot@0.3.8'] }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F05', { failedPlugins: ['broken'], missingBuiltins: [] }).status, 'fail')

  assert.equal(evaluateExpandedCheck('F06', { taskCount: 2, todayAgendaCount: 1, unreadFailureCount: 0 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F06', { taskCount: 2, todayAgendaCount: 1, unreadFailureCount: 1 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F06', { snapshotMissing: true }).status, 'warn')

  assert.equal(evaluateExpandedCheck('F07', { indexReady: true, chunkCount: 4, memoryCount: 1, memoryEnabled: true }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F07', { indexReady: true, chunkCount: 0, memoryCount: 0, memoryEnabled: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F07', { indexReady: false, chunkCount: 0, memoryCount: 0, memoryEnabled: true }).status, 'fail')

  assert.equal(evaluateExpandedCheck('F08', { supportBundleExportable: true, errorCount1h: 3 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('F08', { supportBundleExportable: true, errorCount1h: 25 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('F08', { supportBundleExportable: false, errorCount1h: 0 }).status, 'fail')
})

test('4. TOOL (T01-T05), HEALTH (H01-H03), & M10 (F4 SPEC revision)', () => {
  assert.equal(evaluateExpandedCheck('T01', { total: 51, coreMissing: [] }).status, 'pass')
  assert.equal(evaluateExpandedCheck('T01', { total: 0, coreMissing: [] }).status, 'warn')
  assert.equal(evaluateExpandedCheck('T01', { total: 50, coreMissing: ['python_exec'] }).status, 'fail')

  assert.equal(evaluateExpandedCheck('T02', { modules: [{ name: 'ios-native-tools', core: true, loaded: true }] }).status, 'pass')
  assert.equal(evaluateExpandedCheck('T02', { modules: [{ name: 'dsh-purge-safe', core: false, loaded: false }] }).status, 'warn')
  assert.equal(evaluateExpandedCheck('T02', { modules: [{ name: 'ios-native-tools', core: true, loaded: false }] }).status, 'fail')
  assert.equal(evaluateExpandedCheck('T02', { snapshotMissing: true }).status, 'warn')

  assert.equal(evaluateExpandedCheck('T03', { nativeRouteC: true, pyodideSandbox: false }).status, 'pass')
  assert.equal(evaluateExpandedCheck('T03', { nativeRouteC: false, pyodideSandbox: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('T03', { nativeRouteC: false, pyodideSandbox: false }).status, 'fail')

  assert.equal(evaluateExpandedCheck('T04', { redteamModeEnabled: true, mainSessionBindingAllowed: true, writeApprovalPreserved: true, toolCount: 55 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('T04', { redteamModeEnabled: true, mainSessionBindingAllowed: true, writeApprovalPreserved: false }).status, 'warn')
  assert.equal(evaluateExpandedCheck('T04', { redteamModeEnabled: true, mainSessionBindingAllowed: false }).status, 'fail')

  assert.equal(evaluateExpandedCheck('T05', { compatAdapterLoaded: true, mcpServers: [{ name: 'mcp1', reachable: true }] }).status, 'pass')
  assert.equal(evaluateExpandedCheck('T05', { compatAdapterLoaded: true, mcpServers: [{ name: 'mcp1', reachable: false }] }).status, 'warn')
  assert.equal(evaluateExpandedCheck('T05', { compatAdapterLoaded: false, mcpServers: [] }).status, 'fail')

  assert.equal(evaluateExpandedCheck('H01', { currentVersion: '2.6.15', latestVersion: '2.6.15', hasUpdate: false }).status, 'pass')
  assert.equal(evaluateExpandedCheck('H01', { currentVersion: '2.6.15', latestVersion: '2.6.16', hasUpdate: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('H02', { webWorkbenchFailed: false }).status, 'pass')
  assert.equal(evaluateExpandedCheck('H02', { webWorkbenchFailed: true }).status, 'warn')
  assert.equal(evaluateExpandedCheck('H03', { timedOutCount: 0, exceptionCount: 0, totalDurationMs: 4200 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('H03', { timedOutCount: 1, exceptionCount: 0, totalDurationMs: 12000 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('H03', { timedOutCount: 3, exceptionCount: 0, totalDurationMs: 31000 }).status, 'fail')

  // F4 SPEC revision: >15s / timeout -> FAIL for default, WARN for non-default
  assert.equal(evaluateExpandedCheck('M10', { isDefault: true, httpStatus: 200, ttftMs: 900, contentChars: 2 }).status, 'pass')
  assert.equal(evaluateExpandedCheck('M10', { isDefault: true, httpStatus: 200, ttftMs: 6500, contentChars: 2 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('M10', { isDefault: true, httpStatus: 200, ttftMs: 16000, contentChars: 2 }).status, 'fail')
  assert.equal(evaluateExpandedCheck('M10', { isDefault: false, httpStatus: 200, ttftMs: 16000, contentChars: 2 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('M10', { isDefault: false, timedOut: true, ttftMs: 15001 }).status, 'warn')
  assert.equal(evaluateExpandedCheck('M10', { isDefault: true, httpStatus: 401, ttftMs: 100, contentChars: 0 }).status, 'fail')
  assert.equal(evaluateExpandedCheck('M10', { isDefault: true, httpStatus: 200, ttftMs: 200, contentChars: 0 }).status, 'fail')
})

test('5. Redaction (F11), read-only guards, B3/B7/B8 Swift wiring, and Swift brace balance', () => {
  const redacted = redactSelfCheckText('Bearer sk-abcdefgh123456 at https://198.51.100.22:8443 and 203.0.113.9:9000 /Users/alice/a /home/bob/b 127.0.0.1:62253')
  assert.doesNotMatch(redacted, /sk-abcdefgh/)
  assert.doesNotMatch(redacted, /198\.51\.100\.22/)
  assert.doesNotMatch(redacted, /203\.0\.113\.9/)
  assert.match(redacted, /\/Users\/\[REDACTED\]\/a/)
  assert.match(redacted, /\/home\/\[REDACTED\]\/b/)
  assert.match(redacted, /127\.0\.0\.1:62253/)

  const eng = readRepo('ios/Sources/Runtime/AppSelfCheckEngine.swift')
  const exp = readRepo('ios/Sources/Runtime/AppSelfCheckExpandedChecks.swift')
  const view = readRepo('ios/Sources/UI/AppSelfCheckView.swift')

  // B3: S09 writes lastHostNetworkServerDate from Date header
  assert.match(eng, /value\(forHTTPHeaderField:\s*"Date"\)/)
  assert.match(eng, /self\.lastHostNetworkServerDate = df\.date\(from: dateHeader\)/)
  // B7: S05 catch & #else set lastISHReady = false
  assert.match(eng, /catch \{\s*self\.lastISHReady = false/)
  // B1/B4/B5/B8 Swift wiring checks
  assert.match(exp, /budget\["dailyBudgetUsd"\]/)
  assert.doesNotMatch(exp, /dailyLimitUsd|todaySpentUsd/)
  assert.doesNotMatch(exp, /dsbot\.web\.lastLoadedAt/)
  assert.doesNotMatch(exp, /dsbot\.mcp\.endpoints/)
  assert.match(exp, /rpc\.request\("connectors\.list"/)
  assert.match(exp, /func appendExpandedResultOnce\(/)

  for (const [name, src] of [['AppSelfCheckEngine.swift', eng], ['AppSelfCheckExpandedChecks.swift', exp], ['AppSelfCheckView.swift', view]]) {
    assert.doesNotMatch(src, /requestRecordPermission|SFSpeechRecognizer\.requestAuthorization|requestAuthorization\(options:/, `${name} must never prompt for permissions`)
    assert.doesNotMatch(src, /VPS|Kali/i, `${name} must remain local-only`)
    let curly = 0, paren = 0, bracket = 0
    let i = 0
    const n = src.length
    while (i < n) {
      const ch = src[i], nxt = src[i + 1]
      if (ch === '/' && nxt === '/') { while (i < n && src[i] !== '\n') i++; continue }
      if (ch === '/' && nxt === '*') {
        let d = 1; i += 2
        while (i < n && d > 0) {
          if (src[i] === '/' && src[i + 1] === '*') { d++; i += 2 }
          else if (src[i] === '*' && src[i + 1] === '/') { d--; i += 2 }
          else i++
        }
        continue
      }
      if (ch === '"') {
        i++
        let interp = 0
        while (i < n) {
          if (src[i] === '\\' && src[i + 1] === '(') { interp++; i += 2; continue }
          if (interp > 0) {
            if (src[i] === '(') interp++
            else if (src[i] === ')') interp--
            else if (src[i] === '"') { i++; while (i < n && src[i] !== '"') { if (src[i] === '\\') i += 2; else i++ } }
            i++; continue
          }
          if (src[i] === '\\') { i += 2; continue }
          if (src[i] === '"') { i++; break }
          i++
        }
        continue
      }
      if (ch === '{') curly++
      else if (ch === '}') curly--
      else if (ch === '(') paren++
      else if (ch === ')') paren--
      else if (ch === '[') bracket++
      else if (ch === ']') bracket--
      i++
    }
    assert.equal(curly, 0, `${name} unbalanced {} (${curly})`)
    assert.equal(paren, 0, `${name} unbalanced () (${paren})`)
    assert.equal(bracket, 0, `${name} unbalanced [] (${bracket})`)
  }
})

test('6. End-to-end integration: REAL stores -> buildSelfCheckDiagnostics -> evaluateExpandedCheck (C02/C04/C06/F02/F04/F06/F07/F08)', () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsbot-selfcheck-int-'))
  try {
    // B5: Real ios-plugin-configs.json with googleNative = false
    writeFileSync(join(dir, 'ios-plugin-configs.json'), JSON.stringify({
      'dsh-image-gen': { googleNative: false },
    }))

    // B1: Real CostTracker with budget set + spend recorded
    const costTracker = new CostTracker(join(dir, 'cost.sqlite'))
    costTracker.setBudget({ dailyBudgetUsd: 10, monthlyBudgetUsd: 100, blockOnExceed: true })
    costTracker.recordCall({ sessionId: 's1', model: 'deepseek-chat', inputTokens: 1_000_000, outputTokens: 500_000 })

    // B2: Real BackupRestoreManager with encrypted backup (writes numeric ms createdAt)
    const backupStore = new BackupRestoreManager(join(dir, 'backup.sqlite'))
    backupStore.createBackup({
      destination: 'local',
      passphrase: 'test-passphrase-value',
      memories: [],
      settings: {},
      knowledgeDocs: [],
    })

    // B6: Real DiagnosticsTelemetryStore with recent error + stale 3-hour-old error
    const diagnosticsStore = new DiagnosticsTelemetryStore(join(dir, 'diag.sqlite'))
    const recentErr = diagnosticsStore.recordError({ source: 'workspace-fs', message: 'ENOENT file read failed' })
    const oldErr = diagnosticsStore.recordError({ source: 'old-subsystem', message: 'stale error' })
    // Push oldErr back 3 hours in SQLite/state to verify B6 1h window filtering
    const threeHoursAgo = Date.now() - 3 * 3_600_000
    if (diagnosticsStore.db) {
      diagnosticsStore.db.prepare('UPDATE diag_error_logs SET recorded_at = ? WHERE id = ?').run(threeHoursAgo, oldErr.id)
    } else {
      const target = diagnosticsStore.state.errorLogs.find((e) => e.id === oldErr.id)
      if (target) target.recordedAt = threeHoursAgo
    }

    // F7: Real KnowledgeRagStore with memory (timeline createdAt is numeric ms) & doc
    const knowledgeStore = new KnowledgeRagStore(join(dir, 'rag.sqlite'))
    knowledgeStore.addMemory({ botId: 'main', title: 'Pref', content: 'Local only' })

    // F7: Real AutomationSchedulerStore with task + agenda
    const automationStore = new AutomationSchedulerStore(join(dir, 'sched.sqlite'))
    automationStore.createTask({ title: 'Daily Check', prompt: 'status', scheduleExpr: '0 9 * * *', enabled: true })

    // B7: Real TerminalHistoryStore with recorded command (no exitCode column)
    const terminalStore = new TerminalHistoryStore(join(dir, 'term.sqlite'))
    const tab = terminalStore.createTab({ title: 'Main' })
    terminalStore.recordCommand({ tabId: tab.id, command: 'uname -a', cwd: '/workspace' })

    const diag = buildSelfCheckDiagnostics({
      dshHome: dir,
      profileDir: dir,
      installAnchor: join(repoRoot, 'kernel', 'runtime'),
      liveConfig: { subagentMaxDepth: 1 },
      nativeToolNames: ['js_eval'],
      developerToolNames: ['read'],
      toolDefinitions: [{ name: 'js_eval' }, { name: 'read' }],
      diagnosticsStore,
      knowledgeStore,
      costTracker,
      automationStore,
      backupStore,
      terminalStore,
      activePlugins: ['ds-bot', 'dsh-image-gen'],
    })

    // Verify B1 (C02 PASS on real CostTracker.evaluateBudget())
    const c02 = evaluateExpandedCheck('C02', diag.routingSummary)
    assert.equal(c02.status, 'pass')
    assert.match(c02.evidence, /日上限 \$10/)
    assert.ok(diag.routingSummary.budget.monthlySpendUsd > 0.1)
    assert.doesNotMatch(c02.evidence, /本月已用 \$0\.00/)

    // Verify B5 (C04 reads real ios-plugin-configs.json googleNativeEffective === false)
    assert.equal(diag.effectiveSwitches.googleNativeEffective, false)
    const c04 = evaluateExpandedCheck('C04', {
      switches: [{ name: 'googleNative', displayed: true, effective: diag.effectiveSwitches.googleNativeEffective }],
    })
    assert.equal(c04.status, 'warn')
    assert.match(c04.evidence, /googleNative/)

    // Verify B2 (C06 PASS on real BackupRestoreManager numeric ms createdAt)
    assert.equal(typeof diag.backupSummary.lastBackupAtMs, 'number')
    assert.ok(diag.backupSummary.lastBackupAtMs > 0)
    const c06 = evaluateExpandedCheck('C06', { ...diag.backupSummary, sqliteQuickCheck: { status: 'ok' } })
    assert.equal(c06.status, 'pass')
    assert.match(c06.evidence, /0 天前已加密备份/)

    // Verify B6 (F08 1h window excludes 3h-old error & Top3 groups by real `source`; F04 counts 24h file error)
    assert.equal(diag.errorTelemetry1h.errorCount1h, 1)
    assert.equal(diag.errorTelemetry1h.top3Errors[0].type, 'workspace-fs')
    assert.equal(diag.recentFileErrors24h, 1)
    assert.equal(evaluateExpandedCheck('F08', diag.errorTelemetry1h).status, 'pass')
    assert.equal(evaluateExpandedCheck('F04', { workspaceWritable: true, recentFileErrors24h: diag.recentFileErrors24h }).status, 'warn')

    // Verify B7 (F02 reports real terminalHistoryCount=1, zero fabricated exit codes)
    assert.equal(diag.terminalHistoryCount, 1)
    const f02 = evaluateExpandedCheck('F02', { ptyReady: true, terminalHistoryCount: diag.terminalHistoryCount, missingTools: [] })
    assert.equal(f02.status, 'pass')
    assert.match(f02.evidence, /近期命令记录 1 条/)

    // Verify F7 (F06 & F07 timestamps are real ISO strings from numeric ms createdAt/nextRunAt)
    assert.ok(typeof diag.ragStatus.lastMemoryWriteAt === 'string' && diag.ragStatus.lastMemoryWriteAt.includes('T'))
    assert.equal(evaluateExpandedCheck('F07', { ...diag.ragStatus, memoryEnabled: true }).status, 'pass')
    assert.equal(evaluateExpandedCheck('F06', diag.automationSummary).status, 'pass')
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
