// Unit tests for beeper-el.mjs against stub server objects.
// Run: node --test server-patch/test/*.test.mjs
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { fileURLToPath, pathToFileURL } from 'node:url'
import path from 'node:path'

const here = path.dirname(fileURLToPath(import.meta.url))
const mod = await import(pathToFileURL(path.join(here, '..', 'beeper-el.mjs')).href)

const SELF = '@me:example.org'
const CHAT = '!room:example.org'
const GROUP = '!group:example.org'
const UNION = '!union:example.org'
// A chat on the Beeper account itself, with no bridge.
const MATRIX = '!matrix:beeper.local'
// A Matrix chat you have already left.
const MATRIX_LEFT = '!left:beeper.local'

class FakeBCE extends Error {
  constructor(message, code, statusCode = 500) {
    super(message)
    this.code = code
    this.statusCode = statusCode
  }
}
const createErrorResponse = err => (err instanceof FakeBCE
  ? { message: err.message, code: err.code }
  : { message: String(err?.message ?? err), code: 'UNKNOWN_ERROR' })

// Mirrors the shape of tools.mapMessage: senderName falls back to senderID and
// types outside the exposed set are dropped.
async function fakeMapMessage(m, _ctx) {
  this.mapMessageCalls = (this.mapMessageCalls ?? 0) + 1
  return {
    id: String(m.id),
    chatID: m.threadID,
    senderID: String(m.senderID),
    senderName: m.knownName ?? String(m.senderID),
    sortKey: String(m.sortKey ?? m.id),
    type: m.extra?.type === 'TEXT' ? 'TEXT' : undefined,
    ...(Array.isArray(m.attachments) && !m.extra?.viewLimitedMedia
      ? { attachments: m.attachments.map(a => ({ id: a.id, type: a.type, duration: a.duration })) }
      : {}),
  }
}

const makeServer = (overrides = {}) => {
  const logs = []
  const calls = []
  const rows = overrides.rows ?? [
    { participant_id: '@left:example.org', full_name: 'Departed Person', has_exited: 1 },
    { participant_id: '@nick:example.org', full_name: 'Full Name', nickname: 'Nick' },
  ]
  const subscribers = new Map()
  const messages = overrides.messages ?? {}
  // Merged chats: union room ID to its member room IDs; local chat IDs.
  const unions = overrides.unions ?? { [UNION]: ['!a:example.org'] }
  const localIDs = { 42: '!c:example.org' }
  // The saved chat rows GET /v1/chats/{id} reads (chatPreviewRepo.find).
  const saved = {}
  const savedRow = id => (saved[id] ??= { id, title: 'x', isMarkedUnread: false, unreadCount: 0, lastReadMessageSortKey: '1', ...overrides.saved?.[id] })
  const tools = {
    async getChat({ chatID }) {
      calls.push(['getChat', chatID])
      return { ...savedRow(localIDs[chatID] ?? chatID) }
    },
    // tools.ts markChatRead and markChatUnread: the platform call, then the
    // chat as saved, before any echo (callPAPIAndRefreshChat).
    async markChatRead(input) {
      await this.callPAPIForChat(input.chatID, 'sendReadReceipt', input.messageID)
      return this.getChat({ chatID: input.chatID, maxParticipantCount: 100 })
    },
    async markChatUnread(input) {
      await this.callPAPIForChat(input.chatID, 'markAsUnread', input.messageID)
      return this.getChat({ chatID: input.chatID, maxParticipantCount: 100 })
    },
    mapMessage: fakeMapMessage,
    async mapChat(thread) {
      return { id: thread.id, title: 'x' }
    },
    async getChatMeta(id) {
      if (id === 'missing') return { meta: null, error: new FakeBCE(`Chat not found: ${id}`, 'NOT_FOUND', 404) }
      const chatID = localIDs[id] ?? id
      return { meta: { chatID, accountID: unions[chatID] || chatID === MATRIX || chatID === MATRIX_LEFT ? 'hungryserv' : 'acct', localChatID: '1' }, error: null }
    },
    async callPAPIForChat(chatID, methodName, ...args) {
      calls.push(['papi', chatID, methodName, ...args])
      if (methodName === 'getThread') {
        return chatID === GROUP
          ? { result: { id: chatID, type: 'group', participants: { items: [] } }, error: null }
          : { result: { id: chatID, type: 'single', participants: { items: [{ id: SELF, isSelf: true }, { id: '@other:example.org' }] } }, error: null }
      }
      if (methodName === 'getMessage') return { result: messages[args[0]] ?? null, error: null }
      if (methodName === 'getMessages') return { result: { items: [] }, error: null }
      return { result: undefined, error: null }
    },
  }
  // BeeperClient.withRoomSyncContext with a RoomSyncContext reduced to
  // what matters here: upsert(partial) sends chat.upserted at once, as
  // stateSyncRoomState does, and finalize writes the row afterwards.
  const syncRoom = async (roomID, origin, callback) => {
    const pending = {}
    const ctx = {
      upsert(partial) {
        Object.assign(pending, partial)
        const ws = server.wsEventsServer
        if (ws) ws.processMappedEvent({ type: 'chat.upserted', chatID: roomID, ids: [roomID] }, ws.getSubscribedTargets(roomID))
      },
    }
    await callback(ctx)
    await new Promise(resolve => setTimeout(resolve, 5))
    Object.assign(savedRow(roomID), pending)
    return true
  }
  // The echo of a write: one sync payload for roomID after delay ms.
  const echo = (roomID, partial, delay = 10) => new Promise((resolve, reject) => {
    setTimeout(() => beeperClient.withRoomSyncContext(roomID, 'sync', async ctx => ctx.upsert(partial)).then(resolve, reject), delay)
  })
  const beeperClient = {
    state: { user_id: SELF },
    withRoomSyncContext: syncRoom,
    chatPreviewRepo: {
      async find(id) {
        if (id === 'missing') return undefined
        const thread = unions[id]
          ? { id, type: 'single', extra: { roomType: 'com.beeper.union' } }
          : id === MATRIX_LEFT
            ? { id, type: 'group', extra: {}, participants: { items: [{ id: SELF, isSelf: true, hasExited: true }] } }
            : { id, type: id === GROUP ? 'group' : 'single', extra: {} }
        return { thread, accountID: unions[id] ? 'hungryserv' : 'acct' }
      },
    },
    spaceChildRepo: {
      getUnionMembers: async id => [...(unions[id] ?? [])],
      getUnionParentsForChild: async id => Object.keys(unions).filter(u => unions[u].includes(id)),
    },
    ...(overrides.noDirectState ? {} : {
      async sendStateEventToMatrixDirectly(...args) {
        calls.push(['stateDirect', ...args])
        // The homeserver echoes a new name; handleRoomName saves it.
        const [roomID, type, , content] = args
        if (type === 'm.room.name' && !overrides.noEcho) void echo(roomID, { title: JSON.parse(content).name })
      },
    }),
    indexDB: {
      async setThreadProp(...args) {
        calls.push(['setThreadProp', ...args])
      },
    },
    participantRepo: {
      async getParticipantsForRooms(accountID, roomIDs) {
        calls.push(['participants', accountID, ...roomIDs])
        if (overrides.participantsThrow) throw new Error('db down')
        return rows
      },
    },
    sdk: {
      async fetchRoomStateEvent(roomID, type, key) {
        calls.push(['state', roomID, type, key])
        return JSON.stringify({ type, state_key: key, content: { displayname: 'Network Bridge' } })
      },
    },
    async leaveRoom(roomID) {
      calls.push(['leaveRoom', roomID])
    },
    async forgetRoom(roomID) {
      calls.push(['forgetRoom', roomID])
      if (overrides.forgetThrows) throw new Error('forget refused')
    },
    bridgeStateManager: { bridgeAccounts: overrides.bridgeAccounts ?? [] },
    subscribeToAppEvents(handler, id) {
      subscribers.set(id, handler)
    },
    unsubscribeFromAppEvents(id) {
      subscribers.delete(id)
    },
    pas: {
      platformAPIStore: {
        getPlatformAPIAccount: () => overrides.account ?? {
          sendActivityIndicator() {}, acceptMessageRequest() {}, declineMessageRequest() {}, blockUser() {}, deleteThread() {},
        },
        async callMethod(arg) {
          calls.push(['callMethod', arg])
        },
      },
    },
    async sendPollResponse(...args) {
      calls.push(['sendPollResponse', ...args])
    },
  }
  const server = {
    beeperConnect: {
      tools,
      beeperClient,
      logger: {
        log: (...a) => logs.push(['log', ...a]),
        warn: (...a) => logs.push(['warn', ...a]),
        error: (...a) => logs.push(['error', ...a]),
      },
    },
    wsEventsServer: null,
    standardJSONParser: (_req, _res, next) => next(),
    requireAuth: _scopes => async (req, res, next) => {
      if (req.headers?.authorization !== 'Bearer good') {
        res.status(401).json(createErrorResponse(new FakeBCE('Unauthorized: Invalid or missing token', 'unauthorized', 401)))
        return
      }
      next()
    },
  }
  return { server, tools, beeperClient, logs, calls, subscribers, saved, savedRow, echo }
}

// A WSEventsServer reduced to its delivery: processMappedEvent with the
// 250 ms debounce of shouldDropAsDebouncedDuplicate, one subscribed socket.
// Each event sent records the saved row of its chat at that moment.
const makeWS = s => {
  const sent = []
  const state = { seq: 0 }
  const seen = new Map()
  return {
    sent,
    state,
    getSubscribedTargets: () => [{ ws: 'A', state }],
    send(_socket, payload) {
      sent.push({ ...JSON.parse(JSON.stringify(payload)), saved: { ...s.savedRow(payload.chatID) } })
    },
    async processMappedEvent(mapped, targets) {
      const key = JSON.stringify([mapped.type, mapped.chatID, [...mapped.ids].sort()])
      const now = Date.now()
      const previous = seen.get(key)
      seen.set(key, now)
      if (previous !== undefined && now - previous < 250) return
      for (const { ws, state: st } of targets) {
        st.seq += 1
        this.send(ws, { ...mapped, seq: st.seq, ts: new Date(now).toISOString() })
      }
    },
  }
}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

const request = (dispatch, { method = 'GET', path: p, body, auth = true, query = {} }) => new Promise((resolve, reject) => {
  const req = { method, path: p, body, query, headers: auth ? { authorization: 'Bearer good' } : {} }
  const res = {
    statusCode: 200,
    headersSent: false,
    status(code) { this.statusCode = code; return this },
    json(payload) { this.body = payload; this.headersSent = true; resolve({ status: this.statusCode, body: payload }) },
  }
  dispatch(req, res, err => (err ? reject(err) : resolve({ next: true })))
})

const install = s => mod.install(s.server, { createErrorResponse, BeeperConnectError: FakeBCE })

test('mapMessage wrapper adds the real type and the poll', async () => {
  const s = makeServer()
  install(s)
  const poll = {
    question: 'Lunch?',
    answers: [{ id: '1', text: 'Yes' }, { id: '2', text: 'No' }],
    kind: 'disclosed',
    maxSelections: 1,
    isFinal: false,
    responses: { 1: ['@a:example.org'], 2: [] },
    fallbackText: 'ignored',
  }
  const out = await s.tools.mapMessage({ id: 7, threadID: CHAT, senderID: '@nick:example.org', knownName: 'Nick', extra: { type: 'POLL', poll } }, {})
  assert.equal(out.type, 'POLL')
  assert.deepEqual(out.poll, {
    question: 'Lunch?',
    kind: 'disclosed',
    maxSelections: 1,
    isFinal: false,
    answers: [{ id: '1', text: 'Yes' }, { id: '2', text: 'No' }],
    responses: { 1: ['@a:example.org'], 2: [] },
  })

  const text = await s.tools.mapMessage({ id: 8, threadID: CHAT, senderID: '@nick:example.org', knownName: 'Nick', extra: { type: 'TEXT' } }, {})
  assert.equal(text.type, 'TEXT')
  assert.equal('poll' in text, false)
})

test('mapMessage wrapper resolves departed senders and bridge bots', async () => {
  const s = makeServer()
  install(s)
  const left = await s.tools.mapMessage({ id: 1, threadID: CHAT, senderID: '@left:example.org' }, {})
  assert.equal(left.senderName, 'Departed Person')

  const known = await s.tools.mapMessage({ id: 2, threadID: CHAT, senderID: '@nick:example.org', knownName: 'Nick' }, {})
  assert.equal(known.senderName, 'Nick')

  const bot = await s.tools.mapMessage({ id: 3, threadID: CHAT, senderID: '@whatsappbot:beeper.local' }, {})
  assert.equal(bot.senderName, 'Network Bridge')

  const stranger = await s.tools.mapMessage({ id: 4, threadID: CHAT, senderID: '@nobody:example.org' }, {})
  assert.equal(stranger.senderName, '@nobody:example.org')

  // One participant query per chat, served from cache afterwards.
  assert.equal(s.calls.filter(c => c[0] === 'participants').length, 1)
  assert.deepEqual(s.calls.find(c => c[0] === 'state'), ['state', CHAT, 'm.room.member', '@whatsappbot:beeper.local'])
})

test('mapMessage wrapper falls back to the original on errors', async () => {
  const s = makeServer({ participantsThrow: true })
  install(s)
  const out = await s.tools.mapMessage({ id: 1, threadID: CHAT, senderID: '@left:example.org', extra: { type: 'POLL', poll: 'not an object' } }, {})
  assert.equal(out.senderName, '@left:example.org')
  assert.equal(out.type, 'POLL')
  assert.equal('poll' in out, false)
  assert.ok(s.logs.some(l => l[0] === 'error' && l[1] === '[beeper-el]'))
})

test('mapMessage errors from the original still propagate unchanged', async () => {
  const s = makeServer()
  s.tools.mapMessage = async () => { throw new FakeBCE('boom', 'X', 500) }
  install(s)
  await assert.rejects(s.tools.mapMessage({ id: 1 }, {}), /boom/)
})

test('wrappers are idempotent', async () => {
  const s = makeServer()
  const d1 = install(s)
  const wrappedMessage = s.tools.mapMessage
  const wrappedChat = s.tools.mapChat
  const d2 = install(s)
  assert.equal(d1, d2)
  mod.installMessageWrappers(s.tools, null, { warn() {}, error() {}, log() {} })
  assert.equal(s.tools.mapMessage, wrappedMessage)
  assert.equal(s.tools.mapChat, wrappedChat)
  await s.tools.mapMessage({ id: 1, threadID: CHAT, senderID: '@nick:example.org', knownName: 'Nick' }, {})
  assert.equal(s.tools.mapMessageCalls, 1)
  assert.deepEqual([...s.subscribers.keys()].sort(), ['beeper-el-accounts', 'beeper-el-chat-list', 'beeper-el-drafts', 'beeper-el-typing', 'beeper-el-union'])
})

test('mapChat wrapper adds isMessageRequest', async () => {
  const s = makeServer()
  install(s)
  const request = await s.tools.mapChat({ id: CHAT, extra: { bridge: { channel: { 'com.beeper.message_request': true } } } })
  assert.equal(request.isMessageRequest, true)
  assert.equal(request.title, 'x')
  const normal = await s.tools.mapChat({ id: CHAT, extra: { bridge: { channel: {} } } })
  assert.equal(normal.isMessageRequest, false)
  const bare = await s.tools.mapChat({ id: CHAT })
  assert.equal(bare.isMessageRequest, false)
  assert.equal('networkIconURL' in bare, false)
})

test('mapChat wrapper says whether you have exited the chat', async () => {
  const s = makeServer()
  install(s)
  const items = (selfExited, otherExited = false) => [
    { id: '@other:example.org', isSelf: false, hasExited: otherExited },
    { id: SELF, isSelf: true, hasExited: selfExited },
  ]
  const removed = await s.tools.mapChat({ id: GROUP, participants: { items: items(true) } })
  assert.equal(removed.selfHasExited, true)
  const member = await s.tools.mapChat({ id: GROUP, participants: { items: items(false, true) } })
  assert.equal(member.selfHasExited, false)
  const bare = await s.tools.mapChat({ id: CHAT })
  assert.equal(bare.selfHasExited, false)
})

test('mapChat wrapper says whether the bridge can block and report', async () => {
  const s = makeServer()
  install(s)
  const both = await s.tools.mapChat({ id: CHAT, features: { block_user: true, report_spam: true } })
  assert.equal(both.canBlockUser, true)
  assert.equal(both.canReportSpam, true)
  const block = await s.tools.mapChat({ id: CHAT, features: { block_user: true } })
  assert.equal(block.canBlockUser, true)
  assert.equal(block.canReportSpam, false)
  // Spam is reported only while blocking.
  const report = await s.tools.mapChat({ id: CHAT, features: { report_spam: true } })
  assert.equal(report.canBlockUser, false)
  assert.equal(report.canReportSpam, false)
  const bare = await s.tools.mapChat({ id: CHAT })
  assert.equal(bare.canBlockUser, false)
  assert.equal(bare.canReportSpam, false)
})

test('mapChat wrapper adds the network icon the bridge gives', async () => {
  const s = makeServer()
  install(s)
  const icon = 'mxc://maunium.net/abc'
  const chat = await s.tools.mapChat({ id: CHAT, extra: { bridge: { protocol: { id: 'discordgo', avatar_url: icon } } } })
  assert.equal(chat.networkIconURL, icon)
  const none = await s.tools.mapChat({ id: CHAT, extra: { bridge: { protocol: { id: 'viber', avatar_url: '' } } } })
  assert.equal('networkIconURL' in none, false)
})

test('mapChat wrapper falls back to the original on errors', async () => {
  const s = makeServer()
  install(s)
  const thread = { id: CHAT }
  Object.defineProperty(thread, 'extra', { get() { throw new Error('bad thread') } })
  const chat = await s.tools.mapChat(thread)
  assert.deepEqual(chat, { id: CHAT, title: 'x' })
})

const typingEvents = (...events) => [{ type: 'chat_sync_received', accountID: 'acct', events }]

test('typing handler pushes chat.typing and bumps seq', () => {
  const s = makeServer()
  install(s)
  const handler = s.subscribers.get('beeper-el-typing')
  assert.equal(typeof handler, 'function')

  // No WebSocket server yet: nothing happens, nothing throws.
  handler(typingEvents({ type: 'user_activity', activityType: 'typing', threadID: CHAT, participantID: '@a:example.org', durationMs: 60000 }))

  const sent = []
  const stateA = { seq: 4 }
  const stateB = { seq: 0 }
  s.server.wsEventsServer = {
    getSubscribedTargets: chatID => (chatID === CHAT ? [{ ws: 'A', state: stateA }, { ws: 'B', state: stateB }] : []),
    send: (ws, payload) => sent.push([ws, JSON.parse(JSON.stringify(payload))]),
  }
  handler(typingEvents(
    { type: 'user_activity', activityType: 'typing', threadID: CHAT, participantID: '@a:example.org', durationMs: 60000 },
    { type: 'user_activity', activityType: 'typing', threadID: CHAT, participantID: SELF, durationMs: 60000 },
    { type: 'user_activity', activityType: 'online', threadID: CHAT, participantID: '@a:example.org' },
    { type: 'message', threadID: CHAT },
    { type: 'user_activity', activityType: 'none', threadID: CHAT, participantID: '@a:example.org' },
    { type: 'user_activity', activityType: 'typing', threadID: '!elsewhere:example.org', participantID: '@a:example.org' },
  ))
  handler([{ type: 'state_updated' }])

  assert.equal(sent.length, 4)
  const [first, second, third, fourth] = sent
  assert.equal(first[0], 'A')
  assert.equal(second[0], 'B')
  assert.match(first[1].ts, /^\d{4}-\d\d-\d\dT/)
  delete first[1].ts
  assert.deepEqual(first[1], { type: 'chat.typing', seq: 5, chatID: CHAT, participantID: '@a:example.org', typing: true, durationMs: 60000 })
  assert.equal(second[1].seq, 1)
  assert.deepEqual([third[0], third[1].seq, third[1].typing, third[1].durationMs], ['A', 6, false, 0])
  assert.deepEqual([fourth[0], fourth[1].seq], ['B', 2])
  assert.equal(stateA.seq, 6)
  assert.equal(stateB.seq, 2)
})

test('typing handler swallows errors from the WebSocket server', () => {
  const s = makeServer()
  install(s)
  s.server.wsEventsServer = { getSubscribedTargets() { throw new Error('ws broke') }, send() {} }
  s.subscribers.get('beeper-el-typing')(typingEvents({ type: 'user_activity', activityType: 'typing', threadID: CHAT, participantID: '@a:example.org' }))
  assert.ok(s.logs.some(l => l[0] === 'error'))
})

test('union handler announces a merged chat whose members changed', () => {
  const s = makeServer()
  install(s)
  const handler = s.subscribers.get('beeper-el-union')
  assert.equal(typeof handler, 'function')

  // No WebSocket server yet: nothing happens, nothing throws.
  handler([{ type: 'union_child_updated', roomID: UNION, childRoomID: CHAT, added: true }])

  const sent = []
  const state = { seq: 2 }
  s.server.wsEventsServer = {
    getSubscribedTargets: () => [{ ws: 'A', state }],
    send: (ws, payload) => sent.push([ws, JSON.parse(JSON.stringify(payload))]),
  }
  handler([{ type: 'union_child_updated', roomID: UNION, childRoomID: CHAT, added: false }])
  handler([{ type: 'union_state_updated', roomID: UNION, content: { rooms: [CHAT] } }])
  handler([{ type: 'label_child_updated', roomID: '!label:example.org', childRoomID: CHAT, added: true }])
  handler([{ type: 'chat_sync_received', accountID: 'acct', events: [] }])

  const shown = sent.map(([ws, payload]) => {
    assert.match(payload.ts, /^\d{4}-\d\d-\d\dT/)
    delete payload.ts
    return [ws, payload]
  })
  assert.deepEqual(shown, [
    ['A', { type: 'chat.upserted', chatID: UNION, ids: [UNION], seq: 3 }],
    ['A', { type: 'chat.upserted', chatID: CHAT, ids: [CHAT], seq: 4 }],
    ['A', { type: 'chat.upserted', chatID: UNION, ids: [UNION], seq: 5 }],
  ])
  assert.equal(state.seq, 5)
})

test('union handler swallows errors from the WebSocket server', () => {
  const s = makeServer()
  install(s)
  s.server.wsEventsServer = { getSubscribedTargets() { throw new Error('ws broke') }, send() {} }
  s.subscribers.get('beeper-el-union')([{ type: 'union_state_updated', roomID: UNION, content: { rooms: [] } }])
  assert.ok(s.logs.some(l => l[0] === 'error'))
})

// A BridgeAccount as BridgeStateManager keeps it, reduced to what counts.
const bridgeAccount = (accountID, state, extra = {}) => ({
  bridgeID: 'local-dummy', accountID, displayName: 'Dummy', disabled: false,
  bridge: { type: 'dummy', provider: 'local', state: 'RUNNING' },
  state: { state, message: extra.message, shouldShowErrorToUser: state !== 'CONNECTED' },
  profile: {}, ...extra,
})

// A server whose tools.listChats answers what it lists, with API accounts
// (platformAPIStore.getInstances) IDS.
const chatListServer = ids => {
  const s = makeServer()
  s.beeperClient.pas.platformAPIStore.getInstances = () => ids
  s.tools.listChats = async function (input) {
    s.calls.push(['listChats', input])
    return { items: ids.length ? [{ id: CHAT }] : [], hasMore: false }
  }
  return s
}

const settledWithin = (promise, ms) => Promise.race([promise.then(() => true), sleep(ms).then(() => false)])

test('the chat list waits for the accounts after a start', async () => {
  const ids = []
  const s = chatListServer(ids)
  install(s)
  const listed = s.tools.listChats({ limit: 25 })
  assert.equal(await settledWithin(listed, 30), false, 'no answer while no account is loaded')

  // Another app event does not end the wait.
  s.subscribers.get('beeper-el-chat-list')([{ type: 'state_updated', state: {} }])
  assert.equal(await settledWithin(listed, 30), false)

  // loadBridgeAccounts made the accounts, then announced them.
  ids.push('discordgo.1')
  s.subscribers.get('beeper-el-chat-list')(bridgeStates(bridgeAccount('ba_alice', 'CONNECTED')))
  assert.deepEqual((await listed).items, [{ id: CHAT }])
  assert.deepEqual(s.calls.filter(c => c[0] === 'listChats'), [['listChats', { limit: 25 }]])

  // Later lists do not wait.
  assert.equal(await settledWithin(s.tools.listChats({}), 30), true)
})

test('the chat list does not wait when the accounts are there at install', async () => {
  const s = chatListServer(['discordgo.1'])
  install(s)
  assert.equal(await settledWithin(s.tools.listChats({}), 30), true)
})

test('the chat list stops waiting for accounts once a wait runs out', async () => {
  const s = chatListServer([])
  const logs = []
  const log = { log() {}, warn: (...a) => logs.push(a), error() {} }
  const gate = mod.createAccountsGate(s.server, log, { timeoutMs: 40 })
  assert.equal(mod.installChatListWait(s.tools, gate, log), true)
  const started = Date.now()
  assert.deepEqual((await s.tools.listChats({})).items, [])
  assert.ok(Date.now() - started >= 40)
  assert.equal(logs.length, 1)
  assert.equal(gate.isOpen(), true)
  assert.equal(await settledWithin(s.tools.listChats({}), 30), true, 'no second wait')
})

const bridgeStates = (...bridgeAccounts) => [{ type: 'bridge_states_updated', bridgeAccounts, provisioningCapabilities: {} }]

test('accounts handler pushes accounts.updated when an account changes', () => {
  const alice = bridgeAccount('ba_alice', 'CONNECTED')
  const s = makeServer({ bridgeAccounts: [alice] })
  install(s)
  const handler = s.subscribers.get('beeper-el-accounts')
  assert.equal(typeof handler, 'function')

  // No WebSocket server yet: nothing happens, nothing throws.
  handler(bridgeStates(bridgeAccount('ba_alice', 'TRANSIENT_DISCONNECT')))

  const sent = []
  const stateA = { seq: 7 }
  const stateB = { seq: 0 }
  s.server.wsEventsServer = {
    getAppStateSubscribedTargets: () => [{ ws: 'A', state: stateA }, { ws: 'B', state: stateB }, { ws: 'C' }],
    getSubscribedTargets: () => { throw new Error('not for accounts') },
    send: (ws, payload) => sent.push([ws, JSON.parse(JSON.stringify(payload))]),
  }
  // The same states as the last event seen: nothing new.
  handler(bridgeStates(bridgeAccount('ba_alice', 'TRANSIENT_DISCONNECT')))
  assert.equal(sent.length, 0)
  // Back to connected: both sockets hear of it.
  handler(bridgeStates(alice))
  // A change of the error text alone counts; other app events do not.
  handler(bridgeStates(bridgeAccount('ba_alice', 'CONNECTED', { message: 'Slow' })))
  handler([{ type: 'state_updated' }, { type: 'chat_sync_received', events: [] }])
  // A new login, and the same list again in another order.
  const bob = bridgeAccount('ba_bob', 'CONNECTING')
  handler(bridgeStates(bridgeAccount('ba_alice', 'CONNECTED', { message: 'Slow' }), bob))
  handler(bridgeStates(bob, bridgeAccount('ba_alice', 'CONNECTED', { message: 'Slow' })))
  // Disabled, and then removed.
  handler(bridgeStates(bridgeAccount('ba_alice', 'CONNECTED', { message: 'Slow', disabled: true }), bob))
  handler(bridgeStates(bob))

  const shown = sent.map(([ws, payload]) => {
    assert.match(payload.ts, /^\d{4}-\d\d-\d\dT/)
    return [ws, payload.type, payload.seq, Object.keys(payload).sort().join()]
  })
  const both = (a, b) => [['A', 'accounts.updated', a, 'seq,ts,type'], ['B', 'accounts.updated', b, 'seq,ts,type']]
  assert.deepEqual(shown, [...both(8, 1), ...both(9, 2), ...both(10, 3), ...both(11, 4), ...both(12, 5)])
  assert.equal(stateA.seq, 12)
})

test('accounts handler pushes the first change after install', () => {
  const s = makeServer({ bridgeAccounts: [bridgeAccount('ba_alice', 'CONNECTED')] })
  const sent = []
  s.server.wsEventsServer = {
    getAppStateSubscribedTargets: () => [{ ws: 'A', state: { seq: 0 } }],
    send: (ws, payload) => sent.push(payload.type),
  }
  install(s)
  const handler = s.subscribers.get('beeper-el-accounts')
  // Start-up reloads the list unchanged: nothing to say.
  handler(bridgeStates(bridgeAccount('ba_alice', 'CONNECTED')))
  assert.deepEqual(sent, [])
  handler(bridgeStates(bridgeAccount('ba_alice', 'BAD_CREDENTIALS')))
  assert.deepEqual(sent, ['accounts.updated'])
})

test('accounts handler logs and swallows errors from the WebSocket server', () => {
  const s = makeServer()
  install(s)
  const handler = s.subscribers.get('beeper-el-accounts')
  s.server.wsEventsServer = { getAppStateSubscribedTargets() { throw new Error('ws broke') }, send() {} }
  handler(bridgeStates(bridgeAccount('ba_alice', 'CONNECTED')))
  assert.ok(s.logs.some(l => l[0] === 'error' && String(l[2]).includes('accounts push failed')))
  // A server without the method says so rather than guessing.
  s.server.wsEventsServer = { send() { throw new Error('must not send') } }
  handler(bridgeStates(bridgeAccount('ba_alice', 'UNKNOWN_ERROR')))
  assert.ok(s.logs.some(l => l[0] === 'error' && String(l[2]).includes('getAppStateSubscribedTargets')))
})

test('info route needs no auth', async () => {
  const s = makeServer()
  const dispatch = install(s)
  globalThis.AppVersion = '4.3.352'
  const res = await request(dispatch, { path: '/beeper-el/info', auth: false })
  assert.deepEqual(res, { status: 200, body: { name: 'beeper-el', serverVersion: '4.3.352' } })
})

test('without withRoomSyncContext the answers stay stock and a warning is logged', async () => {
  const s = makeServer()
  delete s.beeperClient.withRoomSyncContext
  const res = await request(install(s), { path: '/beeper-el/info', auth: false })
  assert.deepEqual(res.body, { name: 'beeper-el', serverVersion: globalThis.AppVersion ?? null })
  assert.equal(s.tools.markChatRead.name, 'markChatRead')
  assert.ok(s.logs.some(l => l[0] === 'warn' && /withRoomSyncContext not found/.test(l.slice(1).join(' '))))
})

test('other paths fall through to the server', async () => {
  const s = makeServer()
  const dispatch = install(s)
  assert.deepEqual(await request(dispatch, { path: '/v1/chats' }), { next: true })
  assert.deepEqual(await request(dispatch, { path: '/beeper-el/unknown' }), { next: true })
  assert.deepEqual(await request(dispatch, { method: 'GET', path: `/beeper-el/chats/${CHAT}/accept` }), { next: true })
})

test('write routes refuse requests without a token', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const res = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}/accept`, auth: false })
  assert.equal(res.status, 401)
  assert.equal(res.body.code, 'unauthorized')
  assert.equal(s.calls.length, 0)
})

test('accept, decline and typing call the internal methods', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const enc = encodeURIComponent(CHAT)
  assert.deepEqual(await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/accept` }), { status: 200, body: { success: true } })
  assert.deepEqual(await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/decline` }), { status: 200, body: { success: true } })
  assert.deepEqual(await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/typing`, body: { typing: true } }), { status: 200, body: { success: true } })
  assert.deepEqual(await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/typing`, body: { typing: false } }), { status: 200, body: { success: true } })
  assert.deepEqual(s.calls, [
    ['papi', CHAT, 'acceptMessageRequest'],
    ['papi', CHAT, 'declineMessageRequest'],
    ['callMethod', { accountID: 'acct', methodName: 'sendActivityIndicator', args: ['typing', CHAT] }],
    ['callMethod', { accountID: 'acct', methodName: 'sendActivityIndicator', args: ['none', CHAT] }],
  ])
  const bad = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/typing`, body: { typing: 'yes' } })
  assert.deepEqual(bad, { status: 400, body: { message: 'typing must be a boolean', code: 'INVALID_INPUT' } })
})

test('errors use the server error shape', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const missing = await request(dispatch, { method: 'POST', path: '/beeper-el/chats/missing/accept' })
  assert.deepEqual(missing, { status: 404, body: { message: 'Chat not found: missing', code: 'NOT_FOUND' } })

  const s2 = makeServer({ account: {} })
  const d2 = install(s2)
  const unsupported = await request(d2, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}/accept` })
  assert.equal(unsupported.status, 400)
  assert.equal(unsupported.body.code, 'NOT_SUPPORTED')

  s.tools.callPAPIForChat = async () => { throw new Error('bridge exploded') }
  const crash = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}/decline` })
  assert.deepEqual(crash, { status: 500, body: { message: 'bridge exploded', code: 'UNKNOWN_ERROR' } })
})

test('an SDK error answers 500, not the homeserver\'s status', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const accept = () => request(dispatch, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}/accept` })
  s.tools.callPAPIForChat = async () => { throw Object.assign(new Error('M_NOT_FOUND'), { name: 'SDKError', statusCode: 404 }) }
  assert.equal((await accept()).status, 500)
  s.tools.callPAPIForChat = async () => { throw new FakeBCE('Chat not found', 'NOT_FOUND', 404) }
  assert.equal((await accept()).status, 404)
})

test('DELETE chats/:chatID deletes through deleteThread, for everyone only when asked', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const del = query => request(dispatch, { method: 'DELETE', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}`, query })
  assert.deepEqual(await del({}), { status: 200, body: { success: true, left: false } })
  assert.deepEqual(await del({ forEveryone: 'false' }), { status: 200, body: { success: true, left: false } })
  assert.deepEqual(await del({ forEveryone: 'true' }), { status: 200, body: { success: true, left: false } })
  assert.deepEqual(s.calls, [
    ['papi', CHAT, 'deleteThread', false],
    ['papi', CHAT, 'deleteThread', false],
    ['papi', CHAT, 'deleteThread', true],
  ])
  const bad = await del({ forEveryone: 'yes' })
  assert.deepEqual(bad, { status: 400, body: { message: 'forEveryone must be true or false', code: 'INVALID_INPUT' } })
  // Any other method on the chat's path is not the patch's.
  assert.deepEqual(await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}` }), { next: true })
  const missing = await request(dispatch, { method: 'DELETE', path: '/beeper-el/chats/missing' })
  assert.deepEqual(missing, { status: 404, body: { message: 'Chat not found: missing', code: 'NOT_FOUND' } })
  const noToken = await request(dispatch, { method: 'DELETE', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}`, auth: false })
  assert.equal(noToken.status, 401)
  assert.equal(s.calls.length, 3)
})

test('DELETE chats/:chatID leaves and forgets a Matrix chat and refuses merged chats', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const del = (chat, query = {}) => request(dispatch, { method: 'DELETE', path: `/beeper-el/chats/${encodeURIComponent(chat)}`, query })
  assert.deepEqual(await del(MATRIX), { status: 200, body: { success: true, left: true } })
  assert.deepEqual(s.calls, [['leaveRoom', MATRIX], ['forgetRoom', MATRIX]])
  assert.deepEqual(await del(MATRIX, { forEveryone: 'true' }), {
    status: 400,
    body: { message: 'A Matrix chat can only be left, not deleted for everyone', code: 'NOT_SUPPORTED' },
  })
  assert.deepEqual(await del(UNION), {
    status: 400,
    body: { message: 'A merged chat cannot be deleted; unmerge it first', code: 'NOT_SUPPORTED' },
  })
  assert.deepEqual(s.calls, [['leaveRoom', MATRIX], ['forgetRoom', MATRIX]])

  // A chat already left is only forgotten.
  s.calls.length = 0
  assert.deepEqual(await del(MATRIX_LEFT), { status: 200, body: { success: true, left: true } })
  assert.deepEqual(s.calls, [['forgetRoom', MATRIX_LEFT]])

  // A failed forget after leaving still answers success: the chat is left.
  const s3 = makeServer({ forgetThrows: true })
  const del3 = chat => request(install(s3), { method: 'DELETE', path: `/beeper-el/chats/${encodeURIComponent(chat)}` })
  assert.deepEqual(await del3(MATRIX), { status: 200, body: { success: true, left: true } })
  assert.deepEqual(s3.calls, [['leaveRoom', MATRIX], ['forgetRoom', MATRIX]])
  // When forgetting is all there is to do, its failure is the answer.
  assert.equal((await del3(MATRIX_LEFT)).status, 500)

  // A network that cannot delete chats says so.
  const s2 = makeServer({ account: {} })
  const unsupported = await request(install(s2), { method: 'DELETE', path: `/beeper-el/chats/${encodeURIComponent(CHAT)}` })
  assert.deepEqual(unsupported, { status: 400, body: { message: 'deleteThread is not supported for this chat\'s network', code: 'NOT_SUPPORTED' } })
})

test('block passes the spam flag and checks the participant', async () => {
  const s = makeServer()
  const dispatch = install(s)
  const enc = encodeURIComponent(CHAT)
  const ok = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/block`, body: { reportSpam: true } })
  assert.deepEqual(ok, { status: 200, body: { success: true } })
  assert.deepEqual(s.calls.at(-1), ['papi', CHAT, 'blockUser', true, true])

  await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/block`, body: { participantID: '@other:example.org' } })
  assert.deepEqual(s.calls.at(-1), ['papi', CHAT, 'blockUser', true, false])

  const wrong = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${enc}/block`, body: { participantID: '@someone:example.org' } })
  assert.equal(wrong.status, 400)
  const group = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(GROUP)}/block`, body: {} })
  assert.equal(group.status, 400)
  assert.equal(group.body.code, 'NOT_SUPPORTED')
})

test('poll-vote validates and sends the response against the poll event', async () => {
  const poll = { question: 'Q', answers: [{ id: 'a', text: 'A' }, { id: 'b', text: 'B' }], kind: 'disclosed', maxSelections: 1, isFinal: false, responses: {} }
  const s = makeServer({
    messages: {
      42: { id: '42', eventID: '$poll', extra: { type: 'POLL', poll } },
      43: { id: '43', eventID: '$text', extra: { type: 'TEXT' } },
      44: { id: '44', eventID: '$ended', extra: { type: 'POLL', poll: { ...poll, isFinal: true } } },
    },
  })
  const dispatch = install(s)
  const base = `/beeper-el/chats/${encodeURIComponent(CHAT)}/messages`
  const ok = await request(dispatch, { method: 'POST', path: `${base}/42/poll-vote`, body: { answerIDs: ['b'] } })
  assert.deepEqual(ok, { status: 200, body: { success: true } })
  assert.deepEqual(s.calls.at(-1), ['sendPollResponse', CHAT, '$poll', ['b']])

  const status = async (id, answerIDs) => (await request(dispatch, { method: 'POST', path: `${base}/${id}/poll-vote`, body: { answerIDs } })).status
  assert.equal(await status(42, ['a', 'b']), 400)
  assert.equal(await status(42, ['zzz']), 400)
  assert.equal(await status(42, 'a'), 400)
  assert.equal(await status(43, ['a']), 400)
  assert.equal(await status(44, ['a']), 400)
  assert.equal(await status(99, ['a']), 404)
})

test('mapMessage wrapper adds the Matrix event ID when there is one', async () => {
  const s = makeServer()
  install(s)
  const base = { threadID: CHAT, senderID: '@nick:example.org', knownName: 'Nick' }
  const top = await s.tools.mapMessage({ ...base, id: 1, eventID: '$abc', extra: { type: 'TEXT', eventID: '$abc' } }, {})
  assert.equal(top.eventID, '$abc')
  const extraOnly = await s.tools.mapMessage({ ...base, id: 2, extra: { type: 'TEXT', eventID: '$def' } }, {})
  assert.equal(extraOnly.eventID, '$def')
  const none = await s.tools.mapMessage({ ...base, id: 3, extra: { type: 'TEXT' } }, {})
  assert.equal('eventID' in none, false)
  const echo = await s.tools.mapMessage({ ...base, id: 4, eventID: 'local-echo-1', extra: { type: 'TEXT' } }, {})
  assert.equal('eventID' in echo, false)
})

test('mapMessage wrapper serves attachment durations kept in extra, in seconds', async () => {
  const s = makeServer()
  install(s)
  const base = { threadID: CHAT, senderID: '@nick:example.org', knownName: 'Nick' }
  const voice = await s.tools.mapMessage({ ...base, id: 1, extra: { type: 'VOICE' },
    attachments: [{ id: 'mxc://a', type: 'audio', extra: { caption: '', duration: 42500 } }] }, {})
  assert.equal(voice.attachments[0].duration, 42.5)
  // Stored by an older server, already in seconds: left as it is.
  const old = await s.tools.mapMessage({ ...base, id: 2, extra: { type: 'VIDEO' },
    attachments: [{ id: 'mxc://b', type: 'video', duration: 9.2, extra: { duration: 1 } }] }, {})
  assert.equal(old.attachments[0].duration, 9.2)
  const none = await s.tools.mapMessage({ ...base, id: 3, extra: { type: 'FILE' },
    attachments: [{ id: 'mxc://c', type: 'unknown', extra: { caption: '' } }] }, {})
  assert.equal(none.attachments[0].duration, undefined)
  const hidden = await s.tools.mapMessage({ ...base, id: 4, extra: { type: 'VIDEO', viewLimitedMedia: true },
    attachments: [{ id: 'mxc://d', type: 'video', extra: { duration: 3000 } }] }, {})
  assert.equal('attachments' in hidden, false)
})

// ---------------------------------------------------------------------------
// Merged chats
// ---------------------------------------------------------------------------

const A = '!a:example.org'
const B = '!b:example.org'
const C = '!c:example.org'
const OTHER_UNION = '!union2:example.org'
const mergeServer = (overrides = {}) => makeServer({
  unions: { [UNION]: [A, B], [OTHER_UNION]: ['!d:example.org'] },
  ...overrides,
})
const merge = (s, what, body, { chat = UNION, auth = true } = {}) =>
  request(install(s), { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(chat)}/merge/${what}`, body, auth })
const writes = s => s.calls.filter(c => c[0] === 'stateDirect' || c[0] === 'setThreadProp')

test('merge/members adds and removes members through union state', async () => {
  const s = mergeServer()
  // 42 is the local chat ID of C.
  const res = await merge(s, 'members', { chatIDs: [A, '42'] })
  assert.deepEqual(res, { status: 200, body: { success: true, added: [C], removed: [B] } })
  assert.deepEqual(writes(s), [
    ['stateDirect', UNION, 'm.space.child', C, '{"via":["beeper.com"]}'],
    ['stateDirect', UNION, 'm.space.child', B, '{}'],
  ])
  assert.deepEqual(mod.UNION_VIA, ['beeper.com'])

  // The same members, repeated or reordered: nothing to send.
  const s2 = mergeServer()
  const same = await merge(s2, 'members', { chatIDs: [B, A, A] })
  assert.deepEqual(same.body, { success: true, added: [], removed: [] })
  assert.deepEqual(writes(s2), [])
})

test('merge/members refuses what Desktop would not merge', async () => {
  const s = mergeServer()
  const status = async (body, opts) => {
    const res = await merge(s, 'members', body, opts)
    return [res.status, res.body.code]
  }
  for (const body of [undefined, {}, { chatIDs: A }, { chatIDs: [] }, { chatIDs: [A, 7] }, { chatIDs: [''] }]) {
    assert.deepEqual(await status(body), [400, 'INVALID_INPUT'])
  }
  assert.deepEqual(await status({ chatIDs: [A, 'missing'] }), [404, 'NOT_FOUND'])
  assert.deepEqual(await status({ chatIDs: [A, GROUP] }), [400, 'INVALID_INPUT'])
  assert.deepEqual(await status({ chatIDs: [A, OTHER_UNION] }), [400, 'INVALID_INPUT'])
  assert.deepEqual(await status({ chatIDs: [A, '!d:example.org'] }), [400, 'INVALID_INPUT'])
  assert.deepEqual(await status({ chatIDs: [A, UNION] }), [400, 'INVALID_INPUT'])
  // The chat named in the path must be a merged chat.
  assert.deepEqual(await status({ chatIDs: [A] }, { chat: CHAT }), [400, 'NOT_A_MERGED_CHAT'])
  assert.deepEqual(await status({ chatIDs: [A] }, { chat: 'missing' }), [404, 'NOT_FOUND'])
  assert.deepEqual(await status({ chatIDs: [A] }, { auth: false }), [401, 'unauthorized'])
  assert.deepEqual(writes(s), [])
})

test('merge/default stores the default member as a thread prop', async () => {
  const s = mergeServer()
  assert.deepEqual(await merge(s, 'default', { chatID: B }), { status: 200, body: { success: true } })
  assert.deepEqual(writes(s), [['setThreadProp', 'hungryserv', UNION, 'unionDefaultMemberRoomId', B]])

  const s2 = mergeServer({ unions: { [UNION]: [A, C] } })
  await merge(s2, 'default', { chatID: '42' })
  assert.deepEqual(writes(s2), [['setThreadProp', 'hungryserv', UNION, mod.UNION_DEFAULT_PROP, C]])

  const s3 = mergeServer()
  const status = async (body, opts) => {
    const res = await merge(s3, 'default', body, opts)
    return [res.status, res.body.code]
  }
  for (const body of [undefined, { chatID: 3 }, { chatID: '' }, { chatID: C }, { chatID: 'missing' }]) {
    assert.deepEqual(await status(body), [400, 'INVALID_INPUT'])
  }
  assert.deepEqual(await status({ chatID: A }, { chat: CHAT }), [400, 'NOT_A_MERGED_CHAT'])
  assert.deepEqual(await status({ chatID: A }, { auth: false }), [401, 'unauthorized'])
  assert.deepEqual(writes(s3), [])
})

test('merge/name sets the union room name straight on Matrix', async () => {
  const s = mergeServer()
  const res = await merge(s, 'name', { name: '  Sophie  ' })
  assert.deepEqual([res.status, res.body.success, res.body.chat.id, res.body.chat.title], [200, true, UNION, 'Sophie'])
  assert.deepEqual(writes(s), [['stateDirect', UNION, 'm.room.name', '', '{"name":"Sophie"}']])

  const s2 = mergeServer()
  for (const body of [undefined, { name: '' }, { name: '   ' }, { name: 5 }]) {
    const res = await merge(s2, 'name', body)
    assert.deepEqual([res.status, res.body.code], [400, 'INVALID_INPUT'])
  }
  const plain = await merge(s2, 'name', { name: 'X' }, { chat: CHAT })
  assert.deepEqual(plain, { status: 400, body: { message: 'Not a merged chat', code: 'NOT_A_MERGED_CHAT' } })
  assert.deepEqual(writes(s2), [])
})

test('merge routes say so when the server cannot write union state', async () => {
  const s = mergeServer({ noDirectState: true })
  const res = await merge(s, 'name', { name: 'X' })
  assert.deepEqual([res.status, res.body.code], [400, 'NOT_SUPPORTED'])
  const members = await merge(s, 'members', { chatIDs: [A, C] })
  assert.deepEqual([members.status, members.body.code], [400, 'NOT_SUPPORTED'])
  s.server.beeperConnect.beeperClient.sendStateEventToMatrixDirectly = async () => { throw new Error('M_FORBIDDEN') }
  const failed = await merge(s, 'name', { name: 'X' })
  assert.deepEqual(failed, { status: 500, body: { message: 'M_FORBIDDEN', code: 'UNKNOWN_ERROR' } })
})

test('merge/default says so when the server cannot set a thread prop', async () => {
  const s = mergeServer()
  delete s.server.beeperConnect.beeperClient.indexDB.setThreadProp
  const res = await merge(s, 'default', { chatID: B })
  assert.deepEqual([res.status, res.body.code], [400, 'NOT_SUPPORTED'])
  const s2 = mergeServer()
  delete s2.server.beeperConnect.beeperClient.indexDB
  const res2 = await merge(s2, 'default', { chatID: B })
  assert.deepEqual([res2.status, res2.body.code], [400, 'NOT_SUPPORTED'])
  assert.deepEqual(writes(s), [])
  assert.deepEqual(writes(s2), [])
})

test('merge/members stops at the first state write that fails', async () => {
  const s = mergeServer()
  let sent = 0
  s.server.beeperConnect.beeperClient.sendStateEventToMatrixDirectly = async (...args) => {
    if (++sent === 2) throw new Error('M_FORBIDDEN')
    s.calls.push(['stateDirect', ...args])
  }
  // Adds C, then removes B: the removal fails.
  const res = await merge(s, 'members', { chatIDs: [A, '42'] })
  assert.deepEqual(res, { status: 500, body: { message: 'M_FORBIDDEN', code: 'UNKNOWN_ERROR' } })
  // The addition went out and stays; nothing after the failure is sent.
  assert.deepEqual(writes(s), [['stateDirect', UNION, 'm.space.child', C, '{"via":["beeper.com"]}']])
  assert.equal(sent, 2)
})

// ---------------------------------------------------------------------------
// chat.upserted after saving, and answers after applying
// ---------------------------------------------------------------------------

const upserts = ws => ws.sent.filter(e => e.type === 'chat.upserted')

test('stock delivery sends chat.upserted before saving and drops the rest', async () => {
  // The gap the module closes, on the fakes without it.
  const s = makeServer()
  s.server.wsEventsServer = makeWS(s)
  await s.echo(CHAT, { unreadCount: 0, lastReadMessageSortKey: '9' }, 0)
  await s.echo(CHAT, { isMarkedUnread: false }, 0)
  const sent = upserts(s.server.wsEventsServer)
  assert.equal(sent.length, 1)
  assert.equal(sent[0].saved.lastReadMessageSortKey, '1')
})

test('chat.upserted is held while the room syncs and sent once after finalize', async () => {
  const s = makeServer()
  const ws = makeWS(s)
  s.server.wsEventsServer = ws
  install(s)
  const done = s.beeperClient.withRoomSyncContext(CHAT, 'sync', async ctx => {
    ctx.upsert({ isMarkedUnread: true })
    ctx.upsert({ title: 'New' })
    // Message events are not held.
    await ws.processMappedEvent({ type: 'message.upserted', chatID: CHAT, ids: ['1'] }, ws.getSubscribedTargets(CHAT))
    // Another room's events are not held either.
    await ws.processMappedEvent({ type: 'chat.upserted', chatID: GROUP, ids: [GROUP] }, ws.getSubscribedTargets(GROUP))
    assert.equal(upserts(ws).filter(e => e.chatID === CHAT).length, 0)
  })
  assert.equal(await done, true)
  const mine = upserts(ws).filter(e => e.chatID === CHAT)
  assert.equal(mine.length, 1)
  assert.deepEqual([mine[0].ids, mine[0].saved.isMarkedUnread, mine[0].saved.title], [[CHAT], true, 'New'])
  assert.deepEqual(ws.sent.map(e => [e.type, e.chatID, e.seq]), [
    ['message.upserted', CHAT, 1], ['chat.upserted', GROUP, 2], ['chat.upserted', CHAT, 3],
  ])
  // A sync that announces nothing sends nothing.
  await s.beeperClient.withRoomSyncContext(CHAT, 'sync', async () => {})
  assert.equal(upserts(ws).filter(e => e.chatID === CHAT).length, 1)
})

test('a burst within 250 ms still delivers the final state', async () => {
  const s = makeServer()
  const ws = makeWS(s)
  s.server.wsEventsServer = ws
  install(s)
  // Marking read: the receipt, then m.marked_unread false, ms apart.
  await s.echo(CHAT, { unreadCount: 0, lastReadMessageSortKey: '9' }, 0)
  await s.echo(CHAT, { isMarkedUnread: false }, 0)
  await s.echo(CHAT, { title: 'Last' }, 0)
  const sent = upserts(ws)
  assert.equal(sent.length, 3)
  assert.deepEqual(sent.map(e => e.seq), [1, 2, 3])
  assert.equal(sent.at(-1).saved.title, 'Last')
  assert.equal(sent[0].saved.lastReadMessageSortKey, '9')
})

test('overlapping syncs of one room send one chat.upserted at the end', async () => {
  const s = makeServer()
  const ws = makeWS(s)
  s.server.wsEventsServer = ws
  install(s)
  let release
  const gate = new Promise(resolve => { release = resolve })
  const outer = s.beeperClient.withRoomSyncContext(CHAT, 'sync', async ctx => {
    ctx.upsert({ title: 'One' })
    await gate
  })
  await s.echo(CHAT, { isMarkedUnread: true }, 0)
  assert.equal(upserts(ws).length, 0)
  release()
  await outer
  assert.equal(upserts(ws).length, 1)
  assert.deepEqual([upserts(ws)[0].saved.title, upserts(ws)[0].saved.isMarkedUnread], ['One', true])
})

test('a failed sync still sends what it held', async () => {
  const s = makeServer()
  const ws = makeWS(s)
  s.server.wsEventsServer = ws
  install(s)
  await assert.rejects(s.beeperClient.withRoomSyncContext(CHAT, 'sync', async ctx => {
    ctx.upsert({ title: 'Half' })
    throw new Error('payload broke')
  }), /payload broke/)
  assert.equal(upserts(ws).length, 1)
})

test('a merged chat member change is held with its room sync', async () => {
  const s = makeServer()
  const ws = makeWS(s)
  s.server.wsEventsServer = ws
  install(s)
  const handler = s.subscribers.get('beeper-el-union')
  await s.beeperClient.withRoomSyncContext(UNION, 'sync', async ctx => {
    ctx.upsert({ title: 'U' })
    // Sent from finalize: the union room is held, the member goes at once.
    handler([{ type: 'union_child_updated', roomID: UNION, childRoomID: CHAT, added: true }])
    assert.deepEqual(upserts(ws).map(e => e.chatID), [CHAT])
  })
  assert.deepEqual(upserts(ws).map(e => e.chatID), [CHAT, UNION])
})

test('unread answers with the chat once it is saved', async () => {
  const s = makeServer()
  install(s)
  const started = Date.now()
  const answer = s.tools.markChatUnread({ chatID: CHAT })
  // The echo, 30 ms after the call returned.
  void s.echo(CHAT, { isMarkedUnread: true }, 30)
  const chat = await answer
  assert.equal(chat.isMarkedUnread, true)
  assert.equal(s.savedRow(CHAT).isMarkedUnread, true)
  assert.ok(Date.now() - started >= 30)
  assert.ok(s.calls.some(c => c[0] === 'papi' && c[2] === 'markAsUnread'))
})

test('read answers once the mark and the read position are saved', async () => {
  const s = makeServer({ saved: { [CHAT]: { isMarkedUnread: true, unreadCount: 2 } } })
  install(s)
  const answer = s.tools.markChatRead({ chatID: CHAT })
  // The receipt first, then m.marked_unread false: the answer waits for both.
  void s.echo(CHAT, { unreadCount: 0, lastReadMessageSortKey: '9' }, 10)
  void s.echo(CHAT, { isMarkedUnread: false }, 40)
  const chat = await answer
  assert.deepEqual([chat.isMarkedUnread, chat.unreadCount, chat.lastReadMessageSortKey], [false, 0, '9'])

  // Read through an older message: the position moves, unreads stay.
  const s2 = makeServer({ saved: { [CHAT]: { unreadCount: 5 } } })
  install(s2)
  const partial = s2.tools.markChatRead({ chatID: CHAT, messageID: '3' })
  void s2.echo(CHAT, { unreadCount: 2, lastReadMessageSortKey: '3' }, 10)
  assert.deepEqual([(await partial).unreadCount, s2.calls.find(c => c[2] === 'sendReadReceipt')[3]], [2, '3'])

  // Nothing to wait for when the chat is read already.
  const s3 = makeServer()
  install(s3)
  const started = Date.now()
  assert.equal((await s3.tools.markChatRead({ chatID: CHAT })).unreadCount, 0)
  assert.ok(Date.now() - started < 1000)
})

test('answers give up after the timeout with the chat as it is', async () => {
  const s = makeServer()
  const tracker = mod.createSyncTracker()
  const quiet = { log() {}, warn() {}, error() {} }
  assert.equal(mod.installSavedAnswers(s.tools, tracker, quiet, { timeoutMs: 40 }), true)
  const started = Date.now()
  const chat = await s.tools.markChatUnread({ chatID: CHAT })
  assert.ok(Date.now() - started >= 40)
  assert.equal(chat.isMarkedUnread, false)

  // A sync of another room does not end the wait early.
  const other = s.tools.markChatUnread({ chatID: CHAT })
  tracker.enter(GROUP)
  tracker.leave(GROUP)
  assert.equal((await other).isMarkedUnread, false)

  // merge/name: the name is sent; the answer is the chat as it is.
  const m = mergeServer({ noEcho: true })
  const dispatch = mod.createDispatcher(m.server, { createErrorResponse, BeeperConnectError: FakeBCE }, quiet,
    { tracker, timeoutMs: 40 })
  const res = await request(dispatch, { method: 'POST', path: `/beeper-el/chats/${encodeURIComponent(UNION)}/merge/name`, body: { name: 'Late' } })
  assert.deepEqual([res.status, res.body.success, res.body.chat.title], [200, true, 'x'])
  assert.deepEqual(writes(m), [['stateDirect', UNION, 'm.room.name', '', '{"name":"Late"}']])
})

test('waitForSaved wakes on each finished sync of the room', async () => {
  const tracker = mod.createSyncTracker()
  let value = 0
  const reads = []
  const wait = mod.waitForSaved(tracker, CHAT, async () => { reads.push(value); return value }, v => v === 2, 5000)
  await sleep(5)
  value = 1
  tracker.enter(CHAT)
  tracker.leave(CHAT)
  await sleep(5)
  value = 2
  tracker.enter(CHAT)
  tracker.leave(CHAT)
  assert.equal(await wait, 2)
  assert.deepEqual(reads, [0, 1, 2])
  // Nobody is left waiting.
  assert.equal(tracker.leave(CHAT), false)
})

test('local-dummy switch reports the flag on and keeps the others', async () => {
  const lifecycle = {
    calls: 0,
    async getFeatures() { this.calls++; return { 'bridge:local-dummy': false, other: 1 } },
  }
  assert.equal(mod.installLocalDummySwitch(lifecycle), true)
  assert.equal(mod.installLocalDummySwitch(lifecycle), true)
  assert.deepEqual(await lifecycle.getFeatures(), { 'bridge:local-dummy': true, other: 1 })
  assert.equal(lifecycle.calls, 1)
  assert.equal(mod.installLocalDummySwitch(undefined), false)
  assert.equal(mod.installLocalDummySwitch({}), false)
})

test('local-dummy switch is requested only by its file beside the module', async () => {
  const { mkdtempSync, writeFileSync, rmSync } = await import('node:fs')
  const os = await import('node:os')
  const dir = mkdtempSync(path.join(os.tmpdir(), 'beeper-el-'))
  try {
    const moduleURL = pathToFileURL(path.join(dir, 'beeper-el.mjs')).href
    assert.equal(mod.localDummyRequested(moduleURL), false)
    writeFileSync(path.join(dir, mod.LOCAL_DUMMY_SWITCH_FILE), '')
    assert.equal(mod.localDummyRequested(moduleURL), true)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

// tools.patchChat and getChat as in 4.3.352 (tools.ts:1757-1836, 2236,
// connect/drafts.ts): the draft is checked against the stored prop and
// echoed, but not stored; a read maps the stored prop.
const draftServer = () => {
  const props = new Map()
  const calls = []
  const key = (accountID, chatID) => `${accountID}\0${chatID}`
  const indexDB = {
    async replaceThreadProp(accountID, chatID, name, value) {
      calls.push(['replace', chatID, name])
      props.set(key(accountID, chatID), { ...props.get(key(accountID, chatID)), [name]: JSON.parse(JSON.stringify(value)) })
    },
    async deleteThreadProp(accountID, chatID, name) {
      calls.push(['delete', chatID, name])
      const { [name]: _, ...rest } = props.get(key(accountID, chatID)) ?? {}
      props.set(key(accountID, chatID), rest)
    },
  }
  const stored = chatID => props.get(key('acc', chatID))?.draft ?? null
  const mapDraft = record => {
    if (!record?.contents?.length) return null
    const text = record.contents.find(c => c.msgtype === 'm.text')
    const atts = record.contents.map(c => c.__unsynced_extra__?.attachment).filter(Boolean)
    return {
      text: text?.formatted_body ?? '',
      attachments: atts.length ? Object.fromEntries(atts.map(a => [a.id, a])) : undefined,
    }
  }
  const tools = {
    async getChatMeta(chatID) {
      return chatID === 'missing' ? { error: new FakeBCE('Chat not found', 'NOT_FOUND', 404) } : { meta: { chatID, accountID: 'acc' } }
    },
    async getChat({ chatID }) { return { id: chatID, title: 'x', draft: mapDraft(stored(chatID)) } },
    async patchChat({ chatID, draft, title }) {
      const { error } = await this.getChatMeta(chatID)
      if (error) throw error
      let returned
      if (draft !== undefined) {
        const current = mapDraft(stored(chatID))
        const html = draft?.text ? `<p>${draft.text}</p>` : null
        const atts = draft?.attachments
        if ((html || atts) && current) throw new FakeBCE('Cannot overwrite a non-empty draft.', 'DRAFT_NOT_EMPTY', 409)
        returned = html || atts ? { text: html ?? '', attachments: atts } : null
      }
      const chat = { ...(await this.getChat({ chatID })), ...(title ? { title } : {}) }
      return returned !== undefined ? { ...chat, draft: returned } : chat
    },
  }
  return { tools, indexDB, calls, stored }
}

test('draftRecord holds the text and attachments as Desktop stores them', () => {
  const record = mod.draftRecord(
    { text: '<p>hi <b>you</b></p><p>a &amp; b&#33;<br>c</p>', attachments: { a1: { id: 'a1', type: 'file', mimeType: 'image/png', fileName: 'x.png', fileSize: 3 } } },
    { revisionID: 'r1', now: 42 })
  assert.deepEqual(record, {
    'com.beeper.revision_id': 'r1',
    ts: 42,
    contents: [
      { msgtype: 'm.text', body: 'hi you\na & b!\nc', format: 'org.matrix.custom.html', formatted_body: '<p>hi <b>you</b></p><p>a &amp; b&#33;<br>c</p>' },
      {
        msgtype: 'm.image', body: 'x.png', info: { mimetype: 'image/png', size: 3 },
        __unsynced_extra__: { attachment: { id: 'a1', type: 'file', mimeType: 'image/png', fileName: 'x.png', fileSize: 3 } },
      },
    ],
  })
  assert.equal(mod.draftRecord({ text: '<p></p>' }).contents[0].body, '<p></p>')
  assert.equal(typeof mod.draftRecord({ text: 'a' })['com.beeper.revision_id'], 'string')
  assert.equal(mod.draftRecord({ text: '', attachments: undefined }), null)
  assert.equal(mod.draftRecord(null), null)
})

test('a draft set by PATCH is kept and read back, and clearing removes it', async () => {
  const s = draftServer()
  const quiet = { log() {}, warn() {}, error() {} }
  assert.equal(mod.installDraftStore(s.tools, () => s.indexDB, quiet), true)
  assert.equal(mod.installDraftStore(s.tools, () => s.indexDB, quiet), true)

  const set = await s.tools.patchChat({ chatID: CHAT, draft: { text: 'hello' } })
  assert.equal(set.draft.text, '<p>hello</p>')
  assert.equal(s.stored(CHAT).contents[0].body, 'hello')
  assert.equal(s.stored(CHAT).contents[0].formatted_body, '<p>hello</p>')
  assert.deepEqual((await s.tools.getChat({ chatID: CHAT })).draft, { text: '<p>hello</p>', attachments: undefined })

  // Now that it is kept, the server's own overwrite check sees it.
  await assert.rejects(s.tools.patchChat({ chatID: CHAT, draft: { text: 'other' } }), { code: 'DRAFT_NOT_EMPTY' })

  const cleared = await s.tools.patchChat({ chatID: CHAT, draft: null })
  assert.equal(cleared.draft, null)
  assert.equal(s.stored(CHAT), null)
  assert.equal((await s.tools.getChat({ chatID: CHAT })).draft, null)

  // A PATCH without a draft writes nothing; one with only attachments keeps them.
  s.calls.length = 0
  await s.tools.patchChat({ chatID: CHAT, title: 'T' })
  assert.deepEqual(s.calls, [])
  const att = { id: 'a1', type: 'file', mimeType: 'text/plain', fileName: 'n.txt', fileSize: 1 }
  await s.tools.patchChat({ chatID: CHAT, draft: { attachments: { a1: att } } })
  assert.deepEqual((await s.tools.getChat({ chatID: CHAT })).draft, { text: '', attachments: { a1: att } })
  assert.deepEqual(s.calls, [['replace', CHAT, 'draft']])
})

test('a draft that cannot be kept fails the PATCH, or is left to the server', async () => {
  const s = draftServer()
  const warned = []
  const log = { log() {}, warn: m => warned.push(m), error() {} }
  s.indexDB.replaceThreadProp = async () => { throw new Error('disk full') }
  mod.installDraftStore(s.tools, () => s.indexDB, log)
  await assert.rejects(s.tools.patchChat({ chatID: CHAT, draft: { text: 'x' } }), /disk full/)
  await assert.rejects(s.tools.patchChat({ chatID: 'missing', draft: { text: 'x' } }), { code: 'NOT_FOUND' })

  // Without the database's writers, the server's own answer stands.
  const t = draftServer()
  mod.installDraftStore(t.tools, () => undefined, log)
  assert.equal((await t.tools.patchChat({ chatID: CHAT, draft: { text: 'x' } })).draft.text, '<p>x</p>')
  assert.match(warned.join('\n'), /draft is not kept/)
  assert.equal(mod.installDraftStore({}, () => undefined, log), false)
})

// The server around drafts sync: thread props and key values in memory,
// the CAS write of BeeperClient.setRoomDraftAccountData, app events and
// chat.upserted pushes.
const OTHER = '!other:example.org'
const syncServer = ({ device = 'EMACSDEV' } = {}) => {
  const props = new Map()
  const keyValues = new Map()
  const key = (accountID, chatID) => `${accountID}\0${chatID}`
  const get = (accountID, chatID) => props.get(key(accountID, chatID)) ?? {}
  const set = (accountID, chatID, value) => props.set(key(accountID, chatID), value)
  const accountOf = new Map()
  const indexDB = {
    async getThreadPropsForAccount(accountID) {
      return [...props].filter(([k]) => k.startsWith(`${accountID}\0`)).map(([k, v]) => [k.split('\0')[1], JSON.stringify(v)])
    },
    async replaceThreadProp(accountID, chatID, name, value) {
      accountOf.set(chatID, accountID)
      set(accountID, chatID, { ...get(accountID, chatID), [name]: JSON.parse(JSON.stringify(value)) })
    },
    async deleteThreadProp(accountID, chatID, name) {
      const { [name]: _, ...rest } = get(accountID, chatID)
      set(accountID, chatID, rest)
    },
    async getKeyValue(k) { return keyValues.get(k) },
    async setKeyValue(k, v) { keyValues.set(k, v) },
    db: {
      async all() {
        return [...props].filter(([, v]) => v.syncedDraft && v.syncedDraft.isApplied === false)
          .map(([k, v]) => ({ accountID: k.split('\0')[0], threadID: k.split('\0')[1], record: JSON.stringify(v.syncedDraft.record) }))
      },
    },
  }
  // The homeserver's com.beeper.draft per room.
  const remote = new Map()
  const pushes = []
  const upserted = []
  const subscribers = new Map()
  const bc = {
    state: { device_id: device },
    indexDB,
    async setRoomDraftAccountData(roomID, json, expect) {
      const current = remote.get(roomID)
      pushes.push({ roomID, record: JSON.parse(json), expect })
      if ((current?.['com.beeper.revision_id'] ?? '') !== expect) return JSON.stringify(current)
      remote.set(roomID, JSON.parse(json))
      return ''
    },
    subscribeToAppEvents(fn, id) { subscribers.set(id, fn) },
    unsubscribeFromAppEvents(id) { subscribers.delete(id) },
  }
  const server = {
    beeperConnect: { beeperClient: bc },
    wsEventsServer: {
      getSubscribedTargets: chatID => [{ ws: chatID, state: { seq: 0 } }],
      send: (_socket, payload) => upserted.push(payload.chatID),
    },
  }
  // What the server does with a record from sync: park it, then the event.
  const receive = async (accountID, roomID, record) => {
    remote.set(roomID, record)
    await indexDB.replaceThreadProp(accountID, roomID, 'syncedDraft', { record, isApplied: false })
    subscribers.get('beeper-el-drafts')?.([{ type: 'draft_sync_received', accountID, threadID: roomID, record }])
  }
  const localDraft = (accountID, roomID, text) => mod.draftRecord(text == null ? null : { text: `<p>${text}</p>` })
  return { server, indexDB, get, remote, pushes, upserted, receive, localDraft, keyValues }
}

const draftText = props => props.draft?.contents?.[0]?.formatted_body ?? null
const quietLog = { log() {}, warn() {}, error() {} }

test('a local draft is shared once, after a pause, as Desktop shares it', async () => {
  const s = syncServer()
  const drafts = mod.createDraftSync(s.server, quietLog, { delayMs: 10 })
  await drafts.start()
  // beeper.el's clear-then-set: one push, of the draft.
  await s.indexDB.deleteThreadProp('acc', CHAT, 'draft')
  drafts.schedule('acc', CHAT)
  const record = { ...s.localDraft('acc', CHAT, 'hi'), contents: [{ ...s.localDraft('acc', CHAT, 'hi').contents[0], __unsynced_extra__: { x: 1 } }] }
  await s.indexDB.replaceThreadProp('acc', CHAT, 'draft', record)
  drafts.schedule('acc', CHAT)
  await sleep(30)
  await drafts.idle()
  assert.equal(s.pushes.length, 1)
  const pushed = s.pushes[0]
  assert.equal(pushed.expect, '')
  assert.equal(pushed.record.device_id, 'EMACSDEV')
  assert.equal(pushed.record['com.beeper.revision_id'], record['com.beeper.revision_id'])
  assert.deepEqual(pushed.record.contents, [{ msgtype: 'm.text', body: 'hi', format: 'org.matrix.custom.html', formatted_body: '<p>hi</p>' }])
  assert.deepEqual(s.get('acc', CHAT).syncedDraft, { record: pushed.record, isApplied: true })

  // In sync: nothing more to push.
  drafts.schedule('acc', CHAT)
  await sleep(30)
  await drafts.idle()
  assert.equal(s.pushes.length, 1)

  // Cleared: a tombstone, against the shared revision.
  await s.indexDB.deleteThreadProp('acc', CHAT, 'draft')
  drafts.schedule('acc', CHAT)
  await sleep(30)
  await drafts.idle()
  assert.equal(s.pushes.length, 2)
  assert.equal(s.pushes[1].expect, record['com.beeper.revision_id'])
  assert.equal(s.pushes[1].record.contents, undefined)

  // The Beeper account's own chats are not shared.
  await s.indexDB.replaceThreadProp('hungryserv', OTHER, 'draft', s.localDraft('hungryserv', OTHER, 'x'))
  drafts.schedule('hungryserv', OTHER)
  await sleep(30)
  await drafts.idle()
  assert.equal(s.pushes.length, 2)
})

test('a draft from another device is applied, held while the local one is unshared, and announced', async () => {
  const s = syncServer()
  const drafts = mod.createDraftSync(s.server, quietLog, { delayMs: 10 })
  await drafts.start()
  const remote = rev => ({ 'com.beeper.revision_id': rev, device_id: 'PHONE', contents: [{ msgtype: 'm.text', body: `from ${rev}` }] })

  await s.receive('acc', CHAT, remote('r1'))
  await drafts.idle()
  assert.deepEqual(s.get('acc', CHAT).draft.contents, remote('r1').contents)
  assert.equal(s.get('acc', CHAT).syncedDraft.isApplied, true)
  assert.deepEqual(s.upserted, [CHAT])

  // A newer one replaces it, and a clear there clears it here: the server
  // parks each before the event, so the decision is on what was shared.
  await s.receive('acc', CHAT, remote('r1b'))
  await drafts.idle()
  assert.deepEqual(s.get('acc', CHAT).draft.contents, remote('r1b').contents)
  await s.receive('acc', CHAT, { 'com.beeper.revision_id': 'r1c', device_id: 'PHONE' })
  await drafts.idle()
  assert.equal(s.get('acc', CHAT).draft, undefined)
  assert.deepEqual(s.upserted, [CHAT, CHAT, CHAT])
  await s.receive('acc', CHAT, remote('r1'))
  await drafts.idle()
  s.upserted.length = 0
  s.upserted.push(CHAT)

  // Our own echo changes nothing.
  const own = { ...remote('r2'), device_id: 'EMACSDEV' }
  await s.receive('acc', CHAT, own)
  await drafts.idle()
  assert.equal(s.get('acc', CHAT).draft['com.beeper.revision_id'], 'r1')
  assert.deepEqual(s.upserted, [CHAT])

  // Typed here, not yet shared: the next one is held, and blocks the push.
  const o = syncServer()
  const d2 = mod.createDraftSync(o.server, quietLog, { delayMs: 10 })
  await d2.start()
  await o.receive('acc', CHAT, remote('r1'))
  await d2.idle()
  await o.indexDB.replaceThreadProp('acc', CHAT, 'draft', o.localDraft('acc', CHAT, 'mine'))
  await o.receive('acc', CHAT, remote('r3'))
  await d2.idle()
  assert.equal(draftText(o.get('acc', CHAT)), '<p>mine</p>')
  assert.equal(o.get('acc', CHAT).syncedDraft.isApplied, false)
  d2.schedule('acc', CHAT)
  await sleep(30)
  await d2.idle()
  assert.equal(o.pushes.length, 0)

  // Once the local draft is cleared (the message sent), the held one comes in.
  await o.indexDB.deleteThreadProp('acc', CHAT, 'draft')
  d2.schedule('acc', CHAT)
  await sleep(30)
  await d2.idle()
  assert.deepEqual(o.get('acc', CHAT).draft.contents, remote('r3').contents)
  assert.equal(o.get('acc', CHAT).syncedDraft.isApplied, true)
})

test('a lost compare-and-swap takes the winning record as one that arrived', async () => {
  const s = syncServer()
  const drafts = mod.createDraftSync(s.server, quietLog, { delayMs: 10 })
  await drafts.start()
  s.remote.set(CHAT, { 'com.beeper.revision_id': 'theirs', device_id: 'PHONE', contents: [{ msgtype: 'm.text', body: 'theirs' }] })
  await s.indexDB.replaceThreadProp('acc', CHAT, 'draft', s.localDraft('acc', CHAT, 'mine'))
  drafts.schedule('acc', CHAT)
  await sleep(30)
  await drafts.idle()
  assert.equal(s.pushes.length, 1)
  // Local changes not shared: held, local kept.
  assert.equal(draftText(s.get('acc', CHAT)), '<p>mine</p>')
  assert.deepEqual(s.get('acc', CHAT).syncedDraft, { record: s.remote.get(CHAT), isApplied: false })
})

test('switched off, drafts stay here; switched on, held ones are decided', async () => {
  const s = syncServer()
  const drafts = mod.createDraftSync(s.server, quietLog, { delayMs: 10 })
  await drafts.start()
  assert.equal(await drafts.setEnabled(false), false)
  assert.equal(s.keyValues.get(mod.DRAFT_SYNC_KEY), false)
  await s.indexDB.replaceThreadProp('acc', CHAT, 'draft', s.localDraft('acc', CHAT, 'mine'))
  drafts.schedule('acc', CHAT)
  const record = { 'com.beeper.revision_id': 'r1', device_id: 'PHONE', contents: [{ msgtype: 'm.text', body: 'theirs' }] }
  await s.receive('acc', OTHER, record)
  await sleep(30)
  await drafts.idle()
  assert.equal(s.pushes.length, 0)
  assert.equal(s.get('acc', OTHER).draft, undefined)

  // The choice is kept across a restart.
  const again = mod.createDraftSync(s.server, quietLog, { delayMs: 10 })
  await again.start()
  assert.equal(again.isEnabled(), false)

  assert.equal(await again.setEnabled(true), true)
  await again.idle()
  assert.deepEqual(s.get('acc', OTHER).draft.contents, record.contents)
})

test('drafts/sync switches drafts sync and checks its input', async () => {
  const s = makeServer()
  const calls = []
  const drafts = { setEnabled: async v => { calls.push(v); return v } }
  const dispatch = mod.createDispatcher(s.server, { createErrorResponse, BeeperConnectError: FakeBCE }, quietLog, { drafts })
  const ok = await request(dispatch, { method: 'POST', path: '/beeper-el/drafts/sync', body: { enabled: false } })
  assert.deepEqual([ok.status, ok.body], [200, { enabled: false }])
  const bad = await request(dispatch, { method: 'POST', path: '/beeper-el/drafts/sync', body: { enabled: 'no' } })
  assert.equal(bad.status, 400)
  const anon = await request(dispatch, { method: 'POST', path: '/beeper-el/drafts/sync', body: { enabled: true }, auth: false })
  assert.equal(anon.status, 401)
  assert.deepEqual(calls, [false])
})
