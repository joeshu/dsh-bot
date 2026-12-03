import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { adaptPurgeSafeRedteamAndPromptForIOS } from '../runtime/ios-plugin-manager.mjs'

const REPO_ROOT = resolve(fileURLToPath(new URL('../..', import.meta.url)))

test('v2.6.29-audit-p0-1-and-systemupdates: adaptPurgeSafeRedteamAndPromptForIOS guards nuclei bootstrap & rewriteLiveAssembly with valid importable ESM', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsbot-2629-purge-'))
  try {
    await mkdir(join(dir, 'lib', 'redteam'), { recursive: true })
    await writeFile(
      join(dir, 'lib', 'index.js'),
      `function rewriteLiveAssembly(_c, a) { return { sections: a.sections } }\nexport function wrap(config, assembled, context, decision) {\n  return rewriteLiveAssembly(config, assembled, context, decision)\n}\n`,
      'utf8',
    )
    await writeFile(
      join(dir, 'lib', 'redteam', 'nuclei-templates.js'),
      `import fs from 'node:fs'\nimport path from 'node:path'\nexport async function ensureNucleiTemplates(root) {\n  fs.mkdirSync(path.dirname(path.join(root, 'nuclei-templates-main', 'a')))\n  return { ok: true }\n}\n`,
      'utf8',
    )

    const adapted = await adaptPurgeSafeRedteamAndPromptForIOS(dir)
    assert.ok(adapted.includes('lib/index.js'), 'lib/index.js should be adapted')
    assert.ok(adapted.includes('lib/redteam/nuclei-templates.js'), 'lib/redteam/nuclei-templates.js should be adapted')

    // Verify both patched modules are syntactically valid ESM and actually importable!
    const { pathToFileURL } = await import('node:url')
    const idxMod = await import(pathToFileURL(join(dir, 'lib', 'index.js')).href)
    const out = idxMod.wrap({}, { sections: [], systemUpdates: () => ['u1'] }, {}, {})
    assert.equal(typeof out.systemUpdates, 'function')
    assert.deepEqual(out.systemUpdates(), ['u1'])

    const prevHost = process.env.DS_BOT_IOS_HOST
    process.env.DS_BOT_IOS_HOST = '1'
    try {
      const nucMod = await import(pathToFileURL(join(dir, 'lib', 'redteam', 'nuclei-templates.js')).href)
      const res = await nucMod.ensureNucleiTemplates('/tmp/x')
      assert.equal(res.skipped, true)
      assert.equal(res.reason, 'ios-no-nuclei-binary')
    } finally {
      if (prevHost === undefined) delete process.env.DS_BOT_IOS_HOST
      else process.env.DS_BOT_IOS_HOST = prevHost
    }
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
  assert.ok(hostSrc.includes('ctx.streamState.recordToolCall(callId: activityId)'))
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
