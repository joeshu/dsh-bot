// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Models/ImageGen.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot (Plugin Route — dsh-image-gen@0.11.4):
// - Converted from iOS 17 `@Observable` to iOS 16.4-compatible `ObservableObject` / `@Published`.
// - Calls the embedded `dsh-image-gen` (Apache 2.0, v0.11.4) plugin HTTP routes via local DSH Web origin:
//   `/plugins/dsh-image-gen/test`, `subscription-status`, `subscription-login`, `studio` (120s timeout),
//   authenticated via `LocalAgentHost.shared.rpc()?.request("web.ui.info")` loopback cookie exchange.
// - ComfyUI workflow execution and subscription loopback OAuth (ChatGPT 1455, Grok 56121, Google 51121)
//   are handled entirely by the `dsh-image-gen` plugin — no duplicate Swift ComfyUI/OAuth reimplementation.

import Foundation
import Combine

/// Supported image-generation providers served by the `dsh-image-gen` plugin
/// (ported from Fish Pocket's `ImageGenProvider`).
public enum ImageGenProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case google
    case openai
    case openaiCompat = "openai-compat"
    case seedream
    case dashscope
    case xai
    case zhipu
    case comfyui
    case chatgptSub = "chatgpt-sub"
    case grokSub = "grok-sub"
    case googleSub = "google-sub"

    public var id: String { rawValue }

    public enum Kind: String, Sendable {
        case cloud
        case comfyui
        case subscription
    }

    public var kind: Kind {
        switch self {
        case .comfyui: return .comfyui
        case .chatgptSub, .grokSub, .googleSub: return .subscription
        default: return .cloud
        }
    }

    public var title: String {
        switch self {
        case .google: return "Google Gemini"
        case .openai: return "OpenAI"
        case .openaiCompat: return "OpenAI 兼容（中转站）"
        case .seedream: return "即梦 Seedream"
        case .dashscope: return "通义 DashScope"
        case .xai: return "Grok Imagine"
        case .zhipu: return "智谱 GLM"
        case .comfyui: return "本地 ComfyUI"
        case .chatgptSub: return "ChatGPT 订阅"
        case .grokSub: return "Grok 订阅"
        case .googleSub: return "Google 订阅"
        }
    }

    public static let keyed: [ImageGenProvider] = [.google, .openai, .openaiCompat, .seedream, .dashscope, .xai, .zhipu]
    public static let subscriptions: [ImageGenProvider] = [.chatgptSub, .grokSub, .googleSub]

    /// Fixed loopback callback ports documented by `dsh-image-gen` v0.11.4 & Fish Pocket AGENTS.md.
    public var subscriptionLoopbackPort: Int? {
        switch self {
        case .chatgptSub: return 1455
        case .grokSub: return 56121
        case .googleSub: return 51121
        default: return nil
        }
    }

    /// Keychain account reference for API key storage (`CLOUD_CREDENTIAL_REFS` in `dsh-image-gen`).
    public var credentialAccount: String? {
        switch self {
        case .google: return "imagegen:GEMINI_API_KEY"
        case .openai: return "imagegen:OPENAI_API_KEY"
        case .openaiCompat: return "imagegen:OPENAI_COMPAT_API_KEY"
        case .seedream: return "imagegen:ARK_API_KEY"
        case .dashscope: return "imagegen:DASHSCOPE_API_KEY"
        case .xai: return "imagegen:XAI_API_KEY"
        case .zhipu: return "imagegen:ZHIPUAI_API_KEY"
        default: return nil
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .google: return "https://generativelanguage.googleapis.com/v1beta"
        case .openai: return "https://api.openai.com/v1"
        case .openaiCompat: return ""
        case .seedream: return "https://ark.cn-beijing.volces.com/api/v3"
        case .dashscope: return "https://dashscope.aliyuncs.com/api/v1"
        case .xai: return "https://api.x.ai/v1"
        case .zhipu: return "https://open.bigmodel.cn/api/paas/v4"
        case .comfyui: return "http://127.0.0.1:8188"
        case .chatgptSub: return "https://chatgpt.com"
        case .grokSub: return "https://grok.com"
        case .googleSub: return "https://gemini.google.com"
        }
    }

    public var defaultModel: String {
        switch self {
        case .google: return "gemini-3.1-flash-image-preview"
        case .openai: return "gpt-image-1"
        case .openaiCompat: return ""
        case .seedream: return "doubao-seedream-3-0-t2i-250415"
        case .dashscope: return "wanx2.1-t2i-turbo"
        case .xai: return "grok-2-image"
        case .zhipu: return "cogview-4"
        case .comfyui: return "default-workflow"
        case .chatgptSub: return "gpt-image-2.6-flare"
        case .grokSub: return "grok-imagine-image-2.0"
        case .googleSub: return "gemini-3.1-flash-image"
        }
    }

    public var consoleURL: URL? {
        switch self {
        case .google: return URL(string: "https://aistudio.google.com/apikey")
        case .openai: return URL(string: "https://platform.openai.com/api-keys")
        case .seedream: return URL(string: "https://console.volcengine.com/ark/region:ark+cn-beijing/apiKey")
        case .dashscope: return URL(string: "https://bailian.console.aliyun.com/")
        case .xai: return URL(string: "https://console.x.ai/team/default/api-keys")
        case .zhipu: return URL(string: "https://bigmodel.cn/usercenter/proj-mgmt/apikeys")
        default: return nil
        }
    }

    /// Settings field names matching `dsh-image-gen`'s `image-gen` settings namespace.
    public var modelField: String? {
        switch self {
        case .google: return "googleModel"
        case .openai: return "openaiModel"
        case .openaiCompat: return "openaiCompatModel"
        case .seedream: return "seedreamModel"
        case .dashscope: return "dashscopeModel"
        case .xai: return "xaiModel"
        case .zhipu: return "zhipuModel"
        default: return nil
        }
    }

    public var urlField: String? {
        switch self {
        case .google: return "googleEndpoint"
        case .openai: return "openaiBaseURL"
        case .openaiCompat: return "openaiCompatBaseURL"
        case .seedream: return "seedreamBaseURL"
        case .dashscope: return "dashscopeEndpoint"
        case .xai: return "xaiBaseURL"
        case .zhipu: return "zhipuBaseURL"
        case .comfyui: return "comfyuiBaseURL"
        default: return nil
        }
    }
}

/// One ComfyUI workflow: an API Format JSON with `{{prompt}}` (or legacy `%prompt%`) in some node's inputs
/// (ported from `fish-pocket/app/ImageGen.swift:256-292`).
public struct ImageGenWorkflow: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var json: String
    public var presetPrompt: String

    public init(id: UUID = UUID(), name: String, json: String, presetPrompt: String = "") {
        self.id = id
        self.name = name
        self.json = json
        self.presetPrompt = presetPrompt
    }

    public static let maxBytes = 5 * 1024 * 1024

    /// Pre-save check matching `dsh-image-gen`'s `validateComfyUIWorkflowJson`:
    /// at most 5 MB, non-empty JSON object, and `{{prompt}}` (or `%prompt%`) in some node's inputs.
    public static func problem(_ json: String) -> String? {
        if json.utf8.count > maxBytes {
            return "工作流文件不能超过 5 MB。"
        }
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !object.isEmpty else {
            return "工作流不是有效的 ComfyUI API Format JSON。"
        }
        func mentionsPrompt(_ value: Any) -> Bool {
            if let text = value as? String {
                return text.contains("{{prompt}}") || text.contains("%prompt%")
            }
            if let list = value as? [Any] { return list.contains(where: mentionsPrompt) }
            if let map = value as? [String: Any] { return map.values.contains(where: mentionsPrompt) }
            return false
        }
        let prompted = object.values.contains { node in
            ((node as? [String: Any])?["inputs"]).map(mentionsPrompt) ?? false
        }
        return prompted ? nil : "工作流的文本输入里没有 {{prompt}}，请在提示词输入里写上它再导出。"
    }
}

/// A subscription account's state as reported by `/plugins/dsh-image-gen/subscription-status`
/// (ported from `fish-pocket/app/ImageGen.swift:295-299`).
public struct ImageGenAccount: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case signedIn
        case signedOut
        case unknown
    }

    public var state: State
    public var email: String?

    public init(state: State = .unknown, email: String? = nil) {
        self.state = state
        self.email = email
    }
}

/// Result of `/plugins/dsh-image-gen/test` (test connection or fetch models)
/// (ported from `fish-pocket/app/ImageGen.swift:302-306`).
public enum ImageGenProbe: Equatable, Sendable {
    case ok
    case models([String])
    case failed(String)
}

public struct ImageGenProviderConfig: Codable, Equatable, Sendable {
    public var baseURL: String
    public var model: String

    public init(baseURL: String, model: String) {
        self.baseURL = baseURL
        self.model = model
    }
}

public enum ImageGenPluginError: LocalizedError {
    case runtimeNotReady
    case webWorkbenchUnavailable
    case routeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeNotReady:
            return "DSH 运行时尚未就绪，请稍候重试。"
        case .webWorkbenchUnavailable:
            return "DSH 本地 Web 服务未启动，无法访问 dsh-image-gen 插件路由。"
        case .routeFailed(let message):
            return message
        }
    }
}

/// App-side bridge to the embedded `dsh-image-gen@0.11.4` plugin
/// (ported from Fish Pocket's `ImageGenModel` in `fish-pocket/app/ImageGen.swift:309-435`).
@MainActor
public final class ImageGenStore: ObservableObject {
    public static let shared = ImageGenStore()
    public static let namespace = "image-gen"
    public static let routesPrefix = "plugins/dsh-image-gen"

    @Published public var defaultProvider: ImageGenProvider {
        didSet { persistLocalMirror() }
    }
    @Published public var configs: [ImageGenProvider: ImageGenProviderConfig] {
        didSet { persistLocalMirror() }
    }
    @Published public var googleNative: Bool {
        didSet { persistLocalMirror() }
    }
    @Published public var comfyuiWorkflows: [ImageGenWorkflow] {
        didSet { persistLocalMirror() }
    }
    @Published public var comfyuiActiveWorkflow: String {
        didSet { persistLocalMirror() }
    }
    @Published public var comfyuiTimeoutSeconds: Int {
        didSet { persistLocalMirror() }
    }
    @Published public var hasStoredKey: [ImageGenProvider: Bool] = [:]
    @Published public var accounts: [ImageGenProvider: ImageGenAccount] = [:]
    @Published public var pendingSignIns: [ImageGenProvider: Date] = [:]
    @Published public var studioModels: [ImageGenProvider: String] = [:]

    private let defaults: UserDefaults
    private let keychain: KeychainBridge
    private let configKey = "dsbot.imagegen.plugin.mirror.v1"

    private var cachedOrigin: URL?
    private var cachedCookieHeader: String?
    private var cachedRuntimeGeneration: UUID?

    private struct StoredMirror: Codable {
        var defaultProvider: ImageGenProvider
        var configs: [String: ImageGenProviderConfig]
        var googleNative: Bool?
        var comfyuiWorkflows: [ImageGenWorkflow]?
        var comfyuiActiveWorkflow: String?
        var comfyuiTimeoutSeconds: Int?
    }

    public init(defaults: UserDefaults = .standard, keychain: KeychainBridge = KeychainBridge()) {
        self.defaults = defaults
        self.keychain = keychain

        var initialConfigs: [ImageGenProvider: ImageGenProviderConfig] = [:]
        for p in ImageGenProvider.allCases {
            initialConfigs[p] = ImageGenProviderConfig(baseURL: p.defaultBaseURL, model: p.defaultModel)
        }
        var initialDefault: ImageGenProvider = .openai
        var initialGoogleNative = true
        var initialWorkflows: [ImageGenWorkflow] = []
        var initialActive = ""
        var initialTimeout = 300

        if let data = defaults.data(forKey: configKey),
           let env = try? JSONDecoder().decode(StoredMirror.self, from: data) {
            initialDefault = env.defaultProvider
            for (raw, cfg) in env.configs {
                if let p = ImageGenProvider(rawValue: raw) {
                    initialConfigs[p] = cfg
                }
            }
            if let gn = env.googleNative { initialGoogleNative = gn }
            if let wfs = env.comfyuiWorkflows { initialWorkflows = wfs }
            if let act = env.comfyuiActiveWorkflow { initialActive = act }
            if let sec = env.comfyuiTimeoutSeconds { initialTimeout = min(3600, max(1, sec)) }
        }

        self.defaultProvider = initialDefault
        self.configs = initialConfigs
        self.googleNative = initialGoogleNative
        self.comfyuiWorkflows = initialWorkflows
        self.comfyuiActiveWorkflow = initialActive.isEmpty ? (initialWorkflows.first?.name ?? "") : initialActive
        self.comfyuiTimeoutSeconds = initialTimeout

        for sub in ImageGenProvider.subscriptions {
            self.accounts[sub] = ImageGenAccount(state: .unknown)
        }
    }

    public func config(for provider: ImageGenProvider) -> ImageGenProviderConfig {
        configs[provider] ?? ImageGenProviderConfig(baseURL: provider.defaultBaseURL, model: provider.defaultModel)
    }

    public func updateConfig(for provider: ImageGenProvider, baseURL: String, model: String) {
        configs[provider] = ImageGenProviderConfig(
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public var activeComfyUIWorkflow: ImageGenWorkflow? {
        comfyuiWorkflows.first(where: { $0.name == comfyuiActiveWorkflow }) ?? comfyuiWorkflows.first
    }

    public func saveComfyUISettings(
        baseURL: String,
        workflows: [ImageGenWorkflow],
        activeName: String,
        timeoutSeconds: Int
    ) -> String? {
        let cleaned = workflows.map {
            ImageGenWorkflow(
                id: $0.id,
                name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
                json: $0.json,
                presetPrompt: $0.presetPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        if cleaned.contains(where: { $0.name.isEmpty }) { return "工作流名称不能为空。" }
        if Set(cleaned.map(\.name)).count != cleaned.count { return "工作流名称不能重复。" }
        if let problem = cleaned.lazy.compactMap({ ImageGenWorkflow.problem($0.json) }).first { return problem }
        guard (1...3600).contains(timeoutSeconds) else { return "超时要在 1 到 3600 秒之间。" }

        let resolvedActive = cleaned.first(where: { $0.name == activeName })?.name ?? cleaned.first?.name ?? ""
        updateConfig(for: .comfyui, baseURL: baseURL, model: resolvedActive.isEmpty ? "default-workflow" : resolvedActive)
        comfyuiWorkflows = cleaned
        comfyuiActiveWorkflow = resolvedActive
        comfyuiTimeoutSeconds = timeoutSeconds
        return nil
    }

    // MARK: - Keychain API Keys

    public func refreshKeyStates() async {
        for provider in ImageGenProvider.keyed {
            guard let account = provider.credentialAccount else { continue }
            if let res = try? await keychain.getSecret(account: account, requireBiometrics: false),
               let value = res["value"] as? String, !value.isEmpty {
                hasStoredKey[provider] = true
            } else {
                hasStoredKey[provider] = false
            }
        }
    }

    public func saveAPIKey(_ key: String, for provider: ImageGenProvider) throws {
        guard let account = provider.credentialAccount else { return }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _ = try keychain.deleteSecret(account: account)
            hasStoredKey[provider] = false
        } else {
            _ = try keychain.setSecret(account: account, value: trimmed)
            hasStoredKey[provider] = true
        }
        let ref = account.hasPrefix("imagegen:") ? String(account.dropFirst("imagegen:".count)) : account
        Task { await syncConfigToKernel(updatedCredentialRef: ref) }
    }

    public func syncConfigToKernel(updatedCredentialRef: String? = nil) async {
        guard let rpc = LocalAgentHost.shared.rpc() else { return }
        var models: [String: String] = [:]
        var baseURLs: [String: String] = [:]
        for (prov, cfg) in configs {
            if !cfg.model.isEmpty { models[prov.rawValue] = cfg.model }
            if !cfg.baseURL.isEmpty { baseURLs[prov.rawValue] = cfg.baseURL }
        }
        var params: [String: Any] = [
            "defaultProvider": defaultProvider.rawValue,
            "models": models,
            "baseURLs": baseURLs,
        ]
        if let updatedCredentialRef, !updatedCredentialRef.isEmpty {
            params["updatedCredentialRef"] = updatedCredentialRef
        }
        _ = try? await rpc.request("imagegen.syncConfig", params: params, timeoutSeconds: 5)
    }

    // MARK: - Plugin HTTP Routes (`/plugins/dsh-image-gen/<path>`)

    /// Resolves local DSH Web origin & session cookie via the shared `LocalAgentHost` broker
    /// so ImageGen shares the coalesced session cache and early-boot `A:0` retry logic.
    private func resolvePluginSession() async throws -> (origin: URL, cookieHeader: String?, authenticated: Bool) {
        let host = LocalAgentHost.shared
        guard host.rpc() != nil else {
            throw ImageGenPluginError.runtimeNotReady
        }
        let session = try await host.resolveLoopbackWebSession()
        cachedOrigin = session.origin
        cachedCookieHeader = session.cookieHeader
        cachedRuntimeGeneration = session.runtimeGeneration
        return (session.origin, session.cookieHeader, session.authenticated)
    }

    /// Calls `client.origin + "/plugins/dsh-image-gen/<path>"` with 120s timeout
    /// (ported from `fish-pocket/app/ImageGen.swift:328-339`).
    public func route(
        _ path: String,
        method: String = "POST",
        body: [String: Any]? = nil
    ) async throws -> ([String: Any], Int) {
        let (origin, cookieHeader, authenticated) = try await resolvePluginSession()
        // F5: token 未签发（A:0）时不发裸 POST——服务端必回 401。
        guard authenticated else {
            throw ImageGenPluginError.routeFailed("本机 dsh-image-gen 插件认证未就绪（token 未签发），请稍后重试或重启 DSH 引擎。")
        }
        let url = origin.appendingPathComponent("\(Self.routesPrefix)/\(path)")
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            cachedOrigin = nil
            cachedCookieHeader = nil
        }
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (json, status)
    }

    /// 测试连接 (`POST /plugins/dsh-image-gen/test`).
    public func test(_ provider: ImageGenProvider, channel: String? = nil) async -> ImageGenProbe {
        var body: [String: Any] = ["provider": provider.rawValue]
        if let channel { body["channel"] = channel }
        do {
            let (value, status) = try await route("test", body: body)
            guard (200..<300).contains(status) else { return .failed("HTTP \(status)") }
            return (value["ok"] as? Bool) == true ? .ok : .failed(Self.reason(value))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// 拉取模型 (`POST /plugins/dsh-image-gen/test` with `action: "models"`).
    public func models(_ provider: ImageGenProvider, channel: String? = nil) async -> ImageGenProbe {
        var body: [String: Any] = ["provider": provider.rawValue, "action": "models"]
        if let channel { body["channel"] = channel }
        do {
            let (value, status) = try await route("test", body: body)
            guard (200..<300).contains(status) else { return .failed("HTTP \(status)") }
            guard (value["ok"] as? Bool) == true else { return .failed(Self.reason(value)) }
            let list = (value["models"] as? [String]) ?? []
            return .models(list)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func reason(_ value: [String: Any]) -> String {
        switch value["reason"] as? String {
        case "missing-key": return "还没有填写 API Key"
        case "unauthorized": return "Key 无效或没有权限"
        default:
            let message = value["message"] as? String ?? ""
            if message == "Base URL is not configured" {
                return "没有读到已保存的接口地址，请保存后再试。"
            }
            return message.isEmpty ? "连接失败" : "连接失败：\(message)"
        }
    }

    /// Queries `/plugins/dsh-image-gen/subscription-status` for all subscription accounts.
    public func refreshAccounts() async {
        guard let (value, status) = try? await route("subscription-status"),
              (200..<300).contains(status),
              let statuses = value["statuses"] as? [String: Any] else { return }
        var next: [ImageGenProvider: ImageGenAccount] = [:]
        for provider in ImageGenProvider.subscriptions {
            let row = statuses[provider.rawValue] as? [String: Any]
            switch row?["state"] as? String {
            case "logged-in":
                next[provider] = ImageGenAccount(state: .signedIn, email: row?["email"] as? String)
            case "logged-out":
                next[provider] = ImageGenAccount(state: .signedOut)
            default:
                next[provider] = ImageGenAccount(state: .unknown)
            }
        }
        accounts = next
        for (provider, started) in pendingSignIns where next[provider]?.state == .signedIn || Date().timeIntervalSince(started) > 630 {
            pendingSignIns[provider] = nil
        }
    }

    /// Starts subscription OAuth sign-in via `/plugins/dsh-image-gen/subscription-login`.
    /// The plugin opens its fixed loopback listener (ChatGPT 1455 / Grok 56121 / Google 51121) and returns the authorize URL.
    public func signIn(_ provider: ImageGenProvider) async throws -> URL {
        let (value, status) = try await route("subscription-login", body: ["provider": provider.rawValue])
        guard (200..<300).contains(status),
              (value["ok"] as? Bool) == true,
              let urlStr = value["url"] as? String,
              let url = URL(string: urlStr) else {
            let errObj = value["error"] as? [String: Any]
            let message = (value["error"] as? String) ?? (errObj?["message"] as? String) ?? "HTTP \(status)"
            throw ImageGenPluginError.routeFailed(message)
        }
        pendingSignIns[provider] = Date()
        return url
    }

    public func signOut(_ provider: ImageGenProvider) async throws {
        let (_, status) = try await route("subscription-login", body: ["provider": provider.rawValue, "action": "logout"])
        guard (200..<300).contains(status) else {
            throw ImageGenPluginError.routeFailed("退出登录失败（HTTP \(status)）")
        }
        pendingSignIns[provider] = nil
        await refreshAccounts()
    }

    /// Polls every 2 seconds while a sign-in Safari sheet is open (ported from `fish-pocket/app/ImageGen.swift:419-424`).
    public func followSignIns() async {
        while !pendingSignIns.isEmpty, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await refreshAccounts()
        }
    }

    /// Queries `GET /plugins/dsh-image-gen/studio` for each provider's active model.
    public func refreshStudio() async {
        guard let (value, status) = try? await route("studio", method: "GET"),
              (200..<300).contains(status),
              let providers = value["providers"] as? [[String: Any]] else { return }
        var models: [ImageGenProvider: String] = [:]
        for row in providers {
            if let raw = row["provider"] as? String,
               let provider = ImageGenProvider(rawValue: raw),
               let model = row["model"] as? String, !model.isEmpty {
                models[provider] = model
            }
        }
        studioModels = models
    }

    public func subscriptionModel(_ provider: ImageGenProvider) -> String? {
        studioModels[provider] ?? provider.defaultModel
    }

    private func persistLocalMirror() {
        var rawConfigs: [String: ImageGenProviderConfig] = [:]
        for (k, v) in configs { rawConfigs[k.rawValue] = v }
        let env = StoredMirror(
            defaultProvider: defaultProvider,
            configs: rawConfigs,
            googleNative: googleNative,
            comfyuiWorkflows: comfyuiWorkflows,
            comfyuiActiveWorkflow: comfyuiActiveWorkflow,
            comfyuiTimeoutSeconds: comfyuiTimeoutSeconds
        )
        if let data = try? JSONEncoder().encode(env) {
            defaults.set(data, forKey: configKey)
        }
        Task { await syncConfigToKernel() }
    }
}
