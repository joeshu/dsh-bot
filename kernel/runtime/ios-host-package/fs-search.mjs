import { defineTool } from '@deepseek-ai/dsh-tools'
import { relative, sep } from 'node:path'

const IGNORED_DIRECTORIES = new Set(['.git', '.svn', '.hg', '.jj', 'node_modules', '.DS_Store'])
const MAX_VISITED_ENTRIES = 10_000
const MAX_RESULTS = 100
const MAX_GREP_FILES = 500
const MAX_FILE_BYTES = 262_144
const MAX_GREP_MATCHES = 250
const MAX_MATCH_LINE_CHARS = 2_000
const OUTPUT_SCHEMA = {
  type: 'object',
  properties: { output: { type: 'string', required: true } },
  additionalProperties: false,
}
const TOOL_OUTPUT = {
  schema: OUTPUT_SCHEMA,
  render: (_args, value) => [{ type: 'text', text: value.output }],
}

function validateSafeRegex(pattern) {
  let inCharacterClass = false
  let unboundedQuantifiers = 0
  let groupDepth = 0
  for (let index = 0; index < pattern.length; index++) {
    const char = pattern[index]
    if (char === '\\') {
      const escaped = pattern[index + 1]
      if (escaped && /[1-9]/.test(escaped)) {
        return 'backreferences (\\1..\\9) are not supported in grep'
      }
      index++
      continue
    }
    if (char === '[') inCharacterClass = true
    else if (char === ']') inCharacterClass = false
    if (inCharacterClass) continue
    if (char === '(') {
      if (groupDepth >= 1) {
        return 'nested groups are blocked to prevent catastrophic backtracking (ReDoS)'
      }
      // Block lookarounds (?=, (?!, (?<=, (?<!) while allowing plain (...) and (?:...)
      if (pattern[index + 1] === '?' && pattern[index + 2] !== ':') {
        return 'lookarounds and special group modifiers are not supported in grep'
      }
      groupDepth++
      continue
    }
    if (char === ')') {
      if (groupDepth === 0) return 'unbalanced closing parenthesis'
      groupDepth--
      const next = pattern[index + 1]
      if (next === '*' || next === '+' || next === '{') {
        return 'quantified groups such as (...)+ or (...)* are blocked to prevent ReDoS; use a flat alternation like (foo|bar) without a group quantifier'
      }
      continue
    }
    if (char === '*' || char === '+') unboundedQuantifiers++
    else if (char === '{') {
      const quantifier = /^\{\d*,\}/.exec(pattern.slice(index))
      if (quantifier) unboundedQuantifiers++
    }
    if (unboundedQuantifiers > 2) {
      return 'more than two unbounded quantifiers (*, +, {n,}) are blocked to prevent polynomial backtracking'
    }
  }
  if (groupDepth !== 0) return 'unbalanced opening parenthesis'
  return null
}

function globExpression(rawPattern) {
  // Collapse redundant repeated globs like **/**/** to prevent polynomial backtracking
  const pattern = String(rawPattern ?? '').replace(/(?:\*\*\/){2,}/g, '**/').replace(/\*{3,}/g, '**')
  let expression = '^'
  let braceDepth = 0
  for (let index = 0; index < pattern.length; index++) {
    const char = pattern[index]
    if (char === '*' && pattern[index + 1] === '*') {
      index++
      if (pattern[index + 1] === '/') {
        index++
        expression += '(?:.*/)?'
      } else expression += '.*'
    } else if (char === '*') expression += '[^/]*'
    else if (char === '?') expression += '[^/]'
    else if (char === '{') {
      if (braceDepth >= 2) throw new Error('Glob brace nesting exceeds safe depth (2)')
      braceDepth++
      expression += '(?:'
    } else if (char === '}') {
      if (braceDepth > 0) {
        braceDepth--
        expression += ')'
      } else {
        expression += '\\}'
      }
    } else if (char === ',' && braceDepth > 0) {
      expression += '|'
    } else {
      // Escape regex metacharacters including unbalanced '[' and ']' safely
      expression += /[\\^$.*+?()[\]{}|]/.test(char) ? `\\${char}` : char
    }
  }
  while (braceDepth > 0) {
    expression += ')'
    braceDepth--
  }
  return new RegExp(`${expression}$`)
}

async function searchRoot(ctx, exec, requestedPath) {
  if (typeof requestedPath === 'string' && !requestedPath.trim()) throw new Error('path must be a non-empty directory when given')
  const cwd = await ctx.workingDirectory.ensure(exec.agent, exec.signal)
  const root = await ctx.fs.resolve(requestedPath || '.', { cwd, signal: exec.signal })
  const info = await ctx.fs.stat(root, exec.signal)
  if (!info || info.type !== 'directory') throw new Error(`Search path is not a directory: ${root.displayPath}`)
  const cwdTarget = await ctx.fs.resolve('.', { cwd, signal: exec.signal })
  return { root, cwdTarget }
}

async function* walk(ctx, root, exec, limits = {}) {
  const maxVisited = limits.maxVisited ?? MAX_VISITED_ENTRIES
  const visitedDirs = new Set()
  const stack = [root]
  let visited = 0
  while (stack.length && visited < maxVisited) {
    exec.signal?.throwIfAborted()
    const directory = stack.pop()
    const dirKey = String(ctx.fs.processPath(directory))
    if (visitedDirs.has(dirKey)) continue
    visitedDirs.add(dirKey)
    const entries = await ctx.fs.listDir(directory, exec.signal)
    for (const entry of entries) {
      if (++visited > maxVisited) return
      if (entry.type === 'directory') {
        if (!IGNORED_DIRECTORIES.has(entry.name)) stack.push(entry.target)
      } else if (entry.type === 'file' && entry.name !== '.DS_Store') {
        yield entry
      }
    }
  }
}

function relativePath(ctx, cwd, target) {
  const value = ctx.fs.processPath(target)
  const base = ctx.fs.processPath(cwd)
  const path = relative(base, value).split(sep).join('/')
  return path || '.'
}

function apply(ctx) {
  const glob = defineTool({
    name: 'glob',
    description: 'Find workspace files by glob pattern. Supports *, **, ?, and {a,b} alternatives. Hidden files are included; VCS metadata and node_modules are skipped.',
    output: TOOL_OUTPUT,
    parameters: {
      pattern: { type: 'string', required: true, description: 'Glob pattern relative to path or the current workspace.' },
      path: { type: 'string', description: 'Optional workspace directory to search.' },
    },
    timeoutMs: 30_000,
    async execute(args, exec) {
      const pattern = typeof args.pattern === 'string' ? args.pattern.trim().replaceAll('\\', '/') : ''
      if (!pattern || pattern.length > 512 || pattern.split('/').includes('..')) throw new Error('pattern must be a safe non-empty glob of at most 512 characters')
      const expression = globExpression(pattern)
      const { root, cwdTarget } = await searchRoot(ctx, exec, args.path)
      const rootPath = relativePath(ctx, cwdTarget, root)
      const results = []
      for await (const entry of walk(ctx, root, exec)) {
        const path = relativePath(ctx, cwdTarget, entry.target)
        if (expression.test(relativePath(ctx, root, entry.target))) results.push(path)
        if (results.length >= MAX_RESULTS) break
      }
      return { output: results.length ? results.join('\n') + (results.length === MAX_RESULTS ? '\n(results capped at 100; narrow the pattern or path)' : '') : `No files matched ${pattern} under ${rootPath}` }
    },
  })

  const grep = defineTool({
    name: 'grep',
    description: 'Search UTF-8 workspace files with a bounded regular expression (up to 256 characters). Flat non-quantified groups/alternations like (foo|bar) are supported; nested or quantified groups, lookarounds, backreferences, and >2 unbounded quantifiers are blocked to prevent ReDoS.',
    output: TOOL_OUTPUT,
    parameters: {
      pattern: { type: 'string', required: true, description: 'JavaScript-compatible regular expression.' },
      path: { type: 'string', description: 'Optional workspace directory to search.' },
      include: { type: 'string', description: 'Optional file glob, for example **/*.{ts,swift}.' },
    },
    timeoutMs: 45_000,
    async execute(args, exec) {
      const pattern = typeof args.pattern === 'string' ? args.pattern : ''
      if (!pattern || pattern.length > 256 || /[\x00-\x1f\x7f]/.test(pattern)) {
        throw new Error('pattern must be a non-empty regular expression of at most 256 characters without control characters')
      }
      const unsafeReason = validateSafeRegex(pattern)
      if (unsafeReason) {
        throw new Error(`Unsafe grep pattern rejected: ${unsafeReason}`)
      }
      const expression = new RegExp(pattern)
      const include = args.include ? globExpression(String(args.include).replaceAll('\\', '/')) : undefined
      const { root, cwdTarget } = await searchRoot(ctx, exec, args.path)
      const matches = []
      let inspected = 0
      for await (const entry of walk(ctx, root, exec)) {
        if (inspected++ >= MAX_GREP_FILES) break
        const path = relativePath(ctx, cwdTarget, entry.target)
        if (include && !include.test(relativePath(ctx, root, entry.target))) continue
        const info = await ctx.fs.stat(entry.target, exec.signal)
        if (!info || info.type !== 'file' || (info.size ?? 0) > MAX_FILE_BYTES) continue
        let content
        try { content = await ctx.fs.readText(entry.target, exec.signal) } catch { continue }
        const lines = content.split(/\r?\n/)
        for (let index = 0; index < lines.length; index++) {
          exec.signal?.throwIfAborted()
          expression.lastIndex = 0
          const line = lines[index].slice(0, MAX_MATCH_LINE_CHARS)
          if (!expression.test(line)) continue
          matches.push(`${path}:${index + 1}: ${line}`)
          if (matches.length >= MAX_GREP_MATCHES) break
        }
        if (matches.length >= MAX_GREP_MATCHES) break
      }
      return { output: matches.length ? matches.join('\n') + (matches.length === MAX_GREP_MATCHES ? '\n(matches capped at 250; narrow the search)' : '') : `No matches for ${pattern}` }
    },
  })
  const removeGlob = ctx.tools.register(glob)
  const removeGrep = ctx.tools.register(grep)
  ctx.effect(() => () => { removeGrep(); removeGlob() }, 'dsbot-ios.fs-search')
}

export default { name: 'dsbot-ios-fs-search', inject: ['tools', 'fs', 'workingDirectory'], apply }
