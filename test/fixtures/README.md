# Test fixtures

Every name, ID, phone number, URL and message in these files is invented;
the structure (field names and order, nesting, which fields are absent and
which are null, value types, timestamp, sort key and cursor formats) is
modelled on real Beeper Server 4.3.334 responses read with GET requests,
and on the server's source, brought up to 4.3.352 from its source. `api/` holds one HTTP response body per file,
`ws/` one WebSocket message per file. Files named `*-patched.json` and
`ws/chat-typing*.json` show what the beeper.el server patch adds.
`scripts/leak-check.py test/fixtures` checks that no real data has crept in.

## Behaviour the fake server and the client can rely on

Chat list, `GET /v1/chats`:

- `limit` defaults to 25, maximum 200; a larger value is a 400
  `VALIDATION_ERROR`.
- Items are ordered by last activity, newest first, ties by
  `localChatID` (the database row ID) descending. Pinned chats are *not*
  moved to the top; archived, low-priority and muted chats are included.
- Cursors are `"<lastActivity in ms>:<localChatID>"`; a chat with no
  activity gives `"0:<localChatID>"`, and has no `lastActivity` and no
  `preview`. `newestCursor` is the first item's cursor, `oldestCursor` the
  last item's. A bare millisecond timestamp is also accepted as a cursor.
- `direction=before` (the default) returns the `limit` chats just older
  than the cursor. `direction=after` returns the newest `limit` chats newer
  than the cursor, not the ones adjacent to it.
- `hasMore` is true when the page came back full, so a final page of
  exactly `limit` chats says `true` and the next request returns
  `{"items":[],"hasMore":false}` with both cursors echoing the cursor sent.
  An unparsable cursor gives the same empty page.
- List items carry at most 20 participants (`participants.hasMore`,
  `total`); `GET /v1/chats/{id}` carries up to 100 and no `preview`.

Chat records:

- `network` is the account's network name: `WhatsApp`, `Signal`,
  `Discord`, `Viber`, and `Beeper` for Matrix rooms.
- Participants carry `phoneNumber`, `email` and `username` when known.
- `description` is `""` for most chats, sometimes `null`. `imgURL` is
  `null`, an `mxc://` URL or an absolute file path (not a `file://` URL);
  participants' `imgURL` is an `mxc://` or a `file://` URL.
- `capabilities` is absent (Matrix rooms), `{}`, or full. `allowedReactions`
  never appeared live; it is modelled on the spec. `unreadMentionsCount`
  and `lastReadMessageSortKey` are occasionally absent. `labels` is absent
  when the user's plan has labels off (then `GET /v1/labels` is `[]`).
- `preview` never has `type` or `attachments`; its `text` is absent for
  an attachment-only message; `isUnread` appears only on others' messages.
- The patched server adds `isMessageRequest` after `capabilities`, before
  `preview`.

Messages, `GET /v1/chats/{id}/messages`:

- 20 messages per page, no size parameter. `items` are ordered by
  `sortKey` descending as integers; timestamps are not always in that
  order (Discord), so order by timestamp then sort key for display.
- `newestCursor` is the first item's `sortKey`, `oldestCursor` the last
  item's; both are `null` on an empty page.
- `cursor=<sortKey>&direction=before` returns the 20 messages just older
  than it; `hasMore` there means older history exists (the server may
  first wait up to 10 s for a backfill). `direction=after` returns the
  20 messages just newer than the cursor; `hasMore` there means only
  that 20 came, so after exactly 20 the next page is empty and final.
- Sort keys are per-chat integers as strings and may be negative (older
  backfilled Discord history). Message IDs are short numeric strings.

Message records:

- `text` is HTML; plain bodies are escaped (`& < > "`, not `'`) and keep
  literal newlines.
- `type` is absent for polls, membership changes and other hidden types;
  such messages also lack `isDeleted` and `mentions`. Patched: `type` is
  set (`"POLL"`) and `poll` is appended last.
- `isUnread` is present only on others' messages. `mentions` is `[]`, a
  list, or `null` (deleted and legacy messages). `seen` was only seen live
  as a map of participant ID to ISO time; the source also allows `true`
  and a single ISO time, and `true` as a map value. `sendStatus` never
  appeared live; it is modelled on the source.
- A sender who is not a participant has the raw ID as `senderName`.
- Attachments: Viber images have `mimeType: ""`; Viber media is
  `localmxc://local-viber/…`, other media `mxc://…`, a few are `file://`
  paths. Encrypted media has `srcURL` = `id` plus
  `?encryptedFileInfoJSON=…`. Attachment `type` is `img`, `video`,
  `audio` or `unknown` (files). `duration` is in seconds.
- Reaction `id` is `participantID + reactionKey`, or just the
  participant ID on networks with one reaction per person; a custom emoji
  reaction has `emoji: false`, a shortcode key and `imgURL`, and its `id`
  is `participantID + imgURL`.
- Link preview `img` is a `file://` path or an `mxc://` URL.

Merged chats (from the server source, not seen live):

- A merged chat ("union") is a chat on the Beeper account (`matrix`,
  `Beeper`, type `single`) with `merge`: `chatIDs` (its
  members, in order) and `defaultChatID` (only when it names a member).
  Each member carries `mergedIntoChatID`. Both come after
  `capabilities`, before the patched `isMessageRequest`.
- `GET /v1/chats` never lists a member; it lists a merged chat with a
  member on this device (and, with `accountIDs`, on one of those
  accounts), sorted by its newest member's activity. A merged chat's
  `lastActivity` and `preview` are its newest member's (the preview's
  `chatID` and `accountID` are the member's), `unreadCount` and
  `unreadMentionsCount` are its members' summed, `participants` add the
  members' other people, and `isArchived` is true only when every member
  is archived. It has no `lastReadMessageSortKey`.
- A change of a merged chat's members (its `m.space.child` state)
  changes no chat row, so the stock server sends no WebSocket event for
  it: `RoomSyncContext.finalize` emits only the app events
  `union_child_updated` / `union_state_updated`, and
  `WSEventsServer.handleAppEvents` forwards only `chat_sync_received`.
  The patch forwards them as `chat.upserted` for the merged chat and
  each member added or removed; the patched fake's `merge/members`
  does the same.
- Chat search lists a member's match as its merged chat, once.
  `chatIDs=<merged>` in message search stands for its members.
- `GET /v1/chats/{merged}/messages` merges the members' pages by time
  (then chat ID, then sort key), newest first, each message with its
  member's `chatID`. `oldestCursor` and `newestCursor` are one opaque
  string, base64 of `{"oldest":{member:sortKey},"newest":{…}}`; a sort
  key as cursor decodes to nothing and gives the newest page.
  `direction=after` with that cursor returns everything newer (up to
  500 per member).
- Sending to a merged chat goes to the member with the latest message,
  unless it is your own and 30 minutes old or more (then the default
  member, else the first); a reply goes to the member holding the
  replied message, and the response's `chatID` names the member. Get,
  edit, react and delete on the merged ID go to the member holding the
  message, or 404 `Message not found in any member of the merged chat`.
- Read, unread and archive on the merged ID reach no member; WebSocket
  events about members' messages carry the member's ID only.
- `PATCH /v1/chats/{merged}` with `title`, `description` or `imgURL`
  answers success but changes nothing: the server sends them through
  the local-bridge path, which drops a merged room's state. Mute, pin
  and low priority on the merged ID apply.

Search:

- `GET /v1/messages/search`: `limit` at most 20 (more is a 400). Items
  are ordered by `sortKey` descending across all chats, not by time, and
  may lack `type`, `isDeleted` and `mentions`. `chats` maps chat ID to
  the chat record. Cursors are `"<ms>:<row ID>"`.
- `GET /v1/chats/search`: default limit 50, no `preview`. Cursors are
  base64 of `{"score":…,"ts":…,"id":"<chatID>"}` (or `{"ts","id"}` when
  searching participants).
- `GET /v1/search`: `results.chats` and `results.in_groups` (up to 30
  chats each, no preview) and `results.messages` (a message search
  result, up to 20).
- Contact search (`GET /v1/accounts/{accountID}/contacts?query=`)
  returns `{"items":[…]}` of users without the `isSelf`-style flags.
  IDs are network-native (bare Discord snowflakes, short base64 Viber
  IDs) or Matrix-style user IDs, depending on the contact.

Writes and assets (shapes from the source; not called live except the
asset download):

- `POST /v1/assets/download` answers 200 with `{"srcURL":"file:///…"}` or
  `{"error":"…"}`; a URL that is not `mxc://` or `localmxc://` is a 400.
- Send returns `{chatID, pendingMessageID}`; edit returns the message
  plus `success` and `messageID`; react returns `success`, `chatID`,
  `messageID`, `reactionKey`, `transactionID`. Pending and transaction
  IDs are opaque strings.

Errors:

- Body `{"message", "code", "details"?}`. Codes seen: `unauthorized`
  (401, missing or invalid token), `NOT_FOUND` (404, unknown chat),
  `not_found` (404, unknown route), `VALIDATION_ERROR` (400, with
  `details.issues` from zod). The source also has `forbidden` (403),
  `INVALID_INPUT` (400), `TOOL_EXECUTION_ERROR` (500) and
  `UNKNOWN_ERROR`.
- The proxied Matrix routes (`POST /_matrix/client/v3/createRoom`,
  `…/rooms/{roomID}/leave`) answer errors as Matrix does,
  `{"errcode", "error"}` (`M_FORBIDDEN` for a room the user is not in).
  They answer at once; the room comes or goes after the echo delay,
  with `chat.upserted` or `chat.deleted` for it alone (inferred).

WebSocket, `/v1/ws` (bearer token on the upgrade request):

- On connect: `ready` (no `seq`). After `subscriptions.set` asking for
  app state, `app.state.updated` (`seq` 1) arrives before
  `subscriptions.updated`; neither `ready`, `subscriptions.updated` nor
  `error` carry `seq` or `ts`.
- Domain events have the keys `type`, `chatID`, `ids`, `entries` (only
  on `message.upserted`), `seq`, `ts`. `chat.upserted` and
  `chat.deleted` carry only `ids: [chatID]`, never entries;
  `message.deleted` carries message IDs only. Reaction, receipt and send
  status changes arrive as `message.upserted` of the affected message.
- `seq` counts per connection; delivery is at most once; identical events
  within 250 ms are dropped. No domain events arrived during a two-minute
  live session, so their shapes come from the source.
- Patched: `chat.typing` with `participantID`, `typing` and `durationMs`
  (60000 while typing, 0 when it stops).
