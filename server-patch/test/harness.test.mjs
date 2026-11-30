// Unit tests for harness.mjs, and for how beeper-el.mjs loads it.
// Run: node --test server-patch/test/*.test.mjs
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { fileURLToPath, pathToFileURL } from 'node:url'
import path from 'node:path'

const here = path.dirname(fileURLToPath(import.meta.url))
const harness = await import(pathToFileURL(path.join(here, '..', 'harness.mjs')).href)
const moduleURL = pathToFileURL(path.join(here, '..', 'beeper-el.mjs')).href

const makeLog = () => {
  const lines = []
  return {
    lines,
    log: (...a) => lines.push(['log', ...a]),
    warn: (...a) => lines.push(['warn', ...a]),
    error: (...a) => lines.push(['error', ...a]),
  }
}

// Timers driven by hand: tick() runs the interval callback once.
const manualTimers = () => {
  let fn = null
  return {
    timers: {
      setInterval: f => { fn = f; return 1 },
      clearInterval: () => { fn = null },
    },
    tick: async () => { fn?.(); await new Promise(r => setImmediate(r)) },
    get running() { return fn !== null },
  }
}

const makeClient = ({ ids = ['hungryserv', 'signal.x'], initFails = false } = {}) => {
  const calls = []
  return {
    calls,
    state: {},
    started: false,
    isSDKStarted() { return this.started },
    bridgeStateManager: {
      async initializeServerPlatformAPIs() {
        calls.push(['init'])
        if (initFails) throw new Error('boom')
      },
      async publishBridgeStatesUpdated() { calls.push(['published']) },
    },
    pas: { platformAPIStore: { getInstances: () => ids } },
    async retryEventsForAccount(id) { calls.push(['retry', id]) },
    async processCallback(name, json) { calls.push([name, json]) },
  }
}

test('accounts are switched on once the state is in and the SDK counts as started', async () => {
  const bc = makeClient()
  const log = makeLog()
  const t = manualTimers()
  const { done } = harness.startAccountSwitchOn({ beeperConnect: { beeperClient: bc } }, log, { timers: t.timers })
  await t.tick()
  bc.state.user_id = '@me:example.org'
  await t.tick()
  assert.deepEqual(bc.calls, [], 'not before initSDK has marked the SDK started')
  bc.started = true
  await t.tick()
  assert.deepEqual(await done, ['hungryserv', 'signal.x'])
  assert.deepEqual(bc.calls, [['init'], ['published'], ['retry', 'hungryserv'], ['retry', 'signal.x']])
  assert.equal(t.running, false)
  await t.tick()
  assert.equal(bc.calls.length, 4, 'only once')
  assert.ok(log.lines.some(l => l[0] === 'log' && l[1] === 'harness: accounts switched on:'))
})

test('switching on gives up when no state appears, and says so', async () => {
  const bc = makeClient()
  const log = makeLog()
  const t = manualTimers()
  const { done } = harness.startAccountSwitchOn({ beeperConnect: { beeperClient: bc } }, log, { timers: t.timers, tries: 3 })
  for (let i = 0; i < 3; i++) await t.tick()
  assert.equal(await done, null)
  assert.equal(t.running, false)
  assert.deepEqual(bc.calls, [])
  assert.match(log.lines.find(l => l[0] === 'error')[1], /no signed-in state/)
})

test('a failure while switching on is logged, not thrown', async () => {
  const bc = makeClient({ initFails: true })
  bc.state.user_id = '@me:example.org'
  bc.started = true
  const log = makeLog()
  const t = manualTimers()
  const { done } = harness.startAccountSwitchOn({ beeperConnect: { beeperClient: bc } }, log, { timers: t.timers })
  await t.tick()
  assert.equal(await done, null)
  assert.match(log.lines.find(l => l[0] === 'error')[1], /failed/)
})

const errors = {
  make: (message, code, statusCode) => Object.assign(new Error(message), { code, statusCode }),
}

const response = () => ({
  body: undefined,
  json(payload) { this.body = payload },
})

test('harness/sync feeds one payload to the server as the SDK would', async () => {
  const bc = makeClient()
  const [route] = harness.harnessRoutes({ beeperConnect: { beeperClient: bc } }, errors)
  assert.equal(route.method, 'POST')
  assert.equal(route.path, '/harness/sync')
  assert.deepEqual(route.scopes, ['write'])
  const payload = { total_room_count: 1, data: { rooms: [{ room_id: '!a:example.org', type: 0 }] } }
  const res = response()
  await route.run({ body: payload }, res)
  assert.deepEqual(res.body, { success: true })
  assert.deepEqual(bc.calls, [['OnSync', JSON.stringify(payload)]])
})

test('harness/sync refuses a body that is not a sync payload', async () => {
  const bc = makeClient()
  const [route] = harness.harnessRoutes({ beeperConnect: { beeperClient: bc } }, errors)
  for (const body of [undefined, [], { rooms: [] }, { data: [] }]) {
    await assert.rejects(route.run({ body }, response()), e => e.statusCode === 400 && e.code === 'INVALID_INPUT')
  }
  assert.deepEqual(bc.calls, [])
})

test('isHarnessEnv takes only the exact value the server checks', () => {
  assert.equal(harness.isHarnessEnv({ BEEPER_AGENT_HARNESS: 'true' }), true)
  for (const v of [undefined, '', '1', 'TRUE', 'yes']) {
    assert.equal(harness.isHarnessEnv({ BEEPER_AGENT_HARNESS: v }), false)
  }
})

// beeper-el.mjs decides at import time, so each case runs in a fresh node.
// The script installs the module on a stub server and posts to the route.
const probeScript = `
const mod = await import(${JSON.stringify(moduleURL)})
const calls = []
const bc = {
  state: {}, isSDKStarted: () => false,
  subscribeToAppEvents() {}, unsubscribeFromAppEvents() {},
  async processCallback(name, json) { calls.push(name) },
}
const server = {
  beeperConnect: { beeperClient: bc, tools: {}, logger: { log() {}, warn() {}, error() {} } },
  requireAuth: () => (req, res, next) => next(),
}
const dispatch = mod.install(server, {})
const out = await new Promise(resolve => {
  const res = { statusCode: 200, headersSent: false, status(c) { this.statusCode = c; return this },
    json(b) { this.headersSent = true; resolve({ status: this.statusCode, body: b }) } }
  dispatch({ method: 'POST', path: '/beeper-el/harness/sync', body: { data: { rooms: [] } }, query: {}, headers: {} },
    res, () => resolve({ next: true }))
})
console.log(JSON.stringify({ out, calls }))
process.exit(0)
`

const probe = env => JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', probeScript], {
  env: { PATH: process.env.PATH, ...env },
  encoding: 'utf8',
}).trim().split('\n').pop())

test('beeper-el.mjs serves harness/sync only in harness mode', () => {
  assert.deepEqual(probe({ BEEPER_AGENT_HARNESS: 'true' }), { out: { status: 200, body: { success: true } }, calls: ['OnSync'] })
  assert.deepEqual(probe({}), { out: { next: true }, calls: [] })
  assert.deepEqual(probe({ BEEPER_AGENT_HARNESS: '1' }), { out: { next: true }, calls: [] })
})
