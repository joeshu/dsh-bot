import SwiftUI
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(QuickLook)
import QuickLook
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Unified file preview & lightweight code editor sheet (F1 + F4):
/// - Office documents (Word / Excel / PPT / iWork) & media → native QuickLook (`DSBotQuickLookView`)
/// - Markdown → rendered preview (`DSBotMarkdownPreviewView`) with toggle to numbered source
/// - Plain text & code → line-numbered view (`DSBotNumberedTextPreviewView`) with syntax highlight / edit mode
/// - Images → fit preview with PencilKit markup (`MarkupCanvas`) button for F4 circle-to-edit.
public struct CodeEditorPreviewSheet: View {
    let fileURL: URL
    let fileName: String
    let onSaved: () -> Void
    let onOpenInTerminal: ((String) -> Void)?
    #if canImport(UIKit)
    let onAnnotatedImage: ((UIImage) -> Void)?
    #endif
    @Environment(\.dismiss) private var dismiss

    @State private var textContent = ""
    @State private var isEditing = false
    @State private var showLineNumbers = true
    @State private var wrapLines: Bool
    @State private var fontSize: CGFloat = 12.5
    @State private var showSearchBar = false
    @State private var searchQuery = ""
    @State private var copiedRecently = false
    @State private var activeRenderer: DSBotFileRenderer
    @State private var statusBanner: String?
    #if canImport(PencilKit) && canImport(UIKit)
    @State private var showMarkupCanvas = false
    #endif

    private var candidates: [DSBotFileRenderer] {
        DSBotFileRenderer.candidates(for: fileName)
    }
    private var ext: String { fileURL.pathExtension.lowercased() }
    private var languageInfo: DSCodeLanguage { DSCodeLanguage.detect(fileExtension: ext) }
    private var isImage: Bool { activeRenderer == .image }
    private var isWebPreview: Bool { activeRenderer == .webPreview }
    private var isPDF: Bool { activeRenderer == .pdf }
    private var isQuickLook: Bool { activeRenderer == .quickLook }
    private var isEditableText: Bool { activeRenderer == .text || activeRenderer == .markdown || activeRenderer == .webPreview }

    private var lineCount: Int {
        textContent.isEmpty ? 0 : textContent.components(separatedBy: "\n").count
    }

    private var formattedSize: String {
        let bytes = textContent.utf8.count
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private var searchMatchCount: Int {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return 0 }
        return textContent.components(separatedBy: "\n").filter { $0.localizedCaseInsensitiveContains(q) }.count
    }

    #if canImport(UIKit)
    public init(
        fileURL: URL,
        fileName: String,
        onSaved: @escaping () -> Void,
        onOpenInTerminal: ((String) -> Void)? = nil,
        onAnnotatedImage: ((UIImage) -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.onSaved = onSaved
        self.onOpenInTerminal = onOpenInTerminal
        self.onAnnotatedImage = onAnnotatedImage
        let ext = fileURL.pathExtension.lowercased()
        self._wrapLines = State(initialValue: DSCodeLanguage.detect(fileExtension: ext).defaultWrap)
        self._activeRenderer = State(initialValue: DSBotFileRenderer.candidates(for: fileName).first ?? .text)
    }
    #else
    public init(
        fileURL: URL,
        fileName: String,
        onSaved: @escaping () -> Void,
        onOpenInTerminal: ((String) -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.onSaved = onSaved
        self.onOpenInTerminal = onOpenInTerminal
        let ext = fileURL.pathExtension.lowercased()
        self._wrapLines = State(initialValue: DSCodeLanguage.detect(fileExtension: ext).defaultWrap)
        self._activeRenderer = State(initialValue: DSBotFileRenderer.candidates(for: fileName).first ?? .text)
    }
    #endif

    @ViewBuilder
    private var textControlsBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(languageInfo.accent)
                        .frame(width: 7, height: 7)
                    Text(languageInfo.displayName)
                        .font(.caption.weight(.semibold))
                    Text("· \(lineCount) 行 · \(formattedSize)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)

                Spacer(minLength: 4)

                if activeRenderer == .text && !isEditing {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showSearchBar.toggle()
                            if !showSearchBar { searchQuery = "" }
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(showSearchBar ? DSTheme.brand : Color.secondary)
                            .frame(width: 26, height: 24)
                            .background(showSearchBar ? DSTheme.brand.opacity(0.14) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("文件内搜索")

                    Button {
                        wrapLines.toggle()
                        DSHaptics.impact(.light)
                    } label: {
                        Image(systemName: "text.word.spacing")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(wrapLines ? DSTheme.brand : Color.secondary)
                            .frame(width: 26, height: 24)
                            .background(wrapLines ? DSTheme.brand.opacity(0.14) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(wrapLines ? "关闭自动换行" : "开启自动换行")

                    Button {
                        showLineNumbers.toggle()
                        DSHaptics.impact(.light)
                    } label: {
                        Image(systemName: "list.number")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(showLineNumbers ? DSTheme.brand : Color.secondary)
                            .frame(width: 26, height: 24)
                            .background(showLineNumbers ? DSTheme.brand.opacity(0.14) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(showLineNumbers ? "隐藏行号" : "显示行号")

                    HStack(spacing: 2) {
                        Button {
                            fontSize = max(10.5, fontSize - 1)
                        } label: {
                            Text("A-")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        Button {
                            fontSize = min(18, fontSize + 1)
                        } label: {
                            Text("A+")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                    }
                    .background(DSTheme.surfacePrimary.opacity(0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                if ext == "json" && !isEditing {
                    Button {
                        formatJSONIfPossible()
                    } label: {
                        Image(systemName: "curlybraces")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DSTheme.brand)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("格式化 JSON")
                }

                #if canImport(UIKit)
                Button {
                    UIPasteboard.general.string = textContent
                    copiedRecently = true
                    statusBanner = "已复制全部内容（\(lineCount) 行）"
                    DSHaptics.impact(.light)
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copiedRecently = false
                    }
                } label: {
                    Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(copiedRecently ? DSTheme.success : DSTheme.brand)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                .help("复制全文")
                #endif
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            if showSearchBar && activeRenderer == .text && !isEditing {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("在当前文件中搜索关键词…", text: $searchQuery)
                        .font(.caption)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchQuery.isEmpty {
                        Text("命中 \(searchMatchCount) 行")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(searchMatchCount > 0 ? DSTheme.brand : Color.secondary)
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DSTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 7)
            }
        }
        .background(DSTheme.surfaceSecondary.opacity(0.75))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func formatJSONIfPossible() {
        guard let data = textContent.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let formatted = String(data: pretty, encoding: .utf8) else {
            statusBanner = "JSON 格式无效，无法美化"
            return
        }
        textContent = formatted
        statusBanner = "已美化 JSON 排版"
        DSHaptics.notify(.success)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if candidates.count > 1 && !isEditing {
                    Picker("预览模式", selection: $activeRenderer) {
                        ForEach(candidates, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, DSTheme3.s16)
                    .padding(.vertical, 8)
                }

                if isEditableText && (activeRenderer == .text || activeRenderer == .markdown) {
                    textControlsBar
                }

                Group {
                    if isImage {
                        #if canImport(UIKit)
                        if let uiImage = UIImage(contentsOfFile: fileURL.path) {
                            ScrollView {
                                Image(uiImage: uiImage)
                                    .resizable()
                                    .scaledToFit()
                                    .padding()
                            }
                        } else {
                            Text("无法解码图片文件").foregroundStyle(.secondary).padding()
                        }
                        #endif
                    } else if isWebPreview && !isEditing {
                        #if canImport(WebKit) && canImport(UIKit)
                        DSBotSandboxedWebPreviewView(url: fileURL)
                            .ignoresSafeArea(edges: .bottom)
                        #else
                        Text("SVG/HTML 可视化预览仅支持 iOS 设备").foregroundStyle(.secondary).padding()
                        #endif
                    } else if isPDF {
                        #if canImport(PDFKit) && canImport(UIKit)
                        PDFKitPreviewRepresentable(url: fileURL)
                        #else
                        Text("PDF 预览仅支持 iOS 设备").foregroundStyle(.secondary).padding()
                        #endif
                    } else if isQuickLook {
                        #if canImport(QuickLook) && canImport(UIKit)
                        if DSBotQuickLookView.canPreview(fileURL) {
                            DSBotQuickLookView(url: fileURL)
                                .ignoresSafeArea(edges: .bottom)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "doc.questionmark")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("系统快速查看暂不支持此格式，可通过右上角“系统分享”用其他应用打开。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        #else
                        Text("QuickLook 预览仅支持 iOS 设备").foregroundStyle(.secondary).padding()
                        #endif
                    } else if isEditing {
                        TextEditor(text: $textContent)
                            .font(.system(size: fontSize, design: .monospaced))
                            .padding(DSTheme3.s12)
                    } else if activeRenderer == .markdown {
                        DSBotMarkdownPreviewView(markdown: textContent)
                    } else {
                        DSBotNumberedTextPreviewView(
                            text: textContent,
                            fileExtension: ext,
                            showLineNumbers: showLineNumbers,
                            wrapLines: wrapLines,
                            fontSize: fontSize,
                            searchQuery: searchQuery
                        )
                    }
                }

                if let statusBanner {
                    Text(statusBanner)
                        .font(.caption)
                        .foregroundStyle(DSTheme3.activeTeal)
                        .padding(.vertical, 6)
                }
            }
            .navigationTitle(fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    #if canImport(PencilKit) && canImport(UIKit)
                    if isImage, onAnnotatedImage != nil, UIImage(contentsOfFile: fileURL.path) != nil {
                        Button {
                            showMarkupCanvas = true
                        } label: {
                            Label("标注", systemImage: "pencil.tip.crop.circle")
                        }
                    }
                    #endif

                    if isEditableText {
                        Button(isEditing ? "保存" : "编辑") {
                            if isEditing {
                                do {
                                    try textContent.write(to: fileURL, atomically: true, encoding: .utf8)
                                    isEditing = false
                                    statusBanner = "已保存回工作区"
                                    DSHaptics.notify(.success)
                                    onSaved()
                                } catch {
                                    statusBanner = "保存失败：\(error.localizedDescription)"
                                }
                            } else {
                                isEditing = true
                            }
                        }
                    }

                    Menu {
                        if activeRenderer == .text && !isEditing {
                            Button {
                                showLineNumbers.toggle()
                            } label: {
                                Label(showLineNumbers ? "隐藏行号" : "显示行号", systemImage: "list.number")
                            }
                            Button {
                                wrapLines.toggle()
                            } label: {
                                Label(wrapLines ? "关闭自动换行" : "开启自动换行", systemImage: "text.word.spacing")
                            }
                        }
                        #if canImport(UIKit)
                        if isEditableText {
                            Button {
                                UIPasteboard.general.string = textContent
                                statusBanner = "已复制到剪贴板"
                                DSHaptics.impact(.light)
                            } label: {
                                Label("复制内容到剪贴板", systemImage: "doc.on.doc")
                            }
                        }
                        #endif
                        ShareLink(item: fileURL) {
                            Label("系统分享 / 导出", systemImage: "square.and.arrow.up")
                        }
                        if let onOpenInTerminal {
                            Button {
                                onOpenInTerminal(fileURL.deletingLastPathComponent().lastPathComponent)
                            } label: {
                                Label("在 iSH 终端打开所在目录", systemImage: "terminal")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .onAppear {
                if isEditableText {
                    textContent = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                }
            }
            #if canImport(PencilKit) && canImport(UIKit)
            .fullScreenCover(isPresented: $showMarkupCanvas) {
                if let uiImage = UIImage(contentsOfFile: fileURL.path) {
                    MarkupCanvas(picture: uiImage) { marked in
                        onAnnotatedImage?(marked)
                        dismiss()
                    }
                }
            }
            #endif
        }
    }
}

#if canImport(PDFKit) && canImport(UIKit)
private struct PDFKitPreviewRepresentable: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(url: url)
        return view
    }
    func updateUIView(_ uiView: PDFView, context: Context) {}
}
#endif

