// Unit tests for the harness's world conversion.
// Run: node --test scripts/harness/test/*.test.mjs
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import path from 'node:path'
import { convertWorld, capabilitiesToFeatures, htmlToPlain } from '../world.mjs'
import { historyChat } from '../history.mjs'

const here = path.dirname(fileURLToPath(import.meta.url))
const world = JSON.parse(readFileSync(path.join(here, '../../../test/fixtures/world.json'), 'utf8'))
const NOW = Date.parse('2026-11-22T12:00:00.000Z')
const SHIFT = NOW - Date.parse(world.now)
const out = convertWorld(world, { now: NOW })
const room = id => out.payload.data.rooms.find(r => r.room_id === id)
const chat = title => world.chats.find(c => c.title === title && !c.merge)
const order = e => e.unsigned['com.beeper.hs.order']

// createDesktopAccountIDFrom and toPublicAccountID, as the server has them.
const publicAccountID = a => a.bridgeID === 'hungryserv' ? 'matrix'
  : a.bridge.provider === 'local' ? `${a.bridgeID}_${a.accountID}` : `${a.bridgeID}.${a.accountID}`

test('every account of the world becomes a bridge account the server files under its ID', () => {
  assert.deepEqual(out.bridgeAccounts.map(publicAccountID), world.accounts.map(a => a.accountID))
  assert.deepEqual(out.expect.accountIDs, world.accounts.map(a => a.accountID))
  const device = world.app.matrix.deviceID
  for (const a of out.bridgeAccounts) {
    if (a.bridge.provider === 'local') assert.deepEqual(a.devices, { [device]: { state: 'SETUP' } }, 'configured on this device')
  }
  const signal = out.bridgeAccounts.find(a => a.bridgeID === 'signal')
  assert.equal(signal.state.state, 'BAD_CREDENTIALS', 'reconnect_required')
  assert.equal(out.state.user_id, world.app.matrix.userID)
  assert.equal(out.state.access_token, 'harness-token')
})

test('a bridged chat is filed by its m.bridge and keeps its sort keys as hs orders', () => {
  const c = chat('Household 👨‍👩‍👧')
  const r = room(c.id)
  const bridge = r.state.find(e => e.type === 'm.bridge')
  assert.equal(bridge.content['com.beeper.bridge_name'], 'local-whatsapp')
  assert.equal(bridge.content.channel['fi.mau.receiver'], 'ba_Kq3vT9mZpW2xLr8NfYc4HdJ7sBe')
  assert.equal(bridge.content['com.beeper.room_type.v2'], 'group_dm')
  assert.match(bridge.sender, /\.localhost$/, 'a sender the server accepts bridge info from')
  const messages = r.timeline.filter(e => e.event_id === c.messages.find(m => m._eventID === e.event_id)?._eventID)
  assert.deepEqual(messages.map(order), c.messages.map(m => Number(m.sortKey)))
  assert.equal(messages[0].origin_server_ts, Date.parse(c.messages[0].timestamp) + SHIFT)
  const min = Math.min(...messages.map(order))
  for (const e of r.timeline.filter(x => !messages.includes(x))) assert.ok(order(e) < min, `${e.type} sorts below every message`)
  assert.ok(r.timeline.some(e => e.type === 'org.matrix.msc3381.poll.start'))
  assert.ok(r.timeline.some(e => e.type === 'm.reaction' && e.sender === world.app.matrix.userID))
})

test('your read position, others\' receipts and the chat flags come as Matrix does it', () => {
  const c = chat('Household 👨‍👩‍👧')
  const r = room(c.id)
  const read = c.messages.find(m => m.sortKey === c.lastReadMessageSortKey)
  const receipts = r.ephemeral.find(e => e.type === 'm.receipt').content
  assert.equal(receipts[read._eventID]['m.read'][world.app.matrix.userID]['com.beeper.hs.order'], Number(read.sortKey))
  assert.deepEqual(r.account_data.find(e => e.type === 'm.tag').content.tags, { 'm.favourite': { order: 0.5 } })
  const muted = out.payload.data.account_data.events.find(e => e.type === 'com.beeper.muted').content.room_ids
  assert.deepEqual(muted, world.chats.filter(x => x.isMuted).map(x => x.id))
  const archived = room(chat('Book club 📚').id).account_data.find(e => e.type === 'com.beeper.inbox.done')
  assert.ok(archived.content.at_order >= 1003)
})

test('message requests, exited members and network bots', () => {
  const req = room(chat('+1 555-0134').id).state.find(e => e.type === 'm.bridge')
  assert.equal(req.content.channel['com.beeper.message_request'], true)
  const features = room(chat('+1 555-0134').id).state.find(e => e.type === 'com.beeper.room_features')
  assert.equal(features.content.block_user, true)
  const left = room(chat('Rust Harbor · #general').id).state.filter(e => e.type === 'm.room.member' && e.content.membership === 'leave')
  assert.deepEqual(left.map(e => e.state_key), ['@discordgo_1300000000000000104:beeper.local'])
  const bot = room(chat('Dylan 🚴').id).state.find(e => e.state_key === '@whatsappbot:local-whatsapp.localhost')
  assert.equal(bot.content['com.beeper.bridge.is_network_bot'], true)
})

test('members carry their phone numbers and emails as the bridge gives them', () => {
  const join = (r, id) => r.state.find(e => e.type === 'm.room.member' && e.state_key === id)
  const tobias = room(chat('Tobias Barker').id)
  assert.deepEqual(join(tobias, '@whatsapp_15550100202:local-whatsapp.localhost').content['com.beeper.bridge.identifiers'], ['tel:+15550100202'])
  assert.equal('com.beeper.bridge.identifiers' in join(tobias, world.app.matrix.userID).content, false)
  // A world of its own: an email, and a user name the bridge would give
  // under its network's scheme, which is listed instead.
  const copy = structuredClone(world)
  const c = copy.chats.find(x => x.title === 'Tobias Barker')
  const p = c.participants.find(x => x.phoneNumber)
  Object.assign(p, { email: 'tobias@example.invalid', username: 'tobias' })
  const converted = convertWorld(copy, { now: NOW })
  const member = converted.payload.data.rooms.find(r => r.room_id === c.id).state
    .find(e => e.type === 'm.room.member' && e.state_key === p.id)
  assert.deepEqual(member.content['com.beeper.bridge.identifiers'], ['tel:+15550100202', 'mailto:tobias@example.invalid'])
  assert.match(converted.skipped.join('\n'), /username: the bridge gives it under the network's own scheme/)
})

test('a merged chat is a union room naming its members', () => {
  const merged = world.chats.find(c => c.merge?.defaultChatID)
  const r = room(merged.id)
  assert.equal(r.state.find(e => e.type === 'm.room.create').content.type, 'com.beeper.union')
  assert.deepEqual(r.state.filter(e => e.type === 'm.space.child').map(e => e.state_key), merged.merge.chatIDs)
  assert.deepEqual(out.postStart.mergeDefaults, [{ chatID: merged.id, defaultChatID: merged.merge.defaultChatID }])
  const ids = out.payload.data.rooms.map(x => x.room_id)
  for (const id of merged.merge.chatIDs) assert.ok(ids.indexOf(id) < ids.indexOf(merged.id), 'members come first')
})

test('what has no Matrix event is listed, not dropped silently', () => {
  const text = out.skipped.join('\n')
  assert.match(text, /world\.bridges: \d+ entries/)
  assert.match(text, /world\.contacts: \d+ entries/)
  assert.match(text, /localChatID and message IDs/)
  assert.doesNotMatch(text, /label|messageExpirySeconds|transcription|typeless/)
})

test('a member who left the chat leaves where the world says so', () => {
  const c = chat('Design team 🎨')
  const m = c.messages.find(x => x.text === 'Oscar left the chat')
  const leave = room(c.id).timeline.find(e => e.event_id === m._eventID)
  assert.equal(leave.type, 'm.room.member')
  assert.equal(leave.content.membership, 'leave')
  assert.equal(leave.state_key, m.senderID)
  assert.equal(order(leave), Number(m.sortKey))
  assert.equal(leave.unsigned.prev_content.membership, 'join')
})

test('a disappearing timer is the room state the bridge sets', () => {
  const c = world.chats.find(x => x.messageExpirySeconds != null)
  const timer = room(c.id).state.find(e => e.type === 'com.beeper.disappearing_timer')
  assert.deepEqual(timer.content, { type: 'after_send', timer: c.messageExpirySeconds * 1000 })
})

test('labels are label spaces of their chats, with the labels feature on', () => {
  for (const label of world.labels) {
    const r = room(label.id)
    const create = r.state.find(e => e.type === 'm.room.create')
    assert.equal(create.content.type, 'm.space')
    assert.equal(create.content['com.beeper.label'], true)
    assert.equal(r.state.find(e => e.type === 'm.room.name').content.name, label.name)
    const children = r.state.filter(e => e.type === 'm.space.child').map(e => e.state_key)
    assert.deepEqual(children, world.chats.filter(x => x.labels?.some(l => l.id === label.id)).map(x => x.id))
  }
  const flags = out.payload.data.account_data.events.find(e => e.type === 'localhost.com.beeper.feature_flags')
  assert.equal(flags.content.features['*']['labels-v2'], true)
})

test('transcriptions arrive in their own room, in a sync after the messages', () => {
  assert.equal(out.payloads[0], out.payload)
  const [r] = out.payloads[1].data.rooms
  assert.equal(r.room_id, '!transcriptions:beeper.local')
  assert.equal(r.state.find(e => e.type === 'm.room.create').content.type, 'com.beeper.transcriptions')
  const c = chat('Design team 🎨')
  const m = c.messages.find(x => x.attachments?.[0]?.transcription)
  const t = r.timeline.find(e => e.content['com.beeper.relates_to'].event_id === m._eventID)
  assert.equal(t.type, 'com.beeper.transcription')
  assert.equal(t.sender, world.app.matrix.userID)
  assert.equal(t.content['com.beeper.relates_to'].room_id, c.id)
  assert.deepEqual(t.content['m.text'], [{ body: m.attachments[0].transcription.transcription }])
  assert.equal(t.content['com.beeper.transcription.model'], m.attachments[0].transcription.engine)
  assert.equal(t.content['com.beeper.transcription.language'], m.attachments[0].transcription.language)
})

test('capabilities go back to the room features they are served from', () => {
  const caps = chat('Household 👨‍👩‍👧').capabilities
  const f = capabilitiesToFeatures(caps)
  assert.equal(f.max_text_length, caps.maxTextLength)
  assert.equal(f.edit_max_age, caps.editMaxAge)
  assert.deepEqual(f.file['m.image'].mime_types, caps.attachments['m.image'].mimeTypes)
  assert.deepEqual(f.disappearing_timer.types, ['after_send'])
  assert.deepEqual(f.state['m.room.name'], caps.state.title)
})

test('HTML bodies get a plain body beside them', () => {
  assert.equal(htmlToPlain('<a href="x">@Robin</a> you &amp; me<br>yes'), '@Robin you & me\nyes')
})

test('the long history is the same for the same seed, and goes through the conversion', () => {
  const a = historyChat(world, 300, { seed: 7 })
  assert.deepEqual(historyChat(world, 300, { seed: 7 }), a)
  assert.notDeepEqual(historyChat(world, 300, { seed: 8 }).messages, a.messages)
  assert.equal(a.messages.length, 300)
  assert.ok(a.messages.at(-1).senderID !== world.app.matrix.userID, 'the unread tail is the partner\'s')
  const converted = convertWorld({ ...world, labels: [], chats: [a] }, { now: NOW })
  assert.equal(converted.payload.data.rooms.length, 1)
  const r = converted.payload.data.rooms[0]
  assert.equal(r.timeline.filter(e => e.type === 'm.room.message' && !e.content['m.new_content']).length, 300)
})
