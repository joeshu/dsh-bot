// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/ImageGenSettings.swift (ImageGenComfyPage, ImageGenWorkflowPage, ImageGenSubscriptionPage)
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot (Plugin Route — dsh-image-gen@0.11.4):
// - iOS 16.4+ SwiftUI (`@ObservedObject`, single-arg `.onChange`, zero iOS 17-only `@Observable` or `.onChange(initial:)`).
// - Uses DS-Bot `NativeDocumentPicker.present` (zero `.fileImporter`, satisfying `v3-governance.test.mjs:566`).
// - All connectivity tests, model fetching, ComfyUI testing, and subscription OAuth sign-in delegate to
//   `ImageGenStore` plugin routes (`/plugins/dsh-image-gen/test`, `subscription-status`, `subscription-login`, `studio`).
// - Web gallery / studio / canvas UI stay in the embedded DSH Web Workbench (no plugin frontend ported).

import SwiftUI
import UniformTypeIdentifiers
#if canImport(SafariServices) && canImport(UIKit)
import SafariServices
import UIKit
#endif

public struct ImageGenSettingsView: View {
    @ObservedObject private var store: ImageGenStore
    @State private var selectedKeyedProvider: ImageGenProvider = .openai
    @State private var apiKeyInput: String = ""
    @State private var baseURLInput: String = ""
    @State private var modelInput: String = ""
    @State private var fetchedModels: [String] = []
    @State private var probing = false
    @State private var statusBanner: String?
    @State private var statusIsError = false

    public init(store: ImageGenStore = .shared) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section {
                Picker("默认提供方", selection: $store.defaultProvider) {
                    ForEach(ImageGenProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
            } header: {
                Text("默认生图提供方（dsh-image-gen \(PluginPins.version(of: "dsh-image-gen") ?? "0.11.4")）")
            } footer: {
                Text("生图后端由内置插件 dsh-image-gen 提供；Web 画廊、Studio 与画布可在“工作台 → Web 工作台”中直接使用。")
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

                if selectedKeyedProvider == .google {
                    Toggle("Google 原生协议（:predict / :generateContent）", isOn: $store.googleNative)
                }

                TextField("API Base URL", text: $baseURLInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())

                TextField("默认生图模型", text: $modelInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())

                if !fetchedModels.isEmpty {
                    Picker("从插件拉取的模型", selection: $modelInput) {
                        ForEach(fetchedModels, id: \.self) { m in
                            Text(m).tag(m)
                        }
                    }
                }

                SecureField(
                    store.hasStoredKey[selectedKeyedProvider] == true
                        ? "已保存 API Key（留空保存可保留，或输入新密钥覆盖）"
                        : "输入 \(selectedKeyedProvider.title) API Key",
                    text: $apiKeyInput
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                HStack {
                    Button("保存配置") {
                        store.updateConfig(for: selectedKeyedProvider, baseURL: baseURLInput, model: modelInput)
                        do {
                            if !apiKeyInput.isEmpty {
                                try store.saveAPIKey(apiKeyInput, for: selectedKeyedProvider)
                                apiKeyInput = ""
                            }
                            statusBanner = "已保存 \(selectedKeyedProvider.title) 配置（API Key 存于 Keychain）"
                            statusIsError = false
                            DSHaptics.notify(.success)
                        } catch {
                            statusBanner = "保存失败：\(error.localizedDescription)"
                            statusIsError = true
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button(probing ? "探测中…" : "测试连接") {
                        Task { await runTest(for: selectedKeyedProvider) }
                    }
                    .disabled(probing)

                    Button("拉取模型") {
                        Task { await runModels(for: selectedKeyedProvider) }
                    }
                    .disabled(probing)
                }

                if store.hasStoredKey[selectedKeyedProvider] == true {
                    Button("清除 Keychain 密钥", role: .destructive) {
                        try? store.saveAPIKey("", for: selectedKeyedProvider)
                        apiKeyInput = ""
                        statusBanner = "已清除 \(selectedKeyedProvider.title) Keychain 密钥"
                        statusIsError = false
                    }
                }

                if let consoleURL = selectedKeyedProvider.consoleURL {
                    Link("打开 \(selectedKeyedProvider.title) 密钥控制台", destination: consoleURL)
                        .font(.footnote)
                }
            }

            Section("本地 ComfyUI（走 dsh-image-gen 插件）") {
                NavigationLink {
                    ImageGenComfyPage(store: store)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本地 ComfyUI 工作流与地址")
                            Text(
                                store.activeComfyUIWorkflow.map { "当前工作流：\($0.name)" }
                                    ?? "尚未导入 API Format 工作流 JSON"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(store.comfyuiWorkflows.count) 份")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("订阅账号登录（插件本机回环 OAuth）") {
                ForEach(ImageGenProvider.subscriptions) { sub in
                    NavigationLink {
                        ImageGenSubscriptionPage(provider: sub, store: store)
                    } label: {
                        HStack {
                            Text(sub.title)
                            Spacer()
                            subscriptionBadge(for: sub)
                        }
                    }
                }
                Text("通过 dsh-image-gen 插件在固定端口监听 OAuth 回环（ChatGPT 1455 / Grok 56121 / Google 51121），令牌由引擎宿主持有，绝不编造凭据。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let statusBanner {
                Section("状态") {
                    Text(statusBanner)
                        .font(.footnote)
                        .foregroundStyle(statusIsError ? DSTheme3.dangerCrimson : DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle("智能体生图")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadFields(for: selectedKeyedProvider)
            Task {
                await store.refreshKeyStates()
                await store.refreshAccounts()
                await store.refreshStudio()
            }
        }
    }

    private func runTest(for provider: ImageGenProvider) async {
        probing = true
        statusBanner = nil
        switch await store.test(provider) {
        case .ok:
            statusBanner = "\(provider.title) 连接成功（/plugins/dsh-image-gen/test）"
            statusIsError = false
        case .failed(let reason):
            statusBanner = reason
            statusIsError = true
        case .models:
            break
        }
        probing = false
    }

    private func runModels(for provider: ImageGenProvider) async {
        probing = true
        statusBanner = nil
        switch await store.models(provider) {
        case .models(let list):
            fetchedModels = list
            statusBanner = "已拉取 \(list.count) 个可用生图模型"
            statusIsError = false
        case .failed(let reason):
            statusBanner = reason
            statusIsError = true
        case .ok:
            break
        }
        probing = false
    }

    @ViewBuilder
    private func subscriptionBadge(for provider: ImageGenProvider) -> some View {
        let state = store.accounts[provider]?.state ?? .unknown
        switch state {
        case .signedIn:
            Text(store.accounts[provider]?.email ?? "已登录")
                .font(.caption)
                .foregroundStyle(DSTheme3.activeTeal)
        case .signedOut:
            Text("未登录")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .unknown:
            Text("待检测")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func loadFields(for provider: ImageGenProvider) {
        let cfg = store.config(for: provider)
        baseURLInput = cfg.baseURL
        modelInput = cfg.model
        apiKeyInput = ""
        fetchedModels = []
    }
}

// MARK: - ComfyUI Settings & Workflow Detail

/// Ported from `fish-pocket/app/ImageGenSettings.swift:1122-1273`.
public struct ImageGenComfyPage: View {
    @ObservedObject var store: ImageGenStore
    @State private var loaded = false
    @State private var baseURL = ""
    @State private var workflows: [ImageGenWorkflow] = []
    @State private var active = ""
    @State private var timeoutText = "300"
    @State private var testing = false
    @State private var statusText: String?
    @State private var statusIsError = false

    public init(store: ImageGenStore = .shared) {
        self.store = store
    }

    public var body: some View {
        Form {
            Section {
                TextField("http://127.0.0.1:8188", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote.monospaced())
                HStack {
                    Text("生成超时（秒）")
                    Spacer()
                    TextField("300", text: $timeoutText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                }
            } header: {
                Text("服务地址与超时")
            } footer: {
                Text("由 dsh-image-gen 插件连接 ComfyUI；超时范围 1–3600 秒。")
            }

            Section {
                ForEach($workflows) { $workflow in
                    NavigationLink {
                        ImageGenWorkflowPage(workflow: $workflow, active: $active)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(workflow.name)
                                if !workflow.presetPrompt.isEmpty {
                                    Text("预设：\(workflow.presetPrompt)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if workflow.name == active {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(DSTheme3.brandAdaptive)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    let removed = offsets.map { workflows[$0].name }
                    workflows.remove(atOffsets: offsets)
                    if removed.contains(active) {
                        active = workflows.first?.name ?? ""
                    }
                }

                Button {
                    #if canImport(UIKit)
                    NativeDocumentPicker.present(contentTypes: [.json], allowsMultipleSelection: false) { urls in
                        guard let url = urls.first else { return }
                        importWorkflow(url)
                    }
                    #endif
                } label: {
                    Label("导入工作流（JSON）", systemImage: "plus")
                }
            } header: {
                Text("工作流（API Format）")
            } footer: {
                Text("从 ComfyUI 导出 API Format JSON，在提示词输入里写 {{prompt}}（支持 {{seed}} / {{width}} / {{height}} / {{image}}）。")
            }

            Section {
                Button {
                    Task { await testConnection() }
                } label: {
                    HStack(spacing: 8) {
                        if testing { ProgressView() }
                        Text(testing ? "检测中…" : "测试连接（经插件路由）")
                    }
                }
                .disabled(testing)
            } footer: {
                if let statusText {
                    Text(statusText)
                        .foregroundStyle(statusIsError ? DSTheme3.dangerCrimson : DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle(ImageGenProvider.comfyui.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(testing)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            baseURL = store.config(for: .comfyui).baseURL
            workflows = store.comfyuiWorkflows
            active = store.comfyuiActiveWorkflow.isEmpty ? (workflows.first?.name ?? "") : store.comfyuiActiveWorkflow
            timeoutText = String(store.comfyuiTimeoutSeconds)
        }
    }

    private func importWorkflow(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let json = String(data: data, encoding: .utf8) else {
            statusText = "无法读取该 JSON 文件。"
            statusIsError = true
            return
        }
        if let problem = ImageGenWorkflow.problem(json) {
            statusText = problem
            statusIsError = true
            return
        }
        let stem = url.deletingPathExtension().lastPathComponent
        let base = stem.isEmpty ? "workflow" : stem
        var name = base
        var idx = 2
        while workflows.contains(where: { $0.name == name }) {
            name = "\(base) (\(idx))"
            idx += 1
        }
        workflows.append(ImageGenWorkflow(name: name, json: json))
        if active.isEmpty { active = name }
        statusText = "已导入 \(name)，请点击右上角“保存”。"
        statusIsError = false
    }

    private func save() {
        let sec = Int(timeoutText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        if let err = store.saveComfyUISettings(
            baseURL: baseURL,
            workflows: workflows,
            activeName: active,
            timeoutSeconds: sec
        ) {
            statusText = err
            statusIsError = true
            return
        }
        workflows = store.comfyuiWorkflows
        active = store.comfyuiActiveWorkflow
        statusText = "已保存 ComfyUI 配置与 \(workflows.count) 份工作流。"
        statusIsError = false
        DSHaptics.notify(.success)
    }

    private func testConnection() async {
        testing = true
        statusText = nil
        switch await store.test(.comfyui) {
        case .ok:
            statusText = "连接成功（/plugins/dsh-image-gen/test）"
            statusIsError = false
        case .failed(let reason):
            statusText = reason
            statusIsError = true
        case .models:
            break
        }
        testing = false
    }
}

/// Ported from `fish-pocket/app/ImageGenSettings.swift:1277-1309`.
public struct ImageGenWorkflowPage: View {
    @Binding var workflow: ImageGenWorkflow
    @Binding var active: String

    public var body: some View {
        Form {
            Section("工作流信息") {
                TextField(
                    "工作流名称",
                    text: Binding(
                        get: { workflow.name },
                        set: { next in
                            if workflow.name == active { active = next }
                            workflow.name = next
                        }
                    )
                )
                Toggle(
                    "当前使用",
                    isOn: Binding(
                        get: { workflow.name == active },
                        set: { if $0 { active = workflow.name } }
                    )
                )
            }

            Section {
                TextField("留空则仅使用对话提示词", text: $workflow.presetPrompt, axis: .vertical)
                    .lineLimit(2...6)
            } header: {
                Text("预设提示词")
            } footer: {
                Text("每次调用会加在提示词前面。支持 {{prompt}}、{{seed}}、{{width}}、{{height}}、{{image}} 占位符。")
            }
        }
        .navigationTitle(workflow.name.isEmpty ? "工作流" : workflow.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Subscription OAuth Page (via `/plugins/dsh-image-gen/subscription-*`)

/// Ported from `fish-pocket/app/ImageGenSettings.swift:1317-1442`.
public struct ImageGenSubscriptionPage: View {
    public let provider: ImageGenProvider
    @ObservedObject var store: ImageGenStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var authURL: URL?
    @State private var busy = false
    @State private var testing = false
    @State private var statusText: String?
    @State private var statusIsError = false

    public init(provider: ImageGenProvider, store: ImageGenStore = .shared) {
        self.provider = provider
        self.store = store
    }

    private var account: ImageGenAccount {
        store.accounts[provider] ?? ImageGenAccount(state: .unknown)
    }

    private var waiting: Bool {
        store.pendingSignIns[provider] != nil
    }

    public var body: some View {
        Form {
            Section {
                HStack {
                    Text("账号")
                    Spacer()
                    switch account.state {
                    case .signedIn:
                        Text(account.email ?? "已登录")
                            .foregroundStyle(DSTheme3.activeTeal)
                    case .signedOut:
                        Text("未登录").foregroundStyle(.secondary)
                    case .unknown:
                        Text("状态未知").foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("模型")
                    Spacer()
                    Text(store.subscriptionModel(provider) ?? "—")
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let port = provider.subscriptionLoopbackPort {
                    HStack {
                        Text("插件回环端口")
                        Spacer()
                        Text("\(port)")
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("用订阅账号生图无需 API Key；OAuth 回环由 dsh-image-gen 插件在本地固定端口监听，登录在 App 内 Safari 完成。")
            }

            Section {
                if account.state == .signedIn {
                    Button("退出登录", role: .destructive) {
                        Task { await signOut() }
                    }
                    .disabled(busy)
                } else {
                    Button {
                        Task { await signIn() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy || waiting { ProgressView() }
                            Text(waiting ? "等待在网页里完成登录…" : "登录 \(provider.title)")
                        }
                    }
                    .disabled(busy)
                }

                Button {
                    Task { await test() }
                } label: {
                    HStack(spacing: 8) {
                        if testing { ProgressView() }
                        Text(testing ? "检测中…" : "测试连接")
                    }
                }
                .disabled(testing || busy)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let statusText {
                        Text(statusText)
                            .foregroundStyle(statusIsError ? DSTheme3.dangerCrimson : DSTheme3.activeTeal)
                    }
                    Text("登录在 App 内打开的 Safari 中完成，不会改动 API Key 或默认服务商。需要代理才能访问时，请先开启代理（推荐 TUN 模式）。")
                }
            }
        }
        .navigationTitle(provider.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            Task {
                await store.refreshAccounts()
                await store.refreshStudio()
            }
        }
        .task(id: waiting) {
            guard waiting else { return }
            await store.followSignIns()
        }
        .onChange(of: account.state) { state in
            if state == .signedIn, authURL != nil {
                authURL = nil
                statusText = "登录成功"
                statusIsError = false
                DSHaptics.notify(.success)
                Task { await store.refreshStudio() }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await store.refreshAccounts() }
            }
        }
        #if canImport(SafariServices) && canImport(UIKit)
        .sheet(
            isPresented: Binding(
                get: { authURL != nil },
                set: { shown in
                    if !shown {
                        authURL = nil
                        Task { await store.refreshAccounts() }
                    }
                }
            )
        ) {
            if let url = authURL {
                ImageGenSafariSheet(url: url)
                    .ignoresSafeArea()
            }
        }
        #endif
    }

    private func signIn() async {
        busy = true
        statusText = nil
        defer { busy = false }
        do {
            authURL = try await store.signIn(provider)
        } catch {
            statusText = error.localizedDescription
            statusIsError = true
        }
    }

    private func signOut() async {
        busy = true
        defer { busy = false }
        do {
            try await store.signOut(provider)
            statusText = nil
            statusIsError = false
        } catch {
            statusText = error.localizedDescription
            statusIsError = true
        }
    }

    private func test() async {
        testing = true
        statusText = nil
        switch await store.test(provider) {
        case .ok:
            statusText = "连接成功"
            statusIsError = false
        case .failed(let reason):
            statusText = reason
            statusIsError = true
        case .models:
            break
        }
        testing = false
    }
}

#if canImport(SafariServices) && canImport(UIKit)
private struct ImageGenSafariSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#endif
