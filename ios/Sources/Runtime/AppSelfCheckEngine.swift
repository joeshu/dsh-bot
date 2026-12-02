import AVFoundation
import Foundation
import Speech
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

public enum SelfCheckMode: String, CaseIterable, Identifiable, Sendable {
    case routine = "常规自检"
    case aiModels = "AI 模型自检"
    case all = "全部自检"

    public var id: String { rawValue }
}

public enum SelfCheckStatus: String, Sendable, Equatable {
    case pending
    case running
    case pass
    case warn
    case fail

    public var label: String {
        switch self {
        case .pending: return "等待"
        case .running: return "检测中"
        case .pass: return "通过"
        case .warn: return "警告"
        case .fail: return "失败"
        }
    }

    public var iconName: String {
        switch self {
        case .pending: return "circle.dashed"
        case .running: return "arrow.triangle.2.circlepath"
        case .pass: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .fail: return "xmark.octagon.fill"
        }
    }
}

public struct SelfCheckItemResult: Identifiable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let title: String
    public var status: SelfCheckStatus
    public var evidence: String
    public var fixHint: String
    public var durationMs: Int?

    public init(
        id: String,
        category: String,
        title: String,
        status: SelfCheckStatus = .pending,
        evidence: String = "",
        fixHint: String = "",
        durationMs: Int? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.status = status
        self.evidence = evidence
        self.fixHint = fixHint
        self.durationMs = durationMs
    }
}

public struct SelfCheckModelTarget: Identifiable, Equatable, Sendable {
    public let id: String
    public let profileName: String
    public let apiBaseURL: String
    public let modelId: String
    public let isDefault: Bool

    public init(id: String, profileName: String, apiBaseURL: String, modelId: String, isDefault: Bool = false) {
        self.id = id
        self.profileName = profileName
        self.apiBaseURL = apiBaseURL
        self.modelId = modelId
        self.isDefault = isDefault
    }
}

/// Strictly redacts API URLs, Bearer tokens, `sk-*` keys, Cookie values, and non-loopback IPv4 literals
/// before any diagnostic text is displayed or copied to the clipboard.
public enum SelfCheckRedactor {
    public static func redactEndpoint(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let host = url.host else {
            return "(自定义端点)"
        }
        let scheme = url.scheme ?? "https"
        if host == "127.0.0.1" || host == "localhost" {
            return "127.0.0.1:\(url.port ?? 0)"
        }
        let ipv4Parts = host.split(separator: ".")
        let isIPv4 = ipv4Parts.count == 4 && ipv4Parts.allSatisfy { Int($0) != nil }
        if isIPv4 || host.contains(":") {
            return "\(scheme)://custom-ip"
        }
        return "\(scheme)://\(host)"
    }

    public static func redactText(_ raw: String) -> String {
        var text = SecretRedactor.redactCommonTokens(raw)
        if let rx = try? NSRegularExpression(pattern: "https?://(?!127\\.0\\.0\\.1\\b)\\d{1,3}(?:\\.\\d{1,3}){3}(?::\\d+)?", options: [.caseInsensitive]) {
            let range = NSRange(text.startIndex..., in: text)
            text = rx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "https://[REDACTED-IP]")
        }
        if let bareIPPortRx = try? NSRegularExpression(pattern: "(?<![\\d.])(?!127\\.0\\.0\\.1\\b)\\d{1,3}(?:\\.\\d{1,3}){3}:\\d{1,5}\\b", options: []) {
            let range = NSRange(text.startIndex..., in: text)
            text = bareIPPortRx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "[REDACTED-IP:PORT]")
        }
        if let cookieRx = try? NSRegularExpression(pattern: "(Cookie\\s*[:=]\\s*)[^\\r\\n;]+", options: [.caseInsensitive]) {
            let range = NSRange(text.startIndex..., in: text)
            text = cookieRx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "$1[REDACTED]")
        }
        if let macUserRx = try? NSRegularExpression(pattern: "/Users/[^/\\s]+", options: []) {
            let range = NSRange(text.startIndex..., in: text)
            text = macUserRx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "/Users/[REDACTED]")
        }
        if let linuxUserRx = try? NSRegularExpression(pattern: "/home/[^/\\s]+", options: []) {
            let range = NSRange(text.startIndex..., in: text)
            text = linuxUserRx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "/home/[REDACTED]")
        }
        return text
    }
}

/// On-demand In-App Self-Check Engine (Routine local checks + AI Model probes).
/// - Runs ONLY when explicitly triggered by the user (never on launch, never in background).
/// - Permission checks are 100% read-only and NEVER trigger system permission prompts.
/// - AI Model probes read ONLY the app's own configured endpoints/models (zero hardcoded relays or keys).
@MainActor
public final class AppSelfCheckStore: ObservableObject {
    @Published public private(set) var items: [SelfCheckItemResult] = []
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var progress: Double = 0.0
    @Published public internal(set) var currentStepLabel: String = ""
    @Published public private(set) var lastRunMode: SelfCheckMode = .routine
    @Published public private(set) var lastRunAt: Date?

    private var activeTask: Task<Void, Never>?

    public static let fixedProbePrompt = "你好"
    static let expandedCategoryKeys: Set<String> = ["ENV", "CFG", "FEAT", "TOOL", "HEALTH"]

    // Read-only in-memory context shared with expanded checks (cleared on every run)
    var lastHostNetworkServerDate: Date?
    var lastWebWorkbenchFailed: Bool = false
    var lastPythonProbeOK: Bool? = nil
    var lastPythonProbeError: String = ""
    var lastDiagPrefetchError: String = ""
    var lastDiagPrefetchRetried: Bool = false
    var lastISHReady: Bool = true
    var lastISHMissingTools: [String] = []
    var lastWorkspaceWritable: Bool = true
    var expandedDiagCache: [String: Any] = [:]
    var timedOutCheckCount: Int = 0
    var exceptionCheckCount: Int = 0
    var roundStartDate: Date = Date()

    public init() {}

    public var passCount: Int { items.filter { $0.status == .pass }.count }
    public var warnCount: Int { items.filter { $0.status == .warn }.count }
    public var failCount: Int { items.filter { $0.status == .fail }.count }
    public var issueCount: Int { warnCount + failCount }
    public var expandedCheckCount: Int { items.filter { Self.expandedCategoryKeys.contains($0.category) }.count }

    public func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isRunning = false
        currentStepLabel = "已取消"
    }

    public func run(mode: SelfCheckMode, host: LocalAgentHost) {
        activeTask?.cancel()
        lastRunMode = mode
        isRunning = true
        progress = 0.0
        currentStepLabel = "正在准备自检…"
        items = []

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunning = false
                self.lastRunAt = Date()
            }

            var planSteps: [() async -> Void] = []

            self.lastHostNetworkServerDate = nil
            self.lastWebWorkbenchFailed = false
            self.lastPythonProbeOK = nil
            self.lastPythonProbeError = ""
            self.lastDiagPrefetchError = ""
            self.lastDiagPrefetchRetried = false
            self.lastISHReady = true
            self.lastISHMissingTools = []
            self.lastWorkspaceWritable = true
            self.expandedDiagCache = [:]
            self.timedOutCheckCount = 0
            self.exceptionCheckCount = 0
            self.roundStartDate = Date()

            if mode == .routine || mode == .all {
                planSteps.append(contentsOf: [
                    { await self.checkEngineAndRuntime(host: host) },
                    { await self.checkWebWorkbench(host: host) },
                    { await self.checkPluginsAndPins(host: host) },
                    { await self.checkStorageAndSessions(host: host) },
                    { await self.checkISHTerminalBridge() },
                    { await self.checkMemoryAndJetsam() },
                    { await self.checkPermissionsReadOnly() },
                    { await self.checkRedteamAndApprovals(host: host) },
                    { await self.checkHostNetworkEgress() },
                    // Fetch single consolidated read-only kernel diagnostics snapshot for expanded checks
                    { await self.prefetchExpandedDiagnostics(host: host) },
                    // Group A: ENV (E01-E05)
                    { await self.runExpandedWithBudget(id: "E01", category: "ENV", title: "E01 系统与设备") { await self.checkE01SystemAndDevice() } },
                    { await self.runExpandedWithBudget(id: "E02", category: "ENV", title: "E02 网络环境") { await self.checkE02NetworkEnvironment() } },
                    { await self.runExpandedWithBudget(id: "E03", category: "ENV", title: "E03 时间与区域") { await self.checkE03TimeAndLocale() } },
                    { await self.runExpandedWithBudget(id: "E04", category: "ENV", title: "E04 热与性能状态") { await self.checkE04ThermalAndPerformance() } },
                    { await self.runExpandedWithBudget(id: "E05", category: "ENV", title: "E05 沙盒根基") { await self.checkE05SandboxFoundation(host: host) } },
                    // Group B: CFG (C01-C06)
                    { await self.runExpandedWithBudget(id: "C01", category: "CFG", title: "C01 模型配置") { await self.checkC01ModelConfiguration(host: host) } },
                    { await self.runExpandedWithBudget(id: "C02", category: "CFG", title: "C02 路由与成本") { await self.checkC02RoutingAndCost(host: host) } },
                    { await self.runExpandedWithBudget(id: "C03", category: "CFG", title: "C03 审批与护栏") { await self.checkC03ApprovalAndGuardrails(host: host) } },
                    { await self.runExpandedWithBudget(id: "C04", category: "CFG", title: "C04 开关一致性") { await self.checkC04SwitchConsistency(host: host) } },
                    { await self.runExpandedWithBudget(id: "C05", category: "CFG", title: "C05 引擎配置") { await self.checkC05EngineConfiguration(host: host) } },
                    { await self.runExpandedWithBudget(id: "C06", category: "CFG", title: "C06 备份与数据") { await self.checkC06BackupAndDatabase(host: host) } },
                    // Group C: FEAT (F01-F08)
                    { await self.runExpandedWithBudget(id: "F01", category: "FEAT", title: "F01 聊天") { await self.checkF01ChatFeature(host: host) } },
                    { await self.runExpandedWithBudget(id: "F02", category: "FEAT", title: "F02 终端 / iSH") { await self.checkF02TerminalHistory(host: host) } },
                    { await self.runExpandedWithBudget(id: "F03", category: "FEAT", title: "F03 Web 工作台") { await self.checkF03WebWorkbenchState(host: host) } },
                    { await self.runExpandedWithBudget(id: "F04", category: "FEAT", title: "F04 文件") { await self.checkF04FileChannel() } },
                    { await self.runExpandedWithBudget(id: "F05", category: "FEAT", title: "F05 插件生态") { await self.checkF05PluginEcosystem(host: host) } },
                    { await self.runExpandedWithBudget(id: "F06", category: "FEAT", title: "F06 自动化 / 定时任务") { await self.checkF06AutomationScheduler(host: host) } },
                    { await self.runExpandedWithBudget(id: "F07", category: "FEAT", title: "F07 知识库 / RAG") { await self.checkF07KnowledgeRAG(host: host) } },
                    { await self.runExpandedWithBudget(id: "F08", category: "FEAT", title: "F08 诊断与遥测") { await self.checkF08DiagnosticsTelemetry(host: host) } },
                    // Group D: TOOL (T01-T05)
                    { await self.runExpandedWithBudget(id: "T01", category: "TOOL", title: "T01 工具注册表") { await self.checkT01ToolRegistry() } },
                    { await self.runExpandedWithBudget(id: "T02", category: "TOOL", title: "T02 工具可用性") { await self.checkT02ToolAvailability() } },
                    { await self.runExpandedWithBudget(id: "T03", category: "TOOL", title: "T03 Python 执行") { await self.checkT03PythonExecution() } },
                    { await self.runExpandedWithBudget(id: "T04", category: "TOOL", title: "T04 红队工具") { await self.checkT04RedteamTools(host: host) } },
                    { await self.runExpandedWithBudget(id: "T05", category: "TOOL", title: "T05 外部工具") { await self.checkT05ExternalTools(host: host) } },
                    // Group E: HEALTH (H01-H03)
                    { await self.runExpandedWithBudget(id: "H01", category: "HEALTH", title: "H01 版本") { await self.checkH01VersionUpdate() } },
                    { await self.runExpandedWithBudget(id: "H02", category: "HEALTH", title: "H02 引擎重启建议") { await self.checkH02RestartAdvice() } },
                    { await self.checkH03SelfCheckHealth() },
                ])
            }

            if mode == .aiModels || mode == .all {
                let targets = self.discoverConfiguredModels(host: host)
                if targets.isEmpty {
                    planSteps.append {
                        self.appendResult(SelfCheckItemResult(
                            id: "ai_models_empty",
                            category: "aiModels",
                            title: "已配置模型清单",
                            status: .warn,
                            evidence: "未发现已配置的模型（请先在「模型服务与 Keychain 凭据」配置端点与默认模型）",
                            fixHint: "前往设置 → 模型服务与 Keychain 凭据，保存 API Key 并拉取或填写模型 ID。"
                        ))
                    }
                } else {
                    for target in targets {
                        planSteps.append {
                            await self.probeConfiguredModel(target, host: host)
                        }
                    }
                }
            }

            let total = max(1, planSteps.count)
            for (index, step) in planSteps.enumerated() {
                if Task.isCancelled { break }
                await step()
                self.progress = Double(index + 1) / Double(total)
            }
            self.currentStepLabel = Task.isCancelled ? "已取消" : "自检完成"
        }
    }

    // MARK: - A. Routine Local Checks (Zero LLM Calls)

    private func checkEngineAndRuntime(host: LocalAgentHost) async {
        currentStepLabel = "检查引擎与运行时…"
        let start = Date()
        let genPrefix = String(host.runtimeGeneration.uuidString.prefix(8))
        let pyAvailable = EmbeddedPythonRunner.isAvailable

        guard host.state == .ready, let rpc = host.rpc() else {
            appendResult(SelfCheckItemResult(
                id: "engine",
                category: "routine",
                title: "引擎与运行时",
                status: .fail,
                evidence: "DSH 状态=\(host.state) · generation=\(genPrefix) · Route C Python=\(pyAvailable ? "已链接" : "未链接(0)")",
                fixHint: "前往「系统诊断与备份」重启 DSH 引擎，若反复异常请尝试安全模式排查插件。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }

        let info = try? await rpc.request("agent.info", timeoutSeconds: 8)
        let dshVer = info?["dshVersion"] as? String ?? (host.embeddedRuntimeLabel ?? "unknown")
        let nodeVer = info?["nodeVersion"] as? String ?? "unknown"

        if !pyAvailable {
            appendResult(SelfCheckItemResult(
                id: "engine",
                category: "routine",
                title: "引擎与运行时",
                status: .warn,
                evidence: "DSH \(dshVer) · Node \(nodeVer) · gen=\(genPrefix) · 原生 Python Route C 未链接 (DSBOT_PYTHON_NATIVE_ENABLED=0)",
                fixHint: "如需 python_exec 原生执行，请安装链接了 Python.xcframework 的 Route C 构建。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }

        // Minimal local Python probe when Route C is linked (5s hard timeout)
        var pyProbeNote = "Route C 已链接"
        var pyOK = true
        var pyErrText = ""
        do {
            let out = try await EmbeddedPythonRunner.shared.execute(
                code: "print(1+1)",
                sessionID: "selfcheck",
                turnID: "py-\(Int(Date().timeIntervalSince1970))",
                timeoutMilliseconds: 5_000,
                workspace: host.workspace
            )
            pyOK = out.contains("2")
            pyProbeNote = pyOK ? "Python Route C 探针=OK(2)" : "Python Route C 输出异常"
            if !pyOK { pyErrText = "输出不含 2" }
        } catch {
            pyOK = false
            pyErrText = SelfCheckRedactor.redactText(error.localizedDescription)
            pyProbeNote = "Python 探针失败：\(pyErrText)"
        }
        self.lastPythonProbeOK = pyOK
        self.lastPythonProbeError = pyErrText

        appendResult(SelfCheckItemResult(
            id: "engine",
            category: "routine",
            title: "引擎与运行时",
            status: pyOK ? .pass : .warn,
            evidence: "DSH \(dshVer) · Node \(nodeVer) · gen=\(genPrefix) · \(pyProbeNote)",
            fixHint: pyOK ? "" : "Frameworks/Python.framework 缺少 PEP 730 stdlib（lib/python3.15/encodings）或 lib-dynload，请重新打包包含完整 stdlib 的 Route C IPA。",
            durationMs: elapsedMs(since: start)
        ))
    }

    private func checkWebWorkbench(host: LocalAgentHost) async {
        currentStepLabel = "检查本机 Web 工作台与回环鉴权…"
        let start = Date()
        guard let rpc = host.rpc() else {
            appendResult(SelfCheckItemResult(
                id: "web_workbench",
                category: "routine",
                title: "本机 Web 工作台",
                status: .fail,
                evidence: "RPC 通道未就绪，无法查询 web.ui.info",
                fixHint: "等待 DSH 引擎就绪后重新运行自检。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }

        do {
            let info = try await rpc.request("web.ui.info", timeoutSeconds: 8)
            let ready = info["ready"] as? Bool == true
            let port = info["port"] as? Int ?? 0
            let rawURL = info["url"] as? String ?? ""
            let authenticated = (info["authenticated"] as? Bool) ?? rawURL.contains("token=")
            let listenerCount = info["entryUrlListenerCount"] as? Int ?? -1
            let fbUsed = info["authenticatedUrlFallbackUsed"] as? Bool ?? false
            let authReason = (info["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let browserPort = AgentBrowserController.shared.allowedSelfInspectionPort ?? 0
            let portMatch = (port > 0 && browserPort == port)

            guard ready, port > 0, let entryURL = URL(string: rawURL), entryURL.host == "127.0.0.1" else {
                self.lastWebWorkbenchFailed = true
                appendResult(SelfCheckItemResult(
                    id: "web_workbench",
                    category: "routine",
                    title: "本机 Web 工作台",
                    status: .fail,
                    evidence: "web.ui.info ready=\(ready) port=\(port) reason=\(authReason.isEmpty ? "unknown" : authReason)",
                    fixHint: "当前可能处于恢复模式，退出安全模式并重启 DSH 引擎。",
                    durationMs: elapsedMs(since: start)
                ))
                return
            }

            let diagMeta = listenerCount >= 0 ? " · L:\(listenerCount) FB:\(fbUsed ? 1 : 0)" : ""
            if !authenticated {
                self.lastWebWorkbenchFailed = true
                let reasonLabel = authReason.isEmpty ? "token-not-issued" : authReason
                appendResult(SelfCheckItemResult(
                    id: "web_workbench",
                    category: "routine",
                    title: "本机 Web 工作台",
                    status: .fail,
                    evidence: "P:\(port) A:0 S:0 C:0\(diagMeta) · 原因=\(reasonLabel) · 浏览器自检端口匹配=\(portMatch ? "是" : "否")",
                    fixHint: "启动凭据从未签发（A:0，原因：\(reasonLabel)）。请确认 @deepseek-ai/dsh-host-authentication-token 已挂载到 iOS profile 并重启引擎。",
                    durationMs: elapsedMs(since: start)
                ))
                return
            }

            let bindHost = (info["bindHost"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tcpOk = info["loopbackConnectOk"] as? Bool
            let tcpMeta = (bindHost.isEmpty ? "" : " · bind=\(bindHost)")
                + (tcpOk == nil ? "" : " · tcp=\(tcpOk == true ? "ok" : "fail")")
            // Ephemeral non-redirect GET probe (reads status, Set-Cookie presence, and real URLError code)
            let (statusCode, cookieCount, urlErrorCode) = await Self.probeLoopbackAuth(url: entryURL)
            let ok = authenticated && (200...399).contains(statusCode) && cookieCount > 0
            self.lastWebWorkbenchFailed = !ok
            let errSuffix = urlErrorCode.map { " (URLError \($0))" } ?? ""
            appendResult(SelfCheckItemResult(
                id: "web_workbench",
                category: "routine",
                title: "本机 Web 工作台",
                status: ok ? .pass : .fail,
                evidence: "P:\(port) A:1 S:\(statusCode)\(errSuffix) C:\(cookieCount)\(diagMeta)\(tcpMeta) · 浏览器自检端口匹配=\(portMatch ? "是" : "否")",
                fixHint: ok ? "" : "回环鉴权未通过（A:1 S:\(statusCode) C:\(cookieCount)），请先在设置页重启 DSH 引擎后重新运行自检；若仍失败，请复制自检报告发给开发者定位。",
                durationMs: elapsedMs(since: start)
            ))
        } catch {
            appendResult(SelfCheckItemResult(
                id: "web_workbench",
                category: "routine",
                title: "本机 Web 工作台",
                status: .fail,
                evidence: "web.ui.info 调用失败：\(SelfCheckRedactor.redactText(error.localizedDescription))",
                fixHint: "检查 DSH 运行时是否正常存活，必要时重启引擎。",
                durationMs: elapsedMs(since: start)
            ))
        }
    }

    private func checkPluginsAndPins(host: LocalAgentHost) async {
        currentStepLabel = "检查插件生态与内置钉版…"
        let start = Date()
        // `host.installedPlugins` (`plugins.installed.list`) intentionally excludes embedded runtime
        // packages (`!embedded.has(item.name)` in `ios-plugin-manager.mjs`), so query `agent.info`
        // for `builtinPlugins` / `profile.bundles` / `plugins` to inspect pinned builtins accurately.
        let userPlugins = host.installedPlugins
        var builtinByName: [String: (version: String, enabled: Bool, userDisabled: Bool)] = [:]
        var activeBundles: Set<String> = []
        if let rpc = host.rpc(), let info = try? await rpc.request("agent.info", timeoutSeconds: 6) {
            if let rows = info["builtinPlugins"] as? [[String: Any]] {
                for row in rows {
                    if let name = row["name"] as? String {
                        let ver = row["version"] as? String ?? ""
                        let en = row["enabled"] as? Bool ?? false
                        let ud = row["userDisabled"] as? Bool ?? false
                        builtinByName[name] = (ver, en, ud)
                    }
                }
            }
            if let profile = info["profile"] as? [String: Any],
               let bundles = profile["bundles"] as? [String] {
                activeBundles.formUnion(bundles)
            }
            if let active = info["plugins"] as? [String] {
                activeBundles.formUnion(active)
            }
        }

        let expectedBuiltins: [(name: String, pin: String)] = [
            ("ds-bot", "0.3.8"),
            ("dsh-image-gen", "0.11.4"),
        ]
        var detectedBuiltins = 0
        var notes: [String] = []
        var warnings: [String] = []

        for item in expectedBuiltins {
            if let b = builtinByName[item.name] {
                detectedBuiltins += 1
                let ver = b.version.isEmpty ? item.pin : b.version
                let stateLabel = b.enabled ? "开" : (b.userDisabled ? "用户停用" : "关")
                notes.append("\(item.name)@\(ver)(\(stateLabel))")
                if !b.enabled {
                    warnings.append(b.userDisabled
                        ? "\(item.name)@\(ver) 已由用户停用"
                        : "\(item.name)@\(ver) 当前未激活")
                }
                if !b.version.isEmpty && b.version != item.pin {
                    warnings.append("\(item.name) 版本 \(b.version) 与钉版 \(item.pin) 不一致")
                }
            } else if activeBundles.contains(item.name) {
                detectedBuiltins += 1
                notes.append("\(item.name)@\(item.pin)(开)")
            } else if let found = userPlugins.first(where: { $0.name == item.name }) {
                detectedBuiltins += 1
                notes.append("\(found.name)@\(found.version)(\(found.enabled ? "开" : "关"))")
                if found.version != item.pin {
                    warnings.append("\(found.name) 版本 \(found.version) 与钉版 \(item.pin) 不一致")
                }
                // F10: 回退分支里“关”也要报 warning，否则已停用的内置插件会被静默判通过。
                if !found.enabled {
                    warnings.append("\(found.name)@\(found.version) 当前未激活")
                }
            } else {
                warnings.append("未检出 \(item.name)@\(item.pin)")
            }
        }
        if let purge = userPlugins.first(where: { $0.name.contains("purge-safe") }) {
            notes.append("\(purge.name)@\(purge.version)(\(purge.enabled ? "开" : "关"))")
        }
        notes.insert("内置 \(detectedBuiltins) 个 · 用户安装 \(userPlugins.count) 个", at: 0)

        appendResult(SelfCheckItemResult(
            id: "plugins",
            category: "routine",
            title: "插件与内置钉版",
            status: warnings.isEmpty ? .pass : .warn,
            evidence: notes.joined(separator: " · "),
            fixHint: warnings.isEmpty ? "" : "在「插件生态与红队演练宿主」核对插件状态：\(warnings.joined(separator: "；"))。",
            durationMs: elapsedMs(since: start)
        ))
    }

    private func checkStorageAndSessions(host: LocalAgentHost) async {
        currentStepLabel = "检查存储、Keychain 与会话…"
        let start = Date()
        let fm = FileManager.default
        let probeURL = host.workspace.appendingPathComponent(".dsbot-selfcheck-probe")
        var writable = false
        do {
            try fm.createDirectory(at: host.workspace, withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: probeURL, options: .atomic)
            try? fm.removeItem(at: probeURL)
            writable = true
        } catch {
            writable = false
        }
        self.lastWorkspaceWritable = writable

        let keyOK = await host.hasSavedAPIKey()
        let dbBytes = host.sqliteDatabaseSizeBytes()
        let dbSize = ByteCountFormatter.string(fromByteCount: dbBytes, countStyle: .file)
        let freeBytes = (try? host.workspace.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        let freeMB = Int(freeBytes / 1_048_576)
        let botCount = host.bots.count

        let status: SelfCheckStatus
        let hint: String
        if !writable {
            status = .fail
            hint = "工作区目录无法写入，请检查磁盘剩余空间并重启 App。"
        } else if !keyOK || freeMB < 200 {
            status = .warn
            hint = !keyOK ? "当前服务端点尚未在 Keychain 配置 API Key，请先配置。" : "设备可用磁盘空间低于 200 MB，建议清理空间。"
        } else {
            status = .pass
            hint = ""
        }

        appendResult(SelfCheckItemResult(
            id: "storage",
            category: "routine",
            title: "存储、凭据与会话",
            status: status,
            evidence: "工作区=\(writable ? "可读写" : "不可写") · Keychain=\(keyOK ? "已配置" : "未配置") · 智能体 \(botCount) 个 · SQLite \(dbSize) · 余量 \(freeMB) MB",
            fixHint: hint,
            durationMs: elapsedMs(since: start)
        ))
    }

    private func checkISHTerminalBridge() async {
        currentStepLabel = "检查 iSH 终端与工作区桥接（18s 超时）…"
        let start = Date()
        #if DSBOT_ISH_RUNTIME_ENABLED
        let probeCmd = "test -d /proc/ish && echo ISH=OK || echo ISH=NO; "
            + "test -w /workspace && echo WS=OK || echo WS=RO; "
            + "echo \":$PATH:\" | grep -q \":/workspace/bin:\" && echo PATH_BIN=OK || echo PATH_BIN=NO; "
            + "test -n \"$TZ\" && echo TZ_SYNC=OK || echo TZ_SYNC=NO; "
            + "for t in busybox sh tar gzip awk sed; do command -v $t >/dev/null 2>&1 && echo CORE_$t=1 || echo CORE_$t=0; done; "
            + "for t in jq rg git curl sqlite3 python3; do command -v $t >/dev/null 2>&1 && echo OPT_$t=1 || echo OPT_$t=0; done"
        do {
            let res = try await ARM64GuestPTYCommandRunner.shared.execute(
                command: probeCmd,
                sessionID: "selfcheck",
                turnID: "ish-\(Int(Date().timeIntervalSince1970))",
                timeoutSeconds: 18
            )
            let out = res.output
            let ishOK = out.contains("ISH=OK")
            let wsOK = out.contains("WS=OK")
            let pathBinOK = out.contains("PATH_BIN=OK")
            let tzOK = out.contains("TZ_SYNC=OK")
            let coreMissing = ["busybox", "sh", "tar", "awk", "sed"].filter { out.contains("CORE_\($0)=0") }
            let optPresent = ["jq", "rg", "git", "curl", "sqlite3", "python3"].filter { out.contains("OPT_\($0)=1") }
            self.lastISHReady = ishOK && wsOK && coreMissing.isEmpty
            self.lastISHMissingTools = coreMissing
            let status: SelfCheckStatus = self.lastISHReady ? .pass : .warn
            let optNote = optPresent.isEmpty ? "基线 BusyBox（出网走宿主 python_exec/web）" : "扩展 CLI: \(optPresent.joined(separator: "/"))"
            let ptySlots = await ISHLinuxPTYRuntime.shared.activeSessionTelemetry()
            appendResult(SelfCheckItemResult(
                id: "ish_terminal",
                category: "routine",
                title: "终端 / iSH 桥接",
                status: status,
                evidence: "PTY=正常（槽位 \(ptySlots.active)/\(ptySlots.max)） · /proc/ish=\(ishOK ? "是" : "否") · /workspace=\(wsOK ? "可写" : "只读") · 时区同步=\(tzOK ? "是" : "否") · /workspace/bin=\(pathBinOK ? "在PATH" : "未入PATH") · \(optNote)",
                fixHint: status == .pass ? "" : "iSH 基线根文件系统或 /workspace 桥接异常，可在「系统诊断与备份」修复 Alpine 根文件系统。",
                durationMs: elapsedMs(since: start)
            ))
        } catch {
            self.lastISHReady = false
            appendResult(SelfCheckItemResult(
                id: "ish_terminal",
                category: "routine",
                title: "终端 / iSH 桥接",
                status: .warn,
                evidence: "iSH 探针未通过（18s 保护）：\(SelfCheckRedactor.redactText(error.localizedDescription))",
                fixHint: "iSH 根文件系统或联网桥未就绪，可在「系统诊断与备份」修复 Alpine 根文件系统。",
                durationMs: elapsedMs(since: start)
            ))
        }
        #else
        self.lastISHReady = false
        appendResult(SelfCheckItemResult(
            id: "ish_terminal",
            category: "routine",
            title: "终端 / iSH 桥接",
            status: .warn,
            evidence: "当前构建未启用 DSBOT_ISH_RUNTIME_ENABLED",
            fixHint: "正式 IPA 构建会自动开启 iSH ARM64 终端引擎。",
            durationMs: elapsedMs(since: start)
        ))
        #endif
    }

    private func checkMemoryAndJetsam() async {
        currentStepLabel = "读取内存与 Jetsam 实测…"
        let start = Date()
        let snap = MemoryGovernor.shared.refreshSnapshot()
        let leases = TriEngineMemoryArbiter.shared.activeLeases.count
        let grantedMB = TriEngineMemoryArbiter.shared.totalGrantedMB
        let status: SelfCheckStatus
        switch snap.tier {
        case .normal: status = .pass
        case .warning, .urgent: status = .warn
        case .critical: status = .fail
        }
        appendResult(SelfCheckItemResult(
            id: "memory",
            category: "routine",
            title: "内存与 Jetsam 实测",
            status: status,
            evidence: String(
                format: "占用 %.0f MB · 可用余量 %.0f MB · V8 上限 %d MB · 档位 %@ · 活跃租约 %d 项 (%d MB)",
                snap.physFootprintMB,
                snap.availableMB,
                snap.nodeHeapLimitMB,
                snap.tier.displayName,
                leases,
                grantedMB
            ),
            fixHint: status == .pass ? "" : "内存压力偏高，建议在设置页点击「立即休眠后台 Fiber」。",
            durationMs: elapsedMs(since: start)
        ))
    }

    /// 100% read-only system permission inspection; never invokes any OS permission-prompt API.
    private func checkPermissionsReadOnly() async {
        currentStepLabel = "只读检查系统权限状态…"
        let start = Date()
        let micText: String
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: micText = "已允许"
        case .denied: micText = "已拒绝"
        case .undetermined: micText = "未请求"
        @unknown default: micText = "未知"
        }

        let speechText: String
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speechText = "已允许"
        case .denied: speechText = "已拒绝"
        case .restricted: speechText = "受限"
        case .notDetermined: speechText = "未请求"
        @unknown default: speechText = "未知"
        }

        let notifSettings = await UNUserNotificationCenter.current().notificationSettings()
        let notifText: String
        switch notifSettings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: notifText = "已允许"
        case .denied: notifText = "已拒绝"
        case .notDetermined: notifText = "未请求"
        @unknown default: notifText = "未知"
        }

        appendResult(SelfCheckItemResult(
            id: "permissions",
            category: "routine",
            title: "系统权限（只读）",
            status: .pass,
            evidence: "麦克风=\(micText) · 语音识别=\(speechText) · 通知=\(notifText)（未触发任何弹窗）",
            fixHint: "",
            durationMs: elapsedMs(since: start)
        ))
    }

    private func checkRedteamAndApprovals(host: LocalAgentHost) async {
        currentStepLabel = "检查红队绑定工具与审批护栏…"
        let start = Date()
        let rtEnabled = host.redteamModeEnabled
        // F8: 缓存 stale-true 时也要刷新重挂，不能只在缓存为“未激活”时才刷新。
        if rtEnabled {
            await host.refreshRedteamStatus()
        }
        var rtInstalled = host.redteamStatus.installed
        var redteamTools: [String] = []
        var bindingTools: [String] = []
        var bindingAllowed = false
        var hostEnabled = host.redteamStatus.hostEnabled
        var mountAttempted = host.redteamStatus.mountAttempted
        var mountError = host.redteamStatus.mountError
        var compatWarning = host.redteamStatus.compatibilityWarning
        // Query `redteam.status` directly (`agent.info.tools` only returns the static core native/dev tools).
        if let rpc = host.rpc(), let st = try? await rpc.request("redteam.status", timeoutSeconds: 6) {
            if let inst = st["installed"] as? Bool { rtInstalled = inst }
            redteamTools = st["tools"] as? [String] ?? []
            bindingTools = st["mainSessionBindingTools"] as? [String] ?? []
            bindingAllowed = st["mainSessionBindingAllowed"] as? Bool == true
            if let he = st["hostEnabled"] as? Bool { hostEnabled = he }
            if let ma = st["mountAttempted"] as? Bool { mountAttempted = ma }
            if let me = st["mountError"] as? String { mountError = me }
            if let cw = st["compatibilityWarning"] as? String { compatWarning = cw }
        }
        let hasBinding = !rtEnabled || (bindingAllowed && bindingTools.contains("redteam_engagement_open"))
        let status: SelfCheckStatus = hasBinding ? .pass : .warn
        let diagSuffix: String
        if !hasBinding {
            if !mountError.isEmpty {
                diagSuffix = " · 挂载失败=\(SelfCheckRedactor.redactText(mountError))"
            } else if !mountAttempted || !hostEnabled {
                diagSuffix = " · 内核开关分叉(hostEnabled=\(hostEnabled ? "true" : "false"), attempted=\(mountAttempted ? "true" : "false"))"
            } else if !compatWarning.isEmpty {
                diagSuffix = " · 兼容警告=\(SelfCheckRedactor.redactText(compatWarning))"
            } else {
                diagSuffix = ""
            }
        } else {
            diagSuffix = ""
        }
        appendResult(SelfCheckItemResult(
            id: "redteam_approval",
            category: "routine",
            title: "红队绑定与审批护栏",
            status: status,
            evidence: "红队插件=\(rtInstalled ? "已装" : "未装") · 红队模式=\(rtEnabled ? "开" : "关")(内核=\(hostEnabled ? "开" : "关")) · 红队工具数 \(redteamTools.count) · 主会话绑定放行=\(bindingTools.count) 项\(diagSuffix)",
            fixHint: status == .pass ? "" : (!mountError.isEmpty
                ? "红队工具挂载失败（\(SelfCheckRedactor.redactText(mountError))），请核对 dsh-purge-safe 兼容状态后重启引擎。"
                : "主会话未检出 redteam_engagement_open 绑定放行，请在插件管理页刷新红队状态并重启引擎。"),
            durationMs: elapsedMs(since: start)
        ))
    }

    private func checkHostNetworkEgress() async {
        currentStepLabel = "检查宿主网络出口（独立于 iSH）…"
        let start = Date()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        guard let probeURL = URL(string: "https://captive.apple.com/hotspot-detect.html") else { return }
        var req = URLRequest(url: probeURL)
        req.httpMethod = "HEAD"
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        do {
            let (_, resp) = try await session.data(for: req)
            let httpResp = resp as? HTTPURLResponse
            let code = httpResp?.statusCode ?? 0
            if let dateHeader = httpResp?.value(forHTTPHeaderField: "Date") {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                self.lastHostNetworkServerDate = df.date(from: dateHeader)
            }
            let ok = (200...399).contains(code)
            let ms = elapsedMs(since: start)
            appendResult(SelfCheckItemResult(
                id: "host_network",
                category: "routine",
                title: "宿主网络出口",
                status: ok ? .pass : .warn,
                evidence: "iPhone 宿主 HTTPS 连通（HTTP \(code) · \(ms) ms，独立于 iSH 终端）",
                fixHint: ok ? "" : "宿主网络返回 HTTP \(code)，请检查蜂窝/Wi-Fi 或代理。",
                durationMs: ms
            ))
        } catch {
            appendResult(SelfCheckItemResult(
                id: "host_network",
                category: "routine",
                title: "宿主网络出口",
                status: .fail,
                evidence: "宿主网络探测失败：\(SelfCheckRedactor.redactText(error.localizedDescription))",
                fixHint: "检查 iPhone 网络连接、低电量限制或系统代理。",
                durationMs: elapsedMs(since: start)
            ))
        }
    }

    // MARK: - B. AI Model Self-Check (User-Configured Models Only, Zero Hardcoding)

    func discoverConfiguredModels(host: LocalAgentHost) -> [SelfCheckModelTarget] {
        var targets: [SelfCheckModelTarget] = []
        var seen = Set<String>()

        // 0. Main session's actively bound custom provider route (if any) takes primary priority
        let mainBot = host.bots.first(where: \.isMain) ?? host.bots.first
        if let mainBot, let bound = host.sessionBoundRoutes[mainBot.id] {
            let boundBase = bound.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            let boundModel = bound.model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !boundBase.isEmpty, !boundModel.isEmpty {
                let key = "\(boundBase)|\(boundModel)"
                if seen.insert(key).inserted {
                    targets.append(SelfCheckModelTarget(
                        id: key,
                        profileName: "当前绑定厂商（\(bound.providerId)）",
                        apiBaseURL: boundBase,
                        modelId: boundModel,
                        isDefault: true
                    ))
                }
            }
        }

        // 1. Active endpoint default model (M01: marked isDefault = true only if no custom bound route is active)
        let activeBase = host.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeModel = (mainBot?.model ?? host.models.first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let activeProfileLabel = host.usesOfficialModels ? "DeepSeek 官方（当前）" : "当前自定义端点"
        if !activeBase.isEmpty, !activeModel.isEmpty {
            let key = "\(activeBase)|\(activeModel)"
            if seen.insert(key).inserted {
                targets.append(SelfCheckModelTarget(
                    id: key,
                    profileName: activeProfileLabel,
                    apiBaseURL: activeBase,
                    modelId: activeModel,
                    isDefault: targets.isEmpty
                ))
            }
        }

        // 2. All other distinct bot-configured models on the active endpoint
        if !activeBase.isEmpty {
            for bot in host.bots {
                let m = bot.model.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !m.isEmpty else { continue }
                let key = "\(activeBase)|\(m)"
                if seen.insert(key).inserted {
                    targets.append(SelfCheckModelTarget(
                        id: key,
                        profileName: activeProfileLabel,
                        apiBaseURL: activeBase,
                        modelId: m,
                        isDefault: false
                    ))
                }
            }
        }

        // 3. All saved multi-endpoint provider profiles
        for profile in ProviderProfileStore.shared.profiles {
            let base = profile.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = profile.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty, !model.isEmpty else { continue }
            let key = "\(base)|\(model)"
            if seen.insert(key).inserted {
                targets.append(SelfCheckModelTarget(
                    id: key,
                    profileName: profile.name,
                    apiBaseURL: base,
                    modelId: model,
                    isDefault: targets.isEmpty
                ))
            }
        }

        return targets
    }

    private func probeConfiguredModel(_ target: SelfCheckModelTarget, host: LocalAgentHost) async {
        let safeHost = SelfCheckRedactor.redactEndpoint(target.apiBaseURL)
        currentStepLabel = "探测模型 \(target.modelId)…"
        let start = Date()

        guard let provider = try? ModelProvider(target.apiBaseURL) else {
            appendResult(SelfCheckItemResult(
                id: "model_\(target.id)",
                category: "aiModels",
                title: "模型：\(target.modelId)",
                status: .fail,
                evidence: "\(safeHost) · API Base URL 无效",
                fixHint: "在「模型服务与 Keychain 凭据」修正该端点的 Base URL。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }

        guard let apiKey = try? await KeychainBridge().modelKey(provider: provider, migrateOfficialKey: false),
              !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendResult(SelfCheckItemResult(
                id: "model_\(target.id)",
                category: "aiModels",
                title: "模型：\(target.modelId)",
                status: .warn,
                evidence: "\(safeHost) · 未配置该端点的 Keychain API Key（跳过探测）",
                fixHint: "在「模型服务与 Keychain 凭据」切换到该端点并保存 API Key。",
                durationMs: elapsedMs(since: start)
            ))
            return
        }

        // Minimal streaming OpenAI-compat probe with clean messages (zero thinking content blocks)
        let endpoint = provider.endpoint("chat/completions")
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        let failSeverity: SelfCheckStatus = target.isDefault ? .fail : .warn
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        // M03: Fixed short probe prompt (identical across all models, zero user history).
        // Match production chat request shape via `provider.modelFields(...)` (e.g. thinking.disabled for deepseek-flash)
        // and allow 64 tokens so non-thinking / short greeting responses never truncate before emitting content.
        var payload: [String: Any] = (try? provider.modelFields(target.modelId)) ?? ["model": target.modelId]
        payload["stream"] = true
        payload["max_tokens"] = 64
        payload["temperature"] = 0
        payload["messages"] = [
            ["role": "user", "content": Self.fixedProbePrompt],
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                appendResult(SelfCheckItemResult(
                    id: "model_\(target.id)",
                    category: "aiModels",
                    title: "模型：\(target.modelId)",
                    status: .fail,
                    evidence: "\(safeHost) · 非 HTTP 响应",
                    fixHint: "检查端点地址与网络连通性。",
                    durationMs: elapsedMs(since: start)
                ))
                return
            }

            if !(200...299).contains(http.statusCode) {
                var errBytes = Data()
                for try await b in bytes {
                    errBytes.append(b)
                    if errBytes.count >= 512 { break }
                }
                let rawSnippet = String(decoding: errBytes, as: UTF8.self)
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanSnippet = SelfCheckRedactor.redactText(String(rawSnippet.prefix(180)))
                let reasonTag: String
                let fixHint: String
                switch http.statusCode {
                case 401, 403:
                    reasonTag = "key 或权限问题"
                    fixHint = "key 或权限问题：请在「多厂商与模型管理」重新核对 API Key 与模型权限。"
                case 402:
                    reasonTag = "账户余额不足"
                    fixHint = "API Key 认证已通过，但该服务商账户余额不足（HTTP 402）。请前往服务商控制台充值，或在「多厂商与模型管理」切换默认厂商。"
                case 404:
                    reasonTag = "模型不存在或路径不匹配"
                    fixHint = "端点返回 404，请检查模型 ID 拼写或 Base URL 是否缺少 /v1。"
                case 429:
                    reasonTag = "触发限流"
                    fixHint = "上游返回 429 频率或并发限流，稍后重试即可。"
                default:
                    reasonTag = "上游请求失败"
                    fixHint = "请检查模型 ID 与中继兼容协议（未重试，防止配额浪费）。"
                }
                appendResult(SelfCheckItemResult(
                    id: "model_\(target.id)",
                    category: "aiModels",
                    title: "模型：\(target.modelId)",
                    status: failSeverity,
                    evidence: "\(safeHost) · HTTP \(http.statusCode) · \(reasonTag) · \(cleanSnippet)",
                    fixHint: fixHint,
                    durationMs: elapsedMs(since: start)
                ))
                return
            }

            var ttftMs: Int?
            var parsedChunks = 0
            var nonEmptyContentChars = 0
            var sawReasoningContent = false
            var sawRawThinkingBlock = false
            var lastFinishReason: String?
            var reasoningOnlyChunks = 0
            var emptyDeltaChunks = 0
            var usageChunks = 0
            var streamErrorMessage: String?
            let isSSE = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/event-stream")

            if isSSE {
                var lineCount = 0
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    lineCount += 1
                    guard trimmed.hasPrefix("data:") else {
                        if lineCount >= 48 { break }
                        continue
                    }
                    let payloadStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if payloadStr == "[DONE]" { break }
                    guard let parsed = Self.parseProbeChunk(payloadStr) else {
                        if lineCount >= 48 { break }
                        continue
                    }
                    parsedChunks += 1
                    if let errMsg = parsed.errorMessage {
                        streamErrorMessage = errMsg
                        break
                    }
                    if let fr = parsed.finishReason, !fr.isEmpty { lastFinishReason = fr }
                    if parsed.hasUsage { usageChunks += 1 }
                    if parsed.contentChars > 0 {
                        if ttftMs == nil { ttftMs = elapsedMs(since: start) }
                        nonEmptyContentChars += parsed.contentChars
                    } else if parsed.hasReasoningContent {
                        reasoningOnlyChunks += 1
                    } else if parsed.isEmptyDelta {
                        emptyDeltaChunks += 1
                    }
                    if parsed.hasReasoningContent { sawReasoningContent = true }
                    if parsed.hasRawThinkingBlock { sawRawThinkingBlock = true }
                    if parsedChunks >= 32 && nonEmptyContentChars > 0 { break }
                }
            } else {
                var bodyBytes = Data()
                for try await b in bytes {
                    bodyBytes.append(b)
                    if bodyBytes.count >= 16_384 { break }
                }
                ttftMs = elapsedMs(since: start)
                let bodyStr = String(decoding: bodyBytes, as: UTF8.self)
                if let parsed = Self.parseProbeChunk(bodyStr) {
                    parsedChunks = 1
                    streamErrorMessage = parsed.errorMessage
                    nonEmptyContentChars = parsed.contentChars
                    sawReasoningContent = parsed.hasReasoningContent
                    sawRawThinkingBlock = parsed.hasRawThinkingBlock
                    lastFinishReason = parsed.finishReason
                    if parsed.hasUsage { usageChunks = 1 }
                    if parsed.contentChars == 0 && parsed.hasReasoningContent { reasoningOnlyChunks = 1 }
                    else if parsed.isEmptyDelta { emptyDeltaChunks = 1 }
                }
            }

            let totalMs = elapsedMs(since: start)
            if let streamErrorMessage {
                let cleanErr = SelfCheckRedactor.redactText(String(streamErrorMessage.prefix(160)))
                appendResult(SelfCheckItemResult(
                    id: "model_\(target.id)",
                    category: "aiModels",
                    title: "模型：\(target.modelId)",
                    status: .fail,
                    evidence: "\(safeHost) · HTTP \(http.statusCode) 但流内返回错误：\(cleanErr)",
                    fixHint: "上游在 HTTP 200 响应内返回了错误对象，请检查模型权限、额度或网关配置。",
                    durationMs: totalMs
                ))
            } else if nonEmptyContentChars > 0 {
                let actualTTFT = ttftMs ?? totalMs
                let thinkingNote = sawRawThinkingBlock
                    ? "检出裸 thinking 块"
                    : (sawReasoningContent ? "含 reasoning_content（无裸 thinking 块）" : "未检出 thinking 块")
                let modelStatus: SelfCheckStatus
                let modelHint: String
                if actualTTFT > 15_000 {
                    modelStatus = failSeverity
                    modelHint = "网络或上游慢：首字延迟超过 15 秒预算，请检查网络或切换更快的上游端点。"
                } else if actualTTFT > 5_000 {
                    modelStatus = .warn
                    modelHint = "首字延迟超过 5 秒预算（\(actualTTFT) ms），上游响应偏慢。"
                } else if sawRawThinkingBlock {
                    modelStatus = .warn
                    modelHint = "模型响应体包含裸 thinking 内容块，请确认上游兼容层格式。"
                } else {
                    modelStatus = .pass
                    modelHint = ""
                }
                appendResult(SelfCheckItemResult(
                    id: "model_\(target.id)",
                    category: "aiModels",
                    title: "模型：\(target.modelId)",
                    status: modelStatus,
                    evidence: "\(safeHost) · HTTP \(http.statusCode) · 首字 \(actualTTFT) ms · 总耗时 \(totalMs) ms · 流式=\(isSSE ? "SSE" : "JSON") · 有效内容 \(nonEmptyContentChars) 字 · \(thinkingNote)",
                    fixHint: modelHint,
                    durationMs: totalMs
                ))
            } else {
                let shapeSummary = "finish_reason=\(lastFinishReason ?? "none") · 块=\(parsedChunks)(reasoning=\(reasoningOnlyChunks)/空delta=\(emptyDeltaChunks)/usage=\(usageChunks))"
                let emptyEvidence: String
                let emptyHint: String
                if sawReasoningContent {
                    emptyEvidence = "\(safeHost) · HTTP \(http.statusCode) · 仅返回 reasoning_content，未见正文（\(shapeSummary)）"
                    emptyHint = "模型仅输出了思考过程而未输出正文，请检查 thinking 参数配置与探测 max_tokens 预算。"
                } else if lastFinishReason == "length" {
                    emptyEvidence = "\(safeHost) · HTTP \(http.statusCode) · 输出被 length 截断且无正文（\(shapeSummary)）"
                    emptyHint = "模型输出在达到 max_tokens 上限前未产出正文，请检查 thinking 开关或放宽探测 token 预算。"
                } else {
                    emptyEvidence = "\(safeHost) · HTTP \(http.statusCode) · 上游返回空内容（\(shapeSummary)）"
                    emptyHint = "上游返回空内容：端点返回 HTTP 200 但缺少有效 choices[].delta.content / message.content，请检查中继是否为 OpenAI 兼容格式。"
                }
                appendResult(SelfCheckItemResult(
                    id: "model_\(target.id)",
                    category: "aiModels",
                    title: "模型：\(target.modelId)",
                    status: failSeverity,
                    evidence: emptyEvidence,
                    fixHint: emptyHint,
                    durationMs: totalMs
                ))
            }
        } catch {
            let isTimeout = (error as? URLError)?.code == .timedOut || elapsedMs(since: start) >= 15_000
            let reasonTag = isTimeout ? "网络或上游慢（15s 超时）" : "探测异常"
            appendResult(SelfCheckItemResult(
                id: "model_\(target.id)",
                category: "aiModels",
                title: "模型：\(target.modelId)",
                status: failSeverity,
                evidence: "\(safeHost) · \(reasonTag)：\(SelfCheckRedactor.redactText(error.localizedDescription))",
                fixHint: isTimeout
                    ? "网络或上游慢：15 秒内未收到响应，请检查网络连接或上游服务负载。"
                    : "检查模型服务端点是否可达、TLS 证书与 API Key 配置。",
                durationMs: elapsedMs(since: start)
            ))
        }
    }

    // MARK: - Markdown Report Export (Strictly Redacted)

    public func exportMarkdownReport(host: LocalAgentHost) -> String {
        let formatter = ISO8601DateFormatter()
        let stamp = formatter.string(from: lastRunAt ?? Date())
        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let buildNum = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
        let engineLabel = host.embeddedRuntimeLabel ?? "DSH (runtime)"

        var lines: [String] = [
            "# DS-Bot 应用内自检报告",
            "",
            "- **版本**：DS-Bot \(appVer) (build \(buildNum)) · \(engineLabel)",
            "- **模式**：\(lastRunMode.rawValue)",
            "- **时间**：\(stamp)",
            "- **汇总**：通过 \(passCount) · 警告 \(warnCount) · 失败 \(failCount)",
            "- **新增检查**：\(expandedCheckCount) 项",
            "",
        ]
        let sections: [(key: String, heading: String)] = [
            ("routine", "## 核心检查（S01–S09）"),
            ("ENV", "## 环境（E01–E05）"),
            ("CFG", "## 配置（C01–C06）"),
            ("FEAT", "## 功能（F01–F08）"),
            ("TOOL", "## 工具（T01–T05）"),
            ("HEALTH", "## 健康与更新（H01–H03）"),
            ("aiModels", "## 模型（M10）"),
        ]
        for sec in sections {
            let groupItems = items.filter { $0.category == sec.key }
            guard !groupItems.isEmpty else { continue }
            lines.append(sec.heading)
            lines.append("")
            for item in groupItems {
                let tag = item.status == .pass ? "PASS" : (item.status == .warn ? "WARN" : (item.status == .fail ? "FAIL" : "INFO"))
                let msSuffix = item.durationMs.map { " (\($0) ms)" } ?? ""
                lines.append("- **[\(tag)] \(item.title)**\(msSuffix)：\(SelfCheckRedactor.redactText(item.evidence))")
                if !item.fixHint.isEmpty {
                    lines.append("  - 修复建议：\(SelfCheckRedactor.redactText(item.fixHint))")
                }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Helpers

    func appendResult(_ item: SelfCheckItemResult) {
        items.append(item)
    }

    func elapsedMs(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1_000))
    }

    private struct ProbeChunkSummary {
        let contentChars: Int
        let hasReasoningContent: Bool
        let hasRawThinkingBlock: Bool
        let finishReason: String?
        let hasUsage: Bool
        let isEmptyDelta: Bool
        let errorMessage: String?
    }

    private static func parseProbeChunk(_ jsonString: String) -> ProbeChunkSummary? {
        guard let data = jsonString.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let hasUsage = obj["usage"] != nil && !(obj["usage"] is NSNull)
        if let err = obj["error"] {
            let msg: String
            if let dict = err as? [String: Any], let m = dict["message"] as? String {
                msg = m
            } else if let s = err as? String {
                msg = s
            } else {
                msg = "upstream error"
            }
            return ProbeChunkSummary(contentChars: 0, hasReasoningContent: false, hasRawThinkingBlock: false, finishReason: nil, hasUsage: hasUsage, isEmptyDelta: false, errorMessage: msg)
        }
        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first else {
            return ProbeChunkSummary(contentChars: 0, hasReasoningContent: false, hasRawThinkingBlock: false, finishReason: nil, hasUsage: hasUsage, isEmptyDelta: !hasUsage, errorMessage: nil)
        }
        let finishReason = first["finish_reason"] as? String
        let container = (first["delta"] as? [String: Any]) ?? (first["message"] as? [String: Any]) ?? first
        var contentChars = 0
        var sawRawThinking = false
        if let text = container["content"] as? String {
            contentChars += text.trimmingCharacters(in: .whitespacesAndNewlines).count
        } else if let text = container["text"] as? String {
            contentChars += text.trimmingCharacters(in: .whitespacesAndNewlines).count
        } else if let blocks = container["content"] as? [[String: Any]] {
            for b in blocks {
                let bType = (b["type"] as? String ?? "").lowercased()
                if bType == "thinking" || bType == "redacted_thinking" {
                    sawRawThinking = true
                } else if bType == "text", let t = b["text"] as? String {
                    contentChars += t.trimmingCharacters(in: .whitespacesAndNewlines).count
                }
            }
        }
        let hasReasoning = ((container["reasoning_content"] as? String)?.isEmpty == false)
            || ((container["reasoning"] as? String)?.isEmpty == false)
        let isEmptyDelta = (contentChars == 0 && !hasReasoning && !sawRawThinking)
        return ProbeChunkSummary(
            contentChars: contentChars,
            hasReasoningContent: hasReasoning,
            hasRawThinkingBlock: sawRawThinking,
            finishReason: finishReason,
            hasUsage: hasUsage,
            isEmptyDelta: isEmptyDelta,
            errorMessage: nil
        )
    }

    private static func probeLoopbackAuth(url: URL) async -> (statusCode: Int, cookieCount: Int, urlErrorCode: Int?) {
        final class NoRedirect: NSObject, URLSessionTaskDelegate {
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest,
                completionHandler: @escaping (URLRequest?) -> Void
            ) {
                completionHandler(nil)
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 6
        let delegate = NoRedirect()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return (0, 0, nil) }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let ks = k as? String, let vs = v as? String { headers[ks] = vs }
            }
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
            return (http.statusCode, cookies.count, nil)
        } catch {
            let rawCode = (error as? URLError)?.errorCode ?? (error as NSError).code
            let negCode = rawCode < 0 ? rawCode : -1
            return (negCode, 0, negCode)
        }
    }

    /// Builds a structured, redacted remediation prompt containing all FAIL and WARN items
    /// so the main AI Bot can immediately inspect runtime state and execute safe automated repairs.
    public func buildAIRepairPrompt(host: LocalAgentHost) -> String {
        let issues = items.filter { $0.status == .fail || $0.status == .warn }
        var lines: [String] = []
        lines.append("请根据以下 DS-Bot 应用内自检告警，自动排查根因并执行安全修复：")
        lines.append("")
        lines.append("- 版本：DS-Bot \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
        lines.append("- 汇总：失败 \(failCount) 项 · 警告 \(warnCount) 项 · 通过 \(passCount) 项")
        lines.append("")
        lines.append("## 告警明细")
        for item in issues {
            let tag = item.status == .fail ? "[FAIL]" : "[WARN]"
            let ev = SelfCheckRedactor.redactText(item.evidence)
            lines.append("- \(tag) \(item.title)：\(ev)")
            if !item.fixHint.isEmpty {
                lines.append("  - 建议：\(SelfCheckRedactor.redactText(item.fixHint))")
            }
        }
        lines.append("")
        lines.append("## 修复要求")
        lines.append("1. 先调用 `ios_runtime_inspect` 检查当前会话、技能、凭据与 Alpine 工具状态。")
        lines.append("2. 对可通过 `terminal_exec` / `terminal_job_start` / `python_exec` 修复的问题（如缺失工具包、DNS `/etc/resolv.conf`、环境探测等）直接执行修复并复测验证。")
        lines.append("3. 对需要用户手工配置的项目（如 API Key、系统权限、离线升级 IPA）给出清晰、分步骤的可执行指引。")
        return lines.joined(separator: "\n")
    }
}
