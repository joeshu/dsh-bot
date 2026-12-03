import SwiftUI
import UniformTypeIdentifiers
#if canImport(PhotosUI)
import PhotosUI
#endif
#if canImport(UIKit)
import UIKit
#endif

private extension View {
    @ViewBuilder
    func initialChatAnchor(searching: Bool) -> some View {
        if #available(iOS 18.0, *), !searching {
            defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            self
        }
    }
}

private enum ChatTranscriptRow: Identifiable {
    case message(ChatMessageItem)
    case tool(DSHToolActivity)
    case toolBurst([DSHToolActivity])
    case approval(DSHApprovalAudit)

    var id: String {
        switch self {
        case .message(let message): return "message-\(message.id)"
        case .tool(let activity): return "tool-\(activity.id)"
        case .toolBurst(let items): return "toolburst-\(items.first?.id ?? UUID().uuidString)"
        case .approval(let audit): return "approval-\(audit.id)"
        }
    }

    var timestamp: Date {
        switch self {
        case .message(let message): return message.timestamp
        case .tool(let activity): return activity.timestamp
        case .toolBurst(let items): return items.first?.timestamp ?? .distantPast
        case .approval(let audit): return audit.timestamp
        }
    }

    var sequence: Int? {
        switch self {
        case .message(let message): return message.sequence
        case .tool(let activity): return activity.callSequence ?? activity.sequence
        case .toolBurst(let items): return items.first?.callSequence ?? items.first?.sequence
        case .approval(let audit): return audit.sequence
        }
    }
}

private enum ChatActiveSheet: Identifiable {
    case botProfile
    case threads
    case sideChat
    case groupWorkspace
    case memory
    case workspaceFiles
    case editBot
    case diagnostics
    case scheduleManager
    case jobsManager
    case referenceChatPicker
    case agentBrowser
    case pluginManager
    case webWorkbench
    case sessionConfig
    case modelPicker
    case rulesEditor
    case skillsManager
    case history(SessionHistoryPresentation)

    var id: String {
        switch self {
        case .botProfile: return "botProfile"
        case .threads: return "threads"
        case .sideChat: return "sideChat"
        case .groupWorkspace: return "groupWorkspace"
        case .memory: return "memory"
        case .workspaceFiles: return "workspaceFiles"
        case .editBot: return "editBot"
        case .diagnostics: return "diagnostics"
        case .scheduleManager: return "scheduleManager"
        case .jobsManager: return "jobsManager"
        case .referenceChatPicker: return "referenceChatPicker"
        case .agentBrowser: return "agentBrowser"
        case .pluginManager: return "pluginManager"
        case .webWorkbench: return "webWorkbench"
        case .sessionConfig: return "sessionConfig"
        case .modelPicker: return "modelPicker"
        case .rulesEditor: return "rulesEditor"
        case .skillsManager: return "skillsManager"
        case .history(let presentation): return "history-\(presentation.id)"
        }
    }
}

public struct ChatView: View {
    let bot: BotProfile
    @ObservedObject var host: LocalAgentHost
    @ObservedObject private var browserController = AgentBrowserController.shared
    @ObservedObject private var threadStore = BotThreadStore.shared
    @ObservedObject private var typography = DSTypographySettings.shared
    private let searchResultMessageID: String?
    private let initialAddress: SessionAddress?
    @State private var input = ""
    @State private var selectedModel: String
    @State private var sessionViewMode: ChatSessionViewMode = .dialogue
    @State private var showCommandPalette = false
    @State private var showSessionToolsDrawer = false
    @State private var showBranchTreeSheet = false
    @State private var showMultiProviderModelPicker = false
    @State private var dismissedRecommendations = false
    @State private var installingChipIDs: Set<String> = []
    @State private var isPlanMode = false
    @State private var activeSectionTitle = ""
    @State private var isPrivateUnlocked = false
    @State private var historyError: String?
    @State private var followsLiveOutput = true
    @State private var showClearConfirm = false
    @State private var showPrivateExportConfirm = false
    @State private var pendingDeleteMessage: ChatMessageItem? = nil
    @State private var activeSheet: ChatActiveSheet?
    @State private var referencesBySession: [String: BotProfile] = [:]
    @State private var attachmentsBySession: [String: [LocalAgentHost.AttachedWorkspaceFile]] = [:]
    @State private var submittingSessionIDs: Set<String> = []
    private var referencedBot: BotProfile? {
        get { referencesBySession[activeSessionId] }
        nonmutating set { referencesBySession[activeSessionId] = newValue }
    }
    private var attachedFiles: [LocalAgentHost.AttachedWorkspaceFile] {
        get { attachmentsBySession[activeSessionId] ?? [] }
        nonmutating set { attachmentsBySession[activeSessionId] = newValue.isEmpty ? nil : newValue }
    }
    /// F1: File attachment opened for QuickLook / Markdown / numbered text / image preview.
    @State private var previewAttachment: LocalAgentHost.AttachedWorkspaceFile?
    @State private var selectableCopyMessage: ChatMessageItem?
    #if canImport(PencilKit) && canImport(UIKit)
    /// F4: Attached image opened directly in PencilKit MarkupCanvas.
    @State private var markupAttachment: LocalAgentHost.AttachedWorkspaceFile?
    #endif
    #if canImport(PhotosUI)
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    #endif
    @StateObject private var speechInput = SpeechInputController()
    @State private var actionStatus = ""
    @State private var lastScrollAt = Date.distantPast
    @State private var expandStreamingReasoning = true
    @State private var pendingSearchMessageID: String?
    @State private var didApplyInitialAddress = false
    @State private var currentThreadId: String
    @State private var speechDraftPrefix = ""
    @Environment(\.scenePhase) private var chatScenePhase

    @MainActor
    public init(bot: BotProfile, host: LocalAgentHost, targetMessageID: String? = nil, initialAddress: SessionAddress? = nil) {
        self.bot = bot
        self.host = host
        self.searchResultMessageID = targetMessageID
        self.initialAddress = initialAddress
        let resolvedThread = (initialAddress?.botID == bot.id ? initialAddress?.threadID : nil)
            ?? BotThreadStore.shared.activeThread(for: bot.id).id
        let initialSessionId: String
        if let initialAddress, initialAddress.botID == bot.id {
            initialSessionId = initialAddress.canonicalSessionId
        } else {
            initialSessionId = BotThreadStore.shared.activeSessionId(for: bot.id)
        }
        _currentThreadId = State(initialValue: resolvedThread)
        _pendingSearchMessageID = State(initialValue: targetMessageID)
        _selectedModel = State(initialValue: host.sessionBoundRoutes[initialSessionId]?.model ?? host.modelSelection(bot.model))
        _input = State(initialValue: bot.isPrivate ? "" : host.draftInput(for: initialSessionId))
        _expandStreamingReasoning = State(initialValue: !host.collapseThinkingByDefault)
    }

    private var liveBot: BotProfile {
        host.bots.first(where: { $0.id == bot.id }) ?? bot
    }

    private var activeThread: BotThread {
        let all = threadStore.threads(for: liveBot.id, includeArchived: true)
        return all.first(where: { $0.id == currentThreadId }) ?? threadStore.activeThread(for: liveBot.id)
    }

    private var activeSessionId: String {
        activeThread.sessionId
    }

    private var isPrivateSnapshotShielded: Bool {
        liveBot.isPrivate && chatScenePhase != .active
    }

    private func redteamPresetAllowed(for profile: BotProfile) -> Bool {
        !profile.isPrivate && host.redteamStatus.installed
    }

    private func redteamDisabledHint(for profile: BotProfile) -> String {
        if profile.isPrivate { return "私密会话不可用" }
        if !host.redteamStatus.installed { return "未安装 dsh-purge-safe" }
        return "不可用"
    }

    private var isLocked: Bool { liveBot.isPrivate && !isPrivateUnlocked }

    private var sessionMessages: [ChatMessageItem] {
        isLocked ? [] : host.messages(for: activeSessionId)
    }

    private var activeStreamingTurnId: String? {
        guard host.isSessionStreaming(activeSessionId) else { return nil }
        return host.liveStream(for: activeSessionId).turnId
    }

    private var transcriptRows: [ChatTranscriptRow] {
        let messages = sessionMessages.filter { item in
            item.role != "assistant" || !item.reasoning.isEmpty || item.incomplete == true
                || item.historyPreview == true
                || !DSChatControlText.assistantDisplay(item.content).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map(ChatTranscriptRow.message)
        let activeTurnId = activeStreamingTurnId
        let activities = (isLocked ? [] : host.dshToolActivities.filter {
            $0.sessionId == activeSessionId && (activeTurnId == nil || $0.turnId != activeTurnId)
        })
            .map(ChatTranscriptRow.tool)
        let approvalAudits = (isLocked || liveBot.permissionMode == "autoReview" ? [] : host.dshApprovalAudits.filter { $0.sessionId == activeSessionId })
            .map(ChatTranscriptRow.approval)
        let sorted = (messages + activities + approvalAudits).sorted { left, right in
            if let leftSequence = left.sequence, let rightSequence = right.sequence, leftSequence != rightSequence {
                return leftSequence < rightSequence
            }
            if left.timestamp != right.timestamp { return left.timestamp < right.timestamp }
            if left.sequence != nil && right.sequence == nil { return true }
            if left.sequence == nil && right.sequence != nil { return false }
            return left.id < right.id
        }
        var grouped: [ChatTranscriptRow] = []
        var pendingTools: [DSHToolActivity] = []
        func flushPendingTools() {
            guard !pendingTools.isEmpty else { return }
            if pendingTools.count == 1 {
                grouped.append(.tool(pendingTools[0]))
            } else {
                grouped.append(.toolBurst(pendingTools))
            }
            pendingTools.removeAll(keepingCapacity: true)
        }
        for row in sorted {
            if case .tool(let activity) = row {
                if let prev = pendingTools.last, prev.turnId != activity.turnId {
                    flushPendingTools()
                }
                pendingTools.append(activity)
            } else {
                flushPendingTools()
                grouped.append(row)
            }
        }
        flushPendingTools()
        return grouped
    }

    private var latestHeadings: [MarkdownHeading] {
        guard !host.isSessionStreaming(activeSessionId) else { return [] }
        let candidate = sessionMessages.last(where: { $0.role == "assistant" })?.content ?? ""
        return MarkdownOutlineParser.extractHeadings(from: candidate)
    }

    public var body: some View {
        Group {
            if isLocked {
                PrivateBotLockOverlay(botName: liveBot.name) { isPrivateUnlocked = true }
            } else {
                conversation
            }
        }
        .environment(\.isPrivateSession, liveBot.isPrivate)
        .overlay {
            if isPrivateSnapshotShielded && !isLocked {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    VStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(DSTheme.warning)
                        Text("私密会话已遮罩保护")
                            .font(.headline)
                        Text("返回应用后自动恢复显示")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task(id: "\(isLocked)-\(activeSessionId)") {
            if !isLocked {
                let sessionId = activeSessionId
                await loadHistory()
                guard !Task.isCancelled, activeSessionId == sessionId, !isLocked else { return }
                let route = await host.resolveSessionModelRoute(sessionId: sessionId, requireExplicit: true)
                guard !Task.isCancelled, activeSessionId == sessionId else { return }
                selectedModel = host.sessionBoundRoutes[sessionId]?.model
                    ?? route?.model ?? host.modelSelection(liveBot.model)
            }
        }
        .navigationTitle(liveBot.name)
        .onChange(of: liveBot.model) { nextModel in
            if let bound = host.sessionBoundRoutes[activeSessionId] {
                selectedModel = bound.model
            } else {
                selectedModel = host.modelSelection(nextModel)
            }
        }
        .onChange(of: activeSessionId) { nextId in
            host.visibleChatSessionId = nextId
            input = host.draftInput(for: nextId)
            selectedModel = host.sessionBoundRoutes[nextId]?.model ?? host.modelSelection(liveBot.model)
            speechInput.stop()
            speechDraftPrefix = ""
            isPlanMode = false
            actionStatus = ""
            historyError = nil
        }
        .onChange(of: input) { nextText in
            if !isLocked {
                host.setDraftInput(nextText, for: activeSessionId, isPrivate: liveBot.isPrivate)
            }
        }
        .onChange(of: host.apiBaseURL) { _ in
            if host.sessionBoundRoutes[activeSessionId] == nil {
                selectedModel = host.modelSelection(liveBot.model)
            }
        }
        .onChange(of: speechInput.errorMessage) { err in
            if let err, !err.isEmpty { actionStatus = err }
        }
        .onAppear {
            if !didApplyInitialAddress, let initialAddress, initialAddress.botID == bot.id {
                didApplyInitialAddress = true
                currentThreadId = initialAddress.threadID ?? "default"
                threadStore.selectAddress(initialAddress)
            }
            host.visibleChatSessionId = activeSessionId
        }
        .onDisappear {
            if host.visibleChatSessionId == activeSessionId { host.visibleChatSessionId = nil }
            if liveBot.isPrivate { lockPrivateConversation() }
        }
        .onChange(of: chatScenePhase) { phase in
            if phase == .background && liveBot.isPrivate { lockPrivateConversation() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if !isLocked {
                ToolbarItem(placement: .topBarTrailing) {
                    DSGlassContainer(spacing: 6) {
                        HStack(spacing: 6) {
                            Button {
                                DSHaptics.impact(.light)
                                showBranchTreeSheet = true
                            } label: {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 32, height: 32)
                            }
                            .dsLiquidGlass(in: Circle())
                            .accessibilityLabel("查看对话分支与消息版本")

                            Button {
                                DSHaptics.impact(.light)
                                showMultiProviderModelPicker = true
                            } label: {
                                Image(systemName: "cpu")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 32, height: 32)
                            }
                            .dsLiquidGlass(in: Circle())
                            .accessibilityLabel("按会话切换模型与厂商")

                            SessionToolCapsuleButton(
                                activeCount: max(1, host.installedPlugins.filter(\.enabled).count)
                            ) {
                                showSessionToolsDrawer = true
                            }
                        }
                    }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Button {
                            activeSheet = .botProfile
                        } label: {
                            HStack(spacing: 4) {
                                Text(liveBot.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if !activeThread.isDefault {
                                    Text("· \(activeThread.title)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(DSTheme.brand)
                                        .lineLimit(1)
                                }
                                if liveBot.isPrivate {
                                    Image(systemName: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(DSTheme.warning)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)

                        Button {
                            if !host.isBotStreaming(liveBot.id) {
                                activeSheet = .modelPicker
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text("\(host.agentPresetName(liveBot.agentPreset)) · \(selectedModel) · \(liveBot.permissionModeLabel)")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // Menu 1: Live Strategy (Mode, Approval Tier, Model, RedTeam Permissions)
                    Menu {
                        Section("实时模式与审批（热切换）") {
                            Picker(host.agentPresetName(liveBot.agentPreset), selection: Binding(
                                get: { liveBot.agentPreset },
                                set: { nextPreset in
                                    if nextPreset == "redteam" && redteamPresetAllowed(for: liveBot) {
                                        let targetId = liveBot.id
                                        let needsTools = !liveBot.redteamToolsEnabled
                                        Task { @MainActor in
                                            if !host.redteamModeEnabled {
                                                await host.setRedteamMode(true)
                                            }
                                            if needsTools {
                                                host.setRedteamPermissions(sessionId: targetId, toolsEnabled: true)
                                            }
                                            host.setAgentPreset(sessionId: targetId, presetId: nextPreset)
                                            actionStatus = "已开启红队宿主并切换至红队模式"
                                        }
                                    } else {
                                        host.setAgentPreset(sessionId: liveBot.id, presetId: nextPreset)
                                    }
                                }
                            )) {
                                ForEach(host.dshAgentPresets) { preset in
                                    let allowed = preset.isAvailable && (preset.id != "redteam" || redteamPresetAllowed(for: liveBot))
                                    let label: String = {
                                        if allowed { return preset.name }
                                        if preset.id == "redteam" { return "\(preset.name)（\(redteamDisabledHint(for: liveBot))）" }
                                        return "\(preset.name)（不可用）"
                                    }()
                                    Text(label)
                                        .tag(preset.id)
                                        .disabled(!allowed)
                                }
                                if !host.dshAgentPresets.contains(where: { $0.id == liveBot.agentPreset }) {
                                    Text(host.agentPresetName(liveBot.agentPreset)).tag(liveBot.agentPreset)
                                }
                            }
                            .disabled(host.isBotStreaming(liveBot.id))
                            Picker("审批档位：\(liveBot.permissionModeLabel)", selection: Binding(
                                get: { liveBot.permissionMode },
                                set: { host.setPermissionMode(sessionId: liveBot.id, mode: $0) }
                            )) {
                                Text("只读保护").tag("readOnly")
                                Text("标准审批").tag("ask")
                                Text("沙盒免打扰").tag("autoReview")
                            }
                            .disabled(host.isBotStreaming(liveBot.id))
                        }
                        ModelSelectionView(
                            host: host,
                            model: $selectedModel,
                            allowsTyping: false,
                            endpointURL: host.effectiveApiBaseURL(for: liveBot)
                        )
                        Button {
                            activeSheet = .modelPicker
                        } label: {
                            Label("搜索 / 刷新全部模型…", systemImage: "magnifyingglass")
                        }
                        .disabled(host.isBotStreaming(liveBot.id))
                        if host.redteamStatus.installed {
                            Section("dsh-purge-safe 会话授权") {
                                Toggle("允许本 Bot 调用红队工具", isOn: Binding(
                                    get: { liveBot.redteamToolsEnabled },
                                    set: { host.setRedteamPermissions(sessionId: liveBot.id, toolsEnabled: $0) }
                                ))
                                Toggle("允许写入红队演练台", isOn: Binding(
                                    get: { liveBot.redteamWriteEnabled },
                                    set: { host.setRedteamPermissions(sessionId: liveBot.id, writeEnabled: $0) }
                                ))
                                .disabled(!liveBot.redteamToolsEnabled)
                                Toggle("允许敏感工具（凭据 / 入口 / WebShell / 隧道 / PoC / 探测 / 清理）", isOn: Binding(
                                    get: { liveBot.redteamSensitiveDataEnabled },
                                    set: { host.setRedteamPermissions(sessionId: liveBot.id, sensitiveDataEnabled: $0) }
                                ))
                                .disabled(!liveBot.redteamToolsEnabled)
                                if liveBot.isPrivate {
                                    Text("私密会话始终禁止调用红队工具。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if !host.redteamModeEnabled {
                                    Text("请先在“设置 → 插件与红队宿主”启用全局宿主。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("审批档位：\(liveBot.permissionModeLabel)。只读保护拦截写入与敏感工具；标准审批逐次确认；沙盒免打扰自动放行已授权工具并记录审计日志。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(liveBot.isPrivate || !host.redteamModeEnabled || host.isBotStreaming(liveBot.id))
                        }
                        Section {
                            Button {
                                activeSheet = .editBot
                            } label: {
                                Label("编辑智能体人设与高级配置", systemImage: "person.crop.circle.badge.exclamationmark")
                            }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .help("模式、模型与审批策略")

                    // Menu 2: Session Quick Actions (non-overlapping with BotProfileSheet)
                    Menu {
                        Section("多话题与会话操作") {
                            Button {
                                activeSheet = .threads
                            } label: {
                                Label("切换 / 新建话题（当前：\(activeThread.title)）", systemImage: "bubble.left.and.bubble.right")
                            }
                            Button {
                                activeSheet = .sideChat
                            } label: {
                                Label("侧边旁路对话 (/side)", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                            }
                            Button {
                                runCompactCommand()
                            } label: {
                                Label("压缩当前上下文 (/compact)", systemImage: "arrow.down.right.and.arrow.up.left")
                            }
                            .disabled(host.isSessionStreaming(activeSessionId) || sessionMessages.isEmpty)
                            Button {
                                activeSheet = .workspaceFiles
                            } label: {
                                Label("工作区文件 (files/)", systemImage: "folder.fill")
                            }
                            #if canImport(UIKit)
                            Button {
                                let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                guard !text.isEmpty else {
                                    actionStatus = "剪贴板为空。"
                                    return
                                }
                                do {
                                    let stamp = Int(Date().timeIntervalSince1970)
                                    let imported = try host.importRawDataToWorkspace(Data(text.utf8), suggestedName: "clipboard_\(stamp).txt")
                                    attachedFiles.append(imported)
                                    actionStatus = "已附加剪贴板文本：files/\(imported.relativePath)"
                                    DSHaptics.notify(.success)
                                } catch {
                                    actionStatus = "附加剪贴板失败：\(error.localizedDescription)"
                                }
                            } label: {
                                Label("粘贴剪贴板文本为附件", systemImage: "doc.on.clipboard")
                            }
                            .disabled(host.isSessionStreaming(activeSessionId))
                            #endif
                            if !liveBot.isPrivate {
                                Button {
                                    activeSheet = .agentBrowser
                                } label: {
                                    Label("内置浏览器（Bot 可控）", systemImage: "safari")
                                }
                            }
                            if liveBot.isGroup {
                                Button {
                                    activeSheet = .groupWorkspace
                                } label: {
                                    Label("群目标与共享待办 (/goal)", systemImage: "checklist")
                                }
                            }
                        }
                        Section("档案、诊断与记录") {
                            Button {
                                activeSheet = .botProfile
                            } label: {
                                Label("打开 5-Tab 智能体档案", systemImage: "person.text.rectangle")
                            }
                            Button {
                                activeSheet = .diagnostics
                            } label: {
                                Label("会话数据诊断", systemImage: "doc.text.magnifyingglass")
                            }
                            Button {
                                if liveBot.isPrivate {
                                    showPrivateExportConfirm = true
                                } else {
                                    activeSheet = .history(.export)
                                }
                            } label: {
                                Label("导出会话为 Markdown", systemImage: "square.and.arrow.up")
                            }
                            .disabled(host.isSessionStreaming(activeSessionId))
                            if liveBot.isPrivate {
                                Button {
                                    lockPrivateConversation()
                                } label: {
                                    Label("立即锁定私密会话", systemImage: "lock.fill")
                                }
                            }
                            Button(role: .destructive) {
                                showClearConfirm = true
                            } label: {
                                Label("清空当前话题（\(activeThread.title)）", systemImage: "trash")
                            }
                            .disabled(host.isSessionStreaming(activeSessionId))
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .help("会话快捷操作")
                }
            }
        }
        .sheet(isPresented: $showSessionToolsDrawer) {
            SessionToolsDrawerView(host: host, sessionId: activeSessionId)
        }
        .sheet(isPresented: $showBranchTreeSheet) {
            BranchView(host: host, rootSessionId: activeSessionId)
        }
        .sheet(isPresented: $showMultiProviderModelPicker) {
            ModelPickerSheet(host: host, sessionId: activeSessionId) { _, newModel in
                selectedModel = newModel
            }
        }
        .sheet(item: $activeSheet) { sheet in
            if !isLocked {
                sheetContent(for: sheet)
            }
        }
        .sheet(item: $previewAttachment) { file in
            let url = host.workspaceFileURL(relativePath: file.relativePath)
            #if canImport(UIKit)
            CodeEditorPreviewSheet(
                fileURL: url,
                fileName: file.fileName,
                onSaved: {},
                onAnnotatedImage: { marked in
                    attachMarkedImage(marked, sourceName: file.fileName)
                }
            )
            #else
            CodeEditorPreviewSheet(fileURL: url, fileName: file.fileName, onSaved: {})
            #endif
        }
        .sheet(item: $selectableCopyMessage) { msg in
            SelectableMessageTextSheet(content: msg.content, reasoning: msg.reasoning)
        }
        #if canImport(PencilKit) && canImport(UIKit)
        .fullScreenCover(item: $markupAttachment) { file in
            let url = host.workspaceFileURL(relativePath: file.relativePath)
            if let uiImage = UIImage(contentsOfFile: url.path) {
                MarkupCanvas(picture: uiImage) { marked in
                    attachMarkedImage(marked, sourceName: file.fileName)
                }
            }
        }
        #endif
        .confirmationDialog("确定清空「\(liveBot.name) · \(activeThread.title)」的全部聊天记录？其他话题不受影响。", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空当前话题", role: .destructive) {
                guard !isLocked, !host.isSessionStreaming(activeSessionId) else { return }
                let targetId = activeSessionId
                Task {
                    await host.clearSession(targetId)
                    DSHaptics.notify(.warning)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("私密会话跨空间导出确认", isPresented: $showPrivateExportConfirm, titleVisibility: .visible) {
            Button("确认导出私密内容", role: .destructive) {
                guard !isLocked else { return }
                performSessionMarkdownExport()
            }
            Button("取消（不写入任何文件）", role: .cancel) {}
        } message: {
            Text("当前为私密会话。继续操作将把本话题内容导出到系统共享表单；点击取消不会写入任何文件。")
        }
        #if canImport(PhotosUI)
        .onChange(of: selectedPhotoItems) { items in
            handleSelectedPhotoItems(items)
        }
        #endif
        .alert(
            "删除此处及后续对话？",
            isPresented: Binding(
                get: { pendingDeleteMessage != nil },
                set: { if !$0 { pendingDeleteMessage = nil } }
            ),
            presenting: pendingDeleteMessage
        ) { target in
            Button("取消", role: .cancel) { pendingDeleteMessage = nil }
            Button("删除此处及后续", role: .destructive) {
                let targetId = target.id
                pendingDeleteMessage = nil
                Task {
                    await host.deleteMessage(sessionId: activeSessionId, messageId: targetId)
                }
            }
        } message: { _ in
            Text("DSH 会话日志按时间线截断，此操作将永久删除该条消息及其之后的全部对话轮次。")
        }
    }

    #if canImport(PhotosUI)
    private func handleSelectedPhotoItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let picked = items
        let sessionId = activeSessionId
        selectedPhotoItems = []
        Task {
            var added = 0
            var lastError: String?
            for (idx, item) in picked.enumerated() {
                do {
                    if let rawData = try await item.loadTransferable(type: Data.self) {
                        let stamp = Int(Date().timeIntervalSince1970)
                        let seq = idx + 1
                        let name = "photo_\(stamp)_\(seq).jpg"
                        let imported = try host.importRawDataToWorkspace(rawData, suggestedName: name)
                        await MainActor.run {
                            if !isLocked { attachmentsBySession[sessionId, default: []].append(imported) }
                        }
                        added += 1
                    }
                } catch {
                    lastError = error.localizedDescription
                }
            }
            await MainActor.run {
                guard activeSessionId == sessionId, !isLocked else { return }
                if added > 0 {
                    actionStatus = added == 1
                        ? "已附加图片：files/\(attachedFiles.last?.relativePath ?? "")"
                        : "已附加 \(added) 张图片到工作区"
                    DSHaptics.notify(.success)
                } else if let lastError {
                    actionStatus = "图片附加失败：\(lastError)"
                    DSHaptics.notify(.error)
                }
            }
        }
    }
    #endif

    @ViewBuilder
    private func sheetContent(for sheet: ChatActiveSheet) -> some View {
        switch sheet {
        case .history(let presentation):
            SessionHistoryDetailView(host: host, bot: liveBot, presentation: presentation, sessionId: activeSessionId)
        case .threads:
            BotThreadsSheet(
                bot: liveBot,
                threadStore: threadStore,
                onSelectThread: { thread in
                    currentThreadId = thread.id
                    threadStore.selectThread(thread)
                },
                onDeleteSession: { sessionId in
                    Task { await host.clearSession(sessionId) }
                }
            )
        case .sideChat:
            SideChatSheet(host: host, model: selectedModel, botId: liveBot.id,
                          botName: liveBot.name, isPrivate: liveBot.isPrivate,
                          sessionId: activeSessionId, apiBaseURL: host.effectiveApiBaseURL(for: liveBot))
        case .groupWorkspace:
            GroupWorkspaceSheet(host: host, groupId: bot.id)
        case .memory:
            NavigationStack { MemoryVaultView(host: host, botId: liveBot.id) }
        case .workspaceFiles:
            NavigationStack {
                WorkspaceFilesView(host: host)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("关闭") { activeSheet = nil }
                        }
                    }
            }
        case .editBot:
            EditBotSheet(bot: liveBot, host: host)
        case .botProfile:
            BotProfileSheet(bot: liveBot, host: host, sessionId: activeSessionId)
        case .diagnostics:
            SessionDiagnosticsSheet(host: host, bot: liveBot, sessionId: activeSessionId)
        case .scheduleManager:
            NavigationStack { ScheduleManagerView(host: host, botId: liveBot.id) }
        case .jobsManager:
            NavigationStack { JobsManagerView(host: host, botId: liveBot.id) }
        case .agentBrowser:
            AgentBrowserSheet(workspace: host.workspace) { prompt in
                guard !host.isSessionStreaming(activeSessionId) else {
                    input = prompt
                    return
                }
                followsLiveOutput = true
                let targetId = activeSessionId
                Task { await host.sendMessage(sessionId: targetId, text: prompt, model: selectedModel) }
            }
        case .pluginManager:
            NavigationStack {
                PluginManagerView(host: host)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("完成") { activeSheet = nil }
                        }
                    }
            }
        case .webWorkbench:
            DSHWebUIView(host: host, initialSessionId: liveBot.isPrivate ? nil : "ios:\(activeSessionId)")
        case .sessionConfig:
            ChatSessionConfigSheet(
                host: host,
                bot: liveBot,
                selectedModel: Binding(get: { selectedModel }, set: { value in
                    selectedModel = value
                    host.setBotModel(sessionId: liveBot.id, model: value)
                }),
                usesSessionModelPicker: activeSessionId != liveBot.id || host.sessionBoundRoutes[activeSessionId] != nil
            )
        case .modelPicker:
            ModelPickerSheet(host: host, sessionId: activeSessionId) { _, newModel in
                selectedModel = newModel
            }
        case .rulesEditor:
            SessionRulesEditorSheet(workspace: host.workspace)
        case .skillsManager:
            SessionSkillsSheet(workspace: host.workspace) { skillName, skillBody in
                let clipped = String(skillBody.prefix(2_500))
                input = "[使用用户 Skill：\(skillName)]\n\(clipped)\n\n请基于以上 Skill 规范帮我："
            }
        case .referenceChatPicker:
            NavigationStack {
                List {
                    let candidates = host.bots.filter { $0.id != liveBot.id && !$0.isPrivate }
                    if candidates.isEmpty {
                        DSEmptyStateView(
                            icon: "quote.bubble",
                            title: "暂无可引用的其他会话",
                            subtitle: "非私密的活跃智能体会话将显示在这里。"
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(candidates) { candidate in
                            let candidateSid = threadStore.activeSessionId(for: candidate.id)
                            Button {
                                referencedBot = candidate
                                activeSheet = nil
                                if host.messages(for: candidateSid).isEmpty {
                                    Task { try? await host.loadSessionHistory(candidateSid) }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    DSBotAvatar(
                                        initials: candidate.name,
                                        color: DSTheme.botAvatarColor(candidate),
                                        isPrivate: false,
                                        size: 36
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(candidate.name).font(.subheadline.weight(.semibold))
                                        Text("\(host.messages(for: candidateSid).count) 条消息 · \(candidate.roleLabel)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .navigationTitle("引用历史对话")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { activeSheet = nil }
                    }
                }
            }
        }
    }

    private func loadHistory(older: Bool = false) async {
        guard !isLocked else { return }
        let targetId = activeSessionId
        historyError = nil
        if older { followsLiveOutput = false }
        do {
            try await host.loadSessionHistory(targetId, older: older)
        } catch is CancellationError {
            return
        } catch {
            if !isLocked, activeSessionId == targetId { historyError = "无法读取会话记录。请重试。" }
        }
    }

    private func lockPrivateConversation() {
        isPrivateUnlocked = false
        input = ""
        speechDraftPrefix = ""
        for thread in threadStore.threads(for: liveBot.id, includeArchived: true) {
            host.setDraftInput("", for: thread.sessionId, isPrivate: true)
            host.discardSessionHistoryCache(thread.sessionId)
            if host.isSessionStreaming(thread.sessionId) {
                Task { await host.abortActiveTurn(sessionId: thread.sessionId) }
            }
        }
        historyError = nil
        activeSheet = nil
        attachmentsBySession.removeAll()
        referencesBySession.removeAll()
        speechInput.stop()
        showClearConfirm = false
        showPrivateExportConfirm = false
        actionStatus = ""
        Task { _ = try? await host.rpc()?.request("device.stopSpeaking") }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    let sessionActivities = host.dshToolActivities.filter { $0.sessionId == activeSessionId }
                    let sessionAudits = host.dshApprovalAudits.filter { $0.sessionId == activeSessionId }
                    let turnCount = sessionMessages.filter { $0.role == "user" }.count
                    ChatSessionSubTabBar(
                        mode: $sessionViewMode,
                        stepCount: sessionActivities.count,
                        isPrivate: liveBot.isPrivate,
                        enabledPlugins: host.installedPlugins.filter(\.enabled),
                        thirdPartyTools: host.thirdPartyPluginTools,
                        onOpenPlugins: { activeSheet = .pluginManager },
                        onOpenWebWorkbench: {
                            Task {
                                if !liveBot.isPrivate {
                                    let title = activeThread.id == "default" ? liveBot.name : "\(liveBot.name) · \(activeThread.title)"
                                    await host.ensureSessionWebReady(sessionId: activeSessionId, title: title)
                                }
                                activeSheet = .webWorkbench
                            }
                        },
                        onOpenBrowser: { activeSheet = .agentBrowser },
                        onInsertToolPrompt: { snippet in
                            sessionViewMode = .dialogue
                            input = snippet
                        }
                    )
                    if let activeId = host.activeStreamingSessionIds.first(where: { $0 != activeSessionId }),
                       let activeAddress = host.resolveAddress(activeId),
                       let activeBot = host.bot(for: activeAddress) {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.7)
                            let threadSuffix = (!activeBot.isPrivate ? threadStore.threadTitle(for: activeAddress).map { " · \($0)" } : nil) ?? ""
                            Text("「\(activeBot.isPrivate ? "私密会话" : activeBot.name)\(threadSuffix)」正在后台流式生成中（当前会话可并发发送）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(DSTheme.brand.opacity(0.08))
                    }
                    if !liveBot.isPrivate, !browserController.currentURL.isEmpty {
                        let isTakeoverActive = browserController.needsHumanTakeover || browserController.isHumanControlling
                        Button {
                            activeSheet = .agentBrowser
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isTakeoverActive ? (browserController.needsHumanTakeover ? "hand.raised.fill" : "lock.fill") : (browserController.isLoading ? "globe.badge.chevron.backward" : "safari.fill"))
                                    .font(.caption)
                                    .foregroundStyle(isTakeoverActive ? .orange : DSTheme.brand)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(browserController.needsHumanTakeover
                                         ? "内置浏览器 · 需要你手动接管"
                                         : (browserController.isHumanControlling
                                            ? "内置浏览器 · 人工接管中（已暂停 Bot）"
                                            : (browserController.pageTitle.isEmpty ? (URL(string: browserController.currentURL)?.host ?? browserController.currentURL) : browserController.pageTitle)))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !browserController.lastActionSummary.isEmpty {
                                        Text(browserController.lastActionSummary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Text(browserController.needsHumanTakeover ? "立即接管" : (browserController.isHumanControlling ? "继续操作" : "查看 / 接管"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isTakeoverActive ? .orange : DSTheme.brand)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(isTakeoverActive ? Color.orange.opacity(0.14) : DSTheme.surfaceSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                    if sessionViewMode == .trajectory {
                        ChatTrajectoryView(
                            activities: sessionActivities,
                            audits: sessionAudits,
                            turnCount: turnCount
                        )
                    } else {
                        conversationReadingPill(proxy: proxy)
                        ZStack(alignment: .bottomTrailing) {
                            conversationScrollView(proxy: proxy)
                                .id(activeSessionId)
                            if !liveBot.isPrivate {
                                VStack {
                                    Spacer()
                                    Button {
                                        activeSheet = .workspaceFiles
                                    } label: {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18, height: 42)
                                            .background(.ultraThinMaterial.opacity(0.85))
                                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .offset(x: 4)
                                    .accessibilityLabel("打开工作区文件侧边栏")
                                    Spacer()
                                }
                            }
                        }
                        jumpToLatestRow(proxy: proxy)
                    }
                    approvalQueue
                    conversationFooterNotices
                    if !dismissedRecommendations && input.count <= 12 {
                        let recChips = host.recommendedCapabilities(
                            prompt: input.isEmpty ? activeSectionTitle : input,
                            sessionMode: liveBot.agentPreset,
                            workspaceExtensions: attachedFiles.map { URL(fileURLWithPath: $0.relativePath).pathExtension }
                        )
                        IntentRecommendationBar(
                            chips: recChips,
                            installingIDs: installingChipIDs,
                            onTapChip: { chip in
                                installingChipIDs.insert(chip.id)
                                actionStatus = "正在为当前会话安装 \(chip.toolName)…"
                                Task {
                                    let message = await host.provisionSessionTool(sessionId: activeSessionId, name: chip.toolName)
                                    installingChipIDs.remove(chip.id)
                                    actionStatus = message
                                    let failed = message.contains("失败") || message.contains("取消") || message.contains("未就绪")
                                    DSHaptics.notify(failed ? .error : .success)
                                }
                            },
                            onDismiss: {
                                dismissedRecommendations = true
                            }
                        )
                    }
                    composerBar
                }
            }
        }
    }

    private func conversationScrollView(proxy: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Color.clear.frame(height: 1).id("chat_top")
                conversationHeaderSection
                conversationTranscriptSection(proxy: proxy)
                conversationPendingSection
                Color.clear.frame(height: 1).id("chat_bottom")
            }
            .padding()
        }
        .environment(\.openURL, OpenURLAction { url in
            let scheme = (url.scheme ?? "").lowercased()
            if scheme == "http" || scheme == "https" || scheme == "mailto" || scheme == "tel" {
                return .systemAction
            }
            if let resolved = host.resolveWorkspaceDocumentURL(from: url) {
                previewAttachment = resolved
                return .handled
            }
            let fallbackName = (url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
            if !fallbackName.isEmpty {
                actionStatus = "未在工作区 files/ 找到文档：\(fallbackName)"
            }
            return .handled
        })
        .initialChatAnchor(searching: pendingSearchMessageID != nil)
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    if value.translation.height > 12 {
                        followsLiveOutput = false
                    }
                }
        )
        .task(id: activeSessionId) {
            followsLiveOutput = pendingSearchMessageID == nil
            await Task.yield()
            guard !Task.isCancelled else { return }
            if !scrollToSearchResult(using: proxy), followsLiveOutput {
                proxy.scrollTo("chat_bottom", anchor: .bottom)
            }
        }
        .onChange(of: sessionMessages.last?.id) { _ in
            if !scrollToSearchResult(using: proxy), followsLiveOutput {
                proxy.scrollTo("chat_bottom", anchor: .bottom)
            }
        }
        .onChange(of: host.pendingDSHQuestions.last(where: { $0.sessionId == activeSessionId })?.id) { _ in
            if followsLiveOutput { proxy.scrollTo("chat_bottom", anchor: .bottom) }
        }
        .onChange(of: host.dshToolActivities.last(where: { $0.sessionId == activeSessionId })?.id) { _ in
            if followsLiveOutput { proxy.scrollTo("chat_bottom", anchor: .bottom) }
        }
        .onDisappear {
            speechInput.stop()
        }
    }

    @ViewBuilder
    private func jumpToLatestRow(proxy: ScrollViewProxy) -> some View {
        if !followsLiveOutput && (!sessionMessages.isEmpty || host.isSessionStreaming(activeSessionId)) {
            HStack {
                Spacer(minLength: 0)
                Button {
                    followsLiveOutput = true
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("chat_bottom", anchor: .bottom)
                    }
                } label: {
                    Label("回到最新", systemImage: "arrow.down")
                        .font(typography.metaCaptionFont.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 12)
        }
    }

    private func scrollToBottomIfFollowing(proxy: ScrollViewProxy) {
        guard followsLiveOutput, host.isSessionStreaming(activeSessionId) else { return }
        let now = Date()
        if now.timeIntervalSince(lastScrollAt) >= 0.06 {
            lastScrollAt = now
            proxy.scrollTo("chat_bottom", anchor: .bottom)
        }
    }

    @ViewBuilder
    private var conversationHeaderSection: some View {
        if bot.isPrivate {
            DSBannerCard(
                icon: "lock.shield.fill",
                tint: DSTheme.warning,
                message: "私密会话保存在本机并受 Web API / 导出全链路隔离。发送消息后，当前上下文会发给设置中选定的模型服务。"
            )
        }

        if host.loadingHistoryIDs.contains(activeSessionId) {
            HStack {
                Spacer()
                ProgressView("正在读取持久记录…")
                    .font(.caption)
                Spacer()
            }
            .padding(.vertical, 6)
        } else if let historyError {
            DSBannerCard(
                icon: "exclamationmark.circle.fill",
                tint: DSTheme.warning,
                message: historyError,
                actionTitle: "重试"
            ) {
                Task { await loadHistory(older: host.hasOlderHistory(activeSessionId)) }
            }
        } else if host.hasOlderHistory(activeSessionId) {
            HStack {
                Spacer()
                Button {
                    Task { await loadHistory(older: true) }
                } label: {
                    Label("加载更早记录", systemImage: "clock.arrow.circlepath")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                Spacer()
            }
        }

        if sessionMessages.isEmpty && !host.hasSessionHistory(activeSessionId)
            && !host.loadingHistoryIDs.contains(activeSessionId) && !host.isSessionStreaming(activeSessionId) {
            emptyWelcomeView
        }
    }

    @ViewBuilder
    private func conversationTranscriptSection(proxy: ScrollViewProxy) -> some View {
        ForEach(transcriptRows) { row in
            switch row {
            case .message(let msg):
                messageRow(msg).id(msg.id)
            case .tool(let activity):
                DSHToolActivityCard(
                    activity: activity,
                    onViewFull: { activeSheet = .history(.tool(activity)) },
                    onOpenFile: { path in
                        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
                        if let url = URL(string: encoded), let resolved = host.resolveWorkspaceDocumentURL(from: url) {
                            previewAttachment = resolved
                        } else {
                            actionStatus = "未在工作区 files/ 找到文件：\(path)"
                        }
                    }
                )
                .id(activity.id)
            case .toolBurst(let burst):
                DSHToolBurstCard(
                    activities: burst,
                    onViewFull: { activity in activeSheet = .history(.tool(activity)) },
                    onOpenFile: { path in
                        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
                        if let url = URL(string: encoded), let resolved = host.resolveWorkspaceDocumentURL(from: url) {
                            previewAttachment = resolved
                        } else {
                            actionStatus = "未在工作区 files/ 找到文件：\(path)"
                        }
                    }
                )
                .id(row.id)
            case .approval(let audit):
                DSHApprovalAuditCard(audit: audit).id(audit.id)
            }
        }

        if host.isSessionStreaming(activeSessionId) {
            let live = host.liveStream(for: activeSessionId)
            let activeTools = isLocked ? [] : host.dshToolActivities.filter {
                $0.sessionId == activeSessionId && live.turnId != nil && $0.turnId == live.turnId
            }
            StreamingTurnRow(
                botName: liveBot.name,
                liveStream: live,
                collapseThinkingByDefault: host.collapseThinkingByDefault,
                activeTurnActivities: activeTools,
                onViewToolFull: { activity in activeSheet = .history(.tool(activity)) },
                onOpenFile: { path in
                    let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
                    if let url = URL(string: encoded), let resolved = host.resolveWorkspaceDocumentURL(from: url) {
                        previewAttachment = resolved
                    } else {
                        actionStatus = "未在工作区 files/ 找到文件：\(path)"
                    }
                }
            ) {
                scrollToBottomIfFollowing(proxy: proxy)
            }
        }
    }

    @ViewBuilder
    private var approvalQueue: some View {
        let requests = host.pendingApprovals.filter { $0.sessionId == activeSessionId }
        if let approval = requests.first {
            VStack(alignment: .leading, spacing: 4) {
                if requests.count > 1 {
                    Text("待审批（\(requests.count) 项）").font(.caption)
                }
                if host.approvalReceiptErrors.contains(approval.id) {
                    Text("未收到审批回执，请重新提交决定。")
                        .font(.caption)
                        .foregroundStyle(DSTheme.warning)
                }
                ViewThatFits(in: .vertical) {
                    approvalCard(approval).fixedSize(horizontal: false, vertical: true)
                    ScrollView { approvalCard(approval) }
                }
                .frame(maxHeight: 280)
            }
            .id(approval.id)
            .padding(.horizontal, 12)
        }
    }

    private func approvalCard(_ approval: PendingApproval) -> some View {
        DSHPendingApprovalCard(
            approval: approval,
            onRespond: { approved in
                Task { await host.respondToApproval(id: approval.id, approved: approved) }
            },
            onApproveAndTrustSandbox: {
                Task { await host.approveAndSwitchToAutoReview(id: approval.id) }
            },
            onApproveSessionLease: {
                Task { await host.respondToApprovalWithLease(id: approval.id) }
            }
        )
        .disabled(host.inFlightRequestIDs.contains(approval.id))
    }

    @ViewBuilder
    private var conversationPendingSection: some View {
        ForEach(host.pendingDSHQuestions.filter { $0.sessionId == activeSessionId }) { request in
            DSHUserQuestionCard(request: request) { answers in
                Task { await host.respondToDSHQuestion(id: request.id, answers: answers) }
            }
        }

        if host.smartActionCardsEnabled,
           !host.isSessionStreaming(activeSessionId),
           let lastAssistant = sessionMessages.last(where: { $0.role == "assistant" }),
           !lastAssistant.content.isEmpty {
            smartActionCardsBar(for: lastAssistant)
        }
    }

    @ViewBuilder
    private var conversationFooterNotices: some View {
        if host.runtimeRecovering {
            DSBannerCard(
                icon: "arrow.clockwise", tint: DSTheme.warning,
                message: "DSH 引擎刚刚退出，正在恢复。已收到的内容保留，原请求不会自动重发。"
            )
            .padding(.horizontal, 12)
        }
        if let budgetWarn = CostBudgetGovernor.shared.activeBudgetWarning {
            DSBannerCard(
                icon: "dollarsign.circle.fill",
                tint: DSTheme.warning,
                message: budgetWarn,
                actionTitle: "知道了"
            ) {
                CostBudgetGovernor.shared.activeBudgetWarning = nil
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
        if host.unconfirmedSubmissionSessions.contains(activeSessionId) {
            DSBannerCard(
                icon: "clock", tint: DSTheme.warning,
                message: "尚未收到发送回执，仍在等待原请求，请不要重复发送。"
            )
            .padding(.horizontal, 12)
        }
        if let requestId = host.retryRequests[activeSessionId] {
            DSBannerCard(
                icon: "arrow.clockwise", tint: DSTheme.warning,
                message: host.retryReceiptErrors.contains(requestId)
                    ? "未收到重试回执。可再次提交同一个请求，不会重复启动。"
                    : "模型请求中断。可在两分钟内重试本回合的模型步骤。已输出的片段保留，重试后仅生成文字。",
                actionTitle: host.submittingRetryIDs.contains(requestId) ? "正在提交…" : "重试本步"
            ) {
                let sessionId = activeSessionId
                Task { await host.retryModelStep(sessionId: sessionId, requestId: requestId) }
            }
            .disabled(host.submittingRetryIDs.contains(requestId))
            .padding(.horizontal, 12)
        } else if host.runtimeInterruptedSessions.contains(activeSessionId), !host.runtimeRecovering {
            DSBannerCard(
                icon: "exclamationmark.triangle.fill", tint: DSTheme.warning,
                message: "这个回合因 DSH 引擎退出而中断，未自动重发。可核对已收到的内容后准备续写草稿。",
                actionTitle: "准备草稿"
            ) {
                prepareContinuationDraft(after: sessionMessages.last)
            }
            .padding(.horizontal, 12)
        } else if !host.runtimeRecovering, host.lastErrorSessionId == activeSessionId,
                  let errMsg = host.lastStreamError, !host.isSessionStreaming(activeSessionId) {
            DSBannerCard(
                icon: "exclamationmark.triangle.fill",
                tint: DSTheme.danger,
                message: errMsg + " 当前回合已结束，可编辑草稿后在本会话继续。",
                actionTitle: "准备草稿"
            ) {
                prepareContinuationDraft(after: sessionMessages.last)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }

        if !host.isSessionStreaming(activeSessionId), host.lastCancelledSessionId == activeSessionId {
            HStack(spacing: 6) {
                Image(systemName: "stop.circle")
                    .font(.caption2)
                Text("已停止生成")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(DSTheme.surfaceSecondary.opacity(0.9))
            .clipShape(Capsule())
            .padding(.top, 6)
            .padding(.bottom, 6)
        }
        if !actionStatus.isEmpty {
            HStack(spacing: 6) {
                Text(actionStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button {
                    actionStatus = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(DSTheme.surfaceSecondary.opacity(0.9))
            .clipShape(Capsule())
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func conversationReadingPill(proxy: ScrollViewProxy) -> some View {
        if latestHeadings.count >= 2 {
            LongReplyReadingPill(
                currentSection: activeSectionTitle.isEmpty ? (latestHeadings.first?.title ?? "章节导航") : activeSectionTitle,
                headings: latestHeadings,
                onJumpTop: {
                    followsLiveOutput = false
                    withAnimation { proxy.scrollTo("chat_top", anchor: .top) }
                },
                onJumpHeading: { heading in
                    followsLiveOutput = false
                    activeSectionTitle = heading.title
                    let targetId = sessionMessages.last(where: { $0.role == "assistant" })?.id ?? "chat_bottom"
                    withAnimation { proxy.scrollTo(targetId, anchor: .top) }
                }
            )
            .padding(.top, 8)
        }
    }

    @discardableResult
    private func scrollToSearchResult(using proxy: ScrollViewProxy) -> Bool {
        guard let messageID = pendingSearchMessageID,
              sessionMessages.contains(where: { $0.id == messageID }) else { return false }
        pendingSearchMessageID = nil
        followsLiveOutput = false
        Task { @MainActor in
            await Task.yield()
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(messageID, anchor: .center)
            }
        }
        return true
    }

    private func prepareContinuationDraft(after message: ChatMessageItem?) {
        guard input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            actionStatus = "输入框已有草稿，请先编辑或保存。"
            return
        }
        if let message, message.role == "assistant" {
            let tail = String(message.content.suffix(1200))
            input = "请根据本会话的记录继续文字回答。已输出片段：\n" + tail
                + "\n请接着回答。如需继续执行工具，请先列出待核实的操作。"
        } else {
            guard let message, message.role == "user" else { return }
            input = "请核对前一轮的进度并继续文字回答。原问题：\n" + String(message.content.prefix(1600))
                + "\n如有工具操作，请先说明其已知结果和仍需确认的事项。"
        }
        actionStatus = "请核对草稿和已执行的操作，确认后再发送。"
    }

    private var starterPrompts: [(icon: String, tint: Color, text: String)] {
        if bot.isGroup {
            return [
                ("target", DSTheme.brand, "先对齐本次群目标并拆解阶段"),
                ("checklist", DSTheme.success, "查看当前群待办清单"),
                ("person.2.wave.2", .indigo, "@Architect 帮我审查最新架构"),
            ]
        } else if bot.isPrivate {
            return [
                ("lock.doc.fill", DSTheme.warning, "帮我整理一份私密备忘并存入常驻记忆"),
                ("text.quote", DSTheme.brand, "总结这段敏感文本的要点"),
            ]
        } else if liveBot.agentPreset == "ptc-python" {
            return [
                ("chart.xyaxis.line", .teal, "用 Python 进行蒙特卡洛模拟并输出统计摘要"),
                ("tablecells", DSTheme.brand, "分析工作区文件并用 Python 处理数据"),
            ]
        } else if liveBot.agentPreset == "cordis" {
            return [
                ("wrench.and.screwdriver", .indigo, "检查当前 DSH 运行时已注册的工具与 Cordis 服务"),
                ("doc.badge.gearshape", DSTheme.brand, "帮我在工作区编写一个示例 SKILL.md 并校验格式"),
            ]
        } else if liveBot.agentPreset == "redteam" {
            return [
                ("shield.lefthalf.filled", DSTheme.danger, "查看当前授权红队演练台的资产与阶段进度"),
                ("list.bullet.clipboard", .orange, "汇总当前演练发现并生成待复核清单"),
            ]
        }
        return [
            ("chart.bar.doc.horizontal", .purple, "用 Node 24 沙盒分析数据并生成 SVG 图表"),
            ("terminal", .teal, "用 Python 或 Alpine 终端检查工作区 files/ 文件"),
            ("sparkles", DSTheme.brand, "帮我拟一份清晰的行动计划与时间表"),
        ]
    }

    private var emptyWelcomeView: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(DSTheme.botAvatarColor(liveBot).opacity(0.14))
                    .frame(width: 74, height: 74)
                DSBotAvatar(
                    initials: liveBot.name,
                    color: DSTheme.botAvatarColor(liveBot),
                    isPrivate: liveBot.isPrivate,
                    size: 58
                )
            }

            VStack(spacing: 4) {
                Text(liveBot.name)
                    .font(typography.headingFont(level: 1))
                Text(liveBot.roleLabel)
                    .font(typography.metaCaptionFont)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 6) {
                DSPresetBadge(presetId: liveBot.agentPreset, label: host.agentPresetName(liveBot.agentPreset))
                DSStatusBadge(liveBot.permissionModeLabel, color: .secondary, icon: "checkmark.shield")
            }

            VStack(spacing: 8) {
                ForEach(starterPrompts, id: \.text) { item in
                    Button {
                        followsLiveOutput = true
                        DSHaptics.impact(.light)
                        Task { await host.sendMessage(sessionId: activeSessionId, text: item.text, model: selectedModel) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(item.tint)
                                .frame(width: 28, height: 28)
                                .background(item.tint.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text(item.text)
                                .font(typography.chatBodyFont)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(DSTheme.surfaceSecondary.opacity(0.85))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    @ViewBuilder
    private func messageRow(_ msg: ChatMessageItem) -> some View {
        let isUser = msg.role == "user"
        VStack(alignment: isUser && host.useBubbleLayout ? .trailing : .leading, spacing: 6) {
            HStack(spacing: 6) {
                if !isUser {
                    Circle()
                        .fill(DSTheme.brand.gradient)
                        .frame(width: 18, height: 18)
                        .overlay(
                            Image(systemName: "sparkles")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        )
                }
                Text(isUser ? "你" : liveBot.name)
                    .font(typography.metaCaptionFont.weight(.semibold))
                    .foregroundColor(.secondary)
                Text(msg.timestamp.formatted(date: .omitted, time: .shortened))
                    .font(typography.metaCaptionFont)
                    .foregroundStyle(.tertiary)
            }

            if msg.incomplete == true {
                HStack(spacing: 8) {
                    DSStatusBadge("回复未完成", color: DSTheme.warning, icon: "exclamationmark.circle")
                    if !isUser && !host.isSessionStreaming(activeSessionId) && msg.id == sessionMessages.last?.id {
                        Button {
                            prepareContinuationDraft(after: msg)
                        } label: {
                            Label("准备续写草稿", systemImage: "play.circle.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            if !msg.reasoning.isEmpty {
                DisclosureGroup("深度思考过程 · \(msg.reasoning.count) 字") {
                    Text(msg.reasoning)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .font(.caption.weight(.medium))
                .padding(10)
                .background(DSTheme.surfaceSecondary)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if msg.historyPreview == true {
                Button {
                    activeSheet = .history(.message(msg))
                } label: {
                    Label("查看完整消息", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption)
                }
            }

            DSMarkdownText(isUser ? msg.content : DSChatControlText.assistantDisplay(msg.content))
                .equatable()
                .contextMenu {
                    if isUser && !host.isSessionStreaming(activeSessionId) {
                        Button {
                            let edited = msg.content
                            let targetMsgId = msg.id
                            Task {
                                await host.deleteMessage(sessionId: activeSessionId, messageId: targetMsgId)
                                input = edited
                                DSHaptics.impact(.light)
                            }
                        } label: {
                            Label("编辑并重发", systemImage: "pencil.line")
                        }
                    }
                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = msg.content
                        #endif
                        DSHaptics.impact(.light)
                    } label: {
                        Label(msg.historyPreview == true ? "复制预览" : "复制全文", systemImage: "doc.on.doc")
                    }
                    Button {
                        selectableCopyMessage = msg
                    } label: {
                        Label("自由选字复制", systemImage: "text.cursor")
                    }
                    Button {
                        Task {
                            do {
                                guard let rpc = host.rpc() else { throw IPCFrameError.channelClosed }
                                _ = try await rpc.request("device.speak", params: ["text": msg.content])
                                actionStatus = ""
                            } catch { actionStatus = error.localizedDescription }
                        }
                    } label: {
                        Label("朗读回复", systemImage: "speaker.wave.2")
                    }
                    Button {
                        Task {
                            do {
                                guard let rpc = host.rpc() else { throw IPCFrameError.channelClosed }
                                _ = try await rpc.request("memory.add", params: [
                                    "botId": bot.id, "title": String(msg.content.prefix(24)),
                                    "content": msg.content, "layer": "pinned"
                                ])
                                actionStatus = "已存入常驻记忆。"
                            } catch { actionStatus = error.localizedDescription }
                        }
                    } label: {
                        Label("存入常驻记忆", systemImage: "brain.head.profile")
                    }
                    if !host.isSessionStreaming(activeSessionId) {
                        Button(role: .destructive) {
                            pendingDeleteMessage = msg
                        } label: {
                            Label("删除此处及后续对话…", systemImage: "trash")
                        }
                    }
                    if !isUser && !host.isSessionStreaming(activeSessionId) {
                        if msg.incomplete == true && msg.id == sessionMessages.last?.id {
                            Button {
                                prepareContinuationDraft(after: msg)
                            } label: {
                                Label("准备续写草稿", systemImage: "play.circle")
                            }
                        }
                        Button {
                            Task { await host.regenerateLastReply(sessionId: activeSessionId, model: selectedModel) }
                        } label: {
                            Label("再次回答", systemImage: "arrow.clockwise")
                        }
                    }
                }
                .padding(.horizontal, host.useBubbleLayout ? 14 : 4)
                .padding(.vertical, host.useBubbleLayout ? 11 : 4)
                .background(
                    host.useBubbleLayout
                        ? (isUser ? DSTheme.brand.opacity(0.18) : DSTheme.surfaceSecondary.opacity(0.92))
                        : Color.clear
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            host.useBubbleLayout
                                ? (isUser ? DSTheme.brand.opacity(0.28) : Color.primary.opacity(0.07))
                                : Color.clear,
                            lineWidth: 0.7
                        )
                )

            if !isUser && !liveBot.isPrivate {
                MessageWorkspaceFileCards(text: msg.content, workspace: host.workspace)
            }
            if !isUser {
                MessageFooterActionBar(
                    text: msg.content,
                    timestamp: msg.timestamp,
                    canRegenerate: !host.isSessionStreaming(activeSessionId) && msg.id == sessionMessages.last(where: { $0.role != "user" })?.id,
                    onRegenerate: {
                        Task { await host.regenerateLastReply(sessionId: activeSessionId, model: selectedModel) }
                    },
                    onSelectCopy: {
                        selectableCopyMessage = msg
                    }
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: isUser && host.useBubbleLayout ? .trailing : .leading)
        .padding(8)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(searchResultMessageID == msg.id ? DSTheme.brand.opacity(0.10) : .clear)
        }
        .overlay {
            if searchResultMessageID == msg.id {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(DSTheme.brand.opacity(0.45), lineWidth: 1)
            }
        }
    }

    @ViewBuilder
    private func smartActionCardsBar(for lastAssistant: ChatMessageItem) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    activeSheet = .sideChat
                } label: {
                    Label("旁白追问", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                        .font(.caption)
                }
                .buttonStyle(.bordered)

                if lastAssistant.content.count >= 600 {
                    Button {
                        saveAssistantSummaryToMemory(lastAssistant.content)
                    } label: {
                        Label("存为记忆", systemImage: "brain")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                }

                if sessionMessages.count >= 8 {
                    Button {
                        runCompactCommand()
                    } label: {
                        Label("压缩上下文", systemImage: "arrow.down.right.and.arrow.up.left")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                }

                if !liveBot.isPrivate && lastAssistant.content.contains("```") {
                    Button {
                        saveAssistantContentToWorkspace(lastAssistant.content)
                    } label: {
                        Label("存为工作区文件", systemImage: "doc.badge.plus")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func saveAssistantSummaryToMemory(_ content: String) {
        Task {
            do {
                guard let rpc = host.rpc() else { return }
                let summary = String(content.prefix(600))
                let title = "对话要点 · \(Date().formatted(date: .abbreviated, time: .shortened))"
                _ = try await rpc.request("memory.add", params: [
                    "botId": liveBot.id,
                    "title": title,
                    "content": summary,
                    "layer": "delta"
                ])
                actionStatus = "已存入 Bot 记忆"
                DSHaptics.notify(.success)
            } catch {
                actionStatus = error.localizedDescription
            }
        }
    }

    private func saveAssistantContentToWorkspace(_ content: String) {
        guard !liveBot.isPrivate else { return }
        let dir = LocalAgentTransport.defaultWorkspace.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileName = "snippet-\(Int(Date().timeIntervalSince1970)).md"
        let target = dir.appendingPathComponent(fileName, isDirectory: false)
        if (try? content.write(to: target, atomically: true, encoding: .utf8)) != nil {
            actionStatus = "已保存到工作区：files/\(fileName)"
            DSHaptics.notify(.success)
        }
    }

    private func exportSessionMarkdown() {
        if liveBot.isPrivate {
            showPrivateExportConfirm = true
            return
        }
        performSessionMarkdownExport()
    }

    private func performSessionMarkdownExport() {
        let threadSuffix = activeThread.isDefault ? "" : "（\(activeThread.title)）"
        var lines: [String] = ["# \(liveBot.name)\(threadSuffix) · 会话日志导出", ""]
        for msg in sessionMessages {
            let roleTitle = msg.role == "user" ? "用户" : liveBot.name
            lines.append("## \(roleTitle)")
            if !msg.reasoning.isEmpty {
                lines.append("<details><summary>思考过程</summary>\n\n\(msg.reasoning)\n\n</details>")
            }
            lines.append(msg.content)
            lines.append("")
        }
        let sessionActivities = host.dshToolActivities.filter { $0.sessionId == activeSessionId }
        if !sessionActivities.isEmpty {
            lines.append("## 执行轨迹（\(sessionActivities.count) 步）")
            for (idx, act) in sessionActivities.enumerated() {
                let dur = act.formattedDuration ?? "—"
                lines.append("- **#\(idx + 1) \(act.displayLabel)** (`\(act.phase)`, \(dur)) \(act.fileSummary ?? "")")
            }
        }
        let body = lines.joined(separator: "\n")
        let safeName = liveBot.name.replacingOccurrences(of: "/", with: "_")
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName)-session-\(Int(Date().timeIntervalSince1970)).md")
        guard (try? body.write(to: dest, atomically: true, encoding: .utf8)) != nil else { return }
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: \.isKeyWindow)?.rootViewController
            ?? scenes.first?.windows.first?.rootViewController
        var presenter = root
        while let next = presenter?.presentedViewController { presenter = next }
        guard let presenter else {
            try? FileManager.default.removeItem(at: dest)
            return
        }
        let sheet = UIActivityViewController(activityItems: [dest], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.maxY - 60, width: 1, height: 1)
        sheet.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: dest)
        }
        presenter.present(sheet, animated: true)
        #else
        try? FileManager.default.removeItem(at: dest)
        #endif
    }

    private func rewindLastUserTurn() {
        Task {
            guard let previous = await host.rewindLastTurn(sessionId: activeSessionId) else {
                actionStatus = "当前没有可回退的上一轮消息。"
                return
            }
            input = previous
            actionStatus = "已撤回上一轮并回填到输入框，可直接修改重发。"
            DSHaptics.impact(.light)
        }
    }

    private func runCompactCommand() {
        let targetId = activeSessionId
        actionStatus = "正在执行 DSH 上下文压缩 (/compact)…"
        Task {
            do {
                let output = try await host.executeSlashCommand(sessionId: targetId, commandLine: "/compact")
                actionStatus = output.isEmpty ? "上下文压缩完成。" : output
                DSHaptics.notify(.success)
            } catch {
                actionStatus = "上下文压缩失败：\(error.localizedDescription)"
                DSHaptics.notify(.error)
            }
        }
    }

    private var composerBar: some View {
        VStack(spacing: 0) {
            Divider()
            if showCommandPalette || input.trimmingCharacters(in: .whitespaces).hasPrefix("/") {
                ChatSlashCommandPalette(
                    query: input,
                    isPrivate: liveBot.isPrivate,
                    isGroup: liveBot.isGroup,
                    isPlanMode: isPlanMode,
                    thirdPartyTools: host.thirdPartyPluginTools,
                    onPickFile: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        presentAttachmentPicker()
                    },
                    onOpenGoal: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        if liveBot.isGroup {
                            activeSheet = .groupWorkspace
                        } else {
                            input = "请帮我制定并跟踪以下长期目标：\n"
                        }
                    },
                    onTogglePlanMode: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isPlanMode.toggle()
                        }
                        DSHaptics.impact(.light)
                    },
                    onQuoteChat: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .referenceChatPicker
                    },
                    onCompact: {
                        showCommandPalette = false
                        input = ""
                        runCompactCommand()
                    },
                    onOpenConfig: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .sessionConfig
                    },
                    onOpenSchedules: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .scheduleManager
                    },
                    onOpenSideChat: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .sideChat
                    },
                    onOpenWorkspace: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .workspaceFiles
                    },
                    onExport: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        exportSessionMarkdown()
                    },
                    onPurge: {
                        showCommandPalette = false
                        input = "/purge status"
                    },
                    onRewind: {
                        showCommandPalette = false
                        rewindLastUserTurn()
                    },
                    onOpenRules: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .rulesEditor
                    },
                    onOpenSkills: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        activeSheet = .skillsManager
                    },
                    onClear: {
                        showCommandPalette = false
                        if input.hasPrefix("/") { input = "" }
                        showClearConfirm = true
                    },
                    onInsertText: { snippet in
                        showCommandPalette = false
                        input = snippet
                    }
                )
            } else if !liveBot.isPrivate, let atRange = input.range(of: "@[^\\s@]*$", options: .regularExpression) {
                let mentionQuery = String(input[atRange].dropFirst())
                ChatAtMentionPalette(
                    query: mentionQuery,
                    workspace: host.workspace,
                    bots: host.bots,
                    currentBotId: liveBot.id,
                    onSelectFile: { relPath in
                        input.replaceSubrange(atRange, with: "\(relPath) ")
                    },
                    onSelectBot: { targetBot in
                        if liveBot.isGroup {
                            input.replaceSubrange(atRange, with: "@\(targetBot.name) ")
                        } else {
                            input.removeSubrange(atRange)
                            referencedBot = targetBot
                            let targetSid = threadStore.activeSessionId(for: targetBot.id)
                            if host.messages(for: targetSid).isEmpty {
                                Task { try? await host.loadSessionHistory(targetSid) }
                            }
                        }
                    }
                )
            }
            if isPlanMode {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet.clipboard.fill")
                        .font(.caption)
                        .foregroundStyle(DSTheme.brand)
                    Text("计划模式已开启 · 将先输出分步方案再执行")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DSTheme.brand)
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { isPlanMode = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(DSTheme.brand.opacity(0.09))
            }
            let queuedRows = host.queuedSubmissions(for: activeSessionId)
            if !queuedRows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "text.line.first.and.arrowtriangle.forward")
                            .font(.caption)
                            .foregroundColor(DSTheme.brand)
                        Text(host.isSessionStreaming(activeSessionId)
                             ? "待发送队列（\(queuedRows.count)）· 本轮成功完成后发送"
                             : "待发送队列（\(queuedRows.count)）· 已暂停")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !host.isSessionStreaming(activeSessionId) {
                            Button("发送首条") {
                                let sessionId = activeSessionId
                                followsLiveOutput = true
                                Task { await host.sendNextQueuedSubmission(sessionId: sessionId) }
                            }
                            .disabled(!host.canSendChat || submittingSessionIDs.contains(activeSessionId))
                        }
                    }
                    ForEach(queuedRows) { row in
                        HStack(spacing: 8) {
                            Text(row.preview)
                                .font(.caption)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !row.attachments.isEmpty {
                                Text("📎\(row.attachments.count)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Button("插话") {
                                let sessionId = activeSessionId
                                Task { await host.steerQueuedSubmission(sessionId: sessionId, id: row.id) }
                            }
                            .disabled(!host.isSessionStreaming(activeSessionId) || !row.attachments.isEmpty || !row.imagePaths.isEmpty)
                            .font(.caption2.weight(.semibold))
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            Button {
                                if let withdrawn = host.cancelQueuedSubmission(sessionId: activeSessionId, id: row.id) {
                                    if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        input = withdrawn.rawInputText
                                    } else if !withdrawn.rawInputText.isEmpty {
                                        input = withdrawn.rawInputText + "\n" + input
                                    }
                                    let restoredFiles = withdrawn.attachmentPaths.compactMap { path in
                                        host.resolveWorkspaceDocumentURL(from: host.workspaceFileURL(relativePath: path))
                                    }
                                    for file in restoredFiles where !attachedFiles.contains(where: { $0.relativePath == file.relativePath }) {
                                        attachedFiles.append(file)
                                    }
                                    if restoredFiles.count < withdrawn.attachmentPaths.count {
                                        actionStatus = "部分附件已移出工作区，未能恢复。"
                                    }
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消排队并退回输入框")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(DSTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(DSTheme.brand.opacity(0.06))
            }
            if !attachedFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachedFiles) { file in
                            HStack(spacing: 6) {
                                Button {
                                    previewAttachment = file
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: Self.attachmentIcon(for: file.fileName))
                                            .font(.caption)
                                            .foregroundColor(DSTheme.brand)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(file.fileName)
                                                .font(.caption.weight(.medium))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file))
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .help("点击预览文件")

                                #if canImport(PencilKit) && canImport(UIKit)
                                if DSBotFileRenderer.isPicture(file.fileName) {
                                    Button {
                                        markupAttachment = file
                                    } label: {
                                        Image(systemName: "pencil.tip.crop.circle")
                                            .font(.caption)
                                            .foregroundColor(DSTheme.brand)
                                    }
                                    .buttonStyle(.plain)
                                    .help("圈图标注")
                                }
                                #endif

                                Button {
                                    attachedFiles.removeAll { $0.id == file.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DSTheme.surfacePrimary)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(DSTheme.brand.opacity(0.22), lineWidth: 1)
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .background(DSTheme.surfaceSecondary.opacity(0.75))
            }
            if let ref = referencedBot {
                HStack(spacing: 8) {
                    Image(systemName: "quote.bubble.fill")
                        .font(.caption)
                        .foregroundColor(.indigo)
                    Text("引用会话：\(ref.name)")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        referencedBot = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.indigo.opacity(0.08))
            }
            VStack(spacing: 8) {
                TextField(
                    host.isSessionStreaming(activeSessionId) ? "输入插话引导内容（Steer）…" : "给 \(liveBot.name) 发消息…",
                    text: $input,
                    axis: .vertical
                )
                .font(typography.composerFont)
                .lineLimit(1...5)
                .padding(.horizontal, 4)
                .padding(.top, 2)

                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showCommandPalette.toggle()
                        }
                        DSHaptics.impact(.light)
                    } label: {
                        Image(systemName: showCommandPalette ? "xmark.circle.fill" : "plus.circle.fill")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundColor(showCommandPalette ? DSTheme.brand : .secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开添加与指令面板")

                    if !liveBot.isPrivate {
                        ChatPermissionQuickMenu(currentMode: liveBot.permissionMode) { nextMode in
                            host.setPermissionMode(sessionId: liveBot.id, mode: nextMode)
                            DSHaptics.impact(.light)
                        }
                    }

                    Button {
                        presentAttachmentPicker()
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(attachedFiles.isEmpty ? .secondary : DSTheme.brand)
                    }
                    .disabled(host.isSessionStreaming(activeSessionId))
                    .help("附加任意本地文件或目录")

                    #if canImport(PhotosUI)
                    PhotosPicker(selection: $selectedPhotoItems, matching: .images) {
                        Image(systemName: "photo")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .disabled(host.isSessionStreaming(activeSessionId))
                    .help("从相册选择图片")
                    #endif

                    Button {
                        activeSheet = .sessionConfig
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(host.subagentEnabled ? DSTheme.brand : .secondary)
                    }
                    .help("模型、安全权限与智能体协作")

                    // 2026-11-30 临时移除聊天输入框麦克风按钮（避免未开启语音功能时误触弹出麦克风/语音识别系统权限框）。
                    // SpeechInputController（DeviceCapabilitiesBridge.swift）与 Info.plist 权限描述键均原样保留；
                    // 如需恢复，重新在此处加回调用 SpeechInputController 听写切换的麦克风 Button 代码块即可。

                    Spacer(minLength: 4)

                    if host.isSessionStreaming(activeSessionId) {
                        let busyText = input.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !submittingSessionIDs.contains(activeSessionId), !busyText.isEmpty || !attachedFiles.isEmpty {
                            Button {
                                let rawText = busyText
                                let attachmentPrefix = attachedFiles.map { $0.promptPrefix() }.joined()
                                let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
                                let imagePaths = attachedFiles
                                    .filter { imageExts.contains(URL(fileURLWithPath: $0.relativePath).pathExtension.lowercased()) }
                                    .map { $0.relativePath }
                                let names = attachedFiles.map { $0.fileName }
                                let paths = attachedFiles.map(\.relativePath)
                                let payload = attachmentPrefix + (rawText.isEmpty ? "请查看我刚附加的工作区文件。" : rawText)
                                if host.enqueueMessage(
                                    sessionId: activeSessionId,
                                    text: payload,
                                    rawInputText: rawText,
                                    model: selectedModel,
                                    imagePaths: imagePaths,
                                    attachmentPaths: paths,
                                    attachments: names
                                ) != nil {
                                    input = ""
                                    attachedFiles.removeAll()
                                }
                            } label: {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 20))
                                    .foregroundColor(DSTheme.brand)
                            }
                            .help("排队发送（当前回合结束后自动发出）")

                            if !busyText.isEmpty, attachedFiles.isEmpty {
                                Button {
                                    let sessionId = activeSessionId
                                    let raw = input
                                    Task {
                                        if await host.steerActiveTurn(sessionId: sessionId, text: busyText) {
                                            if activeSessionId == sessionId, input == raw { input = "" }
                                        } else if activeSessionId == sessionId {
                                            actionStatus = "未确认插话，原回合未停止。请核对进度后再操作。"
                                        }
                                    }
                                } label: {
                                    Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                                        .font(.system(size: 24))
                                        .foregroundColor(.orange)
                                }
                                .help("插话引导（Steer）")
                            }
                        }
                        Button {
                            Task { await host.abortActiveTurn(sessionId: activeSessionId) }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 26))
                                .foregroundColor(DSTheme.danger)
                        }
                    } else {
                        let canSend = !submittingSessionIDs.contains(activeSessionId)
                            && !(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachedFiles.isEmpty)
                        Button {
                            speechInput.stop()
                            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty || !attachedFiles.isEmpty else { return }
                            if text == "/side" {
                                input = ""
                                activeSheet = .sideChat
                                return
                            }
                            if text == "/files", !liveBot.isPrivate {
                                input = ""
                                activeSheet = .workspaceFiles
                                return
                            }
                            if text == "/profile" {
                                input = ""
                                activeSheet = .botProfile
                                return
                            }
                            if text == "/goal", liveBot.isGroup {
                                input = ""
                                activeSheet = .groupWorkspace
                                return
                            }
                            if text == "/clear" {
                                showCommandPalette = false
                                input = ""
                                showClearConfirm = true
                                return
                            }
                            if text == "/plan" {
                                showCommandPalette = false
                                input = ""
                                withAnimation(.easeInOut(duration: 0.16)) { isPlanMode.toggle() }
                                return
                            }
                            if text == "/rewind" {
                                showCommandPalette = false
                                input = ""
                                rewindLastUserTurn()
                                return
                            }
                            if text == "/export", !liveBot.isPrivate {
                                showCommandPalette = false
                                input = ""
                                exportSessionMarkdown()
                                return
                            }
                            if text == "/rules", !liveBot.isPrivate {
                                showCommandPalette = false
                                input = ""
                                activeSheet = .rulesEditor
                                return
                            }
                            if text == "/skills", !liveBot.isPrivate {
                                showCommandPalette = false
                                input = ""
                                activeSheet = .skillsManager
                                return
                            }
                            if text == "/schedule", !liveBot.isPrivate {
                                showCommandPalette = false
                                input = ""
                                activeSheet = .scheduleManager
                                return
                            }
                            if text == "/permission" || text == "/model" {
                                showCommandPalette = false
                                input = ""
                                activeSheet = .sessionConfig
                                return
                            }
                            if text == "/browser", !liveBot.isPrivate {
                                showCommandPalette = false
                                input = ""
                                activeSheet = .agentBrowser
                                return
                            }
                            var refPrefix = ""
                            if let ref = referencedBot {
                                let refSessionId = threadStore.activeSessionId(for: ref.id)
                                let snippet = host.messages(for: refSessionId).suffix(6).map { msg in
                                    "\(msg.role == "user" ? "用户" : ref.name): \(String(msg.content.prefix(600)))"
                                }.joined(separator: "\n")
                                if !snippet.isEmpty {
                                    refPrefix = "[引用历史会话「\(ref.name)」]\n\(snippet)\n\n"
                                }
                            }
                            let planPrefix = isPlanMode ? "[计划模式：请先给出清晰的分步执行计划，待我确认后再执行任何修改操作]\n\n" : ""
                            let attachmentPrefix = attachedFiles.map { $0.promptPrefix() }.joined()
                            let imageExts: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]
                            let imagePaths = attachedFiles
                                .map(\.relativePath)
                                .filter { path in
                                    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                                    return imageExts.contains(ext)
                                }
                            let prefix = planPrefix + refPrefix + attachmentPrefix
                            let body = text.isEmpty ? "请查看我刚附加的工作区文件。" : text
                            let payload = prefix + body
                            let sessionId = activeSessionId
                            let raw = input
                            let sentAttachmentIDs = Set(attachedFiles.map(\.id))
                            let referenceID = referencedBot?.id
                            let model = selectedModel
                            guard submittingSessionIDs.insert(sessionId).inserted else { return }
                            showCommandPalette = false
                            followsLiveOutput = true
                            Task {
                                defer { submittingSessionIDs.remove(sessionId) }
                                guard await host.sendMessage(sessionId: sessionId, text: payload, model: model, imagePaths: imagePaths) else {
                                    if activeSessionId == sessionId {
                                        actionStatus = "消息未提交，文字和附件仍在草稿中。"
                                    }
                                    return
                                }
                                if activeSessionId == sessionId, input == raw {
                                    input = ""
                                } else if activeSessionId != sessionId, host.draftInput(for: sessionId) == raw {
                                    host.setDraftInput("", for: sessionId, isPrivate: liveBot.isPrivate)
                                }
                                attachmentsBySession[sessionId]?.removeAll { sentAttachmentIDs.contains($0.id) }
                                if referencesBySession[sessionId]?.id == referenceID {
                                    referencesBySession.removeValue(forKey: sessionId)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(canSend ? .white : .secondary)
                                .frame(width: 30, height: 30)
                                .background(
                                    Circle()
                                        .fill(canSend ? DSTheme.brand : Color.secondary.opacity(0.18))
                                )
                        }
                        .disabled(!host.canSendChat || host.isSessionStreaming(activeSessionId) || !canSend)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(DSTheme.surfaceSecondary.opacity(0.88))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 4)
            .background(DSTheme.surfacePrimary)

            if !liveBot.isPrivate {
                let sessionActs = host.dshToolActivities.filter { $0.sessionId == activeSessionId }
                let turns = sessionMessages.filter { $0.role == "user" }.count
                let steps = sessionActs.count
                let toolDurationMs = sessionActs.compactMap(\.durationMs).reduce(0, +)
                let msgChars = sessionMessages.reduce(0) { $0 + $1.content.count + $1.reasoning.count }
                let outChars = sessionMessages.filter { $0.role != "user" }.reduce(0) { $0 + $1.content.count + $1.reasoning.count }
                let sysTokens = max(1_200, liveBot.systemPrompt.count / 3 + 1_200)
                let toolSchemaTokens = (host.customTools ? 3_800 : 0) + host.thirdPartyPluginTools.count * 260
                let msgTokens = max(0, msgChars / 3)
                let outTokens = max(0, outChars / 3)
                ChatSessionTelemetryBar(
                    turnCount: turns,
                    stepCount: steps,
                    toolDurationMs: toolDurationMs,
                    firstTokenMs: host.streamFirstTokenMs,
                    liveTelemetry: host.telemetryBySession[activeSessionId],
                    systemPromptTokens: sysTokens,
                    toolSchemaTokens: toolSchemaTokens,
                    messageTokens: msgTokens,
                    outputTokens: outTokens,
                    contextLimit: 128_000,
                    enabledPluginCount: host.installedPlugins.filter(\.enabled).count,
                    diagnosticsLabel: host.sessionDiagnosticsEnabled ? "诊断" : nil,
                    onTapDiagnostics: host.sessionDiagnosticsEnabled ? { activeSheet = .diagnostics } : nil,
                    onTapTrajectory: {
                        if host.sessionDiagnosticsEnabled {
                            activeSheet = .diagnostics
                        } else {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                sessionViewMode = sessionViewMode == .trajectory ? .dialogue : .trajectory
                            }
                        }
                    },
                    onTapCompact: {
                        guard !host.isSessionStreaming(activeSessionId) else { return }
                        runCompactCommand()
                    }
                )
                .background(DSTheme.surfacePrimary)
            }
        }
    }

    #if canImport(UIKit)
    private func attachMarkedImage(_ marked: UIImage, sourceName: String) {
        let stem = (sourceName as NSString).deletingPathExtension
        do {
            let imported = try host.importMarkedImage(marked, preferredStem: stem.isEmpty ? "marked" : stem)
            attachedFiles.append(imported)
            if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                input = "请把红圈标注的位置修改为："
            }
            actionStatus = "已附加圈图标注图片：files/\(imported.relativePath)"
            DSHaptics.notify(.success)
        } catch {
            actionStatus = "保存标注图片失败：\(error.localizedDescription)"
        }
    }
    #endif

    private static func attachmentIcon(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff":
            return "photo"
        case "pdf":
            return "doc.richtext"
        case "zip", "tar", "gz", "7z", "rar":
            return "doc.zipper"
        case "swift", "py", "js", "ts", "mjs", "json", "yaml", "yml", "xml", "html", "css", "sh", "sql", "c", "cpp", "go", "rs":
            return "chevron.left.forwardslash.chevron.right"
        case "doc", "docx", "pages", "rtf", "txt", "md", "csv", "xlsx", "pptx":
            return "doc.text"
        default:
            return "paperclip"
        }
    }

    private func presentAttachmentPicker() {
        #if canImport(UIKit)
        let sessionId = activeSessionId
        NativeDocumentPicker.present(allowsMultipleSelection: true) { urls in
            guard !urls.isEmpty, !isLocked else { return }
            var addedCount = 0
            var lastError: String?
            for url in urls {
                do {
                    let imported = try host.importFileToWorkspace(from: url)
                    if attachmentsBySession[sessionId]?.contains(where: { $0.relativePath == imported.relativePath }) != true {
                        attachmentsBySession[sessionId, default: []].append(imported)
                    }
                    addedCount += 1
                } catch {
                    lastError = error.localizedDescription
                }
            }
            guard activeSessionId == sessionId else { return }
            if addedCount > 0 {
                actionStatus = addedCount == 1
                    ? "已附加：files/\(attachedFiles.last?.relativePath ?? "")"
                    : "已附加 \(addedCount) 个文件到工作区"
                DSHaptics.notify(.success)
            } else if let lastError {
                actionStatus = "附加失败：\(lastError)"
                DSHaptics.notify(.error)
            }
        }
        #else
        showFileImporter = true
        #endif
    }
}
