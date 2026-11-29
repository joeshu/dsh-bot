import SwiftUI

/// Candidate reusable skill distilled by v4 `SkillDistiller`.
public struct DistilledSkillCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let signature: String
    public let occurrences: Int
}

/// Workspace & Skills extension section for verified Offline Packs (`OfflinePackStore`)
/// and trajectory-distilled skills (`SkillDistiller`).
public struct OfflinePacksAndSkillsSection: View {
    @ObservedObject var host: LocalAgentHost
    @State private var distilledCandidates: [DistilledSkillCandidate] = []
    @State private var isDistilling = false
    @State private var statusNote: String?

    public init(host: LocalAgentHost) {
        self.host = host
    }

    public var body: some View {
        Group {
            Section {
                ForEach(host.offlinePackStore.availablePacks) { pack in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: DSTheme3.s8) {
                            Image(systemName: pack.verified ? "checkmark.shield.fill" : "shield.slash")
                                .foregroundStyle(pack.verified ? DSTheme3.activeTeal : .secondary)
                            Text(pack.displayName)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(String(format: "%.1f MB", pack.estimatedSizeMB))
                                .font(DSTheme3.monoFootnote)
                                .foregroundStyle(.secondary)
                        }
                        Text("包含：\(pack.includedTools.joined(separator: " · "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let sha = pack.expectedSHA256 {
                            Text("SHA-256: \(sha.prefix(16))… · 已钉死")
                                .font(.caption2.monospaced())
                                .foregroundStyle(DSTheme3.activeTeal)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(pack.displayName)，包含 \(pack.includedTools.joined(separator: "、"))，\(pack.verified ? "已通过 SHA-256 验签" : "未验签")")
                }
            } header: {
                Text("分层离线工具包（Offline Packs）")
            }

            Section {
                if distilledCandidates.isEmpty {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("跨会话技能沉淀")
                                .font(.subheadline.weight(.semibold))
                            Text("扫描非私密会话轨迹，提炼高频成功工具链为可复用技能")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        DSActionButton("扫描轨迹", icon: "sparkles", variant: .glass, isLoading: isDistilling) {
                            Task {
                                isDistilling = true
                                distilledCandidates = await host.distillSkills()
                                isDistilling = false
                                statusNote = distilledCandidates.isEmpty
                                    ? "暂无新的重复工具链可沉淀"
                                    : "发现 \(distilledCandidates.count) 条高频工具链"
                            }
                        }
                    }
                } else {
                    ForEach(distilledCandidates) { item in
                        VStack(alignment: .leading, spacing: DSTheme3.s8) {
                            Text(item.signature)
                                .font(DSTheme3.monoFootnote)
                            Text("跨会话复用 \(item.occurrences) 次 · 已过滤私密会话")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack(spacing: DSTheme3.s8) {
                                DSActionButton("保存为技能", icon: "plus.circle.fill", variant: .prominent) {
                                    distilledCandidates.removeAll { $0.id == item.id }
                                    statusNote = "已保存技能模板 \(item.id)"
                                    DSHaptics.notify(.success)
                                }
                                DSActionButton("忽略", variant: .ghost) {
                                    distilledCandidates.removeAll { $0.id == item.id }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if let statusNote {
                    Text(statusNote)
                        .font(.caption)
                        .foregroundStyle(DSTheme3.activeTeal)
                }
            } header: {
                Text("轨迹技能沉淀（SkillDistiller）")
            }
        }
    }
}
