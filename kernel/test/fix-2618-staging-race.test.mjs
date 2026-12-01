import assert from 'node:assert/strict'
import { mkdir, mkdtemp, readdir, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { cleanupPendingPluginRemovals, livePluginStagingDirs } from '../runtime/ios-plugin-manager.mjs'

// Regression test for CI run 46541976258 (web-boot roster fix push
// a25f14a8): the smoke step "Smoke test DSH IPC and SQLite recovery"
// failed with ENOENT copying the fixture's cordis.patch.yml — the
// post-ready orphan cleanup (runPostReadyMaintenance, after runtime.ready)
// deleted the .ios-plugin-staging-<uuid> dir that plugins.install.local
// was writing into. The supervisor answers runtime.restart at ready, so
// the next install.local can start while Stage B cleanup is still
// running; the cleanup's regex matches ANY .ios-plugin-staging-* entry
// with no liveness check. Live installs register their staging dir in
// livePluginStagingDirs; the cleanup must skip registered dirs.
test('Fix2618-staging-race: post-ready orphan cleanup never deletes a staging dir a live install is writing into', async () => {
  const profileDir = await mkdtemp(join(tmpdir(), 'dsbot-staging-race-'))
  try {
    const live = join(profileDir, '.ios-plugin-staging-live')
    const orphan = join(profileDir, '.ios-plugin-staging-orphan')
    await mkdir(live)
    await mkdir(orphan)
    await writeFile(join(live, 'cordis.patch.yml'), '- insert: []\n')
    await writeFile(join(orphan, 'cordis.patch.yml'), '- insert: []\n')
    await writeFile(join(profileDir, 'cordis.patch.yml'), '- insert: []\n')

    livePluginStagingDirs.add(live)
    try {
      await cleanupPendingPluginRemovals(profileDir)
    } finally {
      livePluginStagingDirs.delete(live)
    }
    // Live staging dir survives; the orphan is removed; the profile patch is untouched.
    assert.deepEqual((await readdir(profileDir)).sort(), ['.ios-plugin-staging-live', 'cordis.patch.yml'])

    // Once the install finishes and unregisters, the next cleanup removes it.
    await cleanupPendingPluginRemovals(profileDir)
    assert.deepEqual(await readdir(profileDir), ['cordis.patch.yml'])
  } finally {
    await rm(profileDir, { recursive: true, force: true })
  }
})
