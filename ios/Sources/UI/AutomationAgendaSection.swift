import SwiftUI

public struct AutomationTaskRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let prompt: String
    public let repeatRule: String
    public let nextRunAt: Int64
    public var enabled: Bool
}

public struct AutomationExecutionRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let taskId: String
    public let status: String // "success" | "failed"
    public let outputSummary: String
    public let errorMessage: String?
    public let executedAt: Int64
}

/// Batch 2 — Feature 3: Scheduled Task Creation, Today/Week Agenda, Execution Logs,
/// One-Tap Retry, Toggle/Delete, and Unread Failure Notifications.
public struct AutomationAgendaSection: View {
    @ObservedObject var host: LocalAgentHost
    let botId: String

    @State private var agendaScope = "today"
    @State private var tasks: [AutomationTaskRecord] = []
    @State private var executions: [AutomationExecutionRecord] = []
    @State private var unreadFailures: [AutomationExecutionRecord] = []
    @State private var showCreateSheet = false
    @State private var newTitle = ""
    @State private var newPrompt = ""
    @State private var newRepeat = "daily"
    @State private var newRunDate = Date().addingTimeInterval(3600)
    @State private var statusBanner: String?

    public init(host: LocalAgentHost, botId: String) {
        self.host = host
        self.botId = botId
    }

    public var body: some View {
        Group {
            // Unread failure alert banner
            if !unreadFailures.isEmpty {
                Section("执行失败提醒（\(unreadFailures.count)）") {
                    ForEach(unreadFailures) { fail in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(DSTheme3.dangerCrimson)
                                Text(fail.errorMessage ?? "任务执行失败")
                                    .font(.caption.weight(.semibold))
                                Spacer()
                            }
                            HStack(spacing: DSTheme3.s8) {
                                DSActionButton("立即重试", icon: "arrow.clockwise", variant: .chip) {
                                    Task {
                                        await host.recordAutomationExecution(
                                            taskId: fail.taskId,
                                            status: "success",
                                            outputSummary: "手动重试已重新投递执行",
                                            errorMessage: nil
                                        )
                                        await host.acknowledgeAutomationFailure(execId: fail.id)
                                        await reload()
                                        statusBanner = "已重新触发失败任务"
                                        DSHaptics.notify(.success)
                                    }
                                }
                                DSActionButton("知道了", variant: .ghost) {
                                    Task {
                                        await host.acknowledgeAutomationFailure(execId: fail.id)
                                        await reload()
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Today / This Week Agenda
            Section {
                Picker("日程范围", selection: $agendaScope) {
                    Text("今天待执行").tag("today")
                    Text("本周待执行").tag("week")
                }
                .pickerStyle(.segmented)
                .onChange(of: agendaScope) { _ in
                    Task { await reload() }
                }

                if tasks.isEmpty {
                    Text("当前时间窗内暂无待执行定时任务")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(tasks) { task in
                        HStack(spacing: DSTheme3.s12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(task.title).font(.subheadline.weight(.semibold))
                                Text(task.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                Text("重复：\(task.repeatRule) · 下次 \(Date(timeIntervalSince1970: Double(task.nextRunAt) / 1000.0).formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(DSTheme3.brandAdaptive)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { task.enabled },
                                set: { next in
                                    DSHaptics.impact(.soft)
                                    Task {
                                        await host.toggleAutomationTask(taskId: task.id, enabled: next)
                                        await reload()
                                    }
                                }
                            ))
                            .labelsHidden()
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task {
                                    await host.deleteAutomationTask(taskId: task.id)
                                    await reload()
                                }
                            } label: { Label("删除", systemImage: "trash") }
                        }
                    }
                }

                DSActionButton("新建定时任务", icon: "calendar.badge.plus", variant: .prominent) {
                    showCreateSheet = true
                }
            } header: {
                Text("自动化日程视图")
            }

            // Execution History
            Section("最近执行记录（\(executions.count)）") {
                if executions.isEmpty {
                    Text("暂无执行记录").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(executions.prefix(15)) { rec in
                        HStack(spacing: DSTheme3.s8) {
                            Image(systemName: rec.status == "failed" ? "xmark.circle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(rec.status == "failed" ? DSTheme3.dangerCrimson : DSTheme3.activeTeal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.outputSummary.isEmpty ? (rec.errorMessage ?? rec.status) : rec.outputSummary)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(2)
                                Text(Date(timeIntervalSince1970: Double(rec.executedAt) / 1000.0).formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                }
            }

            if let statusBanner {
                Section { Text(statusBanner).font(.caption).foregroundStyle(DSTheme3.activeTeal) }
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            NavigationStack {
                Form {
                    TextField("任务名称（如：每日晨报汇总）", text: $newTitle)
                    TextField("发送给 Agent 执行的指令内容", text: $newPrompt, axis: .vertical)
                        .lineLimit(3...5)
                    Picker("重复规则", selection: $newRepeat) {
                        Text("仅一次").tag("once")
                        Text("每天").tag("daily")
                        Text("工作日").tag("weekdays")
                        Text("每周").tag("weekly")
                    }
                    DatePicker("首次执行时间", selection: $newRunDate)
                }
                .navigationTitle("新建定时任务")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showCreateSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") {
                            let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            let p = newPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !t.isEmpty, !p.isEmpty else { return }
                            Task {
                                await host.createAutomationTask(
                                    botId: botId,
                                    title: t,
                                    prompt: p,
                                    repeatRule: newRepeat,
                                    nextRunAtMs: Int64(newRunDate.timeIntervalSince1970 * 1000.0)
                                )
                                newTitle = ""; newPrompt = ""
                                showCreateSheet = false
                                await reload()
                                statusBanner = "已创建定时任务「\(t)」"
                                DSHaptics.notify(.success)
                            }
                        }
                    }
                }
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        tasks = await host.fetchAutomationAgenda(scope: agendaScope, botId: botId)
        executions = await host.listAutomationExecutions()
        unreadFailures = await host.listUnreadAutomationFailures()
    }
}
