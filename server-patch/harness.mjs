// Additions to beeper-el.mjs for the offline harness (scripts/harness).
//
// beeper-el.mjs imports this file only when the server runs with
// BEEPER_AGENT_HARNESS=true, the server's own "agent harness" mode: it
// skips the Go SDK, takes its signed-in state from the index database and
// replays agent-sync.json from the data directory through
// processCallback('OnSync', …) (BeeperClient.ts initSDK).  apply.sh never
// installs this file, so a real server has nothing to load.
//
// Two things that mode lacks for a client of the HTTP API:
//
// - Accounts.  The server edition turns its bridge accounts into API
//   accounts in BridgeStateManager.initializeServerPlatformAPIs, which runs
//   from loadBridgeAccounts once the SDK has started.  Harness mode never
//   gets there (it was built for Desktop, whose window starts the accounts
//   itself), so /v1/accounts and /v1/chats stay empty.  switchOnAccounts
//   does it once the state and the cached accounts are in.
// - Anything after the start.  POST /beeper-el/harness/sync takes one more
//   sync payload, a BeeperSyncPayload as the SDK would send it, and feeds it
//   in the same way, so a test can make a message arrive.
//
// Like beeper-el.mjs, nothing here may throw into the server.

export const HARNESS_ENV = 'BEEPER_AGENT_HARNESS'

export const isHarnessEnv = (env = process.env) => env?.[HARNESS_ENV] === 'true'

// How often, and how many times, to look for the state before giving up.
export const SWITCH_ON_INTERVAL_MS = 500
export const SWITCH_ON_TRIES = 240

const isRecord = v => v !== null && typeof v === 'object' && !Array.isArray(v)

// Ready once initSDK has set the state and seeded the bridge accounts from
// the database; it marks the SDK started right after that.
export const harnessStateReady = bc =>
  typeof bc?.state?.user_id === 'string' && bc.state.user_id !== ''
  && (typeof bc.isSDKStarted !== 'function' || bc.isSDKStarted() === true)

// Make API accounts of the configured bridge accounts, announce them as
// loadBridgeAccounts does (bridge_states_updated, which beeper-el.mjs waits
// for before answering the chat list), then hand each the chat events the
// server parked while it had no such account.  Answers the account IDs.
export const switchOnAccounts = async bc => {
  await bc.bridgeStateManager.initializeServerPlatformAPIs()
  await bc.bridgeStateManager.publishBridgeStatesUpdated?.()
  const ids = [...(bc.pas?.platformAPIStore?.getInstances?.() ?? [])]
  for (const id of ids) await bc.retryEventsForAccount?.(id)
  return ids
}

// Poll for the state, then switch the accounts on once.  Answers
// {done, stop}: `done` settles with the account IDs, or null when it gave up
// or failed (both logged).
export const startAccountSwitchOn = (server, log, {
  intervalMs = SWITCH_ON_INTERVAL_MS,
  tries = SWITCH_ON_TRIES,
  timers = { setInterval, clearInterval },
} = {}) => {
  let timer = null
  let settle
  const done = new Promise(resolve => { settle = resolve })
  let left = tries
  let busy = false
  const stop = () => {
    if (timer !== null) timers.clearInterval(timer)
    timer = null
  }
  const tick = async () => {
    if (busy) return
    const bc = server?.beeperConnect?.beeperClient
    if (!harnessStateReady(bc)) {
      if (--left > 0) return
      stop()
      log.error('harness: no signed-in state appeared; accounts not switched on')
      settle(null)
      return
    }
    busy = true
    stop()
    try {
      const ids = await switchOnAccounts(bc)
      log.log('harness: accounts switched on:', ids.join(' ') || '(none)')
      settle(ids)
    } catch (error) {
      log.error('harness: switching the accounts on failed:', error)
      settle(null)
    }
  }
  timer = timers.setInterval(() => { void tick() }, intervalMs)
  return { done, stop }
}

// The routes beeper-el.mjs serves under /beeper-el in harness mode, in the
// shape of its own: `path` is below the prefix.
export const harnessRoutes = (server, errors) => [{
  method: 'POST',
  path: '/harness/sync',
  scopes: ['write'],
  run: async (req, res) => {
    const payload = req.body
    if (!isRecord(payload) || !isRecord(payload.data)) {
      throw errors.make('Body must be one sync payload: {"data": {"rooms": […], …}}', 'INVALID_INPUT', 400)
    }
    await server.beeperConnect.beeperClient.processCallback('OnSync', JSON.stringify(payload))
    res.json({ success: true })
  },
}]

// Called from beeper-el.mjs's install.  Answers the extra routes, as a
// function of the dispatcher's error helpers.
export const installHarness = (server, log, options = {}) => {
  const switchOn = startAccountSwitchOn(server, log, options)
  log.log('harness: mode on')
  return { routes: errors => harnessRoutes(server, errors), switchOn }
}
