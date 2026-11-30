// A long chat for paging tests, in the world's own format, so that it goes
// through the same conversion as every other chat.  The same COUNT and
// SEED always give the same chat.

export const HISTORY_CHAT_TITLE = 'Long history'

// mulberry32: small, fast and the same everywhere.
const prng = seed => {
  let state = seed >>> 0
  return () => {
    state = (state + 0x6d2b79f5) >>> 0
    let t = state
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

const TEXTS = [
  'ok', 'sure', 'thanks!', 'got it', 'sounds good', 'on my way', 'lol', 'nice',
  'Did you see the update they pushed last night?',
  'Can we move the call to tomorrow morning?',
  'I finished the chapter, the ending was not what I expected at all.',
  'Sending the photos in a minute.',
  'Here is the link: https://example.invalid/notes',
  'Happy birthday! 🎉',
  'Done, please check',
  'Fine, agreed',
]
const REACTIONS = ['👍', '❤️', '😂', '🔥']

const DAY = 86_400_000

// The account the chat goes on: the first bridged cloud account, else the
// first local one, else the Beeper account itself.
const pickAccount = world => {
  const accounts = world.accounts ?? []
  return accounts.find(a => a.bridge?.provider === 'cloud' && a.accountID !== 'matrix')
    ?? accounts.find(a => a.bridge?.provider === 'local')
    ?? accounts.find(a => a.accountID === 'matrix')
}

const roomIDFor = account => {
  if (account.accountID === 'matrix') return '!harness-long-history:beeper.com'
  if (account.bridge.provider === 'local') return `!harness-long-history:${account.loginID}.${account.bridge.id}.localhost`
  return '!harness-long-history:beeper.local'
}

const partnerFor = account => {
  if (account.accountID === 'matrix') return '@history-partner:beeper.com'
  if (account.bridge.provider === 'local') return `@${account.bridge.type}_history:${account.bridge.id}.localhost`
  return `@${account.bridge.id}_history:beeper.local`
}

// A single chat of COUNT messages over about COUNT / 5 days, ending two
// hours before the world's `now`: bursts with quiet days between, some
// replies, reactions and edits; the last three unread.
export const historyChat = (world, count, { seed = 42 } = {}) => {
  const rnd = prng(seed)
  const pick = a => a[Math.floor(rnd() * a.length)]
  const account = pickAccount(world)
  if (!account) throw new Error('the world has no account to put the long history on')
  const self = world.app.matrix.userID
  const partner = partnerFor(account)
  const id = roomIDFor(account)
  const end = Date.parse(world.now) - 2 * 3_600_000
  const span = Math.max(1, Math.round(count / 5)) * DAY
  const gaps = Array.from({ length: count }, () => (rnd() < 0.03 ? 20 + rnd() * 60 : rnd()))
  const scale = span / gaps.reduce((a, b) => a + b, 0)
  let ts = end - span
  const messages = []
  const unread = Math.min(3, count)
  for (let i = 0; i < count; i++) {
    ts += Math.max(1000, Math.round(gaps[i] * scale))
    // Your own messages read the chat up to them on the server, so the
    // unread tail is the partner's.
    const mine = i < count - unread && rnd() < 0.45
    const sender = mine ? self : partner
    const m = {
      id: `h${i + 1}`,
      chatID: id,
      accountID: account.accountID,
      senderID: sender,
      timestamp: new Date(Math.min(ts, end)).toISOString(),
      sortKey: String(1000 + i + 1),
      type: 'TEXT',
      text: `${pick(TEXTS)} (#${i + 1})`,
      isSender: mine,
      isDeleted: false,
      mentions: [],
      _eventID: `$harness-history-${seed}-${i + 1}`,
    }
    const r = rnd()
    if (r < 0.06 && messages.length) m.linkedMessageID = pick(messages).id
    else if (r < 0.10 && messages.length) {
      const target = pick(messages)
      const who = rnd() < 0.5 ? self : partner
      target.reactions = [...(target.reactions ?? []).filter(x => x.participantID !== who),
        { id: who, participantID: who, emoji: true, reactionKey: pick(REACTIONS) }]
    } else if (r < 0.12) m.editedTimestamp = new Date(Math.min(ts + 60_000, end)).toISOString()
    messages.push(m)
  }
  const readTo = messages[messages.length - 1 - unread]
  const name = n => ({ id: n === self ? self : partner, fullName: n === self ? (account.user?.fullName ?? 'Me') : 'History Partner', isSelf: n === self, isAdmin: false, isPending: false, isNetworkBot: false, cannotMessage: false })
  return {
    id,
    accountID: account.accountID,
    network: account.network,
    title: HISTORY_CHAT_TITLE,
    description: '',
    imgURL: null,
    type: 'single',
    isReadOnly: false,
    participants: [name(partner), name(self)],
    lastReadMessageSortKey: readTo ? readTo.sortKey : '0',
    draft: null,
    reminder: null,
    snooze: null,
    isArchived: false,
    isMarkedUnread: false,
    isMuted: false,
    isPinned: false,
    isLowPriority: false,
    messageExpirySeconds: null,
    _isMessageRequest: false,
    _fullyPaginated: true,
    messages,
  }
}
