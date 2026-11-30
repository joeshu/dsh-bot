/**
 * Transparent Anthropic Messages -> OpenAI Chat Completions fallback adapter
 * for custom HTTP/HTTPS model endpoints in DS Bot iOS.
 *
 * - Never intercepts official DeepSeek endpoints (api.deepseek.com) or loopback.
 * - Injects Authorization: Bearer <key> alongside x-api-key for custom gateways.
 * - Sanitizes outgoing wire payloads at the request boundary so `thinking` blocks
 *   never leak into `messages[].content` and `role` is strictly validated.
 * - Tries native Anthropic POST /messages first; if the server returns 404/405/501
 *   (or path-unsupported 400), caches the origin as OpenAI-compatible and translates
 *   the request/SSE stream seamlessly via POST /chat/completions.
 */

const ALLOWED_OPENAI_ROLES = new Set(['system', 'user', 'assistant', 'tool'])
const THINKING_BLOCK_TYPES = new Set(['thinking', 'redacted_thinking', 'reasoning'])

function extractTextFromBlocks(content) {
  if (typeof content === 'string') return content
  if (!Array.isArray(content)) return ''
  return content
    .filter((b) => b && b.type === 'text' && typeof b.text === 'string')
    .map((b) => b.text)
    .join('\n')
}

function extractThinkingText(block) {
  if (!block || typeof block !== 'object') return ''
  if (typeof block.thinking === 'string' && block.thinking.length > 0) return block.thinking
  if (typeof block.reasoning_content === 'string' && block.reasoning_content.length > 0) return block.reasoning_content
  if (typeof block.reasoning === 'string' && block.reasoning.length > 0) return block.reasoning
  return ''
}

function isThinkingBlock(block) {
  return Boolean(block && typeof block === 'object' && THINKING_BLOCK_TYPES.has(String(block.type || '').toLowerCase()))
}

function normalizeRole(role) {
  if (typeof role !== 'string') return null
  const r = role.trim().toLowerCase()
  return ALLOWED_OPENAI_ROLES.has(r) ? r : null
}

/**
 * Sanitizes an OpenAI Chat Completions `messages` array at the wire boundary:
 * - Enforces `role` strictly in `system | user | assistant | tool` (invalid roles dropped).
 * - Strips any `{ type: 'thinking' | 'redacted_thinking' | 'reasoning' }` blocks from `content`
 *   on every role; for `assistant`, moves extracted thinking text to top-level `reasoning_content`.
 * - Ensures `content` is always a string (or `null` only for assistant tool-call turns without text,
 *   or an array of strictly `{ type: 'text' }` / `{ type: 'image_url' }` parts for multimodal user turns).
 */
export function sanitizeOpenAiMessages(rawMessages) {
  const out = []
  for (const msg of Array.isArray(rawMessages) ? rawMessages : []) {
    if (!msg || typeof msg !== 'object') continue
    const role = normalizeRole(msg.role)
    if (!role) continue

    if (role === 'system') {
      const text = typeof msg.content === 'string'
        ? msg.content
        : extractTextFromBlocks(msg.content)
      if (text) out.push({ role: 'system', content: text })
      continue
    }

    if (role === 'tool') {
      const text = typeof msg.content === 'string'
        ? msg.content
        : Array.isArray(msg.content)
          ? msg.content
            .filter((b) => b && !isThinkingBlock(b))
            .map((b) => (typeof b === 'string' ? b : (typeof b.text === 'string' ? b.text : JSON.stringify(b))))
            .join('\n')
          : (msg.content == null ? '' : String(msg.content))
      const entry = { role: 'tool', content: text }
      if (msg.tool_call_id !== undefined && msg.tool_call_id !== null) {
        entry.tool_call_id = String(msg.tool_call_id)
      }
      out.push(entry)
      continue
    }

    if (role === 'user') {
      if (typeof msg.content === 'string') {
        out.push({ role: 'user', content: msg.content })
        continue
      }
      if (!Array.isArray(msg.content)) continue

      const toolResults = msg.content.filter((b) => b && b.type === 'tool_result')
      const nonToolBlocks = msg.content.filter((b) => b && b.type !== 'tool_result' && !isThinkingBlock(b))

      for (const tr of toolResults) {
        const text = typeof tr.content === 'string'
          ? tr.content
          : Array.isArray(tr.content)
            ? tr.content
              .filter((c) => c && !isThinkingBlock(c))
              .map((c) => (typeof c === 'string' ? c : (typeof c?.text === 'string' ? c.text : JSON.stringify(c))))
              .join('\n')
            : JSON.stringify(tr.content ?? '')
        out.push({
          role: 'tool',
          tool_call_id: String(tr.tool_use_id ?? ''),
          content: text,
        })
      }

      if (nonToolBlocks.length > 0) {
        const hasImage = nonToolBlocks.some((b) => b.type === 'image' || b.type === 'image_url')
        if (!hasImage) {
          const joined = nonToolBlocks
            .filter((b) => b.type === 'text' && typeof b.text === 'string')
            .map((b) => b.text)
            .join('\n')
          if (joined) out.push({ role: 'user', content: joined })
        } else {
          const parts = []
          for (const b of nonToolBlocks) {
            if (b.type === 'text' && typeof b.text === 'string') {
              parts.push({ type: 'text', text: b.text })
            } else if (b.type === 'image_url' && b.image_url?.url) {
              parts.push({ type: 'image_url', image_url: { url: String(b.image_url.url) } })
            } else if (b.type === 'image' && b.source?.type === 'base64' && b.source?.data) {
              const media = b.source.media_type || 'image/png'
              parts.push({
                type: 'image_url',
                image_url: { url: `data:${media};base64,${b.source.data}` },
              })
            }
          }
          if (parts.length > 0) out.push({ role: 'user', content: parts })
        }
      }
      continue
    }

    if (role === 'assistant') {
      const textParts = []
      const thinkingParts = []
      const toolCalls = Array.isArray(msg.tool_calls) ? [...msg.tool_calls] : []

      if (typeof msg.reasoning_content === 'string' && msg.reasoning_content.length > 0) {
        thinkingParts.push(msg.reasoning_content)
      } else if (typeof msg.reasoning === 'string' && msg.reasoning.length > 0) {
        thinkingParts.push(msg.reasoning)
      }

      if (typeof msg.content === 'string') {
        if (msg.content.length > 0) textParts.push(msg.content)
      } else if (Array.isArray(msg.content)) {
        for (const b of msg.content) {
          if (!b || typeof b !== 'object') continue
          if (b.type === 'text' && typeof b.text === 'string') {
            textParts.push(b.text)
          } else if (isThinkingBlock(b)) {
            const thought = extractThinkingText(b)
            if (thought) thinkingParts.push(thought)
          } else if (b.type === 'tool_use') {
            toolCalls.push({
              id: String(b.id ?? `call_${toolCalls.length}`),
              type: 'function',
              function: {
                name: String(b.name ?? ''),
                arguments: typeof b.input === 'string' ? b.input : JSON.stringify(b.input ?? {}),
              },
            })
          }
        }
      }

      const entry = {
        role: 'assistant',
        content: textParts.length > 0 ? textParts.join('') : (toolCalls.length > 0 ? null : ''),
      }
      if (thinkingParts.length > 0) entry.reasoning_content = thinkingParts.join('\n')
      if (toolCalls.length > 0) entry.tool_calls = toolCalls
      if (entry.content !== '' || entry.reasoning_content || entry.tool_calls) {
        out.push(entry)
      }
    }
  }
  return out
}

/**
 * Sanitizes an outgoing Anthropic Messages API request body for custom relays:
 * - Only allows `user` and `assistant` roles in `messages` (strictly drops invalid roles).
 * - Strips any `thinking` / `redacted_thinking` / `reasoning` blocks from `messages[].content`
 *   on non-assistant turns, and strips malformed/empty thinking blocks on assistant turns
 *   (moving thinking out of wire content for custom relays that validate via OpenAI schemas).
 */
export function sanitizeAnthropicRequestBody(anthropicBody) {
  if (!anthropicBody || typeof anthropicBody !== 'object') return anthropicBody
  if (!Array.isArray(anthropicBody.messages)) return anthropicBody

  const cleanedMessages = []
  for (const msg of anthropicBody.messages) {
    if (!msg || typeof msg !== 'object') continue
    const role = typeof msg.role === 'string' ? msg.role.trim().toLowerCase() : ''
    if (role !== 'user' && role !== 'assistant') continue

    if (typeof msg.content === 'string') {
      cleanedMessages.push({ ...msg, role, content: msg.content })
      continue
    }
    if (!Array.isArray(msg.content)) continue

    const cleanedBlocks = []
    for (const block of msg.content) {
      if (!block || typeof block !== 'object') continue
      if (isThinkingBlock(block)) continue
      if (block.type === 'text') {
        if (typeof block.text === 'string') cleanedBlocks.push(block)
        continue
      }
      if (role === 'user' && (block.type === 'image' || block.type === 'tool_result')) {
        if (block.type === 'tool_result' && Array.isArray(block.content)) {
          cleanedBlocks.push({
            ...block,
            content: block.content.filter((c) => !isThinkingBlock(c)),
          })
        } else {
          cleanedBlocks.push(block)
        }
        continue
      }
      if (role === 'assistant' && block.type === 'tool_use') {
        cleanedBlocks.push(block)
      }
    }

    if (cleanedBlocks.length === 0) continue
    // If only plain text blocks remain, emit clean string content to maximize custom relay compatibility
    if (cleanedBlocks.every((b) => b.type === 'text')) {
      cleanedMessages.push({
        ...msg,
        role,
        content: cleanedBlocks.map((b) => b.text).join('\n'),
      })
    } else {
      cleanedMessages.push({ ...msg, role, content: cleanedBlocks })
    }
  }

  return { ...anthropicBody, messages: cleanedMessages }
}

export function anthropicToOpenAiRequest(body) {
  const messages = []

  const systemText = extractTextFromBlocks(body?.system)
  if (systemText) {
    messages.push({ role: 'system', content: systemText })
  }

  messages.push(...sanitizeOpenAiMessages(body?.messages))

  const out = {
    model: body.model,
    messages,
    stream: body.stream !== false,
  }
  if (typeof body.max_tokens === 'number' && body.max_tokens > 0) {
    out.max_tokens = body.max_tokens
  }
  if (typeof body.temperature === 'number') out.temperature = body.temperature
  if (typeof body.top_p === 'number') out.top_p = body.top_p
  if (Array.isArray(body.stop_sequences) && body.stop_sequences.length > 0) {
    out.stop = body.stop_sequences
  }
  if (Array.isArray(body.tools) && body.tools.length > 0) {
    out.tools = body.tools.map((tool) => ({
      type: 'function',
      function: {
        name: tool.name,
        description: tool.description ?? '',
        parameters: tool.input_schema ?? { type: 'object', properties: {} },
      },
    }))
  }
  return out
}

function mapStopReason(finishReason, hadToolCalls) {
  if (hadToolCalls || finishReason === 'tool_calls' || finishReason === 'function_call') return 'tool_use'
  if (finishReason === 'length') return 'max_tokens'
  return 'end_turn'
}

function formatSse(event, data) {
  return `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`
}

export function createAnthropicSseFromOpenAiResponse(openAiResponse, fallbackModel) {
  const encoder = new TextEncoder()
  const contentType = (openAiResponse.headers.get('content-type') || '').toLowerCase()

  const stream = new ReadableStream({
    async start(controller) {
      const emit = (event, data) => {
        controller.enqueue(encoder.encode(formatSse(event, data)))
      }

      const msgId = `msg_oai_${Date.now().toString(36)}`
      let modelName = fallbackModel || 'custom-model'
      let started = false
      let nextBlockIndex = 0
      let activeThinkingIndex = null
      let activeTextIndex = null
      const activeTools = new Map() // openAi tool index -> { blockIndex, id, name }
      let finishReason = null
      let inputTokens = 0
      let outputTokens = 0

      const ensureStarted = () => {
        if (started) return
        started = true
        emit('message_start', {
          type: 'message_start',
          message: {
            id: msgId,
            type: 'message',
            role: 'assistant',
            model: modelName,
            content: [],
            stop_reason: null,
            stop_sequence: null,
            usage: { input_tokens: inputTokens, output_tokens: 0 },
          },
        })
      }

      const closeThinking = () => {
        if (activeThinkingIndex !== null) {
          emit('content_block_stop', { type: 'content_block_stop', index: activeThinkingIndex })
          activeThinkingIndex = null
        }
      }

      const closeText = () => {
        if (activeTextIndex !== null) {
          emit('content_block_stop', { type: 'content_block_stop', index: activeTextIndex })
          activeTextIndex = null
        }
      }

      const closeAllBlocks = () => {
        closeThinking()
        closeText()
        for (const t of activeTools.values()) {
          if (!t.closed) {
            emit('content_block_stop', { type: 'content_block_stop', index: t.blockIndex })
            t.closed = true
          }
        }
      }

      const handleChunk = (parsed) => {
        if (!parsed || typeof parsed !== 'object') return
        if (parsed.error) {
          const msg = typeof parsed.error === 'string'
            ? parsed.error
            : (parsed.error.message || JSON.stringify(parsed.error))
          emit('error', { type: 'error', error: { type: 'api_error', message: msg } })
          return
        }
        if (typeof parsed.model === 'string' && parsed.model) modelName = parsed.model
        if (parsed.usage) {
          if (typeof parsed.usage.prompt_tokens === 'number') inputTokens = parsed.usage.prompt_tokens
          if (typeof parsed.usage.completion_tokens === 'number') outputTokens = parsed.usage.completion_tokens
        }
        const choice = Array.isArray(parsed.choices) ? parsed.choices[0] : null
        if (!choice) return
        if (choice.finish_reason) finishReason = choice.finish_reason

        // Support both streaming delta and non-streaming message objects
        const delta = choice.delta || choice.message || {}
        const reasoning = typeof delta.reasoning_content === 'string'
          ? delta.reasoning_content
          : (typeof delta.reasoning === 'string' ? delta.reasoning : '')

        if (reasoning) {
          ensureStarted()
          closeText()
          if (activeThinkingIndex === null) {
            activeThinkingIndex = nextBlockIndex++
            emit('content_block_start', {
              type: 'content_block_start',
              index: activeThinkingIndex,
              content_block: { type: 'thinking', thinking: '' },
            })
          }
          emit('content_block_delta', {
            type: 'content_block_delta',
            index: activeThinkingIndex,
            delta: { type: 'thinking_delta', thinking: reasoning },
          })
        }

        if (typeof delta.content === 'string' && delta.content.length > 0) {
          ensureStarted()
          closeThinking()
          if (activeTextIndex === null) {
            activeTextIndex = nextBlockIndex++
            emit('content_block_start', {
              type: 'content_block_start',
              index: activeTextIndex,
              content_block: { type: 'text', text: '' },
            })
          }
          emit('content_block_delta', {
            type: 'content_block_delta',
            index: activeTextIndex,
            delta: { type: 'text_delta', text: delta.content },
          })
        }

        if (Array.isArray(delta.tool_calls)) {
          ensureStarted()
          closeThinking()
          closeText()
          for (let i = 0; i < delta.tool_calls.length; i += 1) {
            const tc = delta.tool_calls[i]
            const key = typeof tc.index === 'number' ? tc.index : i
            let state = activeTools.get(key)
            if (!state) {
              const blockIndex = nextBlockIndex++
              state = {
                blockIndex,
                id: tc.id || `toolu_${blockIndex}_${Date.now().toString(36)}`,
                name: tc.function?.name || '',
                closed: false,
              }
              activeTools.set(key, state)
              emit('content_block_start', {
                type: 'content_block_start',
                index: blockIndex,
                content_block: { type: 'tool_use', id: state.id, name: state.name, input: {} },
              })
            }
            const argsChunk = tc.function?.arguments
            if (typeof argsChunk === 'string' && argsChunk.length > 0) {
              emit('content_block_delta', {
                type: 'content_block_delta',
                index: state.blockIndex,
                delta: { type: 'input_json_delta', partial_json: argsChunk },
              })
            }
          }
        }
      }

      try {
        if (!contentType.includes('text/event-stream')) {
          const text = await openAiResponse.text()
          const parsed = JSON.parse(text)
          handleChunk(parsed)
        } else if (openAiResponse.body) {
          const reader = openAiResponse.body.getReader()
          const decoder = new TextDecoder()
          let buffer = ''
          while (true) {
            const { value, done } = await reader.read()
            if (done) break
            buffer += decoder.decode(value, { stream: true })
            let nl
            while ((nl = buffer.indexOf('\n')) !== -1) {
              const line = buffer.slice(0, nl).replace(/\r$/, '')
              buffer = buffer.slice(nl + 1)
              if (!line.startsWith('data:')) continue
              const payload = line.slice(5).trim()
              if (!payload || payload === '[DONE]') continue
              try {
                handleChunk(JSON.parse(payload))
              } catch {}
            }
          }
          if (buffer.trim().startsWith('data:')) {
            const payload = buffer.trim().slice(5).trim()
            if (payload && payload !== '[DONE]') {
              try { handleChunk(JSON.parse(payload)) } catch {}
            }
          }
        }

        ensureStarted()
        closeAllBlocks()
        emit('message_delta', {
          type: 'message_delta',
          delta: {
            stop_reason: mapStopReason(finishReason, activeTools.size > 0),
            stop_sequence: null,
          },
          usage: {
            input_tokens: inputTokens,
            output_tokens: outputTokens,
          },
        })
        emit('message_stop', { type: 'message_stop' })
        controller.close()
      } catch (err) {
        controller.error(err)
      }
    },
  })

  return new Response(stream, {
    status: 200,
    headers: {
      'content-type': 'text/event-stream; charset=utf-8',
      'cache-control': 'no-cache',
    },
  })
}

export function installCustomEndpointCompatFetch({ getProviderBaseURL, isOfficialBase }) {
  if (globalThis.__DSBOT_COMPAT_FETCH_INSTALLED__) return
  const baseFetch = globalThis.fetch.bind(globalThis)
  const openAiFallbackOrigins = new Set()

  const shouldTryOpenAiFallback = (status, bodyText) => {
    if (status === 404 || status === 405 || status === 501) return true
    if ((status === 400 || status === 422 || status === 502)
      && /not found|not implemented|unknown path|invalid url|unsupported|unrecognized|messages/i.test(bodyText)) {
      return true
    }
    return false
  }

  const wrappedFetch = async (input, init) => {
    const rawUrl = typeof input === 'string' ? input : (input instanceof URL ? input.href : input?.url)
    const method = (init?.method || (typeof input === 'object' && input?.method) || 'GET').toUpperCase()
    if (!rawUrl || method !== 'POST') {
      return await baseFetch(input, init)
    }

    let parsedUrl
    try {
      parsedUrl = new URL(rawUrl)
    } catch {
      return await baseFetch(input, init)
    }

    const activeBase = getProviderBaseURL?.()
    if (!activeBase || isOfficialBase?.(activeBase)) {
      return await baseFetch(input, init)
    }

    let activeParsed
    try {
      activeParsed = new URL(activeBase)
    } catch {
      return await baseFetch(input, init)
    }

    if (parsedUrl.origin !== activeParsed.origin) {
      return await baseFetch(input, init)
    }

    // Custom OpenAI-compat / third-party endpoints do not implement Anthropic Files API;
    // return 404 so dsh-llm-deepseek immediately falls back to inline base64 image content.
    if (parsedUrl.pathname.endsWith('/files')) {
      return new Response(JSON.stringify({ error: { type: 'not_found_error', message: 'Files API not supported on custom endpoint' } }), {
        status: 404,
        headers: { 'content-type': 'application/json' },
      })
    }

    // Direct OpenAI /chat/completions POSTs to custom endpoints: sanitize wire messages at boundary
    if (parsedUrl.pathname.endsWith('/chat/completions')) {
      const headers = new Headers(init?.headers || (input instanceof Request ? input.headers : undefined))
      const apiKey = headers.get('x-api-key')
      if (apiKey && !headers.has('authorization')) {
        headers.set('authorization', `Bearer ${apiKey}`)
      }
      let nextBody = init?.body
      if (typeof nextBody === 'string') {
        try {
          const parsedBody = JSON.parse(nextBody)
          if (parsedBody && Array.isArray(parsedBody.messages)) {
            parsedBody.messages = sanitizeOpenAiMessages(parsedBody.messages)
            nextBody = JSON.stringify(parsedBody)
          }
        } catch {}
      }
      return await baseFetch(input, { ...init, headers, body: nextBody })
    }

    // Only intercept Anthropic Messages POSTs targeting the active custom endpoint origin
    if (!parsedUrl.pathname.endsWith('/messages')) {
      return await baseFetch(input, init)
    }

    const headers = new Headers(init?.headers || (input instanceof Request ? input.headers : undefined))
    const apiKey = headers.get('x-api-key')
    if (apiKey && !headers.has('authorization')) {
      headers.set('authorization', `Bearer ${apiKey}`)
    }

    const bodyText = typeof init?.body === 'string' ? init.body : null
    const chatCompletionsUrl = new URL(parsedUrl.href)
    chatCompletionsUrl.pathname = parsedUrl.pathname.replace(/\/messages$/, '/chat/completions')

    const callOpenAiFallback = async () => {
      if (!bodyText) return null
      let anthropicBody
      try {
        anthropicBody = JSON.parse(bodyText)
      } catch {
        return null
      }
      const openAiBody = anthropicToOpenAiRequest(anthropicBody)
      const oaiHeaders = new Headers({
        'content-type': 'application/json',
        'accept': 'text/event-stream, application/json',
      })
      if (apiKey) {
        oaiHeaders.set('authorization', `Bearer ${apiKey}`)
        oaiHeaders.set('x-api-key', apiKey)
      } else if (headers.has('authorization')) {
        oaiHeaders.set('authorization', headers.get('authorization'))
      }
      const oaiResp = await baseFetch(chatCompletionsUrl.href, {
        method: 'POST',
        headers: oaiHeaders,
        body: JSON.stringify(openAiBody),
        signal: init?.signal,
        redirect: 'follow',
      })
      if (!oaiResp.ok) return oaiResp
      return createAnthropicSseFromOpenAiResponse(oaiResp, anthropicBody.model)
    }

    if (openAiFallbackOrigins.has(parsedUrl.origin) && bodyText) {
      const fallback = await callOpenAiFallback()
      if (fallback) return fallback
    }

    // Sanitize primary Anthropic /messages payload before sending to custom relays so
    // thinking content blocks and invalid roles never trigger relay-side 400 validation errors.
    let primaryBody = init?.body
    if (bodyText) {
      try {
        const parsedAnthropic = JSON.parse(bodyText)
        primaryBody = JSON.stringify(sanitizeAnthropicRequestBody(parsedAnthropic))
      } catch {}
    }

    const primaryResp = await baseFetch(input, { ...init, headers, body: primaryBody })
    if (primaryResp.ok) {
      const ct = (primaryResp.headers.get('content-type') || '').toLowerCase()
      if (ct.includes('text/event-stream') && primaryResp.body) {
        return ensureAnthropicStreamComplete(primaryResp)
      }
      return primaryResp
    }
    if (!bodyText) {
      return primaryResp
    }

    const clonedText = await primaryResp.clone().text().catch(() => '')
    if (shouldTryOpenAiFallback(primaryResp.status, clonedText)) {
      const fallback = await callOpenAiFallback()
      if (fallback && fallback.ok) {
        openAiFallbackOrigins.add(parsedUrl.origin)
        return fallback
      }
      // If fallback also failed with a more specific error (e.g. 401/400 model error), return it
      if (fallback) return fallback
    }

    return primaryResp
  }

  wrappedFetch.__original = baseFetch
  globalThis.fetch = wrappedFetch
  globalThis.__DSBOT_COMPAT_FETCH_INSTALLED__ = true
}

/**
 * Pass-through SSE transformer for custom Anthropic-compatible endpoints.
 * Forwards every chunk immediately, and if the upstream closes cleanly after
 * emitting `message_start` without a trailing `message_stop`, synthesizes the
 * missing closing events so DSH does not abort with "stream ended before message_stop".
 */
export function ensureAnthropicStreamComplete(response) {
  const decoder = new TextDecoder()
  const encoder = new TextEncoder()
  let seenMessageStart = false
  let seenMessageDelta = false
  let seenMessageStop = false
  const openBlockIndices = new Set()
  let tail = ''

  const scanText = (chunkText) => {
    const combined = tail + chunkText
    const lines = combined.split('\n')
    tail = lines.pop() ?? ''
    for (const rawLine of lines) {
      const line = rawLine.trim()
      if (!line.startsWith('data:')) continue
      const payload = line.slice(5).trim()
      if (!payload || payload === '[DONE]') continue
      try {
        const evt = JSON.parse(payload)
        if (evt.type === 'message_start') seenMessageStart = true
        else if (evt.type === 'content_block_start' && typeof evt.index === 'number') openBlockIndices.add(evt.index)
        else if (evt.type === 'content_block_stop' && typeof evt.index === 'number') openBlockIndices.delete(evt.index)
        else if (evt.type === 'message_delta') seenMessageDelta = true
        else if (evt.type === 'message_stop') seenMessageStop = true
      } catch {}
    }
  }

  const stream = new ReadableStream({
    async start(controller) {
      const reader = response.body.getReader()
      try {
        while (true) {
          const { value, done } = await reader.read()
          if (done) break
          if (value && value.byteLength > 0) {
            scanText(decoder.decode(value, { stream: true }))
            controller.enqueue(value)
          }
        }
        if (tail.trim()) scanText('\n')
        if (seenMessageStart && !seenMessageStop) {
          let suffix = '\n\n'
          for (const idx of [...openBlockIndices].sort((a, b) => a - b)) {
            suffix += formatSse('content_block_stop', { type: 'content_block_stop', index: idx })
          }
          if (!seenMessageDelta) {
            suffix += formatSse('message_delta', {
              type: 'message_delta',
              delta: { stop_reason: 'end_turn', stop_sequence: null },
              usage: { output_tokens: 0 },
            })
          }
          suffix += formatSse('message_stop', { type: 'message_stop' })
          controller.enqueue(encoder.encode(suffix))
        }
        controller.close()
      } catch (err) {
        controller.error(err)
      }
    },
  })

  return new Response(stream, {
    status: response.status,
    statusText: response.statusText,
    headers: response.headers,
  })
}
