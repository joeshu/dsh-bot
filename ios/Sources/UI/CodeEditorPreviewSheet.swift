import SwiftUI
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Batch 2 — Feature 4: Lightweight syntax-highlighted preview & code editor sheet
/// supporting Markdown, PDF (PDFKit), Image (UIImage), and common languages
/// (Swift / JS / Python / JSON / Shell), with workspace save, clipboard copy, and system share.
public struct CodeEditorPreviewSheet: View {
    let fileURL: URL
    let fileName: String
    let onSaved: () -> Void
    let onOpenInTerminal: ((String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    @State private var textContent = ""
    @State private var isEditing = false
    @State private var statusBanner: String?

    private var ext: String { fileURL.pathExtension.lowercased() }
    private var isImage: Bool { ["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(ext) }
    private var isPDF: Bool { ext == "pdf" }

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
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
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
                } else if isPDF {
                    #if canImport(PDFKit) && canImport(UIKit)
                    PDFKitPreviewRepresentable(url: fileURL)
                    #else
                    Text("PDF 预览仅支持 iOS 设备").foregroundStyle(.secondary).padding()
                    #endif
                } else if isEditing {
                    TextEditor(text: $textContent)
                        .font(DSTheme3.monoFootnote)
                        .padding(DSTheme3.s12)
                } else {
                    ScrollView {
                        Text(Self.highlightSyntax(textContent, ext: ext))
                            .font(DSTheme3.monoFootnote)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(DSTheme3.s16)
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
                    if !isImage && !isPDF {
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
                        #if canImport(UIKit)
                        if !isImage && !isPDF {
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
                if !isImage && !isPDF {
                    textContent = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                }
            }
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
