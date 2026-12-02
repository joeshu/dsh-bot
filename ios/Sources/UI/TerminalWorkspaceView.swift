import SwiftUI

public enum TerminalThemeMode: String, CaseIterable, Identifiable, Sendable {
    case dark = "深色"
    case light = "浅色"
    case highContrast = "高对比"
    public var id: String { rawValue }

    var backgroundColor: Color {
        switch self {
        case .dark: return Color(red: 0.055, green: 0.075, blue: 0.118)
        case .light: return Color(red: 0.976, green: 0.980, blue: 0.988)
        case .highContrast: return .black
        }
    }

    var foregroundColor: Color {
        switch self {
        case .dark: return Color(red: 0.89, green: 0.93, blue: 0.98)
        case .light: return Color(red: 0.06, green: 0.09, blue: 0.16)
        case .highContrast: return Color(red: 0.0, green: 1.0, blue: 0.52)
        }
    }
}

public struct TerminalTabSession: Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var cwd: String
    public var outputLines: [String]
}

public struct TerminalHistoryItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let command: String
    public let cwd: String
    public var isFavorite: Bool
}

/// Batch 2 — Feature 1: Full-screen multi-tab iSH ARM64 Terminal Workspace
/// with theme/font customization, command history & favorites, and bidirectional
/// WorkspaceFilesView linkage (`cd /workspace/...` + 1-tap open output files).
public struct TerminalWorkspaceView: View {
    @ObservedObject var host: LocalAgentHost
    let initialDirectory: String?

    @State private var tabs: [TerminalTabSession] = [
        TerminalTabSession(id: "ish-1", title: "iSH #1", cwd: "/workspace", outputLines: ["Alpine Linux aarch64 · /workspace 就绪"])
    ]
    @State private var activeTabId = "ish-1"
    @State private var commandInput = ""
    @State private var theme: TerminalThemeMode = .dark
    @State private var fontSize: CGFloat = 13
    @State private var history: [TerminalHistoryItem] = []
    @State private var historyIndex: Int = -1
    @State private var historySearch = ""
    @State private var showHistorySheet = false
    @State private var showThemeSheet = false
    @State private var detectedFiles: [String] = []
    @State private var openFileBrowserPath: String?
    @State private var ptyActiveCount: Int = 0
    @State private var ptyMaxCount: Int = MemoryGovernor.recommendedTriEngineBudget().ishMaxSessions
    @State private var isInstallingToolbox = false

    public init(host: LocalAgentHost, initialDirectory: String? = nil) {
        self.host = host
        self.initialDirectory = initialDirectory
    }

    private var activeTabIndex: Int {
        tabs.firstIndex(where: { $0.id == activeTabId }) ?? 0
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Multi-tab Liquid Glass strip + live PTY telemetry & offline toolbox controls
            DSGlassContainer(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(tabs) { tab in
                            HStack(spacing: 4) {
                                Button {
                                    DSHaptics.impact(.light)
                                    activeTabId = tab.id
                                } label: {
                                    Text("\(tab.title)")
                                        .font(.caption.weight(tab.id == activeTabId ? .bold : .medium))
                                        .foregroundStyle(tab.id == activeTabId ? .white : .primary)
                                        .padding(.horizontal, 10)
                                        .frame(height: 30)
                                        .background(tab.id == activeTabId ? DSTheme3.brandAdaptive : Color.clear, in: Capsule())
                                }
                                if tabs.count > 1 {
                                    Button {
                                        closeTab(tab.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityLabel("关闭终端标签 \(tab.title)")
                                }
                            }
                            .padding(.trailing, tabs.count > 1 ? 8 : 0)
                            .dsLiquidGlass(in: Capsule())
                        }
                        Button {
                            addTab()
                        } label: {
                            Image(systemName: "plus")
                                .font(.caption.weight(.bold))
                                .frame(width: 30, height: 30)
                        }
                        .dsLiquidGlass(in: Circle())
                        .accessibilityLabel("新建并行 iSH 终端标签")

                        // Live PTY slot telemetry + 1-tap reclaim
                        Button {
                            Task {
                                let closed = await ARM64GuestPTYAgentSessions.shared.closeAll()
                                let slots = await ISHLinuxPTYRuntime.shared.activeSessionTelemetry()
                                ptyActiveCount = slots.active
                                ptyMaxCount = slots.max
                                if tabs.indices.contains(activeTabIndex) {
                                    tabs[activeTabIndex].outputLines.append("[iSH] 已回收 \(closed) 个持久化 PTY，当前槽位 \(slots.active)/\(slots.max)")
                                }
                            }
                        } label: {
                            Label("PTY \(ptyActiveCount)/\(ptyMaxCount)", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(ptyActiveCount >= ptyMaxCount ? DSTheme3.dangerCrimson : .secondary)
                                .padding(.horizontal, 9)
                                .frame(height: 30)
                        }
                        .dsLiquidGlass(in: Capsule())
                        .accessibilityLabel("查看并回收 iSH PTY 槽位")

                        // 1-tap host-proxied offline Alpine CLI toolbox installer
                        Button {
                            guard !isInstallingToolbox else { return }
                            isInstallingToolbox = true
                            Task {
                                defer { isInstallingToolbox = false }
                                if tabs.indices.contains(activeTabIndex) {
                                    tabs[activeTabIndex].outputLines.append("[工具箱] 宿主正在代下离线 Alpine CLI（jq/rg/sqlite/file/patch/diff）…")
                                }
                                do {
                                    let wsFiles = host.workspace.appendingPathComponent("files", isDirectory: true)
                                    let res = try await HostAlpineAPKInstaller.install(
                                        packages: HostAlpineAPKInstaller.defaultToolboxPackages,
                                        workspaceFilesURL: wsFiles
                                    )
                                    if tabs.indices.contains(activeTabIndex) {
                                        tabs[activeTabIndex].outputLines.append("[工具箱] 已缓存 \(res.cachedFiles.count) 个 APK 并完成离线安装")
                                        if !res.output.isEmpty {
                                            tabs[activeTabIndex].outputLines.append(res.output)
                                        }
                                    }
                                } catch {
                                    if tabs.indices.contains(activeTabIndex) {
                                        tabs[activeTabIndex].outputLines.append("[工具箱] 安装失败：\(error.localizedDescription)")
                                    }
                                }
                                let slots = await ISHLinuxPTYRuntime.shared.activeSessionTelemetry()
                                ptyActiveCount = slots.active
                                ptyMaxCount = slots.max
                            }
                        } label: {
                            Label(isInstallingToolbox ? "安装中…" : "离线工具箱", systemImage: "shippingbox.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DSTheme3.brandAdaptive)
                                .padding(.horizontal, 9)
                                .frame(height: 30)
                        }
                        .disabled(isInstallingToolbox)
                        .dsLiquidGlass(in: Capsule())
                        .accessibilityLabel("通过宿主代下并离线安装 Alpine CLI 工具箱")
                    }
                    .padding(.horizontal, DSTheme3.s12)
                    .padding(.vertical, DSTheme3.s8)
                }
            }
            .task {
                let slots = await ISHLinuxPTYRuntime.shared.activeSessionTelemetry()
                ptyActiveCount = slots.active
                ptyMaxCount = slots.max
            }

            // Full-screen terminal content layer (strictly opaque high-contrast, never glass)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if tabs.indices.contains(activeTabIndex) {
                        ForEach(Array(tabs[activeTabIndex].outputLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: fontSize, design: .monospaced))
                                .foregroundStyle(theme.foregroundColor)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(DSTheme3.s12)
            }
            .background(theme.backgroundColor)

            // Detected workspace output files strip (1-tap open in file browser)
            if !detectedFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: DSTheme3.s8) {
                        ForEach(detectedFiles, id: \.self) { rel in
                            DSActionButton("打开 \(rel)", icon: "doc.text.magnifyingglass", variant: .chip) {
                                openFileBrowserPath = rel
                            }
                        }
                    }
                    .padding(.horizontal, DSTheme3.s12)
                    .padding(.vertical, 6)
                }
                .background(DSTheme3.contentSecondary)
            }

            // Floating Liquid Glass command input bar with up/down history
            HStack(spacing: DSTheme3.s8) {
                Button { stepHistory(direction: 1) } label: {
                    Image(systemName: "chevron.up").frame(width: 32, height: 32)
                }
                .accessibilityLabel("上一条历史命令")

                Button { stepHistory(direction: -1) } label: {
                    Image(systemName: "chevron.down").frame(width: 32, height: 32)
                }
                .accessibilityLabel("下一条历史命令")

                TextField("输入 Alpine Linux 命令（如 ls /workspace）", text: $commandInput)
                    .font(.system(size: fontSize, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { runCommand() }

                DSActionButton("执行", icon: "return", variant: .prominent) {
                    runCommand()
                }
            }
            .padding(.horizontal, DSTheme3.s12)
            .padding(.vertical, DSTheme3.s8)
            .dsLiquidGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.horizontal, DSTheme3.s8)
            .padding(.bottom, DSTheme3.s8)
        }
        .navigationTitle(tabs.indices.contains(activeTabIndex) ? "终端 · \(tabs[activeTabIndex].cwd)" : "iSH 终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showHistorySheet = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .accessibilityLabel("命令历史与收藏")

                Button {
                    showThemeSheet = true
                } label: {
                    Image(systemName: "textformat.size")
                }
                .accessibilityLabel("终端主题与字号")
            }
        }
        .sheet(isPresented: $showHistorySheet) {
            NavigationStack {
                List {
                    Section {
                        TextField("搜索历史命令…", text: $historySearch)
                            .textInputAutocapitalization(.never)
                    }
                    Section("常用收藏与命令历史") {
                        ForEach(history.filter {
                            historySearch.isEmpty || $0.command.localizedCaseInsensitiveContains(historySearch)
                        }) { item in
                            HStack {
                                Button {
                                    commandInput = item.command
                                    showHistorySheet = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.command).font(DSTheme3.monoFootnote)
                                        Text(item.cwd).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .foregroundStyle(.primary)
                                Spacer()
                                Button {
                                    Task {
                                        await host.toggleTerminalFavorite(id: item.id, isFavorite: !item.isFavorite)
                                        history = await host.searchTerminalHistory(query: "")
                                    }
                                } label: {
                                    Image(systemName: item.isFavorite ? "star.fill" : "star")
                                        .foregroundStyle(item.isFavorite ? DSTheme3.warningAmber : .secondary)
                                }
                            }
                        }
                    }
                }
                .navigationTitle("命令历史与收藏")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { showHistorySheet = false } }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showThemeSheet) {
            NavigationStack {
                Form {
                    Picker("终端主题", selection: $theme) {
                        ForEach(TerminalThemeMode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    Stepper("字体大小：\(Int(fontSize)) pt", value: $fontSize, in: 11...22, step: 1)
                }
                .navigationTitle("终端外观")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("完成") { showThemeSheet = false } }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: Binding(
            get: { openFileBrowserPath != nil },
            set: { if !$0 { openFileBrowserPath = nil } }
        )) {
            NavigationStack {
                WorkspaceFilesView(host: host)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { openFileBrowserPath = nil }
                        }
                    }
            }
        }
        .task {
            if let dir = initialDirectory, !dir.isEmpty, tabs.indices.contains(0) {
                tabs[0].cwd = dir.hasPrefix("/workspace") ? dir : "/workspace/\(dir)"
                tabs[0].outputLines.append("$ cd \(tabs[0].cwd)")
            }
            history = await host.searchTerminalHistory(query: "")
        }
    }

    private func addTab() {
        let nextNum = tabs.count + 1
        let newId = "ish-\(UUID().uuidString.prefix(6))"
        let newTab = TerminalTabSession(
            id: newId,
            title: "iSH #\(nextNum)",
            cwd: "/workspace",
            outputLines: ["Alpine Linux aarch64 · 并行会话 #\(nextNum) 就绪"]
        )
        tabs.append(newTab)
        activeTabId = newId
        Task { await host.createTerminalTab(id: newId, title: newTab.title, cwd: newTab.cwd) }
    }

    private func closeTab(_ id: String) {
        tabs.removeAll { $0.id == id }
        if activeTabId == id, let first = tabs.first { activeTabId = first.id }
        Task { await host.closeTerminalTab(id: id) }
    }

    private func stepHistory(direction: Int) {
        guard !history.isEmpty else { return }
        historyIndex = max(-1, min(history.count - 1, historyIndex + direction))
        commandInput = historyIndex >= 0 ? history[historyIndex].command : ""
        DSHaptics.impact(.soft)
    }

    private func runCommand() {
        let cmd = commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty, tabs.indices.contains(activeTabIndex) else { return }
        let idx = activeTabIndex
        let cwd = tabs[idx].cwd
        tabs[idx].outputLines.append("[\(cwd)]$ \(cmd)")
        commandInput = ""
        historyIndex = -1

        if cmd.hasPrefix("cd ") {
            let target = String(cmd.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            let nextCwd = target.hasPrefix("/workspace") ? target : "/workspace/\(target.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
            tabs[idx].cwd = nextCwd
            tabs[idx].outputLines.append("已切换工作目录：\(nextCwd)")
            Task { await host.updateTerminalTabCwd(tabId: tabs[idx].id, cwd: nextCwd) }
        }

        Task {
            await host.recordTerminalCommand(tabId: tabs[idx].id, command: cmd, cwd: cwd)
            history = await host.searchTerminalHistory(query: "")
            let files = await host.extractTerminalFileRefs(outputText: cmd)
            if !files.isEmpty { detectedFiles = files }
        }
    }
}
