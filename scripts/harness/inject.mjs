// Make one message arrive in a harness server's chat, and check that the
// API serves it as the newest message and counts it unread.
//
// Usage: node inject.mjs [CHAT_ID]
// Environment: BEEPER_HARNESS_URL, BEEPER_HARNESS_TOKEN (set by run).
//
// Without CHAT_ID, takes the first read single chat on a bridged account.
// Exits 0 when the check passes.

const base = process.env.BEEPER_HARNESS_URL
const token = process.env.BEEPER_HARNESS_TOKEN
if (!base || !token) {
  console.error('inject.mjs: run it under scripts/harness/run')
  process.exit(2)
}

const api = async (method, path, body) => {
  const res = await fetch(base + path, {
    method,
    headers: { Authorization: `Bearer ${token}`, ...(body && { 'Content-Type': 'application/json' }) },
    body: body && JSON.stringify(body),
  })
  const json = await res.json().catch(() => null)
  if (!res.ok) throw new Error(`${method} ${path}: ${res.status} ${JSON.stringify(json)}`)
  return json
}
const enc = encodeURIComponent

let chatID = process.argv[2]
if (!chatID) {
  const { items } = await api('GET', '/v1/chats?limit=100')
  const chat = items.find(c => c.type === 'single' && c.accountID !== 'matrix' && c.unreadCount === 0
    && !c.isMessageRequest && c.participants.items.some(p => !p.isSelf))
  if (!chat) throw new Error('no read single chat on a bridged account to inject into')
  chatID = chat.id
}
const before = await api('GET', `/v1/chats/${enc(chatID)}`)
const sender = before.participants.items.find(p => !p.isSelf)?.id
if (!sender) throw new Error(`${chatID} has no one but you to send from`)
const page = await api('GET', `/v1/chats/${enc(chatID)}/messages`)
const newest = Math.max(0, ...page.items.map(m => Number(m.sortKey)))

const eventID = `$harness-inject-${Date.now()}`
const text = `Injected by the harness at ${new Date().toISOString()}`
await api('POST', '/beeper-el/harness/sync', {
  total_room_count: 1,
  data: {
    rooms: [{
      type: 0,
      room_id: chatID,
      timeline: [{
        type: 'm.room.message',
        sender,
        origin_server_ts: Date.now(),
        event_id: eventID,
        room_id: chatID,
        content: { msgtype: 'm.text', body: text },
        unsigned: { 'com.beeper.hs.order': newest + 1 },
      }],
    }],
    account_data: { events: [] },
  },
})

const deadline = Date.now() + 10_000
for (;;) {
  const [chat, msgs] = await Promise.all([
    api('GET', `/v1/chats/${enc(chatID)}`),
    api('GET', `/v1/chats/${enc(chatID)}/messages`),
  ])
  const top = msgs.items[0]
  const arrived = top?.text === text && top?.senderID === sender && top?.sortKey === String(newest + 1)
  if (arrived && chat.unreadCount === before.unreadCount + 1) {
    console.log(`inject: ${chatID} (${chat.title}): newest is the injected message, unread ${before.unreadCount} -> ${chat.unreadCount}`)
    process.exit(0)
  }
  if (Date.now() > deadline) {
    console.error(`inject: FAILED in ${chatID}: newest ${JSON.stringify(top)?.slice(0, 300)}, unread ${before.unreadCount} -> ${chat.unreadCount}`)
    process.exit(1)
  }
  await new Promise(r => setTimeout(r, 200))
}
