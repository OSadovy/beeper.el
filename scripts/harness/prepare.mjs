// Seed a harness data directory from a world file.
//
// Usage: node prepare.mjs --data DIR [--world FILE] [--history N] [--seed N] [--now ISO]
//
// DIR is a copy of the template data directory.  Writes the signed-in
// state and the bridge accounts into its index.db, the sync payload the
// server replays on start into agent-sync.json, what the run waits for
// and sets up after the start into harness.json, and what of the world was
// not converted into conversion.txt.
import { readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { parseArgs } from 'node:util'
import { convertWorld } from './world.mjs'
import { historyChat } from './history.mjs'

const { values } = parseArgs({
  options: {
    data: { type: 'string' },
    world: { type: 'string' },
    history: { type: 'string', default: '0' },
    seed: { type: 'string', default: '42' },
    now: { type: 'string' },
  },
})
if (!values.data || !values.world) {
  console.error('usage: prepare.mjs --data DIR --world FILE [--history N] [--seed N] [--now ISO]')
  process.exit(2)
}

const world = JSON.parse(readFileSync(values.world, 'utf8'))
const history = Number(values.history)
if (history > 0) world.chats = [...(world.chats ?? []), historyChat(world, history, { seed: Number(values.seed) })]

const now = values.now ? Date.parse(values.now) : Date.now()
const out = convertWorld(world, { now })

// node:sqlite warns that it is experimental; that is not news here.
const { DatabaseSync } = await import('node:sqlite')
const db = new DatabaseSync(join(values.data, 'index.db'))
const put = db.prepare('INSERT OR REPLACE INTO key_values (key, value) VALUES (?, ?)')
put.run('beeperState', JSON.stringify(out.state))
put.run('bridgeAccounts', JSON.stringify(out.bridgeAccounts))
db.close()

writeFileSync(join(values.data, 'agent-sync.json'), JSON.stringify(out.payloads))
writeFileSync(join(values.data, 'harness.json'), JSON.stringify({ ...out.expect, postStart: out.postStart }, null, 2))
writeFileSync(join(values.data, 'conversion.txt'), out.skipped.map(s => `${s}\n`).join(''))

const events = out.payloads.flatMap(p => p.data.rooms).reduce((n, r) => n + r.timeline.length, 0)
console.error(`harness: ${out.bridgeAccounts.length} accounts, ${out.expect.chatIDs.length} chats, ${events} timeline events`
  + (out.skipped.length ? `; ${out.skipped.length} things not converted (conversion.txt)` : ''))
