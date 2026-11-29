import SwiftUI

public struct LLMProviderRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let protocolKind: String
    public let baseUrl: String
    public let keychainAccount: String
    public let models: [String]
    public let isDefault: Bool
}

/// Feature 3: Multi-Provider Management (DeepSeek, OpenAI, Claude, Custom).
/// API keys are written EXCLUSIVELY to iOS `KeychainBridge` and never sent to SQLite.
public struct ProviderSettingsView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var providers: [LLMProviderRecord] = []
    @State private var showAddSheet = false
    @State private var newId = ""
    @State private var newName = ""
    @State private var newProtocol = "openai"
    @State private var newBaseURL = "https://api.openai.com/v1"
    @State private var newModelsCSV = "gpt-4o, gpt-4o-mini"
    @State private var editingKeyProvider: LLMProviderRecord?
    @State private var apiKeyInput = ""
    @State private var statusBanner: String?

    private let keychain = KeychainBridge()

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        List {
            Section {
                Text("所有厂商 API Key 均仅写入 iOS 系统 Keychain（不落明文数据库），并通过 SecretRedactor 防止日志与记忆泄漏。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("已配置厂商（\(providers.count)）") {
                ForEach(providers) { provider in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(provider.name)
                                .font(.subheadline.weight(.semibold))
                            if provider.isDefault {
                                DSStatusBadge("默认", color: DSTheme3.activeTeal, icon: "star.fill")
                            }
                            Spacer()
                            DSActionButton("密钥", icon: "key.fill", variant: .chip) {
                                apiKeyInput = ""
                                editingKeyProvider = provider
                            }
                        }
                        Text(provider.baseUrl)
                            .font(DSTheme3.monoFootnote)
                            .foregroundStyle(.secondary)
                        Text("模型：\(provider.models.joined(separator: " · "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    .swipeActions(edge: .trailing) {
                        if provider.id != "deepseek" {
                            Button(role: .destructive) {
                                Task {
                                    _ = try? keychain.deleteSecret(account: provider.keychainAccount)
                                    await host.deleteLLMProvider(id: provider.id)
                                    providers = await host.listLLMProviders()
                                }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            if let statusBanner {
                Section {
                    Text(SecretRedactor.redactCommonTokens(statusBanner))
                        .font(.caption)
                        .foregroundStyle(DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle("多厂商与模型管理")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                DSActionButton("新增厂商", icon: "plus", variant: .glass) {
                    showAddSheet = true
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                Form {
                    TextField("厂商 ID（如 openai、claude、groq）", text: $newId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("显示名称", text: $newName)
                    Picker("协议类型", selection: $newProtocol) {
                        Text("OpenAI 兼容").tag("openai")
                        Text("Anthropic Claude").tag("anthropic")
                        Text("DeepSeek").tag("deepseek")
                    }
                    TextField("Base URL", text: $newBaseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("模型列表（逗号分隔）", text: $newModelsCSV)
                        .textInputAutocapitalization(.never)
                }
                .navigationTitle("新增模型厂商")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showAddSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            let models = newModelsCSV
                                .split(separator: ",")
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                            Task {
                                await host.upsertLLMProvider(
                                    id: newId,
                                    name: newName,
                                    protocolKind: newProtocol,
                                    baseUrl: newBaseURL,
                                    models: models
                                )
                                providers = await host.listLLMProviders()
                                showAddSheet = false
                                statusBanner = "已保存厂商 \(newName)（密钥请点击右侧「密钥」写入 Keychain）"
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $editingKeyProvider) { provider in
            NavigationStack {
                Form {
                    Section("写入 iOS 系统 Keychain") {
                        Text("Keychain 账号：\(provider.keychainAccount)")
                            .font(DSTheme3.monoFootnote)
                            .foregroundStyle(.secondary)
                        SecureField("输入 \(provider.name) API Key", text: $apiKeyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Section {
                        DSActionButton("安全写入 Keychain", icon: "lock.shield.fill", variant: .prominent) {
                            let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            do {
                                _ = try keychain.setSecret(account: provider.keychainAccount, value: trimmed)
                                apiKeyInput = ""
                                editingKeyProvider = nil
                                statusBanner = "已将 \(provider.name) 密钥加密写入 Keychain"
                                DSHaptics.notify(.success)
                            } catch {
                                statusBanner = "Keychain 写入失败：\(error.localizedDescription)"
                            }
                        }
                    }
                }
                .navigationTitle("\(provider.name) 密钥")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { editingKeyProvider = nil }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .task {
            providers = await host.listLLMProviders()
        }
    }
}

/// Feature 3: Per-Session Model Picker grouped by provider.
/// Switching models updates `providers.session.bindModel` so subsequent replies route to the new providerBaseURL.
public struct ModelPickerSheet: View {
    @ObservedObject var host: LocalAgentHost
    let sessionId: String
    let onSelected: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var providers: [LLMProviderRecord] = []
    @State private var currentModel = ""
    @State private var currentProviderId = ""

    public init(
        host: LocalAgentHost,
        sessionId: String,
        onSelected: @escaping (String, String) -> Void
    ) {
        self.host = host
        self.sessionId = sessionId
        self.onSelected = onSelected
    }

    public var body: some View {
        NavigationStack {
            List {
                ForEach(providers) { provider in
                    Section("\(provider.name) · \(provider.baseUrl)") {
                        ForEach(provider.models, id: \.self) { model in
                            Button {
                                DSHaptics.impact(.light)
                                Task {
                                    await host.bindSessionModel(
                                        sessionId: sessionId,
                                        providerId: provider.id,
                                        model: model
                                    )
                                    onSelected(provider.id, model)
                                    dismiss()
                                }
                            } label: {
                                HStack {
                                    Text(model)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if currentProviderId == provider.id && currentModel == model {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(DSTheme3.activeTeal)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择会话模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                providers = await host.listLLMProviders()
                if let route = await host.resolveSessionModelRoute(sessionId: sessionId) {
                    currentProviderId = route.providerId
                    currentModel = route.model
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
