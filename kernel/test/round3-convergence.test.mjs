import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { Readable } from 'node:stream'
import { fileURLToPath, pathToFileURL } from 'node:url'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(__dirname, '../..')

test('Round3-1: webUiInfo() resolves tokenized URL via Cordis webserver/entry-url event', () => {
  const entrySrc = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/dsh-ios-entry.mjs'), 'utf8')
  const fnMatch = entrySrc.match(/const webUiInfo = \(\) => \{[\s\S]*?\n\}/)
  assert.ok(fnMatch, 'webUiInfo definition must exist')
  const makeWebUiInfo = new Function('ctx', `${fnMatch[0]}; return webUiInfo`)
  const mockCtx = {
    webServer: { port: 63543 },
    emit(event, baseUrl, entries) {
      if (event === 'webserver/entry-url') {
        entries.push({ label: 'dsh web', url: `${baseUrl}?token=launchTokXYZ`, open: true })
      }
    },
  }
  const info = makeWebUiInfo(mockCtx)()
  assert.equal(info.ready, true)
  assert.equal(info.authenticated, true)
  assert.equal(info.url, 'http://127.0.0.1:63543/?token=launchTokXYZ')
})

test('Round3-2: ios-plugin-manager.mjs removed dead replaceCompatibilityAnchor, strips comments on createServer check, and V2 facade enforces all 8 invariants', async () => {
  const pmSrc = readFileSync(path.join(REPO_ROOT, 'kernel/runtime/ios-plugin-manager.mjs'), 'utf8')
  assert.ok(!pmSrc.includes('function replaceCompatibilityAnchor('), 'dead replaceCompatibilityAnchor must be removed')
  assert.ok(pmSrc.includes('function stripJSCommentsForAudit('), 'comment-stripping helper must exist')
  assert.ok(pmSrc.includes('coreWarnings'), 'adaptPurgeSafeCoreForIOS must return coreWarnings')

  // Verify comment-stripping catches standalone createServer even if a comment mentions webServer
  const stripMatch = pmSrc.match(/function stripJSCommentsForAudit\(code\) \{[\s\S]*?\n\}/)
  const stripJSCommentsForAudit = new Function(`${stripMatch[0]}; return stripJSCommentsForAudit`)()
  const trickyUpstream = `// note: does not use webServer\nimport http from 'node:http'\nhttp.createServer(() => {}).listen(0)\n`
  const codeOnly = stripJSCommentsForAudit(trickyUpstream)
  assert.equal(/\bcreateServer\s*\(/.test(codeOnly) && !/\bwebServer\b/.test(codeOnly), true)

  // Run the generated V2 facade end-to-end against a refactored ui.upstream.js (no sessionRowsOf)
  const helperBlock = pmSrc.match(/const IOS_PRIVATE_API_MARKER[\s\S]*?const DESKTOP_ONLY_BUNDLES/)[0]
    .replace(/const DESKTOP_ONLY_BUNDLES$/, '')
  const startIdx = pmSrc.indexOf('function buildRedteamUIFacadeSource() {')
  const endIdx = pmSrc.indexOf('\n/**\n * Apply host-only routing/privacy guards', startIdx)
  const buildFacade = new Function(`${helperBlock}\n${pmSrc.slice(startIdx, endIdx)}; return buildRedteamUIFacadeSource`)()
  const facadeSource = buildFacade()

  const tmp = mkdtempSync(path.join(tmpdir(), 'dsbot-r3-purge-'))
  try {
    writeFileSync(path.join(tmp, 'package.json'), '{"type":"module"}')
    mkdirSync(path.join(tmp, 'lib/redteam'), { recursive: true })
    writeFileSync(path.join(tmp, 'lib/redteam/ui.upstream.js'), `
      export const name = 'dsh-purge-safe-redteam-ui'
      export const inject = ['sessions', 'webServer']
      export function apply(ctx) {
        ctx.webServer.register({
          kind: 'exact',
          path: '/api/redteam',
          async handler(req, res) {
            const chunks = []
            for await (const c of req) chunks.push(c)
            const body = JSON.parse(Buffer.concat(chunks).toString('utf8'))
            if (body.op === 'teamBoard') {
              res.writeHead(200, { 'content-type': 'application/json' })
              res.end(JSON.stringify({ ok: true, sessions: ctx.get('sessions').list() }))
              return
            }
            if (body.op === 'sessionBindings') {
              res.writeHead(200, { 'content-type': 'application/json' })
              res.end(JSON.stringify({ ok: true, agents: { 'ios:pub1': 'eng1', 'ios:priv1': 'secret' } }))
              return
            }
            res.writeHead(200, { 'content-type': 'application/json' })
            res.end(JSON.stringify({ ok: true, op: body.op }))
          },
        })
      }
    `)
    writeFileSync(path.join(tmp, 'lib/redteam/ui.js'), facadeSource)
    const mod = await import(pathToFileURL(path.join(tmp, 'lib/redteam/ui.js')).href)

    process.env.DS_BOT_IOS_HOST = '1'
    process.env.DS_BOT_IOS_PRIVATE_BOT_IDS = JSON.stringify(['priv1'])
    process.env.DS_BOT_IOS_REDTEAM_ENABLED = '0'
    process.env.DS_BOT_IOS_REDTEAM_WEB_READ = '0'
    process.env.DS_BOT_IOS_REDTEAM_WEB_WRITE = '0'
    process.env.DS_BOT_IOS_REDTEAM_WEB_SENSITIVE = '0'

    let registeredHandler
    const allRows = [
      { id: 'ios:pub1', header: {} },
      { id: 'ios:priv1', header: {} },
      { id: 'child:of-priv', header: { parentSession: 'ios:priv1' } },
    ]
    const realCtx = {
      sessions: { list: () => allRows },
      webServer: { register: (r) => { registeredHandler = r.handler } },
      get(k) { return this[k] },
    }
    mod.apply(realCtx)

    async function callApi(body) {
      const req = Readable.from([Buffer.from(JSON.stringify(body))])
      req.method = 'POST'
      req.url = '/api/redteam'
      let status = 0
      let out = ''
      const res = {
        headersSent: false,
        writableEnded: false,
        writeHead(code) { status = code; this.headersSent = true },
        write(chunk) { out += chunk.toString() },
        end(chunk) { if (chunk) out += chunk.toString(); this.writableEnded = true },
      }
      await registeredHandler(req, res)
      return { status, json: JSON.parse(out) }
    }

    assert.equal((await callApi({ op: 'teamBoard' })).status, 503)
    process.env.DS_BOT_IOS_REDTEAM_ENABLED = '1'
    assert.equal((await callApi({ op: 'teamBoard' })).status, 403)
    process.env.DS_BOT_IOS_REDTEAM_WEB_READ = '1'
    const tb = await callApi({ op: 'teamBoard' })
    assert.equal(tb.status, 200)
    assert.deepEqual(tb.json.sessions.map((s) => s.id), ['ios:pub1'])
    assert.equal((await callApi({ op: 'teamBoard', session_id: 'ios:priv1' })).status, 404)
    assert.equal((await callApi({ op: 'teamBoard', session: 'child:of-priv' })).status, 404)
    assert.equal((await callApi({ op: 'openEngagement' })).status, 403)
    assert.equal((await callApi({ op: 'unreviewedFutureOp' })).status, 403)
    const sb = await callApi({ op: 'sessionBindings' })
    assert.equal(sb.status, 200)
    assert.deepEqual(Object.keys(sb.json.agents), ['ios:pub1'])
  } finally {
    rmSync(tmp, { recursive: true, force: true })
  }
})

test('Round3-3: DSHWebUIView rewindThrottleScript coalesces concurrent /rewind polls and respects cooldown', async () => {
  const swiftSrc = readFileSync(path.join(REPO_ROOT, 'ios/Sources/UI/DSHWebUIView.swift'), 'utf8')
  const match = swiftSrc.match(/private static let rewindThrottleScript = """\n([\s\S]*?)\n\s*"""/)
  assert.ok(match, 'rewindThrottleScript must exist in DSHWebUIView.swift')
  const script = match[1]

  let networkCalls = 0
  const fakeWindow = {
    async fetch(url) {
      networkCalls += 1
      await new Promise((r) => setTimeout(r, 30))
      return new Response(JSON.stringify({ ok: true, call: networkCalls }), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      })
    },
  }
  const fakeDoc = { hidden: false }
  new Function('window', 'document', 'Response', script)(fakeWindow, fakeDoc, Response)

  // Fire 3 concurrent /rewind polls -> must coalesce into 1 real network call
  const [r1, r2, r3] = await Promise.all([
    fakeWindow.fetch('/dsh-purge-safe/rewind'),
    fakeWindow.fetch('/dsh-purge-safe/rewind'),
    fakeWindow.fetch('/dsh-purge-safe/rewind'),
  ])
  assert.equal(networkCalls, 1)
  assert.equal((await r1.json()).ok, true)
  assert.equal((await r2.json()).ok, true)
  assert.equal((await r3.json()).ok, true)

  // Immediate follow-up within cooldown -> throttled synthetic 200, still 1 network call
  const r4 = await fakeWindow.fetch('/dsh-purge-safe/rewind')
  assert.equal(networkCalls, 1)
  assert.equal((await r4.json()).throttled, true)

  // Unrelated URL passes straight through
  await fakeWindow.fetch('/api/session/list')
  assert.equal(networkCalls, 2)
})

test('Round3-4: .gitignore, project.yml versions, and CI Route C verification job are intact', () => {
  const gi = readFileSync(path.join(REPO_ROOT, '.gitignore'), 'utf8')
  assert.ok(gi.includes('ios/Vendor/Python.xcframework/'), '.gitignore must ignore Python.xcframework')

  const proj = readFileSync(path.join(REPO_ROOT, 'ios/project.yml'), 'utf8')
  assert.ok(proj.includes('MARKETING_VERSION: "2.6.23"'), 'MARKETING_VERSION must stay 2.6.23')
  assert.ok(proj.includes('CURRENT_PROJECT_VERSION: "77"'), 'CURRENT_PROJECT_VERSION must stay 77')

  const ci = readFileSync(path.join(REPO_ROOT, '.github/workflows/ios-ipa-build.yml'), 'utf8')
  assert.ok(ci.includes('verify-native-python-route-c:'), 'CI must include manual Route C compile-verify job')
})
