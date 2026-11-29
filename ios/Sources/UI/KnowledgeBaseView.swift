import SwiftUI

public struct LongTermMemoryEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let content: String
    public let sourceLabel: String
    public let sessionId: String?
}

public struct MemoryTimelineEvent: Identifiable, Equatable, Sendable {
    public let id: String
    public let eventType: String // "created" | "updated" | "forgotten"
    public let summary: String
    public let sessionId: String?
    public let createdAt: Int64
}

public struct KnowledgeDocRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let kind: String
    public let chunkCount: Int
    public let byteCount: Int
}

public struct KnowledgeCitationHit: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let chunkIndex: Int
    public let score: Int
    public let excerpt: String
}

/// Batch 2 — Feature 2: Long-Term Memory Timeline Browser & Local Document RAG Knowledge Base.
/// Embedded inside `MemoryVaultView` and linked to Batch 1 sessions.
public struct KnowledgeBaseAndTimelineSection: View {
    @ObservedObject var host: LocalAgentHost
    let botId: String

    @State private var memories: [LongTermMemoryEntry] = []
    @State private var timeline: [MemoryTimelineEvent] = []
    @State private var docs: [KnowledgeDocRecord] = []
    @State private var ragQuery = ""
    @State private var citations: [KnowledgeCitationHit] = []
    @State private var showIngestSheet = false
    @State private var newDocTitle = ""
    @State private var newDocKind = "markdown"
    @State private var newDocContent = ""
    @State private var editingMemory: LongTermMemoryEntry?
    @State private var editContent = ""
    @State private var statusBanner: String?

    public init(host: LocalAgentHost, botId: String) {
        self.host = host
        self.botId = botId
    }

    public var body: some View {
        Group {
            // 1. Long-Term Memory Browser with Source & Session Link
            Section("长期记忆库（来源标注与会话关联 · \(memories.count)）") {
                if memories.isEmpty {
                    Text("暂无结构化长期记忆，对话沉淀或手动新增后会显示在此。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(memories) { mem in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(mem.title).font(.subheadline.weight(.semibold))
                                Spacer()
                                DSStatusBadge(mem.sourceLabel, color: DSTheme3.brandAdaptive)
                            }
                            Text(mem.content).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            if let sid = mem.sessionId {
                                Text("关联会话：\(sid)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(DSTheme3.activeTeal)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task {
                                    await host.forgetLongTermMemory(id: mem.id)
                                    await reload()
                                }
                            } label: { Label("遗忘", systemImage: "trash") }

                            Button {
                                editingMemory = mem
                                editContent = mem.content
                            } label: { Label("编辑", systemImage: "pencil") }
                            .tint(DSTheme3.brandAdaptive)
                        }
                    }
                }
            }

            // 2. Local Document RAG Knowledge Base
            Section("知识库 RAG（Markdown / PDF / 纯文本 · \(docs.count) 篇）") {
                HStack(spacing: DSTheme3.s8) {
                    TextField("向知识库检索引用片段…", text: $ragQuery)
                        .onSubmit { Task { citations = await host.queryKnowledgeRAG(query: ragQuery) } }
                    DSActionButton("检索", variant: .chip) {
                        Task { citations = await host.queryKnowledgeRAG(query: ragQuery) }
                    }
                }

                if !citations.isEmpty {
                    ForEach(citations) { hit in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("[\(hit.title) · 片段 #\(hit.chunkIndex + 1)]")
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(DSTheme3.activeTeal)
                            Text(hit.excerpt).font(.caption).foregroundStyle(.primary)
                        }
                        .padding(.vertical, 2)
                    }
                }

                ForEach(docs) { doc in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(doc.title).font(.subheadline.weight(.medium))
                            Text("\(doc.kind.uppercased()) · \(doc.chunkCount) 分块 · \(doc.byteCount) B")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task {
                                await host.deleteKnowledgeDoc(docId: doc.id)
                                await reload()
                            }
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }

                DSActionButton("上传文档入知识库", icon: "doc.badge.plus", variant: .glass) {
                    showIngestSheet = true
                }
            }

            // 3. Memory Lifecycle Timeline
            Section("记忆时间线（产生 / 更新 / 遗忘）") {
                if timeline.isEmpty {
                    Text("暂无记忆演化轨迹").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(timeline.prefix(12)) { ev in
                        HStack(spacing: DSTheme3.s8) {
                            Image(systemName: timelineIcon(ev.eventType))
                                .foregroundStyle(timelineColor(ev.eventType))
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ev.summary).font(.caption.weight(.medium))
                                if let sid = ev.sessionId {
                                    Text("会话 \(sid)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            if let statusBanner {
                Section { Text(statusBanner).font(.caption).foregroundStyle(DSTheme3.activeTeal) }
            }
        }
        .sheet(isPresented: $showIngestSheet) {
            NavigationStack {
                Form {
                    TextField("文档标题", text: $newDocTitle)
                    Picker("文档类型", selection: $newDocKind) {
                        Text("Markdown").tag("markdown")
                        Text("PDF 提取文本").tag("pdf")
                        Text("纯文本").tag("text")
                    }
                    TextEditor(text: $newDocContent)
                        .frame(minHeight: 160)
                }
                .navigationTitle("入库知识文档")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showIngestSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("分块索引") {
                            Task {
                                await host.ingestKnowledgeDoc(title: newDocTitle, kind: newDocKind, content: newDocContent)
                                newDocTitle = ""; newDocContent = ""
                                showIngestSheet = false
                                await reload()
                                statusBanner = "已完成分块并写入知识库索引"
                                DSHaptics.notify(.success)
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $editingMemory) { mem in
            NavigationStack {
                Form {
                    TextEditor(text: $editContent).frame(minHeight: 140)
                }
                .navigationTitle("编辑记忆：\(mem.title)")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { editingMemory = nil } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            Task {
                                await host.updateLongTermMemory(id: mem.id, content: editContent)
                                editingMemory = nil
                                await reload()
                            }
                        }
                    }
                }
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        memories = await host.listLongTermMemories(botId: botId)
        timeline = await host.fetchMemoryTimeline(botId: botId)
        docs = await host.listKnowledgeDocs()
    }

    private func timelineIcon(_ type: String) -> String {
        switch type {
        case "created": return "plus.circle.fill"
        case "updated": return "pencil.circle.fill"
        default: return "minus.circle.fill"
        }
    }

    private func timelineColor(_ type: String) -> Color {
        switch type {
        case "created": return DSTheme3.activeTeal
        case "updated": return DSTheme3.brandAdaptive
        default: return DSTheme3.dangerCrimson
        }
    }
}
