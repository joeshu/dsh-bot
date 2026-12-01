import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import test from 'node:test'
import zlib from 'node:zlib'
import { fileURLToPath } from 'node:url'
import { executeIOSNodeSandbox, terminateAllActiveNodeWorkers } from '../runtime/ios-host-package/ios-node-tool.mjs'
import { extractPurePythonWheel } from '../runtime/ios-host-package/ios-python-pkg-tool.mjs'
import { dispatchTerminalJobChunk } from '../runtime/ios-host-package/ios-terminal-jobs.mjs'

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..')

function makeTestZip(entries) {
  const localParts = []
  const cdParts = []
  let offset = 0
  for (const { name, content, store = false } of entries) {
    const nameBuf = Buffer.from(name, 'utf8')
    const dataBuf = Buffer.isBuffer(content) ? content : Buffer.from(content, 'utf8')
    const compBuf = store ? dataBuf : zlib.deflateRawSync(dataBuf)
    const method = store ? 0 : 8

    const lh = Buffer.alloc(30)
    lh.writeUInt32LE(0x04034b50, 0)
    lh.writeUInt16LE(20, 4)
    lh.writeUInt16LE(method, 8)
    lh.writeUInt32LE(compBuf.length, 18)
    lh.writeUInt32LE(dataBuf.length, 22)
    lh.writeUInt16LE(nameBuf.length, 26)
    localParts.push(lh, nameBuf, compBuf)

    const cd = Buffer.alloc(46)
    cd.writeUInt32LE(0x02014b50, 0)
    cd.writeUInt16LE(20, 4)
    cd.writeUInt16LE(20, 6)
    cd.writeUInt16LE(method, 10)
    cd.writeUInt32LE(compBuf.length, 20)
    cd.writeUInt32LE(dataBuf.length, 24)
    cd.writeUInt16LE(nameBuf.length, 28)
    cd.writeUInt32LE(offset, 42)
    cdParts.push(cd, nameBuf)

    offset += lh.length + nameBuf.length + compBuf.length
  }
  const cdBuf = Buffer.concat(cdParts)
  const eocd = Buffer.alloc(22)
  eocd.writeUInt32LE(0x06054b50, 0)
  eocd.writeUInt16LE(entries.length, 8)
  eocd.writeUInt16LE(entries.length, 10)
  eocd.writeUInt32LE(cdBuf.length, 12)
  eocd.writeUInt32LE(offset, 16)
  return Buffer.concat([...localParts, cdBuf, eocd])
}

test('E3: node_exec executes JS, TypeScript (strip-types), node:sqlite, scoped workspace FS, and detects SVG artifacts', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-node-sandbox-'))
  try {
    // 1. TypeScript + workspace write + artifact detection
    const tsRes = await executeIOSNodeSandbox({
      workspaceDir: tmpDir,
      language: 'ts',
      code: `
        interface Point { x: number; y: number }
        const pts: Point[] = [{ x: 1, y: 10 }, { x: 2, y: 25 }]
        const sum: number = pts.reduce((acc, p) => acc + p.y, 0)
        workspace.writeText('charts/demo.svg', '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="40"><text x="4" y="20">35</text></svg>')
        console.log('sum=' + sum)
        return { total: sum, count: pts.length }
      `,
    })
    assert.match(tsRes.output, /sum=35/)
    assert.match(tsRes.output, /total:\s*35/)
    assert.match(tsRes.output, /files\/charts\/demo\.svg/)
    assert.equal(fs.existsSync(path.join(tmpDir, 'charts/demo.svg')), true)

    // 2. node:sqlite in-memory query
    const sqlRes = await executeIOSNodeSandbox({
      workspaceDir: tmpDir,
      code: `
        const db = openSQLite(':memory:')
        db.exec("CREATE TABLE items (name TEXT, price INT); INSERT INTO items VALUES ('a', 10), ('b', 22);")
        const row = db.prepare('SELECT SUM(price) AS total FROM items').get()
        db.close()
        return row.total
      `,
    })
    assert.match(sqlRes.output, /32/)
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }
})

test('E3: node_exec enforces security hardening (blocks process.exit, offline fetch, env secrets, path traversal)', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-node-hardening-'))
  const prevSecret = process.env.DEEPSEEK_API_KEY
  process.env.DEEPSEEK_API_KEY = 'sk-super-secret-should-not-leak'
  try {
    // Env secret stripped
    const envRes = await executeIOSNodeSandbox({
      workspaceDir: tmpDir,
      code: `return { leaked: process.env.DEEPSEEK_API_KEY ?? null, hasWs: Boolean(process.env.DSH_WORKSPACE) }`,
    })
    assert.match(envRes.output, /leaked:\s*null/)
    assert.match(envRes.output, /hasWs:\s*true/)

    // process.exit blocked
    await assert.rejects(
      () => executeIOSNodeSandbox({ workspaceDir: tmpDir, code: 'process.exit(1)' }),
      /process\.exit\(\) is disabled/
    )

    // fetch blocked offline
    await assert.rejects(
      () => executeIOSNodeSandbox({ workspaceDir: tmpDir, allowNetwork: false, code: 'await fetch("https://example.com")' }),
      /Network fetch\(\) is disabled/
    )

    // path traversal blocked
    await assert.rejects(
      () => executeIOSNodeSandbox({ workspaceDir: tmpDir, code: 'workspace.readText("../etc/passwd")' }),
      /escapes workspace/
    )
  } finally {
    if (prevSecret === undefined) delete process.env.DEEPSEEK_API_KEY
    else process.env.DEEPSEEK_API_KEY = prevSecret
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }
})

test('E3: terminateAllActiveNodeWorkers cleanly aborts running worker under Jetsam pressure', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-node-evict-'))
  try {
    const running = executeIOSNodeSandbox({
      workspaceDir: tmpDir,
      timeoutSeconds: 30,
      code: 'await new Promise((r) => setTimeout(r, 20_000))',
    })
    await new Promise((r) => setTimeout(r, 150))
    const killed = terminateAllActiveNodeWorkers('Jetsam critical')
    assert.equal(killed, 1)
    await assert.rejects(() => running, /Jetsam critical/)
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }
})

test('E2: extractPurePythonWheel extracts pure-Python wheels and blocks zip-slip and native binaries', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-whl-'))
  try {
    const validWhl = makeTestZip([
      { name: 'tiny_demo/__init__.py', content: 'ANSWER = 42\n' },
      { name: 'tiny_demo-1.0.0.dist-info/METADATA', content: 'Name: tiny-demo\nVersion: 1.0.0\n' },
    ])
    const extracted = extractPurePythonWheel(validWhl, tmpDir)
    assert.equal(extracted.length, 2)
    assert.equal(fs.readFileSync(path.join(tmpDir, 'tiny_demo/__init__.py'), 'utf8'), 'ANSWER = 42\n')

    const nativeWhl = makeTestZip([{ name: 'bad/_native.so', content: 'ELF' }])
    assert.throws(() => extractPurePythonWheel(nativeWhl, tmpDir), /Native binary/)

    const slipWhl = makeTestZip([{ name: '../escape.py', content: 'x=1' }])
    assert.throws(() => extractPurePythonWheel(slipWhl, tmpDir), /Unsafe wheel entry/)
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true })
  }
})

test('E1/E2/E4: source contracts for iSH tabs+sessions+streaming, Python C workspace+REPL+GC, SVG/HTML preview, and memory arbiter', () => {
  const pyC = fs.readFileSync(path.join(ROOT, 'ios/Sources/Runtime/EmbeddedPythonBridge.c'), 'utf8')
  const enabledPyC = pyC.split('#else')[0]
  assert.doesNotMatch(enabledPyC, /\(void\)workspace_dir;/)
  assert.match(pyC, /dsbot_execute_python_session/)
  assert.match(pyC, /dsbot_python_gc/)
  assert.match(pyC, /ast\.parse/)

  const ptySwift = fs.readFileSync(path.join(ROOT, 'ios/Sources/Runtime/ARM64GuestPTYCommandRunner.swift'), 'utf8')
  assert.match(ptySwift, /value != 0x09 && value != 0x0a/)
  assert.match(ptySwift, /public actor ARM64GuestPTYAgentSessions/)
  assert.match(ptySwift, /validateWorkspaceCwd/)
  assert.match(ptySwift, /onOutputChunk/)

  const previewSwift = fs.readFileSync(path.join(ROOT, 'ios/Sources/UI/FilePreviewSupport.swift'), 'utf8')
  assert.match(previewSwift, /case webPreview/)
  assert.match(previewSwift, /DSBotSandboxedWebPreviewView/)

  const arbiterSwift = fs.readFileSync(path.join(ROOT, 'ios/Sources/Runtime/TriEngineMemoryArbiter.swift'), 'utf8')
  assert.match(arbiterSwift, /case nativePython/)
  assert.match(arbiterSwift, /case jsSandboxWorker/)
  assert.match(arbiterSwift, /case gcNativePython/)
  assert.match(arbiterSwift, /case terminateJsSandboxWorkers/)

  const entryMjs = fs.readFileSync(path.join(ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  for (const tool of ['node_exec', 'node_job_start', 'python_pkg', 'terminal_session', 'terminal_job_start']) {
    assert.match(entryMjs, new RegExp(`'${tool}'`), `dsh-ios-entry.mjs should register ${tool}`)
  }
  assert.match(entryMjs, /rpc\.handle\('job\.chunk'/)
  assert.equal(dispatchTerminalJobChunk({ turnId: 'nonexistent', chunk: 'hi' }), false)
})
