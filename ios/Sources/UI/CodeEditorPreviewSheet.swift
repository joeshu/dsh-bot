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
    @State private var activeRenderer: DSBotFileRenderer
    @State private var statusBanner: String?
    #if canImport(PencilKit) && canImport(UIKit)
    @State private var showMarkupCanvas = false
    #endif

    private var candidates: [DSBotFileRenderer] {
        DSBotFileRenderer.candidates(for: fileName)
    }
    private var ext: String { fileURL.pathExtension.lowercased() }
    private var isImage: Bool { activeRenderer == .image }
    private var isWebPreview: Bool { activeRenderer == .webPreview }
    private var isPDF: Bool { activeRenderer == .pdf }
    private var isQuickLook: Bool { activeRenderer == .quickLook }
    private var isEditableText: Bool { activeRenderer == .text || activeRenderer == .markdown || activeRenderer == .webPreview }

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
        self._activeRenderer = State(initialValue: DSBotFileRenderer.candidates(for: fileName).first ?? .text)
    }
    #endif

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
                            .font(DSTheme3.monoFootnote)
                            .padding(DSTheme3.s12)
                    } else if activeRenderer == .markdown {
                        DSBotMarkdownPreviewView(markdown: textContent)
                    } else if showLineNumbers {
                        DSBotNumberedTextPreviewView(text: textContent, showLineNumbers: true)
                    } else {
                        ScrollView {
                            Text(Self.highlightSyntax(textContent, ext: ext))
                                .font(DSTheme3.monoFootnote)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(DSTheme3.s16)
                        }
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
                                Label(showLineNumbers ? "隐藏行号（高亮视图）" : "显示行号", systemImage: "list.number")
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

    private static let keywords = [
        "import", "export", "function", "async", "await", "const", "let", "return", "class",
        "struct", "public", "private", "func", "var", "if", "else", "guard", "for", "def", "try", "catch",
    ]

    private static func highlightSyntax(_ code: String, ext: String) -> AttributedString {
        var attr = AttributedString(code)
        guard ["swift", "js", "mjs", "ts", "py", "json", "sh", "md"].contains(ext) else { return attr }
        for kw in keywords {
            let pattern = "\\b\(kw)\\b"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = code as NSString
                for match in regex.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
                    if let swiftRange = Range(match.range, in: code),
                       let attrStart = AttributedString.Index(swiftRange.lowerBound, within: attr),
                       let attrEnd = AttributedString.Index(swiftRange.upperBound, within: attr) {
                        attr[attrStart..<attrEnd].foregroundColor = DSTheme3.brandAdaptive
                        attr[attrStart..<attrEnd].font = .footnote.monospaced().weight(.semibold)
                    }
                }
            }
        }
        return attr
    }
}

#if canImport(PDFKit) && canImport(UIKit)
private struct PDFKitPreviewRepresentable: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(url: url)
        return view
    }
    func updateUIView(_ uiView: PDFView, context: Context) {}
}
#endif
