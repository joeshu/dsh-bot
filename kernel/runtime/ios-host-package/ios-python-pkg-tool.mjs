import crypto from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'
import zlib from 'node:zlib'
import { defineTool } from '@deepseek-ai/dsh-tools'
import { iosHost } from './index.mjs'
import { getOptionalService, isPrivateSession, resolveSessionBridgeContext } from './turn-context.mjs'

const MAX_WHEEL_BYTES = 15 * 1024 * 1024 // 15 MiB
const BLOCKED_BINARY_EXTS = new Set(['.so', '.dylib', '.dll', '.pyd', '.exe', '.o', '.a', '.framework'])
const PKG_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/

const outputSchema = {
  type: 'object',
  properties: { output: { type: 'string', required: true } },
  additionalProperties: false,
}

/**
 * Pure-JS minimal ZIP extractor (supports Store method 0 and Deflate method 8)
 * with zip-slip path traversal rejection and native-binary extension blocking.
 */
export function extractPurePythonWheel(zipBuffer, destDir) {
  const buf = Buffer.isBuffer(zipBuffer) ? zipBuffer : Buffer.from(zipBuffer)
  // Locate End of Central Directory (EOCD) signature 0x06054b50
  let eocdOffset = -1
  const minOffset = Math.max(0, buf.length - 65_557)
  for (let i = buf.length - 22; i >= minOffset; i -= 1) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      eocdOffset = i
      break
    }
  }
  if (eocdOffset < 0) throw new Error('Invalid wheel archive: missing ZIP EOCD header.')

  const entryCount = buf.readUInt16LE(eocdOffset + 10)
  const cdOffset = buf.readUInt32LE(eocdOffset + 16)
  if (entryCount > 4_000) throw new Error('Wheel contains too many entries (> 4,000).')

  const rootReal = path.resolve(destDir)
  fs.mkdirSync(rootReal, { recursive: true })
  const extracted = []
  let pos = cdOffset

  for (let idx = 0; idx < entryCount; idx += 1) {
    if (pos + 46 > buf.length || buf.readUInt32LE(pos) !== 0x02014b50) {
      throw new Error('Corrupt wheel central directory.')
    }
    const method = buf.readUInt16LE(pos + 10)
    const compSize = buf.readUInt32LE(pos + 20)
    const uncompSize = buf.readUInt32LE(pos + 24)
    const nameLen = buf.readUInt16LE(pos + 28)
    const extraLen = buf.readUInt16LE(pos + 30)
    const commentLen = buf.readUInt16LE(pos + 32)
    const localHeaderOffset = buf.readUInt32LE(pos + 42)
    const entryName = buf.toString('utf8', pos + 46, pos + 46 + nameLen)
    pos += 46 + nameLen + extraLen + commentLen

    if (!entryName || entryName.endsWith('/')) continue
    if (entryName.includes('\u0000') || entryName.startsWith('/') || entryName.includes('..')) {
      throw new Error(`Unsafe wheel entry path rejected: ${entryName}`)
    }
    const ext = path.extname(entryName).toLowerCase()
    if (BLOCKED_BINARY_EXTS.has(ext)) {
      throw new Error(`Native binary '${entryName}' is not allowed on iOS (only pure-Python *-none-any.whl packages are supported).`)
    }
    if (uncompSize > 16 * 1024 * 1024) {
      throw new Error(`Wheel entry '${entryName}' exceeds 16 MiB limit.`)
    }

    const targetPath = path.resolve(rootReal, entryName)
    if (!targetPath.startsWith(rootReal + path.sep)) {
      throw new Error(`Zip-slip path rejected: ${entryName}`)
    }

    if (localHeaderOffset + 30 > buf.length || buf.readUInt32LE(localHeaderOffset) !== 0x04034b50) {
      throw new Error(`Corrupt local file header for '${entryName}'.`)
    }
    const lhNameLen = buf.readUInt16LE(localHeaderOffset + 26)
    const lhExtraLen = buf.readUInt16LE(localHeaderOffset + 28)
    const dataStart = localHeaderOffset + 30 + lhNameLen + lhExtraLen
    const rawSlice = buf.subarray(dataStart, dataStart + compSize)

    let content
    if (method === 0) {
      content = rawSlice
    } else if (method === 8) {
      content = zlib.inflateRawSync(rawSlice)
    } else {
      throw new Error(`Unsupported ZIP compression method ${method} for '${entryName}'.`)
    }

    fs.mkdirSync(path.dirname(targetPath), { recursive: true })
    fs.writeFileSync(targetPath, content)
    extracted.push(entryName)
  }

  return extracted
}

async function resolveSitePackagesDir() {
  try {
    const { rpc } = iosHost()
    if (rpc && typeof rpc.request === 'function') {
      const res = await rpc.request('native.python.site_packages', {}, 5_000)
      if (res?.path) return String(res.path)
    }
  } catch {}
  const fallbackBase = process.env.DS_BOT_PYTHON_SITE_PACKAGES
    || (process.env.DSH_HOME ? path.join(process.env.DSH_HOME, 'python-site-packages') : '')
  if (fallbackBase) {
    fs.mkdirSync(fallbackBase, { recursive: true })
    return fallbackBase
  }
  throw new Error('无法解析持久化 Python site-packages 目录。')
}

function listInstalledPackages(sitePackagesDir) {
  if (!sitePackagesDir || !fs.existsSync(sitePackagesDir)) return []
  const entries = fs.readdirSync(sitePackagesDir, { withFileTypes: true })
  const dists = entries
    .filter((e) => e.isDirectory() && e.name.endsWith('.dist-info'))
    .map((e) => e.name.replace(/\.dist-info$/, ''))
    .sort()
  return dists
}

async function installPurePythonFromPyPI(pkgName, version, sitePackagesDir, signal) {
  const safeName = String(pkgName ?? '').trim()
  if (!PKG_NAME_RE.test(safeName)) {
    throw new TypeError(`Invalid PyPI package name: ${safeName}`)
  }
  const safeVer = version ? String(version).trim() : ''
  const metaUrl = safeVer
    ? `https://pypi.org/pypi/${encodeURIComponent(safeName)}/${encodeURIComponent(safeVer)}/json`
    : `https://pypi.org/pypi/${encodeURIComponent(safeName)}/json`

  const metaResp = await fetch(metaUrl, { signal, headers: { Accept: 'application/json' } })
  if (!metaResp.ok) {
    throw new Error(`PyPI metadata lookup failed (HTTP ${metaResp.status}) for ${safeName}${safeVer ? `==${safeVer}` : ''}.`)
  }
  const meta = await metaResp.json()
  const resolvedVersion = meta?.info?.version || safeVer || 'unknown'
  const urls = Array.isArray(meta?.urls) ? meta.urls : []
  const wheel = urls.find((u) =>
    u?.packagetype === 'bdist_wheel'
    && typeof u?.filename === 'string'
    && u.filename.endsWith('-none-any.whl')
  )
  if (!wheel || !wheel.url) {
    throw new Error(`Package '${safeName}' (${resolvedVersion}) has no pure-Python (*-none-any.whl) wheel on PyPI. Native C-extension wheels cannot be dynamically loaded on iOS.`)
  }
  if (Number(wheel.size ?? 0) > MAX_WHEEL_BYTES) {
    throw new Error(`Wheel '${wheel.filename}' exceeds the 15 MiB size limit.`)
  }

  const whlResp = await fetch(wheel.url, { signal })
  if (!whlResp.ok) {
    throw new Error(`Failed to download wheel '${wheel.filename}' (HTTP ${whlResp.status}).`)
  }
  const arrBuf = await whlResp.arrayBuffer()
  const whlBuf = Buffer.from(arrBuf)
  if (whlBuf.length > MAX_WHEEL_BYTES) {
    throw new Error(`Downloaded wheel '${wheel.filename}' exceeds 15 MiB.`)
  }
  const expectedSha256 = wheel?.digests?.sha256
  if (expectedSha256) {
    const actualSha256 = crypto.createHash('sha256').update(whlBuf).digest('hex')
    if (actualSha256.toLowerCase() !== String(expectedSha256).toLowerCase()) {
      throw new Error(`SHA-256 checksum mismatch for '${wheel.filename}'.`)
    }
  }

  const extracted = extractPurePythonWheel(whlBuf, sitePackagesDir)
  return {
    name: safeName,
    version: resolvedVersion,
    filename: wheel.filename,
    fileCount: extracted.length,
    sitePackagesDir,
  }
}

export function mountIOSPythonPkgTool(ctx) {
  const remove = ctx.tools.register(defineTool({
    name: 'python_pkg',
    description: 'Manage pure-Python (*-none-any.whl) packages in the persistent iOS Route C Python site-packages directory (e.g., openpyxl, pypdf, beautifulsoup4, pyyaml, jinja2, tabulate, sympy, qrcode). Supports action="list" or action="install". Native C-extension wheels are blocked for iOS compliance.',
    parameters: {
      action: { type: 'string', required: true, description: '"list" to view installed packages, or "install" to download & install a pure-Python wheel from PyPI.' },
      packageName: { type: 'string', description: 'PyPI package name when action="install" (e.g. "pyyaml", "openpyxl", "tabulate").' },
      version: { type: 'string', description: 'Optional exact version pin (e.g. "6.0.2").' },
    },
    output: { schema: outputSchema, render: (_args, value) => [{ type: 'text', text: value.output }] },
    timeoutMs: 90_000,
    async execute(args, exec) {
      const { runtime } = iosHost()
      const session = exec?.agent?.session
      const bridgeCtx = resolveSessionBridgeContext(ctx, runtime, session)
      if (bridgeCtx && isPrivateSession(runtime, bridgeCtx.rootSessionId)) {
        throw new Error('私密会话已禁止管理 Python 第三方包。')
      }
      const action = String(args?.action ?? 'list').trim().toLowerCase()
      const sitePackagesDir = await resolveSitePackagesDir()
      if (action === 'list') {
        const pkgs = listInstalledPackages(sitePackagesDir)
        return {
          output: pkgs.length > 0
            ? `已安装的纯 Python 包（${pkgs.length} 个，路径：${sitePackagesDir}）：\n${pkgs.map((p) => `- ${p}`).join('\n')}`
            : `当前尚未安装第三方纯 Python 包（持久化目录已就绪：${sitePackagesDir}）。`,
        }
      }
      if (action !== 'install') {
        throw new TypeError(`Unsupported python_pkg action '${action}'. Use "list" or "install".`)
      }
      if (bridgeCtx?.permissionMode === 'readOnly') {
        throw new Error('只读保护模式已拦截 python_pkg install。')
      }
      const pkgName = String(args?.packageName ?? '').trim()
      if (!PKG_NAME_RE.test(pkgName)) {
        throw new TypeError('packageName must be a valid PyPI package identifier.')
      }
      const approvalService = getOptionalService(ctx, 'approval')
      if (approvalService && typeof approvalService.request === 'function') {
        const outcome = await approvalService.request({
          agent: exec.agent,
          toolName: 'python_pkg',
          ...(exec.callId ? { callId: exec.callId } : {}),
          reason: `Install pure-Python wheel '${pkgName}' from PyPI into persistent site-packages`,
          displayReason: `允许从 PyPI 下载并安装纯 Python 包 \`${pkgName}\`${args?.version ? `==${args.version}` : ''}（仅允许 *-none-any.whl 并校验 SHA-256）？`,
          signal: exec.signal,
        })
        if (outcome !== 'allowed-once' && outcome !== 'allowed-session') {
          throw new Error('User did not approve python_pkg install.')
        }
      }
      try {
        const installed = await installPurePythonFromPyPI(pkgName, args?.version, sitePackagesDir, exec.signal)
        return {
          output: `已安装纯 Python 包 ${installed.name}==${installed.version}（${installed.filename}，共 ${installed.fileCount} 个文件），可直接 import 使用。`,
        }
      } catch (err) {
        const detail = err instanceof Error
          ? `${err.message}${err.cause ? ` (${err.cause instanceof Error ? err.cause.message : String(err.cause)})` : ''}`
          : (typeof err === 'object' && err !== null ? (err.message || JSON.stringify(err)) : String(err))
        throw new Error(`python_pkg install '${pkgName}' 失败：${detail}`)
      }
    },
  }))

  ctx.effect(() => () => remove?.(), 'dsbot-ios.python-pkg-tool')
}

export const name = 'dsbot-ios-python-pkg'
export const inject = ['tools', 'approval']

export function apply(ctx) {
  mountIOSPythonPkgTool(ctx)
}

export default { name, inject, apply }
