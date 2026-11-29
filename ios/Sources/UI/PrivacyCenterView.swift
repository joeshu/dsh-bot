import SwiftUI

public struct PrivacyInventoryItem: Identifiable, Equatable, Sendable {
    public let location: String
    public let contents: String
    public let encryptedAtRest: String
    public var id: String { location }
}

public struct PrivacyOutboundPreview: Identifiable, Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let providerId: String
    public let model: String
    public let redactedSummary: String
    public let tokenEstimate: Int
}

public struct PrivacyAuditItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let action: String
    public let detail: String
}

/// Batch 3 — Feature 1: Security & Privacy Center
/// Shows data storage map, redacted outbound LLM previews, tool/file/network permission switches
/// with audit trail, full JSON export, and double-confirmed wipe (integrated with KeychainBridge).
public struct PrivacyCenterView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var inventory: [PrivacyInventoryItem] = []
    @State private var previews: [PrivacyOutboundPreview] = []
    @State private var audits: [PrivacyAuditItem] = []
    @State private var toolsEnabled = true
    @State private var workspaceFileWrite = true
    @State private var networkOutbound = true
    @State private var icloudBackupSync = false
    @State private var exportedJSON: String?
    @State private var showWipeConfirm = false
    @State private var wipeScope = "all"
    @State private var statusBanner: String?

    private let keychain = KeychainBridge()

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        List {
            Section("数据存储地图（本地优先 · 密钥不落明文）") {
                ForEach(inventory) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.location).font(.subheadline.weight(.semibold))
                            Spacer()
                            DSStatusBadge(item.encryptedAtRest, color: DSTheme3.activeTeal, icon: "lock.shield.fill")
                        }
                        Text(item.contents).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("权限总开关与实时审计") {
                Toggle("允许 Agent 调用已授权工具", isOn: $toolsEnabled)
                    .onChange(of: toolsEnabled) { v in Task { await updatePerm("toolsEnabled", v) } }
                Toggle("允许写入沙盒工作区文件", isOn: $workspaceFileWrite)
                    .onChange(of: workspaceFileWrite) { v in Task { await updatePerm("workspaceFileWrite", v) } }
                Toggle("允许出站网络访问", isOn: $networkOutbound)
                    .onChange(of: networkOutbound) { v in Task { await updatePerm("networkOutbound", v) } }
                Toggle("允许加密备份同步至 iCloud Drive", isOn: $icloudBackupSync)
                    .onChange(of: icloudBackupSync) { v in Task { await updatePerm("icloudBackupSync", v) } }
            }

            Section("发往 LLM 的脱敏请求预览（最近 \(previews.count) 条）") {
                if previews.isEmpty {
                    Text("暂无外发请求记录（所有 API Key 与敏感凭证均由 SecretRedactor 自动脱敏）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(previews.prefix(10)) { p in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("\(p.providerId) · \(p.model)").font(.caption.monospaced().weight(.semibold))
                                Spacer()
                                Text("~\(p.tokenEstimate) tok").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            Text(SecretRedactor.redactCommonTokens(p.redactedSummary))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }

            Section("权限变更与安全审计记录（\(audits.count)）") {
                if audits.isEmpty {
                    Text("暂无审计记录").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(audits.prefix(12)) { a in
                        HStack {
                            Text("[\(a.category)] \(a.action)")
                                .font(.caption.monospaced().weight(.semibold))
                            Spacer()
                            Text(a.detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("个人数据导出与一键清除") {
                DSActionButton("导出全部个人数据（JSON · 不含密钥）", icon: "square.and.arrow.up", variant: .glass) {
                    Task {
                        exportedJSON = await host.exportAllPersonalDataJSON()
                        DSHaptics.notify(.success)
                    }
                }
                DSActionButton("清除会话 / 记忆 / 密钥（二次确认）", icon: "trash.fill", variant: .dangerL2) {
                    wipeScope = "all"
                    showWipeConfirm = true
                }
                if let statusBanner {
                    Text(statusBanner).font(.caption).foregroundStyle(DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle("安全与隐私中心")
        .confirmationDialog("确认清除个人隐私记录与密钥？此操作不可撤销。", isPresented: $showWipeConfirm, titleVisibility: .visible) {
            Button("清除隐私记录与全部厂商 Keychain 密钥", role: .destructive) {
                Task {
                    await host.clearPrivacyData(scope: wipeScope, confirmPhrase: "CONFIRM_CLEAR")
                    for acct in ["provider.api_key.deepseek", "provider.api_key.openai", "provider.api_key.anthropic", "backup.encryption.passphrase"] {
                        _ = try? keychain.deleteSecret(account: acct)
                    }
                    await reload()
                    statusBanner = "已按二次确认清除隐私记录与对应 Keychain 密钥"
                    DSHaptics.notify(.warning)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: Binding(
            get: { exportedJSON != nil },
            set: { if !$0 { exportedJSON = nil } }
        )) {
            NavigationStack {
                ScrollView {
                    Text(exportedJSON ?? "")
                        .font(DSTheme3.monoFootnote)
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle("个人数据导出 (JSON)")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { Button("完成") { exportedJSON = nil } }
                }
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        let dash = await host.fetchPrivacyDashboard()
        inventory = dash.inventory
        previews = dash.previews
        audits = dash.audits
        toolsEnabled = dash.permissions["toolsEnabled"] ?? true
        workspaceFileWrite = dash.permissions["workspaceFileWrite"] ?? true
        networkOutbound = dash.permissions["networkOutbound"] ?? true
        icloudBackupSync = dash.permissions["icloudBackupSync"] ?? false
    }

    private func updatePerm(_ key: String, _ enabled: Bool) async {
        await host.setPrivacyPermission(key: key, enabled: enabled)
        audits = (await host.fetchPrivacyDashboard()).audits
    }
}
