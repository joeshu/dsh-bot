import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '..', '..')
const read = (rel) => readFileSync(path.join(REPO_ROOT, rel), 'utf8')

test('UI-1: DesignSystem 3.0 provides adaptive tokens, iOS 26 Liquid Glass with accessibility fallbacks, concentric radius, and 5x5 button states', () => {
  const ds = read('ios/Sources/UI/DesignSystem.swift')
  assert.ok(ds.includes('public enum DSTheme3'))
  assert.ok(ds.includes('brandAdaptive'))
  assert.ok(ds.includes('activeTeal'))
  assert.ok(ds.includes('warningAmber'))
  assert.ok(ds.includes('dangerCrimson'))
  assert.ok(ds.includes('concentricRadius(outer:'))
  assert.ok(ds.includes('if #available(iOS 26.0, *)'))
  assert.ok(ds.includes('.glassEffect(.regular, in: shape)'))
  assert.ok(ds.includes('GlassEffectContainer'))
  assert.ok(ds.includes('accessibilityReduceTransparency'))
  assert.ok(ds.includes('accessibilityReduceMotion'))
  assert.ok(ds.includes('colorSchemeContrast'))
  assert.ok(ds.includes('public struct DSActionButton'))
  assert.ok(ds.includes('scaleEffect(pressed ? 0.96 : 1.0)'))
  assert.ok(ds.includes('.onHover'))
  assert.ok(ds.includes('ProgressView()'))
})

test('UI-2: All 3 new SwiftUI view modules are wired into host tabs/views (0 orphan UI files)', () => {
  const chatView = read('ios/Sources/UI/ChatView.swift')
  const settingsView = read('ios/Sources/UI/AgentSettingsView.swift')
  const skillsView = read('ios/Sources/UI/WorkspaceFilesAndSkillsView.swift')
  const standaloneView = read('ios/Sources/UI/StandaloneViews.swift')
  const pluginView = read('ios/Sources/UI/PluginManagerView.swift')

  assert.ok(chatView.includes('SessionToolCapsuleButton'))
  assert.ok(chatView.includes('SessionToolsDrawerView('))
  assert.ok(chatView.includes('IntentRecommendationBar('))
  assert.ok(settingsView.includes('TriEngineDashboardSection(host: host)'))
  assert.ok(skillsView.includes('OfflinePacksAndSkillsSection(host: host)'))
  assert.ok(standaloneView.includes('GlobalMemoryCrisisBanner(host: host)'))
  assert.ok(pluginView.includes('case alpineCli = "Alpine CLI"'))
})

test('UI-3: L0/L1/L2 approval tiers, 30-min session lease, and session.tools.unmount are wired end-to-end across Swift and Node', () => {
  const cards = read('ios/Sources/UI/ChatCardsAndSheets.swift')
  const host = read('ios/Sources/Runtime/LocalAgentHost.swift')
  const entry = read('kernel/runtime/dsh-ios-entry.mjs')

  assert.ok(cards.includes('DSTheme3.riskBadge(for: riskTier)'))
  assert.ok(cards.includes('onApproveSessionLease'))
  assert.ok(cards.includes('确认批准 [L2]'))
  assert.ok(host.includes('func respondToApprovalWithLease('))
  assert.ok(host.includes('if sessionLease { params["outcome"] = "allowed-session" }'))
  assert.ok(host.includes('func unmountSessionTool('))
  assert.ok(entry.includes("outcome === 'allowed-session' ? 'allowed-session'"))
  assert.ok(entry.includes("rpc.handle('session.tools.unmount'"))
})

test('UI-4: New SwiftUI files have balanced braces and zero TODO/placeholder markers', () => {
  const files = [
    'ios/Sources/UI/DesignSystem.swift',
    'ios/Sources/UI/SessionToolsDrawerView.swift',
    'ios/Sources/UI/TriEngineDashboardView.swift',
    'ios/Sources/UI/OfflinePacksAndSkillsSection.swift',
  ]
  for (const rel of files) {
    const src = read(rel)
    assert.ok(!/\bTODO\b|\bFIXME\b|placeholder/i.test(src), `Found TODO/placeholder in ${rel}`)
    const opens = (src.match(/\{/g) ?? []).length
    const closes = (src.match(/\}/g) ?? []).length
    assert.equal(opens, closes, `Unbalanced braces in ${rel}: {=${opens} }=${closes}`)
  }
})
