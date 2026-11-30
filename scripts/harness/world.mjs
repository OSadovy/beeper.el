// Turn the fake server's world (test/fixtures/world.json, described in
// test/beeper-fake.el's commentary) into what a Beeper Server in agent
// harness mode starts from: a signed-in state and bridge accounts for its
// index database, and one sync payload of Matrix rooms, as the SDK would
// deliver them.
//
// The server derives every chat and message field itself from those
// events, so what comes out is the real server's reading of the world,
// not a copy of the fake's records.  What the world says that has no
// Matrix event behind it, or that the server only learns from the SDK, is
// listed in `skipped`, never silently dropped.

export const HARNESS_TOKEN = 'harness-token'
const BEEPER_ACCOUNT = 'hungryserv'
const PUBLIC_BEEPER_ACCOUNT = 'matrix'
const UNION_ROOM_TYPE = 'com.beeper.union'
const UNION_VIA = ['beeper.com']
const ROOM_MENTION = '@room'

const POLL_START = 'org.matrix.msc3381.poll.start'
const POLL_RESPONSE = 'org.matrix.msc3381.poll.response'
const POLL_END = 'org.matrix.msc3381.poll.end'
const POLL_TEXT = 'org.matrix.msc1767.text'

// Rooms of the Beeper account the server treats apart (constants.ts,
// features.ts, beeper.ts UserAccountData).
const TRANSCRIPTIONS_ROOM_ID = '!transcriptions:beeper.local'
const TRANSCRIPTIONS_ROOM_TYPE = 'com.beeper.transcriptions'
const FEATURE_FLAGS = 'localhost.com.beeper.feature_flags'
const LABELS_FEATURE = 'labels-v2'
const LABEL_VIA = ['beeper.com']

// Account status (bridge-lifecycle.ts mapAccountStatus) back to the bridge
// state it is read from.
const REMOTE_STATE = {
  connected: 'CONNECTED',
  connecting: 'CONNECTING',
  backfilling: 'BACKFILLING',
  reconnect_required: 'BAD_CREDENTIALS',
  disconnected: 'TRANSIENT_DISCONNECT',
  attention_required: 'UNKNOWN_ERROR',
}

const MSGTYPE = {
  TEXT: 'm.text',
  NOTICE: 'm.notice',
  IMAGE: 'm.image',
  VIDEO: 'm.video',
  AUDIO: 'm.audio',
  VOICE: 'm.audio',
  FILE: 'm.file',
}

const isRecord = v => v !== null && typeof v === 'object' && !Array.isArray(v)
const isMxc = url => typeof url === 'string' && /^(local)?mxc:\/\//.test(url)
const compact = o => Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined && v !== null && v !== ''))

const ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', '#39': "'" }
const decodeEntities = s => s.replace(/&(#\d+|#x[0-9a-f]+|\w+);/gi, (m, e) => {
  if (ENTITIES[e] !== undefined) return ENTITIES[e]
  if (e[0] === '#') return String.fromCodePoint(e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : +e.slice(1))
  return m
})
export const htmlToPlain = html => decodeEntities(String(html)
  .replace(/<br\s*\/?>/gi, '\n')
  .replace(/<\/(p|div|li|blockquote|pre)>/gi, '\n')
  .replace(/<[^>]*>/g, ''))
  .replace(/\n+$/, '')
const isHTML = text => /<[a-zA-Z/][^>]*>/.test(text)

// Message text is served as HTML, a plain body escaped; give the event both
// a plain body and, when there is markup, the formatted body.
const textContent = text => {
  if (typeof text !== 'string') return {}
  if (!isHTML(text)) return { body: decodeEntities(text) }
  return { body: htmlToPlain(text), format: 'org.matrix.custom.html', formatted_body: text }
}

// Event IDs made up here: unique per room, and never like the world's.
const slug = roomID => roomID.slice(1).split(':')[0].replace(/[^A-Za-z0-9]/g, '')

const camelToSnake = s => s.replace(/[A-Z]/g, c => `_${c.toLowerCase()}`)

// The served capabilities back to the room features they are mapped from
// (tools.ts mapChatCapabilitiesForConnect).
export const capabilitiesToFeatures = caps => {
  if (!isRecord(caps)) return undefined
  const out = {}
  for (const [key, value] of Object.entries(caps)) {
    if (value === undefined) continue
    switch (key) {
      case 'formatting':
        out.formatting = value
        break
      case 'attachments':
        out.file = Object.fromEntries(Object.entries(value).map(([k, v]) => [k, Object.fromEntries(
          Object.entries(v).map(([f, x]) => [camelToSnake(f), x]))]))
        break
      case 'messageRequest':
      case 'participantActions':
        out[key === 'messageRequest' ? 'message_request' : 'member_actions'] = Object.fromEntries(
          Object.entries(value).map(([f, x]) => [camelToSnake(f), x]))
        break
      case 'disappearingTimer':
        out.disappearing_timer = compact({
          types: value.types?.map(t => camelToSnake(t)),
          timers: value.timers,
          omit_empty_timer: value.omitEmptyTimer,
        })
        break
      case 'state': {
        const names = { disappearingTimer: 'com.beeper.disappearing_timer', avatar: 'm.room.avatar', title: 'm.room.name', description: 'm.room.topic' }
        out.state = Object.fromEntries(Object.entries(value).map(([f, x]) => [names[f] ?? f, x]))
        break
      }
      default:
        out[camelToSnake(key)] = value
    }
  }
  return out
}

// A bridge account (common/bridge-account.ts) for a served account record,
// or null with the reason.
const bridgeAccountFor = (account, { selfID, deviceID }) => {
  const remote = REMOTE_STATE[account.status]
  if (!remote) return { error: `status ${account.status} has no bridge state that reads back as it` }
  const user = account.user ?? {}
  const state = compact({
    state: remote,
    message: account.statusText,
  })
  state.shouldShowErrorToUser = remote !== 'CONNECTED'
  const profile = compact({
    name: user.fullName,
    phone: user.phoneNumber,
    email: user.email,
    username: user.username,
    avatar: isMxc(user.imgURL) ? user.imgURL : undefined,
  })
  if (account.accountID === PUBLIC_BEEPER_ACCOUNT) {
    return {
      account: {
        bridgeID: BEEPER_ACCOUNT,
        accountID: selfID,
        displayName: user.displayText ?? account.network ?? 'Beeper',
        disabled: false,
        bridge: { type: BEEPER_ACCOUNT, provider: 'cloud', state: 'RUNNING', info: {} },
        network: { name: 'beeper', displayName: account.network ?? 'Beeper' },
        profile,
        state,
      },
    }
  }
  const { id: bridgeID, type, provider } = account.bridge ?? {}
  const loginID = account.loginID
  const expected = provider === 'local' ? `${bridgeID}_${loginID}` : provider === 'cloud' ? `${bridgeID}.${loginID}` : null
  if (!bridgeID || !loginID || expected !== account.accountID) {
    return { error: `account ID does not follow from bridge ${bridgeID} (${provider}) and login ${loginID}` }
  }
  return {
    account: {
      bridgeID,
      accountID: loginID,
      displayName: user.displayText ?? account.network ?? type,
      disabled: false,
      bridge: { type, provider, state: 'RUNNING' },
      network: { name: type, displayName: account.network ?? type },
      profile,
      state,
      ...(provider === 'local' && {
        localBridgeSetupIntent: 'SETUP',
        devices: { [deviceID]: { state: 'SETUP' } },
      }),
    },
  }
}

export const harnessState = ({ selfID, deviceID, homeserver, token = HARNESS_TOKEN }) => ({
  user_id: selfID,
  device_id: deviceID,
  access_token: token,
  homeserver,
  verified: true,
  subscription_required: false,
  secret_storage: true,
  cross_signing: true,
  secrets: { master_key: true, self_signing_key: true, user_signing_key: true, megolm_backup_key: true, recovery_code: true },
  other_devices: false,
  key_backup: true,
  crypto_reset_required: false,
  first_sync_done: true,
  error: '',
  crashed: false,
  initialized: true,
  has_backed_up_code: true,
  recovery_code_generated_at: 0,
})

// Convert WORLD.  NOW (ms) is the time the world's own `now` is moved to;
// every time in it moves by the same amount, as the fake does on load.
export const convertWorld = (world, { now = Date.now(), token = HARNESS_TOKEN } = {}) => {
  const skipped = []
  const skip = (where, what) => skipped.push(`${where}: ${what}`)
  const shift = now - Date.parse(world.now ?? new Date(now).toISOString())
  const at = iso => Date.parse(iso) + shift

  const matrix = world.app?.matrix ?? {}
  const selfID = matrix.userID
  if (!selfID) throw new Error('world has no app.matrix.userID')
  const deviceID = matrix.deviceID || 'HARNESS'
  const state = harnessState({ selfID, deviceID, homeserver: matrix.homeserver ?? 'https://matrix.beeper.com/', token })

  for (const key of ['bridges', 'contacts']) {
    const n = Array.isArray(world[key]) ? world[key].length : isRecord(world[key]) ? Object.keys(world[key]).length : 0
    if (n) skip(`world.${key}`, `${n} entries not converted`)
  }
  skip('world.app', 'only matrix.userID, deviceID and homeserver are used; the setup flow is not')

  const accounts = new Map()
  const bridgeAccounts = []
  for (const account of world.accounts ?? []) {
    const { account: ba, error } = bridgeAccountFor(account, { selfID, deviceID })
    if (error) {
      skip(`account ${account.accountID}`, error)
      continue
    }
    accounts.set(account.accountID, { world: account, bridge: ba })
    bridgeAccounts.push(ba)
  }

  const chatsByID = new Map((world.chats ?? []).map(c => [c.id, c]))
  const rooms = []
  const muted = []
  const postStart = { mergeDefaults: [], drafts: [] }
  const chatIDs = []
  const transcriptions = []
  const labelsByID = new Map()
  for (const label of world.labels ?? []) {
    if (typeof label.id === 'string' && label.id.startsWith('!')) labelsByID.set(label.id, { ...label, chatIDs: [] })
    else skip(`label ${label.id}`, 'its ID is not a room ID, as a label\'s is')
  }

  // Merged chats come after their members.
  const unions = (world.chats ?? []).filter(c => c.merge)
  const plain = (world.chats ?? []).filter(c => !c.merge)
  for (const chat of [...plain, ...unions]) {
    const where = `chat ${chat.id} (${chat.title})`
    const acct = accounts.get(chat.accountID)
    if (!acct) {
      skip(where, `account ${chat.accountID} was not converted`)
      continue
    }
    const room = chat.merge
      ? unionRoom(chat, { selfID, at, chatsByID, skip: what => skip(where, what) })
      : chatRoom(chat, acct, { selfID, at, now, skip: what => skip(where, what) })
    if (!room) continue
    rooms.push(room)
    chatIDs.push(chat.id)
    if (chat.isMuted) muted.push(chat.id)
    if (chat.merge?.defaultChatID) postStart.mergeDefaults.push({ chatID: chat.id, defaultChatID: chat.merge.defaultChatID })
    if (chat.draft) {
      if (typeof chat.draft.text === 'string' && !chat.draft.attachments?.length) postStart.drafts.push({ chatID: chat.id, text: chat.draft.text })
      else skip(where, 'draft with attachments')
    }
    for (const label of chat.labels ?? []) {
      if (!labelsByID.has(label.id)) skip(where, `label ${label.id} is not among the world's labels`)
      else labelsByID.get(label.id).chatIDs.push(chat.id)
    }
    transcriptions.push(...(room.transcriptions ?? []))
    delete room.transcriptions
  }
  if (chatIDs.length) skip('chats', 'localChatID and message IDs are the server\'s own row numbers, not the world\'s')

  // Labels are spaces of yours whose children are the labelled chats, and
  // the server lists them only when the labels feature is on.
  for (const label of labelsByID.values()) rooms.push(labelRoom(label, { selfID, now }))
  const accountData = []
  if (muted.length) accountData.push({ type: 'com.beeper.muted', content: { room_ids: muted } })
  if (labelsByID.size) accountData.push({ type: FEATURE_FLAGS, content: { features: { '*': { [LABELS_FEATURE]: true } } } })

  const payload = {
    total_room_count: rooms.length,
    data: { rooms, account_data: { events: accountData } },
  }
  // Transcriptions come through a room of their own, and the server files
  // one only under a message it already has: they go in a sync after the
  // one that brings the messages (the server handles one sync's rooms at
  // the same time).
  const payloads = [payload]
  if (transcriptions.length) {
    payloads.push({
      total_room_count: 1,
      data: { rooms: [transcriptionsRoom(transcriptions, { selfID, now })], account_data: { events: [] } },
    })
  }
  return {
    state,
    bridgeAccounts,
    payload,
    payloads,
    expect: {
      accountIDs: [...accounts.keys()],
      chatIDs,
      token,
    },
    postStart,
    skipped,
  }
}

const bridgeBotFor = (bridgeID, provider) => provider === 'local'
  ? `@_bridgebot:${bridgeID}.localhost`
  : `@${bridgeID}bot:beeper.local`

// One message's events: the message itself, then events about it that the
// timeline carries after it (reactions, edit, redaction, votes, send
// status).  Those follow-ups take hs orders below every message of the
// room, so that they neither become the newest event nor, when they are
// your own, read the chat up to them (the server's implicit read receipt).
const messageEvents = (m, ctx) => {
  const { selfID, at, byID, bot, skip, ev, aux, late } = ctx
  const ts = at(m.timestamp)
  const order = Number(m.sortKey)
  const eventID = m._eventID
  const where = `message ${m.id}`
  const out = []
  const after = []
  const relates = m.linkedMessageID
    ? (byID.get(m.linkedMessageID)?._eventID
        ? { 'm.relates_to': { 'm.in_reply_to': { event_id: byID.get(m.linkedMessageID)._eventID } } }
        : (skip(`${where}: reply to ${m.linkedMessageID}, which is not in the chat`), {}))
    : {}
  // Bridges always say whom a message mentions, if no one ({}); without it
  // the server serves mentions: null.
  const mentions = {
    'm.mentions': Array.isArray(m.mentions) && m.mentions.length
      ? compact({ user_ids: m.mentions.filter(id => id !== ROOM_MENTION), room: m.mentions.includes(ROOM_MENTION) || undefined })
      : {},
  }
  const links = m.links?.length
    ? {
        'com.beeper.linkpreviews': m.links.map(l => compact({
          matched_url: l.url,
          'og:title': l.title,
          'og:description': l.summary,
          'og:image': l.img,
          'og:image:width': l.imgSize?.width,
          'og:image:height': l.imgSize?.height,
        })),
      }
    : {}

  const type = m.type ?? m._type
  let content
  let eventType = 'm.room.message'
  if (type === 'POLL' && m._poll) {
    const p = m._poll
    eventType = POLL_START
    content = {
      [POLL_TEXT]: p.question,
      [POLL_START]: compact({
        question: { [POLL_TEXT]: p.question },
        kind: p.kind === 'undisclosed' ? 'org.matrix.msc3381.poll.undisclosed' : 'org.matrix.msc3381.poll.disclosed',
        max_selections: p.maxSelections ?? 1,
        answers: p.answers.map(a => ({ id: a.id, [POLL_TEXT]: a.text })),
      }),
      ...relates,
    }
    const votes = new Map()
    for (const [answer, voters] of Object.entries(p.responses ?? {})) {
      for (const voter of voters) votes.set(voter, [...(votes.get(voter) ?? []), answer])
    }
    for (const [voter, answers] of votes) {
      after.push(ev(POLL_RESPONSE, voter, ts, {
        [POLL_RESPONSE]: { answers },
        'm.relates_to': { rel_type: 'm.reference', event_id: eventID },
      }, aux()))
    }
    if (p.isFinal) {
      after.push(ev(POLL_END, m.senderID, ts, {
        [POLL_END]: {},
        [POLL_TEXT]: 'Poll ended',
        'm.relates_to': { rel_type: 'm.reference', event_id: eventID },
      }, aux()))
    }
  } else if (MSGTYPE[type] || type === 'STICKER') {
    const att = m.attachments?.[0]
    if (m.attachments?.length > 1) skip(`${where}: only the first of ${m.attachments.length} attachments`)
    if (att) {
      if (!isMxc(att.srcURL ?? att.id)) skip(`${where}: attachment ${att.id} is not an mxc:// URL`)
      if (isRecord(att.transcription) && typeof att.transcription.transcription === 'string') {
        ctx.transcriptions.push({ ...att.transcription, roomID: m.chatID ?? ctx.roomID, eventID, ts })
      } else if (att.transcription) {
        skip(`${where}: transcription ${JSON.stringify(att.transcription)} has no text`)
      }
      const info = compact({
        mimetype: att.mimeType || undefined,
        size: att.fileSize,
        w: att.size?.width,
        h: att.size?.height,
        duration: att.duration != null ? Math.round(att.duration * 1000) : undefined,
        thumbnail_url: isMxc(att.posterImg) ? att.posterImg : undefined,
        'fi.mau.gif': att.isGif || undefined,
      })
      const caption = typeof m.text === 'string' ? textContent(m.text) : {}
      content = compact({
        ...(type === 'STICKER' ? {} : { msgtype: MSGTYPE[type] }),
        body: caption.body ?? att.fileName ?? '',
        format: caption.format,
        formatted_body: caption.formatted_body,
        filename: att.fileName,
        url: att.srcURL ?? att.id,
        info,
        ...(type === 'VOICE' && { 'org.matrix.msc3245.voice': {} }),
      })
      if (type === 'STICKER') eventType = 'm.sticker'
    } else {
      content = { msgtype: MSGTYPE[type] ?? 'm.text', ...textContent(m.text ?? '') }
    }
    Object.assign(content, relates, mentions, links)
  } else {
    // A message the world serves without a type: a membership change and
    // the like.  The caller turns "<name> left …" into the member's leave.
    return { events: [], after: [], untyped: true }
  }

  const message = ev(eventType, m.senderID, ts, content, order, eventID)
  out.push(message)

  if (m.editedTimestamp) {
    // The server applies an edit only from hs order 0 up (no earlier edit
    // has an order below that), so in a chat whose sort keys reach below 0
    // an edit goes after every message instead; yours would read the chat
    // up to it, so that one is left out.
    let order = aux()
    if (order < 0) order = m.senderID === selfID ? null : late()
    if (order === null) {
      skip(`${where}: your own edit, in a chat with negative sort keys`)
    } else {
      const { 'm.relates_to': _r, ...newContent } = content
      after.push(ev(eventType, m.senderID, at(m.editedTimestamp), {
        ...newContent,
        ...(typeof newContent.body === 'string' && { body: `* ${newContent.body}` }),
        'm.new_content': newContent,
        'm.relates_to': { rel_type: 'm.replace', event_id: eventID },
      }, order))
    }
  }
  for (const r of m.reactions ?? []) {
    const key = r.emoji === false && isMxc(r.imgURL) ? r.imgURL : r.reactionKey
    after.push(ev('m.reaction', r.participantID, ts, {
      'm.relates_to': { rel_type: 'm.annotation', event_id: eventID, key },
      ...(r.emoji === false && { 'com.beeper.reaction.shortcode': r.reactionKey }),
    }, aux()))
  }
  if (m.sendStatus && m.senderID === selfID && bot) {
    const s = m.sendStatus
    after.push(ev('com.beeper.message_send_status', bot, s.timestamp ? at(s.timestamp) : ts, compact({
      status: s.status,
      reason: s.reason,
      message: s.message,
      'm.relates_to': { rel_type: 'm.reference', event_id: eventID },
    }), aux()))
  }
  if (m.isDeleted) {
    after.push({
      ...ev('m.room.redaction', m.senderID, ts, compact({
        redacts: eventID,
        'com.beeper.dont_render_redacted_placeholder': m.isHidden ? true : undefined,
      }), aux()),
      redacts: eventID,
    })
  } else if (m.isHidden) {
    skip(`${where}: hidden but not deleted`)
  }
  if (m.seen && typeof m.seen !== 'object') skip(`${where}: seen ${JSON.stringify(m.seen)} is not a map`)
  return { events: out, after }
}

const chatRoom = (chat, acct, { selfID, at, now, skip }) => {
  const roomID = chat.id
  const isLocal = roomID.endsWith('.localhost')
  const isMatrix = acct.world.accountID === PUBLIC_BEEPER_ACCOUNT
  const { bridgeID, accountID: loginID, bridge } = acct.bridge
  const bot = isMatrix ? null : bridgeBotFor(bridgeID, bridge.provider)
  const single = chat.type !== 'group'
  const messages = chat.messages ?? []
  const byID = new Map(messages.map(m => [m.id, m]))

  if (!isMatrix && !isLocal && !roomID.endsWith(':beeper.local')) {
    skip(`room ID is neither a local (.localhost) nor a cloud (:beeper.local) room of ${chat.accountID}`)
  }
  if (isMatrix && (isLocal || roomID.endsWith(':beeper.local'))) {
    skip('a Beeper account chat with a bridged room ID')
  }

  const orders = messages.map(m => Number(m.sortKey)).filter(Number.isFinite)
  const minOrder = orders.length ? Math.min(...orders) : 0
  // State events, then follow-ups, take orders counting down from just
  // below the first message; late() counts up from above the newest.
  let auxOrder = minOrder - 1
  const aux = () => auxOrder--
  let lateOrder = (orders.length ? Math.max(...orders) : 0) + 1
  const late = () => lateOrder++
  const firstTs = messages.length ? at(messages[0].timestamp) : now - 86_400_000
  const t0 = firstTs - 60_000
  const participants = chat.participants ?? []
  let serial = 0
  const ev = (type, sender, ts, content, order, eventID, stateKey) => compact({
    type,
    sender,
    origin_server_ts: ts,
    event_id: eventID ?? `$harness-${slug(roomID)}-${++serial}`,
    room_id: roomID,
    content,
    ...(stateKey !== undefined && { state_key: stateKey }),
    unsigned: { 'com.beeper.hs.order': order },
  })

  // The room's creator: the bridge bot, or on the Beeper account someone
  // other than you.  Room version 10 gives creators no power of their own;
  // only the bot and the world's admins get any.
  const creator = bot ?? participants.find(p => !p.isSelf && !p.hasExited)?.id ?? selfID
  const stateOrder = () => auxOrder--
  const state = [
    ev('m.room.create', creator, t0, compact({
      creator,
      room_version: '10',
      'com.beeper.is_dm': isMatrix && single ? true : undefined,
    }), stateOrder(), undefined, ''),
  ]
  if (!isMatrix) {
    state.push(ev('m.bridge', bot, t0, {
      bridgebot: bot,
      creator: bot,
      protocol: { id: bridge.type, displayname: acct.world.network ?? bridge.type },
      channel: compact({
        id: roomID.slice(1).split(':')[0],
        displayname: chat.title,
        'fi.mau.receiver': loginID,
        'com.beeper.message_request': chat._isMessageRequest ? true : undefined,
      }),
      'com.beeper.bridge_name': bridgeID,
      'com.beeper.room_type': single ? 'dm' : '',
      'com.beeper.room_type.v2': single ? 'dm' : 'group_dm',
    }, stateOrder(), undefined, `${bridgeID}/${roomID}`))
  }
  const admins = participants.filter(p => p.isAdmin).map(p => p.id)
  state.push(ev('m.room.power_levels', creator, t0, {
    users: Object.fromEntries([...(bot ? [[bot, 100]] : []), ...admins.map(id => [id, 100])]),
    users_default: 0,
    events_default: chat.isReadOnly ? 50 : 0,
    state_default: 50,
  }, stateOrder(), undefined, ''))
  if (chat.title) state.push(ev('m.room.name', creator, t0, { name: chat.title }, stateOrder(), undefined, ''))
  // Bridges set a topic even when it is empty, and the server serves
  // that as "" rather than null.
  if (typeof chat.description === 'string') {
    state.push(ev('m.room.topic', creator, t0, { topic: chat.description }, stateOrder(), undefined, ''))
  }
  if (chat.imgURL) {
    if (isMxc(chat.imgURL)) state.push(ev('m.room.avatar', creator, t0, { url: chat.imgURL }, stateOrder(), undefined, ''))
    else skip(`imgURL ${chat.imgURL} is not an mxc:// URL`)
  }
  const features = { ...capabilitiesToFeatures(chat.capabilities), ...(chat._features ?? {}) }
  if (chat.capabilities || chat._features) {
    state.push(ev('com.beeper.room_features', creator, t0, features, stateOrder(), undefined, ''))
  }
  // The timer as the bridge sets it (mautrix's DisappearingTimer).  The
  // server keeps it on the room but serves messageExpirySeconds from a
  // field that nothing fills, so it reads back as null.
  if (chat.messageExpirySeconds != null) {
    const type = chat.capabilities?.disappearingTimer?.types?.[0]
    state.push(ev('com.beeper.disappearing_timer', creator, t0, {
      type: type ? camelToSnake(type) : 'after_send',
      timer: chat.messageExpirySeconds * 1000,
    }, stateOrder(), undefined, ''))
  }

  // Members: everyone joins at the start; one who has left leaves where
  // the world shows it (a typeless "<name> left …" message), else at the
  // start too.  Their phone numbers and emails as the bridge gives them
  // (parseIdentifiers, sdk-utils.ts).  A user name it gives under the
  // network's own scheme (twitter:, telegram:…); on a chat of the Beeper
  // account the server makes it of the member's Matrix ID instead.
  const identifiers = p => {
    const ids = [p.phoneNumber && `tel:${p.phoneNumber}`, p.email && `mailto:${p.email}`].filter(Boolean)
    return ids.length ? ids : undefined
  }
  const member = (p, membership, ts, order, eventID) => {
    const e = ev('m.room.member', p.id, ts, compact({
      membership,
      displayname: p.fullName,
      avatar_url: isMxc(p.imgURL) ? p.imgURL : undefined,
      'com.beeper.bridge.identifiers': identifiers(p),
      'com.beeper.bridge.is_network_bot': p.isNetworkBot ? true : undefined,
    }), order, eventID, p.id)
    // A leave follows the member's join, which the server reads from the
    // previous content: "X left the chat" rather than "X is no longer in
    // the chat".
    if (membership === 'leave') e.unsigned.prev_content = { membership: 'join', displayname: p.fullName }
    return e
  }
  if (!participants.some(p => p.id === selfID)) skip('you are not among its participants; joined anyway')
  const everyone = participants.some(p => p.id === selfID) ? participants : [...participants, { id: selfID, isSelf: true }]
  for (const p of everyone) {
    if (p.imgURL && !isMxc(p.imgURL)) skip(`participant ${p.id} imgURL ${p.imgURL} is not an mxc:// URL`)
    if (p.username && !isMatrix) skip(`participant ${p.id} username: the bridge gives it under the network's own scheme`)
    state.push(member(p, 'join', t0, stateOrder()))
  }
  const exited = participants.filter(p => p.hasExited)

  // The timeline.
  const timeline = []
  const followUps = []
  const transcriptions = []
  const ctx = { selfID, at, byID, bot, ev, aux, late, skip, roomID, transcriptions }
  const leftAt = new Map()
  for (const m of messages) {
    const { events, after, untyped } = messageEvents(m, ctx)
    if (untyped) {
      const p = exited.find(x => x.fullName && typeof m.text === 'string' && m.text.includes(x.fullName) && !leftAt.has(x.id))
      if (p) {
        leftAt.set(p.id, true)
        timeline.push(member(p, 'leave', at(m.timestamp), Number(m.sortKey), m._eventID))
      } else {
        skip(`message ${m.id}: typeless message ${JSON.stringify(m.text ?? '')} has no event to stand for it`)
      }
      continue
    }
    timeline.push(...events)
    followUps.push(...after)
  }
  for (const p of exited) {
    if (!leftAt.has(p.id)) state.push(member(p, 'leave', t0 + 1, stateOrder()))
  }
  timeline.push(...followUps)

  // Receipts: yours at the world's read position, others' at the newest
  // message each has seen.
  const ephemeral = []
  const receipts = {}
  const addReceipt = (eventID, userID, ts, order) => {
    receipts[eventID] ??= { 'm.read': {} }
    receipts[eventID]['m.read'][userID] = { ts, 'com.beeper.hs.order': order }
  }
  const bySortKey = new Map(messages.map(m => [String(m.sortKey), m]))
  const readTo = chat.lastReadMessageSortKey != null ? bySortKey.get(String(chat.lastReadMessageSortKey)) : null
  if (chat.lastReadMessageSortKey != null && chat.lastReadMessageSortKey !== '0' && !readTo) {
    skip(`lastReadMessageSortKey ${chat.lastReadMessageSortKey} is no message of the chat`)
  }
  if (readTo) addReceipt(readTo._eventID, selfID, at(readTo.timestamp), Number(readTo.sortKey))
  const seenBy = new Map()
  for (const m of messages) {
    if (!isRecord(m.seen)) continue
    for (const [userID, time] of Object.entries(m.seen)) {
      if (userID === selfID) continue
      seenBy.set(userID, { m, ts: typeof time === 'string' ? at(time) : at(m.timestamp) })
    }
  }
  for (const [userID, { m, ts }] of seenBy) addReceipt(m._eventID, userID, ts, Number(m.sortKey))
  if (Object.keys(receipts).length) ephemeral.push({ type: 'm.receipt', content: receipts })

  const accountData = [{
    type: 'm.tag',
    content: { tags: { ...(chat.isPinned && { 'm.favourite': { order: 0.5 } }), ...(chat.isLowPriority && { 'm.lowpriority': {} }) } },
  }]
  if (readTo) accountData.push({ type: 'm.fully_read', content: { event_id: readTo._eventID } })
  if (chat.isMarkedUnread) accountData.push({ type: 'm.marked_unread', content: { unread: true, ts: now } })
  if (chat.isArchived) {
    const last = messages.length ? Math.max(...orders) : 0
    accountData.push({ type: 'com.beeper.inbox.done', content: { updated_ts: now, at_order: last } })
  }
  if (chat.reminder) {
    accountData.push({
      type: 'com.beeper.chats.reminder',
      content: { remind_at_ms: at(chat.reminder.remindAt), dismiss_on_incoming_message: chat.reminder.dismissOnIncomingMessage ?? true },
    })
  }
  if (chat.snooze) {
    accountData.push({
      type: 'com.beeper.chats.snoozed',
      content: compact({ snoozed_until_ms: at(chat.snooze.snoozeUntil), user_snoozed_at: chat.snooze.userSnoozedAt ? at(chat.snooze.userSnoozedAt) : undefined }),
    })
  }

  return { type: 0, room_id: roomID, state, timeline, ephemeral, account_data: accountData, transcriptions }
}

// A label: a space of yours (m.room.create with com.beeper.label), named,
// whose m.space.child state lists its chats (EventSyncContext.ts
// m.room.create and handleSpaceChildEvent; IndexDatabase.ts
// GET_LABEL_THREADS_SQL).
const labelRoom = (label, { selfID, now }) => {
  const roomID = label.id
  const t0 = now - 30 * 86_400_000
  let order = -1_000_000
  let serial = 0
  const ev = (type, content, stateKey) => ({
    type,
    sender: selfID,
    origin_server_ts: t0,
    event_id: `$harness-${slug(roomID)}-${++serial}`,
    room_id: roomID,
    content,
    state_key: stateKey,
    unsigned: { 'com.beeper.hs.order': order++ },
  })
  const state = [
    ev('m.room.create', { creator: selfID, room_version: '10', type: 'm.space', 'com.beeper.label': true }, ''),
    ev('m.room.power_levels', { users: { [selfID]: 100 }, events_default: 0, state_default: 50 }, ''),
    ev('m.room.member', { membership: 'join' }, selfID),
    ev('m.room.name', { name: label.name }, ''),
    ...label.chatIDs.map(id => ev('m.space.child', { via: LABEL_VIA }, id)),
  ]
  return { type: 0, room_id: roomID, state, timeline: [], ephemeral: [], account_data: [] }
}

// The room your transcriptions of voice notes are kept in: each a
// com.beeper.transcription event of yours pointing at its message
// (BridgedPlatformAPI.ts setTranscription, BeeperClient.ts
// handleTranscriptionEvent).
const transcriptionsRoom = (list, { selfID, now }) => {
  const roomID = TRANSCRIPTIONS_ROOM_ID
  let serial = 0
  let order = 1
  const ev = (type, content, ts, stateKey) => compact({
    type,
    sender: selfID,
    origin_server_ts: ts,
    event_id: `$harness-${slug(roomID)}-${++serial}`,
    room_id: roomID,
    content,
    state_key: stateKey,
    unsigned: { 'com.beeper.hs.order': order++ },
  })
  const t0 = Math.min(now, ...list.map(t => t.ts)) - 60_000
  const state = [
    ev('m.room.create', { creator: selfID, room_version: '10', type: TRANSCRIPTIONS_ROOM_TYPE }, t0, ''),
    ev('m.room.member', { membership: 'join' }, t0, selfID),
  ]
  const timeline = list.map(t => ev('com.beeper.transcription', compact({
    msgtype: 'com.beeper.transcription',
    'com.beeper.relates_to': { room_id: t.roomID, event_id: t.eventID, rel_type: 'com.beeper.transcription' },
    'com.beeper.transcription.model': t.engine,
    'com.beeper.transcription.language': t.language,
    'm.text': [{ body: t.transcription }],
  }), t.ts))
  return { type: 0, room_id: roomID, state, timeline, ephemeral: [], account_data: [] }
}

// A merged chat: a room of type com.beeper.union on the Beeper account,
// whose m.space.child state names its members (as Beeper Desktop writes it).
const unionRoom = (chat, { selfID, at, chatsByID, skip }) => {
  const roomID = chat.id
  const members = chat.merge.chatIDs ?? []
  for (const id of members) if (!chatsByID.has(id)) skip(`member ${id} is not in the world`)
  const memberTimes = members.flatMap(id => (chatsByID.get(id)?.messages ?? []).map(m => at(m.timestamp)))
  const t0 = (memberTimes.length ? Math.min(...memberTimes) : Date.now()) - 120_000
  let order = -1_000_000
  let serial = 0
  const ev = (type, content, stateKey) => ({
    type,
    sender: selfID,
    origin_server_ts: t0,
    event_id: `$harness-${slug(roomID)}-${++serial}`,
    room_id: roomID,
    content,
    state_key: stateKey,
    unsigned: { 'com.beeper.hs.order': order++ },
  })
  const state = [
    ev('m.room.create', { creator: selfID, room_version: '10', type: UNION_ROOM_TYPE }, ''),
    // Desktop makes you its admin; the world says you are not one.
    ev('m.room.power_levels', { users: {}, events_default: 0, state_default: 50 }, ''),
    ev('m.room.member', { membership: 'join', displayname: (chat.participants ?? []).find(p => p.isSelf)?.fullName }, selfID),
    ...(chat.title ? [ev('m.room.name', { name: chat.title }, '')] : []),
    ...(typeof chat.description === 'string' ? [ev('m.room.topic', { topic: chat.description }, '')] : []),
    ...members.map(id => ev('m.space.child', { via: UNION_VIA }, id)),
  ]
  return { type: 0, room_id: roomID, state, timeline: [], ephemeral: [], account_data: [] }
}
