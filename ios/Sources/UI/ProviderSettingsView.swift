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

private struct ProviderQuickTemplate: Identifiable {
    let id: String
    let label: String
    let name: String
    let protocolKind: String
    let baseUrl: String
    let sampleModels: [String]
}

private let kProviderTemplates: [ProviderQuickTemplate] = [
    ProviderQuickTemplate(
        id: "openai",
        label: "OpenAI",
        name: "OpenAI",
        protocolKind: "openai",
        baseUrl: "https://api.openai.com/v1",
        sampleModels: ["gpt-4o", "gpt-4o-mini", "o3-mini"]
    ),
    ProviderQuickTemplate(
        id: "anthropic",
        label: "Claude",
        name: "Anthropic Claude",
        protocolKind: "anthropic",
        baseUrl: "https://api.anthropic.com",
        sampleModels: ["claude-sonnet-4-20250514", "claude-3-7-sonnet-20250219"]
    ),
    ProviderQuickTemplate(
        id: "openrouter",
        label: "OpenRouter",
        name: "OpenRouter",
        protocolKind: "openai",
        baseUrl: "https://openrouter.ai/api/v1",
        sampleModels: ["anthropic/claude-sonnet-4", "openai/gpt-4o", "deepseek/deepseek-r1"]
    ),
    ProviderQuickTemplate(
        id: "deepseek",
        label: "DeepSeek",
        name: "DeepSeek 官方",
        protocolKind: "deepseek",
        baseUrl: "https://api.deepseek.com",
        sampleModels: ["deepseek-chat", "deepseek-reasoner"]
    ),
    ProviderQuickTemplate(
        id: "ollama",
        label: "本地 / 代理",
        name: "自定义 OpenAI 代理",
        protocolKind: "openai",
        baseUrl: "http://127.0.0.1:11434/v1",
        sampleModels: ["deepseek-v4-flash"]
    ),
]

private func protocolDisplayName(_ kind: String) -> String {
    switch kind.lowercased() {
    case "anthropic": return "Anthropic"
    case "deepseek": return "DeepSeek"
    default: return "OpenAI 兼容"
    }
}

private func modelCapabilityBadges(_ modelId: String) -> [String] {
    let lower = modelId.lowercased()
    var badges: [String] = []
    if lower.contains("thinking") || lower.contains("reasoner") || lower.contains("r1")
        || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.contains("o3-") {
        badges.append("思考")
    }
    if lower.contains("4o") || lower.contains("claude") || lower.contains("gemini") || lower.contains("vl") || lower.contains("vision") {
        badges.append("视觉")
    }
    if lower.contains("flash") || lower.contains("mini") || lower.contains("haiku") {
        badges.append("快速")
    }
    return badges
}

/// Feature 3 (Redesigned): Unified Multi-Provider & Custom Model Manager.
/// Supports quick templates, inline API Key (Keychain-only, dual-synced with DSH credential.resolve),
/// 1-tap `/models` discovery, live latency probe, full editing, default switching, and safe deletion.
public struct ProviderSettingsView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var providers: [LLMProviderRecord] = []
    @State private var keyConfiguredById: [String: Bool] = [:]
    @State private var probeStatusById: [String: String] = [:]
    @State private var probingIds: Set<String> = []
    @State private var editorTarget: EditorTarget?
    @State private var deleteTarget: LLMProviderRecord?
    @State private var statusBanner: String?

    private let keychain = KeychainBridge()

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let existing: LLMProviderRecord?
    }

    public init(host: LocalAgentHost) {
        self.host = host
    }

    private var defaultProvider: LLMProviderRecord? {
        providers.first(where: \.isDefault) ?? providers.first
    }

    private var currentGlobalDefaultModel: String {
        host.bots.first(where: \.isMain)?.model ?? host.bots.first?.model ?? ""
    }

    public var body: some View {
        List {
            if let def = defaultProvider {
                let defHasKey = keyConfiguredById[def.id] == true
                Section("当前默认模型服务（一次配置 · 全会话通用）") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: defHasKey ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(defHasKey ? DSTheme3.activeTeal : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(def.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(currentGlobalDefaultModel.isEmpty ? def.baseUrl : "默认模型：\(currentGlobalDefaultModel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(defHasKey ? "编辑凭据" : "去配密钥") {
                                editorTarget = EditorTarget(existing: def)
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .tint(defHasKey ? DSTheme3.activeTeal : .orange)
                            .controlSize(.small)
                        }
                        Text("API Key 统一存于 iOS Keychain 并自动同步到所有会话、模型选择器与自检引擎，无需在多处重复填写。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .font(.subheadline)
                            .foregroundStyle(DSTheme3.activeTeal)
                            .padding(.top, 1)
                        Text("所有厂商 API Key 均写入 iOS Keychain 并自动同步至会话路由，支持自动拉取 /models、连通性测速与按会话独立切模型。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let statusBanner {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(DSTheme3.activeTeal)
                        Text(SecretRedactor.redactCommonTokens(statusBanner))
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button {
                            self.statusBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("全部厂商与模型（\(providers.count) · 点击模型可设为全局默认）") {
                ForEach(providers) { provider in
                    providerCard(provider)
                }
            }
        }
        .navigationTitle("模型服务与厂商管理")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                DSActionButton("新增厂商", icon: "plus", variant: .glass) {
                    editorTarget = EditorTarget(existing: nil)
                }
            }
        }
        .sheet(item: $editorTarget) { target in
            ProviderEditorSheet(
                host: host,
                existing: target.existing,
                hasSavedKey: target.existing.map { keyConfiguredById[$0.id] == true } ?? false
            ) { savedMessage in
                statusBanner = savedMessage
                Task { await reloadProviders() }
            }
        }
        .alert("删除厂商 \(deleteTarget?.name ?? "")？", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("取消", role: .cancel) { deleteTarget = nil }
            Button("删除", role: .destructive) {
                guard let target = deleteTarget else { return }
                deleteTarget = nil
                Task {
                    _ = try? keychain.deleteSecret(account: target.keychainAccount)
                    await host.deleteLLMProvider(id: target.id)
                    statusBanner = "已删除厂商 \(target.name)"
                    await reloadProviders()
                }
            }
        } message: {
            Text("将移除该厂商配置与对应 Keychain 密钥，已绑定的会话将回退到默认厂商。")
        }
        .task {
            await reloadProviders()
        }
    }

    @ViewBuilder
    private func providerCard(_ provider: LLMProviderRecord) -> some View {
        let hasKey = keyConfiguredById[provider.id] == true
        let isProbing = probingIds.contains(provider.id)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(provider.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(protocolDisplayName(provider.protocolKind))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                if provider.isDefault {
                    DSStatusBadge("默认", color: DSTheme3.activeTeal, icon: "star.fill")
                }
                Spacer()
                HStack(spacing: 3) {
                    Image(systemName: hasKey ? "key.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                    Text(hasKey ? "已配密钥" : "未配密钥")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(hasKey ? DSTheme3.activeTeal : .orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background((hasKey ? DSTheme3.activeTeal : Color.orange).opacity(0.12), in: Capsule())
            }

            Text(provider.baseUrl)
                .font(DSTheme3.monoFootnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            // Interactive model chips: tap any model to make this provider + model the global default
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(provider.models, id: \.self) { m in
                        let isCurrentGlobal = provider.isDefault && currentGlobalDefaultModel == m
                        Button {
                            Task {
                                await host.upsertLLMProvider(
                                    id: provider.id,
                                    name: provider.name,
                                    protocolKind: provider.protocolKind,
                                    baseUrl: provider.baseUrl,
                                    models: provider.models,
                                    isDefault: true
                                )
                                host.applyModelToAllBots(m)
                                statusBanner = "已切换全局默认：\(provider.name) · \(m)"
                                DSHaptics.notify(.success)
                                await reloadProviders()
                            }
                        } label: {
                            HStack(spacing: 3) {
                                if isCurrentGlobal {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 9))
                                        .foregroundStyle(DSTheme3.activeTeal)
                                }
                                Text(m)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(isCurrentGlobal ? DSTheme3.activeTeal : Color.primary)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(isCurrentGlobal ? DSTheme3.activeTeal.opacity(0.14) : Color.secondary.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let probe = probeStatusById[provider.id] {
                Text(probe)
                    .font(.caption2)
                    .foregroundStyle(probe.hasPrefix("✓") ? DSTheme3.activeTeal : .orange)
            }

            // Compact action bar
            HStack(spacing: 8) {
                Button {
                    editorTarget = EditorTarget(existing: provider)
                } label: {
                    Label("编辑与密钥", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(DSTheme3.brandAdaptive.opacity(0.12), in: Capsule())
                        .foregroundStyle(DSTheme3.brandAdaptive)
                }
                .buttonStyle(.plain)

                Button {
                    Task { await testProvider(provider) }
                } label: {
                    HStack(spacing: 4) {
                        if isProbing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                        }
                        Text(isProbing ? "测速中" : "测速/拉取")
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .disabled(isProbing)

                if !provider.isDefault {
                    Button {
                        Task {
                            await host.upsertLLMProvider(
                                id: provider.id,
                                name: provider.name,
                                protocolKind: provider.protocolKind,
                                baseUrl: provider.baseUrl,
                                models: provider.models,
                                isDefault: true
                            )
                            statusBanner = "已将 \(provider.name) 设为默认厂商并同步全部会话"
                            DSHaptics.notify(.success)
                            await reloadProviders()
                        }
                    } label: {
                        Label("设为默认", systemImage: "star")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if provider.id != "deepseek" {
                    Button {
                        deleteTarget = provider
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.red.opacity(0.85))
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除厂商 \(provider.name)")
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func reloadProviders() async {
        let list = await host.listLLMProviders()
        providers = list
        var map: [String: Bool] = [:]
        for p in list {
            map[p.id] = await host.hasProviderAPIKey(p)
        }
        keyConfiguredById = map
    }

    private func testProvider(_ provider: LLMProviderRecord) async {
        probingIds.insert(provider.id)
        defer { probingIds.remove(provider.id) }
        let res = await host.fetchRemoteProviderModels(
            baseUrl: provider.baseUrl,
            keychainAccount: provider.keychainAccount,
            protocolKind: provider.protocolKind
        )
        if let err = res.error {
            probeStatusById[provider.id] = "✗ \(err)（\(res.latencyMs) ms）"
            DSHaptics.notify(.error)
        } else {
            // Merge any newly discovered models automatically so users don't need a second step
            var merged = provider.models
            var addedCount = 0
            for m in res.models where !merged.contains(m) {
                merged.append(m)
                addedCount += 1
            }
            if addedCount > 0 {
                await host.upsertLLMProvider(
                    id: provider.id,
                    name: provider.name,
                    protocolKind: provider.protocolKind,
                    baseUrl: provider.baseUrl,
                    models: merged,
                    isDefault: provider.isDefault
                )
                await reloadProviders()
                probeStatusById[provider.id] = "✓ HTTP \(res.statusCode) · \(res.latencyMs) ms · 已自动同步新增 \(addedCount) 个模型（共 \(merged.count) 个）"
            } else {
                probeStatusById[provider.id] = "✓ HTTP \(res.statusCode) · \(res.latencyMs) ms · 远端共 \(res.models.count) 个模型（已是最新）"
            }
            DSHaptics.notify(.success)
        }
    }
}

/// Unified Add / Edit Provider Sheet with Quick Templates, inline API Key,
/// 1-tap `/models` discovery, and interactive model chips.
private struct ProviderEditorSheet: View {
    @ObservedObject var host: LocalAgentHost
    let existing: LLMProviderRecord?
    let hasSavedKey: Bool
    let onSaved: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var displayName: String = ""
    @State private var providerId: String = ""
    @State private var protocolKind: String = "openai"
    @State private var baseUrl: String = ""
    @State private var apiKeyInput: String = ""
    @State private var isDefault: Bool = false
    @State private var models: [String] = []
    @State private var newModelInput: String = ""
    @State private var discoveredModels: [String] = []
    @State private var isFetchingModels = false
    @State private var fetchFeedback: String?
    @State private var validationError: String?

    var isEditing: Bool { existing != nil }

    var body: some View {
        NavigationStack {
            Form {
                if !isEditing {
                    Section("快速模板（一键填充）") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(kProviderTemplates) { tpl in
                                    Button {
                                        DSHaptics.impact(.light)
                                        displayName = tpl.name
                                        providerId = tpl.id == "ollama" ? "custom-\(Int(Date().timeIntervalSince1970) % 10000)" : tpl.id
                                        protocolKind = tpl.protocolKind
                                        baseUrl = tpl.baseUrl
                                        models = tpl.sampleModels
                                        validationError = nil
                                    } label: {
                                        Text(tpl.label)
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(DSTheme3.brandAdaptive.opacity(0.12), in: Capsule())
                                            .foregroundStyle(DSTheme3.brandAdaptive)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("厂商基本信息") {
                    TextField("显示名称（如 DeepSeek 代理 / OpenAI）", text: $displayName)
                        .onChange(of: displayName) { next in
                            if !isEditing && providerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                providerId = slugifyProviderId(next)
                            }
                        }
                    Picker("协议类型", selection: $protocolKind) {
                        Text("OpenAI 兼容").tag("openai")
                        Text("Anthropic Claude").tag("anthropic")
                        Text("DeepSeek").tag("deepseek")
                    }
                    TextField("Base URL（如 https://api.openai.com/v1）", text: $baseUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField(
                        hasSavedKey ? "API Key（已保存，留空保持不变）" : "API Key（加密写入系统 Keychain）",
                        text: $apiKeyInput
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    Toggle("设为默认厂商", isOn: $isDefault)
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("添加模型 ID（支持逗号批量）", text: $newModelInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit { appendManualModels() }
                        Button("添加") {
                            appendManualModels()
                        }
                        .disabled(newModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Button {
                        Task { await fetchRemoteModels() }
                    } label: {
                        HStack(spacing: 6) {
                            if isFetchingModels {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            }
                            Text(isFetchingModels ? "正在拉取 /models…" : "自动拉取远端模型列表 (/models)")
                        }
                        .foregroundStyle(DSTheme3.brandAdaptive)
                    }
                    .disabled(isFetchingModels || baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let fetchFeedback {
                        Text(fetchFeedback)
                            .font(.caption2)
                            .foregroundStyle(fetchFeedback.hasPrefix("✓") ? DSTheme3.activeTeal : .orange)
                    }

                    if !discoveredModels.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("点选远端发现的模型加入列表：")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(discoveredModels.prefix(40), id: \.self) { m in
                                        let selected = models.contains(m)
                                        Button {
                                            if selected {
                                                models.removeAll { $0 == m }
                                            } else {
                                                models.append(m)
                                            }
                                        } label: {
                                            HStack(spacing: 3) {
                                                Image(systemName: selected ? "checkmark" : "plus")
                                                    .font(.system(size: 9, weight: .bold))
                                                Text(m)
                                                    .font(.caption2.monospaced())
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(selected ? DSTheme3.activeTeal.opacity(0.18) : Color.secondary.opacity(0.10), in: Capsule())
                                            .foregroundStyle(selected ? DSTheme3.activeTeal : .primary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }

                    if !models.isEmpty {
                        ForEach(models, id: \.self) { m in
                            HStack {
                                Text(m)
                                    .font(.subheadline.monospaced())
                                Spacer()
                                ForEach(modelCapabilityBadges(m), id: \.self) { b in
                                    Text(b)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.10), in: Capsule())
                                }
                                Button {
                                    models.removeAll { $0 == m }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.red.opacity(0.75))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        Text("至少添加 1 个模型，或点击上方「自动拉取远端模型列表」")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("模型列表（\(models.count)）")
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(isEditing ? "编辑厂商" : "新增模型厂商")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveProvider() }
                }
            }
            .onAppear {
                if let p = existing {
                    displayName = p.name
                    providerId = p.id
                    protocolKind = p.protocolKind
                    baseUrl = p.baseUrl
                    isDefault = p.isDefault
                    models = p.models
                }
            }
        }
    }

    private func slugifyProviderId(_ raw: String) -> String {
        let lower = raw.lowercased()
        let cleaned = lower.unicodeScalars.map { s -> Character in
            let v = s.value
            if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || s == "-" || s == "_" {
                return Character(s)
            }
            return "-"
        }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if !collapsed.isEmpty, let first = collapsed.first, first.isLetter || first.isNumber {
            return String(collapsed.prefix(32))
        }
        return "custom-\(Int(Date().timeIntervalSince1970) % 100000)"
    }

    private func appendManualModels() {
        let items = newModelInput
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for item in items where !models.contains(item) {
            models.append(item)
        }
        newModelInput = ""
    }

    private func fetchRemoteModels() async {
        isFetchingModels = true
        fetchFeedback = nil
        defer { isFetchingModels = false }
        let res = await host.fetchRemoteProviderModels(
            baseUrl: baseUrl,
            apiKey: apiKeyInput.isEmpty ? nil : apiKeyInput,
            keychainAccount: existing?.keychainAccount,
            protocolKind: protocolKind
        )
        if let err = res.error {
            fetchFeedback = "✗ 拉取失败：\(err)（\(res.latencyMs) ms）"
            DSHaptics.notify(.error)
        } else if res.models.isEmpty {
            fetchFeedback = "✓ 端点连通（\(res.latencyMs) ms），但未返回模型数组，请手动添加。"
        } else {
            discoveredModels = res.models
            if models.isEmpty {
                models = Array(res.models.prefix(8))
            }
            fetchFeedback = "✓ 拉取成功（\(res.latencyMs) ms），发现 \(res.models.count) 个模型"
            DSHaptics.notify(.success)
        }
    }

    private func saveProvider() {
        appendManualModels()
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmedName.isEmpty else {
            validationError = "请输入厂商显示名称"
            return
        }
        guard trimmedURL.lowercased().hasPrefix("http://") || trimmedURL.lowercased().hasPrefix("https://") else {
            validationError = "Base URL 必须以 http:// 或 https:// 开头"
            return
        }
        guard !models.isEmpty else {
            validationError = "请至少添加一个模型（或点击自动拉取 /models）"
            return
        }
        let finalId = existing?.id ?? {
            let candidate = providerId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return candidate.isEmpty ? slugifyProviderId(trimmedName) : slugifyProviderId(candidate)
        }()
        let finalKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        Task {
            await host.upsertLLMProvider(
                id: finalId,
                name: trimmedName,
                protocolKind: protocolKind,
                baseUrl: trimmedURL,
                models: models,
                isDefault: isDefault
            )
            let record = LLMProviderRecord(
                id: finalId,
                name: trimmedName,
                protocolKind: protocolKind,
                baseUrl: trimmedURL,
                keychainAccount: existing?.keychainAccount ?? "provider.api_key.\(finalId)",
                models: models,
                isDefault: isDefault
            )
            if !finalKey.isEmpty {
                let keychain = KeychainBridge()
                _ = try? keychain.setSecret(account: record.keychainAccount, value: finalKey)
                try? host.saveProviderAPIKey(provider: record, apiKey: finalKey)
            }
            DSHaptics.notify(.success)
            onSaved("已保存厂商 \(trimmedName)（\(models.count) 个模型\(finalKey.isEmpty ? "" : " · 密钥已同步")）")
            dismiss()
        }
    }
}

/// Feature 3 (Redesigned): Unified Per-Session Model Picker grouped by provider.
/// Includes search, pinned favorite models, ready-first sorting, inline key/provider setup,
/// capability tags, and 1-tap jump to Manage Providers.
public struct ModelPickerSheet: View {
    @ObservedObject var host: LocalAgentHost
    let sessionId: String
    let onSelected: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var providers: [LLMProviderRecord] = []
    @State private var keyConfiguredById: [String: Bool] = [:]
    @State private var modelBindFailed = false
    @State private var bindingModel = false
    @State private var currentModel = ""
    @State private var currentProviderId = ""
    @State private var searchQuery = ""
    @State private var showManageProviders = false
    @State private var quickEditProvider: QuickEditTarget?

    private struct QuickEditTarget: Identifiable {
        let id = UUID()
        let existing: LLMProviderRecord?
    }

    public init(
        host: LocalAgentHost,
        sessionId: String,
        onSelected: @escaping (String, String) -> Void
    ) {
        self.host = host
        self.sessionId = sessionId
        self.onSelected = onSelected
    }

    private var sortedProviders: [LLMProviderRecord] {
        providers.sorted { lhs, rhs in
            let lKey = keyConfiguredById[lhs.id] == true
            let rKey = keyConfiguredById[rhs.id] == true
            if lKey != rKey { return lKey }
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private struct FavoriteEntry: Identifiable {
        let id: String
        let provider: LLMProviderRecord
        let model: String
    }

    private var favoriteEntries: [FavoriteEntry] {
        guard searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let favs = host.favoriteModels
        guard !favs.isEmpty else { return [] }
        var out: [FavoriteEntry] = []
        var seen = Set<String>()
        for fav in favs {
            for p in sortedProviders where p.models.contains(fav) {
                let key = "\(p.id)::\(fav)"
                if seen.insert(key).inserted {
                    out.append(FavoriteEntry(id: key, provider: p, model: fav))
                }
                break
            }
        }
        return out
    }

    private var filteredProviders: [(provider: LLMProviderRecord, models: [String])] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sortedProviders.compactMap { provider in
            if q.isEmpty {
                return (provider, provider.models)
            }
            if provider.name.lowercased().contains(q) || provider.baseUrl.lowercased().contains(q) {
                return (provider, provider.models)
            }
            let matched = provider.models.filter { $0.lowercased().contains(q) }
            return matched.isEmpty ? nil : (provider, matched)
        }
    }

    private func selectModel(_ model: String, on provider: LLMProviderRecord, alsoSetGlobalDefault: Bool = false) {
        guard !bindingModel else { return }
        bindingModel = true
        DSHaptics.impact(.light)
        Task {
            defer { bindingModel = false }
            guard await host.bindSessionModel(
                sessionId: sessionId, providerId: provider.id, model: model, models: provider.models
            ) else {
                modelBindFailed = true
                return
            }
            if alsoSetGlobalDefault {
                await host.upsertLLMProvider(
                    id: provider.id,
                    name: provider.name,
                    protocolKind: provider.protocolKind,
                    baseUrl: provider.baseUrl,
                    models: provider.models,
                    isDefault: true
                )
                host.applyModelToAllBots(model)
            }
            onSelected(provider.id, model)
            dismiss()
        }
    }

    @ViewBuilder
    private func modelOptionRow(model: String, provider: LLMProviderRecord, showProviderBadge: Bool = false) -> some View {
        let isSelected = currentProviderId == provider.id && currentModel == model
        let isFav = host.isFavoriteModel(model)
        HStack(spacing: 8) {
            Button {
                selectModel(model, on: provider)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(model)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if showProviderBadge {
                                Text(provider.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.10), in: Capsule())
                            }
                        }
                        let badges = modelCapabilityBadges(model)
                        if !badges.isEmpty {
                            HStack(spacing: 4) {
                                ForEach(badges, id: \.self) { badge in
                                    Text(badge)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.10), in: Capsule())
                                }
                            }
                        }
                    }
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(DSTheme3.activeTeal)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                host.toggleFavoriteModel(model)
                DSHaptics.impact(.light)
            } label: {
                Image(systemName: isFav ? "star.fill" : "star")
                    .font(.caption)
                    .foregroundStyle(isFav ? Color.orange : Color.secondary.opacity(0.55))
                    .padding(5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFav ? "取消常用模型" : "设为常用模型")
        }
        .contextMenu {
            Button {
                selectModel(model, on: provider, alsoSetGlobalDefault: false)
            } label: {
                Label("仅当前会话使用", systemImage: "bubble.left.and.bubble.right")
            }
            Button {
                selectModel(model, on: provider, alsoSetGlobalDefault: true)
            } label: {
                Label("设为所有会话全局默认", systemImage: "star.circle.fill")
            }
            Button {
                host.toggleFavoriteModel(model)
            } label: {
                Label(isFav ? "取消常用收藏" : "加入顶部常用模型", systemImage: isFav ? "star.slash" : "star")
            }
        }
    }

    public var body: some View {
        NavigationStack {
            List {
                if modelBindFailed {
                    Text("未确认模型切换，请检查服务商配置后重试。")
                        .foregroundStyle(DSTheme.danger)
                }
                if !favoriteEntries.isEmpty {
                    Section("常用模型（一键切换）") {
                        ForEach(favoriteEntries) { entry in
                            modelOptionRow(model: entry.model, provider: entry.provider, showProviderBadge: true)
                        }
                    }
                }

                if filteredProviders.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(searchQuery.isEmpty ? "暂无已配置模型厂商" : "未找到匹配「\(searchQuery)」的模型")
                                .font(.subheadline.weight(.medium))
                            Button("新增厂商并配置密钥") {
                                quickEditProvider = QuickEditTarget(existing: nil)
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    ForEach(filteredProviders, id: \.provider.id) { group in
                        let provider = group.provider
                        let hasKey = keyConfiguredById[provider.id] == true
                        Section {
                            ForEach(group.models, id: \.self) { model in
                                modelOptionRow(model: model, provider: provider)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(provider.name)
                                    .font(.caption.weight(.semibold))
                                if provider.isDefault {
                                    Text("默认")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(DSTheme3.activeTeal)
                                }
                                Text("· \(protocolDisplayName(provider.protocolKind))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if hasKey {
                                    Text("就绪")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(DSTheme3.activeTeal)
                                } else {
                                    Button("去配密钥") {
                                        quickEditProvider = QuickEditTarget(existing: provider)
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                }
                            }
                            .textCase(nil)
                        } footer: {
                            Text("\(provider.baseUrl) · 长按模型可设为全局默认")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .searchable(text: $searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索模型或厂商")
            .navigationTitle("选择会话模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        quickEditProvider = QuickEditTarget(existing: nil)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("新增模型厂商")

                    Button("管理") {
                        showManageProviders = true
                    }
                    .font(.subheadline.weight(.medium))
                }
            }
            .sheet(item: $quickEditProvider, onDismiss: {
                Task { await reloadState() }
            }) { target in
                ProviderEditorSheet(
                    host: host,
                    existing: target.existing,
                    hasSavedKey: target.existing.map { keyConfiguredById[$0.id] == true } ?? false
                ) { _ in
                    Task { await reloadState() }
                }
            }
            .sheet(isPresented: $showManageProviders, onDismiss: {
                Task { await reloadState() }
            }) {
                NavigationStack {
                    ProviderSettingsView(host: host)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("完成") { showManageProviders = false }
                            }
                        }
                }
            }
            .task {
                await reloadState()
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func reloadState() async {
        let list = await host.listLLMProviders()
        providers = list
        var map: [String: Bool] = [:]
        for p in list {
            map[p.id] = await host.hasProviderAPIKey(p)
        }
        keyConfiguredById = map
        if let cached = host.sessionBoundRoutes[sessionId] {
            currentProviderId = cached.providerId
            currentModel = cached.model
        } else if let route = await host.resolveSessionModelRoute(sessionId: sessionId) {
            currentProviderId = route.providerId
            currentModel = route.model
        } else if let mainModel = host.bots.first(where: \.isMain)?.model {
            currentModel = mainModel
            currentProviderId = list.first(where: \.isDefault)?.id ?? ""
        }
    }
}
