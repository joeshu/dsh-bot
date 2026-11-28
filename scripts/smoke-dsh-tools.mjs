// Exercise the shipped JS artifacts and offline Python assets after runtime staging.
import assert from 'node:assert/strict'
import { createRequire } from 'node:module'
const staged = createRequire(new URL('../ios/Sources/Resources/DSHRuntime/package.json', import.meta.url))
const { defineTool } = await import(staged.resolve('@deepseek-ai/dsh-tools'))
const { NativeToolRegistry } = await import(staged.resolve('@deepseek-ai/dsh-tools/pipeline'))
const { IOSPtcExecutor } = await import(staged.resolve('@dsbot/dsh-ios-host/ios-ptc-executor'))
const { IOSPythonPtcRuntime } = await import(staged.resolve('@dsbot/dsh-ios-host/ios-ptc-runtime'))

const native = new NativeToolRegistry()
native.register(defineTool({
  name: 'double', description: 'Double a number', parameters: { n: { type: 'number', required: true } },
  output: { schema: { type: 'number' }, render: (_args, n) => [{ type: 'text', text: String(n) }] },
  execute: ({ n }) => n * 2,
}))
assert.equal(await native.get('double').execute({ n: 3 }, {}), 6)

// Model only the owner and approval UI. Use the production registry and Python Worker.
const runtime = Object.create(IOSPythonPtcRuntime.prototype)
const events = []
let nestedAllowed = true
let approved = false
const ctx = {
  effect() {}, on() {}, logger: console,
  tools: { checkGuards: () => nestedAllowed ? undefined : { reason: 'nested call denied' } },
  events: { dispatch: () => [] },
  waterfall: (...args) => args.at(-1)(),
  get(service) { return { ptcRuntime: runtime, workingDirectory: { ensure: () => '/workspace' } }[service] },
  approval: { request: async () => approved ? 'allowed-once' : 'denied' },
}
const ptc = new IOSPtcExecutor(ctx, {})
const exec = { agent: { session: { id: 'smoke', append: (name, payload) => events.push({ name, payload }) }, ctx }, callId: 'smoke-1', signal: new AbortController().signal }
const program = { code: 'import numpy as np\nreturn int(np.sum([1, 2, 3]))', description: 'Sum three integers' }
const tool = ptc.get('run_code')
await assert.rejects(tool.execute(program, exec), /did not approve/)
approved = true
assert.deepEqual((await tool.execute(program, exec)).logs, ['6'])
ptc.include(native)
const nested = { ...program, code: 'return await tools["double"]({"n": 4})' }
assert.deepEqual((await tool.execute(nested, exec)).logs, ['8'])
assert.equal(events.at(-1).name, 'tool/ptc-dispatch')
nestedAllowed = false
await assert.rejects(tool.execute(nested, exec))
assert.equal(events.at(-1).payload.isError, true)
await ptc.dispose()
console.log('Native tool, Python PTC approval denial, and offline NumPy execution passed.')
