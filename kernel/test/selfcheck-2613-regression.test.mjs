import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

const __dirname = dirname(fileURLToPath(import.meta.url))
const repoRoot = join(__dirname, '..', '..')

function readRepoFile(relPath) {
  return readFileSync(join(repoRoot, relPath), 'utf8')
}

test('1. P0-1 Route C native Python is default-enabled in build-unsigned-ipa.sh', () => {
  const script = readRepoFile('scripts/build-unsigned-ipa.sh')
  assert.match(script, /PYTHON_NATIVE_ENABLED="\$\{DSBOT_PYTHON_NATIVE_ENABLED:-1\}"/)
  assert.match(script, /prepare-python-xcframework\.py/)
  assert.match(script, /DSBOT_PYTHON_NATIVE_ENABLED=1/)
  assert.match(script, /DSBOT_PYTHON_SWIFT_CONDITIONS=DSBOT_PYTHON_NATIVE_ENABLED/)
})

test('2. P0-2 redteam binding carve-out, webUiInfo listening guard, and builtinPlugins exposure in dsh-ios-entry.mjs', () => {
  const entry = readRepoFile('kernel/runtime/dsh-ios-entry.mjs')
  assert.match(entry, /const REDTEAM_BINDING_TOOL_NAMES = new Set\(\[[\s\S]*'redteam_engagement_open'[\s\S]*'redteam_session_bind'/)
  assert.match(entry, /if \(REDTEAM_BINDING_TOOL_NAMES\.has\(name\) && !flags\.sensitive\)/)
  assert.doesNotMatch(entry, /mainSessionBindingAllowed: true,/)
  assert.match(entry, /mainSessionBindingAllowed: mainSessionBindingTools\.length === REDTEAM_BINDING_TOOL_NAMES\.size/)
  assert.match(entry, /redteamToolDenial\(mainSessionPolicy, name\)/)
  const writeSet = entry.match(/const REDTEAM_WRITE_TOOL_NAMES = new Set\(\[([\s\S]*?)\]\)/)[1]
  assert.ok(writeSet.includes("'redteam_engagement_open'"))
  assert.ok(writeSet.includes("'redteam_session_bind'"))
  const sensitiveSet = entry.match(/const REDTEAM_SENSITIVE_TOOL_NAMES = new Set\(\[([\s\S]*?)\]\)/)[1]
  assert.ok(!sensitiveSet.includes("'redteam_engagement_open'"))
  assert.ok(!sensitiveSet.includes("'redteam_session_bind'"))
  assert.match(entry, /mainSessionBindingTools,/)
  assert.match(entry, /const listening = listener \? listener\.listening !== false : true/)
  assert.match(entry, /reason:\s*'listener-closed'/)
  assert.match(entry, /builtinPlugins:/)
})

test('3. Shared LoopbackWebSession broker (O1/O2/O4 fixes + S:-1 handling + P1-6 cookie injection)', () => {
  const lah = readRepoFile('ios/Sources/Runtime/LocalAgentHost.swift')
  const wui = readRepoFile('ios/Sources/UI/DSHWebUIView.swift')
  const team = readRepoFile('ios/Sources/Runtime/DSBotTeamModel.swift')
  const img = readRepoFile('ios/Sources/Runtime/ImageGen.swift')
  const browser = readRepoFile('ios/Sources/Bridge/AgentBrowserController.swift')

  assert.match(lah, /public struct LoopbackWebSession/)
  assert.match(lah, /public func resolveLoopbackWebSession\(/)
  assert.match(lah, /private var inFlightLoopbackSessionID: UUID\?/)
  assert.match(lah, /if self\.inFlightLoopbackSessionID == taskID/)
  assert.match(lah, /info\["listening"\] as\? Bool == false/)

  assert.match(wui, /host\.resolveLoopbackWebSession\(/)
  assert.doesNotMatch(wui, /private static func exchangeTokenCookie\(/)
  assert.match(wui, /session\.exchangeStatusCode == -1/)

  assert.match(team, /host\.resolveLoopbackWebSession\(forceRefresh: forceRefresh\)/)
  assert.match(img, /host\.resolveLoopbackWebSession\(\)/)
  assert.match(browser, /LocalAgentHost\.shared\.resolveLoopbackWebSession\(\)/)
})

test('4. ChatView mic button is temporarily removed while SpeechInputController and Info.plist keys remain intact', () => {
  const chat = readRepoFile('ios/Sources/UI/ChatView.swift')
  const bridge = readRepoFile('ios/Sources/Bridge/DeviceCapabilitiesBridge.swift')
  const plist = readRepoFile('ios/Resources/Info.plist')

  assert.doesNotMatch(chat, /speechInput\.toggle/)
  assert.doesNotMatch(chat, /"mic\.circle(\.fill)?"/)
  assert.match(chat, /2026-11-30 临时移除聊天输入框麦克风按钮/)

  assert.match(bridge, /final class SpeechInputController/)
  assert.match(plist, /NSMicrophoneUsageDescription/)
  assert.match(plist, /NSSpeechRecognitionUsageDescription/)
})

test('5. Local-only bounded PTY timeout (120s default / 180s max) and native-tools description (zero remote VPS/Kali)', () => {
  const pty = readRepoFile('ios/Sources/Runtime/ARM64GuestPTYCommandRunner.swift')
  const nativeTools = readRepoFile('kernel/runtime/ios-host-package/native-tools.mjs')

  assert.match(pty, /maxAllowedTimeoutSeconds: UInt64 = 180/)
  assert.match(pty, /timeoutSeconds: UInt64 = 120/)
  assert.doesNotMatch(pty, /VPS|Kali|remote/i)
  assert.match(nativeTools, /default 120s timeout, configurable 5–180s/)
  assert.doesNotMatch(nativeTools, /VPS|Kali/i)
})

test('6. AppSelfCheckEngine fixes plugin/redteam detection scopes and all patched Swift files have balanced braces', () => {
  const eng = readRepoFile('ios/Sources/Runtime/AppSelfCheckEngine.swift')
  assert.match(eng, /info\["builtinPlugins"\]/)
  assert.match(eng, /rpc\.request\("redteam\.status"/)
  assert.match(eng, /st\["mainSessionBindingTools"\]/)

  const swiftFiles = [
    'ios/Sources/Runtime/LocalAgentHost.swift',
    'ios/Sources/UI/DSHWebUIView.swift',
    'ios/Sources/Runtime/DSBotTeamModel.swift',
    'ios/Sources/Runtime/ImageGen.swift',
    'ios/Sources/Bridge/AgentBrowserController.swift',
    'ios/Sources/UI/ChatView.swift',
    'ios/Sources/Runtime/ARM64GuestPTYCommandRunner.swift',
    'ios/Sources/Runtime/AppSelfCheckEngine.swift',
  ]
  for (const rel of swiftFiles) {
    const src = readRepoFile(rel)
    assert.doesNotMatch(src, /85\.189\.66\.232/, `${rel} must not contain user relay IP`)
    // Swift-aware brace balance check (skips // comments, /* */ comments, and string literals)
    let curly = 0, paren = 0, bracket = 0
    let i = 0
    const n = src.length
    while (i < n) {
      const ch = src[i], nxt = src[i + 1]
      if (ch === '/' && nxt === '/') {
        while (i < n && src[i] !== '\n') i++
        continue
      }
      if (ch === '/' && nxt === '*') {
        let depth = 1; i += 2
        while (i < n && depth > 0) {
          if (src[i] === '/' && src[i + 1] === '*') { depth++; i += 2 }
          else if (src[i] === '*' && src[i + 1] === '/') { depth--; i += 2 }
          else i++
        }
        continue
      }
      if (ch === '"' && src[i + 1] === '"' && src[i + 2] === '"') {
        i += 3
        while (i < n && !(src[i] === '"' && src[i + 1] === '"' && src[i + 2] === '"')) {
          if (src[i] === '\\') i += 2
          else i++
        }
        i += 3
        continue
      }
      if (ch === '"') {
        i++
        let interpDepth = 0
        while (i < n) {
          if (src[i] === '\\' && src[i + 1] === '(') { interpDepth++; i += 2; continue }
          if (interpDepth > 0) {
            if (src[i] === '(') interpDepth++
            else if (src[i] === ')') interpDepth--
            else if (src[i] === '"') {
              i++
              while (i < n && src[i] !== '"') { if (src[i] === '\\') i += 2; else i++ }
            }
            i++
            continue
          }
          if (src[i] === '\\') { i += 2; continue }
          if (src[i] === '"') { i++; break }
          i++
        }
        continue
      }
      if (ch === '{') curly++
      else if (ch === '}') curly--
      else if (ch === '(') paren++
      else if (ch === ')') paren--
      else if (ch === '[') bracket++
      else if (ch === ']') bracket--
      i++
    }
    assert.equal(curly, 0, `${rel} unbalanced {} (${curly})`)
    assert.equal(paren, 0, `${rel} unbalanced () (${paren})`)
    assert.equal(bracket, 0, `${rel} unbalanced [] (${bracket})`)
  }
})
