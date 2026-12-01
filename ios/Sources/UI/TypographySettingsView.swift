import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Font family style selectable for UI components.
public enum DSFontDesignOption: String, CaseIterable, Identifiable, Sendable {
    case `default` = "default"
    case rounded = "rounded"
    case serif = "serif"
    case monospaced = "monospaced"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .default: return "系统默认"
        case .rounded: return "圆润现代"
        case .serif: return "优雅衬线"
        case .monospaced: return "等宽极客"
        }
    }

    public var swiftUIDesign: Font.Design {
        switch self {
        case .default: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .monospaced: return .monospaced
        }
    }
}

/// Global per-component typography preferences persisted in UserDefaults.
/// Controls chat body, code blocks, tool cards, composer input, headings, and metadata captions independently.
@MainActor
public final class DSTypographySettings: ObservableObject {
    public static let shared = DSTypographySettings()

    private enum Keys {
        static let chatBodySize = "dsbot.typography.chatBodySize"
        static let codeBlockSize = "dsbot.typography.codeBlockSize"
        static let toolCardSize = "dsbot.typography.toolCardSize"
        static let composerSize = "dsbot.typography.composerSize"
        static let headingSize = "dsbot.typography.headingSize"
        static let metaCaptionSize = "dsbot.typography.metaCaptionSize"
        static let lineSpacing = "dsbot.typography.lineSpacing"
        static let fontDesign = "dsbot.typography.fontDesign"
    }

    @Published public var chatBodySize: Double {
        didSet { UserDefaults.standard.set(chatBodySize, forKey: Keys.chatBodySize) }
    }
    @Published public var codeBlockSize: Double {
        didSet { UserDefaults.standard.set(codeBlockSize, forKey: Keys.codeBlockSize) }
    }
    @Published public var toolCardSize: Double {
        didSet { UserDefaults.standard.set(toolCardSize, forKey: Keys.toolCardSize) }
    }
    @Published public var composerSize: Double {
        didSet { UserDefaults.standard.set(composerSize, forKey: Keys.composerSize) }
    }
    @Published public var headingSize: Double {
        didSet { UserDefaults.standard.set(headingSize, forKey: Keys.headingSize) }
    }
    @Published public var metaCaptionSize: Double {
        didSet { UserDefaults.standard.set(metaCaptionSize, forKey: Keys.metaCaptionSize) }
    }
    @Published public var lineSpacing: Double {
        didSet { UserDefaults.standard.set(lineSpacing, forKey: Keys.lineSpacing) }
    }
    @Published public var fontDesign: DSFontDesignOption {
        didSet { UserDefaults.standard.set(fontDesign.rawValue, forKey: Keys.fontDesign) }
    }

    private init() {
        let d = UserDefaults.standard
        let load: (String, Double, ClosedRange<Double>) -> Double = { key, fallback, range in
            let v = d.object(forKey: key) as? Double ?? fallback
            return min(max(v, range.lowerBound), range.upperBound)
        }
        self.chatBodySize = load(Keys.chatBodySize, 15.0, 12.0...22.0)
        self.codeBlockSize = load(Keys.codeBlockSize, 12.5, 10.0...18.0)
        self.toolCardSize = load(Keys.toolCardSize, 12.0, 10.0...16.0)
        self.composerSize = load(Keys.composerSize, 15.0, 13.0...20.0)
        self.headingSize = load(Keys.headingSize, 16.5, 14.0...22.0)
        self.metaCaptionSize = load(Keys.metaCaptionSize, 11.0, 9.0...14.0)
        self.lineSpacing = load(Keys.lineSpacing, 4.0, 1.0...9.0)
        let rawDesign = d.string(forKey: Keys.fontDesign) ?? DSFontDesignOption.default.rawValue
        self.fontDesign = DSFontDesignOption(rawValue: rawDesign) ?? .default
    }

    public var chatBodyFont: Font {
        .system(size: chatBodySize, weight: .regular, design: fontDesign.swiftUIDesign)
    }

    public var codeBlockFont: Font {
        .system(size: codeBlockSize, weight: .regular, design: .monospaced)
    }

    public var toolCardFont: Font {
        .system(size: toolCardSize, weight: .semibold, design: fontDesign.swiftUIDesign)
    }

    public var toolPillFont: Font {
        .system(size: max(10.0, toolCardSize - 1.0), weight: .medium, design: .monospaced)
    }

    public var composerFont: Font {
        .system(size: composerSize, weight: .regular, design: fontDesign.swiftUIDesign)
    }

    public func headingFont(level: Int) -> Font {
        let delta: Double = level <= 1 ? 2.5 : (level == 2 ? 1.0 : 0.0)
        return .system(size: headingSize + delta, weight: level <= 2 ? .bold : .semibold, design: fontDesign.swiftUIDesign)
    }

    public var metaCaptionFont: Font {
        .system(size: metaCaptionSize, weight: .regular, design: fontDesign.swiftUIDesign)
    }

    public var summaryLabel: String {
        "正文 \(Int(chatBodySize))pt · 代码 \(String(format: "%.1f", codeBlockSize))pt · \(fontDesign.label)"
    }

    public func applyCompactPreset() {
        chatBodySize = 14.0
        codeBlockSize = 11.5
        toolCardSize = 11.5
        composerSize = 14.0
        headingSize = 15.5
        metaCaptionSize = 10.5
        lineSpacing = 3.0
    }

    public func applyStandardPreset() {
        chatBodySize = 15.0
        codeBlockSize = 12.5
        toolCardSize = 12.0
        composerSize = 15.0
        headingSize = 16.5
        metaCaptionSize = 11.0
        lineSpacing = 4.0
        fontDesign = .default
    }

    public func applyLargePreset() {
        chatBodySize = 17.5
        codeBlockSize = 14.0
        toolCardSize = 13.5
        composerSize = 17.0
        headingSize = 19.0
        metaCaptionSize = 12.5
        lineSpacing = 5.5
    }
}

/// Settings page allowing independent font size, spacing, and family customization
/// for every major UI component with a live interactive chat preview.
public struct TypographySettingsView: View {
    @ObservedObject private var settings = DSTypographySettings.shared

    public init() {}

    public var body: some View {
        List {
            Section("实时效果预览") {
                livePreviewCard
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                    .listRowBackground(Color.clear)
            }

            Section("一键排版预设") {
                HStack(spacing: 10) {
                    presetButton(title: "紧凑精致", subtitle: "14pt", tint: .indigo) {
                        settings.applyCompactPreset()
                    }
                    presetButton(title: "标准舒适", subtitle: "15pt", tint: DSTheme.brand) {
                        settings.applyStandardPreset()
                    }
                    presetButton(title: "大字护眼", subtitle: "17.5pt", tint: DSTheme.success) {
                        settings.applyLargePreset()
                    }
                }
                .padding(.vertical, 4)

                Picker("全局字体风格", selection: $settings.fontDesign) {
                    ForEach(DSFontDesignOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
            }

            Section("各构件字体大小") {
                fontSliderRow(
                    title: "聊天正文",
                    subtitle: "对话气泡与 Markdown 段落",
                    icon: "text.bubble.fill",
                    tint: DSTheme.brand,
                    value: $settings.chatBodySize,
                    range: 12...22,
                    step: 0.5
                )
                fontSliderRow(
                    title: "标题与章节",
                    subtitle: "Markdown H1/H2/H3 与卡片标题",
                    icon: "textformat.size.larger",
                    tint: .purple,
                    value: $settings.headingSize,
                    range: 14...22,
                    step: 0.5
                )
                fontSliderRow(
                    title: "代码块与终端",
                    subtitle: "等宽代码、命令与 JSON 输出",
                    icon: "chevron.left.forwardslash.chevron.right",
                    tint: .teal,
                    value: $settings.codeBlockSize,
                    range: 10...18,
                    step: 0.5
                )
                fontSliderRow(
                    title: "工具调用卡片",
                    subtitle: "工具状态栏与执行步骤标签",
                    icon: "wrench.and.screwdriver.fill",
                    tint: .orange,
                    value: $settings.toolCardSize,
                    range: 10...16,
                    step: 0.5
                )
                fontSliderRow(
                    title: "底部输入框",
                    subtitle: "消息输入与插话引导编辑框",
                    icon: "keyboard",
                    tint: .indigo,
                    value: $settings.composerSize,
                    range: 13...20,
                    step: 0.5
                )
                fontSliderRow(
                    title: "次要标签与时间",
                    subtitle: "时间戳、状态栏与辅助说明",
                    icon: "clock",
                    tint: .secondary,
                    value: $settings.metaCaptionSize,
                    range: 9...14,
                    step: 0.5
                )
                fontSliderRow(
                    title: "正文行间距",
                    subtitle: "多行文本纵向呼吸感",
                    icon: "line.3.horizontal",
                    tint: .blue,
                    value: $settings.lineSpacing,
                    range: 1...9,
                    step: 0.5,
                    unit: "pt"
                )
            }

            Section {
                Button(role: .destructive) {
                    settings.applyStandardPreset()
                    DSHaptics.impact(.light)
                } label: {
                    HStack {
                        Spacer()
                        Label("恢复全部构件默认字体", systemImage: "arrow.counterclockwise")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }
                }
            }
        }
        .navigationTitle("外观与各构件字体")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(DSTheme.brand.gradient)
                    .frame(width: 18, height: 18)
                    .overlay(
                        Image(systemName: "sparkles")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                    )
                Text("Chief")
                    .font(settings.metaCaptionFont.weight(.semibold))
                Text("07:25")
                    .font(settings.metaCaptionFont)
                    .foregroundStyle(.tertiary)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("一、自检结果与修复摘要")
                    .font(settings.headingFont(level: 2))
                Text("所有核心工具链均已就绪，工作区文件与持久化运行环境正常。")
                    .font(settings.chatBodyFont)
                    .lineSpacing(settings.lineSpacing)
                Text("python3 -c \"print('ready', 42)\"")
                    .font(settings.codeBlockFont)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DSTheme.surfacePrimary.opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .padding(12)
            .background(DSTheme.surfaceSecondary)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )

            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(DSTheme.success)
                Text("执行了 2 项工具调用 · 全部成功")
                    .font(settings.toolCardFont)
                Spacer()
                Text("node_exec")
                    .font(settings.toolPillFont)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(DSTheme.surfacePrimary)
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(DSTheme.surfaceSecondary.opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack {
                Text("给 Chief 发消息…")
                    .font(settings.composerFont)
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
                    .foregroundStyle(DSTheme.brand)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(DSTheme.surfaceSecondary.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(12)
        .background(DSTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.75)
        )
    }

    private func presetButton(title: String, subtitle: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button {
            action()
            DSHaptics.impact(.light)
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(tint)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(tint.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.opacity(0.25), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private func fontSliderRow(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        unit: String = "pt"
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22, height: 22)
                    .background(tint.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(String(format: "%.1f", value.wrappedValue)) \(unit)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(tint.opacity(0.10))
                    .clipShape(Capsule())
            }
            Slider(value: value, in: range, step: step)
                .tint(tint)
        }
        .padding(.vertical, 2)
    }
}
