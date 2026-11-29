import SwiftUI

public struct BackupHistoryRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let filename: String
    public let destination: String
    public let encrypted: Bool
    public let byteCount: Int
    public let sha256: String
    public let createdAt: Int64
}

/// Batch 3 — Feature 4: Backup & Restore Manager View
/// Supports Local / iCloud Drive single-bundle backups, optional AES-256-GCM encryption
/// (passphrase stored exclusively in `KeychainBridge`), pre-restore overwrite preview, and history.
public struct BackupRestoreView: View {
    @ObservedObject var host: LocalAgentHost
    @State private var destination = "local"
    @State private var enableEncryption = true
    @State private var passphraseInput = ""
    @State private var history: [BackupHistoryRecord] = []
    @State private var latestBundleJSON: String?
    @State private var restoreInputJSON = ""
    @State private var overwritePreviewText: String?
    @State private var showRestoreConfirm = false
    @State private var statusBanner: String?

    private let keychain = KeychainBridge()
    private let passphraseAccount = "backup.encryption.passphrase"

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        List {
            Section("创建备份包（会话 / 记忆 / 设置 / 知识库）") {
                Picker("目标位置", selection: $destination) {
                    Text("本地文件").tag("local")
                    Text("iCloud Drive").tag("icloud")
                }
                .pickerStyle(.segmented)

                Toggle("AES-256-GCM 加密备份包", isOn: $enableEncryption)
                if enableEncryption {
                    SecureField("输入加密口令（仅存 Keychain，不落明文）", text: $passphraseInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                DSActionButton("立即生成备份包", icon: "externaldrive.badge.plus", variant: .prominent) {
                    Task {
                        let pwd: String? = enableEncryption ? passphraseInput.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                        if let pwd, !pwd.isEmpty {
                            _ = try? keychain.setSecret(account: passphraseAccount, value: pwd)
                        }
                        if let res = await host.createDataBackup(destination: destination, passphrase: pwd) {
                            latestBundleJSON = res.bundleJSON
                            statusBanner = "已生成备份 \(res.filename)（\(res.encrypted ? "AES-256-GCM 加密" : "标准 JSON") · SHA-256 已校验）"
                            passphraseInput = ""
                            history = await host.listBackupHistory()
                            DSHaptics.notify(.success)
                        }
                    }
                }
            }

            Section("从备份包校验并恢复") {
                TextEditor(text: $restoreInputJSON)
                    .font(DSTheme3.monoFootnote)
                    .frame(minHeight: 90)
                DSActionButton("校验完整性并预览覆盖范围", icon: "checkmark.shield", variant: .glass) {
                    Task {
                        let savedPwd = (try? await keychain.getSecret(account: passphraseAccount, requireBiometrics: false))?["value"] as? String
                        let activePwd = passphraseInput.isEmpty ? savedPwd : passphraseInput
                        if let preview = await host.inspectBackupBundle(bundleJSON: restoreInputJSON, passphrase: activePwd) {
                            overwritePreviewText = preview
                            showRestoreConfirm = true
                        } else {
                            statusBanner = "备份包校验失败（版本不匹配、口令错误或 SHA-256 篡改）"
                            DSHaptics.notify(.error)
                        }
                    }
                }
            }

            Section("最近备份历史（\(history.count)）") {
                if history.isEmpty {
                    Text("暂无备份记录").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(history) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.filename).font(.caption.monospaced().weight(.semibold))
                                Spacer()
                                DSStatusBadge(
                                    item.encrypted ? "已加密" : item.destination,
                                    color: item.encrypted ? DSTheme3.activeTeal : DSTheme3.brandAdaptive,
                                    icon: item.encrypted ? "lock.fill" : "doc.fill"
                                )
                            }
                            Text("\(item.byteCount) B · SHA-256 \(item.sha256.prefix(12))…")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let statusBanner {
                Section {
                    Text(SecretRedactor.redactCommonTokens(statusBanner))
                        .font(.caption)
                        .foregroundStyle(DSTheme3.activeTeal)
                }
            }
        }
        .navigationTitle("备份与恢复")
        .confirmationDialog("恢复前覆盖提示", isPresented: $showRestoreConfirm, titleVisibility: .visible) {
            Button("确认恢复并覆盖本地数据", role: .destructive) {
                Task {
                    let savedPwd = (try? await keychain.getSecret(account: passphraseAccount, requireBiometrics: false))?["value"] as? String
                    let activePwd = passphraseInput.isEmpty ? savedPwd : passphraseInput
                    statusBanner = await host.applyBackupRestore(bundleJSON: restoreInputJSON, passphrase: activePwd)
                    DSHaptics.notify(.success)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(overwritePreviewText ?? "将覆盖现有会话、记忆与知识库数据。")
        }
        .task {
            history = await host.listBackupHistory()
        }
    }
}
