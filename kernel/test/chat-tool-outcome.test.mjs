import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { ChatToolCalls, chatToolID, chatToolOutcome } from '../runtime/chat-tool-outcome.mjs'

const withText = (text) => ({ message: { isError: false, content: [{ type: 'text', text }] } })

test('bridge failure in a nominally successful Python result is displayed as failed', () => {
  const result = withText('Tool failed: IPC error (-32000): Traceback (most recent call last):\nSynthetic failure')
  assert.equal(chatToolOutcome(result, 'python_exec'), 'failed')
  assert.equal(chatToolOutcome(result, 'read'), 'completed', 'file content is not a tool failure envelope')
  assert.equal(chatToolOutcome(withText('Example: Tool failed: IPC error (-32000): ...'), 'python_exec'), 'completed')
  assert.equal(chatToolOutcome(withText('result says there were no errors'), 'python_exec'), 'completed')
})

test('explicit failure, cancellation and actual exit status take precedence over generic output', () => {
  assert.equal(chatToolOutcome({ error: { code: 'TOOL_ABORTED_BEFORE_DISPATCH' } }, 'python_exec'), 'cancelled')
  assert.equal(chatToolOutcome({ message: { isError: true } }, 'read'), 'failed')
  assert.equal(chatToolOutcome({ ...withText('complete'), meta: { exitCode: 1 } }, 'node_exec'), 'failed')
  assert.equal(chatToolOutcome(withText('[exit 0]\nfinished'), 'terminal_exec'), 'completed')
})

test('live, full history and compact timeline use the same outcome function', () => {
  const entry = readFileSync(new URL('../runtime/dsh-ios-entry.mjs', import.meta.url), 'utf8')
  assert.match(entry, /activity\.phase = chatToolOutcome\(data, activity\.toolName\)/)
  assert.match(entry, /phase: chatToolOutcome\(event\.data, toolName\)/)
  assert.match(entry, /phase: !resultEvent \? 'unknown' : chatToolOutcome\(/)
  const ui = readFileSync(new URL('../../ios/Sources/UI/ChatCardsAndSheets.swift', import.meta.url), 'utf8')
  assert.match(ui, /if allCompleted \{ return "全部成功" \}/)
  const chat = readFileSync(new URL('../../ios/Sources/UI/ChatView.swift', import.meta.url), 'utf8')
  assert.match(chat, /\n\s{24}\}\n\s{24}jumpToLatestRow\(proxy: proxy\)/)
})

test('an already displayed tool is not a second speech boundary when its result arrives', () => {
  const model = readFileSync(new URL('../../ios/Sources/Runtime/AgentModels.swift', import.meta.url), 'utf8')
  const host = readFileSync(new URL('../../ios/Sources/Runtime/LocalAgentHost.swift', import.meta.url), 'utf8')
  assert.match(model, /guard !callId\.isEmpty, recordedToolCallIDs\.insert\(callId\)\.inserted else \{ return \}/)
  assert.equal(Array.from(model.matchAll(/recordedToolCallIDs\.removeAll\(\)/g)).length, 2)
  assert.match(host, /\$0\.sessionId == sessionId && \$0\.id == activityId/)
  assert.match(host, /else if existingIndex == nil/)
})

test('mixed content and reasoning is not reordered by the Node or native debounce', () => {
  const entry = readFileSync(new URL('../runtime/dsh-ios-entry.mjs', import.meta.url), 'utf8')
  const host = readFileSync(new URL('../../ios/Sources/Runtime/LocalAgentHost.swift', import.meta.url), 'utf8')
  assert.match(entry, /chunk\.type === 'text-delta' && chunk\.text\) \{\s*if \(pendingReasoning\) flushPendingDeltas\(\)/)
  assert.match(entry, /chunk\.type === 'reasoning-delta' && chunk\.text\) \{\s*if \(pendingContent\) flushPendingDeltas\(\)/)
  assert.match(host, /if !reasoningDelta\.isEmpty \{\s*if !ctx\.pendingContentBuffer\.isEmpty \{ self\.flushPendingStreamBuffers/)
  assert.match(host, /if !contentDelta\.isEmpty \{\s*if !ctx\.pendingReasoningBuffer\.isEmpty \{ self\.flushPendingStreamBuffers/)
})

const startCall = (seq, step = 1) => ({ type: 'tool/call', seq, data: { turn: 1, step, callId: 'reused' } })
const finishCall = (seq, step, sourceEventSeqs) => ({
  type: 'tool/result', seq, sourceEventSeqs,
  data: { turn: 1, step, message: { source: { callId: 'reused' } } },
})

test('durable source sequences disambiguate identical tool ids, including reverse completion order', () => {
  const calls = new ChatToolCalls()
  calls.add(startCall(10))
  calls.add(startCall(11))
  assert.equal(calls.take(finishCall(12, 1, [11])).seq, 11)
  assert.equal(calls.take(finishCall(13, 1, [10])).seq, 10)
  assert.equal(calls.size, 0)
  assert.notEqual(chatToolID(10), chatToolID(11))
})

test('an unmatched authoritative source never steals a same-id call; ambiguous legacy results stay unresolved', () => {
  const calls = new ChatToolCalls()
  calls.add(startCall(10))
  calls.add(startCall(11))
  calls.add(startCall(12, 2))
  assert.equal(calls.take(finishCall(13, 1, [9])), undefined)
  assert.equal(calls.take(finishCall(14, 1)), undefined)
  assert.equal(calls.take(finishCall(15, 2)).seq, 12)
  assert.equal(calls.take(finishCall(16, 2, [10])), undefined)
  assert.equal(calls.size, 2)
})

test('tool timeline keeps disk-backed identities when compacting old previews', () => {
  const host = readFileSync(new URL('../../ios/Sources/Runtime/LocalAgentHost.swift', import.meta.url), 'utf8')
  const model = readFileSync(new URL('../../ios/Sources/UI/ChatCardsAndSheets.swift', import.meta.url), 'utf8')
  assert.match(host, /ctx\.streamState\.recordToolCall\(callId: activityId\)/)
  assert.match(host, /response\["callSequence"\] as\? Int == sequence/)
  assert.match(model, /activities\.prefix\(visibleActivityCount\)/)
  const compaction = host.slice(host.indexOf('private func compactOldToolActivityPayloads'),
    host.indexOf('private func handleDSHApprovalAuditNotification'))
  assert.match(compaction, /callSequence != nil/)
  assert.doesNotMatch(compaction, /removeAll|remove\(at:/)
})

test('history truncation reconciles local rows only after an acknowledged SQLite cutoff', () => {
  const host = readFileSync(new URL('../../ios/Sources/Runtime/LocalAgentHost.swift', import.meta.url), 'utf8')
  const truncate = host.slice(host.indexOf('private func truncateConfirmedHistory'),
    host.indexOf('/// Updates per-Bot disabled tool names'))
  const ack = truncate.indexOf('response["truncated"] as? Bool == true')
  const cutoff = truncate.indexOf('response["effectiveFromSeq"] as? Int')
  assert.ok(ack > 0 && cutoff > ack && truncate.indexOf('dshToolActivities.removeAll') > cutoff)
})
