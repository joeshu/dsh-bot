import test from 'node:test'
import assert from 'node:assert/strict'
import { closeSync, fstatSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { Worker } from 'node:worker_threads'

const here = dirname(fileURLToPath(import.meta.url))
const runtimeDir = join(here, '..', 'runtime')

test('crash hemostasis: ios-supervisor.mjs creates DSH engine Worker with trackUnmanagedFds: false', () => {
  const source = readFileSync(join(runtimeDir, 'ios-supervisor.mjs'), 'utf8')
  const workerCall = source.match(/new Worker\([\s\S]*?\n\s*\}\)/)
  assert.ok(workerCall, 'Expected new Worker(...) call in ios-supervisor.mjs')
  assert.match(workerCall[0], /trackUnmanagedFds:\s*false/, 'Worker must disable trackUnmanagedFds to prevent iOS EXC_GUARD GUARD_TYPE_FD on teardown')
  assert.match(workerCall[0], /resourceLimits:\s*\{[\s\S]*maxOldGenerationSizeMb/, 'Worker resourceLimits must remain intact')
  assert.match(source, /75_000/, '75s startup timeout safety net must remain intact')
  assert.match(source, /7_000/, '7s stop timeout must remain intact')
})

test('crash hemostasis: Worker with trackUnmanagedFds: false skips uv_fs_close on unmanaged raw fd at teardown', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'dsbot-fd-hemostasis-'))
  const probeFile = join(dir, 'probe.txt')
  writeFileSync(probeFile, 'probe', 'utf8')

  const runProbeWorker = (trackUnmanagedFds) => new Promise((resolve, reject) => {
    let leakedFd = null
    const worker = new Worker(
      `
      const fs = require('node:fs');
      const { parentPort, workerData } = require('node:worker_threads');
      const fd = fs.openSync(workerData.probeFile, 'r');
      parentPort.postMessage({ fd });
      `,
      {
        eval: true,
        workerData: { probeFile },
        trackUnmanagedFds,
      },
    )
    worker.on('message', (msg) => { leakedFd = msg.fd })
    worker.on('error', reject)
    worker.on('exit', (code) => resolve({ code, fd: leakedFd }))
  })

  let openFdToCleanup = null
  try {
    // With trackUnmanagedFds: false, Environment::RunCleanup() must NOT close the unmanaged fd.
    const untracked = await runProbeWorker(false)
    assert.equal(untracked.code, 0)
    assert.equal(typeof untracked.fd, 'number')
    openFdToCleanup = untracked.fd
    const stat = fstatSync(untracked.fd)
    assert.ok(stat.isFile(), 'Unmanaged fd should remain open after Worker exit when trackUnmanagedFds is false')
    closeSync(openFdToCleanup)
    openFdToCleanup = null

    // Contrast: with trackUnmanagedFds: true (Node default), Worker teardown closes the unmanaged fd.
    const tracked = await runProbeWorker(true)
    assert.equal(tracked.code, 0)
    assert.equal(typeof tracked.fd, 'number')
    assert.throws(
      () => fstatSync(tracked.fd),
      (err) => err && err.code === 'EBADF',
      'Default trackUnmanagedFds: true closes unmanaged fd during Worker teardown',
    )
  } finally {
    if (openFdToCleanup !== null) {
      try { closeSync(openFdToCleanup) } catch {}
    }
    rmSync(dir, { recursive: true, force: true })
  }
})
