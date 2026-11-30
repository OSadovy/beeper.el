// beeper-el server extension for Beeper Server 4.3.352.
//
// Loaded by one line that apply.sh injects into the server's HTTP chunk.
// That line calls `install(server, helpers)` with the BeeperConnectHTTPServer
// instance and the server's own error helpers, and hands every request to the
// dispatcher returned here before Express's catch-all 404 handler.
//
// Nothing in this file may throw into the server: every entry point catches,
// logs with a "[beeper-el]" prefix and falls back to the server's behaviour.

import { randomUUID } from 'node:crypto'
import { existsSync } from 'node:fs'

// The offline harness (scripts/harness) runs the server with
// BEEPER_AGENT_HARNESS=true and puts harness.mjs beside this file.  Only
// then is it loaded; apply.sh never installs it.
const harness = process.env.BEEPER_AGENT_HARNESS === 'true'
  ? await import(new URL('./harness.mjs', import.meta.url).href).catch(error => ({ loadError: error }))
  : null

export const NAME = 'beeper-el'

const PREFIX = '/beeper-el'
const TYPING_SUBSCRIBER_ID = 'beeper-el-typing'
const UNION_SUBSCRIBER_ID = 'beeper-el-union'
const ACCOUNTS_SUBSCRIBER_ID = 'beeper-el-accounts'
const CHAT_LIST_SUBSCRIBER_ID = 'beeper-el-chat-list'
const WRAPPED = Symbol.for('beeper-el.wrapped')
const INSTALLED = Symbol.for('beeper-el.installed')
const DUMMY_SWITCHED = Symbol.for('beeper-el.local-dummy')

// How long a chat's participant names stay cached for sender-name lookups.
const NAME_CACHE_TTL_MS = 60_000
const NAME_CACHE_MAX_CHATS = 256

// Activity types from @beeper/platform-sdk's ActivityType enum.
const TYPING_ACTIVITIES = new Set(['typing', 'recording_voice', 'recording_video'])
const STOPPED_ACTIVITY = 'none'
// The m.typing path always sets 60000 for typing; other platforms may not.
const DEFAULT_TYPING_MS = 60_000

const MESSAGE_REQUEST_KEY = 'com.beeper.message_request'

// Merged chats ("unions"): a com.beeper.union room on the Beeper account whose
// m.space.child state lists the member rooms.  Beeper Desktop writes that state
// with `via` set to its constant ["beeper.com"] (load-stores sendSpaceChild).
const UNION_ROOM_TYPE = 'com.beeper.union'
export const UNION_VIA = Object.freeze(['beeper.com'])
// ThreadPropName.UNION_DEFAULT_MEMBER_ROOM_ID, read back as merge.defaultChatID.
export const UNION_DEFAULT_PROP = 'unionDefaultMemberRoomId'

// The internal account of Matrix chats on the Beeper account itself, with no
// bridge (BEEPER_ACCOUNT_ID; the API calls it "matrix").
const MATRIX_ACCOUNT_ID = 'hungryserv'

// Cloud bridge bots end in "bot:beeper.local"; local bridge bots start with
// "@_bridgebot:" (src/common/sdk-utils.ts, isBridgeBotMXID).
const isBridgeBotID = id => typeof id === 'string'
  && (/^@[a-z0-9-]{1,32}bot:beeper\.local$/.test(id) || id.startsWith('@_bridgebot:'))

const isRecord = v => v !== null && typeof v === 'object' && !Array.isArray(v)

const makeLog = server => {
  const logger = server?.beeperConnect?.logger
  const emit = (level, args) => {
    try {
      const fn = logger?.[level] ?? logger?.log ?? console[level] ?? console.log
      fn.call(logger ?? console, '[beeper-el]', ...args)
    } catch {
      // Logging must never be the thing that breaks a request.
    }
  }
  return {
    log: (...a) => emit('log', a),
    warn: (...a) => emit('warn', a),
    error: (...a) => emit('error', a),
  }
}

// ---------------------------------------------------------------------------
// Message and chat enrichment
// ---------------------------------------------------------------------------

export const mapPoll = poll => {
  if (!isRecord(poll)) return undefined
  const answers = Array.isArray(poll.answers)
    ? poll.answers.filter(isRecord).map(a => ({ id: String(a.id ?? ''), text: String(a.text ?? '') }))
    : []
  const responses = {}
  if (isRecord(poll.responses)) {
    for (const [answerID, voters] of Object.entries(poll.responses)) {
      if (Array.isArray(voters)) responses[answerID] = voters.filter(v => typeof v === 'string')
    }
  }
  return {
    question: String(poll.question ?? ''),
    kind: typeof poll.kind === 'string' ? poll.kind : null,
    maxSelections: typeof poll.maxSelections === 'number' ? poll.maxSelections : null,
    isFinal: !!poll.isFinal,
    answers,
    responses,
  }
}

export const isMessageRequestThread = thread =>
  thread?.extra?.bridge?.channel?.[MESSAGE_REQUEST_KEY] === true

// True when your own participant has exited the chat: you left, or were
// removed or banned.  The stock API drops exited participants, you
// included (tools.ts mapChat), and sets isReadOnly only for upgraded chats,
// low power levels and invites, so nothing else says you can no longer
// write here.  Beeper Desktop hides the composer in this case
// (selfParticipant.hasExited).  The thread here carries every participant
// row (ChatPreviewRepository participants_json).
export const selfHasExited = thread =>
  (thread?.participants?.items ?? []).some(p => p?.isSelf === true && p?.hasExited === true)

// Whether the bridge can block the other person of the chat, and report
// them as spam while blocking, as Beeper Desktop reads it (canBlockUser,
// canReportSpam): from the room's features, which the stock API keeps out
// of the chat's capabilities.  A room without features falls back to its
// protocol's defaults, and those never allow blocking.
export const blockFeatures = thread => {
  const features = isRecord(thread?.features) ? thread.features : {}
  const canBlockUser = features.block_user === true
  return { canBlockUser, canReportSpam: canBlockUser && features.report_spam === true }
}

// The icon the bridge gives its network, an mxc:// URL in the room's
// bridge info; Beeper Desktop reads it for its sidebar
// (getComputedSpacesFromRooms).  Not every bridge sets one.
export const networkIconURL = thread => {
  const url = thread?.extra?.bridge?.protocol?.avatar_url
  return typeof url === 'string' && url !== '' ? url : undefined
}

const participantRowName = row =>
  row?.nickname || row?.full_name || (row?.identifier_type && row?.identifier) || null

const createNameResolver = (server, log) => {
  const cache = new Map()

  const loadChat = async chatID => {
    const tools = server.beeperConnect.tools
    const bc = server.beeperConnect.beeperClient
    const { meta } = await tools.getChatMeta(chatID)
    const names = new Map()
    if (!meta) return { names, meta: null }
    // Unlike mapChat, this keeps participants who have left (has_exited = 1).
    const rows = await bc.participantRepo.getParticipantsForRooms(meta.accountID, [meta.chatID])
    for (const row of rows ?? []) {
      const id = row?.participant_id
      if (!id) continue
      const name = participantRowName(row)
      if (name && !names.get(id)) names.set(id, name)
    }
    return { names, meta }
  }

  const getEntry = chatID => {
    const now = Date.now()
    let entry = cache.get(chatID)
    if (entry && now - entry.at < NAME_CACHE_TTL_MS) return entry
    entry = { at: now, promise: loadChat(chatID), bots: new Map() }
    entry.promise.catch(() => {
      if (cache.get(chatID) === entry) cache.delete(chatID)
    })
    cache.delete(chatID)
    cache.set(chatID, entry)
    if (cache.size > NAME_CACHE_MAX_CHATS) cache.delete(cache.keys().next().value)
    return entry
  }

  const botName = async (entry, meta, senderID) => {
    if (!entry.bots.has(senderID)) {
      entry.bots.set(senderID, (async () => {
        try {
          const bc = server.beeperConnect.beeperClient
          let event = await bc.sdk.fetchRoomStateEvent(meta.chatID, 'm.room.member', senderID)
          if (typeof event === 'string') event = JSON.parse(event)
          const content = isRecord(event?.content) ? event.content : event
          const name = content?.displayname
          return typeof name === 'string' && name.trim() ? name.trim() : null
        } catch (error) {
          log.warn('bridge bot name lookup failed:', error?.message ?? error)
          return null
        }
      })())
    }
    return entry.bots.get(senderID)
  }

  return {
    async resolve(chatID, senderID) {
      if (!chatID || !senderID) return null
      const entry = getEntry(chatID)
      const { names, meta } = await entry.promise
      const name = names.get(senderID)
      if (name) return name
      if (meta && isBridgeBotID(senderID)) return await botName(entry, meta, senderID)
      return null
    },
    clear: () => cache.clear(),
  }
}

// mapAttachmentForConnect serves att.duration, which mapWithNewContent no
// longer sets: it keeps a new audio or video attachment's duration as the
// event's info.duration, in milliseconds, in att.extra.duration.  The API's
// duration is in seconds.  A newer server that maps extra.duration itself
// serves duration on new attachments without this.
export const withAttachmentDurations = (attachments, source) => {
  if (!Array.isArray(attachments) || !Array.isArray(source)
      || attachments.length !== source.length) return attachments
  let changed = false
  const out = attachments.map((a, i) => {
    const ms = source[i]?.extra?.duration
    if (!isRecord(a) || a.duration != null || typeof ms !== 'number' || !Number.isFinite(ms)) return a
    changed = true
    return { ...a, duration: ms / 1000 }
  })
  return changed ? out : attachments
}

export const enrichMessage = async (m, mapped, resolveName, onError) => {
  if (!isRecord(mapped) || !isRecord(m)) return mapped
  const extra = isRecord(m.extra) ? m.extra : {}
  const out = { ...mapped }

  if (out.type == null && typeof extra.type === 'string' && extra.type) out.type = extra.type

  const poll = mapPoll(extra.poll)
  if (poll) out.poll = poll

  const attachments = withAttachmentDurations(out.attachments, m.attachments)
  if (attachments !== out.attachments) out.attachments = attachments

  // roomMessageToMessage sets both from the eventID column; a non-$ value
  // would be a local echo ID, not a Matrix event ID.
  const eventID = m.eventID ?? extra.eventID
  if (typeof eventID === 'string' && eventID.startsWith('$')) out.eventID = eventID

  const senderID = m.senderID != null ? String(m.senderID) : undefined
  if (senderID && out.senderName === senderID && resolveName) {
    try {
      const name = await resolveName(String(m.threadID ?? out.chatID ?? ''), senderID)
      if (name) out.senderName = name
    } catch (error) {
      onError?.(error)
    }
  }
  return out
}

const wrapMethod = (target, name, makeWrapper) => {
  const current = target[name]
  if (typeof current !== 'function') return false
  if (current[WRAPPED]) return true
  const wrapper = makeWrapper(current)
  wrapper[WRAPPED] = current
  target[name] = wrapper
  return true
}

export const installMessageWrappers = (tools, resolver, log) => {
  const okMessage = wrapMessageMapper(tools, resolver, log)
  const okChat = wrapMethod(tools, 'mapChat', original => async function (thread, ...rest) {
    const chat = await original.call(this, thread, ...rest)
    try {
      if (!isRecord(chat)) return chat
      const icon = networkIconURL(thread)
      return {
        ...chat,
        isMessageRequest: isMessageRequestThread(thread),
        selfHasExited: selfHasExited(thread),
        ...blockFeatures(thread),
        ...(icon ? { networkIconURL: icon } : {}),
      }
    } catch (error) {
      log.error('mapChat enrichment failed:', error)
      return chat
    }
  })
  if (!okMessage) log.warn('tools.mapMessage not found; messages are not enriched')
  if (!okChat) log.warn('tools.mapChat not found; chats carry no isMessageRequest, selfHasExited, canBlockUser or networkIconURL')
  return okMessage && okChat
}

const wrapMessageMapper = (tools, resolver, log) =>
  wrapMethod(tools, 'mapMessage', original => async function (m, ctx) {
    const mapped = await original.call(this, m, ctx)
    try {
      return await enrichMessage(m, mapped, resolver ? resolver.resolve : null,
        error => log.error('sender name lookup failed:', error))
    } catch (error) {
      log.error('mapMessage enrichment failed:', error)
      return mapped
    }
  })

// ---------------------------------------------------------------------------
// Typing push over the existing WebSocket
// ---------------------------------------------------------------------------

export const typingPayload = (syncEvent, seq, now = new Date()) => {
  const typing = TYPING_ACTIVITIES.has(syncEvent.activityType)
  return {
    type: 'chat.typing',
    seq,
    ts: now.toISOString(),
    chatID: syncEvent.threadID,
    participantID: syncEvent.participantID,
    typing,
    durationMs: typing
      ? (typeof syncEvent.durationMs === 'number' ? syncEvent.durationMs : DEFAULT_TYPING_MS)
      : 0,
  }
}

const selfUserID = server => {
  const bc = server.beeperConnect?.beeperClient
  try {
    return bc?.state?.user_id ?? bc?.currentUserID ?? null
  } catch {
    return null
  }
}

// Sends payload(seq) to each socket subscribed to chatID, with that socket's
// next seq.  Same increment-then-send as WSEventsServer, so seq stays gap-free.
const pushToSubscribers = (ws, chatID, payload) => {
  const targets = ws.getSubscribedTargets(chatID)
  if (!Array.isArray(targets)) return
  for (const { ws: socket, state } of targets) {
    if (!state) continue
    state.seq += 1
    ws.send(socket, payload(state.seq))
  }
}

export const createTypingHandler = (server, log) => events => {
  try {
    const ws = server.wsEventsServer
    if (!ws || !Array.isArray(events)) return
    const self = selfUserID(server)
    for (const event of events) {
      if (event?.type !== 'chat_sync_received' || !Array.isArray(event.events)) continue
      for (const syncEvent of event.events) {
        if (syncEvent?.type !== 'user_activity') continue
        const { threadID, participantID, activityType } = syncEvent
        if (typeof threadID !== 'string' || typeof participantID !== 'string') continue
        if (participantID === self) continue
        if (!TYPING_ACTIVITIES.has(activityType) && activityType !== STOPPED_ACTIVITY) continue
        const now = new Date()
        pushToSubscribers(ws, threadID, seq => typingPayload(syncEvent, seq, now))
      }
    }
  } catch (error) {
    log.error('typing push failed:', error)
  }
}

// ---------------------------------------------------------------------------
// Merged chat member changes over the existing WebSocket
// ---------------------------------------------------------------------------

// A union's m.space.child state changes no thread row, so the server sends no
// chat.upserted for it: RoomSyncContext.finalize emits only the app events
// union_state_updated (full state) and union_child_updated (one member added
// or removed), and WSEventsServer.handleAppEvents forwards only
// chat_sync_received.  This turns them into the chat.upserted the server
// sends for a changed thread (ws-event-mapper: type, chatID, ids), for the
// union and for the member whose mergedIntoChatID changed, so clients fetch
// them again.  The space_children rows are written by then (persistToDB runs
// before the events).
export const unionChangedChatIDs = event => {
  if (typeof event?.roomID !== 'string') return []
  if (event.type === 'union_state_updated') return [event.roomID]
  if (event.type !== 'union_child_updated') return []
  return typeof event.childRoomID === 'string' ? [event.roomID, event.childRoomID] : [event.roomID]
}

// The union room's own announcement goes through announce (see
// createSyncHold): these events come from its finalize, so it is held and
// sent once that room's sync is over.  Without a hold, chat.upserted goes
// out at once.
export const createUnionHandler = (server, log, announce = null) => events => {
  try {
    const ws = server.wsEventsServer
    if (!ws || !Array.isArray(events)) return
    const chatIDs = []
    for (const event of events) {
      for (const id of unionChangedChatIDs(event)) if (!chatIDs.includes(id)) chatIDs.push(id)
    }
    for (const chatID of chatIDs) {
      if (announce) announce(chatID)
      else pushChatUpserted(ws, chatID)
    }
  } catch (error) {
    log.error('merged chat push failed:', error)
  }
}

// ---------------------------------------------------------------------------
// Account state over the existing WebSocket
// ---------------------------------------------------------------------------

// GET /v1/accounts maps bridgeStateManager.bridgeAccounts
// (bridge-lifecycle.ts mapAccountStatus), but nothing tells a client that
// it changed: BridgeStateManager.publishBridgeStatesUpdated
// (BridgeStateManager.ts:342-349) emits the app event bridge_states_updated
// with the whole list, and WSEventsServer.handleAppEvents forwards only
// chat_sync_received.  The event comes after every reload of the list
// (loadBridgeAccounts, 237-250): the SDK's OnBridgeAccountUpdated (a bridge
// state such as TRANSIENT_DISCONNECT or CONNECTED, or a new login,
// BeeperClient.ts:949-954) and OnBridgeAccountRemoved, each debounced by
// 100 ms, and start-up.  The list is already updated when it fires, so a
// client fetching /v1/accounts on the event gets the new state.
//
// This sends {type: 'accounts.updated'} to the sockets subscribed to app
// state, the ones app.state.updated goes to
// (WSEventsServer.getAppStateSubscribedTargets), when anything a client
// shows has changed since the last push, or since install for the first.
export const accountsFingerprint = bridgeAccounts =>
  (Array.isArray(bridgeAccounts) ? bridgeAccounts : [])
    .map(a => [a?.bridgeID, a?.accountID, Boolean(a?.disabled), a?.state?.state ?? '',
      a?.state?.message ?? '', a?.customName ?? '', a?.displayName ?? ''].join('\u0000'))
    .sort()
    .join('\u0001')

const appStateTargets = ws => {
  if (typeof ws.getAppStateSubscribedTargets === 'function') return ws.getAppStateSubscribedTargets()
  return null
}

export const createAccountsHandler = (server, log) => {
  let last = null
  try {
    last = accountsFingerprint(server.beeperConnect?.beeperClient?.bridgeStateManager?.bridgeAccounts)
  } catch {
    // Pushed on the first event, then.
  }
  return events => {
    try {
      if (!Array.isArray(events)) return
      const event = events.findLast(e => e?.type === 'bridge_states_updated')
      if (!event) return
      const fingerprint = accountsFingerprint(event.bridgeAccounts)
      if (fingerprint === last) return
      last = fingerprint
      const ws = server.wsEventsServer
      if (!ws) return
      const targets = appStateTargets(ws)
      if (!Array.isArray(targets)) {
        log.error('accounts push: the WebSocket server has no getAppStateSubscribedTargets')
        return
      }
      const ts = new Date().toISOString()
      for (const { ws: socket, state } of targets) {
        if (!state) continue
        state.seq += 1
        ws.send(socket, { type: 'accounts.updated', seq: state.seq, ts })
      }
    } catch (error) {
      log.error('accounts push failed:', error)
    }
  }
}

// ---------------------------------------------------------------------------
// The chat list after a start
// ---------------------------------------------------------------------------
//
// Right after a start, GET /v1/chats answers an empty, final page: it lists
// the chats of the API accounts (tools.listChats, tools.ts:2527-2542, over
// platformAPIStore.getInstances()), and with none it answers
// {items: [], hasMore: false}.  BridgeStateManager.initializeServerPlatformAPIs
// (BridgeStateManager.ts:252) makes those accounts only once the SDK has
// started and loadBridgeAccounts ran (init, 54-62, after sdk.start,
// BeeperClient.ts:1239-1247).  The HTTP server and the WebSocket are up
// before that, and app state may already say 'ready', so a client that
// reloads its list on reconnecting after a restart is told there are no
// chats and drops every one.  /v1/accounts is no sign: it lists the
// accounts saved by the last run (seedBridgeAccountsFromCache) all along.
//
// So tools.listChats waits for the accounts.  loadBridgeAccounts ends with
// the app event bridge_states_updated (publishBridgeStatesUpdated, 342-349),
// after the API accounts are made.  Until the first one since install, a
// call waits for it, at most CHAT_LIST_WAIT_MS, less than a client's usual
// timeout; once a wait has run out, nothing waits any more, as on a server
// not signed in, which loads no accounts.  When the module installs with
// API accounts already there, nothing waits.
//
// On a newer server: if listChats waits for the accounts, or the API comes
// up only after them, drop this.
export const CHAT_LIST_WAIT_MS = 20_000

export const createAccountsGate = (server, log, { timeoutMs = CHAT_LIST_WAIT_MS } = {}) => {
  let open = false
  let release
  const opened = new Promise(resolve => { release = resolve })
  const openGate = () => {
    if (open) return
    open = true
    release()
  }
  try {
    const ids = server.beeperConnect.beeperClient.pas.platformAPIStore.getInstances()
    if (Array.from(ids ?? []).length > 0) openGate()
  } catch {
    // Then the event opens it, or the wait runs out.
  }
  return {
    isOpen: () => open,
    onEvents: events => {
      if (Array.isArray(events) && events.some(e => e?.type === 'bridge_states_updated')) openGate()
    },
    wait: async () => {
      if (open) return
      const started = Date.now()
      let timer
      const late = await Promise.race([
        opened.then(() => false),
        new Promise(resolve => { timer = setTimeout(() => resolve(true), timeoutMs) }),
      ])
      clearTimeout(timer)
      if (late && !open) {
        log.warn(`accounts not loaded after ${timeoutMs} ms; the chat list no longer waits for them`)
        openGate()
      } else {
        log.log(`chat list waited ${Date.now() - started} ms for the accounts`)
      }
    },
  }
}

export const installChatListWait = (tools, gate, log) => {
  const ok = wrapMethod(tools, 'listChats', original => async function (...args) {
    try {
      await gate.wait()
    } catch (error) {
      log.error('waiting for the accounts failed:', error)
    }
    return original.apply(this, args)
  })
  if (!ok) log.warn('tools.listChats not found; the chat list may be empty right after a start')
  return ok
}

// chat.upserted for chatID, in the server's shape (ws-event-mapper: type,
// chatID, ids), to every socket subscribed to it.
const pushChatUpserted = (ws, chatID, now = new Date()) =>
  pushToSubscribers(ws, chatID, seq => ({ type: 'chat.upserted', chatID, ids: [chatID], seq, ts: now.toISOString() }))

// ---------------------------------------------------------------------------
// chat.upserted after saving
// ---------------------------------------------------------------------------

// In 4.3.352 a chat's change is announced before it is saved, and of
// several announcements in a row only the first arrives.
//
// Event before write.  A room's sync payload runs in
// BeeperClient.withRoomSyncContext (BeeperClient.ts:566-582): the event
// handlers, then `await ctx.finalize()`.  Handlers change the chat with
// RoomSyncContext.upsert(partial, true) (RoomSyncContext.ts:853-868), which
// calls stateSyncRoomState at once (1420-1427, "state sync the update to
// renderer immediately; changes will persist to DB during finalize()
// phase"); the row is written later, by finalize's persistToDB
// (1483-1487; the batch at 1281-1283).  Such handlers: m.marked_unread
// (EventSyncContext.ts:692-704), m.tag (705-712), m.room.name
// (handleRoomName, 2030-2037), all through upsertRoom (362-364); and
// finalize itself, recounting unreads after the user's own receipt
// (updateRoomUnreadCount, RoomSyncContext.ts:1332-1345, called at
// 1467-1471, before persistToDB).  The WebSocket's chat.upserted carries
// no chat (ws-event-mapper.ts:99-121; only message.upserted is filled in,
// ws-events-server.ts:376-383), and GET /v1/chats/{id} reads the row
// (tools.ts getChat, 2269; BridgedPlatformAPI.ts getThread, 377-387, from
// chatPreviewRepo.find), so a client fetching the chat on the event gets
// the old state: the write lands 2 to 20 ms later.  Beeper Desktop is
// spared, as its renderer applies the event's own data.
//
// Repeats dropped.  WSEventsServer.shouldDropAsDebouncedDuplicate
// (ws-events-server.ts:422-433) drops an event whose type, chatID and ids
// match one seen less than DUPLICATE_EVENT_DEBOUNCE_MS = 250 ms before
// (line 31), and records the time of dropped events too.  A change that
// syncs in several payloads (marking read: the receipt, then
// m.marked_unread false, tens of ms apart) sends a chat.upserted from each,
// all alike, so only the first and stalest arrives; the client is left
// with the chat as it was.
//
// So, while withRoomSyncContext runs for a room, a chat.upserted for that
// room is held, not sent: WSEventsServer.processMappedEvent is replaced on
// the instance (it is called as this.processMappedEvent,
// ws-events-server.ts:284).  When the last such call for the room has
// finished, finalize included, one chat.upserted goes out through
// pushToSubscribers, which nothing debounces.  Every caller goes through
// this.withRoomSyncContext (BeeperClient.ts:666, 749, 853, 1355, 1433,
// 1867, 2505, 2508), an instance property, so it is replaced the same way.
// Each finish also wakes the waits of the answers below.
//
// message.upserted needs no hold: each message event goes out after its
// row is written.  upsertMessage awaits roomMessageRepo.upsert
// (EventSyncContext.ts:209) before stateSyncEvents (238-244); reactions,
// send status, disappearing timers, poll and view-limited updates write or
// re-read the row first (handleReactionEvent 871, handleMessageSendStatus
// 1057, applyDisappearingTimer 1180, broadcastViewLimitedUpdate 2229,
// broadcastPollUpdate 2290), receipts are sent after
// batchUpsertReadReceipts (586-619), and the rest is queued in
// pendingEvents, which finalize sends after persistToDB (1504-1509).  The
// WebSocket fills such an event from those rows
// (hydrateMessagesForWSEvent, tools.ts:1473) and puts the content in the
// fingerprint, so a changed message is never dropped as a repeat.
//
// On a newer server: if RoomSyncContext.upsert no longer sends before
// finalize (stateSyncRoomState queues into pendingEvents, or finalize
// sends after persistToDB), and DUPLICATE_EVENT_DEBOUNCE_MS is gone or
// keeps the last event of a burst, drop this part.  One of the two fixed
// is not enough: each alone loses the saved state.

export const createSyncTracker = () => {
  const active = new Map()
  const held = new Set()
  const waiters = new Map()
  return {
    isSyncing: roomID => active.has(roomID),
    enter(roomID) {
      active.set(roomID, (active.get(roomID) ?? 0) + 1)
    },
    // Ends one sync of roomID: wakes those waiting for it, and returns true
    // when it was the last one running and a chat.upserted was held.
    leave(roomID) {
      const count = (active.get(roomID) ?? 1) - 1
      let send = false
      if (count > 0) {
        active.set(roomID, count)
      } else {
        active.delete(roomID)
        send = held.delete(roomID)
      }
      const wake = waiters.get(roomID)
      if (wake) {
        waiters.delete(roomID)
        for (const fn of wake) fn()
      }
      return send
    },
    hold(roomID) {
      held.add(roomID)
    },
    // A promise for the end of roomID's next sync, and a function that
    // stops waiting for it.
    nextFinish(roomID) {
      let fn
      const promise = new Promise(resolve => { fn = resolve })
      if (!waiters.has(roomID)) waiters.set(roomID, new Set())
      waiters.get(roomID).add(fn)
      const cancel = () => {
        const set = waiters.get(roomID)
        if (!set) return
        set.delete(fn)
        if (set.size === 0) waiters.delete(roomID)
      }
      return { promise, cancel }
    },
  }
}

// Holds the WebSocket's chat.upserted for rooms being synced.  Returns
// false when ws is not there (the server makes it on the first request).
export const holdChatEvents = (ws, tracker, log) => {
  if (!ws) return false
  return wrapMethod(ws, 'processMappedEvent', original => async function (mapped, targets) {
    try {
      if (mapped?.type === 'chat.upserted' && tracker.isSyncing(mapped.chatID)) {
        tracker.hold(mapped.chatID)
        return
      }
    } catch (error) {
      log.error('holding chat.upserted failed:', error)
    }
    return original.call(this, mapped, targets)
  })
}

// Wraps the server's withRoomSyncContext.  Returns { announce }: what the
// union handler calls to send chat.upserted for a room, held like the
// server's own while the room syncs; null when the server has no
// withRoomSyncContext to wrap.
export const createSyncHold = (server, tracker, log) => {
  const bc = server.beeperConnect?.beeperClient
  const send = roomID => {
    try {
      const ws = server.wsEventsServer
      if (ws) pushChatUpserted(ws, roomID)
    } catch (error) {
      log.error('chat.upserted after saving failed:', error)
    }
  }
  const ok = wrapMethod(bc ?? {}, 'withRoomSyncContext', original => async function (roomID, ...rest) {
    try {
      holdChatEvents(server.wsEventsServer, tracker, log)
    } catch (error) {
      log.error('holding chat.upserted failed:', error)
    }
    if (typeof roomID !== 'string') return original.call(this, roomID, ...rest)
    tracker.enter(roomID)
    try {
      return await original.call(this, roomID, ...rest)
    } finally {
      if (tracker.leave(roomID)) send(roomID)
    }
  })
  if (!ok) {
    log.warn('withRoomSyncContext not found; chat.upserted may come before the chat is saved')
    return null
  }
  return {
    announce: roomID => {
      if (tracker.isSyncing(roomID)) tracker.hold(roomID)
      else send(roomID)
    },
  }
}

// ---------------------------------------------------------------------------
// Answers after applying
// ---------------------------------------------------------------------------

// POST /v1/chats/{id}/read and /unread answer with the chat as it was.
// tools.markChatRead and markChatUnread (tools.ts:1859-1874) go through
// callPAPIAndRefreshChat (1980-1994), which reads the chat as soon as the
// platform call returns.  For Matrix rooms that call (BridgedPlatformAPI.ts
// sendReadReceipt 1198-1214, markAsUnread 1135: SDK sendReadReceipt,
// markRead, markUnread) only sends to the homeserver; the chat changes
// when the echo comes back through sync, after the answer (see above).
// PATCH /v1/chats/{id} hides the same gap by laying what it asked for over
// its answer (overlayAppliedThreadUpdates, tools.ts:404, used at 1831);
// these routes do not.  The merge/name route below has the same gap.
//
// So the answers wait for the chat as saved: after the call, each time a
// sync of the room ends (createSyncTracker) the saved chat is read again,
// until it shows what was asked or SAVED_ANSWER_TIMEOUT_MS passes; then
// the chat as it is is the answer.  An unread mark is there when
// isMarkedUnread is true; a read when isMarkedUnread is false and the
// unread count is zero or the read position (lastReadMessageSortKey) moved.
//
// On a newer server: if callPAPIAndRefreshChat waits for the echo (or
// markChatRead and markChatUnread lay the change over their answer, as
// patchChat does), drop the wrappers.
export const SAVED_ANSWER_TIMEOUT_MS = 3000

// Reads the chat with read() until done(chat), waking whenever a sync of
// roomID ends, for at most timeoutMs.  Returns the last chat read.
export const waitForSaved = async (tracker, roomID, read, done, timeoutMs = SAVED_ANSWER_TIMEOUT_MS) => {
  const deadline = Date.now() + timeoutMs
  for (;;) {
    const next = tracker.nextFinish(roomID)
    let chat
    try {
      chat = await read()
    } catch (error) {
      next.cancel()
      throw error
    }
    const left = deadline - Date.now()
    if (done(chat) || left <= 0) {
      next.cancel()
      return chat
    }
    let timer
    const finished = await Promise.race([
      next.promise.then(() => true),
      new Promise(resolve => { timer = setTimeout(() => resolve(false), left) }),
    ])
    clearTimeout(timer)
    if (!finished) {
      next.cancel()
      return await read()
    }
  }
}

export const isReadAsSaved = (chat, before) => isRecord(chat)
  && chat.isMarkedUnread !== true
  && (Number(chat.unreadCount ?? 0) === 0
    || (isRecord(before) && chat.lastReadMessageSortKey !== before.lastReadMessageSortKey))

export const isUnreadAsSaved = chat => isRecord(chat) && chat.isMarkedUnread === true

export const installSavedAnswers = (tools, tracker, log, { timeoutMs = SAVED_ANSWER_TIMEOUT_MS } = {}) => {
  const fresh = (self, chatID) => self.getChat({ chatID, maxParticipantCount: 100 })
  const settle = async (self, chat, done) => {
    try {
      if (!isRecord(chat) || typeof chat.id !== 'string') return chat
      return await waitForSaved(tracker, chat.id, () => fresh(self, chat.id), done, timeoutMs)
    } catch (error) {
      log.error('waiting for the saved chat failed:', error)
      return chat
    }
  }
  const okRead = wrapMethod(tools, 'markChatRead', original => async function (input, ...rest) {
    let before = null
    try {
      before = await fresh(this, input?.chatID)
    } catch {
      // The original reports a chat it cannot find.
    }
    const chat = await original.call(this, input, ...rest)
    return settle(this, chat, c => isReadAsSaved(c, before))
  })
  const okUnread = wrapMethod(tools, 'markChatUnread', original => async function (input, ...rest) {
    const chat = await original.call(this, input, ...rest)
    return settle(this, chat, isUnreadAsSaved)
  })
  if (!okRead || !okUnread) log.warn('tools.markChatRead or markChatUnread not found; their answers may be stale')
  return okRead && okUnread
}

// ---------------------------------------------------------------------------
// Drafts kept, and shared with other devices
// ---------------------------------------------------------------------------

// PATCH /v1/chats/{id} with a draft does not store it.  tools.patchChat
// (tools.ts:1757-1836) checks the draft against the stored one, emits the
// app event beeper_connect_draft_requested and answers with the draft it
// was given.  Nothing in the server stores it: in Desktop the renderer
// takes that event, puts the draft in the chat's composer, and the
// composer saves it as the thread prop `draft` (App persistDraftRecordNow:
// threadProps.setProp, or delProp when empty).  The headless server has no
// renderer, so the draft is lost and every later read of the chat
// (mapChatDraft, connect/drafts.ts:89) has none.
//
// So once the original has accepted a draft, it is stored as that prop,
// in Desktop's record shape (DraftAccountData, common/drafts.ts): the text
// as one m.text entry with its plain body and the HTML the original made,
// and each attachment as an entry holding it under __unsynced_extra__,
// where mapChatDraft reads it back.  A cleared draft removes the prop.
//
// On a newer server: if a draft set by PATCH is read back without this,
// drop the wrapper.
const DRAFT_PROP = 'draft' // ThreadPropName.DRAFT
const SYNCED_DRAFT_PROP = 'syncedDraft' // ThreadPropName.SYNCED_DRAFT
// This module's own copy of syncedDraft; see "Drafts sync".
const SHARED_DRAFT_PROP = 'beeperElSyncedDraft'
const DRAFT_REVISION_FIELD = 'com.beeper.revision_id'
const DRAFT_UNSYNCED_FIELD = '__unsynced_extra__'
const DRAFT_HTML_FORMAT = 'org.matrix.custom.html'
const DRAFT_PROSEMIRROR_FORMAT = 'com.beeper.prosemirror'

const draftAttachmentMsgtype = a => {
  if (a.type === 'gif') return 'm.image'
  if (a.type === 'recorded_audio') return 'm.audio'
  const kind = typeof a.mimeType === 'string' ? a.mimeType.split('/')[0] : ''
  return ['image', 'audio', 'video'].includes(kind) ? `m.${kind}` : 'm.file'
}

const HTML_ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ' }

// The plain text of the HTML the server makes from a draft
// (textInputToMatrixHTML): a line per paragraph or <br>, as Desktop's body
// has one per paragraph (docToPlainText).
export const draftPlainText = html => String(html)
  .replace(/<br\s*\/?>/gi, '\n')
  .replace(/<\/(p|li|h[1-6]|pre|blockquote)>/gi, '\n')
  .replace(/<[^>]*>/g, '')
  .replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (whole, name) => {
    if (name[0] === '#') {
      const code = name[1] === 'x' || name[1] === 'X' ? parseInt(name.slice(2), 16) : parseInt(name.slice(1), 10)
      return Number.isFinite(code) ? String.fromCodePoint(code) : whole
    }
    return HTML_ENTITIES[name.toLowerCase()] ?? whole
  })
  .replace(/\n+$/, '')

// The stored record for draft, the answer's {text, attachments}, text
// being HTML.  Null when the draft is empty.
export const draftRecord = (draft, { revisionID = randomUUID(), now = Date.now() } = {}) => {
  if (!isRecord(draft)) return null
  const contents = []
  if (typeof draft.text === 'string' && draft.text !== '') {
    contents.push({
      msgtype: 'm.text',
      body: draftPlainText(draft.text) || draft.text,
      format: DRAFT_HTML_FORMAT,
      formatted_body: draft.text,
    })
  }
  for (const a of Object.values(isRecord(draft.attachments) ? draft.attachments : {})) {
    if (!isRecord(a)) continue
    contents.push({
      msgtype: draftAttachmentMsgtype(a),
      body: typeof a.fileName === 'string' ? a.fileName : '',
      info: { mimetype: a.mimeType, size: a.fileSize },
      [DRAFT_UNSYNCED_FIELD]: { attachment: a },
    })
  }
  if (contents.length === 0) return null
  return { [DRAFT_REVISION_FIELD]: revisionID, contents, ts: now }
}

// indexDB() is the server's IndexDatabase.  A failed write fails the
// request, so the client does not take an unsaved draft for saved.
// onWrite(accountID, chatID) follows each write.
export const installDraftStore = (tools, indexDB, log, onWrite = null) => {
  const ok = wrapMethod(tools, 'patchChat', original => async function (input, ...rest) {
    const chat = await original.call(this, input, ...rest)
    if (input?.draft === undefined || !isRecord(chat) || chat.draft === undefined) return chat
    const db = indexDB()
    if (typeof db?.replaceThreadProp !== 'function' || typeof db?.deleteThreadProp !== 'function') {
      log.warn('IndexDatabase.replaceThreadProp not found; the draft is not kept')
      return chat
    }
    const { meta, error } = await this.getChatMeta(input.chatID)
    if (error) throw error
    const record = draftRecord(chat.draft)
    if (record) await db.replaceThreadProp(meta.accountID, meta.chatID, DRAFT_PROP, record)
    else await db.deleteThreadProp(meta.accountID, meta.chatID, DRAFT_PROP)
    try {
      onWrite?.(meta.accountID, meta.chatID)
    } catch (e) {
      log.error('draft sync after a write failed:', e)
    }
    return chat
  })
  if (!ok) log.warn('tools.patchChat not found; drafts are not kept')
  return ok
}

// Drafts sync, as Desktop does it with the drafts-sync flag on
// (load-stores draftSyncStore; the rules are common/drafts.ts).  A chat's
// draft is shared as the room account data com.beeper.draft, written with
// a compare-and-swap on its revision (BeeperClient.setRoomDraftAccountData:
// '' on success, else the record that won).  The thread prop syncedDraft,
// {record, isApplied}, is the last record known from the homeserver;
// isApplied false means it was held: it came while the local draft had
// changes not yet shared, and is applied once the local draft is cleared.
//
// The server does its half: it parks every record that arrives as
// syncedDraft with isApplied false, and emits the app event
// draft_sync_received (EventSyncContext.ts:831-863).  Desktop's renderer
// does the rest; the headless server has none, so here:
//
// - a record that arrives is decided as Desktop decides it
//   (decideIncomingDraft), with nothing typed unsaved: the local draft is
//   the composer.  An applied one replaces the local draft and is
//   announced with chat.upserted;
// - a local write is shared a moment later (decideDraftPush), so that
//   beeper.el's clear-then-set goes out as one record.  Like Desktop, text
//   only: a draft with attachments clears the shared one;
// - records parked while this was off, or before it started, are decided
//   at start and when it is switched on.
//
// The server parks a record before it emits the event, so by then
// syncedDraft no longer says what was shared before, which the decision
// needs: a draft is in sync when it is the record last shared.  Desktop
// reads its window's own copy of the thread props, which the parking does
// not reach.  So this keeps its own copy, the thread prop
// beeperElSyncedDraft, written with syncedDraft each time, and decides on
// that; syncedDraft only says what arrived.
//
// Desktop shares drafts only on bridged accounts, and only with the
// recovery key; the account data is encrypted by the SDK.  This server
// shares them for every account but the Beeper account itself (Matrix
// chats with no bridge), and a write it cannot do is logged.
//
// beeper.el switches it with POST /beeper-el/drafts/sync; the choice is
// kept in key_values.
export const DRAFT_SYNC_KEY = 'beeper-el:draftSync'
export const DRAFT_PUSH_DELAY_MS = 2000
const DRAFT_SYNC_SUBSCRIBER_ID = 'beeper-el-drafts'
const DRAFT_SYNC_RECEIVED = 'draft_sync_received'

const isTextEntry = e => e?.msgtype === 'm.text'
const isDraftTombstone = record => !record?.contents?.length

const stripUnsyncedData = record => {
  const out = { ...record }
  if (Array.isArray(record.contents)) {
    out.contents = record.contents
      .filter(e => !(isTextEntry(e) && e.format === DRAFT_PROSEMIRROR_FORMAT))
      .map(e => {
        const { [DRAFT_UNSYNCED_FIELD]: _unsynced, ...rest } = e
        return rest
      })
  }
  return out
}

const sortedJSON = value => JSON.stringify(value, (_key, v) => (
  v && typeof v === 'object' && !Array.isArray(v)
    ? Object.fromEntries(Object.keys(v).sort().filter(k => v[k] != null).map(k => [k, v[k]]))
    : v
))

// draftContentFingerprint
export const draftFingerprint = record => {
  const { [DRAFT_REVISION_FIELD]: _revision, ...rest } = record
  return sortedJSON(rest)
}

const isLocalDraftInSync = (local, synced) => {
  if (!local) return !synced || isDraftTombstone(synced.record)
  const revision = local[DRAFT_REVISION_FIELD]
  return revision != null && Boolean(synced?.isApplied) && revision === synced?.record?.[DRAFT_REVISION_FIELD]
}

const isSyncableDraftRecord = record => !isDraftTombstone(record)
  && record.contents.every(isTextEntry)
  && !record.contents.some(e => e['m.relates_to']?.rel_type === 'm.replace')

// decideIncomingDraft, for a client that can always apply.
export const decideIncomingDraft = ({ record, local, synced, ownDeviceID }) => {
  const revision = record[DRAFT_REVISION_FIELD]
  if (revision != null && synced?.isApplied && revision === synced.record?.[DRAFT_REVISION_FIELD]) return 'ignore'
  if (record.device_id != null && ownDeviceID != null && record.device_id === ownDeviceID) return 'ignore'
  const inSync = isLocalDraftInSync(local, synced)
  if (isDraftTombstone(record)) {
    if (!local || inSync) return 'clear'
    if (synced && !synced.isApplied) return 'adopt-and-push'
    return 'hold'
  }
  if (!local) return 'apply'
  return inSync ? 'apply' : 'hold'
}

// decideDraftPush
export const decideDraftPush = ({ local, synced }) => {
  if (synced && !synced.isApplied) return 'hold-conflict'
  if (!local || !isSyncableDraftRecord(local)) {
    return synced && !isDraftTombstone(synced.record) ? 'push-clear' : 'nothing'
  }
  if (isLocalDraftInSync(local, synced)) return 'in-sync'
  return 'push-draft'
}

export const createDraftSync = (server, log, { delayMs = DRAFT_PUSH_DELAY_MS } = {}) => {
  const bc = () => server.beeperConnect.beeperClient
  const db = () => bc()?.indexDB
  let enabled = true
  const timers = new Map()
  const chains = new Map()

  // One room's work at a time, in order.
  const queue = (roomID, work) => {
    const next = (chains.get(roomID) ?? Promise.resolve())
      .then(work)
      .catch(error => log.error('drafts sync failed:', error))
      .finally(() => {
        if (chains.get(roomID) === next) chains.delete(roomID)
      })
    chains.set(roomID, next)
    return next
  }

  const readProps = async (accountID, roomID) => {
    const rows = await db().getThreadPropsForAccount(accountID)
    const row = (rows ?? []).find(([threadID]) => threadID === roomID)
    return row?.[1] ? JSON.parse(row[1]) : {}
  }
  const writeSynced = async (accountID, roomID, value) => {
    await db().replaceThreadProp(accountID, roomID, SHARED_DRAFT_PROP, value)
    await db().replaceThreadProp(accountID, roomID, SYNCED_DRAFT_PROP, value)
  }
  // What was shared, by this module's copy; before it has one, syncedDraft
  // unless that is a record parked and not yet decided.
  const sharedOf = props => props[SHARED_DRAFT_PROP]
    ?? (props[SYNCED_DRAFT_PROP]?.isApplied ? props[SYNCED_DRAFT_PROP] : undefined)
  const announce = roomID => {
    const ws = server.wsEventsServer
    if (ws) pushChatUpserted(ws, roomID)
  }

  const reconcile = async (accountID, roomID, record) => {
    const props = await readProps(accountID, roomID)
    const local = props[DRAFT_PROP] ?? undefined
    const synced = sharedOf(props)
    const ownDeviceID = bc()?.state?.device_id || undefined
    const decision = decideIncomingDraft({ record, local, synced, ownDeviceID })
    const revision = record[DRAFT_REVISION_FIELD]
    switch (decision) {
      case 'ignore':
        if (record.device_id != null && record.device_id === ownDeviceID && revision !== synced?.record?.[DRAFT_REVISION_FIELD]) {
          await writeSynced(accountID, roomID, { record, isApplied: true })
        } else if (synced && !synced.isApplied && synced.record?.[DRAFT_REVISION_FIELD] === revision) {
          await writeSynced(accountID, roomID, { ...synced, isApplied: true })
        }
        return
      case 'hold':
        await writeSynced(accountID, roomID, { record, isApplied: false })
        return
      case 'adopt-and-push':
        await writeSynced(accountID, roomID, { record, isApplied: true })
        schedule(accountID, roomID)
        return
      default: // apply, clear
        if (decision === 'apply' && local && draftFingerprint(local) === draftFingerprint(record)) {
          await db().replaceThreadProp(accountID, roomID, DRAFT_PROP, { ...local, [DRAFT_REVISION_FIELD]: revision })
        } else if (decision === 'apply') {
          await db().replaceThreadProp(accountID, roomID, DRAFT_PROP, { send_room_id: null, send_later: null, ...record })
        } else {
          await db().deleteThreadProp(accountID, roomID, DRAFT_PROP)
        }
        await writeSynced(accountID, roomID, { record, isApplied: true })
        announce(roomID)
    }
  }

  // After a local write: decide a held record again (a cleared draft lets
  // it in), else share the local draft.
  const settle = async (accountID, roomID) => {
    if (!enabled || accountID === MATRIX_ACCOUNT_ID) return
    const props = await readProps(accountID, roomID)
    const local = props[DRAFT_PROP] ?? undefined
    const synced = sharedOf(props)
    const parked = props[SYNCED_DRAFT_PROP]
    const waiting = parked && !parked.isApplied ? parked : synced && !synced.isApplied ? synced : null
    if (waiting) {
      await reconcile(accountID, roomID, waiting.record)
      return
    }
    const decision = decideDraftPush({ local, synced })
    if (decision !== 'push-draft' && decision !== 'push-clear') return
    const deviceID = bc()?.state?.device_id
    if (!deviceID) return
    const payload = decision === 'push-draft'
      ? { ...stripUnsyncedData(local), device_id: deviceID, ts: local.ts ?? Date.now() }
      : { [DRAFT_REVISION_FIELD]: randomUUID(), device_id: deviceID }
    const conflict = await bc().setRoomDraftAccountData(roomID, JSON.stringify(payload), synced?.record?.[DRAFT_REVISION_FIELD] ?? '')
    if (conflict) {
      let record
      try {
        record = JSON.parse(conflict)
      } catch {
        log.warn('drafts sync: unreadable record from a lost compare-and-swap')
        return
      }
      if (isRecord(record)) await reconcile(accountID, roomID, record)
      return
    }
    await writeSynced(accountID, roomID, { record: payload, isApplied: true })
  }

  const schedule = (accountID, roomID) => {
    if (!enabled || accountID === MATRIX_ACCOUNT_ID) return
    clearTimeout(timers.get(roomID))
    const timer = setTimeout(() => {
      timers.delete(roomID)
      queue(roomID, () => settle(accountID, roomID))
    }, delayMs)
    timer.unref?.()
    timers.set(roomID, timer)
  }

  const replayHeld = async () => {
    const rows = await db().db.all(
      "SELECT accountID, threadID, json_extract(props, '$.syncedDraft.record') AS record FROM thread_props WHERE json_extract(props, '$.syncedDraft.isApplied') = 0")
    for (const { accountID, threadID, record } of rows ?? []) {
      let parsed
      try {
        parsed = JSON.parse(record)
      } catch {
        continue
      }
      if (isRecord(parsed)) queue(threadID, () => reconcile(accountID, threadID, parsed))
    }
  }

  const onEvents = events => {
    if (!enabled || !Array.isArray(events)) return
    for (const e of events) {
      if (e?.type !== DRAFT_SYNC_RECEIVED || !isRecord(e.record)) continue
      if (typeof e.accountID !== 'string' || typeof e.threadID !== 'string') continue
      queue(e.threadID, () => reconcile(e.accountID, e.threadID, e.record))
    }
  }

  const setEnabled = async value => {
    const was = enabled
    enabled = Boolean(value)
    await db().setKeyValue(DRAFT_SYNC_KEY, enabled)
    if (enabled && !was) await replayHeld()
    if (!enabled) {
      for (const timer of timers.values()) clearTimeout(timer)
      timers.clear()
    }
    return enabled
  }

  const start = async () => {
    const stored = await db()?.getKeyValue?.(DRAFT_SYNC_KEY)
    if (typeof stored === 'boolean') enabled = stored
    bc().unsubscribeFromAppEvents?.(DRAFT_SYNC_SUBSCRIBER_ID)
    bc().subscribeToAppEvents(onEvents, DRAFT_SYNC_SUBSCRIBER_ID)
    if (enabled) await replayHeld()
  }

  return { start, schedule, setEnabled, isEnabled: () => enabled, settle, reconcile, idle: () => Promise.all([...chains.values()]) }
}

// ---------------------------------------------------------------------------
// HTTP routes
// ---------------------------------------------------------------------------

const makeErrors = helpers => {
  const BCE = typeof helpers?.BeeperConnectError === 'function' ? helpers.BeeperConnectError : null
  const toResponse = typeof helpers?.createErrorResponse === 'function'
    ? helpers.createErrorResponse
    : err => ({ message: String(err?.message ?? err), code: err?.code ?? 'UNKNOWN_ERROR' })
  const make = (message, code, status) => {
    if (BCE) return new BCE(message, code, status)
    const e = new Error(message)
    e.code = code
    e.statusCode = status
    return e
  }
  // An SDK error's statusCode is the homeserver's, not ours: 500, as the
  // server answers it (http-server.ts:387-390).
  const statusOf = err => (err?.name !== 'SDKError' && typeof err?.statusCode === 'number' ? err.statusCode : 500)
  return { make, toResponse, statusOf }
}

const decodeParam = (value, errors) => {
  try {
    return decodeURIComponent(value)
  } catch {
    throw errors.make('Malformed path parameter', 'INVALID_INPUT', 400)
  }
}

const createRoutes = (server, errors, log, { tracker = null, timeoutMs = SAVED_ANSWER_TIMEOUT_MS, drafts = null, extraRoutes = null } = {}) => {
  const tools = () => server.beeperConnect.tools
  const bc = () => server.beeperConnect.beeperClient

  const resolveChat = async chatID => {
    const { meta, error } = await tools().getChatMeta(chatID)
    if (error || !meta) throw error ?? errors.make(`Chat not found: ${chatID}`, 'NOT_FOUND', 404)
    return meta
  }

  const requireSupported = (meta, methodName) => {
    const store = bc().pas?.platformAPIStore
    const account = typeof store?.getPlatformAPIAccount === 'function'
      ? store.getPlatformAPIAccount(meta.accountID)
      : undefined
    if (account && typeof account[methodName] !== 'function') {
      throw errors.make(`${methodName} is not supported for this chat's network`, 'NOT_SUPPORTED', 400)
    }
  }

  const callForChat = async (meta, methodName, ...args) => {
    requireSupported(meta, methodName)
    const { result, error } = await tools().callPAPIForChat(meta.chatID, methodName, ...args)
    if (error) throw error
    return result
  }

  const body = req => (isRecord(req.body) ? req.body : {})

  // The member room IDs of the union unionID; none for any other chat.
  const unionMembers = async unionID => (await bc().spaceChildRepo?.getUnionMembers?.(unionID)) ?? []

  const findMessage = async (meta, messageID) => {
    const { result } = await tools().callPAPIForChat(meta.chatID, 'getMessage', messageID)
    if (result) return result
    // Same fallback as tools.getMessage: scan the newest page for any known ID.
    const page = await tools().callPAPIForChat(meta.chatID, 'getMessages')
    const items = Array.isArray(page?.result?.items) ? page.result.items : []
    return items.find(m => String(m.id) === messageID
      || String(m.eventID ?? '') === messageID
      || String(m.extra?.eventID ?? '') === messageID) ?? null
  }

  const info = (_req, res) => {
    res.json({ name: NAME, serverVersion: globalThis.AppVersion ?? null })
  }

  // Whether drafts are shared with your other devices (see "Drafts kept").
  const draftSync = async (req, res) => {
    const { enabled } = body(req)
    if (typeof enabled !== 'boolean') throw errors.make('enabled must be true or false', 'INVALID_INPUT', 400)
    if (!drafts) throw errors.make('Drafts sync is not available on this server', 'NOT_SUPPORTED', 400)
    res.json({ enabled: await drafts.setEnabled(enabled) })
  }

  const accept = async (req, res, [chatID]) => {
    const meta = await resolveChat(chatID)
    await callForChat(meta, 'acceptMessageRequest')
    res.json({ success: true })
  }

  const decline = async (req, res, [chatID]) => {
    const meta = await resolveChat(chatID)
    await callForChat(meta, 'declineMessageRequest')
    res.json({ success: true })
  }

  // Deletes the chat as Beeper Desktop's "Delete Chat" does: the platform's
  // deleteThread (sdk.deleteRoom), which has the bridge delete it on the
  // network, for everyone only when asked.  A Matrix chat has no network to
  // delete it on: it is left and then forgotten, as Desktop does when it
  // deletes a label or leaves a merged chat.  A room only left stays in the
  // account, listed as a chat you have exited.  Either way the server sends
  // chat.deleted when the room is gone (BeeperClient's RoomDataType.DELETE).
  const deleteChat = async (req, res, [chatID]) => {
    const flag = req.query?.forEveryone
    if (flag !== undefined && !['true', 'false', true, false].includes(flag)) {
      throw errors.make('forEveryone must be true or false', 'INVALID_INPUT', 400)
    }
    const forEveryone = flag === 'true' || flag === true
    const meta = await resolveChat(chatID)
    const thread = await threadOf(meta.chatID)
    // A union is a room on the Beeper account: leaving it unmerges the chat,
    // its members stay, so nothing would be deleted.
    if (isUnion(thread)) {
      throw errors.make('A merged chat cannot be deleted; unmerge it first', 'NOT_SUPPORTED', 400)
    }
    if (meta.accountID === MATRIX_ACCOUNT_ID) {
      if (forEveryone) throw errors.make('A Matrix chat can only be left, not deleted for everyone', 'NOT_SUPPORTED', 400)
      const client = bc()
      if (typeof client.leaveRoom !== 'function' || typeof client.forgetRoom !== 'function') {
        throw errors.make('This server cannot leave chats', 'NOT_SUPPORTED', 400)
      }
      if (selfHasExited(thread)) {
        // Left before, or removed: forgetting is all that is left to do.
        await client.forgetRoom(meta.chatID)
      } else {
        await client.leaveRoom(meta.chatID)
        // The chat is left whatever happens next; like Desktop, don't fail
        // the request when the forget does not go through.
        try {
          await client.forgetRoom(meta.chatID)
        } catch (error) {
          log.warn('forgetting a left chat failed:', error?.message ?? error)
        }
      }
      res.json({ success: true, left: true })
      return
    }
    await callForChat(meta, 'deleteThread', forEveryone)
    res.json({ success: true, left: false })
  }

  const block = async (req, res, [chatID]) => {
    const { participantID, reportSpam } = body(req)
    if (participantID !== undefined && typeof participantID !== 'string') {
      throw errors.make('participantID must be a string', 'INVALID_INPUT', 400)
    }
    if (reportSpam !== undefined && typeof reportSpam !== 'boolean') {
      throw errors.make('reportSpam must be a boolean', 'INVALID_INPUT', 400)
    }
    const meta = await resolveChat(chatID)
    const { result: thread } = await tools().callPAPIForChat(meta.chatID, 'getThread')
    if (!thread) throw errors.make('Chat not found', 'NOT_FOUND', 404)
    // The internal blockUser takes a thread, not a user: it blocks the other
    // party of a direct chat. So only that participant can be named.
    if (thread.type === 'group') {
      throw errors.make('Blocking is only supported in single chats', 'NOT_SUPPORTED', 400)
    }
    const self = selfUserID(server)
    const others = (thread.participants?.items ?? [])
      .filter(p => p && !p.isSelf && p.id !== self && !p.hasExited)
      .map(p => String(p.id))
    if (participantID !== undefined && others.length > 0 && !others.includes(participantID)) {
      throw errors.make('participantID must be the other party of this chat', 'INVALID_INPUT', 400)
    }
    await callForChat(meta, 'blockUser', true, reportSpam === true)
    res.json({ success: true })
  }

  const typing = async (req, res, [chatID]) => {
    const { typing: isTyping } = body(req)
    if (typeof isTyping !== 'boolean') throw errors.make('typing must be a boolean', 'INVALID_INPUT', 400)
    const meta = await resolveChat(chatID)
    requireSupported(meta, 'sendActivityIndicator')
    // sendActivityIndicator(type, threadID): the thread comes second, so
    // callPAPIForChat (which prepends the thread) cannot be used.
    await bc().pas.platformAPIStore.callMethod({
      accountID: meta.accountID,
      methodName: 'sendActivityIndicator',
      args: [isTyping ? 'typing' : 'none', meta.chatID],
    })
    res.json({ success: true })
  }

  const pollVote = async (req, res, [chatID, messageID]) => {
    const { answerIDs } = body(req)
    if (!Array.isArray(answerIDs) || !answerIDs.every(a => typeof a === 'string')) {
      throw errors.make('answerIDs must be an array of strings', 'INVALID_INPUT', 400)
    }
    const meta = await resolveChat(chatID)
    const message = await findMessage(meta, messageID)
    if (!message) throw errors.make('Message not found', 'NOT_FOUND', 404)
    const poll = message.extra?.poll
    if (!isRecord(poll)) throw errors.make('Message is not a poll', 'NOT_A_POLL', 400)
    if (poll.isFinal) throw errors.make('Poll has ended', 'POLL_ENDED', 400)
    const valid = new Set((poll.answers ?? []).map(a => String(a?.id)))
    const unique = [...new Set(answerIDs)]
    const unknown = unique.filter(a => !valid.has(a))
    if (unknown.length) throw errors.make(`Unknown answer IDs: ${unknown.join(', ')}`, 'INVALID_INPUT', 400)
    if (typeof poll.maxSelections === 'number' && unique.length > poll.maxSelections) {
      throw errors.make(`At most ${poll.maxSelections} answers allowed`, 'INVALID_INPUT', 400)
    }
    const pollEventID = message.eventID ?? message.extra?.eventID
    if (!pollEventID) throw errors.make('Poll has no event ID yet', 'NOT_SUPPORTED', 400)
    await bc().sendPollResponse(meta.chatID, String(pollEventID), unique)
    res.json({ success: true })
  }

  // Merged chats.  The stock API cannot change a union: its room state is
  // read-only through the Matrix proxy, and PATCH /v1/chats/{id} with a title
  // sends m.room.name through the local-bridge path, which wraps a union's
  // state in a com.beeper.send_state envelope nothing handles.  Like Beeper
  // Desktop, these routes send union state straight to Matrix.

  const threadOf = async chatID => (await bc().chatPreviewRepo?.find?.(chatID))?.thread ?? null

  const isUnion = thread => thread?.extra?.roomType === UNION_ROOM_TYPE

  const cannotChangeUnions = () => errors.make('This server cannot change merged chats', 'NOT_SUPPORTED', 400)

  // The chat meta of chatID when it is a union room the user is in.
  const resolveUnion = async chatID => {
    const meta = await resolveChat(chatID)
    if (!isUnion(await threadOf(meta.chatID))) {
      throw errors.make('Not a merged chat', 'NOT_A_MERGED_CHAT', 400)
    }
    return meta
  }

  const sendUnionState = async (unionID, type, stateKey, content) => {
    if (typeof bc().sendStateEventToMatrixDirectly !== 'function') {
      throw cannotChangeUnions()
    }
    await bc().sendStateEventToMatrixDirectly(unionID, type, stateKey, JSON.stringify(content))
  }

  // The room ID of id, a member of a union with members current, or of a chat
  // that may join it: one of the members as given, else resolved (a local chat
  // ID is accepted).  Null when it names no chat.
  const memberRoomID = async (id, current) => {
    if (current.includes(id)) return id
    try {
      return (await resolveChat(id)).chatID
    } catch (error) {
      if (errors.statusOf(error) === 404) return null
      throw error
    }
  }

  // Desktop's rule for what may join a merged chat: a single chat, not a
  // merged chat, not in another merged chat.
  const checkMergeable = async (roomID, unionID) => {
    const thread = await threadOf(roomID)
    if (isUnion(thread)) throw errors.make(`A merged chat cannot be a member: ${roomID}`, 'INVALID_INPUT', 400)
    if (thread?.type === 'group') throw errors.make(`Only single chats can be merged: ${roomID}`, 'INVALID_INPUT', 400)
    const parents = (await bc().spaceChildRepo?.getUnionParentsForChild?.(roomID)) ?? []
    if (parents.some(p => p !== unionID)) {
      throw errors.make(`Already in another merged chat: ${roomID}`, 'INVALID_INPUT', 400)
    }
  }

  // Sets the members to exactly chatIDs: m.space.child for each added member,
  // empty content (Matrix's removal) for each dropped one.
  const mergeMembers = async (req, res, [chatID]) => {
    const { chatIDs } = body(req)
    if (!Array.isArray(chatIDs) || chatIDs.length === 0 || !chatIDs.every(id => typeof id === 'string' && id !== '')) {
      throw errors.make('chatIDs must be a non-empty array of chat IDs', 'INVALID_INPUT', 400)
    }
    const union = await resolveUnion(chatID)
    const current = await unionMembers(union.chatID)
    const wanted = []
    for (const id of chatIDs) {
      const roomID = await memberRoomID(id, current)
      if (!roomID) throw errors.make(`Chat not found: ${id}`, 'NOT_FOUND', 404)
      if (roomID === union.chatID) throw errors.make('A merged chat cannot be its own member', 'INVALID_INPUT', 400)
      if (!current.includes(roomID)) await checkMergeable(roomID, union.chatID)
      if (!wanted.includes(roomID)) wanted.push(roomID)
    }
    const added = wanted.filter(id => !current.includes(id))
    const removed = current.filter(id => !wanted.includes(id))
    for (const id of added) await sendUnionState(union.chatID, 'm.space.child', id, { via: [...UNION_VIA] })
    for (const id of removed) await sendUnionState(union.chatID, 'm.space.child', id, {})
    res.json({ success: true, added, removed })
  }

  // The member a new message goes to when the send-target rule falls back.
  // A local thread prop, as Desktop keeps it; setThreadProp creates the
  // thread_props row when it is missing.
  const mergeDefault = async (req, res, [chatID]) => {
    const { chatID: member } = body(req)
    if (typeof member !== 'string' || member === '') throw errors.make('chatID must be a chat ID', 'INVALID_INPUT', 400)
    const union = await resolveUnion(chatID)
    const current = await unionMembers(union.chatID)
    const roomID = await memberRoomID(member, current)
    if (!roomID || !current.includes(roomID)) {
      throw errors.make('chatID is not a member of this merged chat', 'INVALID_INPUT', 400)
    }
    const indexDB = bc().indexDB
    if (typeof indexDB?.setThreadProp !== 'function') {
      throw cannotChangeUnions()
    }
    await indexDB.setThreadProp(union.accountID, union.chatID, UNION_DEFAULT_PROP, roomID)
    res.json({ success: true })
  }

  // Answers with the chat once its saved title is the new name, like
  // read and unread (see "Answers after applying"): the name reaches the
  // row only when handleRoomName handles the echo.  After the timeout, or
  // with no tracker, the chat as it is.
  const mergeName = async (req, res, [chatID]) => {
    const { name } = body(req)
    const trimmed = typeof name === 'string' ? name.trim() : ''
    if (trimmed === '') throw errors.make('name must be a non-empty string', 'INVALID_INPUT', 400)
    const union = await resolveUnion(chatID)
    await sendUnionState(union.chatID, 'm.room.name', '', { name: trimmed })
    const read = () => tools().getChat({ chatID: union.chatID, maxParticipantCount: 100 })
    let chat
    try {
      chat = tracker
        ? await waitForSaved(tracker, union.chatID, read, c => c?.title === trimmed, timeoutMs)
        : await read()
    } catch (error) {
      // The name is sent; only the answer's chat is missing.
      log.error('reading the renamed chat failed:', error)
    }
    res.json(isRecord(chat) ? { success: true, chat } : { success: true })
  }

  const seg = '([^/]+)'
  const at = path => new RegExp(`^${PREFIX}${path}/?$`)
  return [
    { method: 'GET', re: at('/info'), scopes: null, run: info },
    { method: 'POST', re: at('/drafts/sync'), scopes: ['write'], run: draftSync },
    { method: 'POST', re: at(`/chats/${seg}/accept`), scopes: ['write'], run: accept },
    { method: 'POST', re: at(`/chats/${seg}/decline`), scopes: ['write'], run: decline },
    { method: 'DELETE', re: at(`/chats/${seg}`), scopes: ['write'], run: deleteChat },
    { method: 'POST', re: at(`/chats/${seg}/block`), scopes: ['write'], run: block },
    { method: 'POST', re: at(`/chats/${seg}/typing`), scopes: ['write'], run: typing },
    { method: 'POST', re: at(`/chats/${seg}/messages/${seg}/poll-vote`), scopes: ['write'], run: pollVote },
    { method: 'POST', re: at(`/chats/${seg}/merge/members`), scopes: ['write'], run: mergeMembers },
    { method: 'POST', re: at(`/chats/${seg}/merge/default`), scopes: ['write'], run: mergeDefault },
    { method: 'POST', re: at(`/chats/${seg}/merge/name`), scopes: ['write'], run: mergeName },
    ...(extraRoutes ? extraRoutes(errors) : []).map(({ path, ...route }) => ({ ...route, re: at(path) })),
  ]
}

const runMiddleware = (mw, req, res) => new Promise((resolve, reject) => {
  let settled = false
  const next = err => {
    if (settled) return
    settled = true
    if (err) reject(err)
    else resolve(true)
  }
  Promise.resolve()
    .then(() => mw(req, res, next))
    .then(() => {
      // A middleware that answered (e.g. 401) without calling next.
      if (!settled && res.headersSent) {
        settled = true
        resolve(false)
      }
    }, next)
})

export const createDispatcher = (server, helpers, log, options = {}) => {
  const errors = makeErrors(helpers)
  const routes = createRoutes(server, errors, log, options)

  const fail = (res, err) => {
    try {
      if (res.headersSent) return
      res.status(errors.statusOf(err)).json(errors.toResponse(err))
    } catch (e) {
      log.error('failed to send error response:', e)
    }
  }

  return (req, res, next) => {
    let route
    let match
    try {
      const path = req.path ?? ''
      if (!path.startsWith(`${PREFIX}/`)) return next()
      route = routes.find(r => r.method === req.method && (match = r.re.exec(path)))
      if (!route) return next()
    } catch (error) {
      log.error('dispatch failed:', error)
      return next()
    }

    void (async () => {
      try {
        const params = match.slice(1).map(p => decodeParam(p, errors))
        if (route.scopes) {
          if (!(await runMiddleware(server.requireAuth(route.scopes), req, res))) return
          if (server.standardJSONParser && !(await runMiddleware(server.standardJSONParser, req, res))) return
        }
        await route.run(req, res, params)
      } catch (error) {
        if (errors.statusOf(error) >= 500) log.error(`${req.method} ${req.path} failed:`, error)
        fail(res, error)
      }
    })()
  }
}

// ---------------------------------------------------------------------------
// Opt-in: Beeper's test network
// ---------------------------------------------------------------------------

// The server only offers its built-in test network, local-dummy, and only
// accepts a sign-in to it, when the account's feature flag bridge:local-dummy
// is on (common/features.ts isBridgeEnabled, read through
// BridgeLifecycleAPI.getFeatures). Beeper sets that flag; the bridge itself is
// always compiled in. A file named enable-local-dummy next to this module
// reports the flag as on. Delete the file and restart to turn it off.
export const LOCAL_DUMMY_FLAG = 'bridge:local-dummy'
export const LOCAL_DUMMY_SWITCH_FILE = 'enable-local-dummy'

export const localDummyRequested = (moduleURL = import.meta.url) => {
  try {
    return existsSync(new URL(LOCAL_DUMMY_SWITCH_FILE, moduleURL))
  } catch {
    return false
  }
}

// Wrap LIFECYCLE's getFeatures so that it reports the flag on.  Return
// whether the switch is in place.
export const installLocalDummySwitch = lifecycle => {
  if (!lifecycle || typeof lifecycle.getFeatures !== 'function') return false
  if (lifecycle[DUMMY_SWITCHED]) return true
  const original = lifecycle.getFeatures
  lifecycle.getFeatures = async function (...args) {
    const features = await original.apply(this, args)
    return { ...features, [LOCAL_DUMMY_FLAG]: true }
  }
  Object.defineProperty(lifecycle, DUMMY_SWITCHED, { value: true })
  return true
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

export const install = (server, helpers = {}) => {
  const log = makeLog(server)
  if (server?.[INSTALLED]) return server[INSTALLED]

  // First, so that no chat list is answered before the accounts are in.
  try {
    const gate = createAccountsGate(server, log)
    const bc = server.beeperConnect.beeperClient
    bc.unsubscribeFromAppEvents?.(CHAT_LIST_SUBSCRIBER_ID)
    bc.subscribeToAppEvents(gate.onEvents, CHAT_LIST_SUBSCRIBER_ID)
    installChatListWait(server.beeperConnect.tools, gate, log)
  } catch (error) {
    log.error('chat list wait not installed:', error)
  }

  // The waits of the answers wake when a sync ends, so they need the hold.
  const tracker = createSyncTracker()
  let hold = null
  try {
    hold = createSyncHold(server, tracker, log)
    if (hold) installSavedAnswers(server.beeperConnect.tools, tracker, log)
  } catch (error) {
    log.error('chat.upserted hold or saved answers not installed:', error)
  }

  let drafts = null
  try {
    drafts = createDraftSync(server, log)
    drafts.start().catch(error => log.error('drafts sync did not start:', error))
  } catch (error) {
    log.error('drafts sync not installed:', error)
    drafts = null
  }

  let extraRoutes = null
  if (harness?.loadError) {
    log.error('harness.mjs failed to load:', harness.loadError)
  } else if (harness) {
    try {
      extraRoutes = harness.installHarness(server, log).routes
    } catch (error) {
      log.error('harness not installed:', error)
    }
  }

  let dispatcher
  try {
    dispatcher = createDispatcher(server, helpers, log, { tracker: hold ? tracker : null, drafts, extraRoutes })
  } catch (error) {
    log.error('route setup failed:', error)
    dispatcher = (_req, _res, next) => next()
  }

  try {
    const tools = server.beeperConnect.tools
    installMessageWrappers(tools, createNameResolver(server, log), log)
  } catch (error) {
    log.error('message wrappers not installed:', error)
  }

  try {
    installDraftStore(server.beeperConnect.tools, () => server.beeperConnect.beeperClient?.indexDB, log,
      drafts ? drafts.schedule : null)
  } catch (error) {
    log.error('draft store not installed:', error)
  }

  try {
    const bc = server.beeperConnect.beeperClient
    bc.unsubscribeFromAppEvents?.(TYPING_SUBSCRIBER_ID)
    bc.subscribeToAppEvents(createTypingHandler(server, log), TYPING_SUBSCRIBER_ID)
  } catch (error) {
    log.error('typing subscription failed:', error)
  }

  if (localDummyRequested()) {
    try {
      if (installLocalDummySwitch(server.beeperConnect.tools.bridgeLifecycle)) {
        log.log('local-dummy switched on by', LOCAL_DUMMY_SWITCH_FILE)
      } else {
        log.error('local-dummy requested, but the bridge lifecycle was not found')
      }
    } catch (error) {
      log.error('local-dummy switch failed:', error)
    }
  }

  try {
    const bc = server.beeperConnect.beeperClient
    bc.unsubscribeFromAppEvents?.(UNION_SUBSCRIBER_ID)
    bc.subscribeToAppEvents(createUnionHandler(server, log, hold?.announce), UNION_SUBSCRIBER_ID)
  } catch (error) {
    log.error('merged chat subscription failed:', error)
  }

  try {
    const bc = server.beeperConnect.beeperClient
    bc.unsubscribeFromAppEvents?.(ACCOUNTS_SUBSCRIBER_ID)
    bc.subscribeToAppEvents(createAccountsHandler(server, log), ACCOUNTS_SUBSCRIBER_ID)
  } catch (error) {
    log.error('accounts subscription failed:', error)
  }

  try {
    Object.defineProperty(server, INSTALLED, { value: dispatcher, configurable: true })
  } catch {
    // A frozen server object only loses idempotence of the dispatcher.
  }
  log.log('installed')
  return dispatcher
}
