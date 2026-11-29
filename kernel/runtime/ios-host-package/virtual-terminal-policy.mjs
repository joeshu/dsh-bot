/** Quote-aware parser for the small, non-shell virtual terminal. */
export function splitTerminalSegments(line) {
  const segments = []
  let current = ''
  let quote = ''
  const text = String(line)
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    if (quote) {
      current += ch
      if (ch === '\\' && quote === '"' && i + 1 < text.length) current += text[++i]
      else if (ch === quote) quote = ''
      continue
    }
    if (ch === '"' || ch === "'") { quote = ch; current += ch; continue }
    if (ch === ';' || (ch === '&' && text[i + 1] === '&')) {
      if (ch === '&') i += 1
      if (current.trim()) segments.push(current.trim())
      current = ''
      continue
    }
    current += ch
  }
  if (current.trim()) segments.push(current.trim())
  return segments
}

export function tokenizeShellWords(input) {
  const tokens = []
  let current = ''
  let quote = null
  const text = String(input)
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    if (quote) {
      if (ch === quote) quote = null
      else if (ch === '\\' && quote === '"' && i + 1 < text.length) current += text[++i]
      else current += ch
    } else if (ch === '"' || ch === "'") {
      quote = ch
    } else if (/\s/.test(ch)) {
      if (current) { tokens.push(current); current = '' }
    } else {
      current += ch
    }
  }
  if (current) tokens.push(current)
  return tokens
}

/** Parse the one supported redirection form without treating quoted `>` as an operator. */
export function parseEchoRedirection(line) {
  const text = String(line).trim()
  if (!/^echo(?:\s|$)/i.test(text)) return undefined
  let quote = ''
  for (let i = 4; i < text.length; i += 1) {
    const ch = text[i]
    if (quote) {
      if (ch === '\\' && quote === '"' && i + 1 < text.length) { i += 1; continue }
      if (ch === quote) quote = ''
      continue
    }
    if (ch === '"' || ch === "'") { quote = ch; continue }
    if (ch !== '>') continue
    const append = text[i + 1] === '>'
    const operatorLength = append ? 2 : 1
    const content = text.slice(4, i).trim()
    const targetText = text.slice(i + operatorLength).trim()
    const targets = tokenizeShellWords(targetText)
    if (targets.length !== 1) throw new Error('echo: 重定向需要一个目标文件名')
    return { content: tokenizeShellWords(content).join(' '), path: targets[0], append }
  }
  return undefined
}

const MUTATING_COMMANDS = new Set(['mkdir', 'touch', 'cp', 'mv', 'rm', 'export'])

export function isMutatingVirtualTerminalCommand(line) {
  return splitTerminalSegments(line).some((segment) => {
    const [command = '', ...args] = tokenizeShellWords(segment)
    if (MUTATING_COMMANDS.has(command.toLowerCase())) return true
    if (command.toLowerCase() === 'echo') return Boolean(parseEchoRedirection(segment))
    if (command.toLowerCase() === 'git') return ['commit', 'snapshot'].includes(String(args[0] ?? '').toLowerCase())
    return false
  })
}

const DESTRUCTIVE_RM_TARGETS = new Set(['/', '~', '..', '.', '*', '/*', '~/*', '../*', './*'])
const PIPE_TO_SHELL_PATTERN = /\b(?:curl|wget)\b[^|]*\|\s*(?:sh|bash|zsh|ash|dash|python3?|node)\b/i
const RAW_DISK_WRITE_PATTERN = /\bdd\b[^;]*\bof=\/dev\/(?!null\b)/i

/**
 * Lightweight pre-execution safety net for virtual terminal commands (inspired by
 * cc-safety-net guardrails). Blocks irreversible destructive patterns before
 * approval or execution while leaving ordinary workspace commands untouched.
 */
export function assessVirtualTerminalSafety(line) {
  const raw = String(line ?? '').trim()
  if (!raw) return { blocked: false }
  if (PIPE_TO_SHELL_PATTERN.test(raw)) {
    return {
      blocked: true,
      ruleId: 'remote-pipe-shell',
      severity: 'high',
      reason: '安全网已拦截：禁止将远程下载内容直接通过管道交给解释器执行（curl/wget | sh）。',
    }
  }
  if (RAW_DISK_WRITE_PATTERN.test(raw)) {
    return {
      blocked: true,
      ruleId: 'raw-device-write',
      severity: 'high',
      reason: '安全网已拦截：禁止使用 dd 直接写入系统设备节点。',
    }
  }
  for (const segment of splitTerminalSegments(raw)) {
    const tokens = tokenizeShellWords(segment)
    if (tokens.length === 0) continue
    const cmd = tokens[0].toLowerCase()
    const args = tokens.slice(1)
    if (cmd === 'mkfs' || cmd.startsWith('mkfs.') || cmd === 'fdisk' || cmd === 'wipefs') {
      return {
        blocked: true,
        ruleId: 'filesystem-format',
        severity: 'high',
        reason: `安全网已拦截：禁止执行磁盘格式化或分区命令（${tokens[0]}）。`,
      }
    }
    if (cmd === 'rm') {
      const flags = args.filter((a) => a.startsWith('-')).join('')
      const recursive = /-[a-zA-Z]*[rR]/.test(flags) || args.includes('--recursive')
      const forced = /-[a-zA-Z]*f/.test(flags) || args.includes('--force')
      const targets = args.filter((a) => !a.startsWith('-'))
      if (recursive && targets.some((t) => DESTRUCTIVE_RM_TARGETS.has(t) || t.startsWith('../'))) {
        return {
          blocked: true,
          ruleId: 'rm-destructive-target',
          severity: 'high',
          reason: `安全网已拦截：禁止对根目录、父目录或通配路径执行递归删除（${segment}）。`,
        }
      }
      if (recursive && forced && targets.length === 0) {
        return {
          blocked: true,
          ruleId: 'rm-recursive-force-empty',
          severity: 'high',
          reason: '安全网已拦截：rm -rf 缺少明确目标路径。',
        }
      }
    }
    if (cmd === 'chmod') {
      const hasRecursive = args.some((a) => a === '-R' || a === '--recursive')
      const has777 = args.some((a) => a === '777' || a === '0777' || a === 'a+rwx')
      if (hasRecursive && has777) {
        return {
          blocked: true,
          ruleId: 'chmod-recursive-777',
          severity: 'high',
          reason: '安全网已拦截：禁止递归授予 777 全开放权限。',
        }
      }
    }
    if (cmd === 'git') {
      const sub = String(args[0] ?? '').toLowerCase()
      const rest = args.slice(1)
      if (sub === 'reset' && rest.includes('--hard')) {
        return {
          blocked: true,
          ruleId: 'git-reset-hard',
          severity: 'high',
          reason: '安全网已拦截：git reset --hard 会不可逆丢弃未提交改动。',
        }
      }
      if (sub === 'clean' && rest.some((a) => /^-[a-zA-Z]*f/.test(a) || a === '--force')) {
        return {
          blocked: true,
          ruleId: 'git-clean-force',
          severity: 'high',
          reason: '安全网已拦截：git clean -f 会不可逆删除未跟踪文件。',
        }
      }
      if (sub === 'push' && rest.some((a) => a === '-f' || a === '--force' || a === '--force-with-lease')) {
        return {
          blocked: true,
          ruleId: 'git-push-force',
          severity: 'high',
          reason: '安全网已拦截：禁止强制推送（git push --force）覆盖远端历史。',
        }
      }
    }
  }
  return { blocked: false }
}
