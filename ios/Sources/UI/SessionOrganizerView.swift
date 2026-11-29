import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

public struct SessionFolderRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let icon: String
    public let color: String
}

public struct OrganizedSessionRecord: Identifiable, Equatable, Sendable {
    public let sessionId: String
    public let title: String
    public let folderId: String?
    public let tags: [String]
    public var id: String { sessionId }
}

/// Feature 1: Session folders, drag-and-drop categorization, tag filtering,
/// and full-transcript export (Markdown & PDF with tool calls).
public struct SessionOrganizerView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var folders: [SessionFolderRecord] = []
    @State private var sessions: [OrganizedSessionRecord] = []
    @State private var selectedFolderId: String? = nil
    @State private var selectedTag: String? = nil
    @State private var newFolderName = ""
    @State private var showCreateFolder = false
    @State private var exportedContent: String?
    @State private var exportFilename = ""
    @State private var statusBanner: String?

    public init(host: LocalAgentHost) {
        self.host = host
    }

    private var allTags: [String] {
        Array(Set(sessions.flatMap(\.tags))).sorted()
    }

    private var filteredSessions: [OrganizedSessionRecord] {
        sessions.filter { item in
            let matchFolder = selectedFolderId == nil || item.folderId == selectedFolderId
            let matchTag = selectedTag == nil || item.tags.contains(selectedTag ?? "")
            return matchFolder && matchTag
        }
    }

    public var body: some View {
        List {
            // Folders with drag-and-drop destination
            Section("文件夹（支持拖拽会话归类）") {
                Button {
                    selectedFolderId = nil
                } label: {
                    HStack {
                        Image(systemName: "tray.full.fill")
                            .foregroundStyle(DSTheme3.brandAdaptive)
                        Text("全部会话")
                        Spacer()
                        if selectedFolderId == nil {
                            Image(systemName: "checkmark").foregroundStyle(DSTheme3.brandAdaptive)
                        }
                    }
                }
                .foregroundStyle(.primary)

                ForEach(folders) { folder in
                    HStack(spacing: DSTheme3.s8) {
                        Image(systemName: folder.icon)
                            .foregroundStyle(DSTheme3.brandAdaptive)
                        Text(folder.name)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if selectedFolderId == folder.id {
                            Image(systemName: "checkmark").foregroundStyle(DSTheme3.brandAdaptive)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        DSHaptics.impact(.light)
                        selectedFolderId = folder.id
                    }
                    .dropDestination(for: String.self) { droppedSessionIds, _ in
                        guard let sid = droppedSessionIds.first else { return false }
                        Task {
                            await host.assignSession(sid, toFolder: folder.id)
                            await reloadData()
                            statusBanner = "已将 \(sid) 归类至「\(folder.name)」"
                            DSHaptics.notify(.success)
                        }
                        return true
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task {
                                await host.deleteOrganizerFolder(id: folder.id)
                                if selectedFolderId == folder.id { selectedFolderId = nil }
                                await reloadData()
                            }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }

            // Tag filter strip
            if !allTags.isEmpty {
                Section("标签筛选") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DSTheme3.s8) {
                            DSActionButton("全部标签", variant: selectedTag == nil ? .prominent : .chip) {
                                selectedTag = nil
                            }
                            ForEach(allTags, id: \.self) { tag in
                                DSActionButton("#\(tag)", variant: selectedTag == tag ? .prominent : .chip) {
                                    selectedTag = (selectedTag == tag) ? nil : tag
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            // Draggable sessions + export actions
            Section("会话列表（\(filteredSessions.count)）") {
                if filteredSessions.isEmpty {
                    Text("当前筛选下暂无会话")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredSessions) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.title.isEmpty ? item.sessionId : item.title)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Menu {
                                    Button {
                                        Task { await export(sessionId: item.sessionId, format: "markdown") }
                                    } label: {
                                        Label("导出 Markdown（含工具记录）", systemImage: "doc.plaintext")
                                    }
                                    Button {
                                        Task { await export(sessionId: item.sessionId, format: "html-pdf") }
                                    } label: {
                                        Label("导出 PDF（含工具记录）", systemImage: "doc.richtext")
                                    }
                                    ForEach(folders) { folder in
                                        Button {
                                            Task {
                                                await host.assignSession(item.sessionId, toFolder: folder.id)
                                                await reloadData()
                                            }
                                        } label: {
                                            Label("移至「\(folder.name)」", systemImage: "folder")
                                        }
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .foregroundStyle(DSTheme3.brandAdaptive)
                                        .frame(minWidth: DSTheme3.minTapTarget, minHeight: 32)
                                }
                            }
                            if !item.tags.isEmpty {
                                Text(item.tags.map { "#\($0)" }.joined(separator: "  "))
                                    .font(.caption2)
                                    .foregroundStyle(DSTheme3.activeTeal)
                            }
                        }
                        .draggable(item.sessionId)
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
        .navigationTitle("会话整理与导出")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                DSActionButton("新建文件夹", icon: "folder.badge.plus", variant: .glass) {
                    showCreateFolder = true
                }
            }
        }
        .alert("新建会话文件夹", isPresented: $showCreateFolder) {
            TextField("例如：架构研究、日常工作", text: $newFolderName)
            Button("取消", role: .cancel) { newFolderName = "" }
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                newFolderName = ""
                guard !name.isEmpty else { return }
                Task {
                    await host.createOrganizerFolder(name: name)
                    await reloadData()
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { exportedContent != nil },
            set: { if !$0 { exportedContent = nil } }
        )) {
            NavigationStack {
                ScrollView {
                    Text(exportedContent ?? "")
                        .font(DSTheme3.monoFootnote)
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle(exportFilename)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { exportedContent = nil }
                    }
                }
            }
        }
        .task { await reloadData() }
    }

    private func reloadData() async {
        folders = await host.listOrganizerFolders()
        sessions = await host.listOrganizedSessions()
    }

    private func export(sessionId: String, format: String) async {
        guard let result = await host.exportOrganizedSession(sessionId: sessionId, format: format) else {
            statusBanner = "导出失败，请确认会话已写入索引"
            return
        }
        if format == "html-pdf" {
            #if canImport(UIKit)
            let pdfData = Self.renderHTMLToPDF(html: result.content)
            let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent(result.filename)
            try? pdfData.write(to: tmpURL, options: .atomic)
            statusBanner = "已渲染真实 PDF（\(pdfData.count) 字节）：\(result.filename)"
            #endif
        } else {
            statusBanner = "已生成 Markdown：\(result.filename)"
        }
        exportFilename = result.filename
        exportedContent = result.content
        DSHaptics.notify(.success)
    }

    #if canImport(UIKit)
    private static func renderHTMLToPDF(html: String) -> Data {
        let formatter = UIMarkupTextPrintFormatter(markupText: html)
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(formatter, startingAtPageAt: 0)
        let pageRect = CGRect(x: 0, y: 0, width: 595.2, height: 841.8) // A4
        let printable = pageRect.insetBy(dx: 36, dy: 36)
        renderer.setValue(NSValue(cgRect: pageRect), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: printable), forKey: "printableRect")
        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, pageRect, nil)
        for i in 0..<max(1, renderer.numberOfPages) {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: i, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()
        return data as Data
    }
    #endif
}
