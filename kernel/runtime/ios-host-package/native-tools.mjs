import { existsSync, readdirSync } from 'node:fs'
import { lookup as dnsLookup } from 'node:dns/promises'
import { isIP } from 'node:net'
import { join, resolve } from 'node:path'
import { defineTool } from '@deepseek-ai/dsh-tools'
import { iosHost } from './index.mjs'
import { IMAGEGEN_CREDENTIAL_REFS } from './credentials.mjs'
import { getOptionalService, isPrivateSession, resolveSessionBridgeContext } from './turn-context.mjs'

function resultText(value) {
  if (typeof value?.output === 'string') return [{ type: 'text', text: value.output }]
  return [{ type: 'text', text: JSON.stringify(value) }]
}

function canonicalizePath(targetPath) {
  let current = resolve(targetPath)
  const suffix = []
  for (let depth = 0; depth < 64; depth++) {
    try {
      const real = realpathSync(current)
      return suffix.length ? resolve(real, ...suffix) : real
    } catch {
      const parent = dirname(current)
      if (parent === current) break
      suffix.unshift(basename(current))
      current = parent
    }
  }
  return resolve(targetPath)
}

function isPrivateOrReservedIPv4(ip) {
  const parts = ip.split('.').map(Number)
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return true
  const [a, b] = parts
  if (a === 0 || a === 10 || a === 127) return true
  if (a === 100 && b >= 64 && b <= 127) return true // CGNAT 100.64.0.0/10
  if (a === 169 && b === 254) return true // link-local / cloud metadata
  if (a === 172 && b >= 16 && b <= 31) return true
  if (a === 192 && b === 168) return true
  if (a === 192 && b === 0 && parts[2] === 0) return true
  if (a === 198 && (b === 18 || b === 19)) return true
  if (a >= 224) return true // multicast / reserved
  return false
}

export function isPrivateOrReservedIP(raw) {
  const ip = String(raw ?? '').trim().toLowerCase().replace(/^\[|\]$/g, '').split('%')[0]
  const ver = isIP(ip)
  if (ver === 4) return isPrivateOrReservedIPv4(ip)
  if (ver === 6) {
    if (ip === '::' || ip === '::1') return true
    if (ip.startsWith('fc') || ip.startsWith('fd')) return true // ULA fc00::/7
    if (/^fe[89ab]/.test(ip)) return true // link-local fe80::/10
    if (ip.startsWith('ff')) return true // multicast
    const mappedV4 = /^::ffff:(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$/.exec(ip)
    if (mappedV4) return isPrivateOrReservedIPv4(mappedV4[1])
    const mappedHex = /^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/.exec(ip)
    if (mappedHex) {
      const hi = parseInt(mappedHex[1], 16)
      const lo = parseInt(mappedHex[2], 16)
      return isPrivateOrReservedIPv4(`${(hi >> 8) & 255}.${hi & 255}.${(lo >> 8) & 255}.${lo & 255}`)
    }
    return false
  }
  return true
}

async function assertSafePublicHttpsUrl(rawUrl) {
  let parsed
  try {
    parsed = new URL(String(rawUrl ?? ''))
  } catch {
    throw new Error('web_fetch requires a valid HTTPS URL')
  }
  if (parsed.protocol !== 'https:' || parsed.username || parsed.password) {
    throw new Error('web_fetch only supports credential-free HTTPS URLs')
  }
  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '')
  if (!host || host === 'localhost' || host.endsWith('.local') || host.endsWith('.internal')) {
    throw new Error('web_fetch blocked private or loopback address')
  }
  if (isIP(host)) {
    if (isPrivateOrReservedIP(host)) throw new Error('web_fetch blocked private or loopback address')
    return parsed
  }
  const resolved = await dnsLookup(host, { all: true, verbatim: true })
  if (!Array.isArray(resolved) || resolved.length === 0) {
    throw new Error(`web_fetch could not resolve host: ${host}`)
  }
  for (const record of resolved) {
    if (isPrivateOrReservedIP(record.address)) {
      throw new Error('web_fetch blocked private or loopback address')
    }
  }
  return parsed
}

async function safePublicHttpsFetch(rawUrl, { maxBytes = 131_072, maxRedirects = 5, timeoutMs = 15_000, signal } = {}) {
  const timeoutSignal = AbortSignal.timeout(timeoutMs)
  const combinedSignal = signal ? AbortSignal.any([signal, timeoutSignal]) : timeoutSignal
  let current = await assertSafePublicHttpsUrl(rawUrl)
  let resp
  for (let hop = 0; ; hop++) {
    resp = await globalThis.fetch(current.toString(), {
      signal: combinedSignal,
      redirect: 'manual',
      headers: {
        'User-Agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1',
        'Accept': 'text/html,application/xhtml+xml,application/json,text/plain;q=0.9,*/*;q=0.8',
      },
    })
    if (![301, 302, 303, 307, 308].includes(resp.status)) break
    const location = resp.headers.get('location')
    await resp.body?.cancel().catch(() => {})
    if (!location || hop >= maxRedirects) throw new Error('web_fetch rejected invalid or excessive redirects')
    current = await assertSafePublicHttpsUrl(new URL(location, current).toString())
  }
  const contentType = resp.headers.get('content-type') || 'text/plain'
  const bodyKind = contentType.toLowerCase().includes('html') ? 'html' : 'text'
  const reader = resp.body?.getReader()
  if (!reader) {
    return {
      url: current.toString(),
      status: resp.status,
      statusCode: resp.status,
      contentType,
      truncated: false,
      body: { kind: bodyKind, content: '' },
    }
  }
  const chunks = []
  let total = 0
  let truncated = false
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      const remaining = maxBytes - total
      if (value.byteLength > remaining) {
        chunks.push(Buffer.from(value.subarray(0, remaining)))
        total += remaining
        truncated = true
        await reader.cancel().catch(() => {})
        break
      }
      chunks.push(Buffer.from(value))
      total += value.byteLength
    }
  } finally {
    reader.releaseLock?.()
  }
  const text = Buffer.concat(chunks, total).toString('utf8')
  return {
    url: current.toString(),
    status: resp.status,
    statusCode: resp.status,
    contentType,
    truncated,
    body: { kind: bodyKind, content: truncated ? `${text}\n…(truncated at ${maxBytes} bytes)` : text },
  }
}

async function runHardenedQuickJS(rpc, script, timeoutMs = 2_000, signal) {
  if (!rpc || typeof rpc.request !== 'function') {
    throw new Error('Native QuickJS bridge is unavailable; JavaScript execution failed closed.')
  }
  const res = await rpc.request('sandbox.js_eval', { script, timeoutMs }, Math.max(5_000, timeoutMs + 3_000), signal)
  if (res?.ok === false) throw new Error(String(res.error || 'JavaScript evaluation failed'))
  return { output: String(res?.output ?? '') }
}

const WEB_APPROVAL_REQUIRED_TOOLS = new Set([
  'terminal_exec',
  'memory_save',
  'group_todo_add',
  'remote_mcp_call',
])

async function collectRedactedRuntimeInspect(context, runtime, exec) {
  const bridgeCtx = resolveSessionBridgeContext(context, runtime, exec?.agent?.session)
  const skillsSvc = getOptionalService(context, 'skills')
  let skillNames = []
  if (skillsSvc && typeof skillsSvc.list === 'function') {
    try {
      const listed = await skillsSvc.list()
      if (Array.isArray(listed)) {
        skillNames = listed.map((s) => String(s?.name ?? s?.id ?? '')).filter(Boolean).sort()
      }
    } catch {}
  }

  const credsSvc = getOptionalService(context, 'credentials')
  const credentialStatus = {}
  const refsToCheck = ['DEEPSEEK_API_KEY', 'DEEPSEEK_SEARCH_API_KEY', ...IMAGEGEN_CREDENTIAL_REFS]
  if (credsSvc && typeof credsSvc.describe === 'function') {
    for (const ref of refsToCheck) {
      try {
        const desc = await credsSvc.describe(ref)
        credentialStatus[ref] = { configured: desc?.configured === true }
      } catch {
        credentialStatus[ref] = { configured: false }
      }
    }
  }

  const workspace = iosHost().workspace || process.env.DSH_HOME || ''
  const profileDir = iosHost().profileDir || join(workspace, 'profiles', 'dsh')
  const diskSkillSet = new Set()
  const skillScanDirs = [
    join(workspace, 'skills'),
    join(workspace, 'files', 'skills'),
    join(workspace, 'redteam', 'skills'),
    join(profileDir, 'node_modules', 'dsh-purge-safe', 'skills', 'redteam'),
  ]
  for (const dir of skillScanDirs) {
    if (!dir || !existsSync(dir)) continue
    try {
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        if (!entry.isDirectory() || entry.name.startsWith('.')) continue
        if (existsSync(join(dir, entry.name, 'SKILL.md'))) {
          diskSkillSet.add(entry.name)
        }
      }
    } catch {}
  }
  const diskSkillNames = [...diskSkillSet].sort()
  const mergedSkillNames = [...new Set([...skillNames, ...diskSkillNames])].sort()

  const alpineBins = []
  const candidateBinDirs = [
    join(workspace, 'files', 'bin'),
    join(workspace, 'redteam', 'toolkit'),
    resolve(workspace, '..', '..', 'Library', 'Application Support', 'DSBot', 'ISH', 'AlpineRootfs', 'data', 'usr', 'bin'),
    resolve(workspace, '..', '..', 'Library', 'Application Support', 'DSBot', 'ISH', 'AlpineRootfs', 'data', 'usr', 'local', 'bin'),
  ]
  const interestingBins = new Set([
    'nmap', 'nuclei', 'masscan', 'fscan', 'gogo', 'suo5', 'frpc', 'frps',
    'chisel', 'ffuf', 'httpx', 'dnsx', 'subfinder', 'ksubdomain', 'impacket',
    'curl', 'wget', 'jq', 'rg', 'git', 'sqlite3', 'python3', 'nc',
  ])
  for (const dir of candidateBinDirs) {
    if (!dir || !existsSync(dir)) continue
    try {
      for (const name of readdirSync(dir)) {
        if (interestingBins.has(name) && !alpineBins.includes(name)) alpineBins.push(name)
      }
    } catch {}
  }

  const toolsSvc = getOptionalService(context, 'tools')
  const toolCount = typeof toolsSvc?.list === 'function' ? toolsSvc.list().length : undefined

  return {
    surface: bridgeCtx?.surface ?? 'unknown',
    isSubagent: Boolean(bridgeCtx?.isSubagent),
    sessionId: exec?.agent?.session?.id ?? '',
    rootSessionId: bridgeCtx?.rootSessionId ?? '',
    permissionMode: bridgeCtx?.permissionMode ?? 'ask',
    subagentConfig: {
      maxDepth: runtime?.liveConfig?.subagentMaxDepth ?? 2,
      maxActive: runtime?.liveConfig?.subagentMaxActive ?? 3,
    },
    toolCount,
    skills: {
      count: mergedSkillNames.length,
      registeredCount: skillNames.length,
      diskCount: diskSkillNames.length,
      names: mergedSkillNames,
    },
    credentials: credentialStatus,
    redteam: {
      enabled: Boolean(runtime?.redteamToolsEnabled),
      webPermissions: runtime?.redteamWebPermissions ?? { read: false, write: false, sensitive: false },
    },
    engineBoundaries: {
      fileTools: 'jailed to files/ workspace',
      nodeExec: 'jailed to files/ (~64-99 MB V8 JS heap, off-heap Buffers separate, ESM only, no require/WebAssembly)',
      pythonExec: 'iOS app sandbox (cwd=files/, outbound TCP/HTTP/HTTPS, import dsbot_toolkit with verify=True default; API keys isolated from os.environ)',
      ishGuest: 'Alpine 3.23 rootfs + /workspace -> files/ live bridge (no openrc/outbound net, netlink commands blocked, POSIX TZ synced)',
    },
    storageNote: 'df -h / inside iSH reports the host iOS app volume, not the ~10 MB Alpine rootfs; /workspace is the only live host<->guest file bridge.',
    detectedGuestBins: alpineBins.sort(),
  }
}

async function executeWebFallbackTool(context, name, args, exec) {
  const { rpc } = iosHost()
  if (name === 'js_eval') {
    const script = String(args?.script ?? '')
    return await runHardenedQuickJS(rpc, script, 2_000, exec?.signal)
  }
  if (name === 'device_status') {
    if (rpc && typeof rpc.request === 'function') {
      try {
        const res = await rpc.request('native.tool.execute', {
          name: 'device_status',
          args: {},
          botId: 'main',
          sessionId: 'main',
          surface: 'web',
          turnId: `web_device_${Date.now()}`,
          isGroup: false,
        }, 5_000, exec?.signal)
        if (res && typeof res.output === 'string') return { output: res.output }
      } catch {
        try {
          const st = await rpc.request('device.status', {}, 5_000, exec?.signal)
          return { output: typeof st === 'string' ? st : JSON.stringify(st) }
        } catch {}
      }
    }
    return { output: JSON.stringify({ platform: process.platform, arch: process.arch, note: 'Running in DSH Web Workbench context' }) }
  }
  return undefined
}

function apply(context) {
  const unregisterFetch = context.web.registerFetchProvider({
    id: 'dsbot-ios-approved',
    title: 'DS Bot iOS',
    available: () => true,
    async fetch({ url }, signal) {
      const { rpc, runtime } = iosHost()
      const turn = runtime.activeTurns.size === 1 ? [...runtime.activeTurns.values()][0] : undefined
      if (!turn || turn.done) {
        return await safePublicHttpsFetch(url, { maxBytes: 131_072, maxRedirects: 5, timeoutMs: 15_000, signal })
      }
      const result = await rpc.request('native.tool.execute', {
        name: 'web_fetch', args: { url }, botId: turn.botId, sessionId: turn.botId,
        turnId: turn.turnId, isGroup: turn.isGroup,
      }, 90_000, signal)
      try {
        return JSON.parse(result.output)
      } catch {
        throw new Error(result.output || 'Native web fetch failed')
      }
    },
  })
  const bridge = async (name, args, exec) => {
    const { rpc, runtime } = iosHost()
    const bridgeCtx = resolveSessionBridgeContext(context, runtime, exec?.agent?.session)
    if (!bridgeCtx) {
      const fallback = await executeWebFallbackTool(context, name, args, exec)
      if (fallback !== undefined) return fallback
      throw new Error('The iOS tool bridge is available only during an active Bot, subagent, or Web Workbench session')
    }
    if (isPrivateSession(runtime, bridgeCtx.rootSessionId) && (name === 'terminal_exec' || name === 'remote_mcp_call')) {
      throw new Error(`私密会话已禁止调用端侧工具 ${name}。`)
    }
    if (bridgeCtx.permissionMode === 'readOnly' && WEB_APPROVAL_REQUIRED_TOOLS.has(name)) {
      throw new Error(`只读保护模式已拦截端侧工具 ${name}。`)
    }
    if (bridgeCtx.surface === 'web') {
      if (name === 'js_eval' || name === 'device_status') {
        const fallback = await executeWebFallbackTool(context, name, args, exec)
        if (fallback !== undefined) return fallback
      }
      const approvalService = getOptionalService(context, 'approval')
      if (WEB_APPROVAL_REQUIRED_TOOLS.has(name) && bridgeCtx.permissionMode !== 'autoReview' && approvalService?.request) {
        const preview = name === 'terminal_exec'
          ? String(args?.command ?? '').slice(0, 2000)
          : JSON.stringify(args ?? {}).slice(0, 1000)
        const outcome = await approvalService.request({
          agent: exec.agent,
          toolName: name,
          ...(exec.callId ? { callId: exec.callId } : {}),
          reason: `Run iOS native tool ${name} from Web Workbench session`,
          displayReason: `允许在当前 Web 工作台会话执行端侧工具 ${name}？\n${preview}`,
          signal: exec.signal,
        })
        if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
          throw new Error(`User did not approve ${name}`)
        }
      }
    }
    const rpcTimeoutMs = name === 'terminal_exec' ? 210_000 : 120_000
    const result = await rpc.request('native.tool.execute', {
      name,
      args,
      botId: bridgeCtx.botId,
      sessionId: bridgeCtx.webSessionId ?? bridgeCtx.botId,
      ...(bridgeCtx.webSessionId ? { webSessionId: bridgeCtx.webSessionId } : {}),
      surface: bridgeCtx.surface,
      turnId: bridgeCtx.turnId,
      isGroup: bridgeCtx.isGroup,
    }, rpcTimeoutMs, exec.signal)
    return { output: String(result.output ?? '') }
  }
  const output = { type: 'object', properties: { output: { type: 'string' } }, additionalProperties: false }
  const common = { output: { schema: output, render: (_args, value) => resultText(value) } }
  const definitions = [
    defineTool({
      ...common, name: 'js_eval',
      description: 'Evaluate a short calculation or data transform in the iOS JavaScript sandbox. No filesystem, network, or process access.',
      parameters: { script: { type: 'string', required: true, description: 'JavaScript expression or short script.' } }, timeoutMs: 5_000,
      execute: (args, exec) => bridge('js_eval', args, exec),
    }),
    defineTool({
      ...common, name: 'device_status', description: 'Read the current iPhone operating system, power, thermal, and hardware summary.',
      parameters: {}, timeoutMs: 10_000, execute: (args, exec) => bridge('device_status', args, exec),
    }),
    defineTool({
      ...common, name: 'ios_runtime_inspect',
      description: 'Read-only, redacted self-inspection of the current iOS DS-Bot runtime: session surface (native/subagent/web), loaded skill catalog names, credential configuration booleans (never secret values), subagent concurrency quota, redteam status, and detected Alpine guest binaries.',
      parameters: {},
      timeoutMs: 10_000,
      async execute(_args, exec) {
        const { runtime } = iosHost()
        const info = await collectRedactedRuntimeInspect(context, runtime, exec)
        return { output: JSON.stringify(info, null, 2) }
      },
    }),
    defineTool({
      ...common, name: 'memory_save', description: 'Save a user-approved memory in the selected DS Bot memory space.',
      parameters: { title: { type: 'string', required: true }, content: { type: 'string', required: true }, layer: { type: 'string', enum: ['delta', 'pinned'] } },
      timeoutMs: 70_000, execute: (args, exec) => bridge('memory_save', args, exec),
    }),
    defineTool({
      ...common, name: 'memory_list', description: 'Read, list, or keyword-search saved memories in the current DS Bot memory space (read-only).',
      parameters: {
        layer: { type: 'string', enum: ['all', 'pinned', 'delta'], description: 'Optional layer filter (default all).' },
        query: { type: 'string', description: 'Optional case-insensitive substring filter over title and content.' },
        limit: { type: 'number', description: 'Maximum entries to return (1–100, default 30).' },
      },
      timeoutMs: 15_000, execute: (args, exec) => {
        const sanitized = { ...(args && typeof args === 'object' ? args : {}) }
        if (typeof sanitized.query === 'string' && !sanitized.query.trim()) {
          delete sanitized.query
        }
        return bridge('memory_list', sanitized, exec)
      },
    }),
    defineTool({
      ...common, name: 'group_todo_add', description: 'Add a user-approved task to the current group bot checklist.',
      parameters: { text: { type: 'string', required: true } }, timeoutMs: 70_000, execute: (args, exec) => bridge('group_todo_add', args, exec),
    }),
    defineTool({
      ...common, name: 'web_fetch', description: 'Fetch a text or HTML HTTPS page after the user approves its exact address.',
      parameters: { url: { type: 'string', required: true } }, timeoutMs: 70_000, execute: async (args, exec) => {
        const { runtime } = iosHost()
        const bridgeCtx = resolveSessionBridgeContext(context, runtime, exec?.agent?.session)
        const isNativeTurn = Boolean(bridgeCtx?.active && !bridgeCtx.active.done)
        const approvalService = getOptionalService(context, 'approval')
        if (!isNativeTurn && bridgeCtx?.permissionMode !== 'autoReview' && approvalService?.request) {
          const outcome = await approvalService.request({
            agent: exec.agent,
            toolName: 'web_fetch',
            ...(exec.callId ? { callId: exec.callId } : {}),
            reason: `Fetch HTTPS page: ${String(args?.url ?? '')}`,
            displayReason: `允许访问以下 HTTPS 网页？\n${String(args?.url ?? '')}`,
            signal: exec.signal,
          })
          if (outcome !== 'allowed-once' && outcome !== 'allowed-session') throw new Error('User did not approve web_fetch')
        }
        const result = await context.web.fetch(args, exec.signal)
        return { output: result.body.content }
      },
    }),
    defineTool({
      ...common, name: 'remote_mcp_list',
      description: 'List configured Remote MCP connectors, or pass connectorName to discover its available tools and input schemas.',
      parameters: { connectorName: { type: 'string', description: 'Optional connector name to list tools for.' } },
      timeoutMs: 70_000, execute: (args, exec) => bridge('remote_mcp_list', args, exec),
    }),
    defineTool({
      ...common, name: 'remote_mcp_call', description: 'Call a user-configured Remote MCP tool after the user approves the connector and tool.',
      parameters: { connectorName: { type: 'string', required: true }, toolName: { type: 'string', required: true }, arguments: { type: 'json' } },
      timeoutMs: 70_000, execute: (args, exec) => bridge('remote_mcp_call', args, exec),
    }),
    defineTool({
      ...common, name: 'terminal_exec',
      description: 'Run one non-interactive command (`</dev/null`) in an isolated ARM64 Alpine Linux shell (iSH BusyBox, detect via `/proc/ish`; default 120s timeout, configurable 5–180s; up to 64 KiB output). Workspace `files/` is mounted at `/workspace` (the only live host↔guest bridge); guest clock is UTC. Note: iSH guest has NO working outbound network and blocks `ip`/`ifconfig`/`route`/`arp`/`netstat`/`ss`/`nslookup`/`dig` (which permanently spin-hang in iSH netlink)—use `python_exec`, `web_fetch`, or `web_search` for networking. For interactive stdin or persistent `cd`/env, use `terminal_session`. For >180s tasks, use `terminal_job_start`.',
      parameters: {
        command: { type: 'string', required: true, description: 'A POSIX shell command, up to 8,000 characters / 32 KiB, with each line at most 3.5 KiB.' },
        timeoutSeconds: { type: 'number', description: 'Optional command timeout in seconds (5–180, default 120).' },
        cwd: { type: 'string', description: 'Optional working directory relative to /workspace (e.g. "project/src").' },
        env: { type: 'json', description: 'Optional map of custom environment variables (e.g. {"DEBUG":"1"}).' },
      },
      timeoutMs: 210_000,
      execute: (args, exec) => bridge('terminal_exec', args, exec),
    }),
    defineTool({
      ...common, name: 'terminal_session',
      description: 'Manage a persistent, stateful ARM64 Alpine Linux PTY shell session across turns (POSIX TZ synced, `/workspace/bin` on `PATH`, `/dev/fd` & `/dev/shm` ready). Actions: "open" (returns terminalId), "exec" (non-interactive command with </dev/null), "send" (raw stdin e.g. "y\\n" or "\\u0003"), "read" (drain output), "close", "close_all" (reclaim all PTY slots), "status" (live active/max PTY slots), "list", "apk_install" (iOS host downloads Alpine v3.23 aarch64 packages + deps into `/workspace/.apk-cache/` and installs them offline in iSH via `apk add --no-network`).',
      parameters: {
        action: { type: 'string', required: true, enum: ['open', 'exec', 'send', 'read', 'close', 'close_all', 'status', 'list', 'apk_install'], description: 'Session lifecycle or offline toolbox action.' },
        terminalId: { type: 'string', description: 'Target terminalId returned by action="open" (required for exec/send/read/close).' },
        command: { type: 'string', description: 'Shell command to run when action="exec".' },
        input: { type: 'string', description: 'Raw stdin text to send when action="send" (e.g. "y\\n").' },
        packages: { type: 'json', description: 'Optional array of Alpine v3.23 aarch64 package names for action="apk_install" (default: ["jq","ripgrep","sqlite","file","patch","diffutils"]).' },
        cwd: { type: 'string', description: 'Optional initial working directory relative to /workspace when action="open".' },
        env: { type: 'json', description: 'Optional initial environment variables when action="open".' },
        timeoutSeconds: { type: 'number', description: 'Optional timeout in seconds for action="exec" (3–180, default 60).' },
        waitMs: { type: 'number', description: 'Optional wait milliseconds after action="send" (50–10000, default 500).' },
      },
      timeoutMs: 200_000,
      async execute(args, exec) {
        const { rpc, runtime } = iosHost()
        const bridgeCtx = resolveSessionBridgeContext(context, runtime, exec?.agent?.session)
        if (!bridgeCtx) {
          throw new Error('terminal_session requires an active iOS Bot, subagent, or Web Workbench session.')
        }
        if (isPrivateSession(runtime, bridgeCtx.rootSessionId)) {
          throw new Error('私密会话已禁止使用持久化终端会话。')
        }
        if (bridgeCtx.permissionMode === 'readOnly') {
          throw new Error('只读保护模式已拦截 terminal_session。')
        }
        const action = String(args?.action ?? '').trim().toLowerCase()
        const mutating = action === 'open' || action === 'exec' || action === 'send' || action === 'apk_install'
        const approvalService = getOptionalService(context, 'approval')
        const needsApproval = mutating && bridgeCtx.permissionMode !== 'autoReview'
        if (needsApproval && approvalService && typeof approvalService.request === 'function') {
          const detail = action === 'exec'
            ? String(args?.command ?? '')
            : (action === 'send'
              ? String(args?.input ?? '')
              : (action === 'apk_install'
                ? `宿主代下离线 Alpine APK: ${Array.isArray(args?.packages) ? args.packages.join(', ') : 'jq, ripgrep, sqlite, file, patch, diffutils'}`
                : `open(${args?.cwd ?? '/workspace'})`))
          const outcome = await approvalService.request({
            agent: exec.agent,
            toolName: 'terminal_session',
            ...(exec.callId ? { callId: exec.callId } : {}),
            reason: `terminal_session.${action}: ${detail.slice(0, 500)}`,
            displayReason: `允许在持久化 Alpine 终端执行 ${action}？\n${detail.slice(0, 2000)}`,
            signal: exec.signal,
          })
          if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
            throw new Error(`User did not approve terminal_session.${action}`)
          }
        }
        const res = await rpc.request('native.terminal.session', {
          ...args,
          action,
          botId: bridgeCtx.botId,
          webSessionId: bridgeCtx.webSessionId,
          turnId: bridgeCtx.turnId,
        }, 190_000, exec.signal)
        if (action === 'open') {
          return { output: `已开启持久化 Alpine 终端会话：${res?.terminalId ?? ''}\n提示：后续调用传入 terminalId="${res?.terminalId ?? ''}" 即可在同一会话中执行命令或发送输入。` }
        }
        if (action === 'exec') {
          const header = res?.timedOut ? '[timedOut]' : `[exit ${res?.exitCode ?? 0}]`
          return { output: `${header}\n${String(res?.output ?? '')}` }
        }
        if (action === 'list') {
          return { output: JSON.stringify(res?.sessions ?? [], null, 2) }
        }
        if (action === 'status') {
          return { output: `iSH PTY 槽位：${res?.activePTY ?? 0}/${res?.maxPTY ?? 4}（持久化会话 ${res?.persistentSessions ?? 0} 个）` }
        }
        if (action === 'close') {
          return { output: res?.closed ? `已关闭终端会话 ${args?.terminalId ?? ''}` : `未找到终端会话 ${args?.terminalId ?? ''}` }
        }
        if (action === 'close_all') {
          return { output: `已关闭全部持久化终端会话（共回收 ${res?.closedCount ?? 0} 个 PTY 槽位）。` }
        }
        if (action === 'apk_install') {
          const cached = Array.isArray(res?.cachedFiles) ? res.cachedFiles.length : 0
          return { output: `宿主代下并离线安装完成（共缓存 ${cached} 个 APK）：\n${String(res?.output ?? '')}` }
        }
        return { output: String(res?.output ?? '') }
      },
    }),
    defineTool({
      ...common, name: 'git_workspace',
      description: 'Inspect or synchronize the iOS Git Worktree & PR Tracker inside the workspace files/ directory. Supports actions: status (list modified/added/deleted files vs snapshot), diff (unified diff of workspace changes), snapshot (record current workspace as clean baseline), and pr_list (fetch open pull requests for a bound GitHub owner/repo).',
      parameters: {
        action: { type: 'string', required: true, enum: ['status', 'diff', 'snapshot', 'pr_list'], description: 'Git workspace action to run.' },
        repo: { type: 'string', description: 'Optional GitHub repository in owner/repo format for pr_list.' },
        path: { type: 'string', description: 'Optional relative file path for diff.' },
      },
      timeoutMs: 60_000,
      async execute(args, exec) {
        const { runtime } = iosHost()
        if (typeof runtime.executeGitWorkspaceTool !== 'function') {
          throw new Error('The iOS Git Worktree & PR Tracker is not initialized.')
        }
        return await runtime.executeGitWorkspaceTool(args, exec)
      },
    }),
    ...(() => {
      async function runBrowserAction(action, args, exec, { mutating = false, askInStandard = false, summary = '' } = {}) {
        const { rpc, runtime } = iosHost()
        const bridgeCtx = resolveSessionBridgeContext(context, runtime, exec?.agent?.session)
        if (bridgeCtx && isPrivateSession(runtime, bridgeCtx.rootSessionId)) {
          throw new Error('私密会话禁止控制 App 内置浏览器。')
        }
        const permissionMode = bridgeCtx?.permissionMode ?? 'ask'
        if (permissionMode === 'readOnly' && mutating) {
          throw new Error(`只读保护模式已拦截网页交互操作 browser_${action}。`)
        }
        const approvalService = getOptionalService(context, 'approval')
        if (permissionMode !== 'autoReview' && askInStandard && approvalService?.request) {
          const outcome = await approvalService.request({
            agent: exec.agent,
            toolName: `browser_${action}`,
            ...(exec.callId ? { callId: exec.callId } : {}),
            reason: summary || `Run in-app browser action: ${action}`,
            displayReason: summary || `允许 Bot 在内置浏览器执行 ${action}？`,
            signal: exec.signal,
          })
          if (outcome !== 'allowed-once' && outcome !== 'allowed-session') throw new Error(`用户未批准内置浏览器操作 browser_${action}`)
        }
        const result = await rpc.request('browser.action', { action, args: args ?? {} }, 35_000)
        return { output: JSON.stringify(result, null, 2) }
      }
      return [
        defineTool({
          ...common, name: 'browser_open',
          description: 'Open a public HTTPS URL inside the live iOS in-app WKWebView browser (visible to the user for live viewing or manual login takeover) and return the page title, visible text, and indexed interactive elements.',
          parameters: {
            url: { type: 'string', required: true, description: 'Public HTTPS URL (or local DSH Web GUI self-inspection loopback URL) to open.' },
            maxChars: { type: 'number', description: 'Optional max text characters to return (500–16000, default 6000).' },
            snapshotMode: { type: 'string', enum: ['full', 'compact', 'none'], description: 'Snapshot verbosity: full (default), compact (metadata + short excerpt), or none.' },
            maxInteractive: { type: 'number', description: 'Max interactive elements to return in full mode (10–80, default 50).' },
          },
          timeoutMs: 45_000,
          execute: (args, exec) => runBrowserAction('open', args, exec, {
            mutating: false, askInStandard: true,
            summary: `允许 Bot 在 App 内置浏览器中打开网页？\n${String(args?.url ?? '')}`,
          }),
        }),
        defineTool({
          ...common, name: 'browser_snapshot',
          description: 'Read the current URL, title, visible text, and indexed interactive elements ([0], [1], ...) of the active iOS in-app browser page.',
          parameters: {
            maxChars: { type: 'number', description: 'Optional max text characters (500–16000, default 6000).' },
            snapshotMode: { type: 'string', enum: ['full', 'compact', 'none'], description: 'Snapshot verbosity (default full).' },
            maxInteractive: { type: 'number', description: 'Max interactive elements in full mode (10–80, default 50).' },
          },
          timeoutMs: 25_000,
          execute: (args, exec) => runBrowserAction('snapshot', args, exec, { mutating: false, askInStandard: false }),
        }),
        defineTool({
          ...common, name: 'browser_click',
          description: 'Click an interactive element in the iOS in-app browser by snapshot index, CSS selector, or visible button/link text, then return the updated page snapshot.',
          parameters: {
            index: { type: 'number', description: 'Element index from the latest browser_snapshot.' },
            selector: { type: 'string', description: 'Optional CSS selector.' },
            text: { type: 'string', description: 'Optional visible text of the button or link.' },
          },
          timeoutMs: 35_000,
          execute: (args, exec) => runBrowserAction('click', args, exec, {
            mutating: true, askInStandard: true,
            summary: `允许 Bot 点击内置浏览器页面元素？\n${JSON.stringify(args ?? {})}`,
          }),
        }),
        defineTool({
          ...common, name: 'browser_type',
          description: 'Type text into an input or textarea in the iOS in-app browser (React/Vue SPA compatible) by snapshot index or CSS selector, optionally submitting the form.',
          parameters: {
            index: { type: 'number', description: 'Input element index from browser_snapshot.' },
            selector: { type: 'string', description: 'Optional CSS selector for the input.' },
            text: { type: 'string', required: true, description: 'Text to fill into the input.' },
            submit: { type: 'boolean', description: 'Whether to submit the form or press Enter after typing.' },
            snapshotMode: { type: 'string', enum: ['full', 'compact', 'none'], description: 'Snapshot mode after typing (defaults to compact when submit=false, full when submit=true).' },
          },
          timeoutMs: 35_000,
          execute: (args, exec) => runBrowserAction('type', args, exec, {
            mutating: true, askInStandard: true,
            summary: `允许 Bot 在内置浏览器输入框填入内容${args?.submit ? '并提交' : ''}？\n长度：${String(args?.text ?? '').length} 字符`,
          }),
        }),
        defineTool({
          ...common, name: 'browser_select',
          description: 'Select an option in a <select> dropdown in the iOS in-app browser by value, visible label, or optionIndex (avoids triggering native iOS picker sheets).',
          parameters: {
            index: { type: 'number', description: 'Select element index from browser_snapshot.' },
            selector: { type: 'string', description: 'Optional CSS selector for the <select>.' },
            value: { type: 'string', description: 'Option value attribute to select.' },
            label: { type: 'string', description: 'Visible option text to match.' },
            optionIndex: { type: 'number', description: 'Zero-based option index from browser_snapshot options array.' },
          },
          timeoutMs: 30_000,
          execute: (args, exec) => runBrowserAction('select', args, exec, {
            mutating: true, askInStandard: true,
            summary: `允许 Bot 在内置浏览器下拉框中选择选项？\n${JSON.stringify(args ?? {})}`,
          }),
        }),
        defineTool({
          ...common, name: 'browser_press_key',
          description: 'Send a keyboard key (Enter, Escape, Tab, ArrowDown, ArrowUp, Backspace, Space) to the focused element in the iOS in-app browser.',
          parameters: {
            key: { type: 'string', required: true, enum: ['Enter', 'Escape', 'Tab', 'ArrowDown', 'ArrowUp', 'Backspace', 'Space'], description: 'Keyboard key to dispatch.' },
          },
          timeoutMs: 25_000,
          execute: (args, exec) => runBrowserAction('press_key', args, exec, {
            mutating: true, askInStandard: false,
          }),
        }),
        defineTool({
          ...common, name: 'browser_scroll',
          description: 'Scroll the active iOS in-app browser page (down, up, top, or bottom) and return the updated visible text.',
          parameters: {
            direction: { type: 'string', enum: ['down', 'up', 'top', 'bottom'], description: 'Scroll direction (default down).' },
            amount: { type: 'number', description: 'Pixels to scroll for up/down (default 600).' },
          },
          timeoutMs: 25_000,
          execute: (args, exec) => runBrowserAction('scroll', args, exec, { mutating: false, askInStandard: false }),
        }),
        defineTool({
          ...common, name: 'browser_screenshot',
          description: 'Capture a JPEG screenshot of the active iOS in-app browser viewport, save it to files/, and return Vision OCR text extracted from the screenshot.',
          parameters: {},
          timeoutMs: 25_000,
          execute: (args, exec) => runBrowserAction('screenshot', args, exec, { mutating: false, askInStandard: false }),
        }),
        defineTool({
          ...common, name: 'browser_back',
          description: 'Navigate back one step in the iOS in-app browser history and return the updated page snapshot.',
          parameters: {},
          timeoutMs: 25_000,
          execute: (args, exec) => runBrowserAction('back', args, exec, { mutating: false, askInStandard: false }),
        }),
        defineTool({
          ...common, name: 'browser_wait',
          description: 'Wait up to 20 seconds for a CSS selector or visible text substring to appear in the active iOS in-app browser page, then return the updated snapshot.',
          parameters: {
            selector: { type: 'string', description: 'Optional CSS selector to wait for.' },
            text: { type: 'string', description: 'Optional visible text substring to wait for.' },
            timeoutSeconds: { type: 'number', description: 'Max seconds to wait (1–20, default 8).' },
            snapshotMode: { type: 'string', enum: ['full', 'compact', 'none'], description: 'Snapshot mode after wait completes (defaults to compact to conserve context).' },
          },
          timeoutMs: 30_000,
          execute: (args, exec) => runBrowserAction('wait', args, exec, { mutating: false, askInStandard: false }),
        }),
        defineTool({
          ...common, name: 'browser_eval',
          description: 'Evaluate a JavaScript expression inside the active iOS in-app browser page to extract structured data (tables, JSON, metrics).',
          parameters: {
            script: { type: 'string', required: true, description: 'JavaScript expression or function body to evaluate in the page.' },
          },
          timeoutMs: 30_000,
          execute: (args, exec) => runBrowserAction('eval', args, exec, {
            mutating: true, askInStandard: true,
            summary: `允许 Bot 在内置浏览器当前页面执行数据提取脚本？\n${String(args?.script ?? '').slice(0, 240)}`,
          }),
        }),
        defineTool({
          ...common, name: 'browser_handoff',
          description: 'Pause automation and notify the user to take over the live iOS in-app browser manually (for example, to sign in, complete 2FA, or solve a verification gate). Always call this instead of attempting to bypass login or verification gates.',
          parameters: {
            reason: { type: 'string', required: true, description: 'Clear Chinese explanation of what the user needs to do in the browser.' },
          },
          timeoutMs: 15_000,
          execute: (args, exec) => runBrowserAction('handoff', args, exec, { mutating: false, askInStandard: false }),
        }),
      ]
    })(),
  ]
  const removers = definitions.map((definition) => context.tools.register(definition))
  context.effect(() => () => { unregisterFetch(); removers.reverse().forEach((remove) => remove()) }, 'dsbot-ios.nativeTools')
}

export default { name: 'dsbot-ios-native-tools', inject: ['tools', 'web', 'approval'], apply }
