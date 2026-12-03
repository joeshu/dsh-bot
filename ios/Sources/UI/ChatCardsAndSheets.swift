import Foundation
import SwiftUI

// MARK: - 1. DSH Structured User Question Card (`ask_user_question`)

public struct DSHUserQuestionCard: View {
    let request: PendingDSHQuestion
    let onSubmit: ([[String: Any]]) -> Void
    @State private var selected: [String: Set<String>] = [:]
    @State private var customText: [String: String] = [:]

    public init(request: PendingDSHQuestion, onSubmit: @escaping ([[String: Any]]) -> Void) {
        self.request = request
        self.onSubmit = onSubmit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("DSH 需要你的回答", systemImage: "questionmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DSTheme.brand)
                Spacer()
                DSStatusBadge("\(request.questions.count) 项提问", color: DSTheme.brand)
            }

            ForEach(request.questions) { item in
                VStack(alignment: .leading, spacing: 8) {
                    if !item.header.isEmpty {
                        Text(item.header.uppercased())
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    Text(item.question)
                        .font(.subheadline.weight(.semibold))
                    if !item.detail.isEmpty {
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    ForEach(item.options) { option in
                        let isSelected = selected[item.id, default: []].contains(option.label)
                        Button {
                            var values = selected[item.id, default: []]
                            if item.multiSelect {
                                if isSelected { values.remove(option.label) } else { values.insert(option.label) }
                            } else {
                                values = [option.label]
                            }
                            selected[item.id] = values
                            DSHaptics.impact(.light)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected
                                      ? (item.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                                      : (item.multiSelect ? "square" : "circle"))
                                    .foregroundStyle(isSelected ? DSTheme.brand : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label).font(.callout.weight(.medium))
                                    if !option.description.isEmpty {
                                        Text(option.description).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(8)
                            .background(isSelected ? DSTheme.brand.opacity(0.08) : DSTheme.surfacePrimary.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    TextField("补充说明（可选）", text: Binding(
                        get: { customText[item.id, default: ""] },
                        set: { customText[item.id] = $0 }
                    ), axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                }
                .padding(10)
                .background(DSTheme.surfacePrimary.opacity(0.75))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            Button {
                let answers: [[String: Any]] = request.questions.map { item in
                    var answer: [String: Any] = [
                        "id": item.id,
                        "selected": item.options.filter { selected[item.id, default: []].contains($0.label) }.map(\.label),
                    ]
                    let custom = customText[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !custom.isEmpty { answer["custom"] = custom }
                    return answer
                }
                DSHaptics.impact(.medium)
                onSubmit(answers)
            } label: {
                Label("提交回答", systemImage: "paperplane.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(DSTheme.brand.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: DSTheme.cornerCard, style: .continuous)
                .stroke(DSTheme.brand.opacity(0.24), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: DSTheme.cornerCard, style: .continuous))
    }
}

// MARK: - 2. Inline Tool Execution & PTC Dispatch Card

public struct DSHToolActivityCard: View {
    let activity: DSHToolActivity
    let onViewFull: () -> Void
    let onOpenFile: ((String) -> Void)?
    @State private var copiedResult = false
    @State private var expandedFullOutput = false
    @State private var runningElapsedSec: Int = 0

    public init(
        activity: DSHToolActivity,
        onViewFull: @escaping () -> Void,
        onOpenFile: ((String) -> Void)? = nil
    ) {
        self.activity = activity
        self.onViewFull = onViewFull
        self.onOpenFile = onOpenFile
    }

    private var isFileTool: Bool {
        ["write", "edit", "read", "workspace_read", "workspace_write", "workspace_edit", "apply_patch", "patch"].contains(activity.toolName)
    }

    private var workspacePathSummary: String? {
        if let fileSummary = activity.fileSummary { return fileSummary }
        guard ["write", "edit", "read", "workspace_read", "workspace_write", "workspace_edit", "apply_patch", "patch", "delete"].contains(activity.toolName),
              let data = activity.arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let arguments = object as? [String: Any] else { return nil }
        let directPath = arguments["file_path"] as? String ?? arguments["path"] as? String
        if let directPath, !directPath.isEmpty { return directPath }
        let patchText = arguments["patch"] as? String ?? arguments["patch_text"] as? String ?? ""
        let paths = patchText.split(separator: "\n").compactMap { line -> String? in
            let value = String(line)
            for prefix in ["*** Add File: ", "*** Update File: ", "*** Delete File: "] where value.hasPrefix(prefix) {
                return String(value.dropFirst(prefix.count))
            }
            return nil
        }
        if !paths.isEmpty { return paths.prefix(3).joined(separator: ", ") + (paths.count > 3 ? " …" : "") }
        return activity.toolName == "apply_patch" || activity.toolName == "patch" ? "多文件 patch" : nil
    }

    private var statusIcon: String {
        switch activity.phase {
        case "started": return "gearshape.2.fill"
        case "completed": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        case "cancelled": return "xmark.circle.fill"
        default: return "wrench.and.screwdriver.fill"
        }
    }

    private var statusTint: Color {
        switch activity.phase {
        case "started": return DSTheme.brand
        case "completed": return DSTheme.success
        case "failed": return DSTheme.danger
        case "cancelled": return DSTheme.warning
        default: return .secondary
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if activity.phase == "started" {
                    ProgressView().scaleEffect(0.72)
                } else {
                    Image(systemName: statusIcon)
                        .foregroundStyle(statusTint)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(activity.toolName)
                        .font(DSTypographySettings.shared.toolCardFont.monospaced())
                        .lineLimit(1)
                    Text(activity.displayLabel)
                        .font(DSTypographySettings.shared.metaCaptionFont)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if activity.phase == "started", runningElapsedSec >= 1 {
                    Text("\(runningElapsedSec)s")
                        .font(DSTypographySettings.shared.metaCaptionFont.monospacedDigit())
                        .foregroundStyle(DSTheme.brand)
                } else if let duration = activity.formattedDuration {
                    Text(duration)
                        .font(DSTypographySettings.shared.metaCaptionFont.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                DSStatusBadge(activity.phaseLabel, color: statusTint)
            }
            if let actionSummary = activity.actionSummary {
                let openablePath = (isFileTool && activity.phase == "completed") ? (workspacePathSummary ?? actionSummary) : nil
                if let openablePath, let onOpenFile {
                    Button {
                        onOpenFile(openablePath)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: activity.categoryIcon)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(DSTheme.brand)
                            Text(actionSummary)
                                .font(DSTypographySettings.shared.metaCaptionFont.monospaced())
                                .foregroundStyle(DSTheme.brand)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(DSTheme.brand)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(DSTheme.brand.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: activity.phase == "started" ? "play.fill" : activity.categoryIcon)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(activity.phase == "started" ? DSTheme.brand : Color.secondary)
                        Text(actionSummary)
                            .font(DSTypographySettings.shared.metaCaptionFont.monospaced())
                            .foregroundStyle(.primary.opacity(0.85))
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(DSTheme.surfacePrimary.opacity(0.7))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            } else if let workspacePathSummary {
                Label {
                    Text("工作区 · \(workspacePathSummary)").lineLimit(2)
                } icon: {
                    Image(systemName: "doc.badge.gearshape")
                }
                .font(DSTypographySettings.shared.metaCaptionFont)
                .foregroundStyle(activity.phase == "completed" ? DSTheme.brand : Color.secondary)
            }
            if activity.phase == "completed", let resultSummary = activity.resultSummary {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DSTheme.success)
                    Text(resultSummary)
                        .font(DSTypographySettings.shared.metaCaptionFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DSTheme.success.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if activity.phase == "failed", !activity.result.isEmpty {
                Text(activity.resultSummary ?? activity.result)
                    .font(DSTypographySettings.shared.metaCaptionFont)
                    .foregroundStyle(DSTheme.danger)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DSTheme.danger.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            DisclosureGroup("查看工具输入与结果预览") {
                VStack(alignment: .leading, spacing: 8) {
                    if !activity.arguments.isEmpty {
                        Text("输入").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        Text(activity.arguments)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(.secondary.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    if !activity.result.isEmpty {
                        HStack {
                            Text("结果").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.string = activity.result
                                #endif
                                DSHaptics.impact(.light)
                                copiedResult = true
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                                    copiedResult = false
                                }
                            } label: {
                                Label(copiedResult ? "已复制" : "复制结果", systemImage: copiedResult ? "checkmark" : "doc.on.doc")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(copiedResult ? DSTheme.success : DSTheme.brand)
                            }
                            .buttonStyle(.plain)
                        }
                        let cut = OutputCut(activity.result)
                        Text(expandedFullOutput ? cut.full : cut.folded)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(.secondary.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        if cut.folds {
                            Button {
                                expandedFullOutput.toggle()
                            } label: {
                                Label(
                                    expandedFullOutput
                                        ? "收起输出预览"
                                        : "展开更多输出（共 \(cut.lines) 行\(cut.clipped ? "，上限 5 万字" : "")）",
                                    systemImage: expandedFullOutput ? "chevron.up" : "chevron.down"
                                )
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DSTheme.brand)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption)
            if activity.callSequence != nil {
                Button {
                    onViewFull()
                } label: {
                    Label("查看完整工具记录（64 KiB 分页）", systemImage: "doc.text.magnifyingglass")
                        .font(.caption.weight(.medium))
                }
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: DSTheme.cornerCard, style: .continuous))
        .task(id: activity.phase == "started" ? activity.id : "") {
            guard activity.phase == "started" else {
                runningElapsedSec = 0
                return
            }
            while !Task.isCancelled {
                runningElapsedSec = max(0, Int(Date().timeIntervalSince(activity.timestamp)))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}

// MARK: - 2b. Collapsed Consecutive Tool Burst Card

public struct DSHToolBurstCard: View {
    let activities: [DSHToolActivity]
    let onViewFull: (DSHToolActivity) -> Void
    let onOpenFile: ((String) -> Void)?
    @State private var isExpanded = false
    @State private var visibleActivityCount = 12
    @State private var runningElapsedSec: Int = 0

    public init(
        activities: [DSHToolActivity],
        onViewFull: @escaping (DSHToolActivity) -> Void,
        onOpenFile: ((String) -> Void)? = nil
    ) {
        self.activities = activities
        self.onViewFull = onViewFull
        self.onOpenFile = onOpenFile
    }

    private var runningActivity: DSHToolActivity? {
        activities.last(where: { $0.phase == "started" })
    }

    private var completedCount: Int {
        activities.filter { $0.phase == "completed" }.count
    }

    private var failedCount: Int { activities.filter { $0.phase == "failed" }.count }
    private var cancelledCount: Int { activities.filter { $0.phase == "cancelled" }.count }
    private var unknownCount: Int {
        activities.filter { !["started", "completed", "failed", "cancelled"].contains($0.phase) }.count
    }

    private var allCompleted: Bool { !activities.isEmpty && completedCount == activities.count }
    private var outcomeSummary: String {
        if allCompleted { return "全部成功" }
        return [(completedCount, "成功"), (failedCount, "失败"), (cancelledCount, "取消"), (unknownCount, "未确认")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)" }
            .joined(separator: " · ")
    }

    private func stepTint(_ step: DSHToolActivity) -> Color {
        switch step.phase {
        case "started": return DSTheme.brand
        case "completed": return DSTheme.success
        case "failed": return DSTheme.danger
        default: return .secondary
        }
    }

    private func stepIcon(_ step: DSHToolActivity) -> String {
        switch step.phase {
        case "started": return step.categoryIcon
        case "completed": return "checkmark.circle.fill"
        case "failed": return "xmark.circle.fill"
        case "cancelled": return "stop.circle"
        default: return "questionmark.circle"
        }
    }

    private var toolSummaryPills: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for item in activities {
            if counts[item.toolName] == nil { order.append(item.toolName) }
            counts[item.toolName, default: 0] += 1
        }
        return order.map { ($0, counts[$0] ?? 1) }
    }

    private var recentActionSteps: [DSHToolActivity] {
        let withSummary = activities.filter { ($0.actionSummary?.isEmpty == false) }
        if !withSummary.isEmpty {
            return Array(withSummary.suffix(3))
        }
        return Array(activities.suffix(2))
    }

    private var totalDurationLabel: String? {
        let total = activities.compactMap(\.durationMs).reduce(0, +)
        guard total > 0 else { return nil }
        if total < 1_000 { return "累计 \(total)ms" }
        return String(format: "累计 %.1fs", Double(total) / 1_000.0)
    }

    private var statusTint: Color {
        if runningActivity != nil { return DSTheme.brand }
        if failedCount > 0 && completedCount == 0 { return DSTheme.danger }
        if failedCount > 0 || cancelledCount > 0 || unknownCount > 0 { return DSTheme.warning }
        return allCompleted ? DSTheme.success : .secondary
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        if runningActivity != nil {
                            ProgressView()
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: allCompleted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(statusTint)
                        }
                        if let running = runningActivity {
                            let elapsedSuffix = runningElapsedSec >= 1 ? " · \(runningElapsedSec)s" : ""
                            Text("正在\(running.displayLabel)（第 \(activities.count) 步\(elapsedSuffix)）…")
                                .font(DSTypographySettings.shared.toolCardFont)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        } else {
                            let detail = outcomeSummary
                            let suffix = totalDurationLabel.map { " · \($0)" } ?? ""
                            Text("执行了 \(activities.count) 项工具调用 · \(detail)\(suffix)")
                                .font(DSTypographySettings.shared.toolCardFont)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }

                    if !isExpanded && !recentActionSteps.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(recentActionSteps) { step in
                                VStack(alignment: .leading, spacing: 1.5) {
                                    HStack(spacing: 5) {
                                        Image(systemName: stepIcon(step))
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(stepTint(step))
                                            .frame(width: 11)
                                        Text(step.displayLabel)
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if let summary = step.actionSummary {
                                            Text(summary)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(.primary.opacity(0.84))
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                        Spacer(minLength: 4)
                                        if let dur = step.formattedDuration {
                                            Text(dur)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    if let resSummary = step.resultSummary {
                                        HStack(spacing: 4) {
                                            Text("↳")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(step.phase == "failed" ? DSTheme.danger : Color.secondary.opacity(0.65))
                                                .padding(.leading, 14)
                                            Text(resSummary)
                                                .font(.system(size: 10))
                                                .foregroundStyle(step.phase == "failed" ? DSTheme.danger : Color.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(DSTheme.surfacePrimary.opacity(0.68))
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(toolSummaryPills, id: \.name) { pill in
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(statusTint.opacity(0.8))
                                        .frame(width: 5, height: 5)
                                    Text(pill.count > 1 ? "\(pill.name) ×\(pill.count)" : pill.name)
                                        .font(DSTypographySettings.shared.toolPillFont)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(DSTheme.surfacePrimary.opacity(0.9))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.6)
                                )
                                .clipShape(Capsule())
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(activities.prefix(visibleActivityCount))) { activity in
                        DSHToolActivityCard(
                            activity: activity,
                            onViewFull: { onViewFull(activity) },
                            onOpenFile: onOpenFile
                        )
                    }
                    if visibleActivityCount < activities.count {
                        Button("再显示 \(min(12, activities.count - visibleActivityCount)) 项工具") {
                            visibleActivityCount += 12
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DSTheme.surfaceSecondary.opacity(0.75))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(statusTint.opacity(0.24), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task(id: runningActivity?.id) {
            guard let running = runningActivity else {
                runningElapsedSec = 0
                return
            }
            while !Task.isCancelled {
                runningElapsedSec = max(0, Int(Date().timeIntervalSince(running.timestamp)))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}

// MARK: - 2c. Isolated High-Frequency Streaming Turn Row

private struct StreamingThinkingSegmentCard: View {
    let text: String
    let isComplete: Bool
    let durationSeconds: Int?
    let collapseByDefault: Bool

    @State private var isExpanded: Bool
    @State private var userToggled = false

    init(text: String, isComplete: Bool, durationSeconds: Int?, collapseByDefault: Bool) {
        self.text = text
        self.isComplete = isComplete
        self.durationSeconds = durationSeconds
        self.collapseByDefault = collapseByDefault
        _isExpanded = State(initialValue: !collapseByDefault && !isComplete)
    }

    private var liveReasoningTailPreview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let suffix = trimmed.count > 120 ? "…" + String(trimmed.suffix(120)) : trimmed
        return suffix.replacingOccurrences(of: "\n", with: " ")
    }

    private var completedTitle: String {
        if let dur = durationSeconds, dur >= 1 {
            return "已思考 \(dur)s"
        }
        return "已完成思考"
    }

    var body: some View {
        Group {
            if isComplete && !isExpanded {
                // Ultra-compact single-line pill for completed thinking steps so multi-round turns stay airy & scannable
                Button {
                    userToggled = true
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isExpanded = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "brain")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.indigo.opacity(0.85))
                        Text(completedTitle)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("· \(text.count) 字")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary.opacity(0.85))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(DSTheme.surfaceSecondary.opacity(0.60))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.indigo.opacity(0.12), lineWidth: 0.6)
                    )
                }
                .buttonStyle(.plain)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.indigo.opacity(isComplete ? 0.30 : 0.78))
                        .frame(width: 2.5)
                        .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { isExpanded },
                                set: { next in
                                    userToggled = true
                                    isExpanded = next
                                }
                            )
                        ) {
                            Text(text)
                                .font(DSTypographySettings.shared.metaCaptionFont)
                                .lineSpacing(3.5)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 5)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "brain")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.indigo)
                                Text(isComplete ? completedTitle : "深度思考中…")
                                    .font(DSTypographySettings.shared.metaCaptionFont.weight(.semibold))
                                    .foregroundStyle(isComplete ? Color.secondary : Color.primary.opacity(0.88))
                                Text("\(text.count) 字")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.indigo)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.indigo.opacity(0.10))
                                    .clipShape(Capsule())
                            }
                        }

                        if !isExpanded && !isComplete && !liveReasoningTailPreview.isEmpty {
                            Button {
                                userToggled = true
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isExpanded = true
                                }
                            } label: {
                                Text(liveReasoningTailPreview + " ●")
                                    .font(DSTypographySettings.shared.metaCaptionFont)
                                    .foregroundStyle(.secondary.opacity(0.85))
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, isComplete ? 7 : 9)
                .background(DSTheme.surfaceSecondary.opacity(isComplete ? 0.62 : 0.82))
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Color.indigo.opacity(isComplete ? 0.10 : 0.22), lineWidth: 0.65)
                )
            }
        }
        .onChange(of: isComplete) { completed in
            if completed && !userToggled && isExpanded {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded = false
                }
            }
        }
    }
}

// Purely a presentation filter. No marker dispatches a skill or proves it ran.
enum DSChatControlText {
    static func assistantDisplay(_ raw: String, live: Bool = false) -> String {
        guard raw.contains("<skill") || raw.contains("</skill>") else { return raw }
        var output: [String] = []
        var markerBody: [String]?
        var fence: (Character, Int)?
        for line in raw.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let length = trimmed.prefix(while: { $0 == marker }).count
                if length >= 3 {
                    if let current = fence {
                        if current.0 == marker, length >= current.1,
                           String(trimmed.dropFirst(length)).trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
                    } else {
                        fence = (marker, length)
                    }
                    output.append(line)
                    continue
                }
            }
            if fence != nil {
                output.append(line)
            } else if trimmed == "</skill>" {
                if let body = markerBody { output.append(contentsOf: visibleBody(body)) }
                markerBody = nil
            } else if trimmed.range(of: #"^<skill tool="[a-zA-Z0-9_.-]+">$"#, options: .regularExpression) != nil {
                if let body = markerBody { output.append(contentsOf: visibleBody(body)) }
                markerBody = []
            } else if trimmed.range(of: #"^<skill:\s*[a-zA-Z0-9_.-]+>$"#, options: .regularExpression) != nil {
                continue
            } else if markerBody != nil {
                markerBody?.append(line)
            } else if live, trimmed.hasPrefix("<skill"), !trimmed.contains(">") {
                continue
            } else {
                output.append(line)
            }
        }
        if let body = markerBody { output.append(contentsOf: visibleBody(body)) }
        return output.joined(separator: "\n")
    }

    private static func visibleBody(_ lines: [String]) -> [String] {
        let prose = lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if prose.lowercased().hasPrefix("loading "),
           prose.lowercased().contains(" skill") || prose.count < 20 { return [] }
        return lines
    }
}

private struct StreamingTextSegmentCard: View {
    let rawText: String
    let fullTurnText: String
    let stableBlocks: [String]
    let liveTail: String
    let isComplete: Bool
    let phaseAccent: Color

    private func inlineMarkdownText(_ raw: String) -> Text {
        let cursor = isComplete ? Text("") : Text(" ●").foregroundColor(phaseAccent)
        if let attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return Text(attr) + cursor
        }
        return Text(raw) + cursor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(stableBlocks.enumerated()), id: \.offset) { _, block in
                DSMarkdownText(block).equatable()
            }
            if !liveTail.isEmpty {
                inlineMarkdownText(liveTail)
                    .font(DSTypographySettings.shared.chatBodyFont)
                    .lineSpacing(DSTypographySettings.shared.lineSpacing)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(DSTheme.surfaceSecondary.opacity(isComplete ? 0.88 : 0.95))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: isComplete
                            ? [Color.primary.opacity(0.06), Color.primary.opacity(0.02)]
                            : [phaseAccent.opacity(0.32), phaseAccent.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: isComplete ? 0.6 : 0.85
                )
        )
        .shadow(color: Color.black.opacity(isComplete ? 0.02 : 0.04), radius: isComplete ? 3 : 6, x: 0, y: 2)
        #if canImport(UIKit)
        .contextMenu {
            Button {
                UIPasteboard.general.string = rawText
                DSHaptics.impact(.light)
            } label: {
                Label("复制本段内容", systemImage: "doc.on.doc")
            }
            if fullTurnText != rawText && !fullTurnText.isEmpty {
                Button {
                    UIPasteboard.general.string = DSChatControlText.assistantDisplay(fullTurnText, live: !isComplete)
                    DSHaptics.impact(.light)
                } label: {
                    Label("复制整轮已生成内容", systemImage: "doc.on.doc.fill")
                }
            }
        }
        #endif
    }
}

public struct StreamingTurnRow: View {
    let botName: String
    @ObservedObject var liveStream: StreamingTurnState
    let collapseThinkingByDefault: Bool
    let activeTurnActivities: [DSHToolActivity]
    let onViewToolFull: ((DSHToolActivity) -> Void)?
    let onOpenFile: ((String) -> Void)?
    let onStreamGrowth: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var liveElapsedSeconds: Int = 0
    @State private var copiedDraft = false
    @State private var pulseActive = false

    public init(
        botName: String,
        liveStream: StreamingTurnState,
        collapseThinkingByDefault: Bool,
        activeTurnActivities: [DSHToolActivity] = [],
        onViewToolFull: ((DSHToolActivity) -> Void)? = nil,
        onOpenFile: ((String) -> Void)? = nil,
        onStreamGrowth: @escaping () -> Void
    ) {
        self.botName = botName
        self.liveStream = liveStream
        self.collapseThinkingByDefault = collapseThinkingByDefault
        self.activeTurnActivities = activeTurnActivities
        self.onViewToolFull = onViewToolFull
        self.onOpenFile = onOpenFile
        self.onStreamGrowth = onStreamGrowth
    }

    private var phaseAccent: Color {
        switch liveStream.phase {
        case .thinking: return .indigo
        case .preparingTool, .toolRunning: return DSTheme3.activeTeal
        case .awaitingApproval, .cancelling: return .orange
        case .connecting, .generating: return DSTheme.brand
        }
    }

    private var shortPhaseTitle: String {
        switch liveStream.phase {
        case .connecting: return liveStream.firstTokenMs == nil ? "连接中" : "等待下一步"
        case .thinking: return "思考中"
        case .preparingTool(let name, _): return "准备 \(name)"
        case .toolRunning(let name): return "执行 \(name)"
        case .awaitingApproval(let tool): return "待审批 \(tool)"
        case .generating: return "生成中"
        case .cancelling: return "停止中"
        }
    }

    private var compactMetricsText: String {
        var parts: [String] = []
        if let ttft = liveStream.firstTokenMs {
            if ttft >= 1_000 {
                parts.append(String(format: "首响应 %.1fs", Double(ttft) / 1_000.0))
            } else {
                parts.append("首响应 \(ttft)ms")
            }
        }
        if case .generating = liveStream.phase, liveStream.charsPerSecond > 0, !liveStream.content.isEmpty {
            parts.append("\(liveStream.charsPerSecond) 字/秒")
        }
        if !liveStream.content.isEmpty {
            parts.append("\(liveStream.content.count) 字")
        } else if !liveStream.reasoning.isEmpty {
            parts.append("思考 \(liveStream.reasoning.count) 字")
        }
        if liveElapsedSeconds >= 2 {
            parts.append("\(liveElapsedSeconds)s")
        }
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        let activitiesByID = Dictionary(activeTurnActivities.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        VStack(alignment: .leading, spacing: 9) {
            if let steer = liveStream.recentSteerNote, !steer.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("已插话引导：\(steer)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            // Refined 2-part header: Identity + Phase Pill on left, Telemetry + Copy on right
            HStack(spacing: 6) {
                ZStack {
                    if !reduceMotion {
                        Circle()
                            .fill(phaseAccent.opacity(pulseActive ? 0.14 : 0.34))
                            .frame(width: 22, height: 22)
                            .scaleEffect(pulseActive ? 1.15 : 0.88)
                    }
                    Circle()
                        .fill(phaseAccent.gradient)
                        .frame(width: 16, height: 16)
                        .overlay(
                            Image(systemName: liveStream.phase.icon)
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                        )
                }

                Text(botName)
                    .font(DSTypographySettings.shared.metaCaptionFont.weight(.semibold))
                    .foregroundStyle(.primary.opacity(0.9))
                    .lineLimit(1)

                Text(shortPhaseTitle)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(phaseAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(phaseAccent.opacity(0.12))
                    .clipShape(Capsule())
                    .lineLimit(1)

                Spacer(minLength: 4)

                if !compactMetricsText.isEmpty {
                    Text(compactMetricsText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                #if canImport(UIKit)
                if !liveStream.content.isEmpty {
                    Button {
                        UIPasteboard.general.string = DSChatControlText.assistantDisplay(liveStream.content, live: true)
                        DSHaptics.impact(.light)
                        copiedDraft = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copiedDraft = false
                        }
                    } label: {
                        Image(systemName: copiedDraft ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(copiedDraft ? DSTheme.success : Color.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制当前流式内容")
                }
                #endif
            }

            // Chronological interleaved timeline: thinking -> speech -> toolGroup -> thinking -> speech ...
            if !liveStream.segments.isEmpty {
                ForEach(liveStream.segments) { segment in
                    switch segment.kind {
                    case .thinking(let text, let isComplete, let durationSeconds):
                        StreamingThinkingSegmentCard(
                            text: text,
                            isComplete: isComplete,
                            durationSeconds: durationSeconds,
                            collapseByDefault: collapseThinkingByDefault
                        )
                    case .text(let rawText, let blocks, let tail, let isComplete):
                        let visible = DSChatControlText.assistantDisplay(rawText, live: !isComplete)
                        if !visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let filtered = visible != rawText
                            StreamingTextSegmentCard(
                                rawText: visible,
                                fullTurnText: liveStream.content,
                                stableBlocks: filtered ? [visible] : blocks,
                                liveTail: filtered ? "" : tail,
                                isComplete: isComplete,
                                phaseAccent: phaseAccent
                            )
                        }
                    case .toolGroup(let callIds):
                        let items = callIds.compactMap { activitiesByID[$0] }
                        if items.count == 1, let single = items.first {
                            DSHToolActivityCard(
                                activity: single,
                                onViewFull: { onViewToolFull?(single) },
                                onOpenFile: onOpenFile
                            )
                        } else if items.count > 1 {
                            DSHToolBurstCard(
                                activities: items,
                                onViewFull: { act in onViewToolFull?(act) },
                                onOpenFile: onOpenFile
                            )
                        }
                    }
                }
            } else if liveStream.liveToolSummary == nil {
                HStack(spacing: 10) {
                    HStack(spacing: 3.5) {
                        ForEach(0..<3, id: \.self) { idx in
                            Capsule()
                                .fill(phaseAccent.opacity(pulseActive ? (idx == 1 ? 0.95 : 0.40) : (idx == 1 ? 0.40 : 0.95)))
                                .frame(width: 3, height: idx == 1 ? 12 : 8)
                        }
                    }
                    Text(liveStream.phase.label)
                        .font(DSTypographySettings.shared.metaCaptionFont)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if liveElapsedSeconds >= 1 {
                        Text("\(liveElapsedSeconds)s")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(DSTheme.surfaceSecondary.opacity(0.68))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(phaseAccent.opacity(0.14), lineWidth: 0.6)
                )
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }

            // Live tool draft / approval indicator appears at the chronological bottom where the next tool will run,
            // suppressed when an in-place running tool card is already visible in `segments`.
            let hasVisibleRunningToolCard = activeTurnActivities.contains(where: { $0.phase == "started" })
            if let toolSummary = liveStream.liveToolSummary, !toolSummary.isEmpty, !hasVisibleRunningToolCard {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(phaseAccent)
                        .frame(width: 2.5, height: 18)
                    Image(systemName: liveStream.phase.icon)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(phaseAccent)
                    Text(toolSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(2)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(phaseAccent.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(phaseAccent.opacity(0.20), lineWidth: 0.65)
                )
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulseActive = true
            }
        }
        .task(id: liveStream.startedAt) {
            guard let start = liveStream.startedAt else {
                liveElapsedSeconds = 0
                return
            }
            while !Task.isCancelled {
                liveElapsedSeconds = max(0, Int(Date().timeIntervalSince(start)))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onChange(of: liveStream.content.count) { _ in
            onStreamGrowth()
        }
        .onChange(of: liveStream.reasoning.count) { _ in
            onStreamGrowth()
        }
        .onChange(of: liveStream.segments.count) { _ in
            onStreamGrowth()
        }
        .onChange(of: liveStream.liveToolSummary) { _ in
            onStreamGrowth()
        }
    }
}

// MARK: - 3. Inline Approval Audit History Card

public struct DSHApprovalAuditCard: View {
    let audit: DSHApprovalAudit

    public init(audit: DSHApprovalAudit) {
        self.audit = audit
    }

    private var tint: Color {
        switch audit.outcome {
        case "allowed-once": return DSTheme.brand
        case "rejected", "unavailable": return DSTheme.danger
        case "cancelled": return DSTheme.warning
        default: return .secondary
        }
    }

    private var icon: String {
        switch audit.outcome {
        case "allowed-once": return "checkmark.shield.fill"
        case "rejected", "unavailable": return "xmark.shield.fill"
        case "cancelled": return "nosign"
        default: return "questionmark.shield"
        }
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("审批 · \(audit.toolName)")
                    .font(.caption.weight(.semibold))
                Text(audit.outcomeLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(tint)
            }
            Spacer(minLength: 0)
            Text(audit.timestamp.formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: DSTheme.cornerCard, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 4. Live Pending Approval Card

public struct DSHPendingApprovalCard: View {
    let approval: PendingApproval
    let onRespond: (Bool) -> Void
    let onApproveAndTrustSandbox: (() -> Void)?
    let onApproveSessionLease: (() -> Void)?

    public init(
        approval: PendingApproval,
        onRespond: @escaping (Bool) -> Void,
        onApproveAndTrustSandbox: (() -> Void)? = nil,
        onApproveSessionLease: (() -> Void)? = nil
    ) {
        self.approval = approval
        self.onRespond = onRespond
        self.onApproveAndTrustSandbox = onApproveAndTrustSandbox
        self.onApproveSessionLease = onApproveSessionLease
    }

    private var riskTier: ToolRiskTier {
        let lower = approval.tool.lowercased()
        let sum = approval.summary.lowercased()
        if lower.hasPrefix("redteam_") || lower.contains("install") || lower.contains("provision")
            || lower == "terminal_exec" || lower == "curl" || sum.contains("[l2]") || sum.contains("..") {
            return .l2HighRiskSupplyChain
        }
        if lower == "read" || lower == "glob" || lower == "grep" || lower == "tool_search" || sum.contains("[l0]") {
            return .l0ReadOnly
        }
        return .l1ScopedMutation
    }

    private var canUpgradeToSandboxAuto: Bool {
        approval.tool.lowercased() != "terminal_exec"
    }

    private var riskBadge: (label: String, color: Color) {
        let lower = approval.tool.lowercased()
        if lower.hasPrefix("redteam_") {
            return ("红队演练", .red)
        }
        if lower == "python_exec" || lower == "run_code" || lower == "python_job_start" || lower == "terminal_exec" {
            return ("代码/命令执行", .orange)
        }
        if lower == "web_search" || lower == "web_fetch" || lower.hasPrefix("remote_mcp") {
            return ("联网/外部调用", DSTheme.brand)
        }
        if lower.contains("write") || lower.contains("edit") || lower.contains("patch") || lower.contains("delete") {
            return ("工作区写入", DSTheme.warning)
        }
        return (approval.isDSH ? "DSH 插件/工具" : "iOS 沙盒", DSTheme.warning)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "hand.raised.fill")
                    .foregroundColor(riskBadge.color)
                let tierBadge = DSTheme3.riskBadge(for: riskTier)
                Text("\(tierBadge.prefix) 需要审批：\(approval.tool)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer()
                DSStatusBadge("\(tierBadge.prefix) \(riskBadge.label)", color: tierBadge.color, icon: tierBadge.icon)
            }
            if approval.tool.lowercased() == "terminal_exec" {
                Text("Bot 生成的每条命令都需单独批准；「沙盒免打扰」不会跳过终端审批。请完整检查下方命令。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView(.vertical) {
                    Text(approval.summary)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
                .padding(8)
                .background(DSTheme.surfacePrimary.opacity(0.75))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else if approval.tool == "run_code" || approval.tool == "python_job_start" {
                Text(approval.tool == "run_code"
                     ? "本次运行将在本机隔离 Python Worker 中执行；嵌套文件修改、联网等工具仍会按各自规则审批。"
                     : "本次运行将在本机隔离 Python Worker 中执行，作为后台任务最多运行 120 秒，不会访问应用文件、网络、进程、MCP 或 DSH 工具。App 切到后台后是否继续运行由 iOS 决定。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DisclosureGroup(approval.tool == "run_code" ? "查看完整 Python 程序" : "查看完整后台任务程序") {
                    ScrollView(.vertical) {
                        Text(approval.summary)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 320)
                }
                .font(.caption)
            } else {
                Text(approval.summary)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DSTheme.surfacePrimary.opacity(0.75))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text("工具结果会返回当前模型服务。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                DSActionButton("拒绝", icon: "xmark.circle", variant: .glass) {
                    onRespond(false)
                }
                Spacer(minLength: 8)
                DSActionButton(
                    riskTier == .l2HighRiskSupplyChain ? "确认批准 [L2]" : "仅本次允许",
                    icon: riskTier == .l2HighRiskSupplyChain ? "exclamationmark.shield.fill" : "checkmark.circle.fill",
                    variant: riskTier == .l2HighRiskSupplyChain ? .dangerL2 : .prominent
                ) {
                    onRespond(true)
                }
            }
            if riskTier == .l1ScopedMutation, let onApproveSessionLease {
                DSActionButton("本会话信任该工具（30 分钟 · 限当前工作区）", icon: "lock.shield.fill", variant: .glass) {
                    DSHaptics.notify(.success)
                    onApproveSessionLease()
                }
            } else if riskTier != .l2HighRiskSupplyChain, canUpgradeToSandboxAuto, let onApproveAndTrustSandbox {
                DSActionButton("批准并将本 Bot 切至「沙盒免打扰」", icon: "bolt.shield.fill", variant: .glass) {
                    DSHaptics.notify(.success)
                    onApproveAndTrustSandbox()
                }
            }
        }
        .padding(14)
        .dsLiquidGlass(in: RoundedRectangle(cornerRadius: DSTheme.cornerCard, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DSTheme.cornerCard, style: .continuous)
                .stroke(
                    (riskTier == .l2HighRiskSupplyChain ? DSTheme3.dangerCrimson : DSTheme3.brandAdaptive).opacity(0.45),
                    lineWidth: riskTier == .l2HighRiskSupplyChain ? 1.5 : 1
                )
        )
    }
}

// MARK: - 5. Create Bot / Group Sheet

public enum CreateBotInitialKind: String, Identifiable {
    case standard
    case group
    case privateSpace

    public var id: String { rawValue }
}

public struct CreateBotSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var host: LocalAgentHost
    @State private var name = ""
    @State private var roleLabel = ""
    @State private var model = ModelProvider.defaultModel
    @State private var systemPrompt = ""
    @State private var isPrivate: Bool
    @State private var isGroup: Bool
    @State private var permissionMode = "ask"
    @State private var agentPreset = "standard"
    @State private var redteamToolsEnabled = false
    @State private var redteamWriteEnabled = false
    @State private var redteamSensitiveDataEnabled = false

    public init(host: LocalAgentHost, initialKind: CreateBotInitialKind = .standard) {
        self.host = host
        _isGroup = State(initialValue: initialKind == .group)
        _isPrivate = State(initialValue: initialKind == .privateSpace)
    }

    private static let presets: [(title: String, icon: String, role: String, model: String, prompt: String)] = [
        ("代码架构师", "cpu.fill", "架构设计与代码审查", ModelProvider.thinkingModel, "你是资深软件架构师，先给出清晰结论，再提供可验证的代码与边界风险分析。"),
        ("研报分析师", "doc.text.magnifyingglass", "资料提炼与结构化研报", ModelProvider.thinkingModel, "你擅长将长文档和网页信息提炼为结构化研报，区分事实、推断与待核查项。"),
        ("英文润色", "character.book.closed.fill", "地道学术与商务英文润色", ModelProvider.defaultModel, "你负责将中英文内容润色为自然地道的表达，并简要列出关键修改理由。"),
        ("红队评测", "shield.lefthalf.filled", "提示词安全与边界评测", ModelProvider.thinkingModel, "你负责评估系统提示词与安全策略的鲁棒性，输出客观复现步骤与修复建议。"),
        ("日常翻译", "globe.asia.australia.fill", "中英日精准互译", ModelProvider.defaultModel, "请准确自然地翻译用户输入，保留专业术语与排版格式。")
    ]

    private func redteamPresetAllowed(_ preset: DSHAgentPresetOption) -> Bool {
        preset.isAvailable && !isPrivate && host.redteamModeEnabled && redteamToolsEnabled
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("快捷角色模板") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Self.presets, id: \.title) { preset in
                                let isChosen = name == preset.title
                                Button {
                                    name = preset.title
                                    roleLabel = preset.role
                                    model = preset.model
                                    systemPrompt = preset.prompt
                                    DSHaptics.impact(.light)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Image(systemName: preset.icon)
                                                .foregroundStyle(isChosen ? .white : DSTheme.brand)
                                            Text(preset.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(isChosen ? .white : .primary)
                                        }
                                        Text(preset.role)
                                            .font(.caption2)
                                            .foregroundStyle(isChosen ? .white.opacity(0.85) : .secondary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(isChosen ? DSTheme.brand : DSTheme.surfaceSecondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                Section("身份与模型配置") {
                    TextField("名称（如 研报助手）", text: $name)
                    TextField("职责描述", text: $roleLabel)
                    ModelSelectionView(host: host, model: $model)
                    Picker("DSH Agent 模式", selection: $agentPreset) {
                        ForEach(host.dshAgentPresets) { preset in
                            let allowed = preset.id == "redteam" ? redteamPresetAllowed(preset) : preset.isAvailable
                            Text(allowed ? preset.name : "\(preset.name)（不可用/未授权）")
                                .tag(preset.id)
                                .disabled(!allowed)
                        }
                    }
                    .onAppear {
                        if let defaultPreset = host.dshAgentPresets.first(where: { $0.id == host.defaultAgentPreset }),
                           defaultPreset.isAvailable,
                           (defaultPreset.id != "redteam" || redteamPresetAllowed(defaultPreset)) {
                            agentPreset = host.defaultAgentPreset
                        }
                    }
                    if let currentPreset = host.dshAgentPresets.first(where: { $0.id == agentPreset }),
                       !currentPreset.description.isEmpty {
                        Text(currentPreset.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("系统提示词（可选）") {
                    TextEditor(text: $systemPrompt)
                        .frame(minHeight: 72)
                }
                Section("权限预设与空间隔离") {
                    Picker("审批档位", selection: $permissionMode) {
                        Text("只读保护").tag("readOnly")
                        Text("标准审批").tag("ask")
                        Text("沙盒免打扰").tag("autoReview")
                    }
                    Toggle("创建群会话与共享待办", isOn: $isGroup)
                        .onChange(of: isGroup) { v in if v { isPrivate = false } }
                    Toggle("锁定私密会话（面容解锁，Web 隔离）", isOn: $isPrivate)
                        .onChange(of: isPrivate) { v in
                            if v {
                                isGroup = false
                                redteamToolsEnabled = false
                                redteamWriteEnabled = false
                                redteamSensitiveDataEnabled = false
                            }
                        }
                }
                if host.redteamStatus.installed {
                    Section("dsh-purge-safe 工具授权") {
                        Toggle("允许本 Bot 调用红队工具", isOn: $redteamToolsEnabled)
                            .onChange(of: redteamToolsEnabled) { enabled in
                                if !enabled {
                                    redteamWriteEnabled = false
                                    redteamSensitiveDataEnabled = false
                                }
                            }
                        Toggle("允许写入红队演练台", isOn: $redteamWriteEnabled)
                            .disabled(!redteamToolsEnabled)
                        Toggle("允许敏感工具（凭据 / 入口 / WebShell / 隧道 / PoC / 探测 / 清理）", isOn: $redteamSensitiveDataEnabled)
                            .disabled(!redteamToolsEnabled)
                        Text("敏感工具仍按上方审批策略确认；只读模式禁止写入。私密会话不能授权红队工具。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .disabled(isPrivate || !host.redteamModeEnabled)
                }
            }
            .navigationTitle("新建智能体 / 群聊")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("创建") {
                        host.addBot(
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            roleLabel: roleLabel.isEmpty ? "自定义智能体" : roleLabel,
                            model: model,
                            systemPrompt: systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
                            isPrivate: isPrivate,
                            isGroup: isGroup,
                            permissionMode: permissionMode,
                            agentPreset: agentPreset,
                            redteamToolsEnabled: redteamToolsEnabled,
                            redteamWriteEnabled: redteamWriteEnabled,
                            redteamSensitiveDataEnabled: redteamSensitiveDataEnabled
                        )
                        DSHaptics.notify(.success)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - 6. Edit Bot Sheet

public struct EditBotSheet: View {
    @Environment(\.dismiss) private var dismiss
    let bot: BotProfile
    @ObservedObject var host: LocalAgentHost
    @State private var name: String
    @State private var roleLabel: String
    @State private var model: String
    @State private var systemPrompt: String
    @State private var permissionMode: String
    @State private var agentPreset: String
    @State private var reasoningEffort: String
    @State private var redteamToolsEnabled: Bool
    @State private var redteamWriteEnabled: Bool
    @State private var redteamSensitiveDataEnabled: Bool

    @MainActor
    public init(bot: BotProfile, host: LocalAgentHost) {
        self.bot = bot
        self.host = host
        _name = State(initialValue: bot.name)
        _roleLabel = State(initialValue: bot.roleLabel)
        _model = State(initialValue: host.modelSelection(bot.model))
        _systemPrompt = State(initialValue: bot.systemPrompt)
        _permissionMode = State(initialValue: bot.permissionMode)
        _agentPreset = State(initialValue: bot.agentPreset)
        _reasoningEffort = State(initialValue: bot.reasoningEffort)
        _redteamToolsEnabled = State(initialValue: bot.redteamToolsEnabled)
        _redteamWriteEnabled = State(initialValue: bot.redteamWriteEnabled)
        _redteamSensitiveDataEnabled = State(initialValue: bot.redteamSensitiveDataEnabled)
    }

    private var redteamPresetAllowed: Bool {
        !bot.isPrivate && host.redteamModeEnabled && redteamToolsEnabled
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("智能体信息") {
                    TextField("名称", text: $name)
                    TextField("职责描述", text: $roleLabel)
                    ModelSelectionView(host: host, model: $model, endpointURL: host.effectiveApiBaseURL(for: bot))
                    Picker("推理等级", selection: $reasoningEffort) {
                        Text("低（快速）").tag("low")
                        Text("中（均衡）").tag("medium")
                        Text("高（深度）").tag("high")
                    }
                    Picker("DSH Agent 模式", selection: $agentPreset) {
                        ForEach(host.dshAgentPresets) { preset in
                            let allowed = preset.isAvailable && (preset.id != "redteam" || redteamPresetAllowed)
                            Text(allowed ? preset.name : "\(preset.name)（不可用/未授权）")
                                .tag(preset.id)
                                .disabled(!allowed)
                        }
                        if !host.dshAgentPresets.contains(where: { $0.id == agentPreset }) {
                            Text(host.agentPresetName(agentPreset)).tag(agentPreset)
                        }
                    }
                    .disabled(host.isBotStreaming(bot.id))
                    Text("支持随时无损切换模式（保留全部聊天历史，下轮发送自动热切换 DSH 工具与引擎配置）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("审批档位（三档治理）") {
                    Picker("工具审批档位", selection: $permissionMode) {
                        Text("只读保护").tag("readOnly")
                        Text("标准审批").tag("ask")
                        Text("沙盒免打扰").tag("autoReview")
                    }
                    Text("• 只读保护：拦截全部写入、删除、终端变更与代码执行。\n• 标准审批：写入、删除、终端、Python、联网与红队工具逐次人工确认。\n• 沙盒免打扰：所有已授权沙盒工具（含读写删除、终端、Python 与已授权红队工具）全程自动放行并记录审计日志，无需人工弹窗确认。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if host.redteamStatus.installed {
                    Section("dsh-purge-safe 工具授权") {
                        Toggle("允许本 Bot 调用红队工具", isOn: $redteamToolsEnabled)
                            .onChange(of: redteamToolsEnabled) { enabled in
                                if !enabled {
                                    redteamWriteEnabled = false
                                    redteamSensitiveDataEnabled = false
                                }
                            }
                        Toggle("允许写入红队演练台", isOn: $redteamWriteEnabled)
                            .disabled(!redteamToolsEnabled)
                        Toggle("允许敏感工具（凭据 / 入口 / WebShell / 隧道 / PoC / 探测 / 清理）", isOn: $redteamSensitiveDataEnabled)
                            .disabled(!redteamToolsEnabled)
                        Text("敏感工具要求独立授权；每次询问策略会逐次审批写入和敏感操作，自动审查策略会逐次审批敏感操作。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .disabled(bot.isPrivate || !host.redteamModeEnabled || host.isBotStreaming(bot.id))
                }
                Section("系统提示词（人设与指令）") {
                    TextEditor(text: $systemPrompt)
                        .frame(minHeight: 84)
                }
            }
            .navigationTitle("编辑 \(bot.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        host.updateBot(
                            id: bot.id,
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            roleLabel: roleLabel.trimmingCharacters(in: .whitespacesAndNewlines),
                            model: model,
                            systemPrompt: systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
                            permissionMode: permissionMode,
                            agentPreset: agentPreset,
                            reasoningEffort: reasoningEffort,
                            redteamToolsEnabled: redteamToolsEnabled,
                            redteamWriteEnabled: redteamWriteEnabled,
                            redteamSensitiveDataEnabled: redteamSensitiveDataEnabled
                        )
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
