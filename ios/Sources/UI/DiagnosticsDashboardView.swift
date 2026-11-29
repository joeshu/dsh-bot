import Charts
import SwiftUI

public struct EngineHealthRecord: Identifiable, Equatable, Sendable {
    public let engine: String
    public let status: String
    public let uptimeSeconds: Int
    public let restartCount: Int
    public var id: String { engine }
}

public struct MemorySamplePoint: Identifiable, Equatable, Sendable {
    public let id: Int
    public let footprintMB: Double
    public let availableMB: Double
    public let tier: String
}

public struct ToolLatencyStat: Identifiable, Equatable, Sendable {
    public let toolName: String
    public let calls: Int
    public let avgDurationMs: Int
    public let maxDurationMs: Int
    public let failureRate: Double
    public var id: String { toolName }
}

public struct DiagnosticErrorItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let source: String
    public let message: String
    public let detail: String
}

/// Batch 3 — Feature 2: Diagnostics Dashboard
/// Displays tri-engine health, live memory curve (Swift Charts + v4 MemoryGovernor),
/// tool latency/failure ranking, expandable error logs, and secret-free support bundle export.
public struct DiagnosticsDashboardView: View {
    @ObservedObject var host: LocalAgentHost
    @ObservedObject private var memoryGovernor = MemoryGovernor.shared
    @State private var engines: [EngineHealthRecord] = []
    @State private var memorySeries: [MemorySamplePoint] = []
    @State private var toolRanking: [ToolLatencyStat] = []
    @State private var errors: [DiagnosticErrorItem] = []
    @State private var expandedErrorIDs: Set<String> = []
    @State private var exportedBundle: (filename: String, content: String)?
    @State private var statusBanner: String?

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        List {
            Section("三引擎健康（状态 / 运行时长 / 重启次数）") {
                ForEach(engines) { eng in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(eng.engine.uppercased()).font(.subheadline.weight(.semibold))
                            Text("运行 \(eng.uptimeSeconds)s · 重启 \(eng.restartCount) 次")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        DSStatusBadge(
                            eng.status,
                            color: eng.status == "running" ? DSTheme3.activeTeal : DSTheme3.brandAdaptive
                        )
                    }
                }
            }

            Section("内存占用曲线与 Jetsam 风险（v4 仲裁器实测）") {
                HStack {
                    Text(String(format: "当前占用 %.0f MB · 可用 %.0f MB", memoryGovernor.snapshot.physFootprintMB, memoryGovernor.snapshot.availableMB))
                        .font(DSTheme3.monoFootnote)
                    Spacer()
                    DSStatusBadge(memoryGovernor.tier.displayName, color: memoryGovernor.tier == .critical ? DSTheme3.dangerCrimson : DSTheme3.activeTeal)
                }

                if !memorySeries.isEmpty {
                    Chart(memorySeries) { pt in
                        LineMark(
                            x: .value("采样", pt.id),
                            y: .value("占用 MB", pt.footprintMB)
                        )
                        .foregroundStyle(DSTheme3.brandAdaptive)
                    }
                    .frame(height: 160)
                    .padding(.vertical, 4)
                } else {
                    Text("点击下方「采样当前内存」记录实时趋势").font(.caption).foregroundStyle(.secondary)
                }

                DSActionButton("采样当前内存点", icon: "waveform.path.ecg", variant: .chip) {
                    Task {
                        let snap = memoryGovernor.refreshSnapshot()
                        await host.recordDiagnosticsMemorySample(
                            footprintMB: snap.physFootprintMB,
                            availableMB: snap.availableMB,
                            tier: snap.tier.rawValue
                        )
                        await reload()
                    }
                }
            }

            Section("工具调用耗时排行与失败率") {
                if toolRanking.isEmpty {
                    Text("暂无工具性能样本").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(toolRanking) { stat in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stat.toolName).font(.subheadline.weight(.semibold))
                                Text("调用 \(stat.calls) 次 · 峰值 \(stat.maxDurationMs) ms · 失败率 \(Int(stat.failureRate * 100))%")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(stat.avgDurationMs) ms")
                                .font(DSTheme3.monoFootnote)
                                .foregroundStyle(DSTheme3.brandAdaptive)
                        }
                    }
                }
            }

            Section("最近错误日志（点击展开详情）") {
                if errors.isEmpty {
                    Text("暂无异常错误记录").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(errors) { err in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("[\(err.source)] \(err.message)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(DSTheme3.dangerCrimson)
                                Spacer()
                                Image(systemName: expandedErrorIDs.contains(err.id) ? "chevron.up" : "chevron.down")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if expandedErrorIDs.contains(err.id), !err.detail.isEmpty {
                                Text(err.detail)
                                    .font(DSTheme3.monoFootnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if expandedErrorIDs.contains(err.id) { expandedErrorIDs.remove(err.id) }
                            else { expandedErrorIDs.insert(err.id) }
                        }
                    }
                }
            }

            Section("支持诊断包导出（已脱敏，不含密钥）") {
                DSActionButton("导出脱敏诊断包", icon: "doc.zipper", variant: .prominent) {
                    Task {
                        exportedBundle = await host.exportDiagnosticsSupportBundle()
                        statusBanner = "已生成脱敏支持诊断包（零密钥泄漏）"
                        DSHaptics.notify(.success)
                    }
                }
                if let statusBanner {
                    Text(statusBanner).font(.caption).foregroundStyle(DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle("诊断仪表盘")
        .sheet(isPresented: Binding(
            get: { exportedBundle != nil },
            set: { if !$0 { exportedBundle = nil } }
        )) {
            NavigationStack {
                ScrollView {
                    Text(exportedBundle?.content ?? "")
                        .font(DSTheme3.monoFootnote)
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle(exportedBundle?.filename ?? "诊断包")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { Button("完成") { exportedBundle = nil } }
                }
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        let snap = await host.fetchDiagnosticsSnapshot()
        engines = snap.engines
        memorySeries = snap.memorySeries
        toolRanking = snap.toolRanking
        errors = snap.errors
    }
}
