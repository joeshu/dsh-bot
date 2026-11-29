import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { TerminalHistoryStore, extractWorkspaceFileRefs } from '../runtime/terminal-history-store.mjs'
import { KnowledgeRagStore, chunkDocument } from '../runtime/knowledge-rag-store.mjs'
import { AutomationSchedulerStore } from '../runtime/automation-scheduler-store.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '..', '..')
const read = (rel) => readFileSync(path.join(REPO_ROOT, rel), 'utf8')

test('Batch2-F1: TerminalHistoryStore persists multi-tab sessions, history search, favorites, and workspace file links', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-term-'))
  const dbPath = path.join(dir, 'term.sqlite')
  try {
    const t1 = new TerminalHistoryStore(dbPath)
    const tab1 = t1.createTab({ title: 'iSH #1', cwd: '/workspace/src' })
    const tab2 = t1.createTab({ title: 'iSH #2', cwd: '/workspace/docs' })
    assert.equal(t1.listTabs().length, 2)

    const cmd = t1.recordCommand({ tabId: tab1.id, command: 'rg "Liquid Glass" /workspace/ios/Sources/UI/DesignSystem.swift', cwd: '/workspace' })
    t1.toggleFavorite(cmd.id, true)
    assert.equal(t1.searchHistory({ favoritesOnly: true }).length, 1)
    assert.equal(t1.searchHistory({ query: 'Liquid Glass' }).length, 1)

    const refs = extractWorkspaceFileRefs('Wrote report to /workspace/reports/audit.md and scripts/verify.py')
    assert.ok(refs.some((r) => r.relativePath === 'reports/audit.md'))
    assert.ok(refs.some((r) => r.relativePath === 'scripts/verify.py'))

    t1.closeTab(tab2.id)
    t1.close()

    const t2 = new TerminalHistoryStore(dbPath)
    assert.equal(t2.listTabs().length, 1)
    assert.equal(t2.searchHistory({ favoritesOnly: true }).length, 1)
    t2.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch2-F2: KnowledgeRagStore persists long-term memory timeline (created/updated/forgotten) and local RAG chunks', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-kb-'))
  const dbPath = path.join(dir, 'kb.sqlite')
  try {
    const kb1 = new KnowledgeRagStore(dbPath)
    const mem = kb1.addMemory({
      botId: 'main',
      sessionId: 'sess-arch-1',
      title: '发布偏好',
      content: '交付物需要干净全量源码 ZIP，排除 .git 与 __pycache__',
      sourceLabel: '架构讨论会话',
    })
    kb1.updateMemory({ id: mem.id, content: '交付物需要干净全量源码 ZIP，且包含真实回归测试数量' })
    kb1.forgetMemory(mem.id, '过时测试')

    const timeline = kb1.getTimeline({ botId: 'main' })
    assert.equal(timeline.length, 3)
    assert.deepEqual(timeline.map((e) => e.eventType).sort(), ['created', 'forgotten', 'updated'])

    const doc = kb1.ingestDocument({
      title: 'iOS26-Liquid-Glass-Guide.md',
      kind: 'markdown',
      content: 'Liquid Glass belongs strictly to the floating navigation and control layer. Content layers like chat bubbles and terminal logs remain opaque high-contrast surfaces.',
    })
    assert.ok(doc.chunkCount >= 1)
    assert.ok(chunkDocument('a '.repeat(400), { chunkSize: 200, overlap: 40 }).length >= 4)

    const hits = kb1.queryKnowledge({ query: 'Liquid Glass navigation control layer', topK: 3 })
    assert.equal(hits.length, 1)
    assert.equal(hits[0].title, 'iOS26-Liquid-Glass-Guide.md')
    kb1.close()

    const kb2 = new KnowledgeRagStore(dbPath)
    assert.equal(kb2.listDocuments().length, 1)
    assert.equal(kb2.getTimeline({ botId: 'main' }).length, 3)
    kb2.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch2-F3: AutomationSchedulerStore persists tasks, today/week agenda, executions, and unread failure alerts', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'dsbot-auto-'))
  const dbPath = path.join(dir, 'auto.sqlite')
  try {
    const now = Date.UTC(2026, 10, 29, 8, 0, 0)
    const s1 = new AutomationSchedulerStore(dbPath)
    const tToday = s1.createTask({
      botId: 'main',
      title: '每日晨报',
      prompt: '汇总昨日仓库提交与待办',
      repeatRule: 'daily',
      nextRunAt: now + 2 * 3600_000,
    })
    s1.createTask({
      botId: 'main',
      title: '每周巡检',
      prompt: '检查依赖安全更新',
      repeatRule: 'weekly',
      nextRunAt: now + 4 * 24 * 3600_000,
    })

    assert.equal(s1.getAgenda({ scope: 'today', now, botId: 'main' }).length, 1)
    assert.equal(s1.getAgenda({ scope: 'week', now, botId: 'main' }).length, 2)

    const failExec = s1.recordExecution({
      taskId: tToday.id,
      status: 'failed',
      errorMessage: 'API timeout',
      executedAt: now + 3600_000,
    })
    assert.equal(s1.listUnreadFailures().length, 1)
    s1.acknowledgeFailure(failExec.id)
    assert.equal(s1.listUnreadFailures().length, 0)
    s1.close()

    const s2 = new AutomationSchedulerStore(dbPath)
    assert.equal(s2.listTasks({ botId: 'main' }).length, 2)
    assert.equal(s2.listExecutions(tToday.id).length, 1)
    s2.close()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('Batch2-Audit: All 4 new SwiftUI files are wired (0 orphans), brace-balanced, and free of TODOs', () => {
  const newSwift = [
    'ios/Sources/UI/TerminalWorkspaceView.swift',
    'ios/Sources/UI/KnowledgeBaseView.swift',
    'ios/Sources/UI/CodeEditorPreviewSheet.swift',
    'ios/Sources/UI/AutomationAgendaSection.swift',
  ]
  for (const rel of newSwift) {
    const src = read(rel)
    assert.ok(!/\bTODO\b|\bFIXME\b/i.test(src), `TODO/FIXME in ${rel}`)
    assert.equal((src.match(/\{/g) ?? []).length, (src.match(/\}/g) ?? []).length, `Unbalanced braces in ${rel}`)
  }

  assert.ok(read('ios/Sources/UI/StandaloneViews.swift').includes('TerminalWorkspaceView(host: host)'))
  assert.ok(read('ios/Sources/UI/MemoryVaultView.swift').includes('KnowledgeBaseAndTimelineSection('))
  assert.ok(read('ios/Sources/UI/ScheduleManagerView.swift').includes('AutomationAgendaSection('))
  const wf = read('ios/Sources/UI/WorkspaceFilesAndSkillsView.swift')
  assert.ok(wf.includes('CodeEditorPreviewSheet('))
  assert.ok(wf.includes('fileTypeFilter'))
  assert.ok(wf.includes('SessionOrganizerView(host: host)'))
})
