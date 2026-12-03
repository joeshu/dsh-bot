// Keep status projection consistent in live notifications, history and the detail sheet.
const TEXT_ENVELOPE_TOOLS = new Set(['python_exec', 'node_exec', 'terminal_exec', 'js_eval'])

export function chatToolOutcome(data = {}, toolName = '') {
  const message = data.message
  const code = String(data.error?.code ?? '')
  if (data.cancelled === true || /^(?:ABORT_ERR|TOOL_ABORTED(?:_BEFORE_DISPATCH)?|CANCELLED)$/.test(code)) {
    return 'cancelled'
  }
  if (data.error || data.isError === true || message?.isError === true) return 'failed'
  // Some native tool wrappers return a failure envelope as ordinary text.
  // Do not interpret arbitrary file/search output, or mere mentions of errors.
  if (TEXT_ENVELOPE_TOOLS.has(toolName)) {
    const exitCode = data.exitCode ?? data.meta?.exitCode
    if (typeof exitCode === 'number' && Number.isInteger(exitCode) && exitCode !== 0) return 'failed'
    const parts = message?.content ?? data.content
    if (Array.isArray(parts)) {
      const firstText = parts.find((part) => part?.type === 'text' && typeof part.text === 'string' && part.text.trim())
      const firstLine = (firstText?.text ?? '').trimStart().split('\n', 1)[0]
      if (/^Tool failed:\s*IPC error \(-\d+\):(?:\s|$)/i.test(firstLine) ||
          /^\[Python Error \(exit -?[1-9]\d*\)\](?:\s|$)/i.test(firstLine) ||
          /^Traceback \(most recent call last\):\s*$/.test(firstLine) ||
          /^\[exit -?[1-9]\d*\](?:\s|$)/i.test(firstLine)) return 'failed'
    }
  }
  return 'completed'
}

// Raw provider IDs can repeat; durable call sequence numbers cannot repeat in a session.
export function chatToolID(sequence, { orphan = false } = {}) {
  return Number.isSafeInteger(sequence) && sequence >= 0
    ? (orphan ? 'dsh-tool-result-' : 'dsh-tool-') + sequence
    : undefined
}

function callKey(data, callId) {
  if (!callId || !Number.isSafeInteger(data?.turn) || !Number.isSafeInteger(data?.step)) return undefined
  return JSON.stringify([data.turn, data.step, callId])
}

export class ChatToolCalls {
  #bySeq = new Map()
  #legacyKeys = new Map()

  get size() { return this.#bySeq.size }

  add(event) {
    const seq = event?.seq
    const callId = event?.data?.callId
    if (event?.type !== 'tool/call' || !chatToolID(seq) || !callId || this.#bySeq.has(seq)) return
    const key = callKey(event.data, callId)
    if (key) {
      const rows = this.#legacyKeys.get(key) ?? new Set()
      rows.add(seq)
      this.#legacyKeys.set(key, rows)
    }
    this.#bySeq.set(seq, { event, callId, key })
  }

  take(result) {
    if (result?.type !== 'tool/result') return undefined
    const callId = result.data?.message?.source?.callId
    if (!callId) return undefined
    const explicit = result.sourceEventSeqs
    const key = callKey(result.data, callId)
    const linked = Array.isArray(explicit) && explicit.length > 0
    const pool = linked ? explicit : key ? (this.#legacyKeys.get(key) ?? []) : []
    let match
    for (const seq of pool) {
      const row = this.#bySeq.get(seq)
      if (!row || row.callId !== callId || seq >= result.seq || (key && row.key && key !== row.key)) continue
      // A legacy ID collision is ambiguous; do not guess which tool actually finished.
      if (match) return undefined
      match = row
    }
    if (!match) return undefined
    const seq = match.event.seq
    this.#bySeq.delete(seq)
    if (match.key) {
      const rows = this.#legacyKeys.get(match.key)
      rows?.delete(seq)
      if (rows?.size === 0) this.#legacyKeys.delete(match.key)
    }
    return match.event
  }

  clear() { this.#bySeq.clear(); this.#legacyKeys.clear() }
}
