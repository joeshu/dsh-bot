import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { wireV4LLMHooks, startAutomationSchedulerLoop } from '../runtime/v4-llm-hooks.mjs'
import { CostTracker } from '../runtime/cost-tracker.mjs'
import { ProviderRouter } from '../runtime/provider-router.mjs'
import { KnowledgeRagStore } from '../runtime/knowledge-rag-store.mjs'
import { AutomationSchedulerStore } from '../runtime/automation-scheduler-store.mjs'
import { PrivacyAuditStore } from '../runtime/privacy-audit-store.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

function createMockCtx() {
  const listeners = new Map()
  return {
    logger: { warn: () => {}, info: () => {} },
    on(event, fn) {
      if (!listeners.has(event)) listeners.set(event, new Set())
      listeners.get(event).add(fn)
      return () => listeners.get(event)?.delete(fn)
    },
    emit(event, payload) {
      for (const fn of listeners.get(event) ?? []) {
        fn(payload)
      }
    },
  }
}

test('Unified-1: wireV4LLMHooks wires CostTracker, ProviderRouter, KnowledgeRAG, and PrivacyAudit end-to-end', () => {
  const ctx = createMockCtx()
  const runtime = {}
  const notifications = []
  const rpc = { notify: (method, params) => notifications.push({ method, params }) }

  const costTracker = new CostTracker(null)
  costTracker.setBudget({ dailyBudgetUsd: 0.0001, monthlyBudgetUsd: 10, blockOnExceed: false })

  const providerRouter = new ProviderRouter(null)
  providerRouter.upsertProvider({
    id: 'openai-custom',
    name: 'OpenAI Custom',
    protocol: 'openai',
    baseUrl: 'https://api.example-openai.test/v1',
    models: ['gpt-4o-mini'],
    keychainAccount: 'openai-custom',
  })
  providerRouter.bindSessionModel({ sessionId: 'sess-rag-1', providerId: 'openai-custom', model: 'gpt-4o-mini' })

  const knowledgeStore = new KnowledgeRagStore(null)
  knowledgeStore.ingestDocument({
    title: 'iSH Alpine Pinning Guide',
    kind: 'markdown',
    content: 'Alpine v3.23 packages like jq 1.8.2-r0 and ripgrep 15.1.0-r0 are verified with SHA-256 and RSA signatures.',
  })

  const privacyStore = new PrivacyAuditStore(null)

  const handle = wireV4LLMHooks({
    ctx,
    runtime,
    rpc,
    costTracker,
    providerRouter,
    knowledgeStore,
    privacyStore,
  })
  assert.equal(handle.wired, true)
  assert.ok(handle.hooks.includes('llm/request'))
  assert.ok(handle.hooks.includes('llm/response'))
  assert.ok(handle.hooks.includes('system-prompt/assemble'))

  // 1) Outbound llm/request triggers ProviderRouter + KnowledgeRAG + PrivacyAudit (redacted)
  const reqPayload = {
    sessionId: 'sess-rag-1',
    systemPrompt: 'You are dsh-bot.',
    prompt: 'Check Alpine v3.23 ripgrep SHA-256 with key sk-1234567890abcdefghijklmnop',
  }
  const initialProviderBaseURL = runtime.providerBaseURL
  const initialEnvEndpoint = process.env.DS_BOT_PROVIDER_BASE_URL
  ctx.emit('llm/request', reqPayload)
  assert.equal(process.env.DS_BOT_PROVIDER_BASE_URL, initialEnvEndpoint)

  // ProviderRouter labels the request without changing the endpoint of another turn.
  assert.equal(reqPayload.route.providerId, 'openai-custom')
  assert.equal(reqPayload.model, 'gpt-4o-mini')
  assert.equal(reqPayload.providerBaseURL, 'https://api.example-openai.test/v1')
  assert.equal(runtime.providerBaseURL, initialProviderBaseURL)

  // KnowledgeRAG injected citations
  assert.ok(Array.isArray(reqPayload.ragCitations) && reqPayload.ragCitations.length >= 1)
  assert.ok(reqPayload.systemPrompt.includes('<knowledge_citations>'))
  assert.ok(reqPayload.systemPrompt.includes('iSH Alpine Pinning Guide'))

  // PrivacyAudit recorded redacted preview without plaintext secret
  const previews = privacyStore.listOutboundPreviews(5)
  assert.equal(previews.length, 1)
  assert.equal(previews[0].sessionId, 'sess-rag-1')
  assert.equal(previews[0].providerId, 'openai-custom')
  assert.ok(!previews[0].redactedSummary.includes('sk-1234567890abcdefghijklmnop'), 'API key must be redacted')

  // 2) Inbound llm/response triggers CostTracker.recordCall and budget alert
  ctx.emit('llm/response', {
    sessionId: 'sess-rag-1',
    model: 'deepseek-chat',
    usage: { inputTokens: 1200, cacheReadTokens: 200, outputTokens: 400 },
  })
  const summary = costTracker.querySummary({ dimension: 'session' })
  assert.equal(summary.totals.calls, 1)
  assert.equal(summary.totals.inputTokens, 1200)
  assert.equal(summary.totals.outputTokens, 400)
  assert.ok(notifications.some((n) => n.method === 'usage.budget.alert'))

  handle.dispose()
})

test('Unified-2: startAutomationSchedulerLoop triggers due tasks and records execution cleanly', async () => {
  const automationStore = new AutomationSchedulerStore(null)
  const now = Date.now()
  const task = automationStore.createTask({
    title: 'Daily Memory Digest',
    prompt: 'Summarize today',
    scheduleType: 'interval',
    intervalMinutes: 60,
    nextRunAt: now - 1000,
    enabled: true,
  })

  const triggered = []
  const loop = startAutomationSchedulerLoop({
    automationStore,
    onTrigger: async (t) => {
      triggered.push(t.id)
      return `Ran ${t.title}`
    },
    intervalMs: 60_000,
  })
  assert.equal(loop.active, true)

  const ran = await loop.tick(now)
  assert.equal(ran.length, 1)
  assert.equal(ran[0].taskId, task.id)
  assert.equal(ran[0].status, 'success')
  assert.deepEqual(triggered, [task.id])

  const history = automationStore.listExecutions(task.id)
  assert.equal(history.length, 1)
  assert.equal(history[0].outputSummary, 'Ran Daily Memory Digest')

  loop.stop()
})

test('Unified-3: dsh-ios-entry.mjs wires wireV4LLMHooks in wireV4Services and startAutomationSchedulerLoop in Stage B', () => {
  const entry = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  assert.ok(entry.includes("from './v4-llm-hooks.mjs'"), 'entry must import v4-llm-hooks.mjs')
  assert.ok(entry.includes('wireV4LLMHooks({'), 'wireV4Services must call wireV4LLMHooks')
  assert.ok(entry.includes('costTracker: batch1CostTracker'), 'wireV4LLMHooks must receive batch1CostTracker')
  assert.ok(entry.includes('providerRouter: batch1ProviderRouter'), 'wireV4LLMHooks must receive batch1ProviderRouter')
  assert.ok(entry.includes('knowledgeStore: batch2Knowledge'), 'wireV4LLMHooks must receive batch2Knowledge')
  assert.ok(entry.includes('privacyStore: batch3Privacy'), 'wireV4LLMHooks must receive batch3Privacy')
  assert.ok(entry.includes('startAutomationSchedulerLoop({'), 'runPostReadyMaintenance must start automation scheduler loop')
  assert.ok(entry.includes('automationStore: batch2Automation'), 'automation loop must receive batch2Automation')
  assert.ok(entry.includes('runtime.stopAutomationScheduler?.()'), 'shutdown must stop automation scheduler cleanly')

  // Verify v4-llm-hooks.mjs is registered in packaging & IPA verifier allowlists
  const prep = readFileSync(path.join(REPO_ROOT, 'scripts/prepare-dsh-runtime.py'), 'utf8')
  const verify = readFileSync(path.join(REPO_ROOT, 'scripts/verify-unsigned-ipa.py'), 'utf8')
  assert.ok(prep.includes('"v4-llm-hooks.mjs"'), 'prepare-dsh-runtime.py must stage v4-llm-hooks.mjs')
  assert.ok(verify.includes("'v4-llm-hooks.mjs'"), 'verify-unsigned-ipa.py must verify v4-llm-hooks.mjs')
})
