# beeper-el server patch

An unofficial, opt-in extension for Beeper Server 4.3.352, used by
beeper.el when present. Beeper does not support it. Only these scripts
are distributed; they modify your own unpacked copy of the server.

## What it does

`apply.sh` makes two small edits to the server's unpacked JavaScript,
each marked with `/*beeper-el-patch:v1*/`:

- in the HTTP server chunk, one injected line that loads
  `~/.beeper/patches/beeper-el.mjs` and hands it requests;
- in the main chunk, `beeper-el` is added to the list of first path
  segments the server routes to its API.

The module then adds, under `/beeper-el/`, using the server's own
tokens and scopes:

- `GET info` (no token): `{"name":"beeper-el","serverVersion":…}`;
- `POST drafts/sync` with `{"enabled": true|false}`: whether drafts
  are shared with your other devices (see below); answers
  `{"enabled": …}`;
- `POST chats/:chatID/accept` and `…/decline` for message requests;
- `DELETE chats/:chatID?forEveryone=true|false` (default `false`):
  deletes the chat as Beeper Desktop's "Delete Chat" does, on its
  network, for everyone only when asked; a chat on the Beeper account
  itself, with no network, is left and forgotten instead (only forgotten
  when already left), and cannot be deleted for everyone. Answers `{"success": true, "left": true|false}`; the
  server announces the removal with `chat.deleted` once the room is
  gone. A merged chat is refused with `NOT_SUPPORTED` (400): unmerge
  it first;
- `POST chats/:chatID/block` with `{"participantID"?, "reportSpam"?}`,
  for single chats only;
- `POST chats/:chatID/typing` with `{"typing": true|false}`;
- `POST chats/:chatID/messages/:messageID/poll-vote` with
  `{"answerIDs": […]}`;
- for a merged chat only (any other chat gets `NOT_A_MERGED_CHAT`),
  what the standard API cannot change, written the way Beeper Desktop
  writes it:
  - `POST chats/:chatID/merge/members` with `{"chatIDs": […]}`: the
    members become exactly these (single chats, in no other merged
    chat); answers `{"success": true, "added": […], "removed": […]}`;
  - `POST chats/:chatID/merge/default` with `{"chatID": …}`: the member
    a message goes to when there is no recent activity to follow;
  - `POST chats/:chatID/merge/name` with `{"name": …}`: the merged
    chat's name (`PATCH /v1/chats/:chatID` with a title does not reach
    it); answers `{"success": true, "chat": {…}}`, the chat once the
    new name is saved (or as it is after 3 seconds).

  The new name also comes as a `chat.upserted` event for the merged
  chat; the new members come only that way, with one for each member
  added or removed (see the WebSocket events below). The default member takes
  effect at once, with no event, so a client fetches the chat again. These routes refuse with
  the standard error body: `NOT_A_MERGED_CHAT` (400) for any other
  chat; `INVALID_INPUT` (400) for an empty `chatIDs`, a member that is
  a group, a merged chat, the merged chat itself or in another merged
  chat, a default that is not a member, or an empty name; `NOT_FOUND`
  (404) for an unknown chat; `NOT_SUPPORTED` (400) when the server
  lacks the means to write them (`sendStateEventToMatrixDirectly`,
  `setThreadProp`).

A route whose call into the server fails answers 500, as the server's
own routes do, whatever status the homeserver gave.

It also enriches what the standard API returns:

- every message gets its real `type` (for example `POLL`), its Matrix
  `eventID`, a `poll` object for polls, and the names of senders who
  have left the chat;
- every audio and video attachment gets its `duration`, in seconds:
  4.3.352 keeps a new attachment's duration in `extra.duration` (the
  Matrix event's, in milliseconds), which it does not serve, and serves
  only the `duration` that messages stored by older servers have;
- every chat gets `isMessageRequest`; `selfHasExited`, true when you
  left the chat or were removed or banned from it (the stock API only
  drops you from its participants); `canBlockUser` and `canReportSpam`,
  whether the bridge can block the other person and report them as spam
  while blocking (the room's `block_user` and `report_spam` features, as
  Desktop reads them); and `networkIconURL`, the `mxc://` icon its bridge
  gives the network, when there is one;
- WebSocket clients subscribed to a chat receive `chat.typing` events;
- a merged chat whose members change, here or on another device, is
  announced with `chat.upserted` for it and for each member added or
  removed. The server itself announces none of these: it emits them
  only as internal app events (`union_child_updated`,
  `union_state_updated`), which its WebSocket does not forward.
- WebSocket clients subscribed to app state receive `accounts.updated`
  (type, `seq` and `ts` only) when an account is added or removed, or
  its state changes (connected, disconnected, needs a reconnect, its
  status text…), and fetch `/v1/accounts` again. The server emits
  this only as the internal app event `bridge_states_updated`, which
  its WebSocket does not forward.

It also changes when the server's own answers and events come, so
that a client reading the chat sees it as saved:

- `chat.upserted` comes after the chat is saved.  The server sends it
  while it handles a change from the homeserver, before it writes the
  chat, and drops a repeat for one chat within 250 ms, so a client
  fetching the chat on the event could get the old state and see no
  later event.  The module holds the event until the server has saved
  the chat, then sends one, which is never dropped as a repeat.
  `message.upserted` already comes after its message is saved.
- `POST /v1/chats/:chatID/read` and `…/unread` answer with the chat
  once the change is saved (marked unread or not, read position moved),
  or as it is after 3 seconds; the server answers before the change
  comes back from the homeserver.
- `GET /v1/chats` waits, right after the server starts, until its
  accounts are loaded, for at most 20 seconds. Until then the server
  answers an empty list, so a client reloading its list on
  reconnecting after a restart would take every chat as gone.

It also keeps drafts, and shares them with your other devices:

- `PATCH /v1/chats/:chatID` with a `draft` answers with that draft, but
  the server leaves storing it to Beeper Desktop's window, so without
  one every later read has `draft: null`. The module stores it where
  Desktop does.
- As Beeper's own apps do, a draft is shared through your Beeper
  account (the room account data `com.beeper.draft`, encrypted with
  your recovery key), a couple of seconds after it is written; only
  text, and not on chats of the Beeper account itself. One left on
  another device replaces the draft here, unless the draft here has
  changes not yet shared; then it waits until that draft is cleared, as
  in Desktop. A draft that arrives is announced with `chat.upserted`.
- `POST drafts/sync` with `{"enabled": true|false}` switches the
  sharing on or off; the server keeps the choice, and it is on until
  told otherwise. beeper.el sends it on connecting
  (`beeper-sync-drafts`). Off, drafts stay on this server, and those
  arriving wait until it is switched on again.

`beeper-el.mjs` says, at each of these, which server code they work
around and how to tell whether a newer server still needs them.

Opt-in, for testing: Beeper's own test network, `local-dummy`, is built
into the server but offered only to accounts that have the feature flag
`bridge:local-dummy`. With a file named `enable-local-dummy` next to the
module (`touch ~/.beeper/patches/enable-local-dummy`), the module reports
that flag as on, so the server offers "Dummy Bridge" and accepts a
sign-in to it. Signing in adds an account to your Beeper account. It
counts toward your plan's total of accounts and may show on your other
devices; its chats stay on this machine. Remove the account, delete the
file and restart to undo it. `revert.sh` leaves the file in place.

On any internal error the module logs a `[beeper-el]` line to the
server's log and falls back to the server's normal behaviour.

## Apply and revert

```sh
./apply.sh            # newest ~/.cache/BeeperServer/<version>/
./revert.sh
```

Both take an optional server directory, are safe to run twice, and
need a server restart to take effect. `apply.sh` refuses unknown server
versions, missing anchors and bundles lacking the internals the module
wraps. Before changing a file it saves the
original under `~/.beeper/patches/backup/<server directory name>/`;
`revert.sh` restores it byte for byte and removes the module. Running
`apply.sh` from a newer checkout over a patched server replaces the
module and leaves the edits alone.

A server update unpacks into a new, unpatched directory, so re-run
`apply.sh` after updating, once this patch supports the new version.
If the backup is ever lost, stop the server and delete its directory
under `~/.cache/BeeperServer/`: the server unpacks a pristine copy on
its next start.

`BEEPER_EL_PATCH_DIR` overrides `~/.beeper/patches`.

## Testing

`./test-offline.sh` applies, re-applies and reverts on a copy in
`/tmp`, runs the unit tests in `test/`, and starts the patched copy on
port 23399 with an empty data directory to check that the extension
loads. It never touches the installed server or its data.

`harness.mjs` is for the offline harness in `scripts/harness/` only:
`beeper-el.mjs` loads it from beside itself when the server runs with
`BEEPER_AGENT_HARNESS=true`, and `apply.sh` never installs it. It
switches on the accounts of a server started in that mode and adds
`POST /beeper-el/harness/sync`.
