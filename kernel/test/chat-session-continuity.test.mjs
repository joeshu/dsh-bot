import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'

const chat = readFileSync(new URL('../../ios/Sources/UI/ChatView.swift', import.meta.url), 'utf8')
const host = readFileSync(new URL('../../ios/Sources/Runtime/LocalAgentHost.swift', import.meta.url), 'utf8')

function section(source, start, end) {
  const begin = source.indexOf(start)
  const close = source.indexOf(end, begin + start.length)
  assert.ok(begin >= 0 && close > begin, `Missing source region: ${start}`)
  return source.slice(begin, close)
}

// The Node smoke test exercises actual approval, retry, pagination and persisted
// history over IPC. These assertions protect SwiftUI wiring until device UI tests run.
test('approval queue reserves no space when there is no explicit request', () => {
  const queue = section(chat, 'private var approvalQueue:', 'private func approvalCard(')
  assert.match(queue, /let requests = .*sessionId == activeSessionId.*\n\s*if let approval = requests\.first \{\n\s*VStack/)
  assert.match(queue, /approvalReceiptErrors\.contains\(approval\.id\)/)
  const pending = section(chat, 'private var conversationPendingSection:', 'private var conversationFooterNotices:')
  assert.doesNotMatch(pending, /pendingApprovals|DSHPendingApprovalCard/)
  const settle = section(host, 'private func settleApproval(', 'private func closeApproval(')
  assert.match(settle, /guard let found = receipt\["found"\] as\? Bool.*\n\s*closeApproval\(id\)/)
  assert.doesNotMatch(settle.split('} catch {')[1], /closeApproval|pendingApprovals\.append/)
})

test('history renders before model-route lookup and does not yank a reader on older pages', () => {
  const loading = section(chat, '.task(id: "\\(isLocked)-\\(activeSessionId)")', '.navigationTitle')
  assert.ok(loading.indexOf('await loadHistory()') < loading.indexOf('await host.resolveSessionModelRoute'))
  assert.match(chat, /defaultScrollAnchor\(\.bottom, for: \.initialOffset\)/)
  assert.match(chat, /\.onChange\(of: sessionMessages\.last\?\.id\)/)
  assert.match(chat, /if older \{ followsLiveOutput = false \}/)
  assert.match(chat, /followsLiveOutput = true\n\s*Task \{\n\s*defer .*\n\s*guard await host\.sendMessage\(sessionId: sessionId, text: payload/)
  assert.match(host, /if let pending = historyLoads\[id\] \{\n\s*try await pending\.value/)
})

test('model-retry UI is distinct from a history-rewriting regeneration', () => {
  const footer = section(chat, 'private var conversationFooterNotices:', 'private func scrollToSearchResult(')
  assert.match(footer, /host\.retryModelStep\(sessionId: sessionId, requestId: requestId\)/)
  assert.match(footer, /submittingRetryIDs\.contains\(requestId\)/)
  assert.match(footer, /prepareContinuationDraft\(after: sessionMessages\.last\)/)
  assert.doesNotMatch(footer, /regenerateLastReply\(/)
})

test('rejected submissions preserve the captured composer or queued item', () => {
  const send = section(chat, 'let payload = prefix + body', 'private func attachMarkedImage')
  assert.match(send, /let sessionId = activeSessionId/)
  assert.ok(send.indexOf('guard await host.sendMessage') < send.indexOf('input = ""'))
  assert.match(send, /attachmentsBySession\[sessionId\]\?\.removeAll/)
  const dispatch = section(host, 'public func sendNextQueuedSubmission', '/// A queue item with attachments')
  assert.match(dispatch, /if !\(await sendMessage.*\) \{\n\s*queuedSubmissionsBySession\[key, default: \[\]\]\.insert\(row, at: 0\)/)
})

test('steering never cancels or auto-resends the turn when delivery is uncertain', () => {
  const steer = section(host, 'public func steerActiveTurn', '/// Refreshes session summaries')
  assert.match(steer, /"turnId": ctx\.turnId, "requestId": requestId/)
  assert.match(steer, /unconfirmedSteerIDs\[trimmed\] \?\? UUID\(\)\.uuidString/)
  assert.doesNotMatch(steer, /abortActiveTurn|sendMessage\(/)
})

test('switching a chat reads that session’s draft and does not persist a hydrated model into the bot default', () => {
  assert.match(chat, /get \{ attachmentsBySession\[activeSessionId\] \?\? \[\] \}/)
  assert.match(chat, /input = host\.draftInput\(for: nextId\)/)
  assert.match(chat, /resolveSessionModelRoute\(sessionId: sessionId, requireExplicit: true\)/)
  assert.doesNotMatch(chat, /\.onChange\(of: selectedModel\).*?\n.*?setBotModel/)
})
