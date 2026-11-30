// Unit tests for the fake-against-real comparison (diff.mjs).
// Run: node --test scripts/harness/test/*.test.mjs
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import path from 'node:path'
import {
  ABSENT, MEMBER, normalize, flatten, differences, parseAccepted, applyAccepted,
  timeOffset, messageEventIDs, localChatIDs, worldTimes,
} from '../compare.mjs'

const here = path.dirname(fileURLToPath(import.meta.url))
const WORLD_T = Date.parse('2026-11-20T10:00:00.000Z')
const world = { chats: [{ id: '!c:x', messages: [{ _eventID: '$a', timestamp: '2026-11-20T10:00:00.000Z' }] }] }

// One side's views, its world moved by SHIFT ms, its own row IDs.
const side = (shift, rowID, extra = {}) => new Map([
  ['chat list', {
    status: 200,
    body: {
      items: [{ id: '!c:x', localChatID: String(rowID), participants: {}, lastActivity: new Date(WORLD_T + shift).toISOString() }],
      oldestCursor: `${WORLD_T + shift}:${rowID}`,
    },
  }],
  ['messages !c:x', {
    status: 200,
    body: {
      items: [
        { id: String(rowID * 10), chatID: '!c:x', eventID: '$a', timestamp: new Date(WORLD_T + shift).toISOString(), ...extra },
        { id: String(rowID * 10 + 1), chatID: '!c:x', eventID: '$harness-c-1', sortKey: '5', isHidden: true },
      ],
      oldestCursor: '5',
    },
  }],
])

const norm = views => {
  const times = worldTimes(world)
  return normalize(views, { offset: timeOffset(views, times), times, eventIDs: messageEventIDs(views), chats: localChatIDs(views) })
}

test('what must differ is taken away: row IDs, the time moved to, made-up events', () => {
  const a = norm(side(5_000, 3))
  const b = norm(side(9_000, 7))
  assert.deepEqual(differences(a, b), [])
  const msgs = a.get('messages !c:x').body
  assert.deepEqual(msgs.items.map(m => m.eventID), ['$a'], 'the harness\'s own events are left out')
  assert.equal(msgs.items[0].id, undefined, 'a message is known by its event ID')
  assert.equal(msgs.items[0].timestamp, '2026-11-20T10:00:00.000Z')
  assert.equal(a.get('chat list').body.oldestCursor, '2026-11-20T10:00:00.000Z:!c:x')
})

test('a difference is reported once per path, a missing member once', () => {
  const a = norm(side(0, 3, { text: 'hi' }))
  const b = norm(side(0, 3, { text: 'hello', mentions: [] }))
  const d = differences(a, b)
  assert.deepEqual(d.map(x => [x.key, x.fake, x.real]), [
    ['messages !c:x .body.items[$a].text', '"hi"', '"hello"'],
    ['messages !c:x .body.items[$a].mentions', ABSENT, '[]'],
  ])
  const f = flatten([{ eventID: '$x', a: 1 }])
  const r = flatten([])
  assert.equal(f.get('[$x]'), MEMBER)
  assert.equal(r.get(''), '[]')
})

test('accepted differences match by key and, when given, by value', () => {
  const rules = parseAccepted([
    '# a comment',
    '',
    'messages * .body.items[*].mentions fake=absent real=[] -- shape only',
    '*.text fake="hi" -- another',
  ].join('\n'))
  assert.equal(rules.length, 2)
  const d = [
    { key: 'messages !c:x .body.items[$a].mentions', fake: ABSENT, real: '[]' },
    { key: 'messages !c:x .body.items[$a].mentions', fake: '[]', real: ABSENT },
    { key: 'chat !c:x .body.text', fake: '"hi"', real: '"ho"' },
  ]
  const { accepted, open } = applyAccepted(d, rules)
  assert.equal(accepted.length, 2)
  assert.deepEqual(open, [d[1]])
  assert.deepEqual(rules.map(r => r.used), [1, 1])
  assert.throws(() => parseAccepted('no reason here'), /reason/)
})

test('the checked-in accepted differences parse, each with its reason', () => {
  const rules = parseAccepted(readFileSync(path.join(here, '../accepted-differences.txt'), 'utf8'))
  assert.ok(rules.length > 0)
  for (const r of rules) assert.ok(r.reason.length > 20, `line ${r.line} has a reason`)
})
