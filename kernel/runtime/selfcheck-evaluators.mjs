import { accessSync, constants as fsConstants, existsSync, readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'

/**
 * Redacts secrets, non-loopback IPv4 literals, cookies, and macOS/Linux user home paths.
 * Mirrors `SelfCheckRedactor.redactText` in `ios/Sources/Runtime/AppSelfCheckEngine.swift` (F11: distinct labels).
 */
export function redactSelfCheckText(raw) {
  let text = String(raw ?? '')
  text = text.replace(/Bearer\s+[A-Za-z0-9._\-]{8,}/gi, 'Bearer [REDACTED]')
  text = text.replace(/\bsk-[A-Za-z0-9_\-]{8,}\b/g, 'sk-[REDACTED]')
  text = text.replace(/https?:\/\/(?!127\.0\.0\.1\b)\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?/gi, 'https://[REDACTED-IP]')
  text = text.replace(/(?<![\d.])(?!127\.0\.0\.1\b)\d{1,3}(?:\.\d{1,3}){3}:\d{1,5}\b/g, '[REDACTED-IP:PORT]')
  text = text.replace(/(Cookie\s*[:=]\s*)[^\r\n;]+/gi, '$1[REDACTED]')
  text = text.replace(/\/Users\/[^/\s]+/g, '/Users/[REDACTED]')
  text = text.replace(/\/home\/[^/\s]+/g, '/home/[REDACTED]')
  return text
}

function toIsoTimestamp(value) {
  if (value === null || value === undefined || value === '') return null
  if (typeof value === 'number') {
    // F1: Date 只接受 ±8640000000000000 ms；超界毫秒（如纳秒时间戳）会让
    // toISOString() 抛 RangeError，整片 selfcheck.diagnostics 快照垮掉。
    if (!Number.isFinite(value) || value <= 0 || value > 8640000000000000) return null
    const d = new Date(value)
    return Number.isFinite(d.getTime()) ? d.toISOString() : null
  }
  const str = String(value).trim()
  if (!str) return null
  if (/^\d{10,13}$/.test(str)) {
    const n = Number(str)
    return new Date(n < 1e12 ? n * 1000 : n).toISOString()
  }
  const parsed = Date.parse(str)
  return Number.isFinite(parsed) ? new Date(parsed).toISOString() : str
}

function toEpochMs(value) {
  if (typeof value === 'number' && Number.isFinite(value) && value > 0) return value
  if (typeof value === 'string' && value.trim()) {
    if (/^\d{10,13}$/.test(value.trim())) {
      const n = Number(value.trim())
      return n < 1e12 ? n * 1000 : n
    }
    const parsed = Date.parse(value.trim())
    if (Number.isFinite(parsed) && parsed > 0) return parsed
  }
  return 0
}

/**
 * Pure read-only diagnostics aggregator for the `selfcheck.diagnostics` RPC.
 * Never mutates state, never writes files, never sends messages.
 */
export function buildSelfCheckDiagnostics({
  dshHome = '',
  installAnchor = '',
  profileDir = '',
  liveConfig = {},
  nativeToolNames = [],
  developerToolNames = [],
  toolDefinitions = [],
  toolDefinitionsError = '',
  persistence = null,
  diagnosticsStore = null,
  knowledgeStore = null,
  providerRouter = null,
  costTracker = null,
  automationStore = null,
  backupStore = null,
  terminalStore = null,
  activePlugins = [],
  profileLayers = [],
  builtinsDiagnostics = null,
  nowMs = Date.now(),
} = {}) {
  const sectionErrors = {}
  const safeCall = (section, fn, fallback) => {
    try {
      const value = fn()
      return value === undefined ? fallback : value
    } catch (err) {
      sectionErrors[section] = redactSelfCheckText(err?.message ?? String(err))
      return fallback
    }
  }
  if (toolDefinitionsError) {
    sectionErrors.toolRegistry = redactSelfCheckText(toolDefinitionsError)
  }
  // 1. DSH_HOME read-only accessibility check (never writes a probe file)
  let dshHomeWritable = false
  if (dshHome && existsSync(dshHome)) {
    try {
      accessSync(dshHome, fsConstants.R_OK | fsConstants.W_OK)
      dshHomeWritable = true
    } catch {
      dshHomeWritable = false
    }
  }

  // 2. Read-only SQLite PRAGMA quick_check
  let sqliteQuickCheck = { status: 'unreadable', detail: 'SQLite handle unavailable' }
  try {
    const db = persistence?._db || persistence?.db || null
    if (db && typeof db.prepare === 'function') {
      const rows = db.prepare('PRAGMA quick_check').all()
      const first = rows?.[0]
      const val = first ? String(Object.values(first)[0] ?? '') : ''
      sqliteQuickCheck = val.toLowerCase() === 'ok'
        ? { status: 'ok', detail: 'ok' }
        : { status: 'error', detail: redactSelfCheckText(val || 'quick_check failed') }
    } else if (persistence && typeof persistence.list === 'function') {
      sqliteQuickCheck = { status: 'ok', detail: 'persistence handle ready (direct PRAGMA unavailable)' }
    }
  } catch (err) {
    sqliteQuickCheck = { status: 'error', detail: redactSelfCheckText(err?.message ?? String(err)) }
  }

  // 3. B5: Effective switches — read REAL `ios-plugin-configs.json` (dsh-ios-entry.mjs:2752)
  let googleNativeEffective = null
  try {
    const cfgPath = profileDir ? join(profileDir, 'ios-plugin-configs.json') : ''
    if (cfgPath && existsSync(cfgPath)) {
      const parsed = JSON.parse(readFileSync(cfgPath, 'utf8'))
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        const imgCfg = parsed['dsh-image-gen']
        if (imgCfg && typeof imgCfg === 'object' && typeof imgCfg.googleNative === 'boolean') {
          googleNativeEffective = imgCfg.googleNative
        }
      }
    }
  } catch {}

  // 4. Tool registry audit (F10: real registeredNames.size, never fake 51 when empty)
  const expectedCore = [...nativeToolNames, ...developerToolNames]
  const registeredNames = new Set(
    (Array.isArray(toolDefinitions) ? toolDefinitions : [])
      .map((t) => (typeof t === 'string' ? t : t?.name))
      .filter(Boolean)
  )
  const coreMissing = expectedCore.filter((name) => !registeredNames.has(name))
  const categories = {
    native: nativeToolNames.length,
    developer: developerToolNames.length,
    redteam: [...registeredNames].filter((n) => n.startsWith('redteam_')).length,
    pluginOther: [...registeredNames].filter((n) => !expectedCore.includes(n) && !n.startsWith('redteam_')).length,
  }
  const installDir = installAnchor
    ? (installAnchor.endsWith('package.json') ? dirname(installAnchor) : installAnchor)
    : ''
  const compatAdapterPresent = installDir
    ? existsSync(join(installDir, 'ios-openai-compat-adapter.mjs'))
    : true
  const modules = [
    { name: 'ios-native-tools', core: true, loaded: nativeToolNames.some((n) => registeredNames.has(n)), reason: '' },
    { name: 'ios-developer-tools', core: true, loaded: developerToolNames.some((n) => registeredNames.has(n)), reason: '' },
    { name: 'ios-openai-compat-adapter', core: true, loaded: compatAdapterPresent, reason: compatAdapterPresent ? '' : 'module not found' },
    { name: 'dsh-purge-safe', core: false, loaded: activePlugins.includes('dsh-purge-safe'), reason: '' },
  ]

  // 5. Pyodide sandbox availability (F8: iOS excludes pyodide in prepare-dsh-runtime.py) & last python_exec telemetry
  const pyodideAvailable = Boolean(
    installDir && existsSync(join(installDir, 'node_modules', 'pyodide', 'package.json'))
  )
  const toolRanking = safeCall('diagnosticsLatency', () => (
    typeof diagnosticsStore?.getToolLatencyRanking === 'function'
      ? diagnosticsStore.getToolLatencyRanking(50)
      : []
  ), [])
  const pyMetric = Array.isArray(toolRanking)
    ? toolRanking.find((m) => m?.tool === 'python_exec' || m?.name === 'python_exec')
    : null
  const lastPythonExec = pyMetric
    ? { recorded: true, calls: Number(pyMetric.calls ?? pyMetric.count ?? 0), avgMs: Number(pyMetric.avgMs ?? 0), failures: Number(pyMetric.failures ?? 0) }
    : { recorded: false, calls: 0, avgMs: 0, failures: 0 }

  // 6. B6: Diagnostics errors — filter by REAL `recordedAt` (ms) & group Top3 by `source`
  const allErrors = safeCall('diagnosticsErrors', () => (
    typeof diagnosticsStore?.listErrors === 'function' ? diagnosticsStore.listErrors(100) : []
  ), [])
  const safeErrors = Array.isArray(allErrors) ? allErrors : []
  const errors1h = safeErrors.filter((e) => {
    const ts = toEpochMs(e?.recordedAt)
    return ts > 0 && (nowMs - ts) <= 3_600_000 && (nowMs - ts) >= -60_000
  })
  const errorCountsBySource = new Map()
  let fileErrors24h = 0
  for (const e of safeErrors) {
    const ts = toEpochMs(e?.recordedAt)
    if (ts > 0 && (nowMs - ts) <= 86_400_000 && (nowMs - ts) >= -60_000) {
      const hay = `${e?.source ?? ''} ${e?.message ?? ''}`
      if (/file|workspace|fs|enoent|eacces|write|read/i.test(hay)) fileErrors24h += 1
    }
  }
  for (const e of errors1h) {
    const src = redactSelfCheckText(String(e?.source || 'kernel')).slice(0, 48)
    errorCountsBySource.set(src, (errorCountsBySource.get(src) ?? 0) + 1)
  }
  const top3Errors = [...errorCountsBySource.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 3)
    .map(([type, count]) => ({ type, count }))

  // 7. F7 & F10: Knowledge / RAG index state — real `createdAt` field, real doc chunkCount separate from memories
  const memories = safeCall('knowledgeMemories', () => (
    typeof knowledgeStore?.listMemories === 'function' ? knowledgeStore.listMemories() : []
  ), [])
  const docs = safeCall('knowledgeDocuments', () => (
    typeof knowledgeStore?.listDocuments === 'function' ? knowledgeStore.listDocuments() : []
  ), [])
  const timeline = safeCall('knowledgeTimeline', () => (
    typeof knowledgeStore?.getTimeline === 'function' ? knowledgeStore.getTimeline({ limit: 1 }) : []
  ), [])
  const safeMemories = Array.isArray(memories) ? memories : []
  const safeDocs = Array.isArray(docs) ? docs : []
  const safeTimeline = Array.isArray(timeline) ? timeline : []
  const docChunkCount = safeDocs.reduce((sum, d) => sum + Number(d?.chunkCount ?? d?.chunks?.length ?? 0), 0)
  const lastMemoryWriteMs = toEpochMs(safeTimeline?.[0]?.createdAt ?? safeMemories?.[0]?.updatedAt ?? safeMemories?.[0]?.createdAt ?? 0)
  const lastMemoryWriteAt = (lastMemoryWriteMs > 0 && lastMemoryWriteMs <= 8640000000000000) ? new Date(lastMemoryWriteMs).toISOString() : null

  // 8. B7: Terminal recent history count (exitCode column does not exist in terminal_command_history; never fabricate zeros)
  const termItems = safeCall('terminalHistory', () => (
    typeof terminalStore?.searchHistory === 'function' ? terminalStore.searchHistory({ limit: 20 }) : []
  ), [])
  const terminalHistoryCount = Array.isArray(termItems) ? termItems.slice(0, 20).length : 0

  // 9. F7 & B2: Scheduler & Backup read-only summaries with normalized ISO timestamps + epoch ms
  const tasks = safeCall('automationTasks', () => (
    typeof automationStore?.listTasks === 'function' ? automationStore.listTasks() : []
  ), [])
  const agenda = safeCall('automationAgenda', () => (
    typeof automationStore?.getAgenda === 'function' ? automationStore.getAgenda() : []
  ), [])
  const unreadFailures = safeCall('automationUnreadFailures', () => (
    typeof automationStore?.listUnreadFailures === 'function' ? automationStore.listUnreadFailures() : []
  ), [])
  const safeTasks = Array.isArray(tasks) ? tasks : []
  const safeAgenda = Array.isArray(agenda) ? agenda : []
  const safeUnreadFailures = Array.isArray(unreadFailures) ? unreadFailures : []
  const rawNextTrigger = safeAgenda?.[0]?.nextRunAt ?? safeTasks.find((t) => t?.enabled && t?.nextRunAt)?.nextRunAt ?? null
  const nextTriggerAt = toIsoTimestamp(rawNextTrigger)

  const backupHistory = safeCall('backupHistory', () => (
    typeof backupStore?.listHistory === 'function' ? backupStore.listHistory(5) : []
  ), [])
  const safeBackupHistory = Array.isArray(backupHistory) ? backupHistory : []
  const rawLastBackup = safeBackupHistory?.[0]?.createdAt ?? null
  const lastBackupAtMs = toEpochMs(rawLastBackup)
  const lastBackupAt = (lastBackupAtMs > 0 && lastBackupAtMs <= 8640000000000000) ? new Date(lastBackupAtMs).toISOString() : null

  // 10. B1: Provider router & CostTracker.evaluateBudget() (preserves real keys: dailyBudgetUsd/monthlyBudgetUsd/monthlySpendUsd)
  const providers = safeCall('providerRouter', () => (
    typeof providerRouter?.listProviders === 'function' ? providerRouter.listProviders() : []
  ), [])
  const safeProviders = Array.isArray(providers) ? providers : []
  const budgetEval = safeCall('costTracker', () => (
    typeof costTracker?.evaluateBudget === 'function' ? costTracker.evaluateBudget(nowMs) : null
  ), null)
  if (budgetEval === null && !sectionErrors.costTracker) {
    sectionErrors.routingBudget = 'costTracker unavailable'
  }

  return {
    dshHomeWritable,
    sqliteQuickCheck,
    effectiveSwitches: {
      ...liveConfig,
      googleNativeEffective,
    },
    toolRegistry: {
      total: registeredNames.size,
      coreExpected: expectedCore.length,
      corePresent: expectedCore.length - coreMissing.length,
      coreMissing,
      categories,
      modules,
    },
    pyodideAvailable,
    lastPythonExec,
    recentFileErrors24h: fileErrors24h,
    ragStatus: {
      memoryCount: safeMemories.length,
      docCount: safeDocs.length,
      chunkCount: docChunkCount,
      lastMemoryWriteAt,
      lastMemoryWriteMs,
      indexReady: Boolean(knowledgeStore) && !sectionErrors.knowledgeMemories && !sectionErrors.knowledgeDocuments,
    },
    errorTelemetry1h: {
      errorCount1h: errors1h.length,
      top3Errors,
      supportBundleExportable: typeof diagnosticsStore?.exportSupportBundle === 'function',
    },
    terminalHistoryCount,
    automationSummary: {
      reachable: Boolean(automationStore) && !sectionErrors.automationTasks,
      taskCount: safeTasks.length,
      todayAgendaCount: safeAgenda.length,
      nextTriggerAt,
      unreadFailureCount: safeUnreadFailures.length,
    },
    backupSummary: {
      historyCount: safeBackupHistory.length,
      lastBackupAt,
      lastBackupAtMs,
      lastEncrypted: safeBackupHistory?.[0]?.encrypted === true,
    },
    routingSummary: {
      providerRuleCount: safeProviders.length,
      budget: budgetEval,
    },
    customEndpointCompat: {
      adapterLoaded: compatAdapterPresent,
      module: 'ios-openai-compat-adapter.mjs',
    },
    activePlugins: Array.isArray(activePlugins) ? [...activePlugins] : [],
    activePluginLayers: profileLayers.map((l) => l?.packageName).filter(Boolean),
    builtinsDiagnostics: builtinsDiagnostics ?? null,
    sectionErrors,
  }
}

/**
 * Pure deterministic evaluator for all 27 expanded checks (E01-E05, C01-C06, F01-F08, T01-T05, H01-H03)
 * and M10 extended model probes (M01-M04). Aligned 1:1 with `AppSelfCheckExpandedChecks.swift` and `SPEC.md` (incl. F4 & F9).
 */
export function evaluateExpandedCheck(id, input = {}) {
  switch (id) {
    // --- A. ENV ---
    case 'E01': {
      const freeMB = Number(input.diskFreeMB ?? 0)
      const lowPower = input.lowPowerMode === true
      if (freeMB < 500) {
        return { id, group: 'ENV', status: 'fail', evidence: `磁盘余量 ${freeMB} MB (<500 MB)`, fixHint: '清理设备存储空间，确保至少保留 500 MB 以上可用余量。' }
      }
      if (freeMB < 2048 || lowPower) {
        return { id, group: 'ENV', status: 'warn', evidence: `磁盘余量 ${freeMB} MB · 低电量模式=${lowPower ? '开' : '关'}`, fixHint: lowPower ? '关闭低电量模式以避免后台与网络节流。' : '建议保留至少 2 GB 磁盘余量。' }
      }
      return { id, group: 'ENV', status: 'pass', evidence: `磁盘余量 ${freeMB} MB · 低电量模式=关`, fixHint: '' }
    }
    case 'E02': {
      const netType = String(input.networkType ?? 'none')
      const vpn = input.vpnActive === true
      const dnsOk = input.dnsOk !== false
      if (netType === 'none') {
        return { id, group: 'ENV', status: 'fail', evidence: '网络类型=无网', fixHint: '请检查 iPhone Wi-Fi 或蜂窝网络开关。' }
      }
      if (!dnsOk || netType === 'cellular' || vpn) {
        return { id, group: 'ENV', status: 'warn', evidence: `网络=${netType} · VPN=${vpn ? '已连' : '未连'} · DNS=${dnsOk ? '正常' : '异常'}`, fixHint: !dnsOk ? '系统 DNS 解析失败，请切换网络或检查 VPN/DNS 设置。' : '蜂窝网络或 VPN 下大流量功能可能受限或延迟偏高。' }
      }
      return { id, group: 'ENV', status: 'pass', evidence: `网络=${netType} · VPN=未连 · DNS=正常`, fixHint: '' }
    }
    case 'E03': {
      if (input.clockSkewSeconds == null) {
        return { id, group: 'ENV', status: 'warn', evidence: `时区=${input.timeZone ?? 'unknown'} · 无法读取网络时间偏差`, fixHint: '先确保宿主网络可达以获取 HTTPS Date 头估算时钟偏差。' }
      }
      const skew = Math.abs(Number(input.clockSkewSeconds))
      if (skew > 300) {
        return { id, group: 'ENV', status: 'warn', evidence: `时区=${input.timeZone ?? 'unknown'} · 时钟偏差 ${Math.round(skew)} 秒 (>300s)`, fixHint: '前往 iOS 设置开启「自动设置日期与时间」，避免鉴权令牌失效。' }
      }
      return { id, group: 'ENV', status: 'pass', evidence: `时区=${input.timeZone ?? 'unknown'} · 时钟偏差 ${Math.round(skew)} 秒`, fixHint: '' }
    }
    case 'E04': {
      const thermal = String(input.thermalState ?? 'nominal')
      const lowPower = input.lowPowerMode === true
      const bgRefresh = String(input.backgroundRefresh ?? 'available')
      if (thermal === 'serious' || thermal === 'critical' || lowPower || bgRefresh !== 'available') {
        return { id, group: 'ENV', status: 'warn', evidence: `热状态=${thermal} · 低电量=${lowPower ? '开' : '关'} · 后台刷新=${bgRefresh}`, fixHint: '设备处于高热、低电量或后台刷新受限状态，建议降温或关闭低电量模式。' }
      }
      return { id, group: 'ENV', status: 'pass', evidence: `热状态=${thermal} · 低电量=关 · 后台刷新=${bgRefresh}`, fixHint: '' }
    }
    case 'E05': {
      // F9 SPEC revision: fileSharingWritable=false -> FAIL; AppGroup unavailable or backgroundModes missing -> WARN
      const groupOk = input.appGroupReachable === true
      const filesWritable = input.fileSharingWritable === true
      const bgDeclared = input.backgroundModesDeclared === true
      if (!filesWritable) {
        return { id, group: 'ENV', status: 'fail', evidence: `AppGroup=${groupOk ? '可达' : '不可达'} · 共享目录=不可写 · 后台模式=${bgDeclared ? '齐全' : '缺失'}`, fixHint: '文件共享目录或应用工作区不可写，请检查磁盘空间或重新安装应用。' }
      }
      if (!groupOk || !bgDeclared) {
        return { id, group: 'ENV', status: 'warn', evidence: `AppGroup=${groupOk ? '可达' : '未签名降级'} · 共享目录=可写 · 后台模式=${bgDeclared ? '齐全' : '缺失'}`, fixHint: !groupOk ? '未签名 IPA 无法使用 App Group，已自动降级到 Application Support。' : 'Info.plist 缺少 UIBackgroundModes 声明，后台保活能力受限。' }
      }
      return { id, group: 'ENV', status: 'pass', evidence: 'AppGroup=可达 · 共享目录=可写 · 后台模式=齐全', fixHint: '' }
    }

    // --- B. CFG ---
    case 'C01': {
      const models = Array.isArray(input.models) ? input.models : []
      const def = models.find((m) => m.isDefault)
      if (!def || !def.hasKey || !def.validBaseURL) {
        return { id, group: 'CFG', status: 'fail', evidence: `已配模型 ${models.length} 个 · 默认模型未配 Key 或 Base URL 无效`, fixHint: '前往「模型服务与 Keychain 凭据」为默认模型配置合法 Base URL 与 API Key。' }
      }
      const missingNonDefault = models.filter((m) => !m.isDefault && (!m.hasKey || !m.validBaseURL))
      if (missingNonDefault.length > 0) {
        return { id, group: 'CFG', status: 'warn', evidence: `已配模型 ${models.length} 个 · ${missingNonDefault.length} 个非默认模型缺少 Key/URL`, fixHint: `补全非默认模型凭据：${missingNonDefault.map((m) => m.name).join('、')}。` }
      }
      return { id, group: 'CFG', status: 'pass', evidence: `已配模型 ${models.length} 个 · 默认=${def.name} · 全部 Key 与 URL 合法`, fixHint: '' }
    }
    case 'C02': {
      // B1: Uses REAL CostTracker.evaluateBudget() keys (dailyBudgetUsd / monthlyBudgetUsd / monthlySpendUsd)
      if (input.snapshotMissing === true) {
        return { id, group: 'CFG', status: 'warn', evidence: '无法读取路由与预算快照', fixHint: '确认 DSH 引擎已就绪后重新运行自检。' }
      }
      const budget = input.budget ?? input
      const rules = Number(input.providerRuleCount ?? input.routerRules ?? 0)
      const dailyBudget = Number(budget.dailyBudgetUsd ?? 0)
      const monthlyBudget = Number(budget.monthlyBudgetUsd ?? 0)
      const monthSpend = Number(budget.monthlySpendUsd ?? 0)
      if (dailyBudget <= 0 && monthlyBudget <= 0) {
        return { id, group: 'CFG', status: 'warn', evidence: `路由规则 ${rules} 条 · 未设置预算上限 · 本月已用 $${monthSpend.toFixed(2)}`, fixHint: '建议在「用量与预算」设置日/月消费上限以防意外超支。' }
      }
      return { id, group: 'CFG', status: 'pass', evidence: `路由规则 ${rules} 条 · 日上限 $${dailyBudget} / 月上限 $${monthlyBudget} · 本月已用 $${monthSpend.toFixed(2)}`, fixHint: '' }
    }
    case 'C03': {
      // F1: Honest built-in watchdog note
      if (input.approvalWatchdogBuiltIn === false) {
        return { id, group: 'CFG', status: 'fail', evidence: '审批超时看门狗未内置', fixHint: '安全护栏缺失，请更新至最新官方构建。' }
      }
      const off = []
      if (input.tieredApprovalEnabled !== true) off.push('L0/L1/L2 分层')
      if (input.sessionLeaseEnabled !== true) off.push('30 分钟会话租约')
      if (input.sensitiveDoubleConfirm !== true) off.push('敏感操作二次确认')
      if (off.length > 0) {
        return { id, group: 'CFG', status: 'warn', evidence: `审批看门狗=构建内置 · 未开启护栏：${off.join('、')}`, fixHint: '在设置页重新开启被关闭的安全护栏。' }
      }
      return { id, group: 'CFG', status: 'pass', evidence: 'L0/L1/L2 分层 + 30 分钟租约 + 10 分钟审批看门狗(构建内置) + 敏感二次确认全部启用', fixHint: '' }
    }
    case 'C04': {
      if (input.snapshotMissing === true) {
        return { id, group: 'CFG', status: 'warn', evidence: '无法读取内核开关生效状态', fixHint: '确认 DSH 引擎已就绪后重试。' }
      }
      const pairs = Array.isArray(input.switches) ? input.switches : []
      const mismatched = pairs.filter((s) => s.effective !== null && s.effective !== undefined && s.displayed !== s.effective)
      if (mismatched.length > 0) {
        const names = mismatched.map((s) => s.name).join('、')
        return { id, group: 'CFG', status: 'warn', evidence: `开关显示与生效不一致：${names}`, fixHint: `在设置页重新切换并保存以下开关以同步生效状态：${names}。` }
      }
      return { id, group: 'CFG', status: 'pass', evidence: `核对 ${pairs.length} 项开关，显示与实际生效状态一致`, fixHint: '' }
    }
    case 'C05': {
      if (input.ipcOk !== true || input.dshHomeWritable !== true) {
        return { id, group: 'CFG', status: 'fail', evidence: `IPC=${input.ipcOk ? '正常' : '不通'} · DSH_HOME=${input.dshHomeWritable ? '可写' : '不可写'}`, fixHint: '前往设置页重启 DSH 引擎，若仍异常请检查存储空间与沙盒权限。' }
      }
      if (input.pythonNativeEnabled !== true) {
        return { id, group: 'CFG', status: 'warn', evidence: 'IPC=正常 · DSH_HOME=可写 · DSBOT_PYTHON_NATIVE_ENABLED=0', fixHint: '如需原生 Python Route C，请安装链接 Python.xcframework 的构建。' }
      }
      return { id, group: 'CFG', status: 'pass', evidence: 'IPC=正常 · DSH_HOME=可写 · DSBOT_PYTHON_NATIVE_ENABLED=1', fixHint: '' }
    }
    case 'C06': {
      // B2: Accepts BOTH numeric ms (`lastBackupAt` / `lastBackupAtMs`) and ISO strings
      const qc = String(input.sqliteQuickCheck?.status ?? input.sqliteQuickCheck ?? 'unreadable')
      if (qc === 'error') {
        return { id, group: 'CFG', status: 'fail', evidence: 'SQLite PRAGMA quick_check 报错', fixHint: '请立即导出备份并在「系统诊断与备份」尝试修复数据库。' }
      }
      const now = Number(input.nowMs ?? Date.now())
      let days = input.daysSinceLastBackup
      if (days == null) {
        const ms = toEpochMs(input.lastBackupAtMs ?? input.lastBackupAt)
        days = ms > 0 ? Math.max(0, Math.floor((now - ms) / 86_400_000)) : 999
      }
      const enc = (input.backupEncryptionEnabled ?? input.lastEncrypted) === true
      if (days > 30 || !enc || qc !== 'ok') {
        const reasons = []
        if (qc !== 'ok') reasons.push('quick_check 无法读取')
        if (days > 30) reasons.push(days >= 999 ? '从未备份' : `${days} 天未备份`)
        if (!enc) reasons.push('备份加密未开')
        return { id, group: 'CFG', status: 'warn', evidence: `SQLite=${qc} · ${reasons.join(' · ')}`, fixHint: '前往「系统诊断与备份」创建一次加密备份。' }
      }
      return { id, group: 'CFG', status: 'pass', evidence: `SQLite quick_check=ok · ${days} 天前已加密备份`, fixHint: '' }
    }

    // --- C. FEAT ---
    case 'F01': {
      if (input.historyPersistenceOk !== true || input.streamingPipelineReady !== true) {
        return { id, group: 'FEAT', status: 'fail', evidence: `历史持久化=${input.historyPersistenceOk ? '正常' : '异常'} · 流式管线=${input.streamingPipelineReady ? '就绪' : '异常'}`, fixHint: '重启 DSH 引擎并检查 SQLite 会话库。' }
      }
      const days = input.daysSinceLastChat == null ? 999 : Number(input.daysSinceLastChat)
      if (days > 7) {
        return { id, group: 'FEAT', status: 'warn', evidence: `历史持久化=正常 · 流式管线=就绪 · ${days >= 999 ? '无历史交互记录' : `${days} 天无交互`}`, fixHint: '超过 7 天无交互记录（仅提示，确认历史未丢失即可）。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: `历史持久化=正常 · 流式管线=就绪 · 最近交互 ${days} 天前`, fixHint: '' }
    }
    case 'F02': {
      // B7: No fabricated exit codes; report real history count + missing local tools; !ptyReady -> FAIL
      if (input.ptyReady !== true) {
        return { id, group: 'FEAT', status: 'fail', evidence: 'iSH PTY 不可用', fixHint: '在「系统诊断与备份」修复 Alpine 根文件系统。' }
      }
      const missing = Array.isArray(input.missingTools) ? input.missingTools : []
      const count = Number(input.terminalHistoryCount ?? 0)
      if (missing.length > 0) {
        return { id, group: 'FEAT', status: 'warn', evidence: `近期命令记录 ${count} 条（历史表未存退出码） · 缺 ${missing.join('/')}`, fixHint: '可在本地 iSH 终端内通过 apk add 安装缺失工具（纯本地执行）。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: `近期命令记录 ${count} 条（历史表未存退出码） · 常用工具齐全`, fixHint: '' }
    }
    case 'F03': {
      // B4 option (b): listening + S02 status only (no dead dsbot.web.lastLoadedAt key)
      if (input.listening !== true || input.s02Status === 'fail') {
        return { id, group: 'FEAT', status: 'fail', evidence: `listening=${input.listening ? 'true' : 'false'} · 工作台状态异常`, fixHint: '在设置页重启 DSH 引擎后重试加载 Web 工作台。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: 'listening=true · 本机 Web 工作台监听与鉴权就绪', fixHint: '' }
    }
    case 'F04': {
      if (input.workspaceWritable !== true) {
        return { id, group: 'FEAT', status: 'fail', evidence: '工作区不可写', fixHint: '检查磁盘余量与应用沙盒权限。' }
      }
      const err24h = Number(input.recentFileErrors24h ?? input.fileErrors24h ?? 0)
      if (err24h > 0) {
        return { id, group: 'FEAT', status: 'warn', evidence: `工作区可写 · 最近 24h 文件操作错误 ${err24h} 次`, fixHint: '查看诊断日志确认近期文件读写失败原因。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: '工作区可写 · 最近 24h 文件错误 0 次 · 传输通道就绪', fixHint: '' }
    }
    case 'F05': {
      const failed = Array.isArray(input.failedPlugins) ? input.failedPlugins : []
      const missingBuiltins = Array.isArray(input.missingBuiltins) ? input.missingBuiltins : []
      if (failed.length > 0) {
        return { id, group: 'FEAT', status: 'fail', evidence: `插件加载失败：${failed.join('、')}`, fixHint: '在「插件生态与红队演练宿主」禁用或重装异常插件后重启引擎。' }
      }
      if (missingBuiltins.length > 0) {
        return { id, group: 'FEAT', status: 'warn', evidence: `内置钉版缺失：${missingBuiltins.join('、')}`, fixHint: '检查内置插件是否被手动禁用或未打入当前构建。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: '已装插件与内置钉版（ds-bot@0.3.8、dsh-image-gen@0.11.4）加载正常', fixHint: '' }
    }
    case 'F06': {
      // F3: missing snapshot -> WARN "无法读取" (not fake PASS)
      if (input.snapshotMissing === true || input.reachable === false) {
        return { id, group: 'FEAT', status: 'warn', evidence: '无法读取 Scheduler 任务状态', fixHint: '确认 DSH 引擎已就绪后重跑自检。' }
      }
      const unread = Number(input.unreadFailureCount ?? input.unreadFailures ?? 0)
      const nextStr = input.nextTriggerAt ? String(input.nextTriggerAt) : '无'
      if (unread > 0) {
        return { id, group: 'FEAT', status: 'warn', evidence: `任务 ${input.taskCount ?? 0} 个 · 今日议程 ${input.todayAgendaCount ?? 0} 个 · 下次触发=${nextStr} · 未读失败告警 ${unread} 条`, fixHint: '前往「定时任务与自动化」查看并处理失败告警。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: `任务 ${input.taskCount ?? 0} 个 · 今日议程 ${input.todayAgendaCount ?? 0} 个 · 下次触发=${nextStr} · 未读失败 0 条`, fixHint: '' }
    }
    case 'F07': {
      if (input.snapshotMissing === true) {
        return { id, group: 'FEAT', status: 'warn', evidence: '无法读取知识库 / RAG 索引状态', fixHint: '确认 DSH 引擎已就绪后重试。' }
      }
      if (input.indexReady === false) {
        return { id, group: 'FEAT', status: 'fail', evidence: '知识库 / RAG 索引不可用', fixHint: '重启 DSH 引擎并检查工作区存储。' }
      }
      const chunks = Number(input.chunkCount ?? 0)
      const mems = Number(input.memoryCount ?? 0)
      const lastW = input.lastMemoryWriteAt ? String(input.lastMemoryWriteAt) : '无'
      if (chunks === 0 && mems === 0 && input.memoryEnabled === true) {
        return { id, group: 'FEAT', status: 'warn', evidence: `文档 chunks=0 · 记忆 0 条 · 最近写入=${lastW}（记忆功能已开启）`, fixHint: '尚未写入任何记忆或文档切片，属于空库提示。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: `文档 chunks=${chunks} · 记忆 ${mems} 条 · 最近写入=${lastW} · 索引就绪`, fixHint: '' }
    }
    case 'F08': {
      if (input.snapshotMissing === true) {
        return { id, group: 'FEAT', status: 'warn', evidence: '无法读取诊断遥测快照', fixHint: '确认 DSH 引擎已就绪后重试。' }
      }
      if (input.supportBundleExportable === false) {
        return { id, group: 'FEAT', status: 'fail', evidence: '诊断支持包导出功能不可用', fixHint: '重启引擎或更新构建。' }
      }
      const err1h = Number(input.errorCount1h ?? 0)
      if (err1h > 20) {
        return { id, group: 'FEAT', status: 'warn', evidence: `近 1 小时错误 ${err1h} 条 (>20) · 支持包可导出`, fixHint: '前往「诊断与遥测」导出支持包发给开发者分析高频错误。' }
      }
      return { id, group: 'FEAT', status: 'pass', evidence: `近 1 小时错误 ${err1h} 条 · 支持包可导出`, fixHint: '' }
    }

    // --- D. TOOL ---
    case 'T01': {
      if (input.snapshotMissing === true) {
        return { id, group: 'TOOL', status: 'warn', evidence: '无法读取工具注册表快照', fixHint: '确认 DSH 引擎已就绪后重试。' }
      }
      const expected = Number(input.coreExpected ?? 0)
      const missing = Array.isArray(input.coreMissing) ? input.coreMissing : []
      if (missing.length > 0) {
        const preview = missing.length > 6
          ? `${missing.slice(0, 6).join('、')} 等共 ${missing.length} 项`
          : missing.join('、')
        return { id, group: 'TOOL', status: 'fail', evidence: `核心 ${expected || missing.length} 项缺失 ${missing.length} 项：${preview}`, fixHint: '内核工具注册不完整，请重启引擎或重装完整 IPA。' }
      }
      if (Number(input.total ?? 0) === 0) {
        return { id, group: 'TOOL', status: 'warn', evidence: '注册工具总数 0（无法读取）', fixHint: '核对核心工具注册表。' }
      }
      return { id, group: 'TOOL', status: 'pass', evidence: `工具总数 ${input.total} · 核心 ${expected > 0 ? `${expected} 项` : ''}齐全`, fixHint: '' }
    }
    case 'T02': {
      if (input.snapshotMissing === true || !Array.isArray(input.modules) || input.modules.length === 0) {
        return { id, group: 'TOOL', status: 'warn', evidence: '无法读取工具模块加载状态', fixHint: '确认 DSH 引擎已就绪后重试。' }
      }
      const failedCore = input.modules.filter((m) => m.core && !m.loaded)
      const failedOpt = input.modules.filter((m) => !m.core && !m.loaded)
      if (failedCore.length > 0) {
        return { id, group: 'TOOL', status: 'fail', evidence: `核心工具模块加载失败：${failedCore.map((m) => m.name).join('、')}`, fixHint: '核心模块未加载，请重启 DSH 引擎或重新安装应用。' }
      }
      if (failedOpt.length > 0) {
        return { id, group: 'TOOL', status: 'warn', evidence: `可选工具模块未加载：${failedOpt.map((m) => m.name).join('、')}`, fixHint: '按需在插件管理中启用对应模块。' }
      }
      return { id, group: 'TOOL', status: 'pass', evidence: `${input.modules.length} 个工具模块全部加载正常`, fixHint: '' }
    }
    case 'T03': {
      const nativeLinked = input.nativeRouteC === true
      const probePassed = input.nativeProbePassed !== undefined ? input.nativeProbePassed === true : nativeLinked
      const probeError = input.nativeProbeError ? redactSelfCheckText(input.nativeProbeError) : ''
      const sandboxOk = input.pyodideSandbox === true
      if (nativeLinked && !probePassed) {
        return {
          id,
          group: 'TOOL',
          status: sandboxOk ? 'warn' : 'fail',
          evidence: `Route C=已链接但探针失败${probeError ? `（${probeError}）` : ''} · ${sandboxOk ? '沙盒 Pyodide=可用' : 'iOS 沙盒不含 Pyodide'}`,
          fixHint: 'Frameworks/Python.framework 缺少 PEP 730 stdlib（lib/python3.15/encodings）或 lib-dynload，请重新打包包含完整 stdlib 的 Route C IPA。',
        }
      }
      if (!nativeLinked && !sandboxOk) {
        return { id, group: 'TOOL', status: 'fail', evidence: 'Route C 未链接 · iOS 沙盒不含 Pyodide', fixHint: '安装链接 Python.xcframework 的 Route C 构建。' }
      }
      if (!nativeLinked && sandboxOk) {
        return { id, group: 'TOOL', status: 'warn', evidence: '仅沙盒 Pyodide 可用（Route C 未链接）', fixHint: '如需原生 python_exec 性能，请安装 Route C 构建。' }
      }
      return { id, group: 'TOOL', status: 'pass', evidence: `Route C=可用(探针通过) · ${sandboxOk ? '沙盒 Pyodide=可用' : 'iOS 沙盒不含 Pyodide'}`, fixHint: '' }
    }
    case 'T04': {
      const rtEnabled = input.redteamModeEnabled === true
      const allowed = input.mainSessionBindingAllowed === true
      const approvalKept = input.writeApprovalPreserved !== false
      const mountError = input.mountError ? redactSelfCheckText(input.mountError) : ''
      const hostDiverged = rtEnabled && input.hostEnabled === false
      if (rtEnabled && !allowed) {
        const reason = mountError
          ? `挂载失败：${mountError}`
          : (hostDiverged ? 'Swift 开关与内核开关分叉（内核未挂载）' : 'mainSessionBindingAllowed=false')
        return {
          id,
          group: 'TOOL',
          status: 'fail',
          evidence: `redteam_* 注册 ${input.toolCount ?? 0} 项 · ${reason}`,
          fixHint: mountError
            ? `红队工具挂载失败（${mountError}），请检查 dsh-purge-safe/lib/redteam/tools.js 兼容性并重启引擎。`
            : '红队模式已开但工具未成功挂载，请在插件管理页刷新红队状态或重启引擎。',
        }
      }
      if (rtEnabled && !approvalKept) {
        return { id, group: 'TOOL', status: 'warn', evidence: '红队绑定已放行，但 ask 写审批护栏异常', fixHint: '检查红队审批策略，确保写工具仍需用户审批。' }
      }
      return { id, group: 'TOOL', status: 'pass', evidence: `红队工具 ${input.toolCount ?? 0} 个 · 主会话绑定放行=${allowed ? '是' : '关'} · 策略=ask`, fixHint: '' }
    }
    case 'T05': {
      const servers = Array.isArray(input.mcpServers) ? input.mcpServers : []
      const failed = servers.filter((s) => s.reachable === false)
      if (input.compatAdapterLoaded === false) {
        return { id, group: 'TOOL', status: 'fail', evidence: '自定义端点兼容层未加载', fixHint: '重新安装完整应用包以恢复兼容层。' }
      }
      if (failed.length > 0) {
        return { id, group: 'TOOL', status: 'warn', evidence: `已配 MCP ${servers.length} 个 · 不可达：${failed.map((s) => s.name).join('、')}`, fixHint: '检查对应 MCP 端点地址、网络连通性与鉴权凭据。' }
      }
      return { id, group: 'TOOL', status: 'pass', evidence: `已配 MCP ${servers.length} 个（全部正常） · 自定义端点兼容层就绪`, fixHint: '' }
    }

    // --- E. HEALTH ---
    case 'H01': {
      if (!input.latestVersion) {
        return { id, group: 'HEALTH', status: 'warn', evidence: `当前版本 ${input.currentVersion ?? 'unknown'} · 无法检查更新`, fixHint: '当前离线或 GitHub API 不可达，联网后重试。' }
      }
      if (input.hasUpdate === true) {
        return { id, group: 'HEALTH', status: 'warn', evidence: `当前 ${input.currentVersion} · 最新 release ${input.latestVersion}`, fixHint: '前往 GitHub Releases 下载最新 IPA 升级。' }
      }
      return { id, group: 'HEALTH', status: 'pass', evidence: `当前 ${input.currentVersion} 已是最新 release (${input.latestVersion})`, fixHint: '' }
    }
    case 'H02': {
      // F12: honest single-round wording
      if (input.webWorkbenchFailed === true) {
        return { id, group: 'HEALTH', status: 'warn', evidence: '本轮检测到本机 Web 工作台（S02）失败', fixHint: '请在设置页点击「重启 DSH 引擎」后重新运行自检；若仍失败请复制报告发给开发者。' }
      }
      return { id, group: 'HEALTH', status: 'pass', evidence: '本轮本机 Web 工作台健康，无需重启引擎', fixHint: '' }
    }
    case 'H03': {
      const timedOut = Number(input.timedOutCount ?? 0)
      const threw = Number(input.exceptionCount ?? 0)
      const totalMs = Number(input.totalDurationMs ?? 0)
      if (timedOut > 2 || threw > 2) {
        return { id, group: 'HEALTH', status: 'fail', evidence: `常规+扩展耗时 ${totalMs} ms（不含模型探针） · 超时 ${timedOut} 项 · 异常 ${threw} 项`, fixHint: '多项检查未完成，请重启 DSH 引擎后重试。' }
      }
      if (timedOut > 0 || threw > 0 || totalMs > 30_000) {
        return { id, group: 'HEALTH', status: 'warn', evidence: `常规+扩展耗时 ${totalMs} ms（不含模型探针） · 超时 ${timedOut} 项 · 异常 ${threw} 项（已降级为检查未完成）`, fixHint: '部分检查项超时或异常，已在单项中标注，不影响其余结果。' }
      }
      return { id, group: 'HEALTH', status: 'pass', evidence: `常规+扩展耗时 ${totalMs} ms (≤30s 预算，不含模型探针) · 0 超时 · 0 异常`, fixHint: '' }
    }

    // --- M10 Model Probe Extension (M01-M04 + F4 SPEC revision) ---
    case 'M10': {
      const isDefault = input.isDefault !== false
      const failStatus = isDefault ? 'fail' : 'warn'
      const httpStatus = Number(input.httpStatus ?? 0)
      const ttftMs = Number(input.ttftMs ?? 0)
      const contentChars = Number(input.contentChars ?? 0)
      if (input.timedOut === true || ttftMs > 15_000) {
        // F4 SPEC revision: >15s / timeout uses failStatus (default=FAIL, non-default=WARN)
        return { id, group: 'MODEL', status: failStatus, evidence: `网络或上游慢（首字 ${ttftMs} ms > 15s）`, fixHint: '检查网络或切换响应更快的上游模型端点。' }
      }
      if (httpStatus === 401 || httpStatus === 403) {
        return { id, group: 'MODEL', status: failStatus, evidence: `HTTP ${httpStatus} · key 或权限问题`, fixHint: '在「模型服务与 Keychain 凭据」重新核对 API Key 与模型权限。' }
      }
      if (httpStatus < 200 || httpStatus >= 300) {
        return { id, group: 'MODEL', status: failStatus, evidence: `HTTP ${httpStatus} · 上游请求失败`, fixHint: '检查模型 ID、端点地址与上游服务状态。' }
      }
      if (contentChars <= 0) {
        return { id, group: 'MODEL', status: failStatus, evidence: 'HTTP 200 · 上游返回空内容', fixHint: '检查中继是否为标准 OpenAI 兼容流式/JSON 响应格式。' }
      }
      if (ttftMs > 5_000 || input.sawRawThinkingBlock === true) {
        return { id, group: 'MODEL', status: 'warn', evidence: `HTTP 200 · 首字 ${ttftMs} ms · 内容 ${contentChars} 字`, fixHint: ttftMs > 5_000 ? '首字延迟超过 5 秒预算，响应偏慢。' : '检出裸 thinking 块，请确认兼容层配置。' }
      }
      return { id, group: 'MODEL', status: 'pass', evidence: `HTTP 200 · 首字 ${ttftMs} ms · 内容 ${contentChars} 字`, fixHint: '' }
    }

    default:
      return { id, group: 'UNKNOWN', status: 'warn', evidence: '检查未完成（未知检查项）', fixHint: '请更新应用版本。' }
  }
}

/**
 * Mirrors M10 model probe classification in `AppSelfCheckEngine.swift` for unit-testable verification:
 * distinguishes reasoning-only streams, `finish_reason=length` truncation, and true empty streams.
 */
export function classifyModelProbeOutcome({
  isDefault = true,
  httpStatus = 200,
  parsedChunks = 0,
  nonEmptyContentChars = 0,
  sawReasoningContent = false,
  sawRawThinkingBlock = false,
  finishReason = null,
  reasoningOnlyChunks = 0,
  emptyDeltaChunks = 0,
  usageChunks = 0,
  streamErrorMessage = null,
  ttftMs = 0,
} = {}) {
  const failSeverity = isDefault ? 'fail' : 'warn'
  if (streamErrorMessage) {
    return { status: 'fail', kind: 'stream_error', evidence: `HTTP ${httpStatus} 流内错误：${redactSelfCheckText(streamErrorMessage)}`, fixHint: '检查模型权限、额度或网关配置。' }
  }
  if (nonEmptyContentChars > 0) {
    if (ttftMs > 15_000) return { status: failSeverity, kind: 'slow_15s', evidence: `首字 ${ttftMs} ms (>15s)`, fixHint: '网络或上游慢：首字延迟超过 15 秒预算。' }
    if (ttftMs > 5_000) return { status: 'warn', kind: 'slow_5s', evidence: `首字 ${ttftMs} ms (>5s)`, fixHint: '首字延迟超过 5 秒预算。' }
    if (sawRawThinkingBlock) return { status: 'warn', kind: 'raw_thinking', evidence: '检出裸 thinking 块', fixHint: '确认上游兼容层格式。' }
    return { status: 'pass', kind: 'ok', evidence: `HTTP ${httpStatus} · 有效内容 ${nonEmptyContentChars} 字`, fixHint: '' }
  }
  const shape = `finish_reason=${finishReason || 'none'} · 块=${parsedChunks}(reasoning=${reasoningOnlyChunks}/空delta=${emptyDeltaChunks}/usage=${usageChunks})`
  if (sawReasoningContent) {
    return {
      status: failSeverity,
      kind: 'reasoning_only',
      evidence: `HTTP ${httpStatus} · 仅返回 reasoning_content，未见正文（${shape}）`,
      fixHint: '模型仅输出了思考过程而未输出正文，请检查 thinking 参数配置与 max_tokens 预算。',
    }
  }
  if (finishReason === 'length') {
    return {
      status: failSeverity,
      kind: 'truncated_length',
      evidence: `HTTP ${httpStatus} · 输出被 length 截断且无正文（${shape}）`,
      fixHint: '模型输出达到 max_tokens 上限前未产出正文，请检查 thinking 开关或放宽探测 token 预算。',
    }
  }
  return {
    status: failSeverity,
    kind: 'empty_stream',
    evidence: `HTTP ${httpStatus} · 上游返回空内容（${shape}）`,
    fixHint: '上游返回空内容：端点返回 HTTP 200 但缺少有效 choices[].delta.content / message.content，请检查中继是否为 OpenAI 兼容格式。',
  }
}
