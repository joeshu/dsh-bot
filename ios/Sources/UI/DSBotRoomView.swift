// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original files: fish-pocket/app/BotRoomView.swift, fish-pocket/app/BotRoomReplies.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: iOS 16.4+ group room chat UI reading replies from ds-bot@0.3.8's `group-rows` ledger
// (handling both `{from, anchor}` ranged rounds and pre-0.3.8 inline `replies`), showing active speaking members
// and inline room tool approvals.

import SwiftUI

public struct DSBotRoomView: View {
    public let room: DSBotTeamRoom
    @ObservedObject var store: DSBotTeamStore

    @State private var rowsView: DSBotGroupRowsView?
    @State private var inputText = ""
    @State private var sending = false

    public init(room: DSBotTeamRoom, store: DSBotTeamStore = .shared) {
        self.room = room
        self.store = store
    }

    private var roomToolApprovals: [DSBotTeamApprovalItem] {
        store.roomApprovals.filter { $0.roomId == room.id }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !room.notice.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "megaphone.fill")
                        .font(.caption)
                        .foregroundStyle(DSTheme3.brandAdaptive)
                    Text(room.notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(DSTheme.surfaceSecondary)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let rows = rowsView?.rows, !rows.isEmpty {
                        ForEach(rows) { row in
                            roomBubble(row)
                        }
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "person.3.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("群聊账本暂无消息")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("成员：\(room.members.compactMap { store.bot(for: $0)?.name }.joined(separator: "、"))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    }

                    if rowsView?.active == true {
                        HStack(spacing: 8) {
                            ProgressView()
                            let names = (rowsView?.speaking ?? []).compactMap { store.bot(for: $0)?.name }
                            Text(names.isEmpty ? "群成员正在思考与协作…" : "\(names.joined(separator: "、")) 正在回复…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }

                    if !roomToolApprovals.isEmpty {
                        ForEach(roomToolApprovals) { item in
                            roomApprovalCard(item)
                        }
                    }
                }
                .padding(14)
            }

            Divider()

            HStack(spacing: 10) {
                TextField("在群聊中发言…", text: $inputText, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(DSTheme.surfaceSecondary)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                Button {
                    let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    inputText = ""
                    Task {
                        sending = true
                        _ = await store.sendToRoom(text, room: room)
                        sending = false
                        rowsView = await store.loadLatestRoomRows(roomId: room.id)
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary : DSTheme3.brandAdaptive)
                }
                .disabled(sending || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .navigationTitle(store.displayName(for: room))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: room.id) {
            while !Task.isCancelled {
                rowsView = await store.loadLatestRoomRows(roomId: room.id)
                let interval: UInt64 = (rowsView?.active == true) ? 1_000_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    @ViewBuilder
    private func roomBubble(_ row: DSBotGroupRow) -> some View {
        let isUser = row.role == "user"
        VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
            if !isUser && !row.senderName.isEmpty {
                Text(row.senderName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DSTheme3.brandAdaptive)
            }
            Text(row.text)
                .font(.body)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(isUser ? DSTheme3.brandAdaptive.opacity(0.14) : DSTheme.surfaceSecondary)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    @ViewBuilder
    private func roomApprovalCard(_ item: DSBotTeamApprovalItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            if !item.detail.isEmpty {
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("允许") {
                    Task { await store.resolveApproval(item, allow: true) }
                }
                .buttonStyle(.borderedProminent)
                Button("拒绝", role: .destructive) {
                    Task { await store.resolveApproval(item, allow: false) }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
