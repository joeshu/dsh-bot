import Foundation
import Combine

public enum LocalAgentState: Equatable {
    case idle
    case starting
    case ready
    case failed(String)
}

public struct PendingApproval: Identifiable, Equatable {
    public let id: String
    public let sessionId: String
    public let turnId: String
    public let tool: String
    public let summary: String
    public let isDSH: Bool
}

public struct DSHQuestionOption: Identifiable, Equatable {
    public let label: String
    public let description: String
    public var id: String { label }
}

public struct DSHQuestionItem: Identifiable, Equatable {
    public let id: String
    public let question: String
    public let detail: String
    public let header: String
    public let multiSelect: Bool
    public let options: [DSHQuestionOption]
}

public struct PendingDSHQuestion: Identifiable, Equatable {
    public let id: String
    public let sessionId: String
    public let turnId: String
    public let questions: [DSHQuestionItem]
}

public struct DSHAgentPresetOption: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let broken: String?

    public var isAvailable: Bool { broken == nil }
}

public struct DSHToolActivity: Identifiable, Equatable {
    public let id: String
    public let callId: String
    public let sessionId: String
    public let turnId: String
    public let toolName: String
    public var phase: String
    public var arguments: String
    public var result: String
    public var fileSummary: String? = nil
    public var timestamp: Date
    public var sequence: Int?
    public var callSequence: Int?
    public var durationMs: Int? = nil

    public var formattedDuration: String? {
        guard let ms = durationMs, ms >= 0 else { return nil }
        if ms < 1_000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1_000.0
        return String(format: "%.1fs", seconds)
    }

    public var displayLabel: String {
        switch toolName {
        case "web_search": return "联网搜索"
        case "web_fetch": return "网页抓取"
        case "terminal_exec": return "终端命令"
        case "terminal_session": return "终端会话"
        case "terminal_job_start": return "终端后台任务"
        case "python_exec", "run_code": return "Python 执行"
        case "python_job_start": return "Python 后台任务"
        case "python_pkg": return "Python 包管理"
        case "node_exec": return "Node.js 执行"
        case "node_job_start": return "Node.js 后台任务"
        case "js_eval": return "JS 沙盒"
        case "read", "workspace_read": return "读取文件"
        case "write", "workspace_write": return "写入文件"
        case "edit", "workspace_edit", "apply_patch", "patch": return "编辑文件"
        case "glob", "grep", "workspace_list", "workspace_search": return "搜索工作区"
        case "memory_save": return "保存记忆"
        case "memory_list": return "查询记忆"
        case "ios_runtime_inspect": return "运行时自检"
        case "device_status": return "设备状态"
        case "apk_install": return "安装离线包"
        case "remote_mcp_list", "remote_mcp_call": return "远程 MCP"
        case "subagent": return "子智能体"
        case "git_workspace": return "工作区 Git"
        case "browser_open": return "内置浏览器 · 打开网页"
        case "browser_snapshot": return "内置浏览器 · 读取页面"
        case "browser_click": return "内置浏览器 · 点击元素"
        case "browser_type": return "内置浏览器 · 填写表单"
        case "browser_select": return "内置浏览器 · 选择下拉项"
        case "browser_press_key": return "内置浏览器 · 发送按键"
        case "browser_scroll": return "内置浏览器 · 滚动页面"
        case "browser_screenshot": return "内置浏览器 · 页面截图与 OCR"
        case "browser_back": return "内置浏览器 · 返回上页"
        case "browser_wait": return "内置浏览器 · 等待加载"
        case "browser_eval": return "内置浏览器 · 提取数据"
        case "browser_handoff": return "内置浏览器 · 请求人工接管"
        default:
            if toolName.hasPrefix("redteam_") { return "红队工具" }
            return "插件/扩展工具"
        }
    }

    public var actionSummary: String? {
        Self.extractActionSummary(toolName: toolName, arguments: arguments, fileSummary: fileSummary)
    }

    public static func extractActionSummary(toolName: String, arguments: String, fileSummary: String? = nil) -> String? {
        if let fs = fileSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !fs.isEmpty {
            return compactSummary(fs)
        }
        let trimmedArgs = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedArgs.isEmpty else { return nil }
        guard let data = trimmedArgs.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return compactSummary(trimmedArgs)
        }
        func str(_ keys: [String]) -> String? {
            for k in keys {
                if let v = dict[k] as? String {
                    let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
            }
            return nil
        }
        switch toolName {
        case "terminal_exec", "terminal_job_start":
            if let cmd = str(["command", "cmd", "script"]) {
                return compactSummary(firstMeaningfulLine(cmd))
            }
        case "terminal_session":
            let act = str(["action"]) ?? "exec"
            if let cmd = str(["command", "input", "cmd"]) {
                return compactSummary("\(act): \(firstMeaningfulLine(cmd))")
            }
            return compactSummary(act)
        case "python_exec", "python_job_start", "run_code", "node_exec", "node_job_start", "js_eval":
            if let code = str(["code", "script", "expression"]) {
                return compactSummary(firstMeaningfulLine(code))
            }
        case "read", "write", "edit", "delete", "workspace_read", "workspace_write", "workspace_edit":
            if let p = str(["file_path", "path", "target_file"]) {
                return compactSummary(p)
            }
        case "grep", "glob", "workspace_search", "workspace_list":
            let pat = str(["pattern", "query", "glob"])
            let p = str(["path", "directory"])
            if let pat, let p { return compactSummary("\(pat) @ \(p)") }
            if let pat { return compactSummary(pat) }
            if let p { return compactSummary(p) }
        case "web_fetch", "browser_open":
            if let u = str(["url", "uri"]) { return compactSummary(u) }
        case "web_search", "memory_list":
            if let q = str(["query", "q", "keyword"]) { return compactSummary(q) }
        case "memory_save":
            if let t = str(["title", "content"]) { return compactSummary(t) }
        case "python_pkg":
            let act = str(["action"]) ?? "list"
            if let pkg = str(["packageName", "package"]) { return compactSummary("\(act) \(pkg)") }
            return compactSummary(act)
        case "apk_install":
            if let pkgs = dict["packages"] as? [String], !pkgs.isEmpty {
                return compactSummary(pkgs.joined(separator: ", "))
            }
            if let p = str(["package", "packages"]) { return compactSummary(p) }
        case "subagent":
            if let d = str(["description", "prompt", "task"]) { return compactSummary(d) }
        default:
            break
        }
        if let fallback = str(["command", "cmd", "file_path", "path", "url", "query", "pattern", "action", "title", "target", "host", "name"]) {
            return compactSummary(firstMeaningfulLine(fallback))
        }
        return nil
    }

    private static func firstMeaningfulLine(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let comment = lines.first(where: { $0.hasPrefix("#") || $0.hasPrefix("//") }) {
            let cleaned = comment.drop(while: { $0 == "#" || $0 == "/" || $0 == " " })
            if !cleaned.isEmpty { return String(cleaned) }
        }
        if let nonImport = lines.first(where: { !$0.hasPrefix("import ") && !$0.hasPrefix("from ") }) {
            return nonImport
        }
        return lines.first ?? text
    }

    private static func compactSummary(_ text: String, maxLength: Int = 72) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= maxLength { return singleLine }
        return String(singleLine.prefix(maxLength - 1)) + "…"
    }

    public var categoryIcon: String {
        switch toolName {
        case "terminal_exec", "terminal_session", "terminal_job_start": return "terminal.fill"
        case "python_exec", "python_job_start", "run_code": return "chevron.left.forwardslash.chevron.right"
        case "node_exec", "node_job_start", "js_eval": return "bolt.horizontal.fill"
        case "read", "workspace_read", "write", "workspace_write", "edit", "workspace_edit", "apply_patch", "patch", "delete": return "doc.text.fill"
        case "grep", "glob", "workspace_search", "workspace_list": return "magnifyingglass"
        case "web_fetch", "web_search": return "globe"
        case "memory_save", "memory_list": return "brain.head.profile"
        case "ios_runtime_inspect", "device_status": return "stethoscope"
        case "apk_install", "python_pkg": return "shippingbox.fill"
        case "subagent": return "person.2.fill"
        case "git_workspace": return "arrow.triangle.branch"
        default:
            if toolName.hasPrefix("browser_") { return "safari.fill" }
            if toolName.hasPrefix("redteam_") { return "shield.lefthalf.filled" }
            if toolName.hasPrefix("remote_mcp") { return "network" }
            return "wrench.and.screwdriver.fill"
        }
    }

    public var resultSummary: String? {
        guard phase == "completed" || phase == "failed" || phase == "cancelled" else { return nil }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let err = dict["error"] as? String, !err.isEmpty {
                return Self.compactSummary(err, maxLength: 56)
            }
            if let msg = dict["message"] as? String, !msg.isEmpty {
                return Self.compactSummary(msg, maxLength: 56)
            }
            if let status = dict["status"] as? Int {
                return "HTTP \(status)"
            }
            if let exitCode = dict["exitCode"] as? Int {
                return "exit \(exitCode)"
            }
            if let count = dict["count"] as? Int {
                return "共 \(count) 项"
            }
            if let total = dict["total"] as? Int {
                return "共 \(total) 条"
            }
            if let ok = dict["ok"] as? Bool {
                return ok ? "执行成功" : "执行失败"
            }
        }
        // Clean XML-wrapped file tool outputs such as `<path>/private/var/.../files/report.md</path>`
        if trimmed.hasPrefix("<path>"),
           let closeRange = trimmed.range(of: "</path>") {
            let rawPath = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 6)..<closeRange.lowerBound])
            let displayPath = Self.cleanSandboxPath(rawPath)
            switch toolName {
            case "write", "workspace_write": return "已写入 \(displayPath)"
            case "edit", "workspace_edit", "apply_patch", "patch": return "已更新 \(displayPath)"
            case "read", "workspace_read": return "已读取 \(displayPath)"
            default: return displayPath
            }
        }
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: true)
            .map { Self.cleanSandboxPath($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else { return nil }
        let preview = Self.compactSummary(first, maxLength: 52)
        if lines.count > 1 {
            return "\(preview)（共 \(lines.count) 行）"
        }
        return preview
    }

    private static func cleanSandboxPath(_ text: String) -> String {
        var out = text
        if let filesRange = out.range(of: "/Documents/dsh-home/files/") {
            out = "files/" + String(out[filesRange.upperBound...])
        } else if let homeRange = out.range(of: "/Documents/dsh-home/") {
            out = String(out[homeRange.upperBound...])
        }
        return out
    }

    public var phaseLabel: String {
        switch phase {
        case "started": return "运行中"
        case "completed": return "已完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "unknown": return "结果未知"
        default: return phase
        }
    }
}

public struct DSHToolActivityHistoryPage: Equatable {
    public let arguments: String
    public let argumentsNext: Int
    public let argumentsTotalBytes: Int
    public let result: String
    public let resultNext: Int
    public let resultTotalBytes: Int
    public let phase: String
}

public struct DSHApprovalAudit: Identifiable, Equatable {
    public let id: String
    public let sessionId: String
    public var toolName: String
    public var outcome: String
    public var timestamp: Date
    public var sequence: Int?

    public var outcomeLabel: String {
        switch outcome {
        case "allowed-once": return "已批准"
        case "rejected": return "已拒绝"
        case "cancelled": return "已取消"
        case "unavailable": return "审批不可用，已拒绝"
        default: return "结果未知"
        }
    }
}

public struct SessionLiveTelemetry: Equatable, Sendable {
    public var inputTokens: Int = 0
    public var cacheReadTokens: Int = 0
    public var outputTokens: Int = 0
    public var modelDurationMs: Int = 0
    public var ttftSumMs: Int = 0
    public var ttftSamples: Int = 0

    public var totalTokens: Int { inputTokens + cacheReadTokens + outputTokens }
    public var uncachedInputTokens: Int { inputTokens }
    public var cacheHitPercent: Int {
        let totalInput = inputTokens + cacheReadTokens
        guard totalInput > 0 else { return 0 }
        return min(100, Int((Double(cacheReadTokens) / Double(totalInput) * 100.0).rounded()))
    }
    public var averageTtftMs: Int? {
        guard ttftSamples > 0 else { return nil }
        return ttftSumMs / ttftSamples
    }
    public var tokensPerSecond: Double? {
        guard outputTokens > 0, modelDurationMs >= 200 else { return nil }
        return Double(outputTokens) / (Double(modelDurationMs) / 1000.0)
    }
}

public struct DSHPluginSource: Identifiable, Decodable, Equatable {
    public let id: String
    public let name: String
    public let url: String
    public let enabled: Bool
    public let builtIn: Bool
}

public struct DSHPluginCatalogItem: Identifiable, Decodable, Equatable {
    public let name: String
    public let title: String
    public let description: String
    public let version: String
    public let homepage: String
    public let repositoryURL: String
    public let category: String
    public let sourceId: String
    public let sourceName: String
    public let installable: Bool
    public let installSource: String

    public var id: String { "\(sourceId):\(name)" }
}

public struct RedteamPluginStatus: Equatable {
    public var installed: Bool = false
    public var pluginActive: Bool = false
    public var storeReady: Bool = false
    public var redteamModeActive: Bool = false
    public var toolCount: Int = 0
    public var tools: [String] = []
    public var skillCount: Int = 0
    public var rootPatchDisabled: Bool = true
    public var hostEnabled: Bool = false
    public var webWorkbenchSupported: Bool = false
    public var compatibilityWarning: String = ""
    public var mountError: String = ""
    public var mountDurationMs: Int = 0
    public var mountAttempted: Bool = false
    public var mainSessionBindingAllowed: Bool = false
    public var mainSessionBindingTools: [String] = []
    public var webReadAllowed: Bool = false
    public var webWriteAllowed: Bool = false
    public var webSensitiveAllowed: Bool = false

    public init() {}

    init(_ dict: [String: Any]) {
        installed = dict["installed"] as? Bool ?? false
        pluginActive = dict["pluginActive"] as? Bool ?? false
        storeReady = dict["storeReady"] as? Bool ?? false
        redteamModeActive = dict["redteamModeActive"] as? Bool ?? false
        toolCount = dict["toolCount"] as? Int ?? 0
        tools = dict["tools"] as? [String] ?? []
        skillCount = dict["skillCount"] as? Int ?? 0
        rootPatchDisabled = dict["rootPatchDisabled"] as? Bool ?? true
        hostEnabled = dict["hostEnabled"] as? Bool ?? false
        webWorkbenchSupported = dict["webWorkbenchSupported"] as? Bool ?? false
        compatibilityWarning = dict["compatibilityWarning"] as? String ?? ""
        mountError = dict["mountError"] as? String ?? ""
        mountDurationMs = dict["mountDurationMs"] as? Int ?? 0
        mountAttempted = dict["mountAttempted"] as? Bool ?? false
        mainSessionBindingAllowed = dict["mainSessionBindingAllowed"] as? Bool ?? false
        mainSessionBindingTools = dict["mainSessionBindingTools"] as? [String] ?? []
        let webPermissions = dict["webPermissions"] as? [String: Any] ?? [:]
        webReadAllowed = webPermissions["read"] as? Bool ?? false
        webWriteAllowed = webPermissions["write"] as? Bool ?? false
        webSensitiveAllowed = webPermissions["sensitive"] as? Bool ?? false
    }
}

public struct DSHBuiltinPluginItem: Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let version: String
    public let enabled: Bool
    public let userDisabled: Bool

    public init(name: String, version: String, enabled: Bool, userDisabled: Bool = false) {
        self.name = name
        self.version = version
        self.enabled = enabled
        self.userDisabled = userDisabled
    }

    init?(_ dict: [String: Any]) {
        guard let name = dict["name"] as? String, !name.isEmpty else { return nil }
        self.name = name
        self.version = dict["version"] as? String ?? ""
        self.enabled = dict["enabled"] as? Bool ?? false
        self.userDisabled = dict["userDisabled"] as? Bool ?? false
    }
}

public struct DSHPluginComponent: Identifiable, Decodable, Equatable {
    public let id: String
    public let name: String
    public let description: String
    public let active: Bool

    enum CodingKeys: String, CodingKey { case id, name, description, active }

    public init(id: String, name: String, description: String = "", active: Bool = false) {
        self.id = id
        self.name = name
        self.description = description
        self.active = active
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
    }
}

public struct DSHInstalledPlugin: Identifiable, Decodable, Equatable {
    public let name: String
    public let version: String
    public let enabled: Bool
    public let desiredEnabled: Bool
    public let compatibility: String
    public let description: String
    public let sourceLabel: String
    public let components: [DSHPluginComponent]
    public var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, version, enabled, desiredEnabled, compatibility, description, sourceLabel, components
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "0.0.0"
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        desiredEnabled = try c.decodeIfPresent(Bool.self, forKey: .desiredEnabled) ?? enabled
        compatibility = try c.decodeIfPresent(String.self, forKey: .compatibility) ?? "unverified"
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        sourceLabel = try c.decodeIfPresent(String.self, forKey: .sourceLabel) ?? "npm"
        components = try c.decodeIfPresent([DSHPluginComponent].self, forKey: .components) ?? []
    }

    var compatibilityLabel: String {
        switch compatibility {
        case "web-ui": return "Web UI 插件"
        case "host-only": return "仅 Host 功能"
        case "verified": return "已验证"
        default: return "待验证"
        }
    }
}

public struct ChatMessageItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let role: String // "user" | "assistant"
    public let content: String
    public let reasoning: String
    public let timestamp: Date
    public var sequence: Int?
    var historyPreview: Bool?
    var transcript: [ProviderMessage]?
    var providerProfile: String?
    var incomplete: Bool?

    public init(id: String = UUID().uuidString, sessionId: String, role: String, content: String, reasoning: String = "", timestamp: Date = Date(), sequence: Int? = nil) {
        self.id = id
        self.sessionId = sessionId
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.timestamp = timestamp
        self.sequence = sequence
    }
}

public struct BotProfile: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var roleLabel: String
    public var model: String
    public var systemPrompt: String
    public var isMain: Bool
    public var isPrivate: Bool
    public var isGroup: Bool
    public var section: String
    public var permissionMode: String // "ask" | "autoReview" | "readOnly"
    public var agentPreset: String // "standard" | "cordis" | "ptc-python" | "minimal" | "redteam"
    public var reasoningEffort: String // "low" | "medium" | "high"
    public var disabledTools: [String]
    public var redteamToolsEnabled: Bool
    public var redteamWriteEnabled: Bool
    public var redteamSensitiveDataEnabled: Bool
    public var providerProfileId: String?

    enum CodingKeys: String, CodingKey {
        case id, name, roleLabel, model, systemPrompt, isMain, isPrivate, isGroup, section, permissionMode, agentPreset, reasoningEffort, disabledTools
        case redteamToolsEnabled, redteamWriteEnabled, redteamSensitiveDataEnabled, providerProfileId
    }

    public init(id: String, name: String, roleLabel: String, model: String = "deepseek-flash", systemPrompt: String = "", isMain: Bool = false, isPrivate: Bool = false, isGroup: Bool = false, section: String = "默认团队", permissionMode: String = "ask", agentPreset: String = "standard", reasoningEffort: String = "medium", disabledTools: [String] = [], redteamToolsEnabled: Bool = false, redteamWriteEnabled: Bool = false, redteamSensitiveDataEnabled: Bool = false, providerProfileId: String? = nil) {
        self.id = id
        self.name = name
        self.roleLabel = roleLabel
        self.model = model
        self.systemPrompt = systemPrompt
        self.isMain = isMain
        self.isPrivate = isPrivate
        self.isGroup = isGroup
        self.section = section
        self.permissionMode = permissionMode
        self.agentPreset = agentPreset
        self.reasoningEffort = ["low", "medium", "high"].contains(reasoningEffort) ? reasoningEffort : "medium"
        self.disabledTools = disabledTools
        self.redteamToolsEnabled = !isPrivate && redteamToolsEnabled
        self.redteamWriteEnabled = !isPrivate && redteamToolsEnabled && redteamWriteEnabled
        self.redteamSensitiveDataEnabled = !isPrivate && redteamToolsEnabled && redteamSensitiveDataEnabled
        self.providerProfileId = providerProfileId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        roleLabel = try c.decode(String.self, forKey: .roleLabel)
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ModelProvider.defaultModel
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        isMain = try c.decodeIfPresent(Bool.self, forKey: .isMain) ?? false
        isPrivate = try c.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        isGroup = try c.decodeIfPresent(Bool.self, forKey: .isGroup) ?? false
        section = try c.decodeIfPresent(String.self, forKey: .section) ?? "默认团队"
        permissionMode = try c.decodeIfPresent(String.self, forKey: .permissionMode) ?? "ask"
        agentPreset = try c.decodeIfPresent(String.self, forKey: .agentPreset) ?? "standard"
        let storedEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort) ?? "medium"
        reasoningEffort = ["low", "medium", "high"].contains(storedEffort) ? storedEffort : "medium"
        disabledTools = try c.decodeIfPresent([String].self, forKey: .disabledTools) ?? []
        let storedRedteamToolsEnabled = try c.decodeIfPresent(Bool.self, forKey: .redteamToolsEnabled) ?? false
        let storedRedteamWriteEnabled = try c.decodeIfPresent(Bool.self, forKey: .redteamWriteEnabled) ?? false
        let storedRedteamSensitiveDataEnabled = try c.decodeIfPresent(Bool.self, forKey: .redteamSensitiveDataEnabled) ?? false
        redteamToolsEnabled = !isPrivate && storedRedteamToolsEnabled
        redteamWriteEnabled = !isPrivate && redteamToolsEnabled && storedRedteamWriteEnabled
        redteamSensitiveDataEnabled = !isPrivate && redteamToolsEnabled && storedRedteamSensitiveDataEnabled
        providerProfileId = try c.decodeIfPresent(String.self, forKey: .providerProfileId)
    }

    public var reasoningEffortLabel: String {
        switch reasoningEffort {
        case "low": return "低（快速）"
        case "high": return "高（深度）"
        default: return "中（均衡）"
        }
    }

    public var permissionModeLabel: String {
        switch permissionMode {
        case "autoReview": return "沙盒免打扰"
        case "readOnly": return "只读保护"
        default: return "标准审批"
        }
    }

    public var agentPresetLabel: String {
        switch agentPreset {
        case "cordis": return "创造模式"
        case "ptc-python": return "PTC 开发模式"
        case "minimal": return "轻量模式"
        case "redteam": return "红队演练"
        case "standard": return "标准模式"
        default: return agentPreset
        }
    }
}

public enum StreamTurnPhase: Equatable, Sendable {
    case connecting
    case thinking
    case preparingTool(String, Int)
    case toolRunning(String)
    case awaitingApproval(String)
    case generating
    case cancelling

    public var label: String {
        switch self {
        case .connecting: return "正在连接模型…"
        case .thinking: return "深度思考中…"
        case .preparingTool(let name, let chars):
            return chars > 0 ? "正在编写 \(name) 参数（\(chars) 字）…" : "正在准备调用 \(name)…"
        case .toolRunning(let name): return "正在执行 \(name)…"
        case .awaitingApproval(let tool): return "等待审批 \(tool)"
        case .generating: return "正在生成"
        case .cancelling: return "正在安全停止…"
        }
    }

    public var icon: String {
        switch self {
        case .connecting: return "antenna.radiowaves.left.and.right"
        case .thinking: return "brain"
        case .preparingTool: return "wand.and.stars"
        case .toolRunning: return "gearshape.2.fill"
        case .awaitingApproval: return "checkmark.shield"
        case .generating: return "sparkles"
        case .cancelling: return "stop.circle"
        }
    }
}

/// Isolated high-frequency observable for the active streaming turn so 60fps token
/// One chronological item inside an active streaming turn, preserving exact
/// interleaved order: thinking -> speech -> tool group -> thinking -> speech -> ...
public enum StreamingSegmentKind: Equatable {
    case thinking(text: String, isComplete: Bool, durationSeconds: Int?)
    case text(text: String, stableBlocks: [String], liveTail: String, isComplete: Bool)
    case toolGroup(callIds: [String])
}

public struct StreamingSegment: Identifiable, Equatable {
    public let id: String
    public var kind: StreamingSegmentKind

    public init(id: String, kind: StreamingSegmentKind) {
        self.id = id
        self.kind = kind
    }
}

/// flushes only re-render `StreamingTurnRow` and never invalidate the entire chat history.
@MainActor
public final class StreamingTurnState: ObservableObject {
    @Published public var sessionId: String?
    @Published public var turnId: String?
    @Published public var content: String = ""
    @Published public var stableBlocks: [String] = []
    @Published public var liveTail: String = ""
    @Published public var reasoning: String = ""
    @Published public var segments: [StreamingSegment] = []
    @Published public var phase: StreamTurnPhase = .connecting
    @Published public var firstTokenMs: Int?
    @Published public var charsPerSecond: Int = 0
    @Published public var elapsedSeconds: Int = 0
    @Published public var startedAt: Date?
    @Published public var recentSteerNote: String?
    @Published public var liveToolSummary: String?

    private var fenceChar: Character? = nil
    private var fenceLength: Int = 0
    private var tailBuffer = ""
    private var currentBlockLines: [String] = []
    private var pendingLineBuffer = ""

    // Incremental parser state for the active `.text` segment
    private var segFenceChar: Character? = nil
    private var segFenceLength: Int = 0
    private var segTailBuffer = ""
    private var segCurrentBlockLines: [String] = []
    private var segPendingLineBuffer = ""
    private var activeThinkingStartedAt: Date? = nil
    private var recordedToolCallIDs: Set<String> = []
    private var nextSegmentCounter: Int = 0

    public init() {}

    public func begin(sessionId: String, turnId: String? = nil, steerNote: String? = nil) {
        self.sessionId = sessionId
        self.turnId = turnId
        self.content = ""
        self.stableBlocks = []
        self.liveTail = ""
        self.reasoning = ""
        self.segments = []
        self.phase = .connecting
        self.firstTokenMs = nil
        self.charsPerSecond = 0
        self.elapsedSeconds = 0
        self.startedAt = Date()
        self.recentSteerNote = steerNote
        self.liveToolSummary = nil
        self.fenceChar = nil
        self.fenceLength = 0
        self.tailBuffer = ""
        self.currentBlockLines = []
        self.pendingLineBuffer = ""
        self.resetSegmentTextParser()
        self.activeThinkingStartedAt = nil
        self.nextSegmentCounter = 0
        self.recordedToolCallIDs.removeAll()
    }

    private func resetSegmentTextParser() {
        segFenceChar = nil
        segFenceLength = 0
        segTailBuffer = ""
        segCurrentBlockLines = []
        segPendingLineBuffer = ""
    }

    private func makeSegmentId(_ prefix: String) -> String {
        nextSegmentCounter += 1
        return "\(prefix)_\(nextSegmentCounter)"
    }

    public func sealLastSegmentIfNeeded() {
        guard let lastIndex = segments.indices.last else { return }
        switch segments[lastIndex].kind {
        case .thinking(let text, let isComplete, _):
            if !isComplete {
                let dur: Int? = activeThinkingStartedAt.map { max(1, Int(Date().timeIntervalSince($0).rounded())) }
                activeThinkingStartedAt = nil
                segments[lastIndex].kind = .thinking(text: text, isComplete: true, durationSeconds: dur)
            }
        case .text(let text, var blocks, let tail, let isComplete):
            if !isComplete {
                let remaining = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                if !remaining.isEmpty {
                    blocks.append(remaining)
                }
                segments[lastIndex].kind = .text(text: text, stableBlocks: blocks, liveTail: "", isComplete: true)
                resetSegmentTextParser()
            }
        case .toolGroup:
            break
        }
    }

    /// Appends reasoning delta in exact chronological order.
    public func appendReasoning(_ delta: String) {
        guard !delta.isEmpty else { return }
        reasoning += delta
        if let lastIndex = segments.indices.last,
           case .thinking(let existing, false, _) = segments[lastIndex].kind {
            segments[lastIndex].kind = .thinking(text: existing + delta, isComplete: false, durationSeconds: nil)
        } else {
            sealLastSegmentIfNeeded()
            activeThinkingStartedAt = Date()
            segments.append(StreamingSegment(
                id: makeSegmentId("think"),
                kind: .thinking(text: delta, isComplete: false, durationSeconds: nil)
            ))
        }
    }

    /// Records a tool call at its exact chronological position in the turn timeline,
    /// sealing any preceding thinking or speech segment first.
    public func recordToolCall(callId: String) {
        // A completion updates the existing card even if the next answer has begun.
        // It must not seal or split that answer a second time.
        guard !callId.isEmpty, recordedToolCallIDs.insert(callId).inserted else { return }
        if let lastIndex = segments.indices.last,
           case .toolGroup(var ids) = segments[lastIndex].kind {
            if !ids.contains(callId) {
                ids.append(callId)
                segments[lastIndex].kind = .toolGroup(callIds: ids)
            }
        } else {
            sealLastSegmentIfNeeded()
            segments.append(StreamingSegment(
                id: makeSegmentId("tools"),
                kind: .toolGroup(callIds: [callId])
            ))
        }
    }

    private static func parseFenceMarker(_ trimmed: String) -> (Character, Int, Bool)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
        return (first, count, rest.isEmpty)
    }

    private static func isHeadingOrRule(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ") || trimmed.hasPrefix("#### ") {
            return true
        }
        if trimmed == "---" || trimmed == "***" || trimmed == "___" {
            return true
        }
        return false
    }

    private static func appendMarkdownDelta(
        _ delta: String,
        stableBlocks: inout [String],
        liveTail: inout String,
        fenceChar: inout Character?,
        fenceLength: inout Int,
        tailBuffer: inout String,
        currentBlockLines: inout [String],
        pendingLineBuffer: inout String
    ) {
        pendingLineBuffer += delta

        guard delta.contains("\n") else {
            if currentBlockLines.isEmpty {
                liveTail = pendingLineBuffer
            } else {
                liveTail = tailBuffer + "\n" + pendingLineBuffer
            }
            return
        }

        var parts = pendingLineBuffer.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        pendingLineBuffer = parts.popLast() ?? ""
        var sealedAny = false

        func flushCurrentBlock() {
            let candidate = currentBlockLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                stableBlocks.append(candidate)
                sealedAny = true
            }
            currentBlockLines.removeAll(keepingCapacity: true)
        }

        for line in parts {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let (ch, count, isClosingOnly) = Self.parseFenceMarker(trimmed) {
                if let activeChar = fenceChar {
                    if ch == activeChar && count >= fenceLength && isClosingOnly {
                        fenceChar = nil
                        fenceLength = 0
                        currentBlockLines.append(line)
                        flushCurrentBlock()
                        continue
                    }
                } else {
                    if !currentBlockLines.isEmpty {
                        flushCurrentBlock()
                    }
                    fenceChar = ch
                    fenceLength = count
                }
                currentBlockLines.append(line)
            } else if fenceChar == nil && trimmed.isEmpty {
                flushCurrentBlock()
            } else if fenceChar == nil && Self.isHeadingOrRule(trimmed) {
                if !currentBlockLines.isEmpty {
                    flushCurrentBlock()
                }
                currentBlockLines.append(line)
                flushCurrentBlock()
            } else {
                currentBlockLines.append(line)
                // Outside fenced code blocks and pipe tables, seal after 6 completed lines
                // so long lists/sections render as full Markdown while streaming.
                let isTableLine = trimmed.hasPrefix("|") || trimmed.contains(" | ")
                if fenceChar == nil && !isTableLine && currentBlockLines.count >= 6 {
                    flushCurrentBlock()
                }
            }
        }

        if sealedAny || !parts.isEmpty {
            tailBuffer = currentBlockLines.joined(separator: "\n")
        }
        if tailBuffer.isEmpty {
            liveTail = pendingLineBuffer
        } else if pendingLineBuffer.isEmpty {
            liveTail = tailBuffer
        } else {
            liveTail = tailBuffer + "\n" + pendingLineBuffer
        }
    }

    /// Incrementally appends streaming content in O(delta) time, sealing completed paragraphs,
    /// headings, horizontal rules, and long non-table/non-fence blocks into `stableBlocks`
    /// and updating the active chronological `.text` segment.
    public func appendContent(_ delta: String) {
        guard !delta.isEmpty else { return }
        content += delta
        Self.appendMarkdownDelta(
            delta,
            stableBlocks: &stableBlocks,
            liveTail: &liveTail,
            fenceChar: &fenceChar,
            fenceLength: &fenceLength,
            tailBuffer: &tailBuffer,
            currentBlockLines: &currentBlockLines,
            pendingLineBuffer: &pendingLineBuffer
        )

        if let lastIndex = segments.indices.last,
           case .text(let existing, var segBlocks, var segTail, false) = segments[lastIndex].kind {
            Self.appendMarkdownDelta(
                delta,
                stableBlocks: &segBlocks,
                liveTail: &segTail,
                fenceChar: &segFenceChar,
                fenceLength: &segFenceLength,
                tailBuffer: &segTailBuffer,
                currentBlockLines: &segCurrentBlockLines,
                pendingLineBuffer: &segPendingLineBuffer
            )
            segments[lastIndex].kind = .text(
                text: existing + delta,
                stableBlocks: segBlocks,
                liveTail: segTail,
                isComplete: false
            )
        } else {
            // Trim phantom leading newlines injected between steps so a fresh speech bubble starts cleanly.
            let trimmedLeading = String(delta.drop(while: { $0 == "\n" || $0 == "\r" }))
            guard !trimmedLeading.isEmpty else { return }
            sealLastSegmentIfNeeded()
            resetSegmentTextParser()
            var segBlocks: [String] = []
            var segTail = ""
            Self.appendMarkdownDelta(
                trimmedLeading,
                stableBlocks: &segBlocks,
                liveTail: &segTail,
                fenceChar: &segFenceChar,
                fenceLength: &segFenceLength,
                tailBuffer: &segTailBuffer,
                currentBlockLines: &segCurrentBlockLines,
                pendingLineBuffer: &segPendingLineBuffer
            )
            segments.append(StreamingSegment(
                id: makeSegmentId("text"),
                kind: .text(text: trimmedLeading, stableBlocks: segBlocks, liveTail: segTail, isComplete: false)
            ))
        }
    }

    public func reset() {
        sessionId = nil
        turnId = nil
        content = ""
        stableBlocks = []
        liveTail = ""
        reasoning = ""
        segments = []
        recordedToolCallIDs.removeAll()
        phase = .connecting
        firstTokenMs = nil
        charsPerSecond = 0
        elapsedSeconds = 0
        startedAt = nil
        recentSteerNote = nil
        liveToolSummary = nil
        fenceChar = nil
        fenceLength = 0
        tailBuffer = ""
        currentBlockLines = []
        pendingLineBuffer = ""
        resetSegmentTextParser()
        activeThinkingStartedAt = nil
        nextSegmentCounter = 0
    }
}

struct StreamingDraftRecord: Codable, Sendable {
    let sessionId: String
    let content: String
    let reasoning: String
    let updatedAt: Date
}

public struct RuntimePluginTool: Identifiable, Codable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let description: String
}

public struct WebSessionSummary: Identifiable, Equatable, Sendable {
    public let sessionId: String
    public let lastActivityAt: Date
    public let lastMessagePreview: String
    public let eventCount: Int
    public var id: String { sessionId }

    public init(sessionId: String, lastActivityAt: Date, lastMessagePreview: String, eventCount: Int) {
        self.sessionId = sessionId
        self.lastActivityAt = lastActivityAt
        self.lastMessagePreview = lastMessagePreview
        self.eventCount = eventCount
    }
}

