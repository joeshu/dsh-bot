#!/usr/bin/env node
/**
 * Smoke test: v4 two-stage boot of dsh-ios-entry.mjs (offline, no LLM).
 *
 * Boots the STAGED runtime (ios/Sources/Resources/DSHRuntime/dsh-ios-entry.mjs),
 * not the source-tree entry: the ios-host-package files use `../../../` imports
 * that only resolve in the staged layout (DSHRuntime/node_modules/@dsbot/
 * dsh-ios-host/ -> DSHRuntime/), and the staged copy also carries the iOS
 * platform patch for dsh-app-boot. Stage first with:
 *   python3 scripts/prepare-dsh-runtime.py
 * Pass --entry <path> to boot a different entry instead (e.g. the source-tree
 * entry for quick iteration; note its ios-host-package imports do not resolve
 * there, so boot will fail at the session-persistence row).
 *
 * Spawns the real entry as a child process with a temp workspace and a fake
 * Swift IPC peer (a pipe on fd 3 speaking the length-prefixed JSON-RPC
 * protocol), then verifies:
 *   1. The runtime boots and signals `runtime.ready` without crashing.
 *   2. `agent.info` reports bootLifecycle 'v4-two-stage'.
 *   3. `agent.presets.list` returns all 4 modes (standard / creator /
 *      minimal / ptc-python) and none of them is broken.
 *   4. `session.tools.stats` shows the v4 core ready with all 6 hydrator
 *      keys registered (nothing hydrated yet at boot).
 *   5. `session.ensureWebReady` creates a minimal session (agent create +
 *      preset mount + persistence flush, NO LLM call).
 *   6. The agent/created hook hydrates the session preset on demand
 *      (hydratedKeys gains the default preset key after session creation).
 *   7. `session.list` shows the created session; `runtime.health` answers.
 *
 * Pass standard (offline): boot does not crash, presets are available,
 * a minimal session can be created. No network calls are made or faked.
 *
 * Usage: node scripts/smoke-v4-boot.mjs [--workspace <dir>] [--timeout-ms <n>]
 * Exit code 0 = all checks pass, 1 = any check fails.
 */
import { spawn } from 'node:child_process'
import { existsSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { IPCRpcEndpoint } from '../kernel/runtime/ipc-protocol.mjs'

const __dirname = dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = resolve(__dirname, '..')
const STAGED_ENTRY = join(REPO_ROOT, 'ios', 'Sources', 'Resources', 'DSHRuntime', 'dsh-ios-entry.mjs')

const args = process.argv.slice(2)
const entryArg = args[args.indexOf('--entry') + 1]
const workspaceArg = args[args.indexOf('--workspace') + 1]
const timeoutMs = Number(args[args.indexOf('--timeout-ms') + 1]) || 120_000

const ENTRY = entryArg ? resolve(entryArg) : STAGED_ENTRY
if (!existsSync(ENTRY)) {
  console.error(`SMOKE ABORT: entry not found: ${ENTRY}`)
  if (!entryArg) console.error('Stage the runtime first: python3 scripts/prepare-dsh-runtime.py')
  process.exit(1)
}

const workspace = workspaceArg ? resolve(workspaceArg) : mkdtempSync(join(tmpdir(), 'dsbot-smoke-v4-'))
const ownWorkspace = !workspaceArg
// The SQLite session-persistence module reads --database from process.argv at
// import time and throws without it (see sqlite-session-persistence.mjs).
// This matches the canonical Python smoke (scripts/smoke-dsh-runtime.py).
const database = join(workspace, 'sessions.sqlite')
const results = []
function check(name, ok, detail = '') {
  results.push({ name, ok, detail })
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? ` — ${detail}` : ''}`)
  return ok
}
function fail(message) {
  console.error(`SMOKE ABORT: ${message}`)
  process.exitCode = 1
}

const t0 = Date.now()
const child = spawn(process.execPath, [
  // Match the production launch flags (NodeRuntimeTransport.swift): the staged
  // dsh-app-boot uses the requireBuiltin shim only with --expose-internals,
  // and the staged runtime excludes *.node binaries, so without this flag boot
  // fails loading node-addon-require-builtin.
  '--no-warnings', '--expose-internals',
  ENTRY,
  '--ipc-fd=3',
  `--workspace=${workspace}`,
  `--database=${database}`,
  '--api-base=http://127.0.0.1:1',
], {
  stdio: ['ignore', 'pipe', 'pipe', 'pipe'],
  cwd: workspace,
  env: { ...process.env, DSH_TELEMETRY_DISABLED: '1' },
})
let childStderr = ''
child.stderr.on('data', (chunk) => { childStderr += chunk.toString('utf8') })
child.on('error', (error) => fail(`child spawn failed: ${error.message}`))
child.on('exit', (code, signal) => {
  if (code !== 0 && code !== null) {
    console.error(`--- child stderr (last 3000 chars) ---\n${childStderr.slice(-3000)}`)
  }
  if (!finished) fail(`child exited early (code=${code} signal=${signal}) before smoke checks completed`)
})

const peerSocket = child.stdio[3]
const rpc = new IPCRpcEndpoint(peerSocket)
let readyAtMs = null
rpc.handle('runtime.ready', async (params) => {
  readyAtMs = Date.now() - t0
  return {}
})
// Honest "no key" answers, matching the canonical Python smoke
// (scripts/smoke-dsh-runtime.py): the offline smoke has no DeepSeek API key.
// An empty value means "not configured"; the entry must NOT treat a missing
// key as a boot failure (LLM calls fail cleanly later with "no API key").
rpc.handle('credential.resolve', async () => ({ value: '' }))
rpc.handle('credential.describe', async () => ({ configured: false }))
rpc.onNotification((method, params) => {
  console.log(`  (notification from entry: ${method})`)
})
// IPCRpcEndpoint answers -32601 for any other request method; if boot needs
// a host method this peer does not implement, the entry will fail loudly
// and the stderr dump below will show which method was missing.

let finished = false
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

async function withTimeout(promise, ms, label) {
  let timer
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`timeout after ${ms}ms: ${label}`)), ms) }),
    ])
  } finally {
    clearTimeout(timer)
  }
}

async function main() {
  console.log(`workspace: ${workspace}`)
  console.log(`entry: ${ENTRY}`)
  // 1. Wait for runtime.ready (the entry sends it as a request).
  try {
    await withTimeout(
      new Promise((resolve, reject) => {
        const iv = setInterval(() => {
          if (readyAtMs !== null) { clearInterval(iv); resolve() }
        }, 100)
        setTimeout(() => { clearInterval(iv); reject(new Error('runtime.ready never arrived')) }, timeoutMs)
      }),
      timeoutMs,
      'runtime.ready',
    )
  } catch (error) {
    check('boot signals runtime.ready', false, error.message)
    console.error(`--- child stderr (last 5000 chars) ---\n${childStderr.slice(-5000)}`)
    throw error
  }
  check('boot signals runtime.ready', true, `${readyAtMs}ms from spawn`)

  // 2. agent.info reports the v4 two-stage lifecycle.
  const info = await withTimeout(rpc.request('agent.info', {}, 30_000), 30_000, 'agent.info')
  check('agent.info bootLifecycle is v4-two-stage', info?.bootLifecycle === 'v4-two-stage', `bootLifecycle=${info?.bootLifecycle}`)
  check('agent.info reports DSH 0.2.3-alpha.2', info?.dshVersion === '0.2.3-alpha.2', `dshVersion=${info?.dshVersion}`)

  // 3. All 4 presets are listed and not broken. The creator mode's preset id
  // is "cordis" in DSH 0.2.3-alpha.2 (the agent-preset-creator row mounts
  // @deepseek-ai/dsh-agent-preset with config id "cordis"); the user-facing
  // name is still creator / 创造模式.
  const presetsRes = await withTimeout(rpc.request('agent.presets.list', {}, 30_000), 30_000, 'agent.presets.list')
  const presets = presetsRes?.presets ?? []
  const byId = new Map(presets.map((p) => [p.id, p]))
  console.log(`  presets: ${presets.map((p) => `${p.id}${p.broken ? '(BROKEN: ' + p.broken + ')' : ''}`).join(', ')} (default=${presetsRes?.defaultId})`)
  for (const [mode, presetId] of [['standard', 'standard'], ['creator', 'cordis'], ['minimal', 'minimal'], ['ptc-python', 'ptc-python']]) {
    const rec = byId.get(presetId)
    check(`preset "${mode}" (${presetId}) is listed and not broken`, Boolean(rec) && !rec.broken, rec ? (rec.broken ? `broken: ${rec.broken}` : 'ok') : 'missing from list')
  }

  // 4. v4 stats: core ready, all 6 hydrator keys registered, nothing hydrated yet.
  const stats0 = await withTimeout(rpc.request('session.tools.stats', {}, 30_000), 30_000, 'session.tools.stats')
  check('v4 hydrator coreReady is true', stats0?.hydrator?.coreReady === true, JSON.stringify(stats0?.hydrator))
  const registered = stats0?.hydrator?.registeredKeys ?? []
  for (const key of ['preset:standard', 'preset:creator', 'preset:minimal', 'preset:ptc-python', 'preset:redteam', 'engine:ish-rootfs']) {
    check(`hydrator key "${key}" is registered`, registered.includes(key), `registered=${registered.join(',')}`)
  }
  check('nothing hydrated at boot (lazy)', (stats0?.hydrator?.hydratedKeys ?? []).length === 0, `hydrated=${(stats0?.hydrator?.hydratedKeys ?? []).join(',')}`)

  // 5. Create a minimal session (agent create + preset mount + flush, no LLM).
  const sessionId = 'smoke-v4-test'
  const ensured = await withTimeout(
    rpc.request('session.ensureWebReady', { sessionId, title: 'v4 smoke' }, 60_000),
    60_000,
    'session.ensureWebReady',
  )
  check('session.ensureWebReady creates a minimal session', ensured !== undefined && ensured !== null, JSON.stringify(ensured)?.slice(0, 200))

  // 6. The agent/created hook hydrates the default preset on demand.
  const defaultKey = {
    standard: 'preset:standard',
    creator: 'preset:creator',
    minimal: 'preset:minimal',
    'ptc-python': 'preset:ptc-python',
    redteam: 'preset:redteam',
    cordis: 'preset:standard',
  }[presetsRes?.defaultId] ?? 'preset:standard'
  let hydrated = []
  for (let attempt = 0; attempt < 10; attempt += 1) {
    const stats = await rpc.request('session.tools.stats', {}, 30_000)
    hydrated = stats?.hydrator?.hydratedKeys ?? []
    if (hydrated.includes(defaultKey)) break
    await sleep(500)
  }
  check(`preset "${defaultKey}" hydrated on session creation`, hydrated.includes(defaultKey), `hydrated=${hydrated.join(',')}`)

  // 7. Session is listed; health answers.
  const list = await withTimeout(rpc.request('session.list', {}, 30_000), 30_000, 'session.list')
  const sessions = Array.isArray(list) ? list : (list?.sessions ?? list?.items ?? [])
  const found = sessions.some((s) => String(s?.id ?? s?.sessionId ?? '').includes(sessionId))
  check('session.list shows the created session', found, `sessions=${JSON.stringify(sessions).slice(0, 300)}`)
  const health = await withTimeout(rpc.request('runtime.health', {}, 30_000), 30_000, 'runtime.health')
  check('runtime.health answers', health !== undefined && health !== null, JSON.stringify(health)?.slice(0, 200))

  finished = true
  const failed = results.filter((r) => !r.ok)
  console.log(`\n${results.length - failed.length}/${results.length} checks passed (ready in ${readyAtMs}ms)`)
  process.exitCode = failed.length ? 1 : 0
}

main()
  .catch((error) => {
    if (!finished) {
      console.error(`SMOKE ERROR: ${error?.message ?? String(error)}`)
      process.exitCode = 1
    }
  })
  .finally(() => {
    finished = true
    try { rpc.close() } catch {}
    try { child.kill('SIGTERM') } catch {}
    setTimeout(() => {
      try { child.kill('SIGKILL') } catch {}
      if (ownWorkspace) {
        try { rmSync(workspace, { recursive: true, force: true }) } catch {}
      }
      process.exit(process.exitCode ?? 0)
    }, 3000).unref()
  })
