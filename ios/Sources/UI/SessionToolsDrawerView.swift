import SwiftUI

/// Local projection of a session-scoped tool entry synced from v4 `SessionToolRegistry`.
public struct SessionToolItem: Identifiable, Equatable, Sendable {
    public enum LifecycleBucket: String, CaseIterable, Sendable {
        case active = "已激活"
        case deferred = "延迟待命 (defer_loading)"
        case hibernated = "已休眠"
    }

    public let id: String
    public let name: String
    public let description: String
    public let sourceKind: String
    public var bucket: LifecycleBucket
    public let riskTier: ToolRiskTier
    public var enabled: Bool
}

/// Compact top-bar Liquid Glass capsule showing the active tool count for the current session.
public struct SessionToolCapsuleButton: View {
    let activeCount: Int
    let action: () -> Void

    public init(activeCount: Int, action: @escaping () -> Void) {
        self.activeCount = activeCount
        self.action = action
    }

    public var body: some View {
        Button {
            DSHaptics.impact(.light)
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DSTheme3.brandAdaptive)
                Text("\(activeCount)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: DSTheme3.minTapTarget, minHeight: 34)
        }
        .dsLiquidGlass(in: Capsule())
        .accessibilityLabel("当前会话已激活 \(activeCount) 个工具")
        .accessibilityHint("轻点打开会话工具抽屉，按需装卸工具")
    }
}

/// Progressive-disclosure Top-3 intent recommendation bar floating 8 pt above the Chat composer.
/// Automatically hides when no high-confidence match exists or the user is drafting a long message.
public struct IntentRecommendationBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let chips: [CapabilityRecommendationChip]
    let installingIDs: Set<String>
    let onTapChip: (CapabilityRecommendationChip) -> Void
    let onDismiss: () -> Void

    public init(
        chips: [CapabilityRecommendationChip],
        installingIDs: Set<String>,
        onTapChip: @escaping (CapabilityRecommendationChip) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.chips = Array(chips.prefix(3))
        self.installingIDs = installingIDs
        self.onTapChip = onTapChip
        self.onDismiss = onDismiss
    }

    public var body: some View {
        if !chips.isEmpty {
            DSGlassContainer(spacing: DSTheme3.s8) {
                ViewThatFits(in: .horizontal) {
                    chipRow
                    ScrollView(.horizontal, showsIndicators: false) {
                        chipRow
                    }
                }
            }
            .padding(.horizontal, DSTheme3.s16)
            .padding(.bottom, DSTheme3.s8)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var chipRow: some View {
        HStack(spacing: DSTheme3.s8) {
            ForEach(chips) { chip in
                let isInstalling = installingIDs.contains(chip.id)
                DSActionButton(
                    "+ \(chip.toolName)",
                    icon: isInstalling ? nil : "sparkles",
                    variant: .chip,
                    isLoading: isInstalling
                ) {
                    onTapChip(chip)
                }
                .accessibilityLabel("推荐装载 \(chip.toolName)，\(chip.subtitle)")
            }
            Button {
                DSHaptics.impact(.soft)
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .dsLiquidGlass(in: Circle())
            .accessibilityLabel("收起工具推荐")
        }
    }
}

/// Half-height Liquid Glass drawer for per-session tool discovery and hot-mount/unmount
/// backed by v4 `SessionToolRegistry` & `tool_search` RPC.
public struct SessionToolsDrawerView: View {
    @ObservedObject var host: LocalAgentHost
    let sessionId: String
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var isSearching = false
    @State private var tools: [SessionToolItem] = [
        SessionToolItem(
            id: "tool_search",
            name: "tool_search",
            description: "会话内延迟发现锚点工具（固定非延迟）",
            sourceKind: "core",
            bucket: .active,
            riskTier: .l0ReadOnly,
            enabled: true
        ),
        SessionToolItem(
            id: "jq",
            name: "jq",
            description: "Alpine ARM64 JSON 命令行解析",
            sourceKind: "alpine-apk",
            bucket: .deferred,
            riskTier: .l0ReadOnly,
            enabled: false
        ),
        SessionToolItem(
            id: "ripgrep",
            name: "ripgrep",
            description: "高速代码正则检索",
            sourceKind: "alpine-apk",
            bucket: .deferred,
            riskTier: .l0ReadOnly,
            enabled: false
        ),
        SessionToolItem(
            id: "pyodide-data-pack",
            name: "pyodide-data-pack",
            description: "离线 Python 数据分析（numpy / pandas）",
            sourceKind: "pyodide-wheel",
            bucket: .hibernated,
            riskTier: .l0ReadOnly,
            enabled: false
        ),
    ]
    @State private var statusBanner: String?

    public init(host: LocalAgentHost, sessionId: String) {
        self.host = host
        self.sessionId = sessionId
    }

    private var filteredTools: [SessionToolItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return tools }
        return tools.filter {
            $0.name.lowercased().contains(trimmed) || $0.description.lowercased().contains(trimmed)
        }
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: DSTheme3.s8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("自然语言搜索或发现工具（如 json、git）", text: $query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit {
                                Task { await runToolSearch() }
                            }
                        if isSearching {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(DSTheme3.activeTeal)
                    }
                } header: {
                    Text("会话作用域 · 仅当前会话生效")
                }

                ForEach(SessionToolItem.LifecycleBucket.allCases, id: \.self) { bucket in
                    let items = filteredTools.filter { $0.bucket == bucket }
                    if !items.isEmpty {
                        Section(bucket.rawValue) {
                            ForEach(items) { item in
                                toolRow(item)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("会话工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    DSActionButton("休眠闲置", icon: "moon.zzz.fill", variant: .glass) {
                        Task {
                            await host.triggerManualMemoryEvict()
                            statusBanner = "已通知内核休眠非活跃会话工具 Fiber"
                            DSHaptics.notify(.success)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭会话工具抽屉")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func toolRow(_ item: SessionToolItem) -> some View {
        let badge = DSTheme3.riskBadge(for: item.riskTier)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DSTheme3.s12) {
                toolMeta(item: item, badge: badge)
                Spacer(minLength: 8)
                toolToggle(item: item)
            }
            VStack(alignment: .leading, spacing: DSTheme3.s8) {
                toolMeta(item: item, badge: badge)
                toolToggle(item: item)
            }
        }
        .padding(.vertical, 2)
    }

    private func toolMeta(item: SessionToolItem, badge: (prefix: String, icon: String, color: Color)) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                Text(badge.prefix)
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(badge.color)
                Text("仅当前会话")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(item.description)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func toolToggle(item: SessionToolItem) -> some View {
        Toggle(isOn: Binding(
            get: { item.enabled },
            set: { newValue in
                DSHaptics.impact(.soft)
                guard item.id != "tool_search" else { return }
                if let idx = tools.firstIndex(where: { $0.id == item.id }) {
                    tools[idx].enabled = newValue
                    tools[idx].bucket = newValue ? .active : .deferred
                }
                Task {
                    if newValue {
                        let msg = await host.provisionSessionTool(sessionId: sessionId, name: item.name)
                        statusBanner = msg
                        DSHaptics.notify(.success)
                    } else {
                        statusBanner = await host.unmountSessionTool(sessionId: sessionId, name: item.name)
                    }
                }
            }
        )) {
            EmptyView()
        }
        .labelsHidden()
        .disabled(item.id == "tool_search")
        .accessibilityLabel("\(item.name) 会话挂载开关")
    }

    private func runToolSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        let matched = await host.searchSessionTools(sessionId: sessionId, query: trimmed)
        if !matched.isEmpty {
            statusBanner = "已发现 \(matched.count) 项匹配能力：\(matched.prefix(3).joined(separator: "、"))"
        } else {
            statusBanner = "未在本地会话命中“\(trimmed)”，可在插件市场继续搜索"
        }
    }
}
