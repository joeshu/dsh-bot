import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { SessionOrganizerStore } from '../runtime/session-organizer-store.mjs'
import { CostTracker, calculateCostUsd } from '../runtime/cost-tracker.mjs'
import { ProviderRouter } from '../runtime/provider-router.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '..', '..')
const read = (rel) => readFileSync(path.join(REPO_ROOT, rel), 'utf8')

test('Batch1-F1: SessionOrganizerStore persists folders, tags, FTS highlights, edit versions, branches, and Markdown/PDF export to disk SQLite', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-org-'))
  const dbPath = path.join(dir, 'batch1.sqlite')
  try {
    const store1 = new SessionOrganizerStore(dbPath)
    const folder = store1.createFolder({ name: '架构研究' })
    store1.upsertSessionMeta({ sessionId: 's-root', title: 'DSH 三引擎设计', folderId: folder.id, tags: ['ios', 'v4'] })
    const m1 = store1.indexMessage({
      id: 'm1',
      sessionId: 's-root',
      seq: 1,
      role: 'user',
      content: '请分析 Liquid Glass 双层景深规范',
    })
    store1.indexMessage({
      id: 'm2',
      sessionId: 's-root',
      seq: 2,
      role: 'assistant',
      content: '控制层使用 glassEffect，内容层保持实底高对比。',
      toolCalls: [{ name: 'ripgrep', output: 'matched 3 files' }],
    })

    // Full-text search with highlight offsets
    const hits = store1.searchSessions({ query: 'Liquid Glass', folderId: folder.id, tag: 'v4' })
    assert.equal(hits.length, 1)
    assert.equal(hits[0].sessionId, 's-root')
    assert.ok(hits[0].highlightRanges.length >= 1)

    // Edit & regenerate version switching
    const v2 = store1.editMessageAndCreateVersion({
      sessionId: 's-root',
      messageId: m1.id,
      newContent: '请分析 Liquid Glass 同心圆角与无障碍',
    })
    assert.equal(v2.versionIndex, 1)
    const versions = store1.listMessageVersions('s-root', m1.id)
    assert.equal(versions.length, 2)
    assert.equal(versions[1].isActive, true)
    store1.switchMessageVersion({ sessionId: 's-root', versionGroupId: m1.id, versionIndex: 0 })
    assert.equal(store1.listMessageVersions('s-root', m1.id)[0].isActive, true)

    // Conversation branching & branch tree
    const forked = store1.forkSession({ sourceSessionId: 's-root', fromMessageId: 'm2', title: '分支探索 A' })
    assert.equal(forked.copiedMessages, 2)
    const tree = store1.getBranchTree('s-root')
    assert.equal(tree.sessionId, 's-root')
    assert.equal(tree.children.length, 1)
    assert.equal(tree.children[0].sessionId, forked.newSessionId)

    // Markdown & HTML-PDF export including tool calls
    const md = store1.exportSession('s-root', { format: 'markdown', includeToolCalls: true })
    assert.ok(md.content.includes('[Tool: ripgrep]'))
    const pdfHtml = store1.exportSession('s-root', { format: 'html-pdf', includeToolCalls: true })
    assert.ok(pdfHtml.content.includes('<!DOCTYPE html>') && pdfHtml.content.includes('ripgrep'))
    store1.close()

    // Reopen from disk to prove real SQLite persistence
    const store2 = new SessionOrganizerStore(dbPath)
    assert.equal(store2.listFolders().length, 1)
    assert.equal(store2.getBranchTree('s-root').children.length, 1)
    store2.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch1-F2: CostTracker records LLM ledger to SQLite, aggregates by day/month/session/model, and enforces budget warn/block', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-cost-'))
  const dbPath = path.join(dir, 'cost.sqlite')
  try {
    const tracker = new CostTracker(dbPath)
    tracker.setBudget({ dailyBudgetUsd: 0.05, monthlyBudgetUsd: 1.0, warnThresholdRatio: 0.8, blockOnExceed: true })

    const c1 = tracker.recordCall({
      sessionId: 'sess-1',
      providerId: 'openai',
      model: 'gpt-4o',
      inputTokens: 10_000,
      cacheReadTokens: 2_000,
      outputTokens: 2_000,
      timestamp: Date.UTC(2026, 10, 29, 10, 0, 0),
    })
    assert.ok(c1.costUsd > 0)
    assert.equal(c1.budgetStatus.status, 'warn') // ~0.0425 >= 0.05 * 0.8

    const c2 = tracker.recordCall({
      sessionId: 'sess-2',
      providerId: 'anthropic',
      model: 'claude-3-7-sonnet',
      inputTokens: 5_000,
      outputTokens: 2_000,
      timestamp: Date.UTC(2026, 10, 29, 11, 0, 0),
    })
    assert.equal(c2.budgetStatus.status, 'block')

    const byModel = tracker.querySummary({ dimension: 'model' })
    assert.equal(byModel.rows.length, 2)
    assert.equal(byModel.totals.calls, 2)
    assert.ok(calculateCostUsd({ model: 'deepseek-chat', inputTokens: 1_000_000, outputTokens: 0 }) > 0)
    tracker.close()

    // Reopen from disk to confirm persistence
    const tracker2 = new CostTracker(dbPath)
    assert.equal(tracker2.querySummary({ dimension: 'day' }).totals.calls, 2)
    tracker2.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch1-F3: ProviderRouter blocks plaintext API keys, persists providers to SQLite, and routes per-session providerBaseURL', () => {
  const router = new ProviderRouter(':memory:')
  assert.ok(router.listProviders().length >= 3)

  // Security invariant: reject plaintext API keys in SQLite
  assert.throws(
    () => router.upsertProvider({
      id: 'evil',
      name: 'Evil',
      baseUrl: 'https://example.com/v1',
      models: ['m1'],
      apiKey: 'sk-plaintext-should-fail',
    }),
    /Security violation/,
  )

  router.upsertProvider({
    id: 'groq',
    name: 'Groq',
    protocol: 'openai',
    baseUrl: 'https://api.groq.com/openai/v1',
    models: ['llama-3.3-70b'],
  })

  // Per-session model binding switches providerBaseURL independently per session
  router.bindSessionModel({ sessionId: 'sess-A', providerId: 'anthropic', model: 'claude-3-7-sonnet' })
  router.bindSessionModel({ sessionId: 'sess-B', providerId: 'groq', model: 'llama-3.3-70b' })

  const routeA = router.resolveRoute('sess-A')
  const routeB = router.resolveRoute('sess-B')
  const routeDefault = router.resolveRoute('sess-C')

  assert.equal(routeA.providerBaseURL, 'https://api.anthropic.com/v1')
  assert.equal(routeA.model, 'claude-3-7-sonnet')
  assert.equal(routeB.providerBaseURL, 'https://api.groq.com/openai/v1')
  assert.equal(routeDefault.providerId, 'deepseek')
  assert.ok(routeA.isBound)
  assert.ok(routeB.isBound)
  assert.equal(routeDefault.isBound, false)
  router.upsertProvider({ id: 'groq', name: 'Groq', protocol: 'openai',
    baseUrl: 'https://api.groq.com/openai/v1', models: ['new-model'] })
  const invalidated = router.resolveRoute('sess-B')
  assert.equal(invalidated.isBound, false)
  assert.equal(invalidated.providerId, routeDefault.providerId)
  assert.equal(invalidated.model, routeDefault.model)
  assert.equal(router.resolveRoute('sess-A').model, routeA.model)
  router.close()
})

test('Batch1-Audit: All 4 new SwiftUI views are wired (0 orphans), Keychain-only, and brace-balanced', () => {
  const newSwift = [
    'ios/Sources/UI/SessionOrganizerView.swift',
    'ios/Sources/UI/BranchView.swift',
    'ios/Sources/UI/UsageDashboardView.swift',
    'ios/Sources/UI/ProviderSettingsView.swift',
  ]
  for (const rel of newSwift) {
    const src = read(rel)
    assert.ok(!/\bTODO\b|\bFIXME\b/i.test(src), `TODO/FIXME in ${rel}`)
    assert.equal((src.match(/\{/g) ?? []).length, (src.match(/\}/g) ?? []).length, `Unbalanced braces in ${rel}`)
  }

  // ProviderSettingsView must store secrets via KeychainBridge and never UserDefaults
  const provUI = read('ios/Sources/UI/ProviderSettingsView.swift')
  assert.ok(provUI.includes('keychain.setSecret('))
  assert.ok(provUI.includes('SecretRedactor.redactCommonTokens'))
  assert.ok(!provUI.includes('UserDefaults'))

  // Wiring check across host views
  const settings = read('ios/Sources/UI/AgentSettingsView.swift')
  const chat = read('ios/Sources/UI/ChatView.swift')
  const search = read('ios/Sources/UI/SessionSearchView.swift')
  assert.ok(settings.includes('ProviderSettingsView(host: host)'))
  assert.ok(settings.includes('UsageDashboardView(host: host)'))
  assert.ok(settings.includes('SessionOrganizerView(host: host)'))
  assert.ok(chat.includes('BranchView(host: host'))
  assert.ok(chat.includes('ModelPickerSheet(host: host'))
  assert.ok(search.includes('highlightedSnippet'))
})
