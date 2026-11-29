/**
 * Batch 3 — Feature 3: Plugin Developer Kit (Scaffold, In-App Smoke Test & Package Validator)
 *
 * Enables generating a pure-JS DSH/Cordis 4.2 plugin skeleton from a template,
 * running an in-app smoke test against a sandboxed mock Cordis context, and
 * producing a validated package manifest ready for future marketplace submission.
 */

import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import path from 'node:path'

const NAME_RE = /^(@[a-z0-9._-]+\/)?[a-z0-9][a-z0-9._-]{1,63}$/
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/

export function scaffoldPluginTemplate({ name, description = '', version = '0.1.0', tools = ['hello_tool'], outputDir = null } = {}) {
  const cleanName = String(name ?? '').trim().toLowerCase()
  if (!NAME_RE.test(cleanName)) {
    throw new Error(`Invalid plugin package name: ${JSON.stringify(name)}`)
  }
  if (!SEMVER_RE.test(String(version))) {
    throw new Error(`Invalid semver version: ${JSON.stringify(version)}`)
  }
  const cleanTools = (Array.isArray(tools) ? tools : [])
    .map((t) => String(t).trim().replace(/[^a-zA-Z0-9_-]/g, '_'))
    .filter(Boolean)
  if (cleanTools.length === 0) throw new Error('At least one tool name is required')

  const manifest = {
    name: cleanName,
    version,
    description: String(description || `${cleanName} DSH iOS pure-JS plugin`),
    type: 'module',
    main: './index.mjs',
    exports: { '.': './index.mjs' },
    peerDependencies: {
      '@deepseek-ai/cordis': '^4.2.0-alpha.2',
    },
    engines: {
      dsh: '0.2.3-alpha.2',
    },
    dsbot: {
      iosPureJs: true,
      tools: cleanTools,
    },
  }

  const toolRegs = cleanTools.map((tool) => `  ctx.tools?.register?.({
    name: ${JSON.stringify(tool)},
    description: ${JSON.stringify(`Tool ${tool} provided by ${cleanName}`)},
    defer_loading: true,
    input_schema: { type: 'object', properties: { input: { type: 'string' } } },
    async execute(args) {
      return { ok: true, tool: ${JSON.stringify(tool)}, echo: args?.input ?? '' }
    },
  })`).join('\n\n')

  const indexSource = `export const name = ${JSON.stringify(cleanName)}
export const inject = []

export function apply(ctx) {
${toolRegs}
}

export default { name, inject, apply }
`

  const files = {
    'package.json': JSON.stringify(manifest, null, 2) + '\n',
    'index.mjs': indexSource,
    'README.md': `# ${cleanName}\n\n${manifest.description}\n\nTools: ${cleanTools.join(', ')}\n`,
  }

  if (outputDir) {
    mkdirSync(outputDir, { recursive: true })
    for (const [rel, content] of Object.entries(files)) {
      writeFileSync(path.join(outputDir, rel), content, 'utf8')
    }
  }

  return { name: cleanName, version, tools: cleanTools, files, outputDir }
}

/**
 * Runs an in-app smoke test on a local plugin directory (checks package.json,
 * pure-JS purity, ESM exports, and simulates `apply(mockAgentCtx)`).
 */
export async function smokeTestLocalPlugin(pluginDir) {
  const pkgPath = path.join(pluginDir, 'package.json')
  const entryPath = path.join(pluginDir, 'index.mjs')
  const checks = []

  if (!existsSync(pkgPath)) {
    return { passed: false, checks: [{ name: 'manifest', ok: false, message: 'Missing package.json' }] }
  }
  const manifest = JSON.parse(readFileSync(pkgPath, 'utf8'))
  const validName = NAME_RE.test(manifest.name ?? '')
  checks.push({ name: 'package-name', ok: validName, message: validName ? manifest.name : 'Invalid package name' })

  const validVer = SEMVER_RE.test(manifest.version ?? '')
  checks.push({ name: 'semver', ok: validVer, message: validVer ? manifest.version : 'Invalid semver' })

  if (!existsSync(entryPath)) {
    checks.push({ name: 'entry-file', ok: false, message: 'Missing index.mjs' })
    return { passed: false, checks }
  }
  const src = readFileSync(entryPath, 'utf8')
  const noNativeRequire = !/\.node['"]|node-gyp|child_process/.test(src)
  checks.push({ name: 'ios-pure-js', ok: noNativeRequire, message: noNativeRequire ? 'Pure JS verified' : 'Disallowed native binary/child_process reference' })

  const registeredTools = []
  try {
    const mod = await import(`file://${entryPath}?t=${Date.now()}`)
    const plugin = mod.default ?? mod
    if (typeof plugin.apply !== 'function') {
      checks.push({ name: 'apply-export', ok: false, message: 'Missing apply(ctx) function' })
    } else {
      await plugin.apply({
        tools: {
          register(spec) { registeredTools.push(spec) },
        },
      })
      checks.push({ name: 'apply-smoke', ok: registeredTools.length > 0, message: `Registered ${registeredTools.length} tool(s)` })
    }
  } catch (err) {
    checks.push({ name: 'esm-import', ok: false, message: String(err?.message ?? err) })
  }

  return {
    passed: checks.every((c) => c.ok),
    registeredTools: registeredTools.map((t) => t.name),
    checks,
  }
}

/**
 * Validates & packages a local plugin into a release bundle payload with SHA-512 integrity.
 * Actual remote marketplace submission endpoint is intentionally left as a future hook.
 */
export function preparePluginReleasePackage(pluginDir) {
  const pkgPath = path.join(pluginDir, 'package.json')
  const entryPath = path.join(pluginDir, 'index.mjs')
  if (!existsSync(pkgPath) || !existsSync(entryPath)) {
    throw new Error('Plugin directory must contain package.json and index.mjs')
  }
  const manifest = JSON.parse(readFileSync(pkgPath, 'utf8'))
  if (!NAME_RE.test(manifest.name ?? '') || !SEMVER_RE.test(manifest.version ?? '')) {
    throw new Error('Plugin manifest failed name/semver validation')
  }
  const bundleObj = {
    manifest,
    files: {
      'package.json': readFileSync(pkgPath, 'utf8'),
      'index.mjs': readFileSync(entryPath, 'utf8'),
    },
    packagedAt: new Date().toISOString(),
  }
  const serialized = JSON.stringify(bundleObj, null, 2)
  const sha512 = `sha512-${createHash('sha512').update(serialized, 'utf8').digest('base64')}`
  return {
    name: manifest.name,
    version: manifest.version,
    integrity: sha512,
    byteCount: Buffer.byteLength(serialized, 'utf8'),
    marketplaceEndpoint: null, // Intentionally left blank until official publish API is wired
    bundleJSON: serialized,
  }
}
