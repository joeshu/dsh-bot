import assert from 'node:assert/strict'
import test from 'node:test'
import { encodeFrame, MAX_FRAME_BYTES, projectChatCompletion, projectChatDeltas } from '../runtime/ipc-protocol.mjs'

test('an oversized completion becomes a bounded transcript preview, not an invalid IPC frame', () => {
  const big = '🙂"\\u0001'.repeat(4_000_000)
  const rows = [{ id: 'm1', content: big, reasoning: '', seq: 8 }]
  assert.throws(() => encodeFrame({ params: { assistantMessages: rows, finalContent: big } }), RangeError)
  const params = projectChatCompletion(rows)
  assert.ok(params.historyTrimmed)
  assert.equal(params.assistantMessages[0].id, 'm1')
  assert.equal(params.assistantMessages[0].seq, 8)
  assert.ok(params.assistantMessages[0].truncated)
  assert.ok(encodeFrame({ params }).byteLength < MAX_FRAME_BYTES)
  assert.equal(rows[0].content, big, 'original session data is not mutated')
})

test('large live deltas remain complete, ordered and valid Unicode across IPC boundaries', () => {
  const content = 'a'.repeat(32767) + '🙂'.repeat(100_000)
  const reasoning = '中'.repeat(71_000)
  const chunks = [...projectChatDeltas(content, reasoning)]
  assert.ok(chunks.length > 2)
  assert.ok(chunks.every((chunk) => chunk.content.isWellFormed() && chunk.reasoning.isWellFormed()))
  assert.ok(chunks.every((chunk) => encodeFrame(chunk).byteLength < 256 * 1024))
  assert.equal(chunks.map((chunk) => chunk.content).join(''), content)
  assert.equal(chunks.map((chunk) => chunk.reasoning).join(''), reasoning)
})

test('normal-sized replies keep their complete messages and reasoning', () => {
  const rows = [{ id: 'm1', seq: 7, content: 'hello', reasoning: 'test' }]
  assert.deepEqual(projectChatCompletion(rows), { assistantMessages: rows, finalContent: 'hello', finalReasoning: 'test' })
})
