import test from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

import { adaptPurgeSafeCoreForIOS } from '../runtime/ios-plugin-manager.mjs'

const MARKER = 'DSBOT_IOS_WRITABLE_AI_BASE_V1'

const SAMPLE_TOOLS_JS = `import { createRequire } from 'node:module'
function loadDefineTool() {
  const candidates = []
  for (const c of candidates) {
    try { return createRequire(c)('@deepseek-ai/dsh-tools').defineTool } catch {}
  }
  throw new Error('dsh-purge-safe/redteam/tools: cannot resolve @deepseek-ai/dsh-tools from host')
}
export { loadDefineTool }
`

function makeFakeBundle(rootDir, name, { exportDefineTool = true } = {}) {
  const bundleDir = path.join(rootDir, name)
  const dshToolsDir = path.join(bundleDir, 'node_modules', '@deepseek-ai', 'dsh-tools')
  fs.mkdirSync(dshToolsDir, { recursive: true })
  const pkgPath = path.join(bundleDir, 'package.json')
  fs.writeFileSync(pkgPath, JSON.stringify({ name: `fake-${name}`, version: '1.0.0' }), 'utf8')
  fs.writeFileSync(
    path.join(dshToolsDir, 'package.json'),
    JSON.stringify({ name: '@deepseek-ai/dsh-tools', version: '0.2.3-alpha.2', main: 'index.cjs' }),
    'utf8',
  )
  const body = exportDefineTool
    ? 'module.exports = { defineTool: function defineTool(def) { return def } };\n'
    : 'module.exports = { defineTool: null };\n'
  fs.writeFileSync(path.join(dshToolsDir, 'index.cjs'), body, 'utf8')
  return pkgPath
}

function makeFakePlugin(rootDir, toolsContent = SAMPLE_TOOLS_JS) {
  const pluginDir = path.join(rootDir, 'plugin-dsh-purge-safe')
  const toolsDir = path.join(pluginDir, 'lib', 'redteam')
  fs.mkdirSync(toolsDir, { recursive: true })
  const toolsPath = path.join(toolsDir, 'tools.js')
  fs.writeFileSync(toolsPath, toolsContent, 'utf8')
  return { pluginDir, toolsPath }
}

test('T04-adapter (a): valid baked bundle path leaves tools.js byte-identical with zero warnings', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-t04-valid-'))
  try {
    const validBundlePkg = makeFakeBundle(tmp, 'bundle-2619')
    const { pluginDir, toolsPath } = makeFakePlugin(tmp)

    // First install bakes the valid bundle path and marker
    const firstWarnings = await adaptPurgeSafeCoreForIOS(pluginDir, validBundlePkg)
    assert.deepEqual(firstWarnings, [])
    const afterFirst = fs.readFileSync(toolsPath, 'utf8')
    assert.ok(afterFirst.includes(MARKER))
    assert.ok(afterFirst.includes(`const candidates = [${JSON.stringify(validBundlePkg)}]`))

    // Re-running with a different current path while baked path is still valid must NOT touch the file
    const anotherBundlePkg = makeFakeBundle(tmp, 'bundle-other')
    const mtimeBefore = fs.statSync(toolsPath).mtimeMs
    const secondWarnings = await adaptPurgeSafeCoreForIOS(pluginDir, anotherBundlePkg)
    assert.deepEqual(secondWarnings, [])
    assert.equal(fs.readFileSync(toolsPath, 'utf8'), afterFirst)
    assert.equal(fs.statSync(toolsPath).mtimeMs, mtimeBefore)
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
})

test('T04-adapter (b): stale baked bundle path after app upgrade is rewritten to current bundle path with warning', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-t04-stale-'))
  try {
    const staleOldPkg = path.join(tmp, 'nonexistent-old-container-uuid', 'DSHRuntime', 'package.json')
    const newBundlePkg = makeFakeBundle(tmp, 'bundle-new-uuid')
    const { pluginDir, toolsPath } = makeFakePlugin(tmp)

    // First install bakes the old container path
    const w1 = await adaptPurgeSafeCoreForIOS(pluginDir, staleOldPkg)
    assert.deepEqual(w1, [])
    const bakedOld = fs.readFileSync(toolsPath, 'utf8')
    assert.ok(bakedOld.includes(MARKER))
    assert.ok(bakedOld.includes(`const candidates = [${JSON.stringify(staleOldPkg)}]`))

    // Upgrade changes bundle container UUID -> old path no longer resolves -> must rewrite + warn
    const w2 = await adaptPurgeSafeCoreForIOS(pluginDir, newBundlePkg)
    assert.equal(w2.length, 1)
    assert.match(w2[0], /已过期|重写/)
    const rewritten = fs.readFileSync(toolsPath, 'utf8')
    assert.ok(rewritten.includes(MARKER), 'Marker must be preserved after rewrite')
    assert.ok(rewritten.includes(`const candidates = [${JSON.stringify(newBundlePkg)}]`))
    assert.ok(!rewritten.includes(staleOldPkg))

    // Subsequent run after rewrite validates cleanly with zero warnings
    const w3 = await adaptPurgeSafeCoreForIOS(pluginDir, newBundlePkg)
    assert.deepEqual(w3, [])
    assert.equal(fs.readFileSync(toolsPath, 'utf8'), rewritten)
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
})

test('T04-adapter (b2): baked bundle path whose dsh-tools does not export function defineTool is treated as invalid and rewritten', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-t04-badexport-'))
  try {
    const brokenBundlePkg = makeFakeBundle(tmp, 'bundle-broken', { exportDefineTool: false })
    const goodBundlePkg = makeFakeBundle(tmp, 'bundle-good', { exportDefineTool: true })
    const { pluginDir, toolsPath } = makeFakePlugin(tmp)

    await adaptPurgeSafeCoreForIOS(pluginDir, brokenBundlePkg)
    const w = await adaptPurgeSafeCoreForIOS(pluginDir, goodBundlePkg)
    assert.equal(w.length, 1)
    assert.match(w[0], /已过期|重写/)
    const rewritten = fs.readFileSync(toolsPath, 'utf8')
    assert.ok(rewritten.includes(`const candidates = [${JSON.stringify(goodBundlePkg)}]`))
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
})

test('T04-adapter (c): fail-closed when marker is present but candidates line is missing or unparseable', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dsbot-t04-failclosed-'))
  try {
    const validBundlePkg = makeFakeBundle(tmp, 'bundle-valid')
    const malformedCases = [
      `/* ${MARKER} */\nfunction loadDefineTool() { return null }\n`,
      `function loadDefineTool() {\n  /* ${MARKER} */\n  const candidates = []\n}\n`,
    ]
    for (let i = 0; i < malformedCases.length; i += 1) {
      const subDir = path.join(tmp, `case-${i}`)
      const { pluginDir, toolsPath } = makeFakePlugin(subDir, malformedCases[i])
      const before = fs.readFileSync(toolsPath, 'utf8')

      const warnings = await adaptPurgeSafeCoreForIOS(pluginDir, validBundlePkg)
      assert.equal(warnings.length, 1)
      assert.match(warnings[0], /无法解析|保持原文件不变/)
      const after = fs.readFileSync(toolsPath, 'utf8')
      assert.equal(after, before, 'File must remain completely untouched on fail-closed')
      assert.ok(after.includes(MARKER), 'Marker must never be removed on fail-closed')
    }
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
})
