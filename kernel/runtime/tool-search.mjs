/**
 * P0-2b: Deferred Tool Declaration & Client-Side `tool_search` Engine
 *
 * Implements DeepSeek Messages `defer_loading: true` + `tool_reference`
 * activation (DSH #10812) while enforcing DSH #10163 (always keep >= 1
 * non-deferred tool so the endpoint never returns HTTP 400).
 */

export const CORE_TOOL_SEARCH_SCHEMA = Object.freeze({
  name: 'tool_search',
  description:
    'Search installed session tools, remote plugin catalogs (dsh-market/dshfind), and signed Alpine ARM64 APK packages. Returns tool_reference blocks to activate deferred tools on the next turn without rewriting the prompt cache.',
  defer_loading: false,
  input_schema: {
    type: 'object',
    properties: {
      query: { type: 'string', description: 'Natural language capability query or tool name' },
      limit: { type: 'integer', minimum: 1, maximum: 10, default: 5 },
    },
    required: ['query'],
  },
})

/**
 * Rough token estimator (4 chars/token) for telemetry & unit-test assertions.
 */
export function estimateDeclarationTokens(declarations) {
  let chars = 0
  for (const decl of declarations) {
    if (decl.defer_loading) {
      // Deferred tools only contribute minimal stub overhead until referenced.
      chars += 4
    } else {
      chars += JSON.stringify(decl).length
    }
  }
  return Math.ceil(chars / 4)
}

/**
 * Projects a tool list into DeepSeek Messages declarations with `defer_loading`.
 * Always preserves `tool_search` (and any explicitly pinned core tools) with
 * `defer_loading: false` to prevent HTTP 400 all-deferred errors (DSH #10163).
 */
export function buildDeferredDeclarations(tools, { pinnedNames = ['tool_search'] } = {}) {
  const pinned = new Set(pinnedNames)
  const list = Array.isArray(tools) ? tools : []
  const declarations = list.map((tool) => {
    const isPinned = pinned.has(tool.name) || tool.core === true
    return {
      name: tool.name,
      description: tool.description ?? '',
      input_schema: tool.input_schema ?? tool.inputSchema ?? { type: 'object', properties: {} },
      defer_loading: isPinned ? false : (tool.defer_loading !== false),
    }
  })

  if (!declarations.some((d) => d.name === 'tool_search')) {
    declarations.unshift({ ...CORE_TOOL_SEARCH_SCHEMA })
  }

  // Hard DSH #10163 guard: guarantee at least one tool has defer_loading === false.
  if (declarations.length > 0 && declarations.every((d) => d.defer_loading === true)) {
    declarations[0].defer_loading = false
  }
  return declarations
}

function scoreMatch(queryTokens, candidate) {
  const haystack = [
    candidate.name ?? '',
    candidate.description ?? '',
    candidate.category ?? '',
    ...(Array.isArray(candidate.tags) ? candidate.tags : []),
  ].join(' ').toLowerCase()
  let score = 0
  for (const tok of queryTokens) {
    if (!tok) continue
    if ((candidate.name ?? '').toLowerCase() === tok) score += 10
    else if ((candidate.name ?? '').toLowerCase().includes(tok)) score += 5
    else if (haystack.includes(tok)) score += 2
  }
  return score
}

export class ToolSearchEngine {
  /**
   * Searches installed tools, remote plugin catalogs, and Alpine APK catalogs.
   * Returns `tool_reference` content blocks for installed deferred tools plus
   * `installCandidates` for uninstalled capabilities that can be provisioned.
   */
  search(query, { installedTools = [], pluginCatalog = [], apkCatalog = [], limit = 5 } = {}) {
    const normalized = String(query ?? '').trim().toLowerCase()
    const tokens = normalized.split(/[\s,./_-]+/).filter(Boolean)
    if (tokens.length === 0) {
      return { toolReferences: [], installCandidates: [], contentBlocks: [] }
    }

    const installedMatches = installedTools
      .map((item) => ({ item, score: scoreMatch(tokens, item) }))
      .filter((x) => x.score > 0)
      .sort((a, b) => b.score - a.score)
      .slice(0, limit)

    const toolReferences = installedMatches.map(({ item }) => ({
      type: 'tool_reference',
      tool_name: item.name,
    }))

    const installedNames = new Set(installedTools.map((t) => t.name))
    const externalPool = [
      ...apkCatalog.map((pkg) => ({ ...pkg, sourceKind: 'alpine-apk' })),
      ...pluginCatalog.map((plg) => ({ ...plg, sourceKind: 'npm-plugin' })),
    ]
    const installCandidates = externalPool
      .filter((item) => !installedNames.has(item.name))
      .map((item) => ({ item, score: scoreMatch(tokens, item) }))
      .filter((x) => x.score > 0)
      .sort((a, b) => b.score - a.score)
      .slice(0, limit)
      .map(({ item, score }) => ({
        name: item.name,
        sourceKind: item.sourceKind,
        description: item.description ?? '',
        installable: item.installable === true,
        riskTier: item.riskTier ?? 'L2',
        score,
      }))

    const contentBlocks = [
      ...toolReferences,
      ...(installCandidates.length > 0
        ? [{
            type: 'text',
            text: `Uninstalled candidates available via CapabilityProvisioner: ${installCandidates
              .map((c) => `${c.name} (${c.sourceKind}, installable=${c.installable})`)
              .join(', ')}`,
          }]
        : []),
    ]

    return { toolReferences, installCandidates, contentBlocks }
  }
}
