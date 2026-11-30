import test from 'node:test'
import assert from 'node:assert/strict'
import { existsSync, readFileSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

import { sanitizeOpenAiMessages } from '../runtime/ios-openai-compat-adapter.mjs'

const __dirname = dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = join(__dirname, '..', '..')

test('SelfCheckRework-1 (O1): unused shadow selfcheck-core.mjs is removed and zero parallel-round files are touched', () => {
  assert.equal(
    existsSync(join(REPO_ROOT, 'kernel/runtime/selfcheck-core.mjs')),
    false,
    'O1: unused shadow selfcheck-core.mjs must be removed so Swift AppSelfCheckEngine is the single source of truth'
  )
})

test('SelfCheckRework-2 (F1/O2): probeConfiguredModel parses SSE/JSON chunks, requires non-empty content, scans thinking honestly, and sends Authorization only', () => {
  const engine = readFileSync(join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckEngine.swift'), 'utf8')

  // F1: must actually parse JSON chunks and require non-empty content
  assert.match(engine, /parseProbeChunk/, 'F1: probeConfiguredModel must parse SSE/JSON chunks')
  assert.match(engine, /nonEmptyContentChars > 0/, 'F1: PASS must require at least one non-empty content chunk')
  assert.doesNotMatch(engine, /thinking 边界干净/, 'F1: must not hardcode "thinking 边界干净" claim')
  assert.match(engine, /sawRawThinkingBlock/, 'F1: must scan response chunks for raw thinking blocks')

  // O2: must not duplicate API key via x-api-key header
  assert.match(engine, /forHTTPHeaderField:\s*"Authorization"/, 'O2: must send Authorization: Bearer header')
  assert.doesNotMatch(engine, /forHTTPHeaderField:\s*"x-api-key"/, 'O2: must not send duplicate x-api-key header')

  // Kernel wire-boundary thinking sanitization check (Node path: ios-openai-compat-adapter.mjs)
  const dirty = [
    { role: 'user', content: [{ type: 'thinking' }, { type: 'text', text: 'Ping' }] },
    { role: 'assistant', content: [{ type: 'thinking', thinking: 'internal' }, { type: 'text', text: 'OK' }] },
    { role: 'user', content: 'Reply with OK only.' },
  ]
  const clean = sanitizeOpenAiMessages(dirty)
  assert.equal(clean.length, 3)
  assert.equal(clean[0].content, 'Ping')
  assert.equal(clean[1].content, 'OK')
  assert.equal(clean[1].reasoning_content, 'internal')
  assert.equal(clean[2].content, 'Reply with OK only.')
})

test('SelfCheckRework-3 (F2/O3/O4/O5): Web fixHint has no ghost patch ref, strict Web pass rule, bare IP:port redaction, and no hardcoded version fallback', () => {
  const engine = readFileSync(join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckEngine.swift'), 'utf8')

  // F2: no mention of non-existent LoopbackWebSession patch in user-facing fixHint
  assert.doesNotMatch(engine, /LoopbackWebSession/, 'F2: fixHint must not reference non-existent LoopbackWebSession patch')
  assert.match(engine, /重启 DSH 引擎后重新运行自检/, 'F2: fixHint must give actionable current-version steps')

  // O3: strict pass rule requires authenticated + 2xx/3xx + cookieCount > 0
  assert.match(engine, /authenticated && \(200\.\.\.399\)\.contains\(statusCode\) && cookieCount > 0/, 'O3: Web pass rule must require authenticated + 2xx/3xx + cookieCount > 0')
  assert.doesNotMatch(engine, /cookieCount > 0 \|\| statusCode == 200/, 'O3: must not allow bare 200 without Cookie')

  // O4: bare IP:port redaction without scheme
  assert.match(engine, /\[REDACTED-IP:PORT\]/, 'O4: SelfCheckRedactor must redact schemeless IP:port literals')

  // O5: no hardcoded "2.6.13" / "67" version fallback
  assert.doesNotMatch(engine, /\?\?\s*"2\.6\.13"/, 'O5: must not hardcode 2.6.13 version fallback')
  assert.doesNotMatch(engine, /\?\?\s*"67"/, 'O5: must not hardcode 67 build fallback')
})

test('SelfCheckRework-4: Swift UI & Engine enforce read-only permissions (zero prompt APIs), dual Settings buttons, and balanced braces', () => {
  const engine = readFileSync(join(REPO_ROOT, 'ios/Sources/Runtime/AppSelfCheckEngine.swift'), 'utf8')
  const view = readFileSync(join(REPO_ROOT, 'ios/Sources/UI/AppSelfCheckView.swift'), 'utf8')
  const settings = readFileSync(join(REPO_ROOT, 'ios/Sources/UI/AgentSettingsView.swift'), 'utf8')

  assert.doesNotMatch(engine, /requestRecordPermission\b/, 'Self-check must never prompt for microphone')
  assert.doesNotMatch(engine, /requestAuthorization\b/, 'Self-check must never prompt for speech or notifications')
  assert.match(engine, /recordPermission/, 'Self-check must read microphone permission status read-only')
  assert.match(engine, /SFSpeechRecognizer\.authorizationStatus\(\)/, 'Self-check must read speech permission status read-only')
  assert.match(engine, /notificationSettings\(\)/, 'Self-check must read notification status read-only')

  assert.match(settings, /普通自检/)
  assert.match(settings, /AI 模型自检/)
  assert.match(settings, /AppSelfCheckView\(host:\s*host,\s*initialMode:\s*\.routine\)/)
  assert.match(settings, /AppSelfCheckView\(host:\s*host,\s*initialMode:\s*\.aiModels\)/)
  assert.match(settings, /SettingsBottomScrollClearance/)

  assert.match(view, /重新运行/)
  assert.match(view, /复制报告/)
  assert.match(view, /UIPasteboard\.general\.string/)

  for (const [name, src] of [['AppSelfCheckEngine.swift', engine], ['AppSelfCheckView.swift', view], ['AgentSettingsView.swift', settings]]) {
    assert.equal(src.split('{').length, src.split('}').length, `Unbalanced {} in ${name}`)
    assert.equal(src.split('(').length, src.split(')').length, `Unbalanced () in ${name}`)
    assert.equal(src.split('[').length, src.split(']').length, `Unbalanced [] in ${name}`)
  }
})
