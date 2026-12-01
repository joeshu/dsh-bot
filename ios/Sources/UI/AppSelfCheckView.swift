import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Dedicated In-App Self-Check results view supporting Routine Local Self-Check,
/// AI Model Self-Check (user-configured models only), and Combined All-Check,
/// with live progress, re-run, and one-tap redacted Markdown report copy.
public struct AppSelfCheckView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var host: LocalAgentHost
    @StateObject private var store = AppSelfCheckStore()
    @State private var selectedMode: SelfCheckMode
    @State private var copiedBanner: String?
    @State private var hasTriggeredInitialRun = false

    public init(host: LocalAgentHost, initialMode: SelfCheckMode = .routine) {
        self.host = host
        _selectedMode = State(initialValue: initialMode)
    }

    public var body: some View {
        List {
            Section {
                Picker("自检模式", selection: $selectedMode) {
                    ForEach(SelfCheckMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(store.isRunning)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        summaryPill("通过", count: store.passCount, color: DSTheme.success)
                        summaryPill("警告", count: store.warnCount, color: DSTheme.warning)
                        summaryPill("失败", count: store.failCount, color: DSTheme.danger)
                        Spacer()
                    }
                    if store.isRunning {
                        ProgressView(value: store.progress, total: 1.0)
                            .tint(DSTheme.brand)
                        Text(store.currentStepLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let last = store.lastRunAt {
                        Text("最近完成：\(last.formatted(date: .omitted, time: .standard)) · 绝不自动上传或后台运行")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                HStack(spacing: 12) {
                    Button {
                        copiedBanner = nil
                        store.run(mode: selectedMode, host: host)
                    } label: {
                        Label(store.isRunning ? "正在检测…" : "重新运行", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isRunning)

                    Button {
                        let report = store.exportMarkdownReport(host: host)
                        #if canImport(UIKit)
                        UIPasteboard.general.string = report
                        #endif
                        copiedBanner = "已复制脱敏 Markdown 自检报告到剪贴板"
                        DSHaptics.notify(.success)
                    } label: {
                        Label("复制报告", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.items.isEmpty || store.isRunning)
                }
                .font(.caption.weight(.semibold))

                if store.issueCount > 0 && !store.isRunning {
                    Button {
                        let prompt = store.buildAIRepairPrompt(host: host)
                        let repairModel = host.bots.first(where: { $0.id == "main" })?.model ?? ModelProvider.defaultModel
                        copiedBanner = "已发送 \(store.issueCount) 项告警给主 Bot 进行 AI 自动诊断与修复"
                        DSHaptics.notify(.success)
                        Task {
                            await host.sendMessage(sessionId: "main", text: prompt, model: repairModel)
                        }
                        dismiss()
                    } label: {
                        Label("AI 一键诊断并修复（\(store.issueCount) 项告警）", systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DSTheme.warning)
                    .font(.caption.weight(.semibold))
                }

                if let copiedBanner {
                    Text(copiedBanner)
                        .font(.caption)
                        .foregroundStyle(DSTheme.success)
                }
            } header: {
                Text("自检概览与操作")
            } footer: {
                Text("常规自检全部在本机执行，不调用任何模型且绝不弹窗申请系统权限；AI 模型自检仅探测你在本机已配置的模型，报告已自动脱敏。")
            }

            if !store.items.isEmpty {
                let sections: [(key: String, title: String)] = [
                    ("routine", "核心检查（S01–S09）"),
                    ("ENV", "环境（E01–E05）"),
                    ("CFG", "配置（C01–C06）"),
                    ("FEAT", "功能（F01–F08）"),
                    ("TOOL", "工具（T01–T05）"),
                    ("HEALTH", "健康与更新（H01–H03）"),
                    ("aiModels", "模型探针（M10）"),
                ]
                ForEach(sections, id: \.key) { sec in
                    let groupItems = store.items.filter { $0.category == sec.key }
                    if !groupItems.isEmpty {
                        Section("\(sec.title) · \(groupItems.count) 项") {
                            ForEach(groupItems) { item in
                                resultRow(item)
                            }
                        }
                    }
                }
            } else if !store.isRunning {
                Section {
                    Text("点击上方「重新运行」开始自检。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(selectedMode.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !hasTriggeredInitialRun else { return }
            hasTriggeredInitialRun = true
            store.run(mode: selectedMode, host: host)
        }
        .onDisappear {
            if store.isRunning {
                store.cancel()
            }
        }
    }

    private func summaryPill(_ title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }

    private func statusColor(_ status: SelfCheckStatus) -> Color {
        switch status {
        case .pass: return DSTheme.success
        case .warn: return DSTheme.warning
        case .fail: return DSTheme.danger
        case .running: return DSTheme.brand
        case .pending: return .secondary
        }
    }

    private func resultRow(_ item: SelfCheckItemResult) -> some View {
        let tint = statusColor(item.status)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: item.status.iconName)
                    .foregroundStyle(tint)
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let ms = item.durationMs {
                    Text("\(ms) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                DSStatusBadge(item.status.label, color: tint)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if !item.evidence.isEmpty {
                Text(item.evidence)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.fixHint.isEmpty {
                Text("修复建议：\(item.fixHint)")
                    .font(.caption)
                    .foregroundStyle(tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }
}
