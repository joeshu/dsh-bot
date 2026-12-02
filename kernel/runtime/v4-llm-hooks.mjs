// v4-llm-hooks.mjs — Unified LLM lifecycle hooks for Batch 1/2/3 services on the
// v4 two-stage Cordis `ctx` (post runV4Profile, inside wireV4Services / Stage B).
//
// Hooks wired here:
//   1. Batch 1 CostTracker      -> recordCall() on llm/response & assistant/message usage
//   2. Batch 1 ProviderRouter   -> resolveRoute() on llm/request & agent/pre-step
//   3. Batch 2 KnowledgeRagStore -> queryKnowledge() RAG citation injection on system-prompt/assemble & agent/pre-step
//   4. Batch 2 AutomationSchedulerStore -> guarded periodic background trigger loop (Stage B)
//   5. Batch 3 PrivacyAuditStore -> recordOutboundPreview() redacted outbound audit on llm/request & agent/pre-step

function extractTextFromPayload(payload = {}) {
  if (typeof payload.prompt === 'string' && payload.prompt.trim()) return payload.prompt.trim()
  if (typeof payload.userMessage === 'string' && payload.userMessage.trim()) return payload.userMessage.trim()
  if (typeof payload.query === 'string' && payload.query.trim()) return payload.query.trim()
  if (Array.isArray(payload.messages) && payload.messages.length > 0) {
    for (let i = payload.messages.length - 1; i >= 0; i -= 1) {
      const m = payload.messages[i]
      if (!m) continue
      if (m.role === 'user' || i === payload.messages.length - 1) {
        if (typeof m.content === 'string' && m.content.trim()) return m.content.trim()
        if (Array.isArray(m.content)) {
          const text = m.content
            .map((part) => (typeof part === 'string' ? part : part?.text ?? ''))
            .filter(Boolean)
            .join(' ')
            .trim()
          if (text) return text
        }
      }
    }
  }
  return ''
}

function estimateTokens(text) {
  if (!text) return 0
  return Math.max(1, Math.ceil(String(text).length / 4))
}

function formatRagContext(citations = []) {
  if (!Array.isArray(citations) || citations.length === 0) return ''
  const lines = citations.map((c, idx) => {
    const title = String(c.title ?? c.docId ?? `doc-${idx + 1}`)
    const excerpt = String(c.excerpt ?? '').replace(/\s+/g, ' ').trim().slice(0, 240)
    return `[${idx + 1}] ${title} (chunk #${c.chunkIndex ?? 0}): ${excerpt}`
  })
  return `<knowledge_citations>\n${lines.join('\n')}\n</knowledge_citations>`
}

/**
 * Wires Batch 1 (CostTracker, ProviderRouter), Batch 2 (KnowledgeRagStore),
 * and Batch 3 (PrivacyAuditStore) onto the live Cordis `ctx` after Stage A boot.
 */
export function wireV4LLMHooks({
  ctx,
  runtime = {},
  rpc = null,
  costTracker = null,
  providerRouter = null,
  knowledgeStore = null,
  privacyStore = null,
} = {}) {
  if (!ctx || typeof ctx.on !== 'function') {
    return { wired: false, disposers: [], hooks: [] }
  }
  if (ctx.__dsbotV4LLMHooksWired) {
    return { wired: true, disposers: [], hooks: ['already-wired'] }
  }
  ctx.__dsbotV4LLMHooksWired = true

  const disposers = []
  const hooks = []
  const register = (event, handler) => {
    const dispose = ctx.on(event, handler, { global: true })
    if (typeof dispose === 'function') disposers.push(dispose)
    hooks.push(event)
  }

  // Shared helper: resolve session route & sync runtime.providerBaseURL
  const applySessionRoute = (payload = {}) => {
    if (!providerRouter || typeof providerRouter.resolveRoute !== 'function') return null
    const sessionId = String(payload.sessionId ?? payload.session?.id ?? 'main')
    try {
      const route = providerRouter.resolveRoute(sessionId)
      if (!route) return null
      payload.route = route
      if (!payload.providerId && route.providerId) payload.providerId = route.providerId
      if (!payload.model && route.model) payload.model = route.model
      if (route.providerBaseURL) {
        payload.providerBaseURL = route.providerBaseURL
        runtime.providerBaseURL = route.providerBaseURL
        if (typeof process !== 'undefined' && process.env) {
          process.env.DS_BOT_PROVIDER_BASE_URL = route.providerBaseURL
        }
      }
      return route
    } catch (error) {
      ctx?.logger?.warn?.(`ProviderRouter resolveRoute skipped: ${String(error)}`)
      return null
    }
  }

  // Shared helper: inject top-3 local RAG citations into payload
  const applyKnowledgeRag = (payload = {}) => {
    if (!knowledgeStore || typeof knowledgeStore.queryKnowledge !== 'function') return []
    const query = extractTextFromPayload(payload)
    if (!query) return []
    try {
      const citations = knowledgeStore.queryKnowledge({ query, topK: 3 })
      if (!Array.isArray(citations) || citations.length === 0) return []
      const block = formatRagContext(citations)
      payload.ragCitations = citations
      payload.ragContext = block
      if (typeof payload.systemPrompt === 'string' && !payload.systemPrompt.includes('<knowledge_citations>')) {
        payload.systemPrompt = `${payload.systemPrompt}\n\n${block}`.trim()
      }
      return citations
    } catch (error) {
      ctx?.logger?.warn?.(`KnowledgeRagStore queryKnowledge skipped: ${String(error)}`)
      return []
    }
  }

  // Shared helper: record redacted outbound preview (zero plaintext secrets)
  const applyPrivacyPreview = (payload = {}, route = null) => {
    if (!privacyStore || typeof privacyStore.recordOutboundPreview !== 'function') return null
    const rawSummary = extractTextFromPayload(payload)
    if (!rawSummary) return null
    const sessionId = String(payload.sessionId ?? payload.session?.id ?? 'main')
    const providerId = String(payload.providerId ?? route?.providerId ?? 'deepseek')
    const model = String(payload.model ?? route?.model ?? 'deepseek-chat')
    const tokenEstimate = Number.isFinite(Number(payload.tokenEstimate)) && Number(payload.tokenEstimate) > 0
      ? Number(payload.tokenEstimate)
      : estimateTokens(rawSummary)
    try {
      const rec = privacyStore.recordOutboundPreview({
        sessionId,
        providerId,
        model,
        rawSummary,
        tokenEstimate,
      })
      payload.privacyPreviewId = rec?.id ?? null
      return rec
    } catch (error) {
      ctx?.logger?.warn?.(`PrivacyAuditStore recordOutboundPreview skipped: ${String(error)}`)
      return null
    }
  }

  // Shared helper: record token usage & cost ledger
  const recordUsage = (payload = {}) => {
    if (!costTracker || typeof costTracker.recordCall !== 'function') return null
    const streamUsage = payload.data?.stream?.usage ?? payload.stream?.usage ?? null
    const usage = payload.usage
      ?? payload.message?.usage
      ?? payload.data?.message?.usage
      ?? payload.data?.usage
      ?? streamUsage
      ?? null
    if (!usage || typeof usage !== 'object') return null
    const inputTokens = Number(usage.inputTokens ?? usage.promptTokens ?? usage.prompt_tokens ?? usage.input_tokens ?? 0)
    const cacheReadTokens = Number(usage.cacheReadTokens ?? usage.prompt_cache_hit_tokens ?? usage.cache_read_input_tokens ?? 0)
    const outputTokens = Number(usage.outputTokens ?? usage.completionTokens ?? usage.completion_tokens ?? usage.output_tokens ?? 0)
    if (inputTokens <= 0 && outputTokens <= 0) return null
    const sessionId = String(payload.sessionId ?? payload.session?.id ?? 'main')
    const route = providerRouter?.resolveRoute?.(sessionId) ?? null
    const providerId = String(payload.providerId ?? route?.providerId ?? 'deepseek')
    const model = String(payload.model ?? payload.message?.model ?? payload.data?.message?.model ?? payload.data?.model ?? route?.model ?? 'deepseek-chat')
    try {
      const result = costTracker.recordCall({
        sessionId,
        providerId,
        model,
        inputTokens,
        cacheReadTokens,
        outputTokens,
        timestamp: Number.isSafeInteger(payload.timestamp) ? payload.timestamp : Date.now(),
      })
      if (result?.budgetStatus && result.budgetStatus.status !== 'ok') {
        rpc?.notify?.('usage.budget.alert', {
          sessionId,
          ...result.budgetStatus,
        })
      }
      return result
    } catch (error) {
      ctx?.logger?.warn?.(`CostTracker recordCall skipped: ${String(error)}`)
      return null
    }
  }

  // 1 & 3 & 5: Outbound LLM request / pre-step hook (Route + RAG + Privacy Preview)
  // NOTE (2026-11-29): 'agent/pre-step' and 'system-prompt/assemble' are Cordis
  // WATERFALL events: a listener that never calls next() vetoes the rest of the
  // chain and its return value becomes the waterfall result. The first version
  // of these handlers returned undefined without calling next(), so the
  // system-prompt assembly came back undefined and the working-directory
  // contributor crashed on `assembly.contexts` (CI run 46221730801, smoke step).
  // These handlers only mutate the payload, so they must always pass through.
  const passThrough = (mutate) => async (payload = {}, ...rest) => {
    mutate(payload)
    const next = rest[rest.length - 1]
    if (typeof next === 'function') return next()
    return payload
  }
  const onOutboundStep = passThrough((payload) => {
    const route = applySessionRoute(payload)
    applyKnowledgeRag(payload)
    applyPrivacyPreview(payload, route)
  })
  register('llm/request', onOutboundStep)
  register('agent/pre-step', onOutboundStep)

  // 3: Dedicated system-prompt assembly hook for RAG citation injection
  register('system-prompt/assemble', passThrough((payload) => {
    applyKnowledgeRag(payload)
  }))

  // 1: Inbound LLM response & session assistant message usage tracking
  register('llm/response', (payload = {}) => {
    recordUsage(payload)
  })
  register('session/event', (first = {}, second = null) => {
    // Cordis/DSH emits ('session/event', session, event); unit tests may emit ('session/event', event).
    const session = second && typeof second === 'object' ? first : null
    const event = second && typeof second === 'object' ? second : first
    if (!event || typeof event !== 'object') return
    const type = event.type
    if (
      type === 'assistant/message'
      || type === 'message/assistant'
      || type === 'llm/usage'
      || event.usage
      || event.data?.usage
      || event.data?.message?.usage
      || event.data?.stream?.usage
    ) {
      recordUsage({
        ...event,
        sessionId: event.sessionId ?? session?.id ?? 'main',
        timestamp: Number.isSafeInteger(event.time) ? event.time : event.timestamp,
      })
    }
  })

  return {
    wired: true,
    hooks,
    disposers,
    dispose() {
      for (const fn of disposers) {
        try { fn() } catch {}
      }
      disposers.length = 0
      delete ctx.__dsbotV4LLMHooksWired
    },
  }
}

/**
 * Starts the Stage-B periodic background trigger loop for Batch 2 AutomationSchedulerStore.
 * Polls due tasks (`nextRunAt <= now`), dispatches them through `onTrigger` (or `rpc.notify`),
 * and records each execution cleanly without crashing on idle or errors.
 */
export function startAutomationSchedulerLoop({
  automationStore,
  ctx = null,
  rpc = null,
  onTrigger = null,
  intervalMs = 60_000,
} = {}) {
  if (!automationStore || typeof automationStore.getAgenda !== 'function') {
    return { active: false, tick: async () => [], stop: () => {} }
  }

  let stopped = false
  let running = false

  async function tick(now = Date.now()) {
    if (stopped || running) return []
    running = true
    const executed = []
    try {
      const agenda = automationStore.getAgenda({ scope: 'today', now })
      const dueTasks = agenda.filter((task) => task.enabled && Number(task.nextRunAt) <= now)
      for (const task of dueTasks) {
        try {
          let outputSummary = `Triggered scheduled task "${task.title}"`
          if (typeof onTrigger === 'function') {
            const res = await onTrigger(task, now)
            if (typeof res === 'string' && res.trim()) outputSummary = res.trim()
            else if (res && typeof res.summary === 'string') outputSummary = res.summary
          } else {
            rpc?.notify?.('automation.task.due', {
              taskId: task.id,
              title: task.title,
              prompt: task.prompt,
              botId: task.botId,
              triggeredAt: now,
            })
          }
          const rec = automationStore.recordExecution({
            taskId: task.id,
            status: 'success',
            outputSummary,
            executedAt: now,
          })
          executed.push({ taskId: task.id, status: 'success', executionId: rec?.id ?? null })
        } catch (error) {
          const rec = automationStore.recordExecution({
            taskId: task.id,
            status: 'failed',
            outputSummary: '',
            errorMessage: error?.message ?? String(error),
            executedAt: now,
          })
          ctx?.logger?.warn?.(`Automation task "${task.id}" failed: ${String(error)}`)
          executed.push({ taskId: task.id, status: 'failed', executionId: rec?.id ?? null })
        }
      }
    } catch (error) {
      ctx?.logger?.warn?.(`Automation scheduler tick error: ${String(error)}`)
    } finally {
      running = false
    }
    return executed
  }

  const timer = setInterval(() => {
    void tick(Date.now())
  }, Math.max(1_000, Number(intervalMs) || 60_000))
  if (typeof timer.unref === 'function') timer.unref()

  return {
    active: true,
    tick,
    stop() {
      stopped = true
      clearInterval(timer)
    },
  }
}
