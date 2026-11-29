/**
 * P1-2a: Intent Router
 *
 * Classifies natural-language user prompts, active session mode, and workspace
 * file extensions into concrete capability requirements across three artifact
 * classes: `alpine-apk`, `npm-plugin`, and `pyodide-wheel`.
 */

const INTENT_RULES = [
  {
    id: 'json-cli',
    patterns: [/\bjq\b/i, /\bjson\b/i, /解析\s*json/i, /格式化\s*json/i],
    extensions: ['.json', '.jsonl'],
    capability: { name: 'jq', kind: 'alpine-apk', riskTier: 'L0', reason: '轻量 JSON 命令行检索与转换' },
  },
  {
    id: 'code-search',
    patterns: [/\bripgrep\b/i, /\brg\b/i, /全文搜索/i, /正则检索/i, /grep/i],
    extensions: ['.swift', '.mjs', '.ts', '.py', '.c', '.m'],
    capability: { name: 'ripgrep', kind: 'alpine-apk', riskTier: 'L0', reason: '高速代码仓库正则检索' },
  },
  {
    id: 'git-vcs',
    patterns: [/\bgit\b/i, /提交记录/i, /diff/i, /分支/i, /cherry-pick/i],
    extensions: ['.git', '.gitignore'],
    capability: { name: 'git', kind: 'alpine-apk', riskTier: 'L1', reason: '本地 Git 版本历史与差异分析' },
  },
  {
    id: 'sqlite-query',
    patterns: [/\bsqlite/i, /\bsql\b/i, /数据库查询/i],
    extensions: ['.sqlite', '.sqlite3', '.db'],
    capability: { name: 'sqlite', kind: 'alpine-apk', riskTier: 'L0', reason: '本地 SQLite 只读与结构化分析' },
  },
  {
    id: 'network-fetch',
    patterns: [/\bcurl\b/i, /下载链接/i, /接口调试/i, /http\s*请求/i],
    extensions: [],
    capability: { name: 'curl', kind: 'alpine-apk', riskTier: 'L2', reason: '受控网络请求工具（需显式网络策略）' },
  },
  {
    id: 'python-data',
    patterns: [/pandas/i, /numpy/i, /csv/i, /parquet/i, /数据分析/i, /统计回归/i, /画图/i],
    extensions: ['.csv', '.tsv', '.parquet', '.xlsx'],
    capability: { name: 'pyodide-data-pack', kind: 'pyodide-wheel', riskTier: 'L0', reason: '离线 Python 数据分析运行时' },
  },
]

export class IntentRouter {
  /**
   * Routes a session turn to ranked capability recommendations.
   */
  route({ prompt = '', sessionMode = 'standard', workspaceExtensions = [], installedNames = [] } = {}) {
    const text = String(prompt ?? '')
    const extSet = new Set(
      (Array.isArray(workspaceExtensions) ? workspaceExtensions : []).map((e) => String(e).toLowerCase()),
    )
    const installed = new Set(installedNames)
    const scored = []

    for (const rule of INTENT_RULES) {
      let score = 0
      const matchedBy = []
      if (rule.patterns.some((re) => re.test(text))) {
        score += 10
        matchedBy.push('intent')
      }
      if (rule.extensions.some((ext) => extSet.has(ext))) {
        score += 4
        matchedBy.push('workspace')
      }
      if (sessionMode === 'ptc-python' && rule.capability.kind === 'pyodide-wheel') {
        score += 3
        matchedBy.push('mode')
      }
      if (score > 0) {
        scored.push({
          ...rule.capability,
          score,
          matchedBy,
          alreadyInstalled: installed.has(rule.capability.name),
        })
      }
    }

    return scored.sort((a, b) => b.score - a.score)
  }
}
