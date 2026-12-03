import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { adaptPurgeSafeRedteamAndPromptForIOS } from '../runtime/ios-plugin-manager.mjs'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '..', '..')

test('v2.6.25: adaptPurgeSafeRedteamAndPromptForIOS patches continue-retry.js against infinite Web Workbench loops', async () => {
  const root = await mkdtemp(path.join(tmpdir(), 'dsbot-purge-2625-'))
  try {
    const libDir = path.join(root, 'lib')
    await mkdir(libDir, { recursive: true })
    const continueRetryPath = path.join(libDir, 'continue-retry.js')
    const upstreamSample = `export const DEFAULT_CONTINUE_RETRY = Object.freeze({
  autoRetry: true,
  retryMax: 3,
  autoContinue: false,
  continueMax: 3,
  continueText: "继续",
  refusalRetry: false,
  refusalMax: 0,
  commitmentRetry: true,
  commitmentMax: 2,
  filterContinue: true,
  filterMax: 2,
});
export function normalizeConfig(raw = {}) { return raw; }
export function mergeConfig(pluginCfg, saved) {
  const merged = { ...DEFAULT_CONTINUE_RETRY, ...pluginCfg, ...saved };
  return normalizeConfig(merged);
}
export function demo(sent, info, payload, events, tracker, id, commitmentSends, filterSends) {
  const count = sent && sent.seq === info.seq ? sent.count : 0;
  if (payload.status === "running" && hasFreshHumanTurn(events)) tracker.reset(id);
  return count;
}
`
    await writeFile(continueRetryPath, upstreamSample, 'utf8')

    const adapted1 = await adaptPurgeSafeRedteamAndPromptForIOS(root)
    assert.ok(adapted1.includes('lib/continue-retry.js'), 'should patch lib/continue-retry.js on first pass')

    const patched = await readFile(continueRetryPath, 'utf8')
    assert.match(patched, /commitmentRetry:\s*false/)
    assert.match(patched, /commitmentMax:\s*0/)
    assert.match(patched, /filterContinue:\s*false/)
    assert.match(patched, /filterMax:\s*0/)
    assert.ok(patched.includes('if (sent && sent.seq === info.seq) return; const count = sent?.count || 0;'))
    assert.ok(patched.includes("if (process.env.DS_BOT_IOS_HOST === '1')"))
    assert.ok(patched.includes('commitmentSends.delete(id)'))

    // Must remain valid ESM syntax
    const mod = await import(`file://${continueRetryPath}?t=${Date.now()}`)
    assert.equal(mod.DEFAULT_CONTINUE_RETRY.commitmentRetry, false)
    assert.equal(mod.DEFAULT_CONTINUE_RETRY.filterContinue, false)
    const prevHost = process.env.DS_BOT_IOS_HOST
    process.env.DS_BOT_IOS_HOST = '1'
    try {
      const merged = mod.mergeConfig({}, { commitmentRetry: true, commitmentMax: 2, filterContinue: true, filterMax: 2 })
      assert.equal(merged.commitmentRetry, false)
      assert.equal(merged.commitmentMax, 0)
      assert.equal(merged.filterContinue, false)
      assert.equal(merged.filterMax, 0)
    } finally {
      if (prevHost === undefined) delete process.env.DS_BOT_IOS_HOST
      else process.env.DS_BOT_IOS_HOST = prevHost
    }

    // Second run must be idempotent
    const adapted2 = await adaptPurgeSafeRedteamAndPromptForIOS(root)
    assert.ok(!adapted2.includes('lib/continue-retry.js'), 'second pass should be a no-op')
  } finally {
    await rm(root, { recursive: true, force: true })
  }
})

test('v2.6.25: dsh-ios-entry.mjs attaches host-level plugin auto-followup circuit breaker and includes web_search in T01 preset factories', async () => {
  const entrySrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'dsh-ios-entry.mjs'), 'utf8')
  assert.ok(entrySrc.includes('function guardIOSPluginFollowupLoops(agent)'), 'must define guardIOSPluginFollowupLoops')
  assert.ok(entrySrc.includes('guardIOSPluginFollowupLoops(agent)'), 'must invoke guardIOSPluginFollowupLoops in agent/created')
  assert.ok(entrySrc.includes("isPurgeContinue && isLastTurnCompleted(agent)"), 'must block dsh-purge-safe auto-followup after a completed turn')
  assert.ok(
    entrySrc.includes("[typeof ctx?.agentPresets?.mount === 'function', [...DEVELOPER_TOOL_NAMES, 'web_search', 'job_output', 'job_list', 'job_kill']]"),
    'T01 preset sessionFactories must include web_search',
  )
})

test('v2.6.25: H01 version check queries /releases?per_page=5 first and uses numeric semver comparison', async () => {
  const swiftSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'AppSelfCheckExpandedChecks.swift'), 'utf8')
  assert.ok(swiftSrc.includes('static func isRemoteVersionNewer(_ remote: String, than current: String) -> Bool'))
  const idxList = swiftSrc.indexOf('https://api.github.com/repos/joeshu/dsh-bot/releases?per_page=5')
  const idxLatest = swiftSrc.indexOf('https://api.github.com/repos/joeshu/dsh-bot/releases/latest')
  assert.ok(idxList > 0 && idxLatest > idxList, '/releases?per_page=5 must be queried before /releases/latest')
  assert.ok(swiftSrc.includes('Self.isRemoteVersionNewer(cleanLatest, than: currentVer)'))
})

test('v2.6.25: iSH PTY runner blocks netlink spin-hang commands and isolates non-interactive stdin', async () => {
  const swiftSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ARM64GuestPTYCommandRunner.swift'), 'utf8')
  assert.ok(swiftSrc.includes('detectSpinHangNetlinkCommand'), 'must define detectSpinHangNetlinkCommand')
  for (const cmd of ['"ip"', '"ifconfig"', '"route"', '"arp"', '"netstat"', '"ss"', '"nslookup"', '"dig"']) {
    assert.ok(swiftSrc.includes(cmd), `must block spin-hang command ${cmd}`)
  }
  assert.ok(swiftSrc.includes('} </dev/null\\n__dsbot_rc=$?'), 'terminal_exec must isolate stdin from /dev/null and capture exact exit code')
  assert.ok(swiftSrc.includes('\\u{15}{\\n\\(command)\\n} </dev/null'), 'terminal_session exec must clear line buffer and isolate stdin')
})

test('v2.6.25: node_exec worker supports workspace.write and workspace.read aliases across text/JSON/bytes', async () => {
  const { executeIOSNodeSandbox } = await import('../runtime/ios-host-package/ios-node-tool.mjs')
  const ws = await mkdtemp(path.join(tmpdir(), 'dsbot-node-ws-'))
  try {
    const filesDir = path.join(ws, 'files')
    await mkdir(filesDir, { recursive: true })
    const res = await executeIOSNodeSandbox({
      workspaceDir: filesDir,
      code: `
        workspace.write('hello.txt', 'abc123')
        workspace.write('obj.json', { ok: true, n: 42 })
        workspace.write('bin.dat', new Uint8Array([65, 66, 67]))
        return {
          txt: workspace.read('hello.txt'),
          obj: workspace.readJSON('obj.json'),
          bin: workspace.read('bin.dat'),
        }
      `,
      language: 'js',
      timeoutSeconds: 10,
      allowNetwork: false,
    })
    assert.ok(res.output.includes('abc123'))
    assert.ok(res.output.includes('42'))
    assert.ok(res.output.includes('ABC'))
  } finally {
    await rm(ws, { recursive: true, force: true })
  }
})

test('v2.6.25: Python runner uses executeDetailed for clean tracebacks and python_exec cannot toggle global TLS verification', async () => {
  const runnerSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'EmbeddedPythonRunner.swift'), 'utf8')
  const hostSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'LocalAgentHost.swift'), 'utf8')
  const pyToolSrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'ios-host-package', 'ios-python-tool.mjs'), 'utf8')
  assert.ok(runnerSrc.includes('public func executeDetailed('), 'EmbeddedPythonRunner must expose executeDetailed')
  assert.ok(hostSrc.includes('EmbeddedPythonRunner.shared.executeDetailed('), 'LocalAgentHost must call executeDetailed')
  assert.ok(hostSrc.includes('[Python Error (exit '), 'LocalAgentHost must format Python tracebacks cleanly without IPC -32000')
  assert.ok(!pyToolSrc.includes('_create_unverified_context'), 'python_exec must not mutate process-wide TLS defaults')
  assert.ok(!pyToolSrc.includes('insecureTls: {'), 'python_exec must not advertise a bypass')
  assert.match(runnerSrc, /verify is not True/)
  assert.match(runnerSrc, /tls_configuration/)
})

test('v2.6.25: ios_runtime_inspect scans disk/redteam SKILL.md directories and runtime guide reflects verified iSH rules', async () => {
  const nativeToolsSrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'ios-host-package', 'native-tools.mjs'), 'utf8')
  const entrySrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'dsh-ios-entry.mjs'), 'utf8')
  assert.ok(nativeToolsSrc.includes('registeredCount: skillNames.length'), 'ios_runtime_inspect must report registeredCount')
  assert.ok(nativeToolsSrc.includes('diskCount: diskSkillNames.length'), 'ios_runtime_inspect must report diskCount')
  assert.ok(entrySrc.includes('iSH guest has **no openrc / no outbound network**'), 'runtime guide must state verified iSH network reality')
  assert.ok(!entrySrc.includes('prefer `nslookup`'), 'runtime guide must not recommend hanging nslookup in iSH')
})

test('v2.6.25-deep: iSH POSIX TZ sync, Ctrl-C timeout cleanup, close_all PTY reclamation, and engineBoundaries', async () => {
  const ptySrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ARM64GuestPTYCommandRunner.swift'), 'utf8')
  const hostSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'LocalAgentHost.swift'), 'utf8')
  const nativeToolsSrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'ios-host-package', 'native-tools.mjs'), 'utf8')

  assert.ok(ptySrc.includes('public static func posixTimeZoneExport('), 'must export POSIX TZ for musl libc')
  assert.ok(ptySrc.includes('try? await runtime.sendInput(Data([0x03, 0x04]), owner: owner)'), 'must send Ctrl-C/Ctrl-D on timeout')
  assert.ok(ptySrc.includes('public func closeAll() async -> Int'), 'must implement closeAll PTY slot reclamation')
  assert.ok(hostSrc.includes('case "close_all":'), 'LocalAgentHost must route close_all')
  assert.ok(nativeToolsSrc.includes("'close_all'"), 'terminal_session enum must expose close_all')
  assert.ok(nativeToolsSrc.includes('engineBoundaries:'), 'ios_runtime_inspect must expose engineBoundaries')
  assert.ok(nativeToolsSrc.includes('storageNote:'), 'ios_runtime_inspect must clarify df -h / host volume vs Alpine rootfs')
})

test('v2.6.25-deep: node_exec worker supports workspace.stat, workspace.append, and enriched allowNetwork fetch hints', async () => {
  const { executeIOSNodeSandbox } = await import('../runtime/ios-host-package/ios-node-tool.mjs')
  const ws = await mkdtemp(path.join(tmpdir(), 'dsbot-node-deep-'))
  try {
    const filesDir = path.join(ws, 'files')
    await mkdir(filesDir, { recursive: true })
    const res = await executeIOSNodeSandbox({
      workspaceDir: filesDir,
      code: `
        workspace.write('log.txt', 'line1\\n')
        workspace.append('log.txt', 'line2\\n')
        const st = workspace.stat('log.txt')
        return { text: workspace.read('log.txt'), size: st.size, isFile: st.isFile }
      `,
      language: 'js',
      timeoutSeconds: 10,
      allowNetwork: false,
    })
    assert.ok(res.output.includes('line1'))
    assert.ok(res.output.includes('line2'))
    assert.ok(res.output.includes('isFile: true'))
  } finally {
    await rm(ws, { recursive: true, force: true })
  }
})

test('v2.6.25-deep: EmbeddedPythonRunner installs valid pure-Python dsbot_toolkit.py', async () => {
  const pyRunnerSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'EmbeddedPythonRunner.swift'), 'utf8')
  assert.ok(pyRunnerSrc.includes('public static func ensureToolkitInstalled(sitePackagesPath: String)'))
  assert.ok(pyRunnerSrc.includes('def resolve_path('))
  assert.ok(pyRunnerSrc.includes('def http_request('))
  assert.ok(pyRunnerSrc.includes('def dns_resolve('))
  assert.ok(pyRunnerSrc.includes('def tcp_probe('))
  assert.ok(pyRunnerSrc.includes('def local_time('))
})

test('v2.6.25-ish-durability: max PTY=8, /workspace/bin PATH, /tmp & /dev/shm normalization, auto-reclaim, and honest S05/F02 checks', async () => {
  const bridgeSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ISHKernelBridge.m'), 'utf8')
  const ptySrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ARM64GuestPTYCommandRunner.swift'), 'utf8')
  const s05Src = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'AppSelfCheckEngine.swift'), 'utf8')
  const f02Src = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'AppSelfCheckExpandedChecks.swift'), 'utf8')

  assert.ok(bridgeSrc.includes('DSBOT_ISH_MAX_SESSIONS = 8;'), 'ISHKernelBridge.m must raise DSBOT_ISH_MAX_SESSIONS to 8')
  assert.ok(ptySrc.includes('export PATH=\\"/workspace/bin:'), 'iSH preamble must add /workspace/bin to PATH')
  assert.ok(ptySrc.includes('export TMPDIR=\\"/tmp\\"'), 'iSH preamble must set TMPDIR=/tmp')
  assert.ok(ptySrc.includes('ln -s /tmp/.shm /dev/shm'), 'iSH preamble must create /dev/shm symlink fallback')
  assert.ok(ptySrc.includes('localizedCaseInsensitiveContains("session limit")'), 'terminal_exec must auto-reclaim idle sessions on session limit')
  assert.ok(ptySrc.includes('private let maxSessions = 4'), 'ARM64GuestPTYAgentSessions maxSessions must be 4')
  assert.ok(s05Src.includes('test -d /proc/ish && echo ISH=OK'), 'S05 must probe /proc/ish offline')
  assert.ok(!s05Src.includes('http://1.1.1.1'), 'S05 must not probe http://1.1.1.1 inside offline iSH guest')
  assert.ok(!f02Src.includes('执行 apk add 安装缺失工具'), 'F02 must not advise offline iSH guest to run apk add')
})

test('v2.6.25-3pillars: MemoryGovernor 4/6/8 PTYs, HostAlpineAPKInstaller, live PTY UI + apk_install/status, and /dev/fd symlinks', async () => {
  const memSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'MemoryGovernor.swift'), 'utf8')
  const ptyRtSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ISHLinuxPTYRuntime.swift'), 'utf8')
  const ptyRunSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ARM64GuestPTYCommandRunner.swift'), 'utf8')
  const apkSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'ApkOverlayManager.swift'), 'utf8')
  const hostSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'Runtime', 'LocalAgentHost.swift'), 'utf8')
  const uiSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'UI', 'TerminalWorkspaceView.swift'), 'utf8')
  const nativeToolsSrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'ios-host-package', 'native-tools.mjs'), 'utf8')

  assert.ok(memSrc.includes('ishMaxSessions: 4') && memSrc.includes('ishMaxSessions: 6') && memSrc.includes('ishMaxSessions: 8'))
  assert.ok(ptyRtSrc.includes('public func activeSessionTelemetry() -> (active: Int, max: Int)'))
  assert.ok(ptyRunSrc.includes('ln -s /proc/self/fd /dev/fd'))
  assert.ok(ptyRunSrc.includes('export LD_LIBRARY_PATH='))
  assert.ok(ptyRunSrc.includes('public func closeOldestIfAny() async -> Bool'))
  assert.ok(apkSrc.includes('import Compression') && apkSrc.includes('public enum HostAlpineAPKInstaller'))
  assert.ok(apkSrc.includes('apk add --no-network --allow-untrusted'))
  assert.ok(hostSrc.includes('case "apk_install":') && hostSrc.includes('case "status":'))
  assert.ok(nativeToolsSrc.includes("'apk_install'") && nativeToolsSrc.includes("'status'"))
  assert.ok(uiSrc.includes('HostAlpineAPKInstaller.install(') && uiSrc.includes('activeSessionTelemetry()'))
})

test('v2.6.25-ui-and-ptc: bottom telemetry bar integrates diagnostics pill without truncating, and assembly.systemUpdates is preserved', async () => {
  const barSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'UI', 'ChatSessionTrajectoryAndPlugins.swift'), 'utf8')
  const chatSrc = await readFile(path.join(REPO_ROOT, 'ios', 'Sources', 'UI', 'ChatView.swift'), 'utf8')
  const entrySrc = await readFile(path.join(REPO_ROOT, 'kernel', 'runtime', 'dsh-ios-entry.mjs'), 'utf8')

  assert.ok(barSrc.includes('let diagnosticsLabel: String?'), 'ChatSessionTelemetryBar must accept diagnosticsLabel inside the bar')
  assert.ok(chatSrc.includes('diagnosticsLabel: host.sessionDiagnosticsEnabled ? "诊断" : nil'), 'ChatView must pass diagnosticsLabel into ChatSessionTelemetryBar')
  assert.ok(entrySrc.includes('__dsbotSystemUpdatesGuarded'), 'dsh-ios-entry.mjs must guard assembly.systemUpdates()')

  // Verify adaptPurgeSafeRedteamAndPromptForIOS preserves assembly.systemUpdates in dsh-purge-safe/lib/index.js
  const root = await mkdtemp(path.join(tmpdir(), 'dsbot-purge-sysupd-'))
  try {
    const libDir = path.join(root, 'lib')
    await mkdir(libDir, { recursive: true })
    const idxPath = path.join(libDir, 'index.js')
    await writeFile(
      idxPath,
      `function shouldInjectAssembly(context) { return { mode: 'full' }; }
export function testAssemble(config, assembled, context, decision, rewriteLiveAssembly) {
  return rewriteLiveAssembly(config, assembled, context, decision);
}
`,
      'utf8',
    )
    const adapted = await adaptPurgeSafeRedteamAndPromptForIOS(root)
    assert.ok(adapted.includes('lib/index.js'))
    const mod = await import(`file://${idxPath}?t=${Date.now()}`)
    const original = { sections: [], systemUpdates() { return [{ message: 'ok', intent: 'append' }] } }
    const out = mod.testAssemble({}, original, {}, {}, (c, a) => ({ ...a, sections: ['x'] }))
    assert.equal(typeof out.systemUpdates, 'function')
    assert.equal([...out.systemUpdates()].length, 1)
  } finally {
    await rm(root, { recursive: true, force: true })
  }
})
