// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Views/ImageGenSettings.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: iOS 16.4+ SwiftUI settings UI backed by `ImageGenStore` + `KeychainBridge`,
// supporting keyed cloud providers, local ComfyUI endpoint testing, and explicit on-device subscription sign-in handoff.

import SwiftUI

public struct ImageGenSettingsView: View {
    @ObservedObject private var store: ImageGenStore
    @State private var selectedKeyedProvider: ImageGenProvider = .openai
    @State private var apiKeyInput: String = ""
    @State private var baseURLInput: String = ""
    @State private var modelInput: String = ""
    @State private var comfyURLInput: String = ""
    @State private var statusBanner: String?
    @State private var testingComfy = false

    public init(store: ImageGenStore = .shared) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section("默认生图提供方") {
                Picker("默认提供方", selection: $store.defaultProvider) {
                    ForEach(ImageGenProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
                Text("F4 圈图改图支持在 OpenAI / OpenAI 兼容端点直连 /images/edits，其余提供方将把标注图作为对话多模态附件发给模型。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("密钥类云端提供方（API Key 存于系统 Keychain）") {
                Picker("配置提供方", selection: $selectedKeyedProvider) {
                    ForEach(ImageGenProvider.keyed) { provider in
                        HStack {
                            Text(provider.title)
                            if store.hasStoredKey[provider] == true {
                                Text("已配置")
                            }
                        }
                        .tag(provider)
                    }
                }
                .onChange(of: selectedKeyedProvider) { next in
                    loadFields(for: next)
                }

                TextField("API Base URL", text: $baseURLInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())

                TextField("默认生图模型", text: $modelInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())

                SecureField(
                    store.hasStoredKey[selectedKeyedProvider] == true
                        ? "已保存 API Key（留空保存可清除，或输入新密钥覆盖）"
                        : "输入 \(selectedKeyedProvider.title) API Key",
                    text: $apiKeyInput
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                if selectedKeyedProvider == .google {
                    Toggle("使用 Google 原生协议", isOn: $store.googleNative)
                    Text(store.googleNative
                        ? "原生协议：Imagen 模型走 :predict，Gemini 生图模型走 generateContent，密钥用 x-goog-api-key。"
                        : "中转协议：请把上方地址改为 OpenAI 兼容反代地址（如 https://your-relay.example.com/v1beta），走 /images/generations；Google 官方地址没有这个端点。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button("保存配置与密钥") {
                        store.updateConfig(for: selectedKeyedProvider, baseURL: baseURLInput, model: modelInput)
                        do {
                            if !apiKeyInput.isEmpty {
                                try store.saveAPIKey(apiKeyInput, for: selectedKeyedProvider)
                                apiKeyInput = ""
                            }
                            statusBanner = "已保存 \(selectedKeyedProvider.title) 配置（API Key 仅存系统 Keychain）"
                            DSHaptics.notify(.success)
                        } catch {
                            statusBanner = "保存失败：\(error.localizedDescription)"
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    if store.hasStoredKey[selectedKeyedProvider] == true {
                        Button("清除密钥", role: .destructive) {
                            try? store.saveAPIKey("", for: selectedKeyedProvider)
                            apiKeyInput = ""
                            statusBanner = "已清除 \(selectedKeyedProvider.title) Keychain 密钥"
                        }
                    }
                }

                if let consoleURL = selectedKeyedProvider.consoleURL {
                    Link("打开 \(selectedKeyedProvider.title) 密钥控制台", destination: consoleURL)
                        .font(.footnote)
                }
            }

            Section("本地 ComfyUI") {
                TextField("http://127.0.0.1:8188", text: $comfyURLInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())

                HStack {
                    Button("保存地址") {
                        store.updateConfig(for: .comfyui, baseURL: comfyURLInput, model: "default-workflow")
                        statusBanner = "已保存本地 ComfyUI 地址"
                    }
                    Spacer()
                    Button(testingComfy ? "检测中…" : "测试连接") {
                        store.updateConfig(for: .comfyui, baseURL: comfyURLInput, model: "default-workflow")
                        testingComfy = true
                        Task {
                            let res = await store.testComfyUIConnection()
                            testingComfy = false
                            switch res {
                            case .success(let msg): statusBanner = msg
                            case .failure(let err): statusBanner = "连接失败：\(err.localizedDescription)"
                            }
                        }
                    }
                    .disabled(testingComfy)
                }

                Text("生图尚未实现：本轮仅支持地址保存与连通性测试；工作流 JSON 导入与 /prompt 提交下一轮再做。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("订阅账号登录（需用户在真机交互登录）") {
                ForEach(ImageGenProvider.subscriptions) { sub in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(sub.title)
                                .font(.body.weight(.medium))
                            Spacer()
                            switch store.subscriptionStates[sub] ?? .notSignedIn {
                            case .notSignedIn:
                                Text("未登录")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            case .awaitingOnDeviceWebLogin:
                                Text("等待真机网页登录")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            case .signedIn(let label):
                                Text(label)
                                    .font(.caption)
                                    .foregroundStyle(DSTheme3.activeTeal)
                            }
                        }
                        if let url = sub.consoleURL {
                            Link("前往 \(sub.title) 登录页（需本人在设备完成）", destination: url)
                                .font(.caption)
                        }
                    }
                    .padding(.vertical, 2)
                }
                Text("DS-Bot 绝不编造或硬编码订阅账号凭据；订阅态生图须在真机完成对应服务网页登录并由后续会话桥接复用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let statusBanner {
                Section("状态") {
                    Text(statusBanner)
                        .font(.footnote)
                        .foregroundStyle(DSTheme3.brandAdaptive)
                }
            }
        }
        .navigationTitle("智能体生图")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadFields(for: selectedKeyedProvider)
            comfyURLInput = store.config(for: .comfyui).baseURL
            Task { await store.refreshKeyStates() }
        }
    }

    private func loadFields(for provider: ImageGenProvider) {
        let cfg = store.config(for: provider)
        baseURLInput = cfg.baseURL
        modelInput = cfg.model
        apiKeyInput = ""
    }
}
