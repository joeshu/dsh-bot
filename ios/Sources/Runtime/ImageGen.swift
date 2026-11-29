// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Models/ImageGen.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: converted from iOS 17 `@Observable` to iOS 16.4-compatible `ObservableObject`,
// stores all API keys exclusively via DS-Bot `KeychainBridge` (never plaintext), implements HTTP generation/editing
// for keyed cloud providers — Google via its native protocol switch (`googleNative`: Imagen `:predict` /
// Gemini `generateContent`, ported back from Fish Pocket's `ImageGenSettings.googleNative`) — plus a local
// ComfyUI connectivity test only (ComfyUI generation is NOT implemented yet: no workflow JSON import,
// no `/prompt` submit; see `generateImage`'s `.comfyui` error). Subscription providers model an
// explicit on-device sign-in boundary.

import Foundation
import Combine

/// Supported image-generation providers (ported from Fish Pocket's `ImageGenProvider`).
public enum ImageGenProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case openai
    case openaiCompat = "openai-compat"
    case seedream
    case dashscope
    case zhipu
    case google
    case xai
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
        case .openai: return "OpenAI"
        case .openaiCompat: return "OpenAI 兼容（中转站）"
        case .seedream: return "即梦 Seedream"
        case .dashscope: return "通义 DashScope"
        case .zhipu: return "智谱 GLM"
        case .google: return "Google Gemini"
        case .xai: return "Grok Imagine"
        case .comfyui: return "本地 ComfyUI"
        case .chatgptSub: return "ChatGPT 订阅"
        case .grokSub: return "Grok 订阅"
        case .googleSub: return "Google 订阅"
        }
    }

    public static let keyed: [ImageGenProvider] = [.openai, .openaiCompat, .seedream, .dashscope, .zhipu, .google, .xai]
    public static let subscriptions: [ImageGenProvider] = [.chatgptSub, .grokSub, .googleSub]

    /// Keychain account reference for API key storage (never stored in UserDefaults or code).
    public var credentialAccount: String? {
        switch self {
        case .openai: return "imagegen:OPENAI_API_KEY"
        case .openaiCompat: return "imagegen:OPENAI_COMPAT_API_KEY"
        case .seedream: return "imagegen:ARK_API_KEY"
        case .dashscope: return "imagegen:DASHSCOPE_API_KEY"
        case .zhipu: return "imagegen:ZHIPUAI_API_KEY"
        case .google: return "imagegen:GEMINI_API_KEY"
        case .xai: return "imagegen:XAI_API_KEY"
        default: return nil
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .openaiCompat: return ""
        case .seedream: return "https://ark.cn-beijing.volces.com/api/v3"
        case .dashscope: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .zhipu: return "https://open.bigmodel.cn/api/paas/v4"
        case .google: return "https://generativelanguage.googleapis.com/v1beta"
        case .xai: return "https://api.x.ai/v1"
        case .comfyui: return "http://127.0.0.1:8188"
        case .chatgptSub: return "https://chatgpt.com"
        case .grokSub: return "https://grok.com"
        case .googleSub: return "https://gemini.google.com"
        }
    }

    public var defaultModel: String {
        switch self {
        case .openai: return "gpt-image-1"
        case .openaiCompat: return "gpt-image-1"
        case .seedream: return "doubao-seedream-3-0-t2i-250415"
        case .dashscope: return "wanx2.1-t2i-turbo"
        case .zhipu: return "cogview-4"
        case .google: return "imagen-3.0-generate-002"
        case .xai: return "grok-2-image"
        case .comfyui: return "default-workflow"
        case .chatgptSub, .grokSub, .googleSub: return "subscription-default"
        }
    }

    public var consoleURL: URL? {
        switch self {
        case .openai: return URL(string: "https://platform.openai.com/api-keys")
        case .seedream: return URL(string: "https://console.volcengine.com/ark/region:ark+cn-beijing/apiKey")
        case .dashscope: return URL(string: "https://bailian.console.aliyun.com/")
        case .zhipu: return URL(string: "https://bigmodel.cn/usercenter/proj-mgmt/apikeys")
        case .google: return URL(string: "https://aistudio.google.com/apikey")
        case .xai: return URL(string: "https://console.x.ai/team/default/api-keys")
        case .chatgptSub: return URL(string: "https://chatgpt.com")
        case .grokSub: return URL(string: "https://grok.com")
        case .googleSub: return URL(string: "https://gemini.google.com")
        default: return nil
        }
    }

    /// Whether this provider supports direct image-edit requests (used by F4 MarkupCanvas).
    public var supportsImageEdit: Bool {
        switch self {
        case .openai, .openaiCompat: return true
        default: return false
        }
    }
}

public enum ImageGenSubscriptionState: Equatable, Sendable {
    case notSignedIn
    case awaitingOnDeviceWebLogin(loginURL: URL)
    case signedIn(label: String)
}

public struct ImageGenProviderConfig: Codable, Equatable, Sendable {
    public var baseURL: String
    public var model: String

    public init(baseURL: String, model: String) {
        self.baseURL = baseURL
        self.model = model
    }
}

public enum ImageGenError: LocalizedError {
    case missingAPIKey(ImageGenProvider)
    case invalidEndpoint(String)
    case subscriptionRequiresDeviceLogin(ImageGenProvider, URL?)
    case editUnsupported(ImageGenProvider)
    case httpFailure(Int, String)
    case emptyImageResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let p):
            return "\(p.title) 尚未配置 API Key（请前往 设置 → 智能体生图 填写，密钥存于系统 Keychain）。"
        case .invalidEndpoint(let url):
            return "生图服务地址无效：\(url)"
        case .subscriptionRequiresDeviceLogin(let p, _):
            return "\(p.title) 需要在真机上通过系统网页登录本人账号完成会话授权（不存储或编造任何账号凭证）。"
        case .editUnsupported(let p):
            return "\(p.title) 暂未接入原生改图接口；已标注图片将随对话附件发送给多模态模型，或切换为 OpenAI / OpenAI 兼容端点执行改图。"
        case .httpFailure(let code, let body):
            return "生图请求失败（HTTP \(code)）：\(String(body.prefix(180)))"
        case .emptyImageResponse:
            return "生图接口返回成功但未解析到图片数据。"
        }
    }
}

/// Manages DS-Bot image generation provider configuration, Keychain API keys, and HTTP generation/editing.
@MainActor
public final class ImageGenStore: ObservableObject {
    public static let shared = ImageGenStore()

    @Published public var defaultProvider: ImageGenProvider {
        didSet { persistConfig() }
    }
    @Published public var configs: [ImageGenProvider: ImageGenProviderConfig] {
        didSet { persistConfig() }
    }
    @Published public var hasStoredKey: [ImageGenProvider: Bool] = [:]
    @Published public var subscriptionStates: [ImageGenProvider: ImageGenSubscriptionState] = [:]
    @Published public var lastStatusMessage: String?

    /// Fish Pocket's `googleNative` protocol switch, ported back (review G1): true (default) routes
    /// Google through Google's own native APIs (Imagen `:predict` / Gemini `generateContent`);
    /// false routes it through the OpenAI-compatible `/images/generations` path, which requires
    /// the user to enter a relay address (Google has no such endpoint on its own base URL).
    @Published public var googleNative: Bool {
        didSet { defaults.set(googleNative, forKey: googleNativeKey) }
    }

    private let defaults: UserDefaults
    private let keychain: KeychainBridge
    private let configKey = "dsbot.imagegen.config.v1"
    private let googleNativeKey = "dsbot.imagegen.googleNative.v1"

    private struct StoredEnvelope: Codable {
        var defaultProvider: ImageGenProvider
        var configs: [String: ImageGenProviderConfig]
    }

    public init(defaults: UserDefaults = .standard, keychain: KeychainBridge = KeychainBridge()) {
        self.defaults = defaults
        self.keychain = keychain
        self.googleNative = defaults.object(forKey: googleNativeKey) as? Bool ?? true

        var initialConfigs: [ImageGenProvider: ImageGenProviderConfig] = [:]
        for p in ImageGenProvider.allCases {
            initialConfigs[p] = ImageGenProviderConfig(baseURL: p.defaultBaseURL, model: p.defaultModel)
        }
        var initialDefault: ImageGenProvider = .openai

        if let data = defaults.data(forKey: configKey),
           let env = try? JSONDecoder().decode(StoredEnvelope.self, from: data) {
            initialDefault = env.defaultProvider
            for (raw, cfg) in env.configs {
                if let p = ImageGenProvider(rawValue: raw) {
                    initialConfigs[p] = cfg
                }
            }
        }
        self.defaultProvider = initialDefault
        self.configs = initialConfigs
        for sub in ImageGenProvider.subscriptions {
            self.subscriptionStates[sub] = .notSignedIn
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
    }

    public func loadAPIKey(for provider: ImageGenProvider) async throws -> String {
        guard let account = provider.credentialAccount else {
            throw ImageGenError.missingAPIKey(provider)
        }
        let res = try await keychain.getSecret(account: account, requireBiometrics: false)
        guard let key = res["value"] as? String, !key.isEmpty else {
            throw ImageGenError.missingAPIKey(provider)
        }
        return key
    }

    /// Initiates interactive on-device login handoff for subscription providers (never fabricates tokens).
    public func beginSubscriptionSignIn(for provider: ImageGenProvider) -> URL? {
        guard provider.kind == .subscription, let url = provider.consoleURL else { return nil }
        subscriptionStates[provider] = .awaitingOnDeviceWebLogin(loginURL: url)
        return url
    }

    /// Tests connectivity to a local ComfyUI server (`/system_stats`).
    public func testComfyUIConnection() async -> Result<String, Error> {
        let base = config(for: .comfyui).baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/system_stats") else {
            return .failure(ImageGenError.invalidEndpoint(base))
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return .success("已连接本地 ComfyUI（HTTP \(http.statusCode)）")
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            return .failure(ImageGenError.httpFailure(code, "ComfyUI 未就绪"))
        } catch {
            return .failure(error)
        }
    }

    /// Generates an image using OpenAI-compatible `/images/generations` (covers OpenAI, OpenAI-compat, Seedream, DashScope compat, Zhipu GLM).
    /// Google is the exception: with `googleNative` on it goes through Google's native APIs (see
    /// `generateGoogleNativeImage`); with it off the user must supply an OpenAI-compatible relay address.
    public func generateImage(
        prompt: String,
        provider: ImageGenProvider? = nil,
        size: String = "1024x1024"
    ) async throws -> Data {
        let target = provider ?? defaultProvider
        if target.kind == .subscription {
            throw ImageGenError.subscriptionRequiresDeviceLogin(target, target.consoleURL)
        }
        if target == .comfyui {
            throw ImageGenError.invalidEndpoint("ComfyUI 生图尚未实现：本轮仅支持地址保存与 /system_stats 连通性测试，工作流 JSON 导入与 /prompt 提交下一轮再做。")
        }
        let apiKey = try await loadAPIKey(for: target)
        let cfg = config(for: target)
        let base = cfg.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if target == .google && googleNative {
            return try await generateGoogleNativeImage(
                prompt: prompt,
                model: cfg.model.isEmpty ? target.defaultModel : cfg.model,
                baseURL: base,
                apiKey: apiKey,
                size: size
            )
        }
        if target == .google && base == ImageGenProvider.google.defaultBaseURL {
            throw ImageGenError.invalidEndpoint("Google 原生协议已关闭：请把 Google 地址改为 OpenAI 兼容反代地址，或在 设置 → 智能体生图 重新打开“使用 Google 原生协议”。")
        }
        guard !base.isEmpty, let endpoint = URL(string: "\(base)/images/generations") else {
            throw ImageGenError.invalidEndpoint(cfg.baseURL)
        }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "model": cfg.model.isEmpty ? target.defaultModel : cfg.model,
            "prompt": prompt,
            "size": size,
            "response_format": "b64_json",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(code) else {
            throw ImageGenError.httpFailure(code, String(data: data, encoding: .utf8) ?? "")
        }
        return try await decodeImagePayload(from: data)
    }

    /// Google native image generation (Fish Pocket's `googleNative` protocol switch, ported back —
    /// the first port dropped it and sent Google down the OpenAI-compatible path, which Google
    /// does not offer, so every Google request 404'd). Imagen models use `:predict` (response:
    /// `predictions[].bytesBase64Encoded`); Gemini image models use `generateContent` with
    /// `responseModalities: [TEXT, IMAGE]` (response: `candidates[].content.parts[].inlineData.data`).
    /// Both authenticate with `x-goog-api-key`, never Bearer.
    private func generateGoogleNativeImage(prompt: String, model: String, baseURL: String, apiKey: String, size: String) async throws -> Data {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty else { throw ImageGenError.invalidEndpoint(baseURL) }
        if model.hasPrefix("imagen-") {
            guard let endpoint = URL(string: "\(base)/models/\(model):predict") else {
                throw ImageGenError.invalidEndpoint(baseURL)
            }
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.timeoutInterval = 90
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = [
                "instances": [["prompt": prompt]],
                "parameters": ["sampleCount": 1, "aspectRatio": aspectRatio(for: size)],
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard (200...299).contains(code) else {
                throw ImageGenError.httpFailure(code, String(data: data, encoding: .utf8) ?? "")
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let predictions = obj["predictions"] as? [[String: Any]],
                  let first = predictions.first,
                  let b64 = first["bytesBase64Encoded"] as? String,
                  let decoded = Data(base64Encoded: b64) else {
                throw ImageGenError.emptyImageResponse
            }
            return decoded
        }
        guard let endpoint = URL(string: "\(base)/models/\(model):generateContent") else {
            throw ImageGenError.invalidEndpoint(baseURL)
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "contents": [["parts": [["text": prompt]]]],
            "generationConfig": ["responseModalities": ["TEXT", "IMAGE"]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(code) else {
            throw ImageGenError.httpFailure(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]] else {
            throw ImageGenError.emptyImageResponse
        }
        for candidate in candidates {
            guard let content = candidate["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }
            for part in parts {
                if let inline = part["inlineData"] as? [String: Any],
                   let b64 = inline["data"] as? String,
                   let decoded = Data(base64Encoded: b64) {
                    return decoded
                }
            }
        }
        throw ImageGenError.emptyImageResponse
    }

    private func aspectRatio(for size: String) -> String {
        switch size {
        case "1024x1024", "1536x1536": return "1:1"
        case "1024x1792", "768x1408", "768x1366": return "9:16"
        case "1792x1024", "1408x768": return "16:9"
        case "1024x1536", "1024x1408": return "3:4"
        case "1536x1024", "1408x1024": return "4:3"
        default: return "1:1"
        }
    }

    /// Edits an annotated image (F4 → F5) via OpenAI / OpenAI-compatible `/images/edits` multipart endpoint.
    public func editImage(
        pngData: Data,
        prompt: String,
        provider: ImageGenProvider? = nil
    ) async throws -> Data {
        let target = provider ?? defaultProvider
        if target.kind == .subscription {
            throw ImageGenError.subscriptionRequiresDeviceLogin(target, target.consoleURL)
        }
        guard target.supportsImageEdit else {
            throw ImageGenError.editUnsupported(target)
        }
        let apiKey = try await loadAPIKey(for: target)
        let cfg = config(for: target)
        let base = cfg.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty, let endpoint = URL(string: "\(base)/images/edits") else {
            throw ImageGenError.invalidEndpoint(cfg.baseURL)
        }

        let boundary = "DSBotBoundary-\(UUID().uuidString)"
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var payload = Data()
        func appendField(_ name: String, _ value: String) {
            payload.append(Data("--\(boundary)\r\n".utf8))
            payload.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            payload.append(Data("\(value)\r\n".utf8))
        }
        appendField("model", cfg.model.isEmpty ? target.defaultModel : cfg.model)
        appendField("prompt", prompt)
        payload.append(Data("--\(boundary)\r\n".utf8))
        payload.append(Data("Content-Disposition: form-data; name=\"image\"; filename=\"marked.png\"\r\n".utf8))
        payload.append(Data("Content-Type: image/png\r\n\r\n".utf8))
        payload.append(pngData)
        payload.append(Data("\r\n--\(boundary)--\r\n".utf8))
        req.httpBody = payload

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(code) else {
            throw ImageGenError.httpFailure(code, String(data: data, encoding: .utf8) ?? "")
        }
        return try await decodeImagePayload(from: data)
    }

    private func decodeImagePayload(from data: Data) async throws -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]],
              let first = list.first else {
            throw ImageGenError.emptyImageResponse
        }
        if let b64 = first["b64_json"] as? String, let decoded = Data(base64Encoded: b64) {
            return decoded
        }
        if let urlStr = first["url"] as? String, let url = URL(string: urlStr) {
            let (imgData, _) = try await URLSession.shared.data(from: url)
            if !imgData.isEmpty { return imgData }
        }
        throw ImageGenError.emptyImageResponse
    }

    private func persistConfig() {
        var rawConfigs: [String: ImageGenProviderConfig] = [:]
        for (k, v) in configs {
            rawConfigs[k.rawValue] = v
        }
        let env = StoredEnvelope(defaultProvider: defaultProvider, configs: rawConfigs)
        if let data = try? JSONEncoder().encode(env) {
            defaults.set(data, forKey: configKey)
        }
    }
}
