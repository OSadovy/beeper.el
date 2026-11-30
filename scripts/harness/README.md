# Offline harness

Runs the real Beeper Server, the one installed on this machine and
patched with `server-patch/`, on made-up data with no network, and runs
a command against it. Use it to check beeper.el, or the patch module,
against the real server code rather than the fake in
`test/beeper-fake.el`.

The server has a mode for this, `BEEPER_AGENT_HARNESS=true`: it skips
the Go SDK, takes its signed-in state from its index database, and
replays `agent-sync.json` from its data directory as if the SDK had sent
it. The harness writes both from the fake server's world
(`test/fixtures/world.json`), so the server builds its chats, messages,
participants and unread counts from Matrix events, by its own rules.
`server-patch/harness.mjs` supplies what that mode lacks for an API
client: it switches the accounts on, and adds
`POST /beeper-el/harness/sync` to feed one more sync payload while
running.

## Safety

- Server and command run in their own user, network, mount and PID
  namespaces (`unshare`). The only network is their own loopback: no
  Beeper service is reached, and a server of yours on 127.0.0.1 is not
  visible from inside, nor the harness server from outside.
- Inside, `~/.beeper` (your profiles, targets and patch module) and the
  unpacked server under `~/.cache/BeeperServer` are mounted read-only.
  The harness's own copy of `beeper-el.mjs` and `harness.mjs` is
  mounted over the directory the patched server imports its module
  from; outside the namespace your `~/.beeper/patches` is untouched.
  The run checks both before starting the server, and refuses to go on
  if either does not hold.
- The server gets a scratch `HOME` and data directory under
  `${TMPDIR:-/tmp}`, removed afterwards. Its token, `harness-token`, is
  made up.
- When the command ends, every process in the namespace ends with it.
- `run --bare` makes the same namespaces, with `~/.beeper` read-only,
  and starts no server. A harness that its command starts with `run`
  shares its network namespace instead of making one, so that the
  command can reach it: still nothing but that loopback, which
  `inside.sh` checks again. A run shares a network namespace only when
  it is the one `--bare` made, known by its ID
  (`BEEPER_HARNESS_BARE`).

## Requirements

- Linux with unprivileged user namespaces, `unshare` and `ip`
  (util-linux, iproute2).
- Node 22.13 or newer (`node:sqlite`).
- Beeper Server 4.3.352, started once so that it is unpacked, with
  `server-patch/apply.sh` applied. The run refuses an unpatched or
  unknown version. The patch's module need not be current: the harness
  serves the checkout's.

## Usage

```sh
scripts/harness/run [--world FILE] [--history N] [--seed N] [--keep] -- CMD [ARG…]
scripts/harness/run --bare -- CMD [ARG…]
scripts/harness/run --check
make harness-smoke
make harness-test
```

`run` starts the server, waits until `/v1/accounts` lists every account
of the world and every chat answers, then runs CMD in the namespace with:

- `BEEPER_HARNESS_URL`, e.g. `http://127.0.0.1:41234` (a free port;
  runs in parallel each have their own);
- `BEEPER_HARNESS_TOKEN`, the bearer token;
- `BEEPER_HARNESS_DATA`, the server's data directory (logs in `logs/`,
  what was not converted in `conversion.txt`).

The exit status is CMD's. `--world` loads another world file,
`--history N` adds a chat "Long history" of N messages for paging
(the same `--seed` gives the same chat), `--keep` keeps the scratch
directory. The first run for a server version also makes a template
data directory under `~/.cache/beeper-el-harness/`.

Point beeper.el at it with a profile that starts no server:

```elisp
(setq beeper-profiles
      `(("harness" :url ,(getenv "BEEPER_HARNESS_URL")
         :token ,(getenv "BEEPER_HARNESS_TOKEN") :server-command nil))
      beeper-profile "harness")
```

`node scripts/harness/inject.mjs [CHAT_ID]` makes a message arrive and
checks that the API serves it. To inject anything else, post one
`BeeperSyncPayload` to `/beeper-el/harness/sync`, as `inject.mjs` does,
or from Emacs with `test/beeper-harness.el` (below).

`--check` says whether a harness can run here (the tools, user
namespaces, and the installed server, patched and of a known version),
and why not when it cannot. `--bare` runs CMD in the namespaces with no
server, for a CMD that starts harnesses of its own (see Safety).

`make harness-smoke` runs `scripts/smoke-live.el` against a harness
loaded with `world.json` (it must connect, see the patch and render the
root buffer and three chats with no writes), then `inject.mjs`. It is
not part of `make all` or `make check`.

The unit tests run without a server:

```sh
node --test server-patch/test/*.test.mjs scripts/harness/test/*.test.mjs
```

## Tests on the harness

```sh
make harness-test
```

runs `test/beeper-harness-test.el` in an Emacs that `run --bare`
starts. Each test starts a harness of its own on the fake's world, in
about two seconds, so what one injects is gone in the next, and the
whole file takes some twenty. Elsewhere, and where `--check` fails, the
tests skip. It is not part of `make all` or `make check`.

`test/beeper-harness.el` has what they use:

- `beeper-test-with-harness`, as `beeper-test-with-fake`: starts a
  harness (`:world`, `:history`), connects beeper.el to it, runs the
  body, stops it. `beeper-harness-start` and `beeper-harness-stop` do
  the starting and stopping alone.
- Injectors, each one sync payload of events shaped as `world.mjs`
  makes the world's, after every other event of the room:
  `beeper-harness-receive` (text, HTML, a reply, a notice, a time
  stamp of its own), `beeper-harness-receive-attachment` (image, GIF,
  video, audio, voice note, file or sticker; its file is nowhere),
  `beeper-harness-edit`, `beeper-harness-delete`, `beeper-harness-react`,
  `beeper-harness-typing`, `beeper-harness-read-by` (someone's read
  receipt, or yours: read on another device), `beeper-harness-remove-self`
  and `beeper-harness-add-self`, and `beeper-harness-message-request`
  (a new chat on a bridged account). Messages are known by their event
  IDs: an injector returns its event's, and `beeper-harness-event-id`
  gives a `beeper-msg`'s. `beeper-harness-event`, `beeper-harness-room`
  and `beeper-harness-sync` build and send anything else.
- `beeper-harness-get` and friends read what the server serves, past
  beeper.el's API layer.

Writes from beeper.el still fail there (see Limits).

## What of the world converts

Converted into Matrix events: the accounts (as bridge accounts, with
their status), and for each chat its bridge info (network, account,
message request), name, topic, avatar, power levels (admins, read-only),
room features (capabilities, block and spam features), disappearing
timer (`messageExpirySeconds`, as the bridge's
`com.beeper.disappearing_timer` state), members with display names,
avatars, phone numbers, emails and network bots, members who left
(where the world's membership message is, as their `m.room.member`
leave, from which the server makes its own message), messages (text
and HTML, notices, images, GIFs, stickers, video, audio, voice notes,
files, captions, link previews, mentions, replies, edits, deletions for
everyone, hidden deletions, polls with votes, send status), voice note
transcriptions (`com.beeper.transcription` events in your
transcriptions room, in a second sync once the messages are in),
reactions (custom emoji too), your read position and others' read
receipts, pinned, low priority, muted, archived and marked unread,
reminders and snoozes (none in `world.json`, so untried). Labels
become label spaces of yours, named, whose `m.space.child` state lists
their chats, with the labels feature flag on; a label's ID is its room
ID, as the server serves it. Merged chats become union rooms of their
members; their default member and drafts are set through the API once
the server is up. Times move by the same amount as the fake moves them,
so that ages stay the same; message sort keys stay the world's.

Not converted, and listed in `conversion.txt` for each run:

- attachments beyond a message's first;
- a bridged chat's participants' user names (a bridge gives them under
  its network's own scheme; on a chat of the Beeper account the server
  makes them of the Matrix IDs);
- messages the world serves without a type, other than a membership
  change of a member who left;
- the world's `bridges`, `contacts` and `app` setup flow: the SDK
  serves them, and harness mode never starts it (only the user ID,
  device ID and homeserver are used);
- `localChatID` and message IDs: the server numbers its own rows.

## The fake against the real server

```sh
make harness-diff
scripts/harness/diff.sh [EMACS] [-- --all --json DIR]
```

starts the harness and, inside its namespaces, the fake server
(patched) on the same world, fetches the same views from both
(accounts, labels, the chat list whole and in pages, chat searches by
inbox, unread, type and label, every chat, and every chat's history,
paged back to its start) and prints how they differ, by view and path,
after taking away what must differ: server-assigned IDs (messages are
known by their event IDs), the time each side moved the world to,
cursors made of those, the order of chats of equal activity, and the
events the harness makes up about messages. What is left must be in
`accepted-differences.txt`, each with its reason, or the run fails.
`--all` also prints the accepted ones, `--json DIR` writes both sides'
views as compared. It is not part of `make all` or `make check`.

## Limits

- Anything the server would send to Matrix fails with a 500
  `TOOL_EXECUTION_ERROR`: sending, marking read or unread, archiving,
  pinning and the other chat changes, sharing drafts. Account changes
  stay local to this server. What the patch module stores locally
  (drafts, a merged chat's default member) works.
- History ends where the world's does: paging back stops at a chat's
  first message.
- Events about a message (reactions, edits, votes, send status) sort
  below a chat's first message, so that they neither become its newest
  event nor, when they are yours, mark it read up to them (the server
  reads a chat up to your own newest event). The server lists the
  reactions it would preview as hidden `REACTION` items, so these show
  at the start of the history. It applies an edit only from order 0
  up, so in a chat whose sort keys go below 0 an edit comes after the
  newest message instead, and your own edits there are left out.
- The server stamps the read that your own message makes (its implicit
  read receipt) with the time it processes the sync, so the `seen` it
  gives your messages up to there is the run's start.
- 4.3.352 itself, worth knowing when reading what it serves:
  `messageExpirySeconds` is always null (it is read from a thread
  field nothing sets); a new attachment has no `duration` (it is kept
  in `extra.duration`, which the API does not read), unless the patch
  module serves it from there, as it does here; a chat list
  preview's `isUnread` is false when present (the preview is built
  from the last message's short record).
