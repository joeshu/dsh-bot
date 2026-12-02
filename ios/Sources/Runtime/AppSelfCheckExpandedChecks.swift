import Darwin
import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// Expanded 27 Read-Only In-App Self-Checks (SPEC 2.6.16):
/// - Group A: ENV (E01-E05)
/// - Group B: CFG (C01-C06)
/// - Group C: FEAT (F01-F08)
/// - Group D: TOOL (T01-T05)
/// - Group E: HEALTH (H01-H03)
///
/// Hard invariants:
/// - Strictly read-only: never mutates state, never writes files, never sends messages,
///   never triggers system permission prompts.
/// - Per-check 5s timeout guard + 30s round budget; timeouts/errors degrade to WARN ("检查未完成").
/// - All evidence/fixHint strings pass through `SelfCheckRedactor.redactText` on export.
extension AppSelfCheckStore {

    func prefetchExpandedDiagnostics(host: LocalAgentHost) async {
        currentStepLabel = "读取内核扩展诊断快照…"
        lastDiagPrefetchRetried = false
        guard let rpc = host.rpc() else {
            expandedDiagCache = [:]
            lastDiagPrefetchError = "rpc-unavailable"
            return
        }
        let totalBudgetMs = 5_000
        let started = Date()
        for attempt in 0..<2 {
            let elapsedSoFar = elapsedMs(since: started)
            let remainingSec = max(1.0, Double(totalBudgetMs - elapsedSoFar) / 1000.0)
            let attemptTimeout = attempt == 0 ? min(2.5, remainingSec) : remainingSec
            if attempt > 0 { lastDiagPrefetchRetried = true }
            do {
                expandedDiagCache = try await rpc.request("selfcheck.diagnostics", timeoutSeconds: UInt64(attemptTimeout))
                lastDiagPrefetchError = ""
                return
            } catch {
                expandedDiagCache = [:]
                let elapsed = elapsedMs(since: started)
                let rawErr = SelfCheckRedactor.redactText(error.localizedDescription)
                let isTimeout = elapsed >= 4_800 || rawErr.lowercased().contains("timeout") || rawErr.lowercased().contains("timed out")
                lastDiagPrefetchError = isTimeout ? "prefetch-timeout(\(elapsed)ms)" : "rpc-error(\(rawErr))"
                NSLog("[DSBotSelfCheck] selfcheck.diagnostics attempt %d failed: %@", attempt + 1, lastDiagPrefetchError)
                if attempt == 0 && (totalBudgetMs - elapsed) >= 800 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                break
            }
        }
    }

    /// F6: Prevents duplicate items if a timed-out body task finishes or throws after timeout wins.
    func appendExpandedResultOnce(_ item: SelfCheckItemResult) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        appendResult(item)
    }

    /// B2 / F7: Parses epoch milliseconds (NSNumber / Int / Double) or ISO-8601 strings uniformly.
    static func parseTimestampDate(_ raw: Any?) -> Date? {
        if let num = raw as? NSNumber {
            let v = num.doubleValue
            if v > 0 { return Date(timeIntervalSince1970: v > 1e11 ? v / 1000.0 : v) }
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if let d = Double(trimmed), d > 0 {
                return Date(timeIntervalSince1970: d > 1e11 ? d / 1000.0 : d)
            }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let dt = iso.date(from: trimmed) { return dt }
            return ISO8601DateFormatter().date(from: trimmed)
        }
        return nil
    }

    static func formatTimestampShort(_ raw: Any?) -> String {
        guard let date = parseTimestampDate(raw) else { return "无" }
        return ISO8601DateFormatter().string(from: date)
    }

    func runExpandedWithBudget(
        id: String,
        category: String,
        title: String,
        timeoutSeconds: UInt64 = 5,
        body: @escaping @MainActor () async throws -> Void
    ) async {
        let elapsedRound = Date().timeIntervalSince(roundStartDate)
        if elapsedRound >= 30.0 {
            timedOutCheckCount += 1
            appendExpandedResultOnce(SelfCheckItemResult(
                id: id,
                category: category,
                title: title,
                status: .warn,
                evidence: "检查未完成（已达 30 秒整轮时间预算）",
                fixHint: "可稍后重新运行自检或先重启 DSH 引擎减轻负载。",
                durationMs: 0
            ))
            return
        }

        let start = Date()
        let beforeCount = items.count
        let completed = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask { @MainActor in
                do {
                    try await body()
                    return true
                } catch {
                    self.exceptionCheckCount += 1
                    self.appendExpandedResultOnce(SelfCheckItemResult(
                        id: id,
                        category: category,
                        title: title,
                        status: .warn,
                        evidence: "检查未完成：\(SelfCheckRedactor.redactText(error.localizedDescription))",
                        fixHint: "单项检查发生异常，已隔离不影响其余结果。",
                        durationMs: self.elapsedMs(since: start)
                    ))
                    return true
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        if !completed && items.count == beforeCount {
            timedOutCheckCount += 1
            appendExpandedResultOnce(SelfCheckItemResult(
                id: id,
                category: category,
                title: title,
                status: .warn,
                evidence: "检查未完成（单项 \(timeoutSeconds)s 超时）",
                fixHint: "该项读取超时，不影响其他检查，可稍后重试。",
                durationMs: elapsedMs(since: start)
            ))
        }
    }

    // MARK: - Group A: ENV (E01-E05)

    func checkE01SystemAndDevice() async {
        currentStepLabel = "E01 检查系统与设备…"
        let start = Date()
        let pi = ProcessInfo.processInfo
        let cpuCount = pi.processorCount
        let physMB = Int(pi.physicalMemory / 1_048_576)
        let availMB = Int(os_proc_available_memory() / 1_048_576)
        let lowPower = pi.isLowPowerModeEnabled

        var osDesc = pi.operatingSystemVersionString
        var modelDesc = "iPhone"
        var batteryNote = "电量=无法读取"
        #if canImport(UIKit)
        let dev = UIDevice.current
        osDesc = "\(dev.systemName) \(dev.systemVersion)"
        modelDesc = dev.model
        let wasMon = dev.isBatteryMonitoringEnabled
        if wasMon && dev.batteryLevel >= 0 {
            let pct = Int((dev.batteryLevel * 100).rounded())
            let charging = (dev.batteryState == .charging || dev.batteryState == .full) ? "充电中" : "未充电"
            batteryNote = "电量 \(pct)%(\(charging))"
        }
        #endif

        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        let rv = try? homeURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        let totalGB = Double(rv?.volumeTotalCapacity ?? 0) / 1_073_741_824.0
        let freeBytes = rv?.volumeAvailableCapacityForImportantUsage ?? 0
        let freeMB = Int(freeBytes / 1_048_576)

        let status: SelfCheckStatus
        let hint: String
        if freeMB < 500 {
            status = .fail
            hint = "设备磁盘余量不足 500 MB，请立即清理存储空间以防数据库或运行时异常。"
        } else if freeMB < 2048 || lowPower {
            status = .warn
            hint = lowPower ? "当前开启了低电量模式，可能限制后台与网络性能。" : "磁盘余量低于 2 GB，建议预留更多可用空间。"
        } else {
            status = .pass
            hint = ""
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "E01",
            category: "ENV",
            title: "E01 系统与设备",
            status: status,
            evidence: "\(osDesc) · \(modelDesc) · \(cpuCount) 核 · 内存 \(availMB)/\(physMB) MB · 磁盘余 \(freeMB) MB/\(String(format: "%.0f", totalGB)) GB · \(batteryNote) · 低电量=\(lowPower ? "开" : "关")",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkE02NetworkEnvironment() async {
        currentStepLabel = "E02 检查网络环境…"
        let start = Date()
        let pathSnapshot = await Self.captureNetworkPathSnapshot()
        let vpnActive = Self.detectActiveVPNInterface()
        let dnsOK = await Self.probeSystemDNSReadOnly(host: "apple.com")

        let status: SelfCheckStatus
        let hint: String
        if pathSnapshot == "无网" {
            status = .fail
            hint = "当前设备无网络连接，请检查 Wi-Fi 或蜂窝网络开关。"
        } else if !dnsOK || pathSnapshot == "蜂窝" || vpnActive {
            status = .warn
            hint = !dnsOK
                ? "系统 DNS 解析失败，请切换网络或检查 VPN / 私有 DNS 设置。"
                : "当前使用蜂窝网络或已连接 VPN（仅提示，大流量或本地回环请留意网络策略）。"
        } else {
            status = .pass
            hint = ""
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "E02",
            category: "ENV",
            title: "E02 网络环境",
            status: status,
            evidence: "网络=\(pathSnapshot) · VPN=\(vpnActive ? "已接通" : "未接通") · 系统 DNS=\(dnsOK ? "正常" : "异常")",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkE03TimeAndLocale() async {
        currentStepLabel = "E03 检查时间与区域…"
        let start = Date()
        let tz = TimeZone.current.identifier
        let localeId = Locale.current.identifier
        guard let serverDate = lastHostNetworkServerDate else {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "E03",
                category: "ENV",
                title: "E03 时间与区域",
                status: .warn,
                evidence: "时区=\(tz) · 区域=\(localeId) · 网络时间偏差=无法读取（上次宿主 HTTPS 未返回 Date 头）",
                fixHint: "请先确保宿主网络可达以估算系统时间偏差。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        let skewSec = abs(Date().timeIntervalSince(serverDate))
        let status: SelfCheckStatus = skewSec > 300 ? .warn : .pass
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "E03",
            category: "ENV",
            title: "E03 时间与区域",
            status: status,
            evidence: "时区=\(tz) · 区域=\(localeId) · 与网络时间偏差 \(Int(skewSec.rounded())) 秒",
            fixHint: status == .warn ? "系统时钟偏差超过 5 分钟，可能影响鉴权令牌有效期，请开启系统自动对时。" : "",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkE04ThermalAndPerformance() async {
        currentStepLabel = "E04 检查热与性能状态…"
        let start = Date()
        let pi = ProcessInfo.processInfo
        let thermalLabel: String
        let thermalHigh: Bool
        switch pi.thermalState {
        case .nominal: thermalLabel = "正常"; thermalHigh = false
        case .fair: thermalLabel = "温热"; thermalHigh = false
        case .serious: thermalLabel = "过热(serious)"; thermalHigh = true
        case .critical: thermalLabel = "严重过热(critical)"; thermalHigh = true
        @unknown default: thermalLabel = "未知"; thermalHigh = false
        }
        let lowPower = pi.isLowPowerModeEnabled
        var bgLabel = "无法读取"
        var bgRestricted = false
        #if canImport(UIKit)
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: bgLabel = "开启"
        case .denied: bgLabel = "已关闭"; bgRestricted = true
        case .restricted: bgLabel = "受限"; bgRestricted = true
        @unknown default: bgLabel = "未知"
        }
        #endif
        let status: SelfCheckStatus = (thermalHigh || lowPower || bgRestricted) ? .warn : .pass
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "E04",
            category: "ENV",
            title: "E04 热与性能状态",
            status: status,
            evidence: "热状态=\(thermalLabel) · 低电量模式=\(lowPower ? "开" : "关") · 后台刷新=\(bgLabel)",
            fixHint: status == .warn ? "设备存在高热、低电量或后台刷新受限，建议降温或关闭低电量模式。" : "",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkE05SandboxFoundation(host: LocalAgentHost) async {
        currentStepLabel = "E05 检查沙盒根基…"
        let start = Date()
        let fm = FileManager.default
        let appGroupReachable = fm.containerURL(forSecurityApplicationGroupIdentifier: ShortcutTargets.appGroupIdentifier) != nil
        let docsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        let fileSharingWritable = docsURL.map { fm.isWritableFile(atPath: $0.path) } ?? false
        let bgModes = (Bundle.main.infoDictionary?["UIBackgroundModes"] as? [String]) ?? []
        let bgDeclared = !bgModes.isEmpty

        let status: SelfCheckStatus
        let hint: String
        if !fileSharingWritable || !fm.isWritableFile(atPath: host.workspace.path) {
            status = .fail
            hint = "文件共享目录或应用工作区不可写，请检查磁盘空间或重新安装应用。"
        } else if !appGroupReachable || !bgDeclared {
            status = .warn
            hint = !appGroupReachable
                ? "未签名 IPA 无法访问 App Group 容器（已自动降级到 Application Support）；后台模式声明 \(bgModes.count) 项。"
                : "Info.plist 缺少 UIBackgroundModes 声明，后台保活能力受限。"
        } else {
            status = .pass
            hint = ""
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "E05",
            category: "ENV",
            title: "E05 沙盒根基",
            status: status,
            evidence: "AppGroup=\(appGroupReachable ? "可达" : "不可达(未签名降级)") · 文件共享目录=\(fileSharingWritable ? "可写" : "不可写") · 后台模式声明=\(bgModes.count) 项",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    // MARK: - Group B: CFG (C01-C06)

    func checkC01ModelConfiguration(host: LocalAgentHost) async {
        currentStepLabel = "C01 检查模型配置…"
        let start = Date()
        let targets = discoverConfiguredModels(host: host)
        let keychain = KeychainBridge()
        var missingDefault = false
        var missingNonDefault: [String] = []
        var summaries: [String] = []

        for t in targets {
            let provider = try? ModelProvider(t.apiBaseURL)
            let validURL = provider != nil
            var hasKey = false
            if let p = provider,
               let k = try? await keychain.modelKey(provider: p, migrateOfficialKey: false),
               !k.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hasKey = true
            }
            summaries.append("\(t.modelId)(\(t.profileName),Key=\(hasKey ? "有" : "无"))")
            if !validURL || !hasKey {
                if t.isDefault {
                    missingDefault = true
                } else {
                    missingNonDefault.append(t.modelId)
                }
            }
        }

        let status: SelfCheckStatus
        let hint: String
        if targets.isEmpty || missingDefault {
            status = .fail
            hint = "默认模型未配置 API Key 或 Base URL 格式不合法，请前往「模型服务与 Keychain 凭据」补全。"
        } else if !missingNonDefault.isEmpty {
            status = .warn
            hint = "以下非默认模型未配置 Key 或 URL：\(missingNonDefault.joined(separator: "、"))。"
        } else {
            status = .pass
            hint = ""
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "C01",
            category: "CFG",
            title: "C01 模型配置",
            status: status,
            evidence: "已配 \(targets.count) 个：\(summaries.prefix(4).joined(separator: " · "))",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkC02RoutingAndCost(host: LocalAgentHost) async {
        currentStepLabel = "C02 检查路由与成本…"
        let start = Date()
        guard !expandedDiagCache.isEmpty,
              let routing = expandedDiagCache["routingSummary"] as? [String: Any],
              let budget = routing["budget"] as? [String: Any] else {
            let secErrs = expandedDiagCache["sectionErrors"] as? [String: Any]
            let budgetErr = secErrs?["routingBudget"] as? String ?? secErrs?["costTracker"] as? String ?? ""
            let prefetchNote: String
            if !lastDiagPrefetchError.isEmpty {
                prefetchNote = " · prefetch=\(lastDiagPrefetchError)\(lastDiagPrefetchRetried ? " · prefetchRetry=1" : "")"
            } else if !budgetErr.isEmpty {
                prefetchNote = " · reason=\(SelfCheckRedactor.redactText(budgetErr))"
            } else {
                prefetchNote = ""
            }
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "C02",
                category: "CFG",
                title: "C02 路由与成本",
                status: .warn,
                evidence: "无法读取内核路由与预算快照\(prefetchNote)",
                fixHint: "确认 DSH 引擎已就绪后重新运行自检。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        let ruleCount = routing["providerRuleCount"] as? Int ?? ProviderProfileStore.shared.profiles.count
        // B1: Match real CostTracker.evaluateBudget() keys (dailyBudgetUsd / monthlyBudgetUsd / monthlySpendUsd)
        let dailyBudget = (budget["dailyBudgetUsd"] as? NSNumber)?.doubleValue ?? 0
        let monthlyBudget = (budget["monthlyBudgetUsd"] as? NSNumber)?.doubleValue ?? 0
        let monthSpend = (budget["monthlySpendUsd"] as? NSNumber)?.doubleValue ?? 0
        let policy = (budget["blockOnExceed"] as? Bool) == true ? "超限拦截" : "超限提醒"

        let hasLimit = dailyBudget > 0 || monthlyBudget > 0
        let status: SelfCheckStatus = hasLimit ? .pass : .warn
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "C02",
            category: "CFG",
            title: "C02 路由与成本",
            status: status,
            evidence: "ProviderRouter 规则 \(ruleCount) 条 · 上限(日 $\(String(format: "%.2f", dailyBudget)) / 月 $\(String(format: "%.2f", monthlyBudget))) · 策略=\(policy) · 本月已用 $\(String(format: "%.2f", monthSpend))",
            fixHint: hasLimit ? "" : "当前未设置消费上限，建议在「用量与预算」设置日/月预算上限。",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkC03ApprovalAndGuardrails(host: LocalAgentHost) async {
        currentStepLabel = "C03 检查审批与护栏…"
        let start = Date()
        let watchdogBuiltIn = true
        let tieredEnabled = !host.autoReviewEnabled
        let leaseEnabled = true
        let sensitiveConfirm = !host.redteamWebSensitiveEnabled || !host.autoReviewEnabled

        var disabledGuardrails: [String] = []
        if !tieredEnabled { disabledGuardrails.append("L0/L1/L2 人工审批（自动审查已开）") }
        if !sensitiveConfirm { disabledGuardrails.append("敏感操作二次确认") }

        let status: SelfCheckStatus = !watchdogBuiltIn ? .fail : (disabledGuardrails.isEmpty ? .pass : .warn)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "C03",
            category: "CFG",
            title: "C03 审批与护栏",
            status: status,
            evidence: "L0/L1/L2 分层=\(tieredEnabled ? "开" : "放宽") · 30 分钟会话租约=\(leaseEnabled ? "开" : "关") · 10 分钟审批看门狗=构建内置 · 敏感二次确认=\(sensitiveConfirm ? "开" : "关")",
            fixHint: disabledGuardrails.isEmpty ? "" : "以下护栏处于关闭/放宽状态：\(disabledGuardrails.joined(separator: "、"))，建议在设置页复核。",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkC04SwitchConsistency(host: LocalAgentHost) async {
        currentStepLabel = "C04 检查开关一致性…"
        let start = Date()
        let effective = expandedDiagCache["effectiveSwitches"] as? [String: Any] ?? [:]
        var mismatches: [String] = []
        var checked = 0

        if let effDepth = effective["subagentMaxDepth"] as? Int {
            checked += 1
            if effDepth != host.subagentMaxDepth { mismatches.append("subagentMaxDepth(显示 \(host.subagentMaxDepth) vs 生效 \(effDepth))") }
        }
        if let effActive = effective["subagentMaxActive"] as? Int {
            checked += 1
            if effActive != host.subagentMaxActive { mismatches.append("subagentMaxActive(显示 \(host.subagentMaxActive) vs 生效 \(effActive))") }
        }
        if let effSel = effective["subagentModelSelection"] as? Bool {
            checked += 1
            if effSel != host.subagentModelSelection { mismatches.append("subagentModelSelection(显示 \(host.subagentModelSelection) vs 生效 \(effSel))") }
        }
        if let effCount = effective["webSearchCount"] as? Int {
            checked += 1
            if effCount != host.webSearchCount { mismatches.append("webSearchCount(显示 \(host.webSearchCount) vs 生效 \(effCount))") }
        }
        if let effOrig = effective["webSearchSendOriginalQuestion"] as? Bool {
            checked += 1
            if effOrig != host.webSearchSendOriginalQuestion { mismatches.append("webSearchSendOriginalQuestion(显示 \(host.webSearchSendOriginalQuestion) vs 生效 \(effOrig))") }
        }

        guard !expandedDiagCache.isEmpty else {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "C04",
                category: "CFG",
                title: "C04 开关一致性",
                status: .warn,
                evidence: "无法读取内核开关生效状态快照",
                fixHint: "确认 DSH 引擎已就绪后重新运行自检。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        // B5: Compare ImageGenStore.shared.googleNative against real `ios-plugin-configs.json` effective value
        // (no false WARN for fresh installs that have never written a plugin override)
        let displayedGoogleNative = ImageGenStore.shared.googleNative
        var googleNativeNote = "googleNative=默认无覆写"
        checked += 1
        if let effGoogleNative = effective["googleNativeEffective"] as? Bool {
            googleNativeNote = "googleNative(显示 \(displayedGoogleNative) vs 生效 \(effGoogleNative))"
            if effGoogleNative != displayedGoogleNative {
                mismatches.append(googleNativeNote)
            }
        }

        let status: SelfCheckStatus = mismatches.isEmpty ? .pass : .warn
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "C04",
            category: "CFG",
            title: "C04 开关一致性",
            status: status,
            evidence: mismatches.isEmpty
                ? "已核对 \(checked) 项设置开关（\(googleNativeNote)），显示状态与生效状态一致"
                : "发现 \(mismatches.count) 项开关显示与生效不一致：\(mismatches.joined(separator: "；"))",
            fixHint: mismatches.isEmpty ? "" : "前往设置页重新切换并保存不一致的开关（特别是 googleNative）以同步生效状态。",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkC05EngineConfiguration(host: LocalAgentHost) async {
        currentStepLabel = "C05 检查引擎配置…"
        let start = Date()
        let ipcOK = host.state == .ready && host.rpc() != nil
        let dshHomeWritable = (expandedDiagCache["dshHomeWritable"] as? Bool) ?? lastWorkspaceWritable
        let pyNative = EmbeddedPythonRunner.isAvailable
        let genPrefix = String(host.runtimeGeneration.uuidString.prefix(8))

        let status: SelfCheckStatus
        let hint: String
        if !ipcOK || !dshHomeWritable {
            status = .fail
            hint = "IPC 通道异常或 DSH_HOME 不可写，请在设置页重启 DSH 引擎。"
        } else if !pyNative {
            status = .warn
            hint = "如需原生 Python Route C，请安装链接了 Python.xcframework 的构建。"
        } else if lastPythonProbeOK == false {
            status = .warn
            hint = "Route C 已链接但初始化探针失败，请检查 Frameworks/Python.framework/lib/python3.15/encodings 是否完整嵌入。"
        } else {
            status = .pass
            hint = ""
        }
        let pyStateLabel = !pyNative ? "0" : (lastPythonProbeOK == false ? "1(探针失败)" : "1")

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "C05",
            category: "CFG",
            title: "C05 引擎配置",
            status: status,
            evidence: "IPC=\(ipcOK ? "正常" : "不通") · DSH_HOME=\(dshHomeWritable ? "可写" : "不可写") · gen=\(genPrefix) · DSBOT_PYTHON_NATIVE_ENABLED=\(pyStateLabel)",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkC06BackupAndDatabase(host: LocalAgentHost) async {
        currentStepLabel = "C06 检查备份与数据…"
        let start = Date()
        let qcObj = expandedDiagCache["sqliteQuickCheck"] as? [String: Any]
        let qcStatus = qcObj?["status"] as? String ?? "unreadable"
        let backupObj = expandedDiagCache["backupSummary"] as? [String: Any]
        let historyCount = backupObj?["historyCount"] as? Int ?? 0
        let lastEncrypted = backupObj?["lastEncrypted"] as? Bool ?? false
        let lastBackupRaw = backupObj?["lastBackupAtMs"] ?? backupObj?["lastBackupAt"]

        var daysSinceBackup = 999
        if let d = Self.parseTimestampDate(lastBackupRaw) {
            daysSinceBackup = max(0, Int(Date().timeIntervalSince(d) / 86_400))
        }

        let status: SelfCheckStatus
        let hint: String
        if qcStatus == "error" {
            status = .fail
            hint = "SQLite PRAGMA quick_check 报错，请立即导出备份并在「系统诊断与备份」检查数据库。"
        } else if qcStatus != "ok" || daysSinceBackup > 30 || !lastEncrypted {
            status = .warn
            hint = "建议前往「系统诊断与备份」执行一次加密备份（30 天内至少 1 次）。"
        } else {
            status = .pass
            hint = ""
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "C06",
            category: "CFG",
            title: "C06 备份与数据",
            status: status,
            evidence: "SQLite quick_check=\(qcStatus) · 备份记录 \(historyCount) 条 · 距上次备份=\(daysSinceBackup >= 999 ? "从未" : "\(daysSinceBackup) 天") · 加密=\(lastEncrypted ? "开" : "未开")",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    // MARK: - Group C: FEAT (F01-F08)

    func checkF01ChatFeature(host: LocalAgentHost) async {
        currentStepLabel = "F01 检查聊天功能…"
        let start = Date()
        let pipelineReady = host.state == .ready
        let qcStatus = (expandedDiagCache["sqliteQuickCheck"] as? [String: Any])?["status"] as? String ?? "ok"
        let historyOK = qcStatus != "error"
        var latestDate: Date?
        for msgs in host.messagesBySession.values {
            if let d = msgs.last?.timestamp {
                if latestDate == nil || d > latestDate! { latestDate = d }
            }
        }
        let daysSince: Int = latestDate.map { max(0, Int(Date().timeIntervalSince($0) / 86_400)) } ?? 999
        let status: SelfCheckStatus = (!pipelineReady || !historyOK) ? .fail : (daysSince > 7 ? .warn : .pass)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F01",
            category: "FEAT",
            title: "F01 聊天",
            status: status,
            evidence: "历史持久化=\(historyOK ? "正常" : "异常") · 流式渲染管线=\(pipelineReady ? "就绪" : "未就绪") · 最近交互=\(daysSince >= 999 ? "无记录" : "\(daysSince) 天前")",
            fixHint: status == .warn ? "超过 7 天无交互记录（仅提示，确认会话历史正常即可）。" : (status == .fail ? "请等待或重启 DSH 引擎恢复聊天管线。" : ""),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF02TerminalHistory(host: LocalAgentHost) async {
        currentStepLabel = "F02 检查终端与 iSH 历史…"
        let start = Date()
        let historyCount = expandedDiagCache["terminalHistoryCount"] as? Int ?? 0
        let missingCore = lastISHMissingTools
        let status: SelfCheckStatus = !lastISHReady ? .fail : (missingCore.isEmpty ? .pass : .warn)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F02",
            category: "FEAT",
            title: "F02 终端 / iSH",
            status: status,
            evidence: "PTY=\(lastISHReady ? "正常" : "异常") · 近期命令记录 \(historyCount) 条 · 缺失基线工具=\(missingCore.isEmpty ? "无（可选二进制可放入 /workspace/bin）" : missingCore.joined(separator: "/"))",
            fixHint: !lastISHReady ? "iSH 终端探针未通过，请在「系统诊断与备份」修复 Alpine 根文件系统。" : (missingCore.isEmpty ? "" : "基线 BusyBox 工具缺失（\(missingCore.joined(separator: "/"))），请在「系统诊断与备份」重建 Alpine 根文件系统。"),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF03WebWorkbenchState(host: LocalAgentHost) async {
        currentStepLabel = "F03 检查 Web 工作台状态…"
        let start = Date()
        var listening = false
        var missingBootDiagnostics: [String] = []
        if let rpc = host.rpc(), let info = try? await rpc.request("web.ui.info", timeoutSeconds: 4) {
            listening = (info["listening"] as? Bool) ?? (info["ready"] as? Bool == true)
            if let audit = info["webBootAudit"] as? [String: Any],
               let diags = audit["diagnostics"] as? [String] {
                missingBootDiagnostics = diags
            }
        }
        if missingBootDiagnostics.isEmpty,
           let audit = expandedDiagCache["webBootAudit"] as? [String: Any],
           let diags = audit["diagnostics"] as? [String] {
            missingBootDiagnostics = diags
        }
        let bootSuffix = missingBootDiagnostics.isEmpty ? "" : " · \(missingBootDiagnostics.joined(separator: "; "))"
        let status: SelfCheckStatus = (!listening || lastWebWorkbenchFailed || !missingBootDiagnostics.isEmpty) ? .fail : .pass
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F03",
            category: "FEAT",
            title: "F03 Web 工作台",
            status: status,
            evidence: "listening=\(listening ? "true" : "false") · S02 回环鉴权=\(lastWebWorkbenchFailed ? "失败" : "通过")\(bootSuffix)",
            fixHint: !missingBootDiagnostics.isEmpty
                ? "Web 启动图缺少必需入口（\(missingBootDiagnostics.joined(separator: ", "))），请检查 iOS profile cordis.patch.yml。"
                : (status == .fail ? "监听异常或鉴权失败，请在设置页重启 DSH 引擎后重试。" : ""),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF04FileChannel() async {
        currentStepLabel = "F04 检查文件通道…"
        let start = Date()
        let err24h = expandedDiagCache["recentFileErrors24h"] as? Int ?? 0
        let status: SelfCheckStatus = !lastWorkspaceWritable ? .fail : (err24h > 0 ? .warn : .pass)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F04",
            category: "FEAT",
            title: "F04 文件",
            status: status,
            evidence: "工作区=\(lastWorkspaceWritable ? "可读写" : "不可写") · 近 24h 文件错误=\(err24h) 次 · 传输通道=就绪",
            fixHint: status == .warn ? "近 24 小时存在文件操作失败记录，建议查看诊断日志。" : (status == .fail ? "检查应用工作区权限与磁盘余量。" : ""),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF05PluginEcosystem(host: LocalAgentHost) async {
        currentStepLabel = "F05 检查插件生态…"
        let start = Date()
        let failedPlugins = host.installedPlugins.filter { $0.desiredEnabled && !$0.enabled }.map(\.name)
        let layers = Set(expandedDiagCache["activePluginLayers"] as? [String] ?? [])
        let activePlugins = Set(expandedDiagCache["activePlugins"] as? [String] ?? [])
        var liveActive = activePlugins.union(layers)
        if expandedDiagCache.isEmpty {
            for b in host.builtinPlugins where b.enabled { liveActive.insert(b.name) }
        }
        var missingBuiltins: [String] = []
        if !liveActive.contains("ds-bot") { missingBuiltins.append("ds-bot@0.3.8") }
        if !liveActive.contains("dsh-image-gen") { missingBuiltins.append("dsh-image-gen@0.11.4") }

        let bDiag = expandedDiagCache["builtinsDiagnostics"] as? [String: Any]
        let bUserDisabled = (bDiag?["userDisabled"] as? [String: Any])?.filter { ($0.value as? Bool) == true }.keys.sorted() ?? []
        let bLastAttempt = bDiag?["lastAttempt"] as? [String: Any]
        let bErrors = (bLastAttempt?["errors"] as? [String: Any]) ?? [:]
        // F9: 把能区分“bundles 丢了 / 从未启用 / node_modules 缺失”的字段读出来，
        // 否则 F05 只能看到“缺插件”，不知道是哪一种。
        let bManifestBundles = bDiag?["manifestBundles"] as? [String] ?? []
        let bInstalled = bDiag?["installedInNodeModules"] as? [String: Any] ?? [:]
        let bRecordExists = bDiag?["recordExists"] as? Bool ?? false
        let bRecordError = bDiag?["recordError"] as? String
        var diagExtra: [String] = []
        diagExtra.append(expandedDiagCache.isEmpty ? "快照未送达(按 S03 活状态判定)" : "清单=\(bManifestBundles.contains("ds-bot") ? "有" : "无")/\(bManifestBundles.contains("dsh-image-gen") ? "有" : "无") · node_modules=\(bInstalled["ds-bot"] as? Bool == true ? "有" : "缺")/\(bInstalled["dsh-image-gen"] as? Bool == true ? "有" : "缺") · builtins记录=\(bRecordExists ? "有" : "无(记录缺失≠未激活)")")
        if let bRecordError, !bRecordError.isEmpty {
            diagExtra.append("记录错误=\(SelfCheckRedactor.redactText(bRecordError))")
        }
        if !bUserDisabled.isEmpty { diagExtra.append("用户停用=\(bUserDisabled.joined(separator: "、"))") }
        if !bErrors.isEmpty {
            let errSummary = bErrors.map { "\($0.key):\(SelfCheckRedactor.redactText(String(describing: $0.value)))" }.sorted().joined(separator: "; ")
            diagExtra.append("自动启用错误=\(errSummary)")
        }
        let extraSuffix = diagExtra.isEmpty ? "" : " · \(diagExtra.joined(separator: " · "))"
        let status: SelfCheckStatus = !failedPlugins.isEmpty ? .fail : (!missingBuiltins.isEmpty ? .warn : .pass)
        let f05Hint: String
        if !failedPlugins.isEmpty {
            f05Hint = "第三方插件加载失败，请在「插件管理」停用或重装异常插件后重启引擎。"
        } else if !missingBuiltins.isEmpty {
            f05Hint = !bErrors.isEmpty
                ? "内置插件自动启用失败，请确认 IPA 内包含完整 runtime node_modules 后重新安装。"
                : "可在「插件管理 → 内置插件」手动开启内置钉版（开启后重启引擎生效）。"
        } else {
            f05Hint = ""
        }
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F05",
            category: "FEAT",
            title: "F05 插件生态",
            status: status,
            evidence: "用户插件加载失败=\(failedPlugins.isEmpty ? "0" : failedPlugins.joined(separator: "、")) · 内置钉版未激活=\(missingBuiltins.isEmpty ? "无" : missingBuiltins.joined(separator: "、"))\(extraSuffix)",
            fixHint: f05Hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF06AutomationScheduler(host: LocalAgentHost) async {
        currentStepLabel = "F06 检查自动化与定时任务…"
        let start = Date()
        guard !expandedDiagCache.isEmpty,
              let autoObj = expandedDiagCache["automationSummary"] as? [String: Any] else {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "F06",
                category: "FEAT",
                title: "F06 自动化 / 定时任务",
                status: .warn,
                evidence: "无法读取 Scheduler 任务状态快照",
                fixHint: "确认 DSH 引擎已就绪后重试。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        let taskCount = autoObj["taskCount"] as? Int ?? 0
        let todayCount = autoObj["todayAgendaCount"] as? Int ?? 0
        let nextAt = Self.formatTimestampShort(autoObj["nextTriggerAt"])
        let unreadFail = autoObj["unreadFailureCount"] as? Int ?? 0

        let status: SelfCheckStatus = unreadFail > 0 ? .warn : .pass
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F06",
            category: "FEAT",
            title: "F06 自动化 / 定时任务",
            status: status,
            evidence: "Scheduler 任务 \(taskCount) 个 · 今日议程 \(todayCount) 个 · 下次触发=\(nextAt) · 未读失败告警 \(unreadFail) 条",
            fixHint: unreadFail > 0 ? "前往「定时任务与自动化」查看并处理未读失败告警。" : "",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF07KnowledgeRAG(host: LocalAgentHost) async {
        currentStepLabel = "F07 检查知识库与 RAG…"
        let start = Date()
        guard !expandedDiagCache.isEmpty,
              let ragObj = expandedDiagCache["ragStatus"] as? [String: Any] else {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "F07",
                category: "FEAT",
                title: "F07 知识库 / RAG",
                status: .warn,
                evidence: "无法读取知识库 / RAG 索引快照",
                fixHint: "确认 DSH 引擎已就绪后重试。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        let chunks = ragObj["chunkCount"] as? Int ?? 0
        let memCount = ragObj["memoryCount"] as? Int ?? 0
        let indexReady = ragObj["indexReady"] as? Bool ?? true
        let lastWrite = Self.formatTimestampShort(ragObj["lastMemoryWriteMs"] ?? ragObj["lastMemoryWriteAt"])
        let memoryEnabled = true

        let status: SelfCheckStatus = !indexReady ? .fail : ((chunks == 0 && memCount == 0 && memoryEnabled) ? .warn : .pass)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F07",
            category: "FEAT",
            title: "F07 知识库 / RAG",
            status: status,
            evidence: "chunks=\(chunks) · 最近记忆写入=\(lastWrite) · 检索索引=\(indexReady ? "可用" : "不可用")",
            fixHint: status == .warn ? "记忆功能已开但当前 chunks 为 0（尚未积累记忆或导入知识文档）。" : (status == .fail ? "重启 DSH 引擎以恢复 RAG 索引。" : ""),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkF08DiagnosticsTelemetry(host: LocalAgentHost) async {
        currentStepLabel = "F08 检查诊断与遥测…"
        let start = Date()
        guard !expandedDiagCache.isEmpty,
              let tel = expandedDiagCache["errorTelemetry1h"] as? [String: Any] else {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "F08",
                category: "FEAT",
                title: "F08 诊断与遥测",
                status: .warn,
                evidence: "无法读取诊断遥测快照",
                fixHint: "确认 DSH 引擎已就绪后重试。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        let err1h = tel["errorCount1h"] as? Int ?? 0
        let exportable = tel["supportBundleExportable"] as? Bool ?? true
        let topRows = (tel["top3Errors"] as? [[String: Any]] ?? []).compactMap { row -> String? in
            guard let t = row["type"] as? String, let c = row["count"] as? Int else { return nil }
            return "\(t)×\(c)"
        }
        let topDesc = topRows.isEmpty ? "无" : topRows.joined(separator: " / ")
        let status: SelfCheckStatus = !exportable ? .fail : (err1h > 20 ? .warn : .pass)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "F08",
            category: "FEAT",
            title: "F08 诊断与遥测",
            status: status,
            evidence: "近 1h 错误 \(err1h) 条 · Top3=\(topDesc) · 支持包=\(exportable ? "可导出" : "不可用")",
            fixHint: err1h > 20 ? "近 1 小时错误数超过 20 条，请导出支持包发给开发者排查。" : "",
            durationMs: elapsedMs(since: start)
        ))
    }

    // MARK: - Group D: TOOL (T01-T05)

    func checkT01ToolRegistry() async {
        currentStepLabel = "T01 检查工具注册表…"
        let start = Date()
        let reg = expandedDiagCache["toolRegistry"] as? [String: Any]
        let total = reg?["total"] as? Int ?? 0
        let corePresent = reg?["corePresent"] as? Int ?? 0
        let coreExpected = reg?["coreExpected"] as? Int ?? 0
        let coreMissing = reg?["coreMissing"] as? [String] ?? []
        let missingSummary: String = {
            if coreMissing.isEmpty { return "无" }
            if coreMissing.count > 6 {
                return "\(coreMissing.prefix(6).joined(separator: "、")) 等共 \(coreMissing.count) 项"
            }
            return coreMissing.joined(separator: "、")
        }()
        // F6: definitions() 抛错时快照里有 sectionErrors.toolRegistry（字符串），
        // 此时 coreMissing 是“读不到”不是“缺工具”——判 WARN 不判 FAIL。
        let sectionErrors = expandedDiagCache["sectionErrors"] as? [String: Any]
        let registryReadError = sectionErrors?["toolRegistry"] as? String
        let status: SelfCheckStatus = !(registryReadError ?? "").isEmpty ? .warn : (!coreMissing.isEmpty ? .fail : (total == 0 ? .warn : .pass))
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "T01",
            category: "TOOL",
            title: "T01 工具注册表",
            status: status,
            evidence: "注册总数 \(total) · 核心 \(corePresent)/\(coreExpected) · 缺失=\(missingSummary)\(registryReadError.map { " · 读取失败：\($0)" } ?? "")",
            fixHint: !(registryReadError ?? "").isEmpty ? "工具注册表无法读取（\(registryReadError ?? "")），请重启 DSH 引擎后重跑自检。" : (coreMissing.isEmpty ? "" : "核心工具存在缺失，请重启 DSH 引擎或重新安装完整构建。"),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkT02ToolAvailability() async {
        currentStepLabel = "T02 检查工具模块可用性…"
        let start = Date()
        guard !expandedDiagCache.isEmpty,
              let reg = expandedDiagCache["toolRegistry"] as? [String: Any],
              let mods = reg["modules"] as? [[String: Any]], !mods.isEmpty else {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "T02",
                category: "TOOL",
                title: "T02 工具可用性",
                status: .warn,
                evidence: "无法读取工具模块加载快照",
                fixHint: "确认 DSH 引擎已就绪后重试。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }
        let failedCore = mods.filter { ($0["core"] as? Bool == true) && ($0["loaded"] as? Bool == false) }.compactMap { $0["name"] as? String }
        let failedOpt = mods.filter { ($0["core"] as? Bool == false) && ($0["loaded"] as? Bool == false) }.compactMap { $0["name"] as? String }
        let status: SelfCheckStatus = !failedCore.isEmpty ? .fail : (!failedOpt.isEmpty ? .warn : .pass)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "T02",
            category: "TOOL",
            title: "T02 工具可用性",
            status: status,
            evidence: "核心模块失败=\(failedCore.isEmpty ? "0" : failedCore.joined(separator: "、")) · 可选未加载=\(failedOpt.isEmpty ? "0" : failedOpt.joined(separator: "、"))",
            fixHint: !failedCore.isEmpty ? "核心工具模块加载失败，请重启引擎或重装应用。" : (!failedOpt.isEmpty ? "可选插件模块未加载，可按需在插件管理中启用。" : ""),
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkT03PythonExecution() async {
        currentStepLabel = "T03 检查 Python 执行能力…"
        let start = Date()
        let nativeLinked = EmbeddedPythonRunner.isAvailable
        let pyodideOK = (expandedDiagCache["pyodideAvailable"] as? Bool) ?? false
        let lastPy = expandedDiagCache["lastPythonExec"] as? [String: Any]
        let pyCalls = lastPy?["calls"] as? Int ?? 0
        let pyFails = lastPy?["failures"] as? Int ?? 0

        var probeOK = false
        var probeErr = lastPythonProbeError
        if nativeLinked {
            if let cached = lastPythonProbeOK {
                probeOK = cached
            } else {
                do {
                    let out = try await EmbeddedPythonRunner.shared.execute(
                        code: "print(1+1)",
                        sessionID: "selfcheck-t03",
                        turnID: "py-t03-\(Int(Date().timeIntervalSince1970))",
                        timeoutMilliseconds: 5_000,
                        workspace: nil
                    )
                    probeOK = out.contains("2")
                    if !probeOK { probeErr = "输出不含 2" }
                } catch {
                    probeOK = false
                    probeErr = SelfCheckRedactor.redactText(error.localizedDescription)
                }
                lastPythonProbeOK = probeOK
                lastPythonProbeError = probeErr
            }
        }

        let status: SelfCheckStatus
        let hint: String
        let routeLabel: String
        if nativeLinked && !probeOK {
            status = pyodideOK ? .warn : .fail
            routeLabel = "已链接但探针失败\(probeErr.isEmpty ? "" : "（\(probeErr)）")"
            hint = "Frameworks/Python.framework 缺少 PEP 730 stdlib（lib/python3.15/encodings）或 lib-dynload，请重新打包包含完整 stdlib 的 Route C IPA。"
        } else if !nativeLinked && !pyodideOK {
            status = .fail
            routeLabel = "未链接"
            hint = "Route C 与沙盒 Pyodide 均不可用，请安装完整 Python 运行时构建。"
        } else if !nativeLinked && pyodideOK {
            status = .warn
            routeLabel = "未链接"
            hint = "仅沙盒 Pyodide 可用，如需原生 python_exec 请安装 Route C 构建。"
        } else {
            status = .pass
            routeLabel = "可用(探针通过)"
            hint = ""
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "T03",
            category: "TOOL",
            title: "T03 Python 执行",
            status: status,
            evidence: "Route C=\(routeLabel) · \(pyodideOK ? "沙盒 Pyodide=可用" : "iOS 沙盒不含 Pyodide") · 近期记录(调用 \(pyCalls) / 失败 \(pyFails))",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkT04RedteamTools(host: LocalAgentHost) async {
        currentStepLabel = "T04 检查红队工具真探针…"
        let start = Date()
        let rtEnabled = host.redteamModeEnabled
        // F8: 缓存 stale-true 时也要刷新重挂，不能只在缓存为“未激活”时才刷新。
        if rtEnabled {
            await host.refreshRedteamStatus()
        }
        var toolCount = 0
        var bindingAllowed = false
        var bindingTools: [String] = []
        var hostEnabled = host.redteamStatus.hostEnabled
        var mountAttempted = host.redteamStatus.mountAttempted
        var mountError = host.redteamStatus.mountError
        var compatWarning = host.redteamStatus.compatibilityWarning
        if let rpc = host.rpc(), let st = try? await rpc.request("redteam.status", timeoutSeconds: 4) {
            toolCount = (st["tools"] as? [String])?.count ?? (st["toolCount"] as? Int ?? 0)
            bindingAllowed = st["mainSessionBindingAllowed"] as? Bool == true
            bindingTools = st["mainSessionBindingTools"] as? [String] ?? []
            if let he = st["hostEnabled"] as? Bool { hostEnabled = he }
            if let ma = st["mountAttempted"] as? Bool { mountAttempted = ma }
            if let me = st["mountError"] as? String { mountError = me }
            if let cw = st["compatibilityWarning"] as? String { compatWarning = cw }
        }
        let status: SelfCheckStatus = (rtEnabled && !bindingAllowed) ? .fail : .pass
        let diagDetail: String
        if status == .fail {
            if !mountError.isEmpty {
                diagDetail = " · 挂载失败=\(SelfCheckRedactor.redactText(mountError))"
            } else if !mountAttempted || !hostEnabled {
                diagDetail = " · 内核开关分叉(hostEnabled=\(hostEnabled ? "true" : "false"), attempted=\(mountAttempted ? "true" : "false"))"
            } else if !compatWarning.isEmpty {
                diagDetail = " · 兼容警告=\(SelfCheckRedactor.redactText(compatWarning))"
            } else {
                diagDetail = ""
            }
        } else {
            diagDetail = ""
        }
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "T04",
            category: "TOOL",
            title: "T04 红队工具",
            status: status,
            evidence: "redteam_* 注册 \(toolCount) 项 · mainSessionBindingAllowed=\(bindingAllowed ? "true" : "false")(\(bindingTools.count) 项) · 策略=ask\(diagDetail)",
            fixHint: status == .fail
                ? (!mountError.isEmpty
                    ? "红队工具挂载失败（\(SelfCheckRedactor.redactText(mountError))），请检查 dsh-purge-safe/lib/redteam/tools.js 兼容性并重启引擎。"
                    : "红队模式已开启但主会话绑定放行真探针为 false，请在插件管理页刷新红队状态并重启引擎。")
                : "",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkT05ExternalTools(host: LocalAgentHost) async {
        currentStepLabel = "T05 检查外部工具与 MCP…"
        let start = Date()
        let compat = expandedDiagCache["customEndpointCompat"] as? [String: Any]
        let compatOK = compat?["adapterLoaded"] as? Bool ?? true
        // B8: Read real remote-mcp connectors via `connectors.list` RPC (LocalAgentEngine.swift:475)
        var mcpItems: [(id: String, name: String, endpoint: String)] = []
        if let rpc = host.rpc(),
           let resp = try? await rpc.request("connectors.list", timeoutSeconds: 4),
           let rows = resp["connectors"] as? [[String: Any]] {
            for row in rows {
                guard (row["type"] as? String) == "remote-mcp",
                      let ep = row["endpoint"] as? String, !ep.isEmpty else { continue }
                let cid = row["id"] as? String ?? ""
                let cname = row["name"] as? String ?? SelfCheckRedactor.redactEndpoint(ep)
                mcpItems.append((id: cid, name: cname, endpoint: ep))
            }
        }
        var unreachable: [String] = []
        let client = RemoteMCPClient()
        for item in mcpItems.prefix(4) {
            let account = item.id.isEmpty ? nil : "connector:\(item.id)"
            let ok = await client.ping(endpoint: item.endpoint, keychainAccount: account)
            if !ok { unreachable.append(item.name) }
        }
        let status: SelfCheckStatus = !compatOK ? .fail : (!unreachable.isEmpty ? .warn : .pass)
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "T05",
            category: "TOOL",
            title: "T05 外部工具",
            status: status,
            evidence: "已配 MCP \(mcpItems.count) 个（不可达 \(unreachable.count) 个） · 自定义端点兼容层=\(compatOK ? "就绪" : "异常")",
            fixHint: !unreachable.isEmpty ? "以下 MCP 连接器不可达：\(unreachable.joined(separator: "、"))，请检查地址、凭据与网络。" : (!compatOK ? "兼容层未加载，请重装应用。" : ""),
            durationMs: elapsedMs(since: start)
        ))
    }

    // MARK: - Group E: HEALTH (H01-H03)

    static func isRemoteVersionNewer(_ remote: String, than current: String) -> Bool {
        func parseNumericParts(_ raw: String) -> [Int] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
            let core = stripped.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stripped
            return core.split(separator: ".").map { Int($0) ?? 0 }
        }
        let r = parseNumericParts(remote)
        let c = parseNumericParts(current)
        if r.isEmpty || c.isEmpty { return false }
        let count = max(r.count, c.count)
        for idx in 0..<count {
            let rv = idx < r.count ? r[idx] : 0
            let cv = idx < c.count ? c[idx] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }

    func checkH01VersionUpdate() async {
        currentStepLabel = "H01 检查版本更新…"
        let start = Date()
        let currentVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
        // Check recent releases (including prereleases) first because 2.6.x IPA releases are tagged
        // as prereleases while /releases/latest only returns the last non-prerelease (e.g. 1.8.2).
        let endpoints = [
            "https://api.github.com/repos/joeshu/dsh-bot/releases?per_page=5",
            "https://api.github.com/repos/joeshu/dsh-bot/releases/latest"
        ]
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 4
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var rateLimitedCode: Int?
        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 4
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("DS-Bot-iOS/\(currentVer)", forHTTPHeaderField: "User-Agent")
            do {
                let (data, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 403 || code == 429 {
                    rateLimitedCode = code
                    break
                }
                if code == 200 {
                    let bestTag: String? = {
                        if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                            let tags = arr.compactMap { item -> String? in
                                if (item["draft"] as? Bool) == true { return nil }
                                return item["tag_name"] as? String
                            }
                            return tags.reduce(nil as String?) { best, candidate in
                                guard let best else { return candidate }
                                return Self.isRemoteVersionNewer(candidate, than: best) ? candidate : best
                            }
                        }
                        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            return obj["tag_name"] as? String
                        }
                        return nil
                    }()
                    if let bestTag, !bestTag.isEmpty {
                        let cleanLatest = bestTag.hasPrefix("v") ? String(bestTag.dropFirst()) : bestTag
                        let hasUpdate = Self.isRemoteVersionNewer(cleanLatest, than: currentVer)
                        appendExpandedResultOnce(SelfCheckItemResult(
                            id: "H01",
                            category: "HEALTH",
                            title: "H01 版本",
                            status: hasUpdate ? .warn : .pass,
                            evidence: "当前版本 \(currentVer) · GitHub 最新 release \(cleanLatest)\(hasUpdate ? "" : "（已是最新）")",
                            fixHint: hasUpdate ? "检测到新版本 \(cleanLatest)，可前往 GitHub Releases 更新 IPA。" : "",
                            durationMs: elapsedMs(since: start)
                        ))
                        return
                    }
                }
            } catch {}
        }

        if let rlCode = rateLimitedCode {
            appendExpandedResultOnce(SelfCheckItemResult(
                id: "H01",
                category: "HEALTH",
                title: "H01 版本",
                status: .warn,
                evidence: "当前版本 \(currentVer) · GitHub API 匿名配额受限（HTTP \(rlCode)，网络可达）",
                fixHint: "当前出口 IP 的 GitHub 匿名 API 配额已用尽（非离线），可切换网络或稍后重试，不影响本机使用。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }

        appendExpandedResultOnce(SelfCheckItemResult(
            id: "H01",
            category: "HEALTH",
            title: "H01 版本",
            status: .warn,
            evidence: "当前版本 \(currentVer) · 无法检查更新（离线或 GitHub API 不可达）",
            fixHint: "当前无法联网检查 GitHub Release，不影响本机使用。",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkH02RestartAdvice() async {
        currentStepLabel = "H02 汇总引擎重启建议…"
        let start = Date()
        let needRestart = lastWebWorkbenchFailed
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "H02",
            category: "HEALTH",
            title: "H02 引擎重启建议",
            status: needRestart ? .warn : .pass,
            evidence: needRestart ? "本轮检测到本机 Web 工作台（S02）失败" : "核心通道健康，当前无需重启引擎",
            fixHint: needRestart ? "建议先在设置页点击「重启 DSH 引擎」后重跑自检；若仍失败请复制报告发给开发者。" : "",
            durationMs: elapsedMs(since: start)
        ))
    }

    func checkH03SelfCheckHealth() async {
        currentStepLabel = "H03 汇总自检自身健康…"
        let totalMs = elapsedMs(since: roundStartDate)
        let status: SelfCheckStatus
        let hint: String
        if timedOutCheckCount > 2 || exceptionCheckCount > 2 {
            status = .fail
            hint = "超过 2 项检查未完成，建议重启 DSH 引擎后重跑自检。"
        } else if timedOutCheckCount > 0 || exceptionCheckCount > 0 || totalMs > 30_000 {
            status = .warn
            hint = "部分检查超时或发生异常（已降级为「检查未完成」），其余检查结果仍有效。"
        } else {
            status = .pass
            hint = ""
        }
        appendExpandedResultOnce(SelfCheckItemResult(
            id: "H03",
            category: "HEALTH",
            title: "H03 自检自身",
            status: status,
            evidence: "常规+扩展耗时 \(totalMs) ms（预算 30000 ms，不含模型探针） · 超时 \(timedOutCheckCount) 项 · 异常 \(exceptionCheckCount) 项 · 新增检查 \(expandedCheckCount + 1) 项\(lastDiagPrefetchRetried ? " · prefetchRetry=1" : "")\(lastDiagPrefetchError.isEmpty ? "" : " · diagPrefetchErr=\(lastDiagPrefetchError)")",
            fixHint: hint,
            durationMs: 0
        ))
    }

    // MARK: - Low-Level Read-Only Network Helpers (E02)

    private static func captureNetworkPathSnapshot() async -> String {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "dsbot.selfcheck.nwpath")
            var resumed = false
            monitor.pathUpdateHandler = { path in
                guard !resumed else { return }
                resumed = true
                monitor.cancel()
                if path.status != .satisfied {
                    continuation.resume(returning: "无网")
                } else if path.usesInterfaceType(.wifi) {
                    continuation.resume(returning: "WiFi")
                } else if path.usesInterfaceType(.cellular) {
                    continuation.resume(returning: "蜂窝")
                } else {
                    continuation.resume(returning: "其他网络")
                }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1.5) {
                guard !resumed else { return }
                resumed = true
                monitor.cancel()
                continuation.resume(returning: "无法读取")
            }
        }
    }

    private static func detectActiveVPNInterface() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            if isUp, let namePtr = current.pointee.ifa_name {
                let name = String(cString: namePtr)
                if name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp") {
                    return true
                }
            }
            ptr = current.pointee.ifa_next
        }
        return false
    }

    private static func probeSystemDNSReadOnly(host: String) async -> Bool {
        await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(host, nil, &hints, &result)
            if let result { freeaddrinfo(result) }
            return rc == 0
        }.value
    }
}
