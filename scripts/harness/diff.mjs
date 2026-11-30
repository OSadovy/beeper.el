// Fetch the same API views from the fake server and from the real one in
// the harness, both loaded with one world, and print how they differ.
//
// Usage: node diff.mjs --fake URL --world FILE [--accepted FILE] [--all] [--json DIR]
// Environment: BEEPER_HARNESS_URL, BEEPER_HARNESS_TOKEN (the real side),
// BEEPER_FAKE_TOKEN (default fake-token).
//
// Exits 1 when a difference is not in the accepted list, 0 otherwise.
// --all also lists the accepted ones; --json DIR writes both sides'
// normalized views there.
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
import { join } from 'node:path'
import { parseArgs } from 'node:util'
import {
  viewPaths, fetchViews, worldTimes, timeOffset, messageEventIDs, localChatIDs,
  normalize, differences, parseAccepted, applyAccepted, showValue,
} from './compare.mjs'

const { values } = parseArgs({
  options: {
    fake: { type: 'string' },
    world: { type: 'string' },
    accepted: { type: 'string' },
    all: { type: 'boolean', default: false },
    json: { type: 'string' },
  },
})
const real = { base: process.env.BEEPER_HARNESS_URL, token: process.env.BEEPER_HARNESS_TOKEN }
const fake = { base: values.fake, token: process.env.BEEPER_FAKE_TOKEN ?? 'fake-token' }
if (!values.fake || !values.world || !real.base) {
  console.error('usage: diff.mjs --fake URL --world FILE [--accepted FILE] (under scripts/harness/run)')
  process.exit(2)
}

const world = JSON.parse(readFileSync(values.world, 'utf8'))
const chatIDs = (world.chats ?? []).map(c => c.id)
const labelIDs = (world.labels ?? []).map(l => l.id)
const paths = viewPaths({ chatIDs, labelIDs })
const times = worldTimes(world)

const side = async who => {
  const views = await fetchViews(who, paths, { chatIDs })
  return normalize(views, {
    offset: timeOffset(views, times),
    times,
    eventIDs: messageEventIDs(views),
    chats: localChatIDs(views),
  })
}
const [f, r] = await Promise.all([side(fake), side(real)])
if (values.json) {
  mkdirSync(values.json, { recursive: true })
  for (const [name, views] of [['fake', f], ['real', r]]) {
    writeFileSync(join(values.json, `${name}.json`), JSON.stringify(Object.fromEntries(views), null, 1))
  }
}

const rules = values.accepted ? parseAccepted(readFileSync(values.accepted, 'utf8')) : []
const { accepted, open } = applyAccepted(differences(f, r), rules)

const titles = new Map((world.chats ?? []).map(c => [c.id, c.title]))
const label = key => key.replace(/!\S+/, id => (titles.has(id) ? `${id} (${titles.get(id)})` : id))
const show = list => {
  let last = null
  for (const d of list) {
    const [view, ...rest] = label(d.key).split(/ (?=[.[#])/)
    if (view !== last) console.log(`\n${view}`)
    last = view
    console.log(`  ${rest.join(' ')}\n    fake: ${showValue(d.fake)}\n    real: ${showValue(d.real)}${d.rule ? `\n    accepted: ${d.rule.reason}` : ''}`)
  }
}
if (values.all) show(accepted)
show(open)
const unused = rules.filter(x => x.used === 0)
for (const x of unused) console.log(`\nnote: accepted difference on line ${x.line} matched nothing: ${x.pattern}`)
console.log(`\nharness-diff: ${f.size} views, ${accepted.length} accepted differences (${rules.length} rules), ${open.length} not accepted`)
process.exit(open.length ? 1 : 0)
