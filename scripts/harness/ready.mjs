// Wait until a harness server serves its world, then set up what the sync
// payload cannot carry.  Runs inside the namespaces.
//
// Usage: node ready.mjs DATA_DIR
// Environment: BEEPER_HARNESS_URL, BEEPER_HARNESS_TOKEN.
//
// Ready means: the patch module loaded with its harness part, /v1/accounts
// lists every account of the world, and GET /v1/chats/{id} answers for
// every chat.  Then each merged chat gets its default member, and each
// draft is written, through the API as a client would.
import { readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import { htmlToPlain } from './world.mjs'

const [data] = process.argv.slice(2)
const base = process.env.BEEPER_HARNESS_URL
const token = process.env.BEEPER_HARNESS_TOKEN
const plan = JSON.parse(readFileSync(join(data, 'harness.json'), 'utf8'))
const TIMEOUT_MS = Number(process.env.BEEPER_HARNESS_TIMEOUT_MS ?? 90_000)
const deadline = Date.now() + TIMEOUT_MS

const sleep = ms => new Promise(r => setTimeout(r, ms))
const fail = message => {
  console.error(`harness: ${message}`)
  process.exit(1)
}

const api = async (method, path, body) => {
  const res = await fetch(base + path, {
    method,
    headers: { Authorization: `Bearer ${token}`, ...(body && { 'Content-Type': 'application/json' }) },
    body: body && JSON.stringify(body),
    signal: AbortSignal.timeout(10_000),
  })
  const text = await res.text()
  let json = null
  try { json = JSON.parse(text) } catch { /* not JSON */ }
  return { status: res.status, json, text }
}

const until = async (what, check) => {
  let last = ''
  while (Date.now() < deadline) {
    try {
      const r = await check()
      if (r === true) return
      last = r || last
    } catch (error) {
      last = String(error?.cause?.code ?? error?.message ?? error)
    }
    await sleep(250)
  }
  fail(`timed out waiting for ${what}${last ? ` (${last})` : ''}`)
}

const logText = () => {
  const dir = join(data, 'logs', 'desktop-api')
  try {
    return readdirSync(dir).filter(f => f.endsWith('.log')).map(f => readFileSync(join(dir, f), 'utf8')).join('\n')
  } catch {
    return ''
  }
}

await until('the server to answer', async () => (await api('GET', '/v1/info')).status === 200 || 'no answer')
await until('the patch module with its harness part', async () => {
  const log = logText()
  if (log.includes('[beeper-el] harness.mjs failed to load')) fail('the patch module could not load harness.mjs; see the server log')
  return log.includes('[beeper-el] harness: mode on') || 'not in the server log'
})
await until(`${plan.accountIDs.length} accounts`, async () => {
  const r = await api('GET', '/v1/accounts')
  const listed = new Set((Array.isArray(r.json) ? r.json : r.json?.items ?? []).map(a => a.accountID))
  const missing = plan.accountIDs.filter(id => !listed.has(id))
  return missing.length === 0 || `missing ${missing.join(', ')}`
})
const pending = new Set(plan.chatIDs)
await until(`${plan.chatIDs.length} chats`, async () => {
  for (const id of [...pending]) {
    if ((await api('GET', `/v1/chats/${encodeURIComponent(id)}`)).status === 200) pending.delete(id)
  }
  return pending.size === 0 || `${pending.size} not served yet, e.g. ${[...pending][0]}`
})

for (const { chatID, defaultChatID } of plan.postStart?.mergeDefaults ?? []) {
  const r = await api('POST', `/beeper-el/chats/${encodeURIComponent(chatID)}/merge/default`, { chatID: defaultChatID })
  if (r.status !== 200) console.error(`harness: default member of ${chatID} not set: ${r.status} ${r.text.slice(0, 200)}`)
}
for (const { chatID, text } of plan.postStart?.drafts ?? []) {
  const r = await api('PATCH', `/v1/chats/${encodeURIComponent(chatID)}`, { draft: { text: htmlToPlain(text) } })
  if (r.status !== 200) console.error(`harness: draft of ${chatID} not set: ${r.status} ${r.text.slice(0, 200)}`)
}
console.error(`harness: ready at ${base}`)
