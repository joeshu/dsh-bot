import Foundation

public struct CapabilityRecommendationChip: Identifiable, Equatable, Sendable {
    public let id: String
    public let toolName: String
    public let sourceKind: String // "alpine-apk" | "pyodide-wheel" | "npm-plugin"
    public let subtitle: String
    public let riskTier: ToolRiskTier
    public let score: Int
}

/// P2-1a: Context-aware offline recommender producing up to 3 one-tap
/// capability chips from workspace file extensions, active session mode,
/// and historical co-occurrence signals.
public enum CapabilityRecommender {
    private struct Rule {
        let toolName: String
        let sourceKind: String
        let subtitle: String
        let riskTier: ToolRiskTier
        let extensions: Set<String>
        let keywords: [String]
        let preferredModes: Set<String>
    }

    private static let rules: [Rule] = [
        Rule(
            toolName: "jq",
            sourceKind: "alpine-apk",
            subtitle: "JSON 结构化解析",
            riskTier: .l0ReadOnly,
            extensions: ["json", "jsonl"],
            keywords: ["json", "jq", "字段"],
            preferredModes: ["standard", "creator"]
        ),
        Rule(
            toolName: "ripgrep",
            sourceKind: "alpine-apk",
            subtitle: "高速代码正则搜索",
            riskTier: .l0ReadOnly,
            extensions: ["swift", "mjs", "ts", "py", "c", "m"],
            keywords: ["搜索", "grep", "rg", "查找"],
            preferredModes: ["standard", "creator"]
        ),
        Rule(
            toolName: "git",
            sourceKind: "alpine-apk",
            subtitle: "本地仓库差异分析",
            riskTier: .l1ScopedMutation,
            extensions: ["git", "gitignore"],
            keywords: ["git", "diff", "commit", "分支"],
            preferredModes: ["standard", "creator"]
        ),
        Rule(
            toolName: "pyodide-data-pack",
            sourceKind: "pyodide-wheel",
            subtitle: "离线 Python 数据分析",
            riskTier: .l0ReadOnly,
            extensions: ["csv", "tsv", "parquet", "xlsx"],
            keywords: ["csv", "pandas", "numpy", "统计", "图表"],
            preferredModes: ["ptc-python"]
        ),
        Rule(
            toolName: "sqlite",
            sourceKind: "alpine-apk",
            subtitle: "SQLite 本地查询",
            riskTier: .l0ReadOnly,
            extensions: ["sqlite", "sqlite3", "db"],
            keywords: ["sql", "sqlite", "数据库"],
            preferredModes: ["standard", "ptc-python"]
        )
    ]

    public static func recommendTopThree(
        prompt: String,
        sessionMode: String,
        workspaceFileExtensions: [String],
        installedToolNames: Set<String>,
        historicalToolFrequency: [String: Int] = [:]
    ) -> [CapabilityRecommendationChip] {
        let lowerPrompt = prompt.lowercased()
        let extSet = Set(workspaceFileExtensions.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })

        let candidates: [CapabilityRecommendationChip] = rules.compactMap { rule in
            guard !installedToolNames.contains(rule.toolName) else { return nil }
            var score = 0
            if rule.keywords.contains(where: { lowerPrompt.contains($0) }) {
                score += 10
            }
            if !rule.extensions.isDisjoint(with: extSet) {
                score += 5
            }
            if rule.preferredModes.contains(sessionMode) {
                score += 2
            }
            if let freq = historicalToolFrequency[rule.toolName], freq > 0 {
                score += min(freq, 5)
            }
            guard score > 0 else { return nil }
            return CapabilityRecommendationChip(
                id: "\(rule.sourceKind):\(rule.toolName)",
                toolName: rule.toolName,
                sourceKind: rule.sourceKind,
                subtitle: rule.subtitle,
                riskTier: rule.riskTier,
                score: score
            )
        }

        return Array(candidates.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.toolName < rhs.toolName
        }.prefix(3))
    }
}
