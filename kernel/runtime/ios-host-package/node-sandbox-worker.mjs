import fs from 'node:fs'
import path from 'node:path'
import util from 'node:util'
import { stripTypeScriptTypes } from 'node:module'
import { DatabaseSync } from 'node:sqlite'
import { parentPort, workerData } from 'node:worker_threads'

const {
  code = '',
  language = 'js',
  workspaceDir = '',
  readOnly = false,
  allowNetwork = false,
  maxOutputChars = 48_000,
} = workerData ?? {}

// 1. Harden process surface so untrusted/generated scripts cannot kill the host iOS app
//    or leak host API keys.
const safeEnv = {
  NODE_ENV: process.env.NODE_ENV || 'production',
  TZ: process.env.TZ || 'UTC',
  LANG: process.env.LANG || 'C.UTF-8',
  DSH_WORKSPACE: workspaceDir,
  WORKSPACE: workspaceDir,
  ...(allowNetwork
    ? Object.fromEntries(
        ['http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'no_proxy', 'NO_PROXY', 'NODE_EXTRA_CA_CERTS']
          .filter((k) => typeof process.env[k] === 'string' && process.env[k])
          .map((k) => [k, process.env[k]]),
      )
    : {}),
}
for (const key of Object.keys(process.env)) {
  if (!(key in safeEnv)) {
    try { delete process.env[key] } catch {}
  }
}
Object.assign(process.env, safeEnv)

const blockedProcessError = (name) => () => {
  throw new Error(`process.${name}() is disabled inside the Node.js sandbox worker.`)
}
for (const fn of ['exit', 'kill', 'abort', 'dlopen', 'chdir', 'umask', 'setuid', 'setgid']) {
  try {
    Object.defineProperty(process, fn, { value: blockedProcessError(fn), configurable: false, writable: false })
  } catch {}
}

if (!allowNetwork) {
  try {
    Object.defineProperty(globalThis, 'fetch', {
      value: () => Promise.reject(new Error('Network fetch() is disabled in offline node_exec mode. Pass allowNetwork: true (requires approval) or use web_fetch.')),
      configurable: false,
      writable: false,
    })
  } catch {}
} else if (typeof globalThis.fetch === 'function') {
  const nativeFetch = globalThis.fetch.bind(globalThis)
  try {
    Object.defineProperty(globalThis, 'fetch', {
      value: async (...args) => {
        try {
          return await nativeFetch(...args)
        } catch (err) {
          const causeMsg = err?.cause?.code || err?.cause?.message || ''
          const detail = causeMsg ? ` (${causeMsg})` : ''
          throw new Error(
            `${err?.message || 'fetch failed'}${detail}. Hint: on iOS behind a local MITM proxy (e.g. 198.18.x.x), Node Worker fetch may fail TLS/proxy checks — prefer web_fetch or python_exec(insecureTls: true) / dsbot_toolkit.http_request.`,
          )
        }
      },
      configurable: false,
      writable: false,
    })
  } catch {}
}

// 2. Scoped workspace filesystem helper (strictly jailed to files/ directory)
const resolvedRoot = workspaceDir ? path.resolve(workspaceDir) : ''
const realRoot = resolvedRoot && fs.existsSync(resolvedRoot) ? fs.realpathSync(resolvedRoot) : resolvedRoot

function resolveWorkspacePath(relPath = '.') {
  if (!realRoot) throw new Error('Workspace directory is unavailable.')
  const raw = String(relPath ?? '.').trim() || '.'
  const cleaned = raw.startsWith('files/') ? raw.slice('files/'.length) : raw
  if (path.isAbsolute(cleaned) || cleaned.includes('\u0000')) {
    throw new Error(`Workspace path must be relative to files/: ${raw}`)
  }
  const candidate = path.resolve(realRoot, cleaned)
  if (candidate !== realRoot && !candidate.startsWith(realRoot + path.sep)) {
    throw new Error(`Path escapes workspace files/ sandbox: ${raw}`)
  }
  if (fs.existsSync(candidate)) {
    const realTarget = fs.realpathSync(candidate)
    if (realTarget !== realRoot && !realTarget.startsWith(realRoot + path.sep)) {
      throw new Error(`Symlink escapes workspace files/ sandbox: ${raw}`)
    }
  }
  return candidate
}

function assertWritable() {
  if (readOnly) throw new Error('Workspace writes are disabled in read-only mode.')
}

const workspace = Object.freeze({
  root: realRoot,
  resolve: resolveWorkspacePath,
  exists: (p) => fs.existsSync(resolveWorkspacePath(p)),
  stat: (p) => {
    const st = fs.statSync(resolveWorkspacePath(p))
    return { size: st.size, mtimeMs: st.mtimeMs, isFile: st.isFile(), isDirectory: st.isDirectory() }
  },
  list: (dir = '.') => {
    const target = resolveWorkspacePath(dir)
    return fs.readdirSync(target, { withFileTypes: true }).map((e) => ({
      name: e.name,
      type: e.isDirectory() ? 'dir' : 'file',
    }))
  },
  read: (p, encoding = 'utf8') => fs.readFileSync(resolveWorkspacePath(p), encoding),
  readText: (p, encoding = 'utf8') => fs.readFileSync(resolveWorkspacePath(p), encoding),
  readBytes: (p) => fs.readFileSync(resolveWorkspacePath(p)),
  readJSON: (p) => JSON.parse(fs.readFileSync(resolveWorkspacePath(p), 'utf8')),
  mkdir: (p) => {
    assertWritable()
    fs.mkdirSync(resolveWorkspacePath(p), { recursive: true })
  },
  write: (p, data) => {
    if (Buffer.isBuffer(data) || data instanceof Uint8Array) return workspace.writeBytes(p, data)
    if (data !== null && typeof data === 'object') return workspace.writeJSON(p, data)
    return workspace.writeText(p, data)
  },
  writeText: (p, content) => {
    assertWritable()
    const target = resolveWorkspacePath(p)
    fs.mkdirSync(path.dirname(target), { recursive: true })
    fs.writeFileSync(target, String(content ?? ''), 'utf8')
    return `files/${path.relative(realRoot, target).split(path.sep).join('/')}`
  },
  append: (p, content) => {
    assertWritable()
    const target = resolveWorkspacePath(p)
    fs.mkdirSync(path.dirname(target), { recursive: true })
    fs.appendFileSync(target, String(content ?? ''), 'utf8')
    return `files/${path.relative(realRoot, target).split(path.sep).join('/')}`
  },
  writeBytes: (p, buf) => {
    assertWritable()
    const target = resolveWorkspacePath(p)
    fs.mkdirSync(path.dirname(target), { recursive: true })
    fs.writeFileSync(target, Buffer.isBuffer(buf) ? buf : Buffer.from(buf))
    return `files/${path.relative(realRoot, target).split(path.sep).join('/')}`
  },
  writeJSON: (p, value, indent = 2) => {
    return workspace.writeText(p, JSON.stringify(value, null, indent))
  },
  remove: (p) => {
    assertWritable()
    const target = resolveWorkspacePath(p)
    if (target === realRoot) throw new Error('Cannot remove workspace root.')
    fs.rmSync(target, { recursive: true, force: true })
  },
})

function openSQLite(dbPath = ':memory:') {
  if (dbPath === ':memory:') return new DatabaseSync(':memory:')
  const target = resolveWorkspacePath(dbPath)
  if (readOnly) return new DatabaseSync(target, { readOnly: true })
  fs.mkdirSync(path.dirname(target), { recursive: true })
  return new DatabaseSync(target)
}

// 3. Output capture with live streaming chunks
let totalChars = 0
let truncated = false
const outputParts = []

function appendChunk(channel, text) {
  if (!text) return
  if (totalChars >= maxOutputChars) {
    truncated = true
    return
  }
  const remaining = maxOutputChars - totalChars
  const slice = text.length > remaining ? text.slice(0, remaining) : text
  if (text.length > remaining) truncated = true
  totalChars += slice.length
  outputParts.push(slice)
  parentPort?.postMessage({ type: 'chunk', channel, text: slice })
}

function formatArgs(args) {
  return args.map((a) => (typeof a === 'string' ? a : util.inspect(a, { depth: 4, maxArrayLength: 100, breakLength: 100 }))).join(' ')
}

const sandboxConsole = {
  log: (...args) => appendChunk('stdout', `${formatArgs(args)}\n`),
  info: (...args) => appendChunk('stdout', `${formatArgs(args)}\n`),
  debug: (...args) => appendChunk('stdout', `${formatArgs(args)}\n`),
  warn: (...args) => appendChunk('stderr', `[warn] ${formatArgs(args)}\n`),
  error: (...args) => appendChunk('stderr', `[error] ${formatArgs(args)}\n`),
  table: (data) => appendChunk('stdout', `${util.inspect(data, { depth: 4, maxArrayLength: 100 })}\n`),
}

// 4. Rewrite simple top-level ESM imports into dynamic `await import(...)`, transpile TS, & run async script
function rewriteTopLevelImports(source) {
  return String(source ?? '')
    .replace(/^\s*import\s+\*\s+as\s+([A-Za-z_$][\w$]*)\s+from\s+(['"][^'"]+['"])\s*;?/gm, 'const $1 = await import($2);')
    .replace(/^\s*import\s+(\{[^}]+\})\s+from\s+(['"][^'"]+['"])\s*;?/gm, 'const $1 = await import($2);')
    .replace(/^\s*import\s+([A-Za-z_$][\w$]*)\s+from\s+(['"][^'"]+['"])\s*;?/gm, 'const { default: $1 } = await import($2);')
}

async function run() {
  let executableCode = rewriteTopLevelImports(code)
  if (language === 'ts' || language === 'typescript') {
    if (typeof stripTypeScriptTypes !== 'function') {
      throw new Error('Node 24 stripTypeScriptTypes is unavailable in this runtime.')
    }
    const wrapped = `async function __dsbot_ts_main() {\n${executableCode}\n}\n`
    const stripped = stripTypeScriptTypes(wrapped, { mode: 'strip' })
    executableCode = `${stripped}\nreturn await __dsbot_ts_main();`
  }

  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor
  const buildFn = (body) => new AsyncFunction(
    'console',
    'workspace',
    'openSQLite',
    'DatabaseSync',
    'crypto',
    'Buffer',
    'URL',
    'TextEncoder',
    'TextDecoder',
    '"use strict";\n' + body
  )
  let fn
  const trimmedCode = executableCode.trim()
  if (
    trimmedCode
    && !trimmedCode.includes('\n')
    && !/\breturn\b/.test(trimmedCode)
    && !/\b(const|let|var|function|class|for|while|if|switch|try|throw)\b/.test(trimmedCode)
  ) {
    try {
      fn = buildFn(`return (${trimmedCode.replace(/;\s*$/, '')});`)
    } catch {
      fn = buildFn(executableCode)
    }
  } else {
    fn = buildFn(executableCode)
  }

  const returnValue = await fn(
    sandboxConsole,
    workspace,
    openSQLite,
    DatabaseSync,
    globalThis.crypto,
    Buffer,
    URL,
    TextEncoder,
    TextDecoder
  )

  if (returnValue !== undefined) {
    const rendered = typeof returnValue === 'string'
      ? returnValue
      : util.inspect(returnValue, { depth: 5, maxArrayLength: 100, breakLength: 100 })
    appendChunk('stdout', `${rendered}\n`)
  }

  let finalOutput = outputParts.join('')
  if (truncated) {
    finalOutput += `\n[输出已截断至 ${maxOutputChars.toLocaleString()} 字符]`
  }
  parentPort?.postMessage({ type: 'completed', output: finalOutput || '(无输出)' })
}

run().catch((err) => {
  const stack = err?.stack || err?.message || String(err)
  parentPort?.postMessage({
    type: 'completed',
    output: outputParts.join(''),
    error: { message: stack },
  })
})
