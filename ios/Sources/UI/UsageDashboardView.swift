import Charts
import SwiftUI

public struct LedgerUsageBucket: Identifiable, Equatable, Sendable {
    public let bucket: String
    public let calls: Int
    public let inputTokens: Int
    public let cacheReadTokens: Int
    public let outputTokens: Int
    public let totalTokens: Int
    public let costUsd: Double
    public var id: String { bucket }
}

public struct LedgerBudgetSnapshot: Equatable, Sendable {
    public let status: String // "ok" | "warn" | "block"
    public let dailySpendUsd: Double
    public let monthlySpendUsd: Double
    public let dailyBudgetUsd: Double
    public let monthlyBudgetUsd: Double
    public let blockOnExceed: Bool
    public let message: String?
}

/// Feature 2: SQLite-backed Usage & Cost Dashboard with Swift Charts visualization,
/// input/output token breakdown, and daily/monthly budget alerts & optional interception.
public struct UsageDashboardView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var dimension = "day"
    @State private var buckets: [LedgerUsageBucket] = []
    @State private var totalTokens = 0
    @State private var totalCostUsd = 0.0
    @State private var budgetStatus: LedgerBudgetSnapshot?
    @State private var dailyBudgetInput = ""
    @State private var monthlyBudgetInput = ""
    @State private var blockOnExceed = false
    @State private var statusBanner: String?

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        List {
            if let budgetStatus, budgetStatus.status != "ok", let msg = budgetStatus.message {
                Section {
                    HStack(spacing: DSTheme3.s8) {
                        Image(systemName: budgetStatus.status == "block" ? "hand.raised.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(budgetStatus.status == "block" ? DSTheme3.dangerCrimson : DSTheme3.warningAmber)
                        Text(msg)
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("总览与维度切换") {
                Picker("统计维度", selection: $dimension) {
                    Text("按天").tag("day")
                    Text("按月").tag("month")
                    Text("按会话").tag("session")
                    Text("按模型").tag("model")
                }
                .pickerStyle(.segmented)
                .onChange(of: dimension) { _ in
                    Task { await reload() }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("累计 Token")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(totalTokens)")
                            .font(.title3.monospacedDigit().bold())
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("累计预估花费")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "$%.4f", totalCostUsd))
                            .font(.title3.monospacedDigit().bold())
                            .foregroundStyle(DSTheme3.brandAdaptive)
                    }
                }
                .padding(.vertical, 4)

                if !buckets.isEmpty {
                    Chart(buckets.prefix(10)) { item in
                        BarMark(
                            x: .value("维度", item.bucket),
                            y: .value("输入 Token", item.inputTokens)
                        )
                        .foregroundStyle(DSTheme3.brandAdaptive)
                        BarMark(
                            x: .value("维度", item.bucket),
                            y: .value("输出 Token", item.outputTokens)
                        )
                        .foregroundStyle(DSTheme3.activeTeal)
                    }
                    .frame(height: 180)
                    .padding(.vertical, 6)
                } else {
                    Text("暂无 LLM 记账记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("明细拆分（输入 / 缓存 / 输出 / 花费）") {
                ForEach(buckets) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.bucket)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(String(format: "$%.4f", item.costUsd))
                                .font(DSTheme3.monoFootnote)
                                .foregroundStyle(DSTheme3.brandAdaptive)
                        }
                        Text("调用 \(item.calls) 次 · 输入 \(item.inputTokens)（缓存 \(item.cacheReadTokens)）· 输出 \(item.outputTokens)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("日预算与月预算治理") {
                HStack {
                    Text("日预算（USD）")
                    Spacer()
                    TextField("0 表示不限", text: $dailyBudgetInput)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                }
                HStack {
                    Text("月预算（USD）")
                    Spacer()
                    TextField("0 表示不限", text: $monthlyBudgetInput)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                }
                Toggle("超预算时强制拦截请求", isOn: $blockOnExceed)
                DSActionButton("保存预算策略", icon: "checkmark.shield.fill", variant: .prominent) {
                    let daily = Double(dailyBudgetInput) ?? 0
                    let monthly = Double(monthlyBudgetInput) ?? 0
                    Task {
                        budgetStatus = await host.saveUsageBudget(
                            dailyUsd: daily,
                            monthlyUsd: monthly,
                            blockOnExceed: blockOnExceed
                        )
                        CostBudgetGovernor.shared.dailyBudgetUSD = daily
                        CostBudgetGovernor.shared.budgetAction = blockOnExceed ? .stop : .warn
                        statusBanner = "已保存日/月预算并同步至 SQLite 记账器"
                        DSHaptics.notify(.success)
                    }
                }
                if let statusBanner {
                    Text(statusBanner)
                        .font(.caption)
                        .foregroundStyle(DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle("用量与成本")
        .task { await reload() }
    }

    private func reload() async {
        let summary = await host.fetchUsageLedgerSummary(dimension: dimension)
        buckets = summary.buckets
        totalTokens = summary.totalTokens
        totalCostUsd = summary.totalCostUsd
        budgetStatus = summary.budget
        if let b = summary.budget {
            dailyBudgetInput = b.dailyBudgetUsd > 0 ? String(format: "%.2f", b.dailyBudgetUsd) : ""
            monthlyBudgetInput = b.monthlyBudgetUsd > 0 ? String(format: "%.2f", b.monthlyBudgetUsd) : ""
            blockOnExceed = b.blockOnExceed
        }
    }
}
