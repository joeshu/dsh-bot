// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original files: fish-pocket/app/BotModel.swift (secretRequests / connectorRequests / mailRequests), fish-pocket/app/BotChatView.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: unified Team Hub & Team Approvals UI (secret / connector / mail / roomTool)
// backed by `ds-bot@0.3.8` `/api/bot`, coexisting with DS-Bot's native private_vault & 4-tier redteam approvals.

import SwiftUI

public struct DSBotTeamHubView: View {
    @ObservedObject private var store: DSBotTeamStore
    @State private var quickMessage = ""
    @State private var selectedBot: DSBotTeamBot?

    public init(store: DSBotTeamStore = .shared) {
        self.store = store
    }

    public var body: some View {
        List {
            Section {
                HStack {
                    Text("ds-bot 插件状态")
                    Spacer()
                    if store.reachable {
                        Text("已连接（v\(DSBotTeamStore.pinnedVersion)）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DSTheme3.activeTeal)
                    } else {
                        Text("未连接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let err = store.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(DSTheme3.dangerCrimson)
                }
            } footer: {
                Text("私密会话（private_vault）与红队四档审批继续由 DS-Bot 原生引擎托管；团队 Bot、群聊房间与连接器审批由 ds-bot 0.3.8 插件提供。")
            }

            Section("团队审批（\(store.pendingApprovalCount) 待处理）") {
                NavigationLink {
                    DSBotTeamApprovalsView(store: store)
                } label: {
                    HStack {
                        Label("密钥 / 连接器 / 邮件审批", systemImage: "checkmark.shield.fill")
                        Spacer()
                        if store.pendingApprovalCount > 0 {
                            Text("\(store.pendingApprovalCount)")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.18))
                                .foregroundStyle(.orange)
                                .clipShape(Capsule())
                        } else {
                            Text("无待批")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("群聊房间（\(store.rooms.count)）") {
                if store.rooms.isEmpty {
                    Text("暂无群聊房间（启用 ds-bot 插件并在团队中创建群聊后显示）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.rooms) { room in
                        NavigationLink {
                            DSBotRoomView(room: room, store: store)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store.displayName(for: room))
                                    .font(.body.weight(.medium))
                                if let preview = room.preview, !preview.isEmpty {
                                    Text(preview)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }

            Section("团队 Bot（\(store.bots.count)）") {
                if store.bots.isEmpty {
                    Text("尚未读取到团队 Bot")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.bots) { bot in
                        Button {
                            selectedBot = bot
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bot.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    if !bot.role.isEmpty {
                                        Text(bot.role)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if let model = bot.model, !model.isEmpty {
                                    Text(model)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("团队群聊与审批")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refreshState() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .onAppear {
            Task { await store.refreshState() }
        }
        .sheet(item: $selectedBot) { bot in
            NavigationStack {
                Form {
                    Section("给 \(bot.name) 发消息（经 /api/bot send）") {
                        TextField("输入消息内容…", text: $quickMessage, axis: .vertical)
                            .lineLimit(2...5)
                        Button("发送") {
                            let text = quickMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            quickMessage = ""
                            Task {
                                _ = await store.send(text, to: bot)
                                selectedBot = nil
                            }
                        }
                        .disabled(quickMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .navigationTitle(bot.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { selectedBot = nil }
                    }
                }
            }
        }
    }
}

/// Dedicated Team Approvals screen covering all 3 ds-bot request categories:
/// `secretRequests`, `connectorRequests`, `mailRequests` (plus room tool approvals).
public struct DSBotTeamApprovalsView: View {
    @ObservedObject var store: DSBotTeamStore

    public init(store: DSBotTeamStore = .shared) {
        self.store = store
    }

    public var body: some View {
        List {
            approvalSection(title: "密钥请求（secretRequests）", items: store.secretRequests, allowLabel: "批准访问")
            approvalSection(title: "连接器授权（connectorRequests）", items: store.connectorRequests, allowLabel: "批准连接")
            approvalSection(title: "外发邮件审批（mailRequests）", items: store.mailRequests, allowLabel: "允许发送")
            approvalSection(title: "群聊工具审批（work.approvals）", items: store.roomApprovals, allowLabel: "允许执行")
        }
        .navigationTitle("团队审批")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await store.refreshState()
        }
        .onAppear {
            Task { await store.refreshState() }
        }
    }

    @ViewBuilder
    private func approvalSection(title: String, items: [DSBotTeamApprovalItem], allowLabel: String) -> some View {
        Section(title) {
            if items.isEmpty {
                Text("暂无待审批项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if let bot = store.bot(for: item.botId) {
                                Text(bot.name)
                                    .font(.caption)
                                    .foregroundStyle(DSTheme3.brandAdaptive)
                            }
                        }
                        if !item.detail.isEmpty {
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 12) {
                            Button(allowLabel) {
                                Task { await store.resolveApproval(item, allow: true) }
                            }
                            .buttonStyle(.borderedProminent)
                            Button("拒绝", role: .destructive) {
                                Task { await store.resolveApproval(item, allow: false) }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}
