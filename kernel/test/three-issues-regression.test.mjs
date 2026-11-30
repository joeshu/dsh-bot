import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

import {
  anthropicToOpenAiRequest,
  sanitizeOpenAiMessages,
  sanitizeAnthropicRequestBody,
  installCustomEndpointCompatFetch,
} from '../runtime/ios-openai-compat-adapter.mjs'

const __dirname = dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = join(__dirname, '..', '..')
const ALLOWED_ROLES = new Set(['system', 'user', 'assistant', 'tool'])

function assertCleanWireMessages(messages) {
  assert.ok(Array.isArray(messages) && messages.length > 0, 'messages must be non-empty')
  for (const m of messages) {
    assert.ok(ALLOWED_ROLES.has(m.role), `unexpected role on wire: ${m.role}`)
    if (Array.isArray(m.content)) {
      for (const part of m.content) {
        assert.notEqual(part.type, 'thinking', 'thinking block must never appear in messages[].content')
        assert.notEqual(part.type, 'redacted_thinking', 'redacted_thinking block must never appear in messages[].content')
        assert.ok(part.type === 'text' || part.type === 'image_url', `unexpected content part type: ${part.type}`)
      }
    } else {
      assert.ok(typeof m.content === 'string' || m.content === null, 'content must be string, null, or clean parts array')
    }
  }
}

test('Issue2-1: anthropicToOpenAiRequest strips thinking blocks from user/assistant content, drops invalid roles, and preserves reasoning_content (streaming & non-streaming + continue replay)', () => {
  const dirtyHistory = [
    {
      role: 'user',
      content: [
        { type: 'thinking' },
        { type: 'text', text: '[主人] — 做一次全栈自检：会话状态、工具与连接' },
      ],
    },
    {
      role: 'assistant',
      content: [
        { type: 'thinking', thinking: '先检查会话状态与工具列表，再汇总结果。' },
        { type: 'redacted_thinking', data: 'opaque' },
        { type: 'text', text: '正在执行全栈自检…' },
      ],
    },
    {
      role: 'chief',
      content: 'invalid role string payload',
    },
    {
      role: 'thinking',
      content: [{ type: 'thinking', thinking: 'stray role' }],
    },
    {
      role: 'developer',
      content: 'non-standard role must be dropped',
    },
    {
      role: 'user',
      content: '请从刚才中断的位置继续完成上面的回答，不要重复已输出的内容。',
    },
  ]

  for (const streamFlag of [true, false]) {
    const req = anthropicToOpenAiRequest({
      model: 'deepseek-reasoner',
      system: 'You are Chief.',
      stream: streamFlag,
      messages: dirtyHistory,
    })

    assert.equal(req.stream, streamFlag)
    assertCleanWireMessages(req.messages)

    // System + user(self-check) + assistant(with reasoning_content) + user(continue)
    assert.equal(req.messages.length, 4)
    assert.equal(req.messages[0].role, 'system')
    assert.equal(req.messages[1].role, 'user')
    assert.equal(req.messages[1].content, '[主人] — 做一次全栈自检：会话状态、工具与连接')
    assert.equal(req.messages[2].role, 'assistant')
    assert.equal(req.messages[2].content, '正在执行全栈自检…')
    assert.equal(req.messages[2].reasoning_content, '先检查会话状态与工具列表，再汇总结果。')
    assert.equal(req.messages[3].role, 'user')
    assert.match(req.messages[3].content, /继续完成上面的回答/)
  }
})

test('Issue2-2: sanitizeOpenAiMessages and sanitizeAnthropicRequestBody clean direct /chat/completions and custom /messages wire payloads without mutating source history', () => {
  const sourceHistory = [
    {
      role: 'user',
      content: [{ type: 'thinking', thinking: 'bad' }, { type: 'text', text: 'hello' }],
    },
    {
      role: 'assistant',
      content: [{ type: 'thinking', thinking: 'chain of thought' }, { type: 'text', text: 'world' }],
    },
    {
      role: 'invalid_role',
      content: 'should drop',
    },
  ]
  const snapshot = JSON.stringify(sourceHistory)

  const oaiCleaned = sanitizeOpenAiMessages(sourceHistory)
  assertCleanWireMessages(oaiCleaned)
  assert.equal(oaiCleaned.length, 2)
  assert.equal(oaiCleaned[0].content, 'hello')
  assert.equal(oaiCleaned[1].reasoning_content, 'chain of thought')
  assert.equal(oaiCleaned[1].content, 'world')

  const anthCleaned = sanitizeAnthropicRequestBody({ model: 'test-model', messages: sourceHistory })
  assert.equal(anthCleaned.messages.length, 2)
  assert.equal(anthCleaned.messages[0].content, 'hello')
  assert.equal(anthCleaned.messages[1].content, 'world')
  // Original stored history remains intact for UI thinking display
  assert.equal(JSON.stringify(sourceHistory), snapshot)
})

test('Issue2-3: installCustomEndpointCompatFetch sanitizes outgoing wire bodies on custom relay (https://relay.example.test) for both /messages and /chat/completions', async () => {
  const originalFetch = globalThis.fetch
  const prevInstalled = globalThis.__DSBOT_COMPAT_FETCH_INSTALLED__
  const captured = []

  globalThis.__DSBOT_COMPAT_FETCH_INSTALLED__ = false
  globalThis.fetch = async (input, init) => {
    const url = typeof input === 'string' ? input : input.url
    captured.push({ url, body: init?.body ? JSON.parse(init.body) : null })
    if (url.endsWith('/messages')) {
      return new Response(JSON.stringify({ error: { message: 'messages path not implemented' } }), {
        status: 404,
        headers: { 'content-type': 'application/json' },
      })
    }
    return new Response(JSON.stringify({
      id: 'chatcmpl-test',
      model: 'test-model',
      choices: [{ index: 0, message: { role: 'assistant', content: 'ok', reasoning_content: 'r' }, finish_reason: 'stop' }],
    }), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    })
  }

  try {
    installCustomEndpointCompatFetch({
      getProviderBaseURL: () => 'https://relay.example.test/v1',
      isOfficialBase: () => false,
    })

    // 1) /messages -> primary sanitized -> 404 -> fallback /chat/completions sanitized
    const res1 = await globalThis.fetch('https://relay.example.test/v1/messages', {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-api-key': 'sk-test-placeholder' },
      body: JSON.stringify({
        model: 'test-model',
        stream: false,
        messages: [
          { role: 'user', content: [{ type: 'thinking' }, { type: 'text', text: 'check' }] },
          { role: 'bogus', content: 'drop me' },
          { role: 'assistant', content: [{ type: 'thinking', thinking: 'plan' }, { type: 'text', text: 'reply' }] },
        ],
      }),
    })
    assert.equal(res1.status, 200)
    assert.equal(captured.length, 2)
    assert.ok(captured[0].url.endsWith('/messages'))
    assert.ok(captured[1].url.endsWith('/chat/completions'))
    assertCleanWireMessages(captured[0].body.messages)
    assertCleanWireMessages(captured[1].body.messages)
    assert.equal(captured[1].body.messages[1].reasoning_content, 'plan')

    // 2) Direct /chat/completions call also sanitized
    const res2 = await globalThis.fetch('https://relay.example.test/v1/chat/completions', {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-api-key': 'sk-test-placeholder' },
      body: JSON.stringify({
        model: 'test-model',
        stream: false,
        messages: [
          { role: 'user', content: [{ type: 'thinking' }, { type: 'text', text: 'direct' }] },
          { role: 'badrole', content: 'drop' },
        ],
      }),
    })
    assert.equal(res2.status, 200)
    assert.equal(captured.length, 3)
    assertCleanWireMessages(captured[2].body.messages)
    assert.equal(captured[2].body.messages.length, 1)
    assert.equal(captured[2].body.messages[0].content, 'direct')
  } finally {
    globalThis.fetch = originalFetch
    globalThis.__DSBOT_COMPAT_FETCH_INSTALLED__ = prevInstalled
  }
})

test('Issue1 & Issue3 Swift structural contracts: real telemetry, bottom tab clearance, and bounded 401 auth recovery', () => {
  const settings = readFileSync(join(REPO_ROOT, 'ios/Sources/UI/AgentSettingsView.swift'), 'utf8')
  const dashboard = readFileSync(join(REPO_ROOT, 'ios/Sources/UI/TriEngineDashboardView.swift'), 'utf8')
  const host = readFileSync(join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentHost.swift'), 'utf8')
  const webUI = readFileSync(join(REPO_ROOT, 'ios/Sources/UI/DSHWebUIView.swift'), 'utf8')
  const engine = readFileSync(join(REPO_ROOT, 'ios/Sources/Runtime/LocalAgentEngine.swift'), 'utf8')

  // Issue 1(a): bottom clearance & hardened settingsRow
  assert.match(settings, /safeAreaPadding\(\.bottom,|contentMargins\(\.bottom,/, 'AgentSettingsView must provide bottom scroll clearance above floating tab bar')
  assert.match(settings, /\.lineLimit\(1\)/, 'settingsRow title must guard against overlapping multi-line wrapping')
  assert.match(settings, /\.fixedSize\(horizontal:\s*true,\s*vertical:\s*false\)/, 'DSStatusBadge in settingsRow must not squeeze title')

  // Issue 1(b)(c): no fake hardcoded 0.35 / 0.12 / 0.08 engine percentages; real ManualMemoryEvictResult
  assert.doesNotMatch(dashboard, /case \.nodeWorker:\s*return host\.state == \.ready \? 0\.35 : 0\.08/, 'TriEngineDashboardView must not return hardcoded 35% fake DSH ratio')
  assert.doesNotMatch(dashboard, /case \.ishArm64:\s*return 0\.12/, 'TriEngineDashboardView must not return hardcoded 12% fake iSH ratio')
  assert.doesNotMatch(dashboard, /case \.pyodideWasm:\s*return 0\.08/, 'TriEngineDashboardView must not return hardcoded 8% fake Pyodide ratio')
  assert.match(host, /struct ManualMemoryEvictResult/, 'LocalAgentHost must return structured ManualMemoryEvictResult')
  assert.match(host, /MemoryGovernor\.shared\.refreshSnapshot\(\)/, 'triggerManualMemoryEvict must refresh live MemoryGovernor snapshot')

  // Issue 2 Swift fallback: LocalAgentEngine sanitizes historical messages
  assert.match(engine, /sanitizeHistoricalMessages/, 'LocalAgentEngine must sanitize historical messages before chat/completions')

  // Issue 3: 401 routed to dedicated onAuthFailure (not onProcessTerminate), cookie normalization, and capped retries
  assert.match(webUI, /onAuthFailure:/, 'LoopbackWebView must expose dedicated onAuthFailure handler separate from onProcessTerminate')
  assert.doesNotMatch(webUI, /http\.statusCode == 401[\s\S]{0,160}onProcessTerminate/, 'HTTP 401 must not be misrouted to onProcessTerminate')
  assert.match(webUI, /maxAuthRetries/, 'DSHWebUIView must cap 401 auth recovery retries')
  assert.match(webUI, /normalizedLoopbackCookies/, 'DSHWebUIView must normalize exchanged cookies for http://127.0.0.1')
  assert.match(webUI, /clearLoopbackCookies/, 'DSHWebUIView must clear stale 127.0.0.1 cookies before committing new auth cookies')
})
