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

/// Plain text viewer with monospaced right-aligned line numbers and safe large-file truncation via `OutputCut`.
public struct DSBotNumberedTextPreviewView: View {
    public let text: String
    public let showLineNumbers: Bool
    @State private var expanded = false

    public init(text: String, showLineNumbers: Bool = true) {
        self.text = text
        self.showLineNumbers = showLineNumbers
    }

    public var body: some View {
        let cut = OutputCut(text)
        let displayed = expanded ? cut.full : cut.folded
        let lines = displayed.components(separatedBy: "\n")
        let gutterWidth = max(28, CGFloat(String(max(1, lines.count)).count) * 9 + 10)

        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                    HStack(alignment: .top, spacing: 10) {
                        if showLineNumbers {
                            Text("\(idx + 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: gutterWidth, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        Text(line.isEmpty ? " " : line)
                            .font(DSTheme3.monoFootnote)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
                if cut.folds {
                    Button {
                        expanded.toggle()
                    } label: {
                        Text(expanded ? "收起长文本预览" : "展开更多内容（共 \(cut.lines) 行，上限 5 万字）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DSTheme3.brandAdaptive)
                            .padding(.top, 10)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(DSTheme3.s16)
        }
    }
}

/// Lightweight block-level Markdown renderer using SwiftUI `AttributedString(markdown:)`.
public struct DSBotMarkdownPreviewView: View {
    public let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case code(id: Int, lang: String, body: String)
        case quote(id: Int, text: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _), .code(let id, _, _), .quote(let id, _), .paragraph(let id, _):
                return id
            }
        }
    }

    private func parseBlocks(_ source: String) -> [Block] {
        var result: [Block] = []
        let lines = source.components(separatedBy: "\n")
        var idx = 0
        var blockId = 0
        var buffer: [String] = []

        func flushParagraph() {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.paragraph(id: blockId, text: joined))
                blockId += 1
            }
            buffer.removeAll(keepingCapacity: true)
        }

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                idx += 1
                var codeLines: [String] = []
                while idx < lines.count && !lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[idx])
                    idx += 1
                }
                result.append(.code(id: blockId, lang: lang, body: codeLines.joined(separator: "\n")))
                blockId += 1
                idx += 1
                continue
            }
            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }.count
                if hashes >= 1 && hashes <= 6 && trimmed.dropFirst(hashes).first == " " {
                    flushParagraph()
                    let title = String(trimmed.dropFirst(hashes + 1))
                    result.append(.heading(id: blockId, level: hashes, text: title))
                    blockId += 1
                    idx += 1
                    continue
                }
            }
            if trimmed.hasPrefix("> ") {
                flushParagraph()
                result.append(.quote(id: blockId, text: String(trimmed.dropFirst(2))))
                blockId += 1
                idx += 1
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
            } else {
                buffer.append(line)
            }
            idx += 1
        }
        flushParagraph()
        return result
    }

    private func inlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(parseBlocks(markdown)) { block in
                    switch block {
                    case .heading(_, let level, let text):
                        Text(inlineMarkdown(text))
                            .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                            .padding(.top, level <= 2 ? 6 : 2)
                            .textSelection(.enabled)
                    case .code(_, let lang, let body):
                        VStack(alignment: .leading, spacing: 4) {
                            if !lang.isEmpty {
                                Text(lang)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(body)
                                    .font(DSTheme3.monoFootnote)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DSTheme.surfaceSecondary)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    case .quote(_, let text):
                        HStack(alignment: .top, spacing: 10) {
                            Rectangle()
                                .fill(DSTheme3.brandAdaptive)
                                .frame(width: 3)
                            Text(inlineMarkdown(text))
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    case .paragraph(_, let text):
                        Text(inlineMarkdown(text))
                            .font(.body)
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DSTheme3.s16)
        }
    }
}
