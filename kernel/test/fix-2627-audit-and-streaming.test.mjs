import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { EventEmitter } from 'node:events'
import { wireV4LLMHooks } from '../runtime/v4-llm-hooks.mjs'

const __dirname = dirname(fileURLToPath(import.meta.url))
const repoRoot = join(__dirname, '..', '..')
const read = (rel) => readFileSync(join(repoRoot, rel), 'utf8')

test('v2.6.27-F2: wireV4LLMHooks records usage for 2-arg Cordis session/event (session, event) with nested message.usage', () => {
  const bus = new EventEmitter()
  const ctx = {
    on(event, fn) {
      bus.on(event, fn)
      return () => bus.off(event, fn)
    },
    logger: { warn() {} },
  }
  const recorded = []
  const costTracker = {
    recordCall(entry) {
      recorded.push(entry)
      return { budgetStatus: { status: 'ok' } }
    },
  }
  const providerRouter = {
    resolveRoute(sessionId) {
      return { providerId: 'relay-1', model: 'glm-5.2', sessionId }
    },
  }

  const handle = wireV4LLMHooks({ ctx, costTracker, providerRouter })
  // Real Cordis/DSH emits ('session/event', session, event) with usage inside event.data.message.usage
  bus.emit('session/event', { id: 'ios:main' }, {
    type: 'assistant/message',
    time: 1700000000000,
    data: {
      message: {
        model: 'glm-5.2',
        usage: {
          input_tokens: 1200,
          cache_read_input_tokens: 300,
          output_tokens: 450,
        },
      },
    },
  })
  handle.dispose()

  assert.equal(recorded.length, 1, 'Must record usage from 2-arg Cordis session/event')
  assert.equal(recorded[0].sessionId, 'ios:main')
  assert.equal(recorded[0].providerId, 'relay-1')
  assert.equal(recorded[0].model, 'glm-5.2')
  assert.equal(recorded[0].inputTokens, 1200)
  assert.equal(recorded[0].cacheReadTokens, 300)
  assert.equal(recorded[0].outputTokens, 450)
})

test('v2.6.27-Audit: memory_list empty query, python_pkg error formatting, node_exec openSQLite doc, and M10 HTTP 402/bound route', () => {
  const nativeTools = read('kernel/runtime/ios-host-package/native-tools.mjs')
  assert.ok(nativeTools.includes('delete sanitized.query'), 'memory_list must strip blank query strings')

  const pyPkg = read('kernel/runtime/ios-host-package/ios-python-pkg-tool.mjs')
  assert.ok(pyPkg.includes("python_pkg install '${pkgName}' 失败"), 'python_pkg must normalize errors instead of [object Object]')

  const nodeTool = read('kernel/runtime/ios-host-package/ios-node-tool.mjs')
  assert.ok(nodeTool.includes('db.prepare(sql).run()/get()/all()'), 'node_exec description must document DatabaseSync prepare API')

  const selfCheck = read('ios/Sources/Runtime/AppSelfCheckEngine.swift')
  assert.ok(selfCheck.includes('host.sessionBoundRoutes[mainBot.id]'), 'M10 must prioritize active sessionBoundRoutes')
  assert.ok(selfCheck.includes('case 402:') && selfCheck.includes('账户余额不足'), 'M10 must accurately report HTTP 402 insufficient balance')
})

test('v2.6.27-Streaming: immediate leading-edge flush, tool_draft streaming, step paragraph breaks, progressive Markdown, live thinking tail, and tool action+result summaries', () => {
  const entry = read('kernel/runtime/dsh-ios-entry.mjs')
  assert.ok(entry.includes('lastDeltaFlushedAt'), 'dsh-ios-entry.mjs must use leading-edge delta throttling')
  assert.ok(entry.includes('needsParagraphBreak'), 'dsh-ios-entry.mjs must insert paragraph breaks across tool/call boundaries')
  assert.ok(entry.includes("rpc.notify('chat.tool_draft'"), 'dsh-ios-entry.mjs must emit chat.tool_draft during tool argument streaming')
  assert.ok(entry.includes('extractPartialToolPreview'), 'dsh-ios-entry.mjs must extract partial tool previews while model writes args')

  const models = read('ios/Sources/Runtime/AgentModels.swift')
  assert.ok(models.includes('public var actionSummary: String?'), 'DSHToolActivity must expose actionSummary')
  assert.ok(models.includes('public static func extractActionSummary('), 'DSHToolActivity must expose extractActionSummary')
  assert.ok(models.includes('public var categoryIcon: String'), 'DSHToolActivity must expose categoryIcon')
  assert.ok(models.includes('public var resultSummary: String?'), 'DSHToolActivity must expose resultSummary')
  assert.ok(models.includes('case preparingTool(String, Int)'), 'StreamTurnPhase must include preparingTool')
  assert.ok(models.includes('@Published public var liveToolSummary: String?'), 'StreamingTurnState must track liveToolSummary')
  assert.ok(models.includes('private static func isHeadingOrRule('), 'StreamingTurnState must seal headings/rules progressively')

  const host = read('ios/Sources/Runtime/LocalAgentHost.swift')
  assert.ok(host.includes('16_000_000'), 'LocalAgentHost must coalesce streaming at ~60 FPS (16ms)')
  assert.ok(host.includes('case "chat.tool_draft":'), 'LocalAgentHost must handle chat.tool_draft notifications')
  assert.ok(host.includes('DSHToolActivity.extractActionSummary('), 'LocalAgentHost must populate liveToolSummary on tool start')

  const cards = read('ios/Sources/UI/ChatCardsAndSheets.swift')
  assert.ok(cards.includes('private var recentActionSteps: [DSHToolActivity]'), 'DSHToolBurstCard must display recentActionSteps')
  assert.ok(cards.includes('runningElapsedSec'), 'DSHToolBurstCard must tick live elapsed seconds for running tools')
  assert.ok(cards.includes('step.resultSummary'), 'DSHToolBurstCard must display concise resultSummary per step')
  assert.ok(cards.includes('private var liveReasoningTailPreview: String'), 'StreamingTurnRow must show live thinking tail when collapsed')
  assert.ok(cards.includes('private func inlineMarkdownText(_ raw: String) -> Text'), 'StreamingTurnRow must render inline Markdown for liveTail')
  assert.ok(cards.includes('liveStream.liveToolSummary'), 'StreamingTurnRow must display liveToolSummary')

  const chat = read('ios/Sources/UI/ChatView.swift')
  assert.ok(chat.includes('>= 0.06'), 'ChatView scrollToBottomIfFollowing must use 60ms smooth cadence')
})

test('v2.6.27-FilePreview: CodeEditorPreviewSheet & FilePreviewSupport provide IDE syntax highlighting, wrap/search/font/JSON controls, and full DSMarkdownText rendering', () => {
  const support = read('ios/Sources/UI/FilePreviewSupport.swift')
  assert.ok(support.includes('public struct DSCodeLanguage'), 'Must define DSCodeLanguage')
  assert.ok(support.includes('public enum DSCodeSyntaxHighlighter'), 'Must define DSCodeSyntaxHighlighter')
  assert.ok(support.includes('DSCodeSyntaxHighlighter.highlightLine('), 'DSBotNumberedTextPreviewView must apply multi-token syntax highlighting')
  assert.ok(support.includes('DSMarkdownText(markdown)'), 'DSBotMarkdownPreviewView must render via full DSMarkdownText')

  const sheet = read('ios/Sources/UI/CodeEditorPreviewSheet.swift')
  assert.ok(sheet.includes('private var textControlsBar: some View'), 'CodeEditorPreviewSheet must provide metadata & quick-controls bar')
  assert.ok(sheet.includes('private func formatJSONIfPossible()'), 'CodeEditorPreviewSheet must support 1-tap JSON pretty-printing')
  assert.ok(sheet.includes('searchMatchCount'), 'CodeEditorPreviewSheet must support in-file search with match count')
  assert.ok(sheet.includes('wrapLines: wrapLines'), 'CodeEditorPreviewSheet must wire soft-wrap toggle')
})

test('v2.6.28-EnvAuditAndStreamPolish: APKINDEX D:/p: dependency resolver, node_exec top-level import rewrite, clean XML resultSummary, approval prefix strip, and chat_bottom auto-follow fix', () => {
  const apk = read('ios/Sources/Runtime/ApkOverlayManager.swift')
  assert.ok(apk.includes('rawLine.hasPrefix("D:")') && apk.includes('rawLine.hasPrefix("p:")'), 'HostAlpineAPKInstaller must parse D: and p: from APKINDEX')
  assert.ok(apk.includes('libncursesw'), 'sqlite fallback deps must include libncursesw')

  const worker = read('kernel/runtime/ios-host-package/node-sandbox-worker.mjs')
  assert.ok(worker.includes('function rewriteTopLevelImports('), 'node-sandbox-worker.mjs must rewrite top-level ESM imports')

  const pyTool = read('kernel/runtime/ios-host-package/ios-python-tool.mjs')
  assert.ok(pyTool.includes('returns a `dict`'), 'python_exec description must document dt.http_request dict return')

  const models = read('ios/Sources/Runtime/AgentModels.swift')
  assert.ok(models.includes('trimmed.hasPrefix("<path>")') && models.includes('cleanSandboxPath'), 'resultSummary must strip XML <path> and iOS sandbox paths')

  const host = read('ios/Sources/Runtime/LocalAgentHost.swift')
  assert.ok(host.includes('var firstStreamTokenAt: Date?'), 'ActiveTurnContext must track firstStreamTokenAt')
  assert.ok(host.includes('compactApproval.hasPrefix("在隔离的")'), 'Approval liveToolSummary must strip verbose boilerplate prefix')
  assert.ok(host.indexOf('await settleApproval(approval, approved: true)') < host.indexOf('pendingApprovals.append(approval)', host.indexOf('private func handleNativeApprovalNotification')), 'Auto-approval must resolve silently without flashing pendingApprovals')
  assert.ok(host.includes('public func resolveWorkspaceDocumentURL(from url: URL)'), 'LocalAgentHost must resolve chat document links')

  const chat = read('ios/Sources/UI/ChatView.swift')
  assert.ok(!chat.includes('.onDisappear { followsLiveOutput = false }'), 'chat_bottom must not flip followsLiveOutput=false on stream growth')
  assert.ok(chat.includes('OpenURLAction') && chat.includes('resolveWorkspaceDocumentURL(from: url)'), 'ChatView must intercept document links via OpenURLAction')
})


