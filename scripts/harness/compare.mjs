// Compare what the fake server and the real one (in the harness) serve
// for the same world: fetch the same API views from both, take away what
// must differ, and list the rest as differences, minus the accepted ones.
//
// Used by diff.mjs (make harness-diff); the functions here are pure but
// for `fetchViews', so that the tests can run them on made-up answers.

// What must differ, and is taken away before comparing:
// - message `id' and `localChatID': the server numbers its own rows.  A
//   message is known by its Matrix event ID (served as `eventID' by a
//   patched server), and a message ID elsewhere (preview, replies) is
//   turned into that event ID when the side served the message.
// - times: each side moves the world's times to its own start, so every
//   ISO time is moved back by that side's offset, learned from the
//   messages it serves.  A time within five minutes of the comparison,
//   and not a message's, is one the side made as it ran ("<now>").
// - chat list cursors: "<time>:<localChatID>" becomes "<time>:<chat ID>".
// - chats of equal last activity: the server's order among them is its
//   row order, which depends on the order it processed the rooms in, so
//   such runs are sorted by chat ID on both sides.  The chat list's
//   pages are compared as one list, with each page's size and hasMore,
//   since a run of ties may straddle two pages.
// - a merged chat's message cursor, base64 of JSON, is decoded.
// - events the harness made up for what the world says about a message
//   (reactions, votes; event IDs "$harness-…"), which the server lists
//   as hidden items below a chat's first message, are left out of
//   message lists, and a cursor at one of them becomes the last item's.

export const ABSENT = Symbol('absent')
export const MEMBER = '(listed)'

const ISO = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$/
const GENERATED_SLACK_MS = 5 * 60_000

const isRecord = v => v !== null && typeof v === 'object' && !Array.isArray(v)

// The views both sides are asked for: [name, path], given the chats of
// the world and its labels.
export const viewPaths = ({ chatIDs, labelIDs }) => {
  const enc = encodeURIComponent
  const views = [
    ['accounts', '/v1/accounts'],
    ['labels', '/v1/labels'],
    ['chat list', '/v1/chats?limit=200'],
    ['chat search: archive', '/v1/chats/search?inbox=archive&limit=200'],
    ['chat search: low priority', '/v1/chats/search?inbox=low-priority&limit=200'],
    ['chat search: unread', '/v1/chats/search?unreadOnly=true&limit=200'],
    ['chat search: groups', '/v1/chats/search?type=group&limit=200'],
    ...labelIDs.map(id => [`chat search: label ${id}`, `/v1/chats/search?labelID=${enc(id)}&limit=200`]),
  ]
  for (const id of chatIDs) {
    views.push([`chat ${id}`, `/v1/chats/${enc(id)}?maxParticipantCount=100`])
    views.push([`messages ${id}`, `/v1/chats/${enc(id)}/messages`])
  }
  return views
}

// Fetch the views of one side; then the pages of its chat list at PAGE
// chats a page, and for each chat of CHATIDS its whole history, paged
// back from the newest page (`history <chat ID>', the items of every
// page in order).  Answers a Map of view name to {status, body}.
export const fetchViews = async ({ base, token }, paths, { page = 10, chatIDs = [], maxPages = 50 } = {}) => {
  const get = async path => {
    const res = await fetch(base + path, { headers: { Authorization: `Bearer ${token}` } })
    const text = await res.text()
    let body
    try { body = JSON.parse(text) } catch { body = text }
    return { status: res.status, body }
  }
  const views = new Map()
  for (const [name, path] of paths) views.set(name, await get(path))
  const pages = []
  let cursor = null
  for (let i = 0; i < 100; i++) {
    const r = await get(`/v1/chats?limit=${page}${cursor ? `&cursor=${encodeURIComponent(cursor)}&direction=before` : ''}`)
    pages.push(r)
    if (r.status !== 200 || !r.body?.hasMore || !r.body.oldestCursor) break
    cursor = r.body.oldestCursor
  }
  views.set('chat list pages', { status: 200, body: pages.map(p => p.body) })
  for (const id of chatIDs) {
    const items = []
    let status = 200
    let next = null
    for (let i = 0; i < maxPages; i++) {
      const r = await get(`/v1/chats/${encodeURIComponent(id)}/messages${next ? `?cursor=${encodeURIComponent(next)}&direction=before` : ''}`)
      status = r.status
      if (r.status !== 200) break
      items.push(...(r.body.items ?? []))
      if (!r.body.hasMore || !r.body.oldestCursor || r.body.oldestCursor === next) break
      next = r.body.oldestCursor
    }
    views.set(`history ${id}`, { status, body: items })
  }
  return views
}

// The world's message times by event ID.
export const worldTimes = world => {
  const out = new Map()
  for (const chat of world.chats ?? []) {
    for (const m of chat.messages ?? []) if (m._eventID && m.timestamp) out.set(m._eventID, Date.parse(m.timestamp))
  }
  return out
}

const walk = (v, f) => {
  f(v)
  if (Array.isArray(v)) v.forEach(x => walk(x, f))
  else if (isRecord(v)) Object.values(v).forEach(x => walk(x, f))
}

// How far a side moved the world's times: the commonest difference
// between a served message time and the world's.
export const timeOffset = (views, times) => {
  const counts = new Map()
  for (const { body } of views.values()) {
    walk(body, v => {
      if (!isRecord(v) || typeof v.eventID !== 'string' || typeof v.timestamp !== 'string') return
      const t = times.get(v.eventID)
      if (t === undefined) return
      const d = Date.parse(v.timestamp) - t
      counts.set(d, (counts.get(d) ?? 0) + 1)
    })
  }
  let best = 0
  let n = 0
  for (const [d, c] of counts) if (c > n) [best, n] = [d, c]
  return best
}

// Message ID to event ID, from every message a side served, by chat and
// message ID, and by message ID alone (a server numbers its messages
// across chats; a merged chat's preview is a member's message).
export const messageEventIDs = views => {
  const out = new Map()
  for (const { body } of views.values()) {
    walk(body, v => {
      if (isRecord(v) && typeof v.id === 'string' && typeof v.eventID === 'string' && typeof v.chatID === 'string') {
        out.set(`${v.chatID}\0${v.id}`, v.eventID)
        out.set(`\0${v.id}`, v.eventID)
      }
    })
  }
  return out
}

// Local chat ID to chat ID, from every chat a side served.
export const localChatIDs = views => {
  const out = new Map()
  for (const { body } of views.values()) {
    walk(body, v => {
      if (isRecord(v) && typeof v.localChatID === 'string' && typeof v.id === 'string') out.set(v.localChatID, v.id)
    })
  }
  return out
}

// Normalize one side's views in place of a copy; see the top of the file.
export const normalize = (views, { offset, times, eventIDs, chats }) => {
  const knownTimes = new Set(times.values())
  const time = iso => {
    const t = Date.parse(iso) - offset
    if (knownTimes.has(t)) return new Date(t).toISOString()
    // Times the world has no message at (chat activity, read receipts)
    // are still moved by the same offset; only a time near this side's
    // start is the server's own.
    const age = Math.abs(Date.parse(iso) - (Date.now()))
    return age < GENERATED_SLACK_MS ? '<now>' : new Date(t).toISOString()
  }
  const messageRef = (chatID, id) => eventIDs.get(`${chatID}\0${id}`) ?? eventIDs.get(`\0${id}`) ?? `<message ${id}>`
  const cursor = x => {
    if (/^\d+:\d+$/.test(x)) {
      const [t, local] = x.split(':')
      return `${t === '0' ? '0' : time(new Date(Number(t)).toISOString())}:${chats.get(local) ?? `<local ${local}>`}`
    }
    if (/^[A-Za-z0-9+/]{16,}={0,2}$/.test(x)) {
      try {
        const v = JSON.parse(Buffer.from(x, 'base64').toString('utf8'))
        if (isRecord(v)) {
          const ts = typeof v.ts === 'number' ? { ts: time(new Date(v.ts).toISOString()) } : {}
          return sortKeys({ ...v, ...ts })
        }
      } catch { /* not a merged cursor */ }
    }
    return x
  }
  const madeUp = x => isRecord(x) && typeof x.eventID === 'string' && x.eventID.startsWith('$harness-')
  const fix = (v, chatID) => {
    if (Array.isArray(v)) return v.map(x => fix(x, chatID))
    if (typeof v === 'string' && ISO.test(v)) return time(v)
    if (!isRecord(v)) return v
    const ownChat = typeof v.chatID === 'string' ? v.chatID : chatID
    const out = {}
    for (const [k, x] of Object.entries(v)) {
      if (k === 'localChatID') continue
      if (k === 'id' && typeof v.eventID === 'string') continue
      if ((k === 'linkedMessageID' || k === 'lastReadMessageID') && typeof x === 'string') {
        out[k] = messageRef(ownChat, x)
        continue
      }
      if (k === 'preview' && isRecord(x)) {
        const { id, ...rest } = x
        out[k] = { id: typeof id === 'string' ? messageRef(x.chatID ?? v.id, id) : id, ...fix(rest, ownChat) }
        continue
      }
      if ((k === 'oldestCursor' || k === 'newestCursor') && typeof x === 'string') {
        const items = Array.isArray(v.items) ? v.items : []
        const dropped = items.find(i => madeUp(i) && i.sortKey === x)
        const kept = items.filter(i => !madeUp(i))
        out[k] = dropped && kept.length ? kept.at(-1).sortKey : cursor(x)
        continue
      }
      if (k === 'items' && Array.isArray(x)) {
        out[k] = fix(x.filter(i => !madeUp(i)), ownChat)
        continue
      }
      out[k] = fix(x, ownChat)
    }
    return out
  }
  const out = new Map()
  for (const [name, r] of views) {
    let body = r.body
    if (Array.isArray(body) && name.startsWith('history ')) body = body.filter(i => !madeUp(i))
    if (Array.isArray(body) && name === 'chat list pages') {
      body = {
        pages: body.map(p => ({ size: p?.items?.length, hasMore: p?.hasMore })),
        items: body.flatMap(p => p?.items ?? []),
      }
    }
    out.set(name, { status: r.status, body: fix(body, undefined) })
  }
  return out
}

const sortKeys = v => (isRecord(v)
  ? Object.fromEntries(Object.keys(v).sort().map(k => [k, sortKeys(v[k])]))
  : v)

// Sort runs of chats of equal last activity by chat ID.
const sortTies = items => {
  const out = [...items]
  let i = 0
  while (i < out.length) {
    let j = i + 1
    while (j < out.length && out[j].lastActivity === out[i].lastActivity) j++
    const run = out.slice(i, j).sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
    out.splice(i, j - i, ...run)
    i = j
  }
  return out
}

// How the members of an array are told apart in paths: by event ID for
// messages, by ID for chats, participants, accounts and labels, else by
// position.
const memberKey = (x, i) => {
  if (!isRecord(x)) return String(i)
  if (typeof x.eventID === 'string') return x.eventID
  if (typeof x.accountID === 'string' && !('chatID' in x) && !('participants' in x)) return x.accountID
  if (typeof x.id === 'string') return x.id
  if (typeof x.participantID === 'string' && typeof x.reactionKey === 'string') return `${x.participantID} ${x.reactionKey}`
  return String(i)
}

// Flatten BODY into path -> JSON value.  An array of records with keys
// also yields `<path>#order', the list of keys in order.
export const flatten = (body, prefix = '', out = new Map()) => {
  if (Array.isArray(body)) {
    const keyed = body.length > 0 && body.every(isRecord)
    const items = keyed && body.every(x => typeof x.id === 'string' && 'participants' in x) ? sortTies(body) : body
    if (keyed) out.set(`${prefix}#order`, JSON.stringify(items.map(memberKey)))
    else if (body.length === 0) out.set(prefix, '[]')
    items.forEach((x, i) => {
      const path = `${prefix}[${keyed ? memberKey(x, i) : i}]`
      if (keyed) out.set(path, MEMBER)
      flatten(x, path, out)
    })
    if (!keyed && body.length) out.set(`${prefix}#length`, String(body.length))
    return out
  }
  if (isRecord(body)) {
    if (Object.keys(body).length === 0) out.set(prefix, '{}')
    for (const [k, v] of Object.entries(body)) flatten(v, `${prefix}.${k}`, out)
    return out
  }
  out.set(prefix, JSON.stringify(body))
  return out
}

// The differences between two normalized sides: [{key, fake, real}],
// values JSON or ABSENT.  A member of a list that one side lacks is one
// difference, its value MEMBER, rather than one for each of its fields.
export const differences = (fake, real) => {
  const out = []
  const names = [...new Set([...fake.keys(), ...real.keys()])]
  for (const name of names) {
    const f = flatten(fake.get(name) ?? { status: 'not fetched' })
    const r = flatten(real.get(name) ?? { status: 'not fetched' })
    const missing = []
    for (const path of [...new Set([...f.keys(), ...r.keys()])]) {
      if (missing.some(p => path.startsWith(p))) continue
      const a = f.has(path) ? f.get(path) : ABSENT
      const b = r.has(path) ? r.get(path) : ABSENT
      if (a === b) continue
      if (a === MEMBER || b === MEMBER) missing.push(path)
      out.push({ key: `${name} ${path}`, fake: a, real: b })
    }
  }
  return out
}

// Accepted differences: one per line, `PATTERN [fake=V] [real=V] -- REASON',
// `#' starting a comment line.  PATTERN matches a difference's key, `*'
// standing for any run of characters; V is a JSON value, `absent', or a
// pattern of the same kind.
export const parseAccepted = text => text.split('\n').flatMap((line, i) => {
  const t = line.trim()
  if (!t || t.startsWith('#')) return []
  const sep = t.indexOf(' -- ')
  if (sep < 0) throw new Error(`accepted differences, line ${i + 1}: no " -- reason"`)
  const reason = t.slice(sep + 4).trim()
  let head = t.slice(0, sep).trim()
  const want = {}
  for (let m; (m = head.match(/ (fake|real)=(\S+)$/));) {
    want[m[1]] = m[2]
    head = head.slice(0, m.index).trim()
  }
  return [{ line: i + 1, pattern: head, glob: globRegExp(head), fake: want.fake, real: want.real, reason, used: 0 }]
})

const globRegExp = p => new RegExp(`^${p.split('*').map(s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('.*')}$`)

const valueMatches = (want, value) => {
  if (want === undefined) return true
  if (want === 'absent') return value === ABSENT
  if (value === ABSENT) return false
  return globRegExp(want).test(value)
}

// Split DIFFS into accepted and not, counting each rule's uses.
export const applyAccepted = (diffs, rules) => {
  const accepted = []
  const open = []
  for (const d of diffs) {
    const rule = rules.find(r => r.glob.test(d.key) && valueMatches(r.fake, d.fake) && valueMatches(r.real, d.real))
    if (rule) {
      rule.used++
      accepted.push({ ...d, rule })
    } else {
      open.push(d)
    }
  }
  return { accepted, open }
}

export const showValue = v => (v === ABSENT ? '(absent)' : v.length > 200 ? `${v.slice(0, 200)}…` : v)
