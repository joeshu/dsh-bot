// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Views/FilesView.swift (FileRenderer, QuickLookView, numbered text & Markdown preview)
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: decoupled from Fish Pocket EnginePaths/FileContentView, uses DS-Bot OutputCut for large files,
// supports iOS 16.4+ QuickLook (Office/media), rendered Markdown preview, and line-numbered plain text preview.

import Foundation
import SwiftUI
#if canImport(QuickLook)
import QuickLook
#endif
#if canImport(WebKit)
import WebKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// How a file can be shown, picked by extension (ported from Fish Pocket's `FileRenderer`).
public enum DSBotFileRenderer: Hashable, Sendable {
    case text
    case markdown
    case image
    case webPreview
    case pdf
    case quickLook

    public var label: String {
        switch self {
        case .text: return "纯文本"
        case .markdown: return "Markdown"
        case .image: return "图片"
        case .webPreview: return "可视化"
        case .pdf: return "PDF"
        case .quickLook: return "快速查看"
        }
    }

    private static let images: Set<String> = [
        "png", "jpg", "jpeg", "webp", "bmp", "ico", "heic", "heif", "tiff", "tif", "avif", "gif"
    ]

    private static let webArtifacts: Set<String> = [
        "svg", "html", "htm"
    ]

    /// Office documents and binary media formats handled by system QuickLook (`QLPreviewController`).
    private static let officeAndBinary: Set<String> = [
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers", "key", "rtf",
        "mp4", "mov", "avi", "mkv", "webm", "m4v", "mp3", "wav", "flac", "ogg", "m4a", "aac",
        "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar",
        "exe", "dll", "so", "dylib", "bin", "o", "class", "pyc", "wasm", "sqlite", "db", "psd", "ai", "sketch"
    ]

    public static func isPicture(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return images.contains(ext)
    }

    public static func isOfficeDocument(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers", "key", "rtf"].contains(ext)
    }

    /// Renderers in open-mode order; the first entry is the default renderer.
    public static func candidates(for name: String) -> [DSBotFileRenderer] {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "md" || ext == "markdown" { return [.markdown, .text] }
        if webArtifacts.contains(ext) { return [.webPreview, .text] }
        if images.contains(ext) { return [.image] }
        if ext == "pdf" { return [.pdf, .quickLook] }
        if officeAndBinary.contains(ext) { return [.quickLook] }
        return [.text]
    }
}

#if canImport(WebKit) && canImport(UIKit)
/// Offline sandboxed WKWebView for rendering locally generated `.svg` and `.html` charts/reports
/// without allowing external network navigation.
public struct DSBotSandboxedWebPreviewView: UIViewRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(rootDir: url.deletingLastPathComponent())
    }

    public func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        context.coordinator.lastLoadedURL = url
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return webView
    }

    public func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastLoadedURL != url {
            context.coordinator.lastLoadedURL = url
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    public final class Coordinator: NSObject, WKNavigationDelegate {
        let rootDir: URL
        var lastLoadedURL: URL?

        init(rootDir: URL) {
            self.rootDir = rootDir
        }

        public func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = (target.scheme ?? "").lowercased()
            if scheme == "file" || scheme == "about" || scheme == "data" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}
#endif

#if canImport(QuickLook) && canImport(UIKit)
/// System Quick Look viewer embedded inside a SwiftUI sheet: Word, Excel, PowerPoint,
/// iWork, audio and video render natively without custom parsers.
public struct DSBotQuickLookView: UIViewControllerRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public static func canPreview(_ url: URL) -> Bool {
        QLPreviewController.canPreview(url as NSURL)
    }

    public func makeCoordinator() -> Source {
        Source(url: url)
    }

    public func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    public func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        controller.reloadData()
    }

    public final class Source: NSObject, QLPreviewControllerDataSource {
        public var url: URL
        public init(url: URL) { self.url = url }
        public func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        public func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
#endif

/// Language metadata & display defaults for code/text files opened in preview sheets.
public struct DSCodeLanguage {
    public let displayName: String
    public let accent: Color
    public let defaultWrap: Bool
    public let highlightEnabled: Bool

    public static func detect(fileExtension rawExt: String) -> DSCodeLanguage {
        let ext = rawExt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch ext {
        case "py": return DSCodeLanguage(displayName: "Python", accent: .blue, defaultWrap: false, highlightEnabled: true)
        case "js", "mjs", "cjs", "jsx": return DSCodeLanguage(displayName: "JavaScript", accent: .orange, defaultWrap: false, highlightEnabled: true)
        case "ts", "tsx": return DSCodeLanguage(displayName: "TypeScript", accent: .blue, defaultWrap: false, highlightEnabled: true)
        case "swift": return DSCodeLanguage(displayName: "Swift", accent: .orange, defaultWrap: false, highlightEnabled: true)
        case "json", "jsonl": return DSCodeLanguage(displayName: "JSON", accent: .teal, defaultWrap: false, highlightEnabled: true)
        case "md", "markdown": return DSCodeLanguage(displayName: "Markdown", accent: .purple, defaultWrap: true, highlightEnabled: true)
        case "sh", "bash", "zsh": return DSCodeLanguage(displayName: "Shell", accent: .green, defaultWrap: false, highlightEnabled: true)
        case "yml", "yaml": return DSCodeLanguage(displayName: "YAML", accent: .indigo, defaultWrap: false, highlightEnabled: true)
        case "toml", "ini", "conf", "env": return DSCodeLanguage(displayName: ext.uppercased(), accent: .indigo, defaultWrap: false, highlightEnabled: true)
        case "html", "htm", "xml", "svg": return DSCodeLanguage(displayName: ext.uppercased(), accent: .pink, defaultWrap: false, highlightEnabled: true)
        case "css", "scss": return DSCodeLanguage(displayName: ext.uppercased(), accent: .cyan, defaultWrap: false, highlightEnabled: true)
        case "sql": return DSCodeLanguage(displayName: "SQL", accent: .cyan, defaultWrap: false, highlightEnabled: true)
        case "c", "h", "cpp", "hpp", "cc": return DSCodeLanguage(displayName: "C/C++", accent: .blue, defaultWrap: false, highlightEnabled: true)
        case "go": return DSCodeLanguage(displayName: "Go", accent: .cyan, defaultWrap: false, highlightEnabled: true)
        case "rs": return DSCodeLanguage(displayName: "Rust", accent: .orange, defaultWrap: false, highlightEnabled: true)
        case "csv", "tsv": return DSCodeLanguage(displayName: ext.uppercased(), accent: .green, defaultWrap: false, highlightEnabled: false)
        case "log": return DSCodeLanguage(displayName: "Log", accent: .secondary, defaultWrap: true, highlightEnabled: false)
        case "txt", "": return DSCodeLanguage(displayName: "Plain Text", accent: .secondary, defaultWrap: true, highlightEnabled: false)
        default: return DSCodeLanguage(displayName: ext.uppercased(), accent: .secondary, defaultWrap: true, highlightEnabled: false)
        }
    }
}

/// Fast, line-scoped multi-token syntax highlighter for code and structured text files.
public enum DSCodeSyntaxHighlighter {
    private static let keywordRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\b(import|from|export|default|function|async|await|const|let|var|return|class|struct|enum|protocol|extension|public|private|internal|fileprivate|static|func|init|if|else|elif|guard|switch|case|break|continue|for|in|while|do|try|catch|except|finally|throw|throws|raise|def|lambda|with|as|pass|yield|match|SELECT|FROM|WHERE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|TABLE|ORDER|BY|GROUP|LIMIT|JOIN|AND|OR|NOT)\\b"
    )
    private static let literalRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\b(true|false|null|nil|none|True|False|None|self|this|super|undefined|NaN|Infinity)\\b"
    )
    private static let numberRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\b(0x[0-9a-fA-F]+|\\d+(?:\\.\\d+)?)\\b"
    )
    private static let stringRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'|`(?:\\\\.|[^`\\\\])*`"
    )
    private static let jsonKeyRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\"(?:\\\\.|[^\"\\\\])*\"(?=\\s*:)"
    )
    private static let decoratorRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "@[A-Za-z_][A-Za-z0-9_]*"
    )
    private static let commentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?://.*$|#.*$|/\\*.*\\*/)"
    )

    public static func highlightLine(_ line: String, fileExtension: String, searchQuery: String = "") -> AttributedString {
        guard !line.isEmpty else { return AttributedString(" ") }
        var attr = AttributedString(line)
        let lang = DSCodeLanguage.detect(fileExtension: fileExtension)
        let nsLine = line as NSString
        let fullRange = NSRange(location: 0, length: nsLine.length)

        func apply(_ regex: NSRegularExpression?, color: Color, bold: Bool = false) {
            guard let regex else { return }
            for match in regex.matches(in: line, range: fullRange) {
                guard let strRange = Range(match.range, in: line),
                      let attrRange = Range(strRange, in: attr) else { continue }
                attr[attrRange].foregroundColor = color
                if bold {
                    attr[attrRange].inlinePresentationIntent = .stronglyEmphasized
                }
            }
        }

        if lang.highlightEnabled {
            let ext = fileExtension.lowercased()
            if ext == "md" || ext == "markdown" {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#") {
                    attr.foregroundColor = .purple
                    attr.inlinePresentationIntent = .stronglyEmphasized
                } else if trimmed.hasPrefix(">") {
                    attr.foregroundColor = .secondary
                } else if trimmed.hasPrefix("```") {
                    attr.foregroundColor = .teal
                } else {
                    apply(stringRegex, color: .orange)
                }
            } else {
                apply(numberRegex, color: .blue)
                apply(literalRegex, color: .teal, bold: true)
                apply(keywordRegex, color: .purple, bold: true)
                apply(decoratorRegex, color: .indigo)
                apply(stringRegex, color: .orange)
                if ext == "json" || ext == "jsonl" {
                    apply(jsonKeyRegex, color: .teal, bold: true)
                }
                apply(commentRegex, color: .secondary)
            }
        }

        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            var searchStart = line.startIndex
            while searchStart < line.endIndex,
                  let found = line.range(of: trimmedQuery, options: .caseInsensitive, range: searchStart..<line.endIndex) {
                if let attrRange = Range(found, in: attr) {
                    attr[attrRange].backgroundColor = Color.yellow.opacity(0.42)
                    attr[attrRange].foregroundColor = .primary
                }
                searchStart = found.upperBound
            }
        }

        return attr
    }
}

/// IDE-style code & plain text viewer with syntax highlighting, optional line numbers,
/// soft-wrap vs horizontal-scroll toggle, search highlighting, and safe large-file truncation via `OutputCut`.
public struct DSBotNumberedTextPreviewView: View {
    public let text: String
    public let fileExtension: String
    public let showLineNumbers: Bool
    public let wrapLines: Bool
    public let fontSize: CGFloat
    public let searchQuery: String
    @State private var expanded = false

    public init(
        text: String,
        fileExtension: String = "",
        showLineNumbers: Bool = true,
        wrapLines: Bool = false,
        fontSize: CGFloat = 12.5,
        searchQuery: String = ""
    ) {
        self.text = text
        self.fileExtension = fileExtension
        self.showLineNumbers = showLineNumbers
        self.wrapLines = wrapLines
        self.fontSize = fontSize
        self.searchQuery = searchQuery
    }

    private func linesContent(lines: [String], cut: OutputCut, gutterWidth: CGFloat) -> some View {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                let isMatch = !trimmedQuery.isEmpty && line.localizedCaseInsensitiveContains(trimmedQuery)
                HStack(alignment: .top, spacing: 0) {
                    if showLineNumbers {
                        Text("\(idx + 1)")
                            .font(.system(size: max(10, fontSize - 1.5), design: .monospaced))
                            .foregroundStyle(isMatch ? DSTheme.brand : Color.secondary.opacity(0.65))
                            .frame(width: gutterWidth, alignment: .trailing)
                            .padding(.trailing, 8)
                            .padding(.vertical, 2.5)
                            .accessibilityHidden(true)

                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 0.75)
                            .padding(.trailing, 10)
                    }

                    Text(DSCodeSyntaxHighlighter.highlightLine(line, fileExtension: fileExtension, searchQuery: trimmedQuery))
                        .font(.system(size: fontSize, design: .monospaced))
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: !wrapLines, vertical: true)
                        .frame(maxWidth: wrapLines ? .infinity : nil, alignment: .leading)
                        .padding(.vertical, 2.5)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, showLineNumbers ? 8 : 14)
                .background(
                    isMatch
                        ? Color.yellow.opacity(0.14)
                        : (idx % 2 == 1 ? Color.primary.opacity(0.018) : Color.clear)
                )
            }

            if cut.folds {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.up.circle" : "chevron.down.circle")
                        Text(expanded ? "收起长文本预览" : "展开更多内容（共 \(cut.lines) 行，上限 5 万字）")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DSTheme3.brandAdaptive)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 10)
    }

    public var body: some View {
        let cut = OutputCut(text)
        let displayed = expanded ? cut.full : cut.folded
        let lines = displayed.components(separatedBy: "\n")
        let gutterWidth = max(30, CGFloat(String(max(1, lines.count)).count) * 8.5 + 12)

        Group {
            if wrapLines {
                ScrollView(.vertical) {
                    linesContent(lines: lines, cut: cut, gutterWidth: gutterWidth)
                }
            } else {
                ScrollView([.vertical, .horizontal]) {
                    linesContent(lines: lines, cut: cut, gutterWidth: gutterWidth)
                }
            }
        }
        .background(DSTheme.surfaceSecondary.opacity(0.42))
    }
}

/// Full-featured Markdown document renderer backed by `DSMarkdownText` (tables, lists, headings,
/// blockquotes, horizontal rules, and syntax-highlighted code blocks with copy buttons).
public struct DSBotMarkdownPreviewView: View {
    public let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                DSMarkdownText(markdown)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .background(DSTheme.surfacePrimary)
    }
}

