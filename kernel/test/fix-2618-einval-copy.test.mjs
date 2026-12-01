import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import test from 'node:test'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

test('Fix2618-EINVAL-1: copyRegularFile falls back to readFile+writeFile on EINVAL and rethrows non-EINVAL errors', async () => {
  const pmSrc = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8')
  const fnMatch = pmSrc.match(/async function copyRegularFile\(src, dst, copyImpl = copyFile\) \{[\s\S]*?\n\}/)
  assert.ok(fnMatch, 'copyRegularFile helper must exist in ios-plugin-manager.mjs')

  const copyRegularFile = new Function(
    'copyFile', 'readFile', 'writeFile',
    `${fnMatch[0]}; return copyRegularFile`,
  )(null, readFile, writeFile)

  const dir = await mkdtemp(path.join(tmpdir(), 'dsbot-einval-copy-'))
  try {
    const src = path.join(dir, 'cordis.patch.yml')
    const dst = path.join(dir, 'cordis.patch.yml.out')
    const expected = '- insert:\n    - id: dsbot-smoke-bad\n      name: ./dsbot-smoke-bad.mjs\n'
    await writeFile(src, expected, 'utf8')

    // Simulated macOS copyfile EINVAL must succeed via readFile + writeFile fallback
    let copyCalled = 0
    await copyRegularFile(src, dst, async () => {
      copyCalled += 1
      const err = new Error('EINVAL: invalid argument, copyfile')
      err.code = 'EINVAL'
      throw err
    })
    assert.equal(copyCalled, 1)
    assert.equal(await readFile(dst, 'utf8'), expected)

    // Non-EINVAL errors (e.g. EACCES) must NOT be swallowed
    await assert.rejects(
      () => copyRegularFile(src, dst, async () => {
        const err = new Error('EACCES: permission denied')
        err.code = 'EACCES'
        throw err
      }),
      (err) => err?.code === 'EACCES',
    )
  } finally {
    await rm(dir, { recursive: true, force: true })
  }
})

test('Fix2618-EINVAL-2: livePluginStagingDirs registers before mkdir at all 4 staging sites and WORKSPACE is realpathed before PROFILE_DIR', () => {
  const pmSrc = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8')

  // All 4 staging sites must preserve livePluginStagingDirs add/delete and register BEFORE await mkdir
  const addMatches = [...pmSrc.matchAll(/livePluginStagingDirs\.add\((\w+)\)/g)]
  const delMatches = [...pmSrc.matchAll(/livePluginStagingDirs\.delete\((\w+)\)/g)]
  assert.equal(addMatches.length, 4, 'All 4 staging sites must register in livePluginStagingDirs')
  assert.equal(delMatches.length, 4, 'All 4 staging sites must unregister in finally')

  for (const m of addMatches) {
    const varName = m[1]
    const snippetAfter = pmSrc.slice(m.index, m.index + 120)
    assert.match(
      snippetAfter,
      new RegExp(`livePluginStagingDirs\\.add\\(${varName}\\)\\s*\\n\\s*try\\s*\\{\\s*\\n\\s*await mkdir\\(${varName}`),
      `Expected livePluginStagingDirs.add(${varName}) BEFORE await mkdir(${varName})`,
    )
  }

  // Both staging copy loops must use copyRegularFile (not raw copyFile)
  assert.ok(pmSrc.includes('await copyRegularFile(item.path, output)'))
  assert.ok(!pmSrc.includes('await copyFile(item.path, output)'))

  // dsh-ios-entry.mjs must canonicalize WORKSPACE via realpathSync before resolveProfileDir
  const entrySrc = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const realpathIdx = entrySrc.indexOf('WORKSPACE = realpathSync(WORKSPACE)')
  const profileDirIdx = entrySrc.indexOf('const PROFILE_DIR = resolveProfileDir(PROFILE, WORKSPACE)')
  assert.ok(realpathIdx > 0 && profileDirIdx > realpathIdx, 'WORKSPACE must be canonicalized with realpathSync before PROFILE_DIR')
})
