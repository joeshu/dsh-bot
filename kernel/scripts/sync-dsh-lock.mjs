#!/usr/bin/env node
// Single-command DSH version alignment tool.
// Prevents Discussion #13730 / #13798 version drift by syncing every @deepseek-ai/dsh-*
// package in kernel/dsh.lock.json and kernel/package.json to the exact same version.
//
// Usage:
//   node scripts/sync-dsh-lock.mjs 0.2.2-rc.6
//   node scripts/sync-dsh-lock.mjs --check

import { readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const kernelDir = join(dirname(fileURLToPath(import.meta.url)), '..')
const lockPath = join(kernelDir, 'dsh.lock.json')
const pkgPath = join(kernelDir, 'package.json')

const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/

export function verifyAlignment(lock, pkg) {
  const target = lock.dshVersion
  const mismatches = []
  for (const name of lock.alignedPackages) {
    const actual = pkg.dependencies?.[name]
    if (actual !== target) {
      mismatches.push({ name, expected: target, actual: actual ?? '(missing)' })
    }
  }
  for (const [name, actual] of Object.entries(pkg.overrides ?? {})) {
    if (name.startsWith('@deepseek-ai/dsh') && actual !== target) {
      mismatches.push({ name: `overrides.${name}`, expected: target, actual })
    }
  }
  return { ok: mismatches.length === 0, target, mismatches }
}

export function syncVersion(targetVersion) {
  if (!SEMVER_RE.test(targetVersion)) {
    throw new Error(`Invalid DSH semver version: "${targetVersion}"`)
  }
  const lock = JSON.parse(readFileSync(lockPath, 'utf8'))
  const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'))

  const runtimeFiles = runtimeManifests.map(path => {
    const file = join(kernelDir, path)
    const manifest = JSON.parse(readFileSync(file, 'utf8'))
    for (const name of Object.keys(manifest.dependencies)) {
      if (name.startsWith('@deepseek-ai/dsh-')) manifest.dependencies[name] = targetVersion
    }
    return { file, manifest }
  })
  lock.dshVersion = targetVersion
  pkg.dependencies ??= {}
  for (const name of lock.alignedPackages) {
    pkg.dependencies[name] = targetVersion
  }
  pkg.overrides ??= {}
  for (const key of Object.keys(pkg.overrides)) {
    if (key.startsWith('@deepseek-ai/dsh')) {
      pkg.overrides[key] = targetVersion
    }
  }

  writeFileSync(lockPath, `${JSON.stringify(lock, null, 2)}\n`, 'utf8')
  writeFileSync(pkgPath, `${JSON.stringify(pkg, null, 2)}\n`, 'utf8')
  for (const { file, manifest } of runtimeFiles) {
    writeFileSync(file, JSON.stringify(manifest, null, 2) + '\n')
  }
  return { targetVersion, alignedCount: lock.alignedPackages.length }
}

const runtimeManifests = [
  'runtime/package.json',
  'runtime/ios-host-package/package.json',
  'runtime/ios-profile-package/package.json',
]

function runtimeMismatches(version) {
  const mismatches = []
  for (const path of runtimeManifests) {
    const manifest = JSON.parse(readFileSync(join(kernelDir, path), 'utf8'))
    for (const [name, actual] of Object.entries(manifest.dependencies)) {
      if (name.startsWith('@deepseek-ai/dsh-') && actual !== version) {
        mismatches.push({ name: path + ' ' + name, expected: version, actual })
      }
    }
  }
  const packages = JSON.parse(readFileSync(join(kernelDir, 'runtime/package-lock.json'), 'utf8')).packages
  for (const [path, info] of Object.entries(packages)) {
    if (path.includes('node_modules/@deepseek-ai/dsh-') && info.version !== version) {
      mismatches.push({ name: path, expected: version, actual: info.version })
    }
  }
  return mismatches
}

async function preflight(version) {
  if (!SEMVER_RE.test(version)) throw new Error('Expected an exact DSH version')
  const http = await import('node:http')
  http.setGlobalProxyFromEnv?.()
  const sources = new Map()
  for (const path of ['package.json', ...runtimeManifests]) {
    const manifest = JSON.parse(readFileSync(join(kernelDir, path), 'utf8'))
    for (const name of Object.keys({ ...manifest.dependencies, ...manifest.overrides })) {
      if (!name.startsWith('@deepseek-ai/dsh')) continue
      if (!sources.has(name)) sources.set(name, [])
      sources.get(name).push(path)
    }
  }
  const names = [...sources.keys()]
  let failures = 0
  for (let i = 0; i < names.length; i += 8) {
    await Promise.all(names.slice(i, i + 8).map(async name => {
      const response = await fetch('https://registry.npmjs.org/' + encodeURIComponent(name) + '/' + version,
        { method: 'HEAD', signal: AbortSignal.timeout(15000) })
      if (!response.ok) {
        console.error(name + '@' + version, 'HTTP', response.status, sources.get(name).join(', '))
        failures++
      }
    }))
  }
  if (failures) process.exitCode = 1
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const arg = process.argv[2]
  if (arg === '--preflight') {
    await preflight(process.argv[3])
  } else if (!arg || arg === '--check') {
    const lock = JSON.parse(readFileSync(lockPath, 'utf8'))
    const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'))
    const result = verifyAlignment(lock, pkg)
    result.mismatches.push(...runtimeMismatches(result.target))
    if (result.mismatches.length) {
      console.error(`DSH alignment check FAILED (target ${result.target}):`)
      for (const m of result.mismatches) {
        console.error(`  - ${m.name}: expected ${m.expected}, got ${m.actual}`)
      }
      process.exit(1)
    }
    console.log(`DSH alignment OK: ${lock.alignedPackages.length} packages locked at ${result.target}`)
  } else {
    await preflight(arg)
    if (process.exitCode) process.exit(process.exitCode)
    const res = syncVersion(arg)
    console.log(`Synced ${res.alignedCount} DSH packages to ${res.targetVersion}`)
  }
}
