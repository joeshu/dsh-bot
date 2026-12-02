import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { adaptPurgeSafeRedteamAndPromptForIOS } from '../runtime/ios-plugin-manager.mjs'

const REPO_ROOT = resolve(fileURLToPath(new URL('../..', import.meta.url)))

test('v2.6.29-audit-p0-1-and-systemupdates: adaptPurgeSafeRedteamAndPromptForIOS guards nuclei bootstrap & rewriteLiveAssembly', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsbot-2629-purge-'))
  try {
    await mkdir(join(dir, 'lib', 'redteam'), { recursive: true })
    await writeFile(
      join(dir, 'lib', 'index.js'),
      `export function wrap(config, assembled, context, decision) {\n  return rewriteLiveAssembly(config, assembled, context, decision)\n}\n`,
      'utf8',
    )
    await writeFile(
      join(dir, 'lib', 'redteam', 'nuclei-templates.js'),
      `import { mkdirSync } from 'node:fs'\nexport async function ensureNucleiTemplates(root) {\n  mkdirSync(root + '/nuclei-templates-main')\n  return { ok: true }\n}\n`,
      'utf8',
    )

    const adapted = await adaptPurgeSafeRedteamAndPromptForIOS(dir)
    assert.ok(adapted.includes('lib/index.js'), 'lib/index.js should be adapted')
    assert.ok(adapted.includes('lib/redteam/nuclei-templates.js'), 'lib/redteam/nuclei-templates.js should be adapted')

    const indexSrc = await readFile(join(dir, 'lib', 'index.js'), 'utf8')
    assert.ok(indexSrc.includes('ds-bot-ios-assembly-systemupdates-v2'))
    assert.ok(indexSrc.includes('assembled.systemUpdates.bind(assembled)'))

    const nucleiSrc = await readFile(join(dir, 'lib', 'redteam', 'nuclei-templates.js'), 'utf8')
    assert.ok(nucleiSrc.includes('ds-bot-ios-nuclei-bootstrap-guard-v1'))
    assert.ok(nucleiSrc.includes('ios-no-nuclei-binary'))
    assert.ok(nucleiSrc.includes('{ recursive: true }'))
  } finally {
    await rm(dir, { recursive: true, force: true })
  }
})

test('v2.6.29-kernel-guards: unbreakable systemUpdates setter, stale running-agent recovery, WAL autocheckpoint, and disk skills scan', async () => {
  const entrySrc = await readFile(join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  assert.ok(entrySrc.includes('installSystemUpdatesGuard'), 'dsh-ios-entry.mjs must install Object.defineProperty systemUpdates guard')
  assert.ok(entrySrc.includes("Object.defineProperty(sp, 'assemble'"), 'systemUpdates guard must intercept later plugin monkey-patches')
  assert.ok(entrySrc.includes('existingAgent.cancel?.({ kind: \'user\' })'), 'chat.send must recover stale native-owned running agents before failing')

  const sqliteSrc = await readFile(join(REPO_ROOT, 'kernel/runtime/sqlite-session-persistence.mjs'), 'utf8')
  assert.ok(sqliteSrc.includes('PRAGMA wal_autocheckpoint = 200'), 'SQLite persistence must bound WAL growth')
  assert.ok(sqliteSrc.includes('PRAGMA journal_size_limit = 2097152'), 'SQLite persistence must cap journal size')

  const nativeToolsSrc = await readFile(join(REPO_ROOT, 'kernel/runtime/ios-host-package/native-tools.mjs'), 'utf8')
  assert.ok(nativeToolsSrc.includes("join(workspace, 'files', 'skills')"), 'ios_runtime_inspect must scan files/skills')
  assert.ok(nativeToolsSrc.includes("join(workspace, 'redteam', 'skills')"), 'ios_runtime_inspect must scan redteam/skills')
})

test('v2.6.29-swift-chronological-streaming-and-ui: interleaved StreamingSegment timeline, directory filter, and no pyodide-data-pack', async () => {
  const modelsSrc = await readFile(join(REPO_ROOT, 'ios/Sources/Runtime/AgentModels.swift'), 'utf8')
  assert.ok(modelsSrc.includes('public enum StreamingSegmentKind: Equatable'))
  assert.ok(modelsSrc.includes('case thinking(text: String, isComplete: Bool, durationSeconds: Int?)'))
  assert.ok(modelsSrc.includes('public struct StreamingSegment: Identifiable, Equatable'))
  assert.ok(modelsSrc.includes('public func appendReasoning(_ delta: String)'))
  assert.ok(modelsSrc.includes('public func recordToolCall(callId: String)'))
  assert.ok(modelsSrc.includes('public func sealLastSegmentIfNeeded()'))

  const hostSrc = await readFile(join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  assert.ok(hostSrc.includes('self.streamState.begin(sessionId: sessionId, turnId: turnId, steerNote: steerNote)'))
  assert.ok(hostSrc.includes('ctx.streamState.appendReasoning(ctx.pendingReasoningBuffer)'))
  assert.ok(hostSrc.includes('ctx.streamState.recordToolCall(callId: callId)'))
  assert.ok(hostSrc.includes('ctx.streamState.sealLastSegmentIfNeeded()'))

  const cardsSrc = await readFile(join(REPO_ROOT, 'ios/Sources/UI/ChatCardsAndSheets.swift'), 'utf8')
  assert.ok(cardsSrc.includes('private struct StreamingThinkingSegmentCard: View'))
  assert.ok(cardsSrc.includes('private struct StreamingTextSegmentCard: View'))
  assert.ok(cardsSrc.includes('ForEach(liveStream.segments)'))
  assert.ok(cardsSrc.includes('case .toolGroup(let callIds):'))
  assert.ok(cardsSrc.includes('复制本段内容'))
  assert.ok(cardsSrc.includes('已思考 \\(dur)s'))

  const chatViewSrc = await readFile(join(REPO_ROOT, 'ios/Sources/UI/ChatView.swift'), 'utf8')
  assert.ok(chatViewSrc.includes('private var activeStreamingTurnId: String?'))
  assert.ok(chatViewSrc.includes('activeTurnActivities: activeTools'))
  assert.ok(chatViewSrc.includes('activity.callSequence ?? activity.sequence'))

  const trajSrc = await readFile(join(REPO_ROOT, 'ios/Sources/UI/ChatSessionTrajectoryAndPlugins.swift'), 'utf8')
  assert.ok(trajSrc.includes('!isDir.boolValue'), 'MessageWorkspaceFileCards must filter out directories')

  const recSrc = await readFile(join(REPO_ROOT, 'ios/Sources/Runtime/CapabilityRecommender.swift'), 'utf8')
  assert.ok(!recSrc.includes('pyodide-data-pack'), 'obsolete pyodide-data-pack must be removed')
})

test('v2.6.29-unified-provider-settings: single merged Settings entry, single source of truth sync, and enhanced in-session ModelPickerSheet', async () => {
  const settingsSrc = await readFile(join(REPO_ROOT, 'ios/Sources/UI/AgentSettingsView.swift'), 'utf8')
  assert.ok(settingsSrc.includes('title: "模型服务、厂商与凭据"'), 'Settings must present unified provider & credentials menu')
  // Duplicate ModelServiceSettingsView NavigationLink must be removed from Settings root
  assert.ok(!settingsSrc.includes('ModelServiceSettingsView(host: host)'), 'Duplicate ModelServiceSettingsView entry must be removed from Settings root')

  const hostSrc = await readFile(join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  assert.ok(hostSrc.includes('ProviderProfileStore.shared.upsert(profile)'), 'upsertLLMProvider must sync ProviderProfileStore')
  assert.ok(hostSrc.includes('Self.saveCachedModels(cleanModels, for: trimmedBase)'), 'upsertLLMProvider must sync endpoint model cache')
  assert.ok(hostSrc.includes('let legacyProfiles = ProviderProfileStore.shared.profiles'), 'listLLMProviders must auto-reconcile legacy profiles')

  const provSrc = await readFile(join(REPO_ROOT, 'ios/Sources/UI/ProviderSettingsView.swift'), 'utf8')
  assert.ok(provSrc.includes('当前默认模型服务（一次配置 · 全会话通用）'), 'ProviderSettingsView must show unified default service header')
  assert.ok(provSrc.includes('常用模型（一键切换）'), 'ModelPickerSheet must show pinned favorite models section')
  assert.ok(provSrc.includes('设为所有会话全局默认'), 'ModelPickerSheet must allow setting global default model')
  assert.ok(provSrc.includes('Button("去配密钥")'), 'ModelPickerSheet must offer inline key setup for unconfigured providers')
})
