/**
 * Durable Web-UI client roster audit & surgical self-heal for DS-Bot iOS profiles.
 *
 * Background:
 * - DS-Bot iOS boots `PROFILE = 'dsbot-ios'` with base bundle `@dsbot/dsh-ios-profile`
 *   (read live from the app bundle's `DSHRuntime/node_modules/@dsbot/dsh-ios-profile/cordis.patch.yml`,
 *   never copied into `PROFILE_DIR/cordis.patch.yml`), then layers `PROFILE_DIR/cordis.patch.yml`,
 *   `$DSH_HOME/cordis.patch.yml`, and runtime overlays on top.
 * - On upgrade or when a stale/custom profile patch is missing required client roster rows,
 *   `reconcileProfileWebRoster()` audits the effective roster and surgically appends ONLY the
 *   missing installed entries into the profile's `cordis.patch.yml` (reusing an existing top-level
 *   `- insert:` block rather than opening a duplicate one) without modifying, reordering, or
 *   dropping any other lines or approved patches.
 */

import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { randomUUID } from 'node:crypto'
import { dirname, join } from 'node:path'

/**
 * Required Web-UI client roster entries verified present in DSH 0.2.3-alpha.2 (`package-lock.json`).
 */
export const REQUIRED_WEB_ROSTER_ENTRIES = [
  { id: 'modules', name: '@deepseek-ai/dsh-client-modules' },
  { id: 'api-session-controller', name: '@deepseek-ai/dsh-api-session-controller' },
  { id: 'ui-renderer', name: '@deepseek-ai/dsh-client-ui-renderer' },
  { id: 'ui-layout', name: '@deepseek-ai/dsh-client-ui-layout' },
  { id: 'ui-session', name: '@deepseek-ai/dsh-client-ui-session' },
  { id: 'ui-session-status', name: '@deepseek-ai/dsh-client-ui-session-status' },
  { id: 'ui-session-panel', name: '@deepseek-ai/dsh-client-ui-session-panel' },
  { id: 'ui-plugin-manager', name: '@deepseek-ai/dsh-client-ui-plugin-manager' },
  { id: 'ui-chat', name: '@deepseek-ai/dsh-client-ui-chat' },
  { id: 'ui-sidebar', name: '@deepseek-ai/dsh-client-ui-sidebar' },
]

/**
 * Upstream DSH master client roster packages that are NOT in 0.2.3-alpha.2's lockfile,
 * healed automatically if a future DSH upgrade installs them into node_modules.
 */
export const OPTIONAL_UPSTREAM_ROSTER_ENTRIES = [
  { id: 'ui-slots', name: '@deepseek-ai/dsh-client-ui-slots' },
  { id: 'ui-primitives', name: '@deepseek-ai/dsh-client-ui-primitives' },
]

/**
 * Extract active `name:` package values from a Cordis patch YAML string (ignoring comment lines).
 */
export function parseActivePatchNames(yamlText) {
  const names = new Set()
  if (typeof yamlText !== 'string' || !yamlText) return names
  for (const rawLine of yamlText.split(/\r?\n/)) {
    const trimmed = rawLine.trim()
    if (!trimmed || trimmed.startsWith('#')) continue
    const match = trimmed.match(/^(?:-\s+)?name:\s*['"]?([^'"#\s]+)['"]?/)
    if (match?.[1]) names.add(match[1])
  }
  return names
}

function isPackageInstalled(pkgName, { installDir, profileDir }) {
  if (installDir && existsSync(join(installDir, 'node_modules', pkgName, 'package.json'))) return true
  if (profileDir && existsSync(join(profileDir, 'node_modules', pkgName, 'package.json'))) return true
  return false
}

function formatRosterItems(entries, itemIndent) {
  const propIndent = `${itemIndent}  `
  return entries.map((entry) => `${itemIndent}- id: ${entry.id}\n${propIndent}name: '${entry.name}'`).join('\n')
}

/**
 * Surgically append missing roster entries into a `cordis.patch.yml` string.
 *
 * Rules:
 * - If `missingEntries` is empty, returns `{ changed: false, content: existingYaml }` unchanged.
 * - If a top-level `- insert:` block already exists, appends into the end of that SAME block
 *   (matching its child item indentation) so we never create a second `- insert:` key.
 * - Never modifies, reorders, or deletes any existing line, comment, or user/plugin patch.
 */
export function appendMissingRosterEntriesToYaml(existingYaml, missingEntries) {
  const source = typeof existingYaml === 'string' ? existingYaml : ''
  if (!Array.isArray(missingEntries) || missingEntries.length === 0) {
    return { changed: false, content: source }
  }

  const trimmed = source.trim()
  if (!trimmed || trimmed === '[]') {
    const block = [
      '# Auto-repaired missing required Web-UI client roster entries',
      '- insert:',
      formatRosterItems(missingEntries, '    '),
      '',
    ].join('\n')
    return { changed: true, content: block }
  }

  const eol = source.includes('\r\n') ? '\r\n' : '\n'
  const lines = source.split(/\r?\n/)

  let insertHeaderIdx = -1
  for (let i = 0; i < lines.length; i += 1) {
    if (/^- insert:\s*(?:#.*)?$/.test(lines[i])) {
      insertHeaderIdx = i
    }
  }

  if (insertHeaderIdx !== -1) {
    let blockEndIdx = insertHeaderIdx + 1
    let detectedItemIndent = '    '
    while (blockEndIdx < lines.length) {
      const line = lines[blockEndIdx]
      const lineTrimmed = line.trim()
      if (lineTrimmed === '' || lineTrimmed.startsWith('#')) {
        blockEndIdx += 1
        continue
      }
      if (/^[^\s]/.test(line)) break
      const indentMatch = line.match(/^(\s+)-\s+id:/)
      if (indentMatch) detectedItemIndent = indentMatch[1]
      blockEndIdx += 1
    }

    let insertionIdx = blockEndIdx
    while (insertionIdx > insertHeaderIdx + 1 && lines[insertionIdx - 1].trim() === '') {
      insertionIdx -= 1
    }

    const appendedLines = formatRosterItems(missingEntries, detectedItemIndent).split('\n')
    const nextLines = [
      ...lines.slice(0, insertionIdx),
      ...appendedLines,
      ...lines.slice(insertionIdx),
    ]
    let nextContent = nextLines.join(eol)
    if (!nextContent.endsWith(eol)) nextContent += eol
    return { changed: true, content: nextContent }
  }

  const base = source.endsWith('\n') ? source : `${source}${eol}`
  const suffix = [
    '',
    '# Auto-repaired missing required Web-UI client roster entries',
    '- insert:',
    formatRosterItems(missingEntries, '    '),
    '',
  ].join(eol)
  return { changed: true, content: `${base}${suffix}` }
}

function atomicWritePatch(patchPath, content) {
  mkdirSync(dirname(patchPath), { recursive: true })
  const tempPath = `${patchPath}.${randomUUID()}.tmp`
  writeFileSync(tempPath, content, { encoding: 'utf8', mode: 0o600 })
  renameSync(tempPath, patchPath)
}

/**
 * Audit a live profile's effective Web-UI client roster and surgically heal `cordis.patch.yml`
 * if any required (installed) entries are missing.
 */
export function reconcileProfileWebRoster({
  profileDir,
  installDir = '',
  bundlePatchPath = '',
  requiredEntries = REQUIRED_WEB_ROSTER_ENTRIES,
  optionalEntries = OPTIONAL_UPSTREAM_ROSTER_ENTRIES,
  requireInstalled = true,
  patchPath = '',
} = {}) {
  const targetPatchPath = patchPath || (profileDir ? join(profileDir, 'cordis.patch.yml') : '')
  if (!targetPatchPath) {
    return { repaired: false, patchPath: '', added: [], alreadyPresent: [], skippedNotInstalled: [] }
  }

  const bundleText = bundlePatchPath && existsSync(bundlePatchPath)
    ? readFileSync(bundlePatchPath, 'utf8')
    : ''
  const profileText = existsSync(targetPatchPath)
    ? readFileSync(targetPatchPath, 'utf8')
    : ''

  const presentNames = new Set([
    ...parseActivePatchNames(bundleText),
    ...parseActivePatchNames(profileText),
  ])

  const hasNodeModules = Boolean(
    (installDir && existsSync(join(installDir, 'node_modules')))
    || (profileDir && existsSync(join(profileDir, 'node_modules'))),
  )

  const candidates = [...requiredEntries]
  for (const opt of optionalEntries) {
    if (isPackageInstalled(opt.name, { installDir, profileDir })) {
      candidates.push(opt)
    }
  }

  const missing = []
  const alreadyPresent = []
  const skippedNotInstalled = []

  for (const entry of candidates) {
    if (presentNames.has(entry.name)) {
      alreadyPresent.push(entry.name)
      continue
    }
    if (requireInstalled && hasNodeModules && !isPackageInstalled(entry.name, { installDir, profileDir })) {
      skippedNotInstalled.push(entry.name)
      continue
    }
    missing.push(entry)
  }

  if (missing.length === 0) {
    return {
      repaired: false,
      patchPath: targetPatchPath,
      added: [],
      alreadyPresent,
      skippedNotInstalled,
    }
  }

  const { changed, content } = appendMissingRosterEntriesToYaml(profileText, missing)
  if (changed) {
    atomicWritePatch(targetPatchPath, content)
  }

  return {
    repaired: changed,
    patchPath: targetPatchPath,
    added: missing.map((e) => e.name),
    alreadyPresent,
    skippedNotInstalled,
  }
}
