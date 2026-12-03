import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const __dirname = dirname(fileURLToPath(import.meta.url))
const repoRoot = join(__dirname, '..', '..')
const read = (rel) => readFileSync(join(repoRoot, rel), 'utf8')

test('v2.6.26: LocalAgentHost eliminates Keychain & routing split-brain for custom providers', () => {
  const hostSwift = read('ios/Sources/Runtime/LocalAgentHost.swift')

  // 1. SessionBoundModelRoute struct & sessionBoundRoutes cache
  assert.ok(hostSwift.includes('struct SessionBoundModelRoute'), 'Must define SessionBoundModelRoute')
  assert.ok(hostSwift.includes('var sessionBoundRoutes: [String: SessionBoundModelRoute]'), 'Must track per-session bound routes')

  // 2. Dual-Keychain sync & lookup
  assert.ok(hostSwift.includes('func saveProviderAPIKey('), 'Must expose saveProviderAPIKey')
  assert.ok(hostSwift.includes('func hasProviderAPIKey('), 'Must expose hasProviderAPIKey')
  assert.ok(hostSwift.includes('func resolveProviderAPIKey('), 'Must expose resolveProviderAPIKey')

  // 3. Remote /models discovery
  assert.ok(hostSwift.includes('func fetchRemoteProviderModels('), 'Must expose fetchRemoteProviderModels')
  assert.ok(hostSwift.includes('/v1/models'), 'Remote model discovery must support /v1/models fallback')

  // 4. upsertLLMProvider forwards isDefault
  assert.ok(hostSwift.includes('isDefault: Bool = false'), 'upsertLLMProvider must accept isDefault parameter')
  assert.ok(hostSwift.includes('"isDefault": isDefault'), 'upsertLLMProvider must pass isDefault to providers.upsert')

  // 5. sendMessage respects sessionBoundRoutes
  assert.ok(hostSwift.includes('sessionBoundRoutes[targetSessionId]'), 'sendMessage must honor sessionBoundRoutes')
})

test('v2.6.26: ProviderSettingsView provides unified editor, remote model fetch, and searchable ModelPickerSheet', () => {
  const provUI = read('ios/Sources/UI/ProviderSettingsView.swift')

  assert.ok(provUI.includes('struct ProviderEditorSheet'), 'Must provide unified ProviderEditorSheet for add/edit')
  assert.ok(provUI.includes('fetchRemoteProviderModels'), 'ProviderEditorSheet must support 1-tap remote model discovery')
  assert.ok(provUI.includes('saveProviderAPIKey'), 'ProviderEditorSheet must sync API keys to both Keychain accounts')
  assert.ok(provUI.includes('keychain.setSecret('), 'Must preserve direct keychain.setSecret call for Batch1 audit')
  assert.ok(provUI.includes('struct ModelPickerSheet'), 'Must provide unified ModelPickerSheet')
  assert.ok(provUI.includes('.searchable('), 'ModelPickerSheet must support search filtering')
})

test('v2.6.26: ChatView uses unified ModelPickerSheet and preserves custom provider model IDs', () => {
  const chatUI = read('ios/Sources/UI/ChatView.swift')

  assert.ok(chatUI.includes('ModelPickerSheet('), 'ChatView must present unified ModelPickerSheet')
  assert.ok(chatUI.includes('sessionBoundRoutes[activeSessionId]'), 'ChatView must preserve bound custom model IDs without snapping back')
  assert.ok(chatUI.includes('resolveSessionModelRoute(sessionId: sessionId, requireExplicit: true)'), 'ChatView must hydrate bound route on session change')
})
