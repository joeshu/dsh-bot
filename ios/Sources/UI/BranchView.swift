import SwiftUI

public struct SessionBranchNode: Identifiable, Equatable, Sendable {
    public let sessionId: String
    public let title: String
    public let forkMessageId: String?
    public let children: [SessionBranchNode]
    public var id: String { sessionId }
}

public struct MessageVersionRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let versionIndex: Int
    public let content: String
    public let isActive: Bool
}

/// Feature 1: Conversation branch tree visualizer & message edit-regenerate version switcher.
public struct BranchView: View {
    @ObservedObject var host: LocalAgentHost
    let rootSessionId: String
    let onSelectBranch: ((String) -> Void)?

    @State private var tree: SessionBranchNode?
    @State private var selectedForkMessageId = ""
    @State private var newBranchTitle = ""
    @State private var versions: [MessageVersionRecord] = []
    @State private var activeVersionGroupId = ""
    @State private var editDraft = ""
    @State private var statusBanner: String?

    public init(
        host: LocalAgentHost,
        rootSessionId: String,
        onSelectBranch: ((String) -> Void)? = nil
    ) {
        self.host = host
        self.rootSessionId = rootSessionId
        self.onSelectBranch = onSelectBranch
    }

    public var body: some View {
        NavigationStack {
            List {
                Section("对话分支树") {
                    if let tree {
                        branchNodeRow(tree, depth: 0)
                    } else {
                        ProgressView("正在加载分支树…")
                    }
                }

                Section("从指定消息分叉新会话") {
                    TextField("锚点消息 ID（例如 msg-1）", text: $selectedForkMessageId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("新分支标题（可选）", text: $newBranchTitle)
                    DSActionButton("创建对话分支", icon: "arrow.triangle.branch", variant: .prominent) {
                        let msgId = selectedForkMessageId.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !msgId.isEmpty else { return }
                        Task {
                            if let forkedId = await host.forkOrganizedSession(
                                sourceSessionId: rootSessionId,
                                fromMessageId: msgId,
                                title: newBranchTitle
                            ) {
                                statusBanner = "已分叉出新会话 \(forkedId)"
                                newBranchTitle = ""
                                tree = await host.fetchBranchTree(sessionId: rootSessionId)
                                DSHaptics.notify(.success)
                            } else {
                                statusBanner = "未找到锚点消息 \(msgId)"
                            }
                        }
                    }
                }

                Section("消息编辑重生成与版本切换") {
                    TextField("消息版本组 ID", text: $activeVersionGroupId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("修改后的消息内容", text: $editDraft, axis: .vertical)
                        .lineLimit(2...4)
                    HStack(spacing: DSTheme3.s8) {
                        DSActionButton("编辑并生成新版本", icon: "arrow.clockwise", variant: .glass) {
                            let targetId = activeVersionGroupId.trimmingCharacters(in: .whitespacesAndNewlines)
                            let text = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !targetId.isEmpty, !text.isEmpty else { return }
                            Task {
                                await host.editMessageAndCreateVersion(
                                    sessionId: rootSessionId,
                                    messageId: targetId,
                                    newContent: text
                                )
                                versions = await host.listMessageVersions(
                                    sessionId: rootSessionId,
                                    versionGroupId: targetId
                                )
                                editDraft = ""
                                statusBanner = "已保留原版本并切换至新版本（共 \(versions.count) 版）"
                                DSHaptics.notify(.success)
                            }
                        }
                    }

                    if !versions.isEmpty {
                        ForEach(versions) { ver in
                            HStack(spacing: DSTheme3.s8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("版本 \(ver.versionIndex + 1)/\(versions.count)")
                                        .font(.caption.monospaced().weight(.semibold))
                                        .foregroundStyle(ver.isActive ? DSTheme3.activeTeal : .secondary)
                                    Text(ver.content)
                                        .font(.caption)
                                        .lineLimit(2)
                                }
                                Spacer()
                                if !ver.isActive {
                                    DSActionButton("切换", variant: .chip) {
                                        Task {
                                            await host.switchMessageVersion(
                                                sessionId: rootSessionId,
                                                versionGroupId: activeVersionGroupId,
                                                versionIndex: ver.versionIndex
                                            )
                                            versions = await host.listMessageVersions(
                                                sessionId: rootSessionId,
                                                versionGroupId: activeVersionGroupId
                                            )
                                        }
                                    }
                                } else {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(DSTheme3.activeTeal)
                                }
                            }
                        }
                    }
                }

                if let statusBanner {
                    Section {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(DSTheme3.activeTeal)
                    }
                }
            }
            .navigationTitle("分支与版本历史")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                tree = await host.fetchBranchTree(sessionId: rootSessionId)
            }
        }
    }

    private func branchNodeRow(_ node: SessionBranchNode, depth: Int) -> AnyView {
        AnyView(
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if depth > 0 {
                        Text(String(repeating: "  ", count: depth) + "↳")
                            .font(DSTheme3.monoFootnote)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: depth == 0 ? "bubble.left.and.bubble.right.fill" : "arrow.triangle.branch")
                        .foregroundStyle(node.sessionId == rootSessionId ? DSTheme3.brandAdaptive : DSTheme3.activeTeal)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.title)
                            .font(.subheadline.weight(node.sessionId == rootSessionId ? .bold : .medium))
                        if let forkId = node.forkMessageId {
                            Text("分叉自 \(forkId)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let onSelectBranch {
                        DSActionButton("进入", variant: .chip) {
                            onSelectBranch(node.sessionId)
                        }
                    }
                }
                ForEach(node.children) { child in
                    branchNodeRow(child, depth: depth + 1)
                }
            }
        )
    }
}
