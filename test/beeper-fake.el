;;; beeper-fake.el --- A fake Beeper Server for tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Oleksii Sadovyi

;; Author: Oleksii Sadovyi <3742880+OSadovy@users.noreply.github.com>
;; Keywords: comm
;; URL: https://github.com/OSadovy/beeper.el

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A stand-in for Beeper Server 4.3.352 that serves the Beeper Client
;; API over HTTP/1.1 and its WebSocket at /v1/ws on one port of
;; 127.0.0.1, from an in-memory world loaded from JSON.  Writes change
;; memory only.  It runs inside the test's Emacs (everything is driven
;; by `accept-process-output') or standalone:
;;
;;   Emacs -Q --batch -L . -L test -l scripts/init.el \
;;     -l test/beeper-fake.el -f beeper-fake-serve-batch PORT [patched] [WORLD]
;;
;; Behaviour was taken from the server's TypeScript (connect/*.ts,
;; EventSyncContext.ts, RoomMessageRepository.ts,
;; BridgedPlatformAPI.ts), from read-only requests to a live server,
;; and for patched mode from server-patch/beeper-el.mjs.  Points
;; worth knowing:
;;
;; Sending.  POST .../messages answers {chatID, pendingMessageID} at
;; once; the pending ID is a Matrix transaction ID ("mautrix-go_N_N").
;; No message record exists until the homeserver echoes the event
;; back; that echo is inserted as a new row with a new numeric `id'
;; and the transaction ID kept only internally (`extra.echoID'), so
;; the pending ID never appears in any record or event.  The client
;; sees, in order:
;;   1. message.upserted, ids [ID], entries [the message], with
;;      sendStatus {reason "Awaiting send confirmation", status
;;      PENDING, deliveredToUsers []} on bridged networks
;;      (EventSyncContext.ts handleMessageEvent) and no sendStatus on
;;      Matrix chats;
;;   2. chat.upserted for the chat (preview and activity);
;;   3. on bridged networks, when the bridge reports the outcome
;;      (handleMessageSendStatus), message.upserted whose `ids' hold
;;      the Matrix event ID ("$...") rather than the message ID, with
;;      the same message in `entries' and sendStatus SUCCESS, or
;;      FAIL_RETRIABLE/FAIL_PERMANENT with `reason' and `message'.
;; GET .../messages/{pendingMessageID} finds the echoed message by
;; its transaction ID in the newest page, and is a 404 before that.
;; Nothing is ever deleted when a send is confirmed or fails.  A send
;; the homeserver refuses outright fails the HTTP request with 500
;; TOOL_EXECUTION_ERROR; the fake does that for a failed send in a
;; chat without send status (Matrix), which is inferred.
;; The server sends text longer than the chat's maxTextLength as
;; several messages (splitOutgoingText); the fake sends it as one.
;;
;; Other events.  Reacting yields message.upserted with ids [event ID]
;; and the target message in `entries'.  Removing a reaction yields
;; message.deleted with ids [the target's event ID] and no entries:
;; the server maps the reaction's removal to "message.deleted" with
;; the parent event ID (ws-event-mapper.ts), so the message itself is
;; not deleted; GET .../messages/{eventID} returns it.  Edits and
;; deletions (for everyone) yield message.upserted of the message.
;; Chat changes yield chat.upserted, removed chats chat.deleted; both
;; carry ids [chatID] and no entries.  The server drops an event
;; identical to one sent in the last 250 ms (ignoring timestamp and ts
;; fields), so two chat.upserted events for one chat in quick
;; succession arrive once.
;;
;; Read and unread.  POST .../read and .../unread answer with the chat
;; as it was (callPAPIAndRefreshChat reads it before the homeserver's
;; echo).  The echo comes after the echo delay as a sync: chat.upserted
;; first, the change saved later (RoomSyncContext.upsert sends at once,
;; finalize writes afterwards), so a GET on that event still finds the
;; old chat; the fake saves the change just after the next GET of the
;; chat has been answered, or after `beeper-fake--save-delay'.  Marking
;; read is two syncs about 30 ms apart: the receipt (read position and
;; unread counts; then message.upserted, ids [event ID], for the message
;; read through), then m.marked_unread false, whose chat.upserted the
;; 250 ms rule drops.  The fake sends them from one timer: a test Emacs
;; stalled under load runs timers 30 ms apart over 250 ms apart.  The patched fake
;; behaves as beeper-el.mjs makes the server behave: each sync saves
;; first and then sends chat.upserted, never dropped as a repeat, and
;; read, unread and merge/name answer after the echo with the chat as
;; saved.  Other chat changes are still saved before their answer and
;; event here, though the server has the same gap for m.tag (pin, low
;; priority) and the other room account data.
;;
;; Read positions, as the server keeps them (checked against it in the
;; offline harness, scripts/harness).  Your own message reads its
;; chat up to it (the implicit read receipt): on load the newest of
;; yours after the world's position moves it, and so does each one
;; sent.  A chat you have no position in (the world's "0") serves no
;; lastReadMessageSortKey, no unreadMentionsCount unless a mention
;; counts, and no isUnread on its messages; marked unread it serves
;; "0".  `seen' holds another person only on the newest message they
;; read (where their receipt is), and you on every message your
;; position reached, at the time it first did.  A chat list preview is
;; built from the last message's short record: its text is the plain
;; body, escaped, and its isUnread false.  A chat's participants carry
;; their phone number, email and user name as normalizeUser leaves
;; them, on a chat of the Beeper account itself with the user name the
;; server makes of each member's Matrix ID; a chat without a title of
;; its own is named after them (generateChatTitle).  A chat's network
;; is its account's (getNetworkNameForAccount).
;;
;; Message pages hold 20 listed messages, newest first.  With
;; direction=after they are the 20 just newer than the cursor, and
;; hasMore says only that 20 came, so the page after the last 20 is
;; empty and final.
;;
;; Inferred where the source is silent (the native layer):
;; - Edit responses carry the message as it was before the edit; the
;;   new text arrives with the message.upserted.  The same holds for
;;   title, description and messageExpirySeconds in PATCH responses.
;; - The chat toggles of PATCH take effect before the response.
;; - Delete for me is a no-op on every bridged network: the server's
;;   deleteMessage returns early when forEveryone is false.
;; - Delete for everyone keeps the HTML text of a formatted message,
;;   drops a plain one, and sets mentions to null.
;; - A reaction outside allowedReactions is accepted, shown, then
;;   silently dropped by the bridge with no further event.
;; - Drafts written with PATCH are stored and read back as Beeper
;;   Desktop does.  A headless Beeper Server only forwards them to a
;;   renderer it does not have, so there they are not stored.
;; - Accept clears the request flag (chat.upserted), decline and
;;   delete remove the chat (chat.deleted), block marks the other party
;;   cannotMessage (chat.upserted), a poll vote replaces the user's
;;   votes (message.upserted).
;; - Paths outside the server's own prefixes (v1, oauth, _matrix...)
;;   get an empty 200, as the live server does, so on a stock server
;;   /beeper-el/info is an empty 200, not a 404.
;; - Marking a merged chat read with a member's message ID is accepted
;;   and marks nothing: the receipt lands in the merged chat's own room.
;; - Account state changes reach a client only when it asks again:
;;   the server pushes nothing about accounts.  The patched fake, as
;;   beeper-el.mjs, sends accounts.updated (type, seq, ts) to clients
;;   subscribed to app state, `beeper-fake--accounts-push-delay' after
;;   a status change (`beeper-fake-set-account-status'), a login
;;   completed here or elsewhere (`beeper-fake-add-account') or a
;;   removal.
;;
;; Merged chats (tools.ts: getUnionContext, enrichUnionThreads,
;; listMergedMessages, resolveUnionSendTarget,
;; resolveUnionMessageTarget).  A merged chat is a chat record with
;; `merge' {chatIDs, defaultChatID}; its members are the chats listed
;; there, and each serves `mergedIntoChatID', computed.  The chat list
;; never shows a member and shows a merged chat only when a member is
;; on this device (and on a selected account); chat search lists a
;; member's match as its merged chat.  A merged chat serves its
;; members' activity, preview, summed unread counts and non-self
;; participants, and is archived only when every member is.  Its
;; messages are the members' timelines merged by time, behind one
;; opaque base64 cursor (oldestCursor = newestCursor) holding each
;; member's position; a cursor that does not decode, a sort key for
;; one, gives the newest page.  Sending to it goes to the member the
;; send-target rule picks; get, edit, react and delete go to the
;; member holding the message, or 404.  Read, unread, archive and
;; patch act on the merged chat's own record and reach no member, and
;; member events go out under the member's ID only.  A title,
;; description or image patched on a merged chat is lost: the server
;; sends it as room state through the local-bridge path, which wraps a
;; union's state in an envelope nothing handles (BeeperClient.ts
;; sendStateEventToMatrixDirectly).  The patched fake's merge/members,
;; merge/default and merge/name routes change a merged chat as
;; beeper-el.mjs does; members and name take effect after the echo
;; delay, the default member at once with no event (a local thread
;; prop).  The name comes with a chat.upserted for the merged chat
;; (m.room.name updates its row).  Members change no row, so the
;; server announces nothing (RoomSyncContext.finalize emits only the
;; app events union_child_updated and union_state_updated, which
;; WSEventsServer does not forward); the patch forwards them as a
;; chat.upserted for the merged chat and one for each member added or
;; removed, and so does the patched fake.  The stock Matrix proxy's createRoom
;; and rooms/{id}/leave (matrix-homeserver-endpoints.ts) create a
;; merged chat from `m.space.child' initial state and unmerge one by
;; leaving it; both answer at once, and the room comes or goes after
;; the echo delay with chat.upserted or chat.deleted for it alone
;; (inferred).  Matrix proxy errors are {errcode, error}.  A member
;; chat left elsewhere (`beeper-fake-delete-chat') stays among the
;; merged chat's members, as the server's space_children keep it;
;; everything above serves only the members still there.
;;
;; The world file is JSON with these top-level keys:
;;   now        ISO time the world was written at; every timestamp,
;;              lastActivity, editedTimestamp and `seen' value is moved
;;              by (now - this) on load, so ages stay the same.
;;   app        the app state snapshot (state, matrix, e2ee) plus
;;              _email, _code and _recoveryKey for the setup flow,
;;              _register (true: the code leads to creating an account,
;;              offering _usernameSuggestions), _verifyMethods (what
;;              the simulated other device offers, default ["qr",
;;              "sas"]), _sasEmojis and _sasDecimals for it, and
;;              _secretsPolls (the keys arrive after a verification
;;              only once the setup state was read that many times).
;;   accounts   GET /v1/accounts records.
;;   labels     GET /v1/labels records.
;;   bridges    GET /v1/bridges records without the computed fields,
;;              each with `flows': [{id, name, description, steps}],
;;              steps being login steps served in turn; a `complete'
;;              step may carry the `_account' it creates.  _status and
;;              _statusText override the computed status.
;;
;; Login sessions.  GET .../login-sessions/{id} only returns what the
;; last create or submit left (bridge-lifecycle.ts keeps a copy); a
;; display_and_wait step moves on only when the client submits it with
;; no fields, a request the server holds until the bridge has news (a
;; scan, or a fresh QR code that replaces the old one under the same
;; step ID).  `beeper-fake-login-wait' sets how long the fake holds it.
;;   contacts   account ID to a list of users.
;;   chats      chat records as GET /v1/chats/{id} serves them, except
;;              that `participants' is the full list (exited members
;;              have hasExited), unreadCount, unreadMentionsCount,
;;              preview and lastActivity are computed, and each has
;;              `messages': message records oldest first, as served,
;;              minus senderName and isUnread (computed).  A merged
;;              chat carries `merge' and no messages; its members do
;;              not carry `mergedIntoChatID', which is computed.
;; Keys starting with "_" are internal and never served: chats have
;; _isMessageRequest, _fullyPaginated and _features (the room's
;; features, of which block_user and report_spam are served as
;; canBlockUser and canReportSpam in patched mode); messages have _eventID
;; (their Matrix event ID, served as `eventID' in patched mode, and
;; made up on load when missing), _echoID, and for polls _type ("POLL")
;; and _poll (the patched `poll' object).

;;; Code:

(require 'cl-lib)
(require 'parse-time)
(require 'seq)
(require 'subr-x)
(require 'url-util)
(require 'websocket)

;;;; State

(defvar beeper-fake-token "fake-token"
  "The bearer token the fake server accepts, until a sign-in replaces it.")

(defvar beeper-fake--valid-token nil
  "The API token the server takes: `beeper-fake-token' until a sign-in.")

(defvar beeper-fake--server nil "The listening network process.")
(defvar beeper-fake--port nil "The port the fake listens on.")
(defvar beeper-fake--patched nil "Non-nil when the beeper-el patch routes are on.")
(defvar beeper-fake--connections nil "Open HTTP connection processes.")
(defvar beeper-fake--clients nil "Connected WebSocket clients, `beeper-fake--client' records.")
(defvar beeper-fake--timers nil "Timers to cancel on stop.")
(defvar beeper-fake--tmpdir nil "Directory for uploads and downloaded media.")

(defvar beeper-fake--accounts nil "Account records, a list.")
(defvar beeper-fake--labels nil "Label records, a list.")
(defvar beeper-fake--bridges nil "Bridge records, a list.")
(defvar beeper-fake--contacts nil "Alist of account ID string to a list of users.")
(defvar beeper-fake--app nil "The app state record.")
(defvar beeper-fake--chats nil "Hash table of chat ID to chat record.")
(defvar beeper-fake--messages nil "Hash table of chat ID to its messages, oldest first.")
(defvar beeper-fake--next-id 1 "Next message row ID.")
(defvar beeper-fake--next-local 1 "Next local chat ID.")
(defvar beeper-fake--uploads nil "Hash table of upload ID to a plist.")
(defvar beeper-fake--login-sessions nil "Hash table of login session ID to a session.")
(defvar beeper-fake--setup-request nil "Pending sign-in request ID.")
(defvar beeper-fake--lead-token nil "Registration token handed out, or nil.")
(defvar beeper-fake--new-recovery-key nil "Recovery key awaiting confirmation, or nil.")
(defvar beeper-fake--verification nil "The device verification, an alist, or nil.")
(defvar beeper-fake--verification-count 0 "Counter for verification IDs.")
(defvar beeper-fake--login-wait 0
  "Seconds the server holds a display_and_wait step before answering.")

(defvar beeper-fake--requests nil "Requests received, newest first.")
(defvar beeper-fake--failures nil "Pending injected failures, plists.")
(defvar beeper-fake--delay 0 "Seconds to delay each HTTP response.")
(defvar beeper-fake--send-outcome 'sent "What the next send does.")
(defvar beeper-fake--fingerprints nil "Hash table of event fingerprint to time.")
(defvar beeper-fake--unsaved nil
  "Alist of chat ID to changes announced but not saved yet, newest first.
Each is a function that saves it.")
(defvar beeper-fake--txn-counter 0 "Counter for transaction IDs.")
(defvar beeper-fake--ms-cache (make-hash-table :test #'equal)
  "Parsed ISO timestamps, string to milliseconds.")

(defconst beeper-fake--server-version "4.3.352")

(defconst beeper-fake--echo-delay 0.02
  "Seconds between a write's response and the server's echo events.")

(defconst beeper-fake--confirm-delay 0.06
  "Seconds between a write's response and the bridge's send status.")

(defconst beeper-fake--dedupe-seconds 0.25
  "Identical events within this many seconds are dropped.")

(defconst beeper-fake--save-delay 0.2
  "Seconds after which an announced change is saved at the latest.
On a stock server the change is saved 2 to 20 ms after its
chat.upserted; the fake saves it once the next GET of the chat has
been answered, so a client that fetches the chat on the event
always gets the old state, and after this delay otherwise.")

(defconst beeper-fake--connect-segments
  '(".well-known" "oauth" "register" "v0" "v1" "_matrix" "deeplink" "focus")
  "First path segments the server hands to its API.")

(cl-defstruct (beeper-fake--client (:constructor beeper-fake--make-client))
  "A WebSocket client of the fake."
  ws (seq 0) (chat-ids nil) (app-state nil))

(define-error 'beeper-fake-error "Beeper fake API error")

;;;; JSON and records

(defun beeper-fake--parse (string)
  "Parse JSON STRING into alists and vectors."
  (json-parse-string string :object-type 'alist :array-type 'array
                     :null-object :null :false-object :false))

(defun beeper-fake--json (object)
  "Serialize OBJECT to a unibyte UTF-8 JSON string."
  ;; Emacs 29's `json-serialize' returns a multibyte string.
  (let ((json (json-serialize object :null-object :null :false-object :false)))
    (if (multibyte-string-p json) (encode-coding-string json 'utf-8 t) json)))

(defun beeper-fake--true (value)
  "Non-nil when the JSON VALUE is true."
  (eq value t))

(defun beeper-fake--bool (value)
  "VALUE as a JSON boolean."
  (if value t :false))

(defun beeper-fake--val (value)
  "VALUE, or nil when it is JSON null or false."
  (unless (memq value '(:null :false)) value))

(defun beeper-fake--set (record key value)
  "Set KEY to VALUE in RECORD, in place, appending KEY when absent."
  (let ((cell (assq key record)))
    (if cell (setcdr cell value)
      (nconc record (list (cons key value))))
    value))

(defun beeper-fake--unset (record key)
  "Remove KEY from RECORD in place; KEY must not be RECORD's first key."
  (let ((tail record))
    (while (cdr tail)
      (if (eq (car-safe (cadr tail)) key)
          (setcdr tail (cddr tail))
        (setq tail (cdr tail))))))

(defun beeper-fake--internal-key-p (key)
  "Non-nil when KEY names an internal field."
  (string-prefix-p "_" (symbol-name key)))

(defun beeper-fake--public (record)
  "A copy of RECORD without internal keys, recursively."
  (cond ((vectorp record) (vconcat (mapcar #'beeper-fake--public record)))
        ((and (consp record) (consp (car record)) (symbolp (caar record)))
         (cl-loop for (k . v) in record
                  unless (beeper-fake--internal-key-p k)
                  collect (cons k (beeper-fake--public v))))
        (t record)))

(defun beeper-fake--list (vector)
  "VECTOR as a list; nil for anything else."
  (and (vectorp vector) (append vector nil)))

(defun beeper-fake--sk (message)
  "MESSAGE's sort key as a number."
  (string-to-number (alist-get 'sortKey message)))

(defun beeper-fake--random-string (n &optional alphabet)
  "A random string of N characters from ALPHABET."
  (let ((chars (or alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")))
    (apply #'string (cl-loop repeat n collect (aref chars (random (length chars)))))))

(defun beeper-fake--event-id ()
  "A new Matrix event ID."
  (concat "$" (beeper-fake--random-string
               43 "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")))

(defun beeper-fake--txn-id ()
  "A new transaction ID in the native SDK's format."
  (format "mautrix-go_%d_%d" (truncate (* (float-time) 1e9))
          (cl-incf beeper-fake--txn-counter)))

(defun beeper-fake--uuid ()
  "A random UUID string."
  (format "%08x-%04x-4%03x-%04x-%012x" (random #xffffffff) (random #xffff)
          (random #xfff) (logior #x8000 (random #x3fff)) (random #xffffffffffff)))

;;;; Time

(defun beeper-fake--now-ms ()
  "Now in milliseconds."
  (truncate (* 1000 (float-time))))

(defun beeper-fake--iso (&optional ms)
  "ISO 8601 UTC string with milliseconds for MS, default now."
  (let ((ms (or ms (beeper-fake--now-ms))))
    (concat (format-time-string "%Y-%m-%dT%H:%M:%S" (/ ms 1000) t)
            (format ".%03dZ" (% ms 1000)))))

(defun beeper-fake--ms (iso)
  "Milliseconds since the epoch for the ISO 8601 string ISO."
  (or (gethash iso beeper-fake--ms-cache)
      ;; `parse-iso8601-time-string' drops the fraction of a second.
      (puthash iso (+ (* 1000 (truncate (float-time (parse-iso8601-time-string iso))))
                      (if (string-match "\\.\\([0-9]+\\)" iso)
                          (truncate (* 1000 (string-to-number (concat "0." (match-string 1 iso)))))
                        0))
               beeper-fake--ms-cache)))

(defun beeper-fake--shift (object offset)
  "Move every timestamp in OBJECT by OFFSET milliseconds, in place."
  (cond ((vectorp object)
         (cl-loop for x across object do (beeper-fake--shift x offset)))
        ((and (consp object) (consp (car object)) (symbolp (caar object)))
         (dolist (pair object)
           (let ((k (car pair)) (v (cdr pair)))
             (cond ((and (memq k '(timestamp lastActivity editedTimestamp)) (stringp v))
                    (setcdr pair (beeper-fake--iso (+ offset (beeper-fake--ms v)))))
                   ((and (eq k 'seen) (consp v))
                    (dolist (p v)
                      (when (stringp (cdr p))
                        (setcdr p (beeper-fake--iso (+ offset (beeper-fake--ms (cdr p))))))))
                   (t (beeper-fake--shift v offset))))))))

;;;; World

(defconst beeper-fake--library-dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory this library was loaded from.")

(defun beeper-fake--load-world (file)
  "Load the world from FILE into the fake's state."
  (let* ((world (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally file)
                  (beeper-fake--parse (buffer-string))))
         (offset (- (beeper-fake--now-ms) (beeper-fake--ms (alist-get 'now world)))))
    (beeper-fake--shift world offset)
    (setq beeper-fake--accounts (beeper-fake--list (alist-get 'accounts world))
          beeper-fake--labels (beeper-fake--list (alist-get 'labels world))
          beeper-fake--bridges (beeper-fake--list (alist-get 'bridges world))
          beeper-fake--contacts (cl-loop for (k . v) in (alist-get 'contacts world)
                                         collect (cons (symbol-name k) (beeper-fake--list v)))
          beeper-fake--app (alist-get 'app world)
          beeper-fake--chats (make-hash-table :test #'equal)
          beeper-fake--messages (make-hash-table :test #'equal)
          beeper-fake--uploads (make-hash-table :test #'equal)
          beeper-fake--login-sessions (make-hash-table :test #'equal)
          beeper-fake--fingerprints (make-hash-table :test #'equal)
          beeper-fake--setup-request nil
          beeper-fake--lead-token nil
          beeper-fake--new-recovery-key nil
          beeper-fake--verification nil
          beeper-fake--verification-count 0
          beeper-fake--next-id 1
          beeper-fake--next-local 1)
    (cl-loop for chat across (alist-get 'chats world)
             for id = (alist-get 'id chat)
             for messages = (beeper-fake--list (alist-get 'messages chat))
             do (beeper-fake--unset chat 'messages)
             (puthash id chat beeper-fake--chats)
             (puthash id (sort messages (lambda (a b) (< (beeper-fake--sk a) (beeper-fake--sk b))))
                      beeper-fake--messages)
             (setq beeper-fake--next-local
                   (max beeper-fake--next-local
                        (1+ (string-to-number (alist-get 'localChatID chat)))))
             (dolist (m messages)
               (unless (alist-get '_eventID m)
                 (beeper-fake--set m '_eventID (concat "$fake-event-" (alist-get 'id m))))
               (setq beeper-fake--next-id
                     (max beeper-fake--next-id (1+ (string-to-number (alist-get 'id m))))))
             (beeper-fake--load-read-position chat))))

(defun beeper-fake--load-read-position (chat)
  "Set CHAT's read position as the server holds it after its first sync.
The world's position is the read receipt, read when the message it
points at was sent; your own newest message after it moves it there
\(the implicit receipt)."
  (let* ((messages (beeper-fake--chat-messages (alist-get 'id chat)))
         (at (beeper-fake--read-position chat))
         (read (and at (cl-find at messages :key #'beeper-fake--sk))))
    (when read
      (beeper-fake--unset chat 'lastReadMessageSortKey)
      (beeper-fake--read-to chat read (alist-get 'timestamp read)))
    (when-let* ((own (cl-find-if (lambda (m) (beeper-fake--true (alist-get 'isSender m)))
                                 messages :from-end t)))
      (beeper-fake--read-to chat own (alist-get 'timestamp own)))))

(defun beeper-fake--chat-messages (chat-id)
  "Messages of CHAT-ID, oldest first."
  (gethash chat-id beeper-fake--messages))

(defun beeper-fake--lookup-chat (id)
  "The chat with ID or local chat ID, or nil."
  (or (gethash id beeper-fake--chats)
      (and (string-match-p "\\`[0-9]+\\'" id)
           (cl-loop for chat being the hash-values of beeper-fake--chats
                    when (equal (alist-get 'localChatID chat) id) return chat))))

(defun beeper-fake--require-chat (id)
  "The chat with ID, or signal the server's 404."
  (or (and (stringp id) (beeper-fake--lookup-chat id))
      (beeper-fake--err 404 "NOT_FOUND" (format "Chat not found: %s" id))))

(defun beeper-fake--find-message (chat-id id &optional strict)
  "The message of CHAT-ID with ID or Matrix event ID ID.
With STRICT, match the message ID only."
  (cl-find-if (lambda (m) (or (equal (alist-get 'id m) id)
                              (and (not strict) (equal (alist-get '_eventID m) id))))
              (beeper-fake--chat-messages chat-id)))

;;;; Merged chats

(defun beeper-fake--union-p (chat)
  "Non-nil when CHAT is a merged chat (a `com.beeper.union' room)."
  (and (assq 'merge chat) t))

(defun beeper-fake--union-members (chat)
  "IDs of the member chats of CHAT, a merged chat, in order; nil otherwise."
  (beeper-fake--list (alist-get 'chatIDs (alist-get 'merge chat))))

(defun beeper-fake--member-chats (chat)
  "The member chats of CHAT present in the world, in member order."
  (delq nil (mapcar (lambda (id) (gethash id beeper-fake--chats))
                    (beeper-fake--union-members chat))))

(defun beeper-fake--union-of (chat-id)
  "The merged chat that CHAT-ID is a member of, or nil."
  (cl-loop for chat being the hash-values of beeper-fake--chats
           when (member chat-id (beeper-fake--union-members chat)) return chat))

(defun beeper-fake--newest-member (chat)
  "CHAT's member chat with the latest activity, or nil."
  (let (best)
    (dolist (m (beeper-fake--member-chats chat) best)
      (when (or (null best) (> (beeper-fake--activity-ms m) (beeper-fake--activity-ms best)))
        (setq best m)))))

(defun beeper-fake--message-chat (chat message-id)
  "The chat holding MESSAGE-ID for a per-message request on CHAT.
CHAT itself unless it is a merged chat with members; then the first
member holding the message, by ID, event ID or transaction ID, or the
server's 404 (resolveUnionMessageTarget)."
  (if (not (beeper-fake--union-members chat)) chat
    (or (cl-find-if (lambda (member)
                      (or (beeper-fake--find-message (alist-get 'id member) message-id)
                          (cl-find message-id (beeper-fake--chat-messages (alist-get 'id member))
                                   :key (lambda (m) (alist-get '_echoID m)) :test #'equal)))
                    (beeper-fake--member-chats chat))
        (beeper-fake--err 404 "NOT_FOUND" "Message not found in any member of the merged chat"))))

(defun beeper-fake--send-chat (chat)
  "The chat a new message sent to CHAT goes to (resolveUnionSendTarget).
For a merged chat: the member with the latest message, unless that
message is the user's own and 30 minutes old or more, or there is
none; then the default member, else the first member."
  (let ((ids (beeper-fake--union-members chat)))
    (if (not ids) chat
      (let (latest latest-ms latest-own)
        (dolist (member (beeper-fake--member-chats chat))
          (let ((msg (beeper-fake--preview-message member)))
            (when msg
              (let ((ms (beeper-fake--ms (alist-get 'timestamp msg))))
                (when (or (null latest) (> ms latest-ms))
                  (setq latest member latest-ms ms
                        latest-own (beeper-fake--true (alist-get 'isSender msg))))))))
        (if (and latest (not (and latest-own
                                  (<= (+ latest-ms (* 30 60 1000)) (beeper-fake--now-ms)))))
            latest
          (let ((default (alist-get 'defaultChatID (alist-get 'merge chat))))
            (or (gethash (if (member default ids) default (car ids)) beeper-fake--chats)
                chat)))))))

(defun beeper-fake--merged-cursor (state)
  "The opaque cursor for STATE, a cons of OLDEST and NEWEST alists.
Base64 of JSON {oldest: {memberID: sortKey}, newest: {...}}."
  (base64-encode-string
   (beeper-fake--json
    `((oldest . ,(cl-loop for (k . v) in (car state) collect (cons (intern k) v)))
      (newest . ,(cl-loop for (k . v) in (cdr state) collect (cons (intern k) v)))))
   t))

(defun beeper-fake--merged-state (cursor)
  "CURSOR decoded as (OLDEST . NEWEST) alists of member ID to sort key, or nil."
  (when cursor
    (let ((decoded (ignore-errors
                     (beeper-fake--parse (decode-coding-string
                                          (base64-decode-string cursor) 'utf-8)))))
      (when (and (consp decoded) (listp (alist-get 'oldest decoded))
                 (listp (alist-get 'newest decoded))
                 (assq 'oldest decoded) (assq 'newest decoded))
        (cons (cl-loop for (k . v) in (alist-get 'oldest decoded)
                       collect (cons (symbol-name k) v))
              (cl-loop for (k . v) in (alist-get 'newest decoded)
                       collect (cons (symbol-name k) v)))))))

(defun beeper-fake--merged-order> (a b)
  "Non-nil when message A comes after B in a merged timeline.
By time, then chat ID, then sort key (byMergedOrder)."
  (let ((ta (beeper-fake--ms (alist-get 'timestamp a)))
        (tb (beeper-fake--ms (alist-get 'timestamp b))))
    (cond ((/= ta tb) (> ta tb))
          ((not (equal (alist-get 'chatID a) (alist-get 'chatID b)))
           (string< (alist-get 'chatID b) (alist-get 'chatID a)))
          (t (> (beeper-fake--sk a) (beeper-fake--sk b))))))

(defun beeper-fake--merged-messages (chat cursor after)
  "The merged timeline page of CHAT for CURSOR, newer when AFTER.
As listMergedMessages builds it: each member is paged on its own
from its position in the opaque CURSOR, the pages are cut at a time
all members have reached, and the rest is ordered newest first.  A
cursor that does not decode gives the newest page."
  (let* ((state (beeper-fake--merged-state cursor))
         (forward (and state after))
         (positions (if forward (cdr state) (car state)))
         (time (lambda (m) (beeper-fake--ms (alist-get 'timestamp m))))
         (pages
          (mapcar
           (lambda (member)
             (let* ((id (alist-get 'id member))
                    (pos (cdr (assoc id positions)))
                    (bound (and (stringp pos) (string-to-number pos)))
                    (listed (cl-remove-if-not #'beeper-fake--listed-p
                                              (beeper-fake--chat-messages id))))
               (if (and forward bound)
                   (let ((fresh (cl-remove-if-not (lambda (m) (> (beeper-fake--sk m) bound))
                                                  listed)))
                     (list member (seq-take fresh 500) (> (length fresh) 500) (> (length fresh) 500)))
                 (let* ((rows (seq-take (reverse (cl-remove-if-not
                                                  (lambda (m) (or (null bound)
                                                                  (< (beeper-fake--sk m) bound)))
                                                  listed))
                                        20))
                        (full (beeper-fake--true (alist-get '_fullyPaginated member))))
                   (list member (reverse rows) (or (>= (length rows) 20) (not full)) nil)))))
           (beeper-fake--member-chats chat)))
         (boundary
          (if forward
              (let ((capped (cl-remove-if-not (lambda (p) (nth 3 p)) pages)))
                (if capped
                    (apply #'min (mapcar (lambda (p) (apply #'max (mapcar time (nth 1 p)))) capped))
                  1.0e+INF))
            (let ((b -1.0e+INF))
              (dolist (p pages b)
                (when (and (nth 2 p) (nth 1 p))
                  (setq b (max b (apply #'min (mapcar time (nth 1 p))))))))))
         (oldest (copy-alist (car state)))
         (newest (copy-alist (cdr state)))
         (kept nil) (has-more nil))
    (dolist (p pages)
      (let* ((id (alist-get 'id (nth 0 p)))
             (items (nth 1 p))
             (page-kept
              (if forward
                  (cl-loop for m in items while (<= (funcall time m) boundary) collect m)
                (reverse (cl-loop for m in (reverse items)
                                  while (>= (funcall time m) boundary) collect m))))
             (edge (car (last (if forward page-kept items)))))
        (setq kept (append page-kept kept))
        (when (or (if forward (nth 3 p) (nth 2 p)) (< (length page-kept) (length items)))
          (setq has-more t))
        (when (and page-kept (or (not forward) (null (assoc id oldest))))
          (setf (alist-get id oldest nil nil #'equal) (alist-get 'sortKey (car page-kept))))
        (when (and edge (or forward (null (assoc id newest))))
          (setf (alist-get id newest nil nil #'equal) (alist-get 'sortKey edge)))))
    (let ((next (beeper-fake--merged-cursor (cons oldest newest))))
      `((items . ,(vconcat (mapcar #'beeper-fake--present-message
                                   (sort kept #'beeper-fake--merged-order>))))
        (hasMore . ,(beeper-fake--bool has-more))
        (oldestCursor . ,next)
        (newestCursor . ,next)))))

;;;; Participants

(defun beeper-fake--own-participants (chat)
  "CHAT's own participants, exited ones included."
  (beeper-fake--list (alist-get 'participants chat)))

(defun beeper-fake--participants (chat)
  "All participants of CHAT, exited ones included.
A merged chat adds its members' participants other than the user."
  (let ((own (beeper-fake--own-participants chat))
        (members (beeper-fake--member-chats chat)))
    (if (not members) own
      (cl-remove-duplicates
       (append own
               (cl-loop for m in members
                        append (cl-remove-if (lambda (p) (beeper-fake--true (alist-get 'isSelf p)))
                                             (beeper-fake--own-participants m))))
       :key (lambda (p) (alist-get 'id p)) :test #'equal :from-end t))))

(defun beeper-fake--self-id (chat)
  "The user's own ID in CHAT."
  (or (cl-loop for p in (beeper-fake--participants chat)
               when (beeper-fake--true (alist-get 'isSelf p)) return (alist-get 'id p))
      (alist-get 'userID (alist-get 'matrix beeper-fake--app))))

(defun beeper-fake--account (account-id)
  "The account record with ACCOUNT-ID."
  (cl-find account-id beeper-fake--accounts
           :key (lambda (a) (alist-get 'accountID a)) :test #'equal))

(defun beeper-fake--send-status-p (chat)
  "Non-nil when CHAT's network reports message send status."
  (let ((account (beeper-fake--account (alist-get 'accountID chat))))
    (not (equal (alist-get 'type (alist-get 'bridge account)) "matrix"))))

;;;; Presenting records

(defun beeper-fake--participant-name (p)
  "Display name of participant P, as the server picks it."
  (cl-loop for k in '(nickname fullName username email phoneNumber id)
           for v = (beeper-fake--val (alist-get k p))
           when (and (stringp v) (not (string-empty-p v))) return v))

(defun beeper-fake--participant-record (p chat)
  "Participant P of CHAT as a chat's participant list serves it.
Its phone number, email and user name are as normalizeUser leaves
them; see `beeper-fake--identifiers'."
  (append (cl-remove-if (lambda (cell) (memq (car cell) '(phoneNumber email username)))
                        (beeper-fake--public p))
          (beeper-fake--identifiers p chat)))

(defun beeper-fake--identifiers (p chat)
  "The phone number, email and user name of participant P of CHAT.
As normalizeUser (tools.ts) leaves them: the phone number keeps only
digits and plus signs, the email is trimmed and in lower case, the user
name trimmed and without a leading @.  A participant from a chat of the
Beeper account itself (CHAT, or a member it came from) has its Matrix
ID for user name (memberEventToParticipant, sdk-utils.ts)."
  (let* ((id (alist-get 'id p))
         (source (or (cl-find-if (lambda (c)
                                   (cl-find id (beeper-fake--own-participants c)
                                            :key (lambda (q) (alist-get 'id q)) :test #'equal))
                                 (cons chat (beeper-fake--member-chats chat)))
                     chat))
         (matrix (equal (alist-get 'type (alist-get 'bridge (beeper-fake--account
                                                             (alist-get 'accountID source))))
                        "matrix"))
         (value (lambda (k) (let ((v (beeper-fake--val (alist-get k p))))
                              (and (stringp v) (not (string-empty-p (string-trim v)))
                                   (string-trim v)))))
         (phone (let ((v (funcall value 'phoneNumber)))
                  (and v (replace-regexp-in-string "[^0-9+]" "" v))))
         (email (let ((v (funcall value 'email))) (and v (downcase v))))
         (username (let ((v (if matrix id (funcall value 'username))))
                     (and v (string-remove-prefix "@" v)))))
    (append (and phone (not (string-empty-p phone)) `((phoneNumber . ,phone)))
            (and email `((email . ,email)))
            (and username (not (string-empty-p username)) `((username . ,username))))))

(defun beeper-fake--exited-p (p)
  "Non-nil when participant P has left."
  (beeper-fake--true (alist-get 'hasExited p)))

(defun beeper-fake--participant< (a b)
  "Non-nil when participant A precedes B in the server's order."
  (let ((flag (lambda (p k) (beeper-fake--true (alist-get k p)))))
    (cond ((funcall flag a 'isSelf) nil)
          ((funcall flag b 'isSelf) t)
          ((funcall flag a 'isNetworkBot) nil)
          ((funcall flag b 'isNetworkBot) t)
          ((and (funcall flag a 'isAdmin) (not (funcall flag b 'isAdmin))) t)
          ((and (funcall flag b 'isAdmin) (not (funcall flag a 'isAdmin))) nil)
          (t (string< (downcase (beeper-fake--participant-name a))
                      (downcase (beeper-fake--participant-name b)))))))

(defun beeper-fake--active-participants (chat)
  "CHAT's current participants, sorted."
  (sort (cl-remove-if #'beeper-fake--exited-p (beeper-fake--participants chat))
        #'beeper-fake--participant<))

(defun beeper-fake--sender-name (msg chat)
  "MSG's senderName in CHAT, stock or patched."
  (let* ((sender (alist-get 'senderID msg))
         (find (lambda (ps) (cl-find sender ps :key (lambda (p) (alist-get 'id p))
                                     :test #'equal)))
         (active (funcall find (beeper-fake--active-participants chat))))
    (cond (active (beeper-fake--participant-name active))
          ((and beeper-fake--patched (funcall find (beeper-fake--participants chat)))
           (beeper-fake--participant-name (funcall find (beeper-fake--participants chat))))
          (t sender))))

(defun beeper-fake--counts-p (msg)
  "Non-nil when MSG can count as unread.
A membership change never does (countsAsUnread false)."
  (and (not (beeper-fake--true (alist-get 'isSender msg)))
       (not (equal (alist-get 'type msg) "MEMBERSHIP"))
       (or (alist-get 'type msg) (alist-get '_type msg))))

(defun beeper-fake--last-read (chat)
  "CHAT's lastReadMessageSortKey as a number, or nil."
  (let ((v (beeper-fake--val (alist-get 'lastReadMessageSortKey chat))))
    (and (stringp v) (string-to-number v))))

(defun beeper-fake--read-position (chat)
  "CHAT's read position as a number, or nil when it has none.
The world says \"0\" for none: the user has no read receipt there."
  (let ((v (beeper-fake--last-read chat)))
    (and v (/= v 0) v)))

(defun beeper-fake--read-position-served-p (chat)
  "Non-nil when CHAT's lastReadMessageSortKey is served.
The server has none for a chat you have no read receipt in and never
wrote in (RoomSyncContext.updateRoomUnreadCount never ran), unless
marking it unread made it count: then it serves \"0\"."
  (or (beeper-fake--read-position chat)
      (and (beeper-fake--last-read chat)
           (beeper-fake--true (alist-get 'isMarkedUnread chat)))))

(defun beeper-fake--read-to (chat msg time)
  "Move CHAT's read position up to MSG, read at ISO TIME.
A position already there or past it stays.  Each move is kept, in
`_readMarks', for the `seen' it gives the messages it reads: the
server stamps a message with the time of the first receipt that
reached it (RoomMessageRepository setMessagesSeenByMeAt)."
  (let ((sk (beeper-fake--sk msg))
        (at (beeper-fake--read-position chat)))
    (when (or (null at) (> sk at))
      (beeper-fake--set chat 'lastReadMessageSortKey (alist-get 'sortKey msg))
      (beeper-fake--set chat '_readMarks
                        (append (alist-get '_readMarks chat) (list (cons sk time)))))))

(defun beeper-fake--seen-by-self (msg chat)
  "When the user read MSG in CHAT, an ISO time, or nil."
  (let ((sk (beeper-fake--sk msg)))
    (cl-loop for (mark . time) in (alist-get '_readMarks chat)
             when (<= sk mark) return time)))

(defun beeper-fake--unread-p (msg chat)
  "Non-nil when MSG is unread in CHAT."
  (let ((last-read (beeper-fake--last-read chat)))
    (and last-read (beeper-fake--counts-p msg)
         (> (beeper-fake--sk msg) last-read))))

(defun beeper-fake--visible-p (msg)
  "Non-nil when MSG counts for previews and unread counts."
  (not (or (beeper-fake--true (alist-get 'isHidden msg))
           (beeper-fake--true (alist-get 'isDeleted msg)))))

(defun beeper-fake--poll (poll)
  "The patched `poll' object for the stored POLL."
  `((question . ,(alist-get 'question poll))
    (kind . ,(let ((k (alist-get 'kind poll))) (if (stringp k) k :null)))
    (maxSelections . ,(let ((n (alist-get 'maxSelections poll))) (if (numberp n) n :null)))
    (isFinal . ,(beeper-fake--bool (beeper-fake--true (alist-get 'isFinal poll))))
    (answers . ,(or (alist-get 'answers poll) []))
    (responses . ,(or (alist-get 'responses poll) nil))))

(defconst beeper-fake--message-keys
  '(id chatID accountID senderID senderName timestamp sortKey type text fullTitle
       editedTimestamp isSender sendStatus isHidden isDeleted linkedMessageID mentions
       links reactions seen attachments isUnread)
  "Message fields in the order the server serves them.")

(defun beeper-fake--seen (msg chat)
  "MSG's `seen' in CHAT: who read it, and when.
Others are where their read receipt is, the newest message each read
\(the world keeps them so); you, on every message your read position
reached (RoomMessageRepository selectReadReceipts, seenByMeAt)."
  (let* ((own-chat (or (gethash (alist-get 'chatID msg) beeper-fake--chats) chat))
         (mine (beeper-fake--seen-by-self msg own-chat))
         (self (beeper-fake--self-id own-chat))
         (seen (cl-remove self (beeper-fake--public (alist-get 'seen msg))
                          :key (lambda (c) (symbol-name (car c))) :test #'equal)))
    (if mine (append seen (list (cons (intern self) mine))) seen)))

(defconst beeper-fake--stock-types
  '("TEXT" "NOTICE" "IMAGE" "VIDEO" "VOICE" "AUDIO" "FILE" "STICKER"
    "LOCATION" "REACTION")
  "The message types a stock server serves; it leaves out the rest.
As EXPOSED_MESSAGE_TYPES in the server's message-mapping.ts.  The
patch serves every type, MEMBERSHIP among them.")

(defun beeper-fake--present-message (msg &optional chat)
  "MSG as the server serves it, in CHAT."
  (let* ((chat (or chat (gethash (alist-get 'chatID msg) beeper-fake--chats)))
         (out nil))
    (dolist (k beeper-fake--message-keys)
      (pcase k
        ('senderName (push (cons k (beeper-fake--sender-name msg chat)) out))
        ('type (let ((type (or (alist-get 'type msg)
                               (and beeper-fake--patched (alist-get '_type msg)))))
                 (when (and type (or beeper-fake--patched
                                     (member type beeper-fake--stock-types)))
                   (push (cons k type) out))))
        ('isUnread (when (and (beeper-fake--read-position-served-p chat)
                              (not (beeper-fake--true (alist-get 'isSender msg)))
                              (assq 'sortKey msg))
                     (push (cons k (beeper-fake--bool (beeper-fake--unread-p msg chat))) out)))
        ('seen (let ((seen (beeper-fake--seen msg chat)))
                 (when seen (push (cons k seen) out))))
        (_ (let ((cell (assq k msg)))
             (when cell (push (cons k (beeper-fake--public (cdr cell))) out))))))
    (when beeper-fake--patched
      (when (alist-get '_poll msg)
        (push (cons 'poll (beeper-fake--poll (alist-get '_poll msg))) out))
      (when (alist-get '_eventID msg)
        (push (cons 'eventID (alist-get '_eventID msg)) out)))
    (nreverse out)))

(defun beeper-fake--preview-message (chat)
  "The message in CHAT's preview, or nil.
A merged chat shows its newest member's."
  (let ((newest (beeper-fake--newest-member chat)))
    (if newest (beeper-fake--preview-message newest)
      (cl-find-if #'beeper-fake--visible-p
                  (reverse (beeper-fake--chat-messages (alist-get 'id chat)))))))

(defun beeper-fake--present-preview (chat)
  "CHAT's `preview' record, or nil.
A merged chat's preview is its newest member's message given as the
merged chat's own: its `chatID' and `accountID' are the merged chat's,
and its sender name and unread mark are judged there.  The server
borrows the member's message for the merged row (enrichUnionThreads)
and rebuilds it with the row's chat (buildPreviewSource), so nothing
in it names the member."
  (when-let* ((msg (beeper-fake--preview-message chat)))
    (let ((full (beeper-fake--present-message msg chat)))
      (when (beeper-fake--union-members chat)
        (setf (alist-get 'chatID full) (alist-get 'id chat)
              (alist-get 'accountID full) (alist-get 'accountID chat)))
      (cl-loop for k in '(id chatID accountID senderID senderName timestamp sortKey text
                             isSender isUnread)
               for cell = (assq k full)
               when cell collect
               (pcase k
                 ;; The list builds a preview from the chat's last message
                 ;; record, which lacks what marks a message unread
                 ;; (countsAsUnread) and keeps only its plain body.
                 ('isUnread (cons k :false))
                 ('text (cons k (beeper-fake--preview-text (cdr cell))))
                 (_ cell))))))

(defun beeper-fake--preview-text (html)
  "The preview text of a message whose text is HTML.
That is its plain body, escaped: text with markup loses it, as in the
body a bridge sends beside the formatted one."
  (if (not (string-match-p "<[a-zA-Z/][^>]*>" html)) html
    (let ((plain (thread-last
                   html
                   (replace-regexp-in-string "<br\\s-*/?>" "\n")
                   (replace-regexp-in-string
                    "</\\(?:p\\|div\\|li\\|blockquote\\|pre\\)>" "\n")
                   (replace-regexp-in-string "<[^>]*>" ""))))
      (beeper-fake--escape
       (string-trim-right (beeper-fake--unescape plain) "\n+")))))

(defun beeper-fake--unescape (text)
  "TEXT with HTML character references decoded."
  (replace-regexp-in-string
   "&\\(#[0-9]+\\|#[xX][0-9a-fA-F]+\\|[a-z]+\\);"
   (lambda (m)
     (let ((e (substring m 1 -1)))
       (cond ((string-prefix-p "#x" (downcase e))
              (string (string-to-number (substring e 2) 16)))
             ((string-prefix-p "#" e) (string (string-to-number (substring e 1))))
             (t (pcase e ("amp" "&") ("lt" "<") ("gt" ">") ("quot" "\"") ("apos" "'")
                       ("nbsp" " ") (_ m))))))
   text t t))

(defun beeper-fake--last-activity (chat)
  "CHAT's lastActivity ISO string, or nil."
  (let ((msg (beeper-fake--preview-message chat)))
    (if msg (alist-get 'timestamp msg)
      (let ((v (alist-get 'lastActivity chat))) (and (stringp v) v)))))

(defun beeper-fake--activity-ms (chat)
  "CHAT's last activity in milliseconds, 0 when none."
  (let ((iso (beeper-fake--last-activity chat))) (if iso (beeper-fake--ms iso) 0)))

(defun beeper-fake--own-unread-counts (chat)
  "Cons of CHAT's own unread count and unread mentions count."
  (let ((self (beeper-fake--self-id chat)) (count 0) (mentions 0))
    (dolist (m (beeper-fake--chat-messages (alist-get 'id chat)))
      (when (and (beeper-fake--visible-p m) (beeper-fake--unread-p m chat))
        (cl-incf count)
        (when (member self (beeper-fake--list (alist-get 'mentions m)))
          (cl-incf mentions))))
    (cons count mentions)))

(defun beeper-fake--unread-counts (chat)
  "Cons of CHAT's unread count and unread mentions count.
A merged chat sums its members' (enrichUnionThreads)."
  (let ((own (beeper-fake--own-unread-counts chat))
        (members (beeper-fake--member-chats chat)))
    (if (not members) own
      (let ((counts (mapcar #'beeper-fake--own-unread-counts members)))
        (cons (apply #'+ (mapcar #'car counts))
              (let ((mentions (apply #'+ (mapcar #'cdr counts))))
                (if (> mentions 0) mentions (cdr own))))))))

(defun beeper-fake--archived-p (chat)
  "Non-nil when CHAT is served as archived.
A merged chat is archived when every member is, pins aside; its own
archive mark does not count."
  (let ((members (beeper-fake--member-chats chat)))
    (and (if members
             (cl-every (lambda (m) (beeper-fake--true (alist-get 'isArchived m))) members)
           (beeper-fake--true (alist-get 'isArchived chat)))
         (not (beeper-fake--true (alist-get 'isPinned chat))))))

(defun beeper-fake--network (chat)
  "CHAT's network: its account's (getNetworkNameForAccount), else its own."
  (or (alist-get 'network (beeper-fake--account (alist-get 'accountID chat)))
      (alist-get 'network chat)))

(defun beeper-fake--title (chat)
  "CHAT's title: its own, else made of its participants' names.
As generateChatTitle (room-utils.ts), but phone numbers are left as
they are, not formatted."
  (let ((own (beeper-fake--val (alist-get 'title chat))))
    (if (and (stringp own) (not (string-empty-p own))) own
      (let ((people (beeper-fake--active-participants chat)))
        (if (not (equal (alist-get 'type chat) "group"))
            (and people (beeper-fake--participant-name (car people)))
          (let* ((self (beeper-fake--self-id chat))
                 (names (cl-loop for p in people
                                 unless (equal (alist-get 'id p) self)
                                 collect (beeper-fake--first-name p)))
                 (n (length names)))
            (cond ((> n 4) (format "%s & %d others"
                                   (string-join (seq-take names 3) ", ") (- n 3)))
                  ((= n 1) (car names))
                  (t (concat (string-join (butlast names) ", ") " & "
                             (car (last names)))))))))))

(defun beeper-fake--first-name (p)
  "Participant P's name in a group title (getParticipantName, first name)."
  (let ((nick (beeper-fake--val (alist-get 'nickname p)))
        (full (beeper-fake--val (alist-get 'fullName p)))
        (phone (beeper-fake--val (alist-get 'phoneNumber p)))
        (digits (lambda (v) (replace-regexp-in-string "[^0-9]" "" v))))
    (cond ((and (stringp nick) (not (string-empty-p nick))) nick)
          ((and (stringp full) (not (string-blank-p full))
                (not (and (stringp phone)
                          (equal (funcall digits full) (funcall digits phone)))))
           (car (split-string full)))
          (t (beeper-fake--participant-name p)))))

(cl-defun beeper-fake--present-chat (chat &key preview (max-participants 100))
  "CHAT as the server serves it.
PREVIEW adds the `preview' record; MAX-PARTICIPANTS limits the
participants listed, -1 meaning all."
  (let* ((all (beeper-fake--active-participants chat))
         (shown (if (< max-participants 0) all (seq-take all max-participants)))
         (counts (beeper-fake--unread-counts chat))
         (activity (beeper-fake--last-activity chat))
         (out nil))
    (dolist (k '(id localChatID accountID network title description imgURL type isReadOnly))
      (let ((cell (assq k chat)))
        (when cell
          (push (cons k (pcase k
                          ('network (beeper-fake--network chat))
                          ('title (beeper-fake--title chat))
                          (_ (cdr cell))))
                out))))
    (push `(participants (items . ,(vconcat (mapcar (lambda (p) (beeper-fake--participant-record p chat)) shown)))
                         (hasMore . ,(beeper-fake--bool (> (length all) (length shown))))
                         (total . ,(length all)))
          out)
    (when activity (push (cons 'lastActivity activity) out))
    (push (cons 'unreadCount (car counts)) out)
    ;; Both come from the server's unread count, which a chat you have
    ;; no read position in never had; a mention is counted all the same.
    (when (or (beeper-fake--read-position-served-p chat) (> (cdr counts) 0))
      (push (cons 'unreadMentionsCount (cdr counts)) out))
    (when (beeper-fake--read-position-served-p chat)
      (push (cons 'lastReadMessageSortKey (alist-get 'lastReadMessageSortKey chat)) out))
    (dolist (k '(draft reminder snooze))
      (push (cons k (or (alist-get k chat) :null)) out))
    (push (cons 'isArchived (beeper-fake--bool (beeper-fake--archived-p chat))) out)
    (dolist (k '(isMarkedUnread isMuted isPinned isLowPriority))
      (push (cons k (beeper-fake--bool (beeper-fake--true (alist-get k chat)))) out))
    (let ((labels (alist-get 'labels chat)))
      (when (and (vectorp labels) (> (length labels) 0)) (push (cons 'labels labels) out)))
    (push (cons 'messageExpirySeconds (or (alist-get 'messageExpirySeconds chat) :null)) out)
    (let ((caps (assq 'capabilities chat))) (when caps (push (cons 'capabilities (cdr caps)) out)))
    (when-let* ((ids (beeper-fake--union-members chat)))
      (let ((default (alist-get 'defaultChatID (alist-get 'merge chat))))
        (push `(merge (chatIDs . ,(vconcat ids))
                      ,@(when (member default ids) `((defaultChatID . ,default))))
              out)))
    (when-let* ((union (beeper-fake--union-of (alist-get 'id chat))))
      (push (cons 'mergedIntoChatID (alist-get 'id union)) out))
    (when beeper-fake--patched
      (push (cons 'isMessageRequest
                  (beeper-fake--bool (beeper-fake--true (alist-get '_isMessageRequest chat))))
            out)
      (push (cons 'selfHasExited
                  (beeper-fake--bool
                   (cl-some (lambda (p) (and (beeper-fake--true (alist-get 'isSelf p))
                                             (beeper-fake--exited-p p)))
                            (beeper-fake--participants chat))))
            out)
      (let* ((features (alist-get '_features chat))
             (block (beeper-fake--true (alist-get 'block_user features))))
        (push (cons 'canBlockUser (beeper-fake--bool block)) out)
        (push (cons 'canReportSpam
                    (beeper-fake--bool
                     (and block (beeper-fake--true
                                 (alist-get 'report_spam features)))))
              out)))
    (when preview
      (let ((p (beeper-fake--present-preview chat))) (when p (push (cons 'preview p) out))))
    (nreverse out)))

;;;; WebSocket events

(defvar beeper-fake--ws-queues nil
  "Alist of a WebSocket to its frames not yet written, newest first.")

(defun beeper-fake--ws-send (client payload)
  "Send PAYLOAD, an alist, to CLIENT.
Frames sent together go out in one write, once the fake has done
what it is doing.  Emacs cannot turn off Nagle's algorithm, so a
second small write waits for the first to be acknowledged, which
the client delays by up to 40 ms."
  (let ((ws (beeper-fake--client-ws client)))
    (when (websocket-openp ws)
      (let ((frame (websocket-encode-frame
                    (make-websocket-frame
                     :opcode 'text :completep t
                     :payload (encode-coding-string (beeper-fake--json payload)
                                                    'raw-text))
                    nil))
            (queue (assq ws beeper-fake--ws-queues)))
        (if queue
            (push frame (cdr queue))
          (push (list ws frame) beeper-fake--ws-queues)
          (beeper-fake--schedule 0 (lambda () (beeper-fake--ws-flush ws))))))))

(defun beeper-fake--ws-flush (ws)
  "Write the frames queued for WS in one go."
  (let ((queue (assq ws beeper-fake--ws-queues)))
    (setq beeper-fake--ws-queues (delq queue beeper-fake--ws-queues))
    (when (websocket-openp ws)
      (process-send-string (websocket-conn ws)
                           (apply #'concat (reverse (cdr queue)))))))

(defun beeper-fake--subscribed-p (client chat-id)
  "Non-nil when CLIENT receives events for CHAT-ID."
  (let ((ids (beeper-fake--client-chat-ids client)))
    (or (equal ids '("*")) (member chat-id ids))))

(defun beeper-fake--normalize (object)
  "OBJECT with sorted keys and no timestamp or ts fields, for fingerprints."
  (cond ((vectorp object) (vconcat (mapcar #'beeper-fake--normalize object)))
        ((and (consp object) (consp (car object)) (symbolp (caar object)))
         (sort (cl-loop for (k . v) in object
                        unless (memq k '(timestamp ts))
                        collect (cons k (beeper-fake--normalize v)))
               (lambda (a b) (string< (car a) (car b)))))
        (t object)))

(defun beeper-fake--duplicate-p (type chat-id ids entries)
  "Non-nil when an identical event went out within the debounce window.
TYPE, CHAT-ID, IDS and ENTRIES describe the event."
  (let* ((key (beeper-fake--json
               (beeper-fake--normalize
                `((type . ,type) (chatID . ,chat-id)
                  (ids . ,(vconcat (sort (copy-sequence ids) #'string<)))
                  ,@(when entries `((entries . ,entries)))))))
         (now (float-time))
         (previous (gethash key beeper-fake--fingerprints)))
    (puthash key now beeper-fake--fingerprints)
    (and previous (< (- now previous) beeper-fake--dedupe-seconds))))

(defun beeper-fake--emit (type chat-id ids &optional entries)
  "Send a domain event TYPE for CHAT-ID with IDS and ENTRIES.
A repeat within `beeper-fake--dedupe-seconds' is dropped, but for
chat.upserted on a patched fake: the patch sends that itself, once
the chat is saved, past the server's debounce."
  (unless (and (not (and beeper-fake--patched (equal type "chat.upserted")))
               (beeper-fake--duplicate-p type chat-id ids entries))
    (let ((ts (beeper-fake--iso)))
      (dolist (client beeper-fake--clients)
        (when (beeper-fake--subscribed-p client chat-id)
          (beeper-fake--ws-send
           client `((type . ,type) (chatID . ,chat-id) (ids . ,(vconcat ids))
                    ,@(when entries `((entries . ,entries)))
                    (seq . ,(cl-incf (beeper-fake--client-seq client)))
                    (ts . ,ts))))))))

(defun beeper-fake--emit-message (msg &optional ids)
  "Send message.upserted for MSG with IDS, default its own ID."
  (let ((chat (gethash (alist-get 'chatID msg) beeper-fake--chats)))
    (when chat
      (beeper-fake--emit "message.upserted" (alist-get 'id chat)
                         (or ids (list (alist-get 'id msg)))
                         (vector (beeper-fake--present-message msg chat))))))

(defun beeper-fake--emit-chat (chat-id &optional type)
  "Send chat.upserted, or TYPE, for CHAT-ID."
  (beeper-fake--emit (or type "chat.upserted") chat-id (list chat-id)))

(defun beeper-fake--sync (chat-id save &optional then)
  "Handle one sync payload that changes CHAT-ID: SAVE saves the change.
THEN, if given, runs once it is saved, as the events the server
queues for after the write (RoomSyncContext.finalize sends them after
persistToDB).  A stock server sends chat.upserted first and saves
the change later (RoomSyncContext.upsert with syncImmediately), see
`beeper-fake--save-delay'; with the patch, chat.upserted comes once
the change is saved."
  (let ((fn (lambda () (funcall save) (when then (funcall then)))))
    (if beeper-fake--patched
        (progn (funcall fn) (beeper-fake--emit-chat chat-id))
      (beeper-fake--emit-chat chat-id)
      (push fn (alist-get chat-id beeper-fake--unsaved nil nil #'equal))
      (beeper-fake--schedule beeper-fake--save-delay
                             (lambda () (beeper-fake--save chat-id))))))

(defun beeper-fake--save (chat-id)
  "Save the changes to CHAT-ID announced so far, oldest first."
  (let ((fns (alist-get chat-id beeper-fake--unsaved nil nil #'equal)))
    (setq beeper-fake--unsaved
          (cl-remove chat-id beeper-fake--unsaved :key #'car :test #'equal))
    (mapc #'funcall (reverse fns))))

(defun beeper-fake--app-snapshot ()
  "The app state snapshot."
  (let* ((state (alist-get 'state beeper-fake--app))
         (e2ee (copy-tree (alist-get 'e2ee beeper-fake--app))))
    (unless (equal state "ready")
      (let ((verified (equal state "ready")))
        (beeper-fake--set e2ee 'verified (beeper-fake--bool verified))
        (beeper-fake--set e2ee 'keyBackup (beeper-fake--bool verified))
        (beeper-fake--set e2ee 'secrets
                          (cl-loop for (k . _) in (alist-get 'secrets e2ee)
                                   collect (cons k (beeper-fake--bool verified))))
        (when (equal state "needs-login")
          (dolist (k '(initialized secretStorage crossSigning firstSyncDone hasBackedUpRecoveryKey))
            (beeper-fake--set e2ee k :false))
          (beeper-fake--unset e2ee 'recoveryKeyGeneratedAt))))
    (when (equal state "needs-login")
      (setq beeper-fake--verification nil))
    `((state . ,state)
      ,@(unless (equal state "needs-login") `((matrix . ,(alist-get 'matrix beeper-fake--app))))
      (e2ee . ,e2ee)
      ,@(when beeper-fake--verification
          `((verification . ,(beeper-fake--present-verification)))))))

(defun beeper-fake--emit-app-state ()
  "Send app.state.updated to clients subscribed to app state."
  (let ((snapshot (beeper-fake--app-snapshot)) (ts (beeper-fake--iso)))
    (dolist (client beeper-fake--clients)
      (when (beeper-fake--client-app-state client)
        (beeper-fake--ws-send client `((type . "app.state.updated")
                                       (seq . ,(cl-incf (beeper-fake--client-seq client)))
                                       (ts . ,ts) (appState . ,snapshot)))))))

(defvar beeper-fake--accounts-push-delay 0.1
  "Seconds after an account change before the patched fake says so.
The server reloads its account list 100 ms after a bridge reports.")

(defvar beeper-fake--accounts-push-pending nil
  "Non-nil while an accounts.updated push is scheduled.")

(defun beeper-fake--accounts-changed ()
  "Note that an account changed: a patched fake pushes accounts.updated.
Changes within `beeper-fake--accounts-push-delay' go out as one."
  (when (and beeper-fake--patched (not beeper-fake--accounts-push-pending))
    (setq beeper-fake--accounts-push-pending t)
    (beeper-fake--schedule
     beeper-fake--accounts-push-delay
     (lambda ()
       (setq beeper-fake--accounts-push-pending nil)
       (let ((ts (beeper-fake--iso)))
         (dolist (client beeper-fake--clients)
           (when (beeper-fake--client-app-state client)
             (beeper-fake--ws-send
              client `((type . "accounts.updated")
                       (seq . ,(cl-incf (beeper-fake--client-seq client)))
                       (ts . ,ts))))))))))

(defun beeper-fake--ws-error (client code message &optional request-id)
  "Send CLIENT an error with CODE, MESSAGE and REQUEST-ID."
  (beeper-fake--ws-send client `((type . "error")
                                 ,@(when request-id `((requestID . ,request-id)))
                                 (code . ,code) (message . ,message))))

(defun beeper-fake--zod-type (value)
  "The zod type name of JSON VALUE."
  (cond ((eq value :null) "null")
        ((memq value '(t :false)) "boolean")
        ((stringp value) "string")
        ((numberp value) "number")
        ((vectorp value) "array")
        (t "object")))

(defun beeper-fake--subscription-issue (msg)
  "The first problem zod would report with subscriptions.set MSG, or nil."
  (let ((rid (assq 'requestID msg)) (ids (assq 'chatIDs msg)) (app (assq 'app msg))
        (unknown (cl-remove-if (lambda (k) (memq k '(type requestID chatIDs app)))
                               (mapcar #'car msg))))
    (cond ((and rid (not (stringp (cdr rid))))
           (format "Expected string, received %s" (beeper-fake--zod-type (cdr rid))))
          ((and ids (not (vectorp (cdr ids))))
           (format "Expected array, received %s" (beeper-fake--zod-type (cdr ids))))
          ((and ids (cl-find-if-not #'stringp (cdr ids)))
           (format "Expected string, received %s"
                   (beeper-fake--zod-type (cl-find-if-not #'stringp (cdr ids)))))
          ((and app (or (not (listp (cdr app))) (eq (cdr app) :null)))
           (format "Expected object, received %s" (beeper-fake--zod-type (cdr app))))
          ((and app (not (assq 'state (cdr app)))) "Required")
          ((and app (not (memq (alist-get 'state (cdr app)) '(t :false))))
           (format "Expected boolean, received %s"
                   (beeper-fake--zod-type (alist-get 'state (cdr app)))))
          ((and app (cl-remove 'state (mapcar #'car (cdr app))))
           (format "Unrecognized key(s) in object: %s"
                   (mapconcat (lambda (k) (format "'%s'" k))
                              (cl-remove 'state (mapcar #'car (cdr app))) ", ")))
          (unknown
           (format "Unrecognized key(s) in object: %s"
                   (mapconcat (lambda (k) (format "'%s'" k)) unknown ", ")))
          ((and ids (seq-contains-p (cdr ids) "*") (> (length (cdr ids)) 1))
           "chatIDs cannot combine '*' with specific IDs"))))

(defun beeper-fake--ws-on-message (ws frame)
  "Handle FRAME from the client on WS."
  (when-let* ((client (cl-find ws beeper-fake--clients :key #'beeper-fake--client-ws)))
    (let ((msg (condition-case nil
                   (beeper-fake--parse (websocket-frame-payload frame))
                 (error 'invalid))))
      (cond
       ((eq msg 'invalid) (beeper-fake--ws-error client "INVALID_PAYLOAD" "Invalid JSON payload"))
       ((not (and (consp msg) (assq 'type msg)))
        (beeper-fake--ws-error client "INVALID_PAYLOAD" "Payload must be an object with a type field"))
       ((not (equal (alist-get 'type msg) "subscriptions.set"))
        (beeper-fake--ws-error client "INVALID_COMMAND"
                               (format "Unsupported command type: %s"
                                       (let ((type (alist-get 'type msg)))
                                         (if (stringp type) type (beeper-fake--json type))))))
       ((beeper-fake--subscription-issue msg)
        (beeper-fake--ws-error client "INVALID_PAYLOAD" (beeper-fake--subscription-issue msg)
                               (let ((rid (alist-get 'requestID msg))) (and (stringp rid) rid))))
       (t
        (let* ((raw (mapcar #'string-trim (cl-remove-if-not #'stringp (alist-get 'chatIDs msg))))
               (ids (cl-remove "" raw :test #'equal))
               (ids (if (member "*" ids) '("*") (sort (delete-dups ids) #'string<)))
               (was (beeper-fake--client-app-state client))
               (app (beeper-fake--true (alist-get 'state (alist-get 'app msg))))
               (rid (alist-get 'requestID msg)))
          (setf (beeper-fake--client-chat-ids client) ids
                (beeper-fake--client-app-state client) app)
          (when (and app (not was))
            (beeper-fake--ws-send client `((type . "app.state.updated")
                                           (seq . ,(cl-incf (beeper-fake--client-seq client)))
                                           (ts . ,(beeper-fake--iso))
                                           (appState . ,(beeper-fake--app-snapshot)))))
          (beeper-fake--ws-send client `((type . "subscriptions.updated")
                                         ,@(when (and (stringp rid) (not (string-empty-p rid)))
                                             `((requestID . ,rid)))
                                         (chatIDs . ,(vconcat ids))
                                         (app (state . ,(beeper-fake--bool app)))))))))))

(defun beeper-fake--ws-on-close (ws)
  "Forget the client on WS."
  (setq beeper-fake--clients
        (cl-remove ws beeper-fake--clients :key #'beeper-fake--client-ws)))

(defun beeper-fake--ws-accept (proc request rest)
  "Turn PROC into a WebSocket for REQUEST; REST is input already read."
  (let* ((key (beeper-fake--header request "sec-websocket-key"))
         (ws (websocket-inner-create
              :conn proc :url (beeper-fake-url) :server-p t
              :server-conn beeper-fake--server
              :on-open #'ignore :on-message #'beeper-fake--ws-on-message
              :on-close #'beeper-fake--ws-on-close
              :on-error (lambda (_ws _type _err) nil)))
         (client (beeper-fake--make-client :ws ws)))
    (setq beeper-fake--connections (delq proc beeper-fake--connections))
    (setf (websocket-accept-string ws) (websocket-calculate-accept key))
    (process-put proc :websocket ws)
    (set-process-filter proc #'websocket-server-filter)
    (set-process-sentinel
     proc (lambda (process _change)
            (unless (process-live-p process)
              (beeper-fake--ws-on-close (process-get process :websocket)))))
    ;; The handshake goes out in one write with the frames that follow
    ;; it, as other frames do (see `beeper-fake--ws-send').
    (push (list ws (websocket-get-server-response ws nil nil))
          beeper-fake--ws-queues)
    (beeper-fake--schedule 0 (lambda () (beeper-fake--ws-flush ws)))
    (setf (websocket-ready-state ws) 'open)
    (push client beeper-fake--clients)
    (beeper-fake--ws-send client '((type . "ready") (version . 1) (chatIDs . [])))
    (when (> (length rest) 0) (websocket-server-filter proc rest))))

;;;; HTTP

(defun beeper-fake--err (status code message &optional details)
  "Signal an API error with STATUS, CODE, MESSAGE and DETAILS."
  (signal 'beeper-fake-error (list status code message details)))

(defun beeper-fake--tool-error (tool)
  "Signal the server's 500 for a failure inside TOOL."
  (beeper-fake--err 500 "TOOL_EXECUTION_ERROR" (format "Failed to execute tool: %s" tool) nil))

(defun beeper-fake--header (request name)
  "The value of header NAME, lower case, in REQUEST."
  (cdr (assoc name (plist-get request :headers))))

(defun beeper-fake--unhex (string)
  "Percent-decode STRING as UTF-8."
  (decode-coding-string (url-unhex-string string) 'utf-8))

(defun beeper-fake--parse-query (query)
  "Parse the query string QUERY into an alist of strings."
  (when (and query (not (string-empty-p query)))
    (cl-loop for part in (split-string query "&" t)
             for (k . v) = (let ((i (string-search "=" part)))
                             (if i (cons (substring part 0 i) (substring part (1+ i)))
                               (cons part "")))
             collect (cons (beeper-fake--unhex (string-replace "+" " " k))
                           (beeper-fake--unhex (string-replace "+" " " v))))))

(defun beeper-fake--query-input (query)
  "QUERY, an alist of strings, as read by the server's extended parser."
  (let ((out nil))
    (dolist (pair query)
      (let* ((name (car pair))
             (arrayp (string-match "\\`\\(.*\\)\\[[0-9]*\\]\\'" name))
             (key (intern (if arrayp (match-string 1 name) name)))
             (cell (assq key out)))
        (cond ((null cell) (push (cons key (if arrayp (vector (cdr pair)) (cdr pair))) out))
              ((vectorp (cdr cell)) (setcdr cell (vconcat (cdr cell) (vector (cdr pair)))))
              (t (setcdr cell (vector (cdr cell) (cdr pair)))))))
    (nreverse out)))

(defun beeper-fake--input (request)
  "The merged query, path parameters and body of REQUEST, an alist."
  (let ((out (copy-alist (beeper-fake--query-input (plist-get request :query)))))
    (dolist (pair (append (plist-get request :params)
                          (let ((body (plist-get request :body)))
                            (and (consp body) (consp (car body)) body))))
      (setf (alist-get (car pair) out) (cdr pair)))
    out))

(defconst beeper-fake--reasons
  '((200 . "OK") (204 . "No Content") (206 . "Partial Content") (302 . "Found")
    (400 . "Bad Request") (401 . "Unauthorized") (403 . "Forbidden") (404 . "Not Found")
    (409 . "Conflict") (410 . "Gone") (416 . "Range Not Satisfiable")
    (429 . "Too Many Requests") (500 . "Internal Server Error") (502 . "Bad Gateway")
    (504 . "Gateway Timeout"))
  "HTTP reason phrases.")

(defun beeper-fake--response-bytes (response)
  "RESPONSE as (HEAD . BODY), unibyte strings.
RESPONSE is a plist with :status, and :json, or :body and :headers;
:bare leaves out the API's own headers."
  (let* ((status (plist-get response :status))
         (json (plist-member response :json))
         (body (cond (json (beeper-fake--json (plist-get response :json)))
                     ((plist-get response :body))
                     (t "")))
         (headers
          (append
           (unless (plist-get response :bare)
             `(("X-Powered-By" . "Express")
               ("X-Beeper-Desktop-Version" . ,beeper-fake--server-version)))
           (when json '(("Content-Type" . "application/json; charset=utf-8")))
           (plist-get response :headers)
           (unless (eq status 204) `(("Content-Length" . ,(number-to-string (length body)))))
           `(("Date" . ,(format-time-string "%a, %d %b %Y %H:%M:%S GMT" nil t))
             ("Connection" . "keep-alive") ("Keep-Alive" . "timeout=360")))))
    (cons (encode-coding-string
           (concat (format "HTTP/1.1 %d %s\r\n" status
                           (or (alist-get status beeper-fake--reasons) "Unknown"))
                   (mapconcat (lambda (h) (format "%s: %s\r\n" (car h) (cdr h))) headers "")
                   "\r\n")
           'utf-8 t)
          body)))

(defvar beeper-fake--matrix-request nil
  "Non-nil while answering a Matrix proxy request, whose errors differ.")

(defconst beeper-fake--matrix-codes
  '((400 . "M_INVALID_PARAM") (401 . "M_UNKNOWN_TOKEN") (403 . "M_FORBIDDEN")
    (404 . "M_NOT_FOUND"))
  "Matrix error codes by status, as matrix-errors.ts maps them.")

(defun beeper-fake--error-response (status code message &optional details)
  "A response for an API error with STATUS, CODE, MESSAGE and DETAILS.
A Matrix proxy route answers {errcode, error} instead (sendMatrixError)."
  (list :status status
        :json (if beeper-fake--matrix-request
                  `((errcode . ,(if (and (stringp code) (string-prefix-p "M_" code))
                                    code
                                  (or (alist-get status beeper-fake--matrix-codes)
                                      "M_UNKNOWN")))
                    (error . ,message))
                `((message . ,message) (code . ,code)
                  ,@(when details `((details . ,details)))))))

(defvar beeper-fake--post-actions nil
  "During a request, actions to run after the response, (SECONDS . FN).")

(defvar beeper-fake--in-request nil "Non-nil while handling a request.")

(defun beeper-fake--after (seconds fn)
  "Run FN SECONDS after the current response is sent."
  (if beeper-fake--in-request
      (push (cons seconds fn) beeper-fake--post-actions)
    (beeper-fake--schedule seconds fn)))

(defun beeper-fake--schedule (seconds fn)
  "Run FN after SECONDS, cancelled by `beeper-fake-stop'."
  (let (timer)
    (setq timer (run-at-time seconds nil
                             (lambda ()
                               (setq beeper-fake--timers (delq timer beeper-fake--timers))
                               (when beeper-fake--server (funcall fn)))))
    (push timer beeper-fake--timers)))

(defun beeper-fake--send-response (proc response actions close)
  "Write RESPONSE to PROC, then schedule ACTIONS; CLOSE ends the connection."
  (when (process-live-p proc)
    (let ((bytes (beeper-fake--response-bytes response)))
      (process-send-string proc (concat (car bytes) (cdr bytes))))
    (when close (process-send-eof proc)))
  (dolist (action (reverse actions))
    (beeper-fake--schedule (car action) (cdr action))))

(defun beeper-fake--filter (proc data)
  "Accumulate DATA from PROC and handle complete requests."
  (process-put proc :beeper-fake-input (concat (process-get proc :beeper-fake-input) data))
  (catch 'wait
    (while (process-live-p proc)
      (let* ((input (process-get proc :beeper-fake-input))
             (end (string-search "\r\n\r\n" input)))
        (unless end (throw 'wait nil))
        (let* ((lines (split-string (substring input 0 end) "\r\n"))
               (start (+ end 4))
               (parts (split-string (car lines) " "))
               (headers (cl-loop for line in (cdr lines)
                                 for i = (string-search ":" line)
                                 when i collect (cons (downcase (substring line 0 i))
                                                      (string-trim (substring line (1+ i))))))
               (clen (string-to-number (or (cdr (assoc "content-length" headers)) "0")))
               (chunked (string-match-p "chunked" (or (cdr (assoc "transfer-encoding" headers)) "")))
               body rest)
          (if chunked
              (let ((decoded (beeper-fake--dechunk input start)))
                (unless decoded (throw 'wait nil))
                (setq body (car decoded) rest (cdr decoded)))
            (when (< (length input) (+ start clen))
              (when (and (equal (cdr (assoc "expect" headers)) "100-continue")
                         (not (process-get proc :beeper-fake-continued)))
                (process-put proc :beeper-fake-continued t)
                (process-send-string proc "HTTP/1.1 100 Continue\r\n\r\n"))
              (throw 'wait nil))
            (setq body (substring input start (+ start clen))
                  rest (substring input (+ start clen))))
          (process-put proc :beeper-fake-input rest)
          (process-put proc :beeper-fake-continued nil)
          (let* ((target (or (nth 1 parts) "/"))
                 (q (string-search "?" target))
                 (request (list :method (upcase (car parts))
                                :raw-path (if q (substring target 0 q) target)
                                :query (beeper-fake--parse-query (and q (substring target (1+ q))))
                                :headers headers :raw-body body)))
            (if (string-match-p "websocket" (downcase (or (cdr (assoc "upgrade" headers)) "")))
                (progn (beeper-fake--upgrade proc request rest)
                       (throw 'wait nil))
              (beeper-fake--handle proc request))))))))

(defun beeper-fake--dechunk (input start)
  "Decode a chunked body in INPUT from START: (BODY . REST), or nil."
  (let ((pos start) (chunks nil))
    (catch 'done
      (while t
        (let ((eol (string-search "\r\n" input pos)))
          (unless eol (throw 'done nil))
          (let ((size (string-to-number (substring input pos eol) 16)))
            (when (= size 0)
              (let ((end (string-search "\r\n\r\n" input eol)))
                (throw 'done (and end (cons (apply #'concat (nreverse chunks))
                                            (substring input (+ end 4)))))))
            (when (< (length input) (+ eol 2 size 2)) (throw 'done nil))
            (push (substring input (+ eol 2) (+ eol 2 size)) chunks)
            (setq pos (+ eol 2 size 2))))))))

(defun beeper-fake--token (request)
  "The access token sent with REQUEST, or nil."
  (let ((auth (beeper-fake--header request "authorization")))
    (if auth
        (and (string-prefix-p "Bearer " auth) (substring auth 7))
      (beeper-fake--header request "x-beeper-access-token"))))

(defun beeper-fake--auth-error (token)
  "Nil when TOKEN is valid, else (STATUS . MESSAGE)."
  (cond ((null token) '(401 . "Unauthorized: Invalid or missing token"))
        ((not (equal token beeper-fake--valid-token)) '(401 . "Invalid token"))))

(defun beeper-fake--upgrade (proc request rest)
  "Handle a WebSocket upgrade REQUEST on PROC with REST already read."
  (let* ((path (plist-get request :raw-path))
         (first (car (split-string path "/" t))))
    (cond ((not (member first (beeper-fake--segments))) (delete-process proc))
          ((not (equal path "/v1/ws"))
           (process-send-string proc "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n")
           (delete-process proc))
          (t
           (let ((err (beeper-fake--auth-error (beeper-fake--token request))))
             (if err
                 (progn
                   (process-send-string proc (format "HTTP/1.1 %d %s\r\nConnection: close\r\n\r\n"
                                                     (car err) (cdr err)))
                   (delete-process proc))
               (beeper-fake--ws-accept proc request rest)))))))

(defun beeper-fake--segments ()
  "First path segments routed to the API."
  (if beeper-fake--patched
      (cons "beeper-el" beeper-fake--connect-segments)
    beeper-fake--connect-segments))

(defun beeper-fake--record (request)
  "Log REQUEST for `beeper-fake-requests'."
  (push (list :method (plist-get request :method)
              :path (beeper-fake--unhex (plist-get request :raw-path))
              :query (plist-get request :query)
              :body (beeper-fake--public (plist-get request :body)))
        beeper-fake--requests))

(defun beeper-fake--parse-body (request)
  "REQUEST with its body parsed into :body."
  (let ((type (or (beeper-fake--header request "content-type") ""))
        (raw (plist-get request :raw-body)))
    (cond ((and (string-match-p "application/json" type) (> (length raw) 0))
           (plist-put request :body
                      (condition-case nil (beeper-fake--parse raw)
                        (error (plist-put request :body-error t) nil))))
          ((string-match-p "multipart/form-data" type)
           (plist-put request :body (beeper-fake--multipart raw type)))
          (t request))))

(defun beeper-fake--multipart (raw type)
  "Parse multipart body RAW with content TYPE into an alist of fields.
A file field's value is an alist of filename, contentType and content."
  (when (string-match "boundary=\"?\\([^\";]+\\)" type)
    (let ((delimiter (concat "--" (match-string 1 type))) (fields nil) (pos 0))
      (while (let ((start (string-search delimiter raw pos)))
               (when start
                 (let* ((after (+ start (length delimiter)))
                        (next (string-search (concat "\r\n" delimiter) raw after)))
                   (when (and next (string-prefix-p "\r\n" (substring raw after)))
                     (let* ((part (substring raw (+ after 2) next))
                            (sep (string-search "\r\n\r\n" part))
                            (head (and sep (substring part 0 sep)))
                            (content (and sep (substring part (+ sep 4)))))
                       (when (and head (string-match "name=\"\\([^\"]*\\)\"" head))
                         (let ((name (intern (match-string 1 head)))
                               (filename (and (string-match "filename=\"\\([^\"]*\\)\"" head)
                                              (decode-coding-string (match-string 1 head) 'utf-8)))
                               (ctype (and (string-match "[Cc]ontent-[Tt]ype: *\\([^\r\n]+\\)" head)
                                           (match-string 1 head))))
                           (push (cons name (if filename
                                                `((filename . ,filename)
                                                  (contentType . ,(or ctype "application/octet-stream"))
                                                  (size . ,(length content))
                                                  (_content . ,content))
                                              (decode-coding-string content 'utf-8)))
                                 fields))))
                     (setq pos next))))))
      (nreverse fields))))

(defun beeper-fake--route (method segments)
  "The route for METHOD and path SEGMENTS: (ROUTE . PARAMS), or nil."
  (cl-loop for route in (beeper-fake--routes)
           for pattern = (nth 1 route)
           when (and (equal (car route) method) (= (length pattern) (length segments)))
           do (let ((params nil) (ok t))
                (cl-mapc (lambda (p s)
                           (if (symbolp p) (push (cons p (beeper-fake--unhex s)) params)
                             (unless (equal p s) (setq ok nil))))
                         pattern segments)
                (when ok (cl-return (cons route (nreverse params)))))))

(defun beeper-fake--take-failure (request)
  "The injected failure matching REQUEST, consuming it, or nil."
  (let ((path (beeper-fake--unhex (plist-get request :raw-path))))
    (cl-loop for f in beeper-fake--failures
             when (and (string-equal (upcase (plist-get f :method)) (plist-get request :method))
                       (string-match-p (plist-get f :regexp) path))
             return (progn
                      (when (<= (cl-decf (plist-get f :count)) 0)
                        (setq beeper-fake--failures (delq f beeper-fake--failures)))
                      f))))

(defconst beeper-fake--failure-defaults
  '((400 "INVALID_INPUT" "Invalid input") (401 "unauthorized" "Invalid token")
    (403 "forbidden" "Forbidden") (404 "NOT_FOUND" "Not found")
    (409 "CONFLICT" "Conflict") (429 "RATE_LIMITED" "Too many requests")
    (500 "TOOL_EXECUTION_ERROR" "Failed to execute tool")
    (502 "invalid_bridge_response" "Bad gateway"))
  "Default code and message per injected status.")

(defun beeper-fake--handle (proc request)
  "Answer REQUEST on PROC."
  (let* ((request (beeper-fake--parse-body request))
         (segments (split-string (plist-get request :raw-path) "/" t))
         (beeper-fake--matrix-request (equal (car segments) "_matrix"))
         (close (equal (downcase (or (beeper-fake--header request "connection") "")) "close"))
         (beeper-fake--post-actions nil)
         (response nil))
    (beeper-fake--record request)
    (setq response
          (let ((beeper-fake--in-request t))
            (condition-case err
                (cond
                 ((and segments (not (member (car segments) (beeper-fake--segments))))
                  (list :status 200 :bare t))
                 (t
                  (let* ((match (beeper-fake--route (plist-get request :method) segments))
                         (route (car match)))
                    (if (null match)
                        (beeper-fake--error-response 404 "not_found" "Not found")
                      (let ((auth (nth 3 route)) failure)
                        (when (eq auth 'auth)
                          (let ((e (beeper-fake--auth-error (beeper-fake--token request))))
                            (when e (beeper-fake--err (car e) "unauthorized" (cdr e)))))
                        (cond
                         ((setq failure (beeper-fake--take-failure request))
                          (let ((d (alist-get (plist-get failure :status)
                                              beeper-fake--failure-defaults)))
                            (beeper-fake--error-response
                             (plist-get failure :status)
                             (or (plist-get failure :code) (car d) "UNKNOWN_ERROR")
                             (or (plist-get failure :message) (cadr d) "Injected failure")
                             (plist-get failure :details))))
                         ((plist-get request :body-error)
                          (beeper-fake--error-response
                           400 "UNKNOWN_ERROR" "Unexpected token in JSON at position 0"))
                         (t (funcall (nth 2 route)
                                     (plist-put request :params (cdr match))))))))))
              (beeper-fake-error
               (apply #'beeper-fake--error-response (cdr err)))
              (error
               (beeper-fake--error-response 500 "UNKNOWN_ERROR" (error-message-string err))))))
    (let ((actions beeper-fake--post-actions))
      (cond
       ((plist-get response :thunk)
        (beeper-fake--schedule
         (plist-get response :deferred)
         (lambda ()
           (let ((beeper-fake--post-actions nil))
             (let ((later (let ((beeper-fake--in-request t))
                            (condition-case err
                                (funcall (plist-get response :thunk))
                              (beeper-fake-error
                               (apply #'beeper-fake--error-response (cdr err)))))))
               (beeper-fake--send-response proc later beeper-fake--post-actions close))))))
       ((and (numberp beeper-fake--delay) (> beeper-fake--delay 0))
        (beeper-fake--schedule beeper-fake--delay
                               (lambda () (beeper-fake--send-response proc response actions close))))
       (t (beeper-fake--send-response proc response actions close))))))

(defun beeper-fake--ok (object)
  "A 200 response with OBJECT as JSON."
  (list :status 200 :json object))

(defun beeper-fake--no-content ()
  "A 204 response."
  (list :status 204))

;;;; Validation, in zod's words

(defvar beeper-fake--issues nil "Validation issues found so far.")

(defun beeper-fake--issue (&rest pairs)
  "Record a validation issue made of PAIRS, a plist turned alist."
  (push (cl-loop for (k v) on pairs by #'cddr collect (cons k v)) beeper-fake--issues))

(defun beeper-fake--raise-issues ()
  "Signal a 400 VALIDATION_ERROR when issues were recorded."
  (when beeper-fake--issues
    (beeper-fake--err 400 "VALIDATION_ERROR" "Invalid input"
                      `((issues . ,(vconcat (reverse beeper-fake--issues)))))))

(defmacro beeper-fake--validating (&rest body)
  "Run BODY, then signal any validation issues it recorded."
  (declare (indent 0) (debug t))
  `(let ((beeper-fake--issues nil))
     (prog1 (progn ,@body) (beeper-fake--raise-issues))))

(defun beeper-fake--type-issue (key expected cell)
  "Record that KEY should be EXPECTED; CELL is its input pair or nil."
  (let ((received (if cell (beeper-fake--zod-type (cdr cell)) "undefined")))
    (beeper-fake--issue 'code "invalid_type" 'expected expected 'received received
                        'path (vector (symbol-name key))
                        'message (if cell (format "Expected %s, received %s" expected received)
                                   "Required"))))

(cl-defun beeper-fake--v-string (input key &key required min nullable)
  "Validate string KEY of INPUT; REQUIRED, MIN length, NULLABLE."
  (let* ((cell (assq key input)) (v (cdr cell)))
    (cond ((null cell) (when required (beeper-fake--type-issue key "string" nil)) nil)
          ((and nullable (eq v :null)) :null)
          ((not (stringp v)) (beeper-fake--type-issue key "string" cell) nil)
          ((and min (< (length v) min))
           (beeper-fake--issue 'code "too_small" 'minimum min 'type "string" 'inclusive t
                               'exact :false
                               'message (format "String must contain at least %d character(s)" min)
                               'path (vector (symbol-name key)))
           nil)
          (t v))))

(cl-defun beeper-fake--v-bool (input key &key default query)
  "Validate boolean KEY of INPUT, with DEFAULT; QUERY accepts strings."
  (let* ((cell (assq key input)) (v (cdr cell)))
    (when (and query (stringp v))
      (setq v (pcase v ("true" t) ("false" :false) (_ v))))
    (cond ((null cell) default)
          ((memq v '(t :false)) (eq v t))
          (t (beeper-fake--type-issue key "boolean" (cons key v)) default))))

(cl-defun beeper-fake--v-int (input key &key min max default)
  "Validate integer KEY of INPUT, coerced, within MIN and MAX, or DEFAULT."
  (let* ((cell (assq key input)) (v (cdr cell)) (path (vector (symbol-name key))))
    (if (null cell) default
      (let ((n (cond ((numberp v) v)
                     ((and (stringp v) (string-match-p "\\`[ \t]*-?[0-9]*\\.?[0-9]+\\(e[0-9]+\\)?[ \t]*\\'" v))
                      (string-to-number v))
                     ((and (stringp v) (string-blank-p v)) 0)
                     (t nil))))
        (cond ((null n)
               (beeper-fake--issue 'code "invalid_type" 'expected "number" 'received "nan"
                                   'path path 'message "Expected number, received nan")
               default)
              ((/= n (truncate n))
               (beeper-fake--issue 'code "invalid_type" 'expected "integer" 'received "float"
                                   'message "Expected integer, received float" 'path path)
               default)
              ((and min (< n min))
               (beeper-fake--issue 'code "too_small" 'minimum min 'type "number" 'inclusive t
                                   'exact :false
                                   'message (format "Number must be greater than or equal to %d" min)
                                   'path path)
               default)
              ((and max (> n max))
               (beeper-fake--issue 'code "too_big" 'maximum max 'type "number" 'inclusive t
                                   'exact :false
                                   'message (format "Number must be less than or equal to %d" max)
                                   'path path)
               default)
              (t (truncate n)))))))

(cl-defun beeper-fake--v-enum (input key options &key required default)
  "Validate KEY of INPUT as one of OPTIONS; REQUIRED, or DEFAULT."
  (let* ((cell (assq key input)) (v (cdr cell)))
    (cond ((null cell)
           (when required
             (beeper-fake--issue 'expected (mapconcat (lambda (o) (format "'%s'" o)) options " | ")
                                 'received "undefined" 'code "invalid_type"
                                 'path (vector (symbol-name key)) 'message "Required"))
           default)
          ((member v options) v)
          (t (beeper-fake--issue
              'received (if (stringp v) v (beeper-fake--zod-type v))
              'code "invalid_enum_value" 'options (vconcat options)
              'path (vector (symbol-name key))
              'message (format "Invalid enum value. Expected %s, received '%s'"
                               (mapconcat (lambda (o) (format "'%s'" o)) options " | ")
                               (if (stringp v) v (beeper-fake--zod-type v))))
             default))))

(cl-defun beeper-fake--v-datetime (input key &key offset)
  "Validate ISO datetime KEY of INPUT; with OFFSET, accept a zone offset."
  (let ((v (beeper-fake--v-string input key)))
    (when v
      (if (string-match-p (concat "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}T[0-9]\\{2\\}:[0-9]\\{2\\}"
                                  "\\(:[0-9]\\{2\\}\\(\\.[0-9]+\\)?\\)?"
                                  (if offset "\\(Z\\|[+-][0-9]\\{2\\}:?[0-9]\\{2\\}\\)\\'" "Z\\'"))
                          v)
          v
        (beeper-fake--issue 'code "invalid_string" 'validation "datetime"
                            'message "Invalid datetime" 'path (vector (symbol-name key)))
        nil))))

(defun beeper-fake--v-strings (input key)
  "Validate KEY of INPUT as a string or array of strings; return a list."
  (let* ((cell (assq key input)) (v (cdr cell)))
    (cond ((null cell) nil)
          ((stringp v) (list v))
          ((and (vectorp v) (cl-every #'stringp v)) (append v nil))
          ((null v) nil)
          (t (beeper-fake--type-issue key "array" cell) nil))))

;;;; Text

(defun beeper-fake--escape (text)
  "TEXT with HTML special characters escaped, as the server escapes them."
  (replace-regexp-in-string
   "[&<>\"]" (lambda (c) (pcase c ("&" "&amp;") ("<" "&lt;") (">" "&gt;") ("\"" "&quot;")))
   text t t))

(defun beeper-fake--markdown (text)
  "TEXT, Markdown, as the stored HTML: escaped, with simple inline formatting."
  (let* ((plain (beeper-fake--escape text))
         (html plain))
    (setq html (replace-regexp-in-string "`\\([^`\n]+\\)`" "<code>\\1</code>" html))
    (setq html (replace-regexp-in-string "\\*\\*\\([^*\n]+\\)\\*\\*" "<strong>\\1</strong>" html))
    (setq html (replace-regexp-in-string "\\(?:^\\|\\W\\)\\(_\\([^_\n]+\\)_\\)" "<em>\\2</em>" html nil nil 1))
    (setq html (replace-regexp-in-string "\\*\\([^*\n]+\\)\\*" "<em>\\1</em>" html))
    (if (equal html plain) plain
      (string-replace "\n" "<br>" html))))

;;;; Message changes

(defun beeper-fake--append-message (chat msg)
  "Add MSG to the end of CHAT's history; a new message unarchives the chat.
Your own message reads the chat up to it (the server's implicit read
receipt, EventSyncContext.markImplicitReadReceipt)."
  (let ((id (alist-get 'id chat)))
    (puthash id (append (beeper-fake--chat-messages id) (list msg)) beeper-fake--messages)
    (when (beeper-fake--true (alist-get 'isArchived chat))
      (beeper-fake--set chat 'isArchived :false))
    (when (beeper-fake--true (alist-get 'isSender msg))
      (beeper-fake--read-to chat msg (beeper-fake--iso)))
    msg))

(defun beeper-fake--next-sort-key (chat)
  "The sort key for a new message in CHAT."
  (let ((last (car (last (beeper-fake--chat-messages (alist-get 'id chat))))))
    (number-to-string (if last (1+ (beeper-fake--sk last)) 1001))))

(cl-defun beeper-fake--new-message (chat &key sender text type attachments reply mentions
                                         own send-status)
  "A new message record in CHAT from SENDER with TEXT and TYPE.
ATTACHMENTS, REPLY (a message ID), MENTIONS, OWN and SEND-STATUS
fill the rest."
  (let ((msg (copy-tree `((id . ,(number-to-string (prog1 beeper-fake--next-id (cl-incf beeper-fake--next-id))))
               (chatID . ,(alist-get 'id chat))
               (accountID . ,(alist-get 'accountID chat))
               (senderID . ,sender)
               (timestamp . ,(beeper-fake--iso))
               (sortKey . ,(beeper-fake--next-sort-key chat))
               (type . ,type)))))
    (when text (beeper-fake--set msg 'text text))
    (beeper-fake--set msg 'isSender (beeper-fake--bool own))
    (when send-status (beeper-fake--set msg 'sendStatus send-status))
    (beeper-fake--set msg 'isDeleted :false)
    (when reply (beeper-fake--set msg 'linkedMessageID reply))
    (beeper-fake--set msg 'mentions (vconcat mentions))
    (when attachments (beeper-fake--set msg 'attachments (vconcat attachments)))
    (beeper-fake--set msg '_eventID (beeper-fake--event-id))
    msg))

(defun beeper-fake--attachment-type (mime)
  "The attachment and message types for MIME."
  (cond ((string-prefix-p "image/" mime) '("img" . "IMAGE"))
        ((string-prefix-p "video/" mime) '("video" . "VIDEO"))
        ((string-prefix-p "audio/" mime) '("audio" . "AUDIO"))
        (t '("unknown" . "FILE"))))

(defun beeper-fake--mime-for (file)
  "A MIME type guessed from FILE's extension."
  (pcase (downcase (or (file-name-extension file) ""))
    ((or "jpg" "jpeg") "image/jpeg") ("png" "image/png") ("gif" "image/gif") ("webp" "image/webp")
    ("mp4" "video/mp4") ("webm" "video/webm") ("ogg" "audio/ogg") ("mp3" "audio/mpeg")
    ("m4a" "audio/mp4") ("pdf" "application/pdf") ("zip" "application/zip") ("txt" "text/plain")
    ("json" "application/json") (_ "application/octet-stream")))

;;;; Handlers: info, accounts, labels, contacts

(defun beeper-fake--h-info (_request)
  "GET /v1/info."
  (let ((base (beeper-fake-url)))
    (beeper-fake--ok
     `((app (name . "Beeper") (version . ,beeper-fake--server-version)
            (bundle_id . "com.automattic.beeper.desktop"))
       (platform (os . "linux") (arch . "x64") (release . "v22.20.0"))
       (server (status . "running") (base_url . ,base) (port . ,beeper-fake--port)
               (hostname . "127.0.0.1") (remote_access . :false) (mcp_enabled . t))
       (endpoints (oauth (authorization_endpoint . ,(concat base "/oauth/authorize"))
                         (token_endpoint . ,(concat base "/oauth/token"))
                         (introspection_endpoint . ,(concat base "/oauth/introspect"))
                         (userinfo_endpoint . ,(concat base "/oauth/userinfo"))
                         (revocation_endpoint . ,(concat base "/oauth/revoke"))
                         (registration_endpoint . ,(concat base "/oauth/register")))
                  (spec . ,(concat base "/v1/spec"))
                  (mcp . ,(concat base "/v0/mcp"))
                  (ws_events . ,(concat base "/v1/ws")))))))

(defun beeper-fake--h-root (_request)
  "GET /."
  (list :status 302 :headers '(("Location" . "/v1/info") ("Content-Type" . "text/plain; charset=utf-8"))
        :body "Found. Redirecting to /v1/info"))

(defun beeper-fake--h-accounts (_request)
  "GET /v1/accounts."
  (beeper-fake--ok (vconcat beeper-fake--accounts)))

(defun beeper-fake--h-account (request)
  "Answer GET /v1/accounts/{accountID} for REQUEST."
  (or (let ((a (beeper-fake--account (alist-get 'accountID (plist-get request :params)))))
        (and a (beeper-fake--ok a)))
      (beeper-fake--err 404 "NOT_FOUND" "Account not found")))

(defun beeper-fake--h-labels (_request)
  "GET /v1/labels."
  (beeper-fake--ok (vconcat (sort (copy-sequence beeper-fake--labels)
                                  (lambda (a b) (string< (alist-get 'name a) (alist-get 'name b)))))))

(defun beeper-fake--contact-match-p (user query)
  "Non-nil when USER matches QUERY."
  (let ((q (downcase (string-remove-prefix "@" query))))
    (cl-some (lambda (k) (let ((v (alist-get k user)))
                           (and (stringp v) (string-search q (downcase v)))))
             '(fullName username phoneNumber email id))))

(defun beeper-fake--h-contacts (request)
  "Answer GET /v1/accounts/{accountID}/contacts for REQUEST."
  (let* ((input (beeper-fake--input request))
         (query (beeper-fake--validating
                  (beeper-fake--v-string input 'query :required t :min 1)))
         (users (cdr (assoc (alist-get 'accountID input) beeper-fake--contacts))))
    (beeper-fake--ok `((items . ,(vconcat (cl-remove-if-not
                                           (lambda (u) (beeper-fake--contact-match-p u query))
                                           users)))))))

(defun beeper-fake--h-contacts-list (request)
  "Answer GET /v1/accounts/{accountID}/contacts/list for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (list (beeper-fake--v-int input 'limit :min 1 :max 200 :default 50)
                       (beeper-fake--v-string input 'query :min 1)
                       (beeper-fake--v-string input 'cursor)
                       (beeper-fake--v-enum input 'direction '("after" "before") :default "before"))))
         (limit (nth 0 args)) (query (nth 1 args)) (cursor (nth 2 args))
         (users (sort (cl-remove-if-not
                       (lambda (u) (or (null query) (beeper-fake--contact-match-p u query)))
                       (copy-sequence (cdr (assoc (alist-get 'accountID input) beeper-fake--contacts))))
                      (lambda (a b) (string< (or (alist-get 'fullName a) "")
                                             (or (alist-get 'fullName b) "")))))
         (start (if cursor (string-to-number cursor) 0))
         (start (if (equal (nth 3 args) "after") (max 0 (- start limit)) start))
         (page (seq-take (nthcdr start users) limit)))
    (beeper-fake--ok `((items . ,(vconcat page))
                       (hasMore . ,(beeper-fake--bool (> (length users) (+ start (length page)))))
                       (oldestCursor . ,(if page (number-to-string (+ start (length page))) :null))
                       (newestCursor . ,(if page (number-to-string start) :null))))))

;;;; Handlers: chats

(defun beeper-fake--chat-cursor (chat)
  "CHAT's chat list cursor."
  (format "%d:%s" (beeper-fake--activity-ms chat) (alist-get 'localChatID chat)))

(defun beeper-fake--chat-key< (a b)
  "Non-nil when chat A lists before B: newer activity, then higher row ID."
  (let ((ta (beeper-fake--activity-ms a)) (tb (beeper-fake--activity-ms b)))
    (if (/= ta tb) (> ta tb)
      (> (string-to-number (alist-get 'localChatID a))
         (string-to-number (alist-get 'localChatID b))))))

(defun beeper-fake--sorted-chats ()
  "All chats in chat list order."
  (sort (hash-table-values beeper-fake--chats) #'beeper-fake--chat-key<))

(defun beeper-fake--listed-chat-p (chat accounts)
  "Non-nil when the chat list shows CHAT, with ACCOUNTS, if any, selected.
A member of a merged chat is never listed.  A merged chat is listed
when one of its members present is on a selected account, so one
with no members on this device is not."
  (cond ((beeper-fake--union-of (alist-get 'id chat)) nil)
        ((beeper-fake--union-p chat)
         (cl-some (lambda (m) (or (null accounts) (member (alist-get 'accountID m) accounts)))
                  (beeper-fake--member-chats chat)))
        (t (or (null accounts) (member (alist-get 'accountID chat) accounts)))))

(defun beeper-fake--h-list-chats (request)
  "Answer GET /v1/chats for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (list (beeper-fake--v-string input 'cursor)
                       (beeper-fake--v-enum input 'direction '("after" "before") :default "before")
                       (beeper-fake--v-int input 'limit :min 1 :max 200 :default 25)
                       (beeper-fake--v-strings input 'accountIDs))))
         (cursor (nth 0 args)) (after (equal (nth 1 args) "after")) (limit (nth 2 args))
         (accounts (cl-remove-if #'string-blank-p (nth 3 args)))
         (keyset (and cursor
                      (cond ((string-match "\\`\\(-?[0-9]+\\):\\(-?[0-9]+\\)\\'" cursor)
                             (cons (string-to-number (match-string 1 cursor))
                                   (string-to-number (match-string 2 cursor))))
                            ((string-match-p "\\`-?[0-9]+\\'" cursor)
                             (cons (string-to-number cursor) (if after 1.0e+INF -1.0e+INF))))))
         (chats (cl-remove-if-not
                 (lambda (c) (beeper-fake--listed-chat-p c accounts))
                 (beeper-fake--sorted-chats))))
    (if (and cursor (null keyset))
        (beeper-fake--ok `((items . []) (hasMore . :false) (oldestCursor . ,cursor)
                           (newestCursor . ,cursor)))
      (when keyset
        (setq chats (cl-remove-if-not
                     (lambda (c)
                       (let ((ts (beeper-fake--activity-ms c))
                             (id (string-to-number (alist-get 'localChatID c))))
                         (if after
                             (or (> ts (car keyset)) (and (= ts (car keyset)) (> id (cdr keyset))))
                           (or (< ts (car keyset)) (and (= ts (car keyset)) (< id (cdr keyset)))))))
                     chats)))
      (let ((page (seq-take chats limit)))
        (beeper-fake--ok
         `((items . ,(vconcat (mapcar (lambda (c) (beeper-fake--present-chat
                                                   c :preview t :max-participants 20))
                                      page)))
           (hasMore . ,(beeper-fake--bool (= (length page) limit)))
           (oldestCursor . ,(if page (beeper-fake--chat-cursor (car (last page))) (or cursor :null)))
           (newestCursor . ,(if page (beeper-fake--chat-cursor (car page)) (or cursor :null)))))))))

(defun beeper-fake--visibility-ok-p (chat)
  "Non-nil when CHAT is in the primary inbox by its account's default rule."
  (let* ((account (beeper-fake--account (alist-get 'accountID chat)))
         (type (alist-get 'type (alist-get 'bridge account))))
    (or (not (member type '("discordgo" "slackgo")))
        (not (equal (alist-get 'type chat) "group")))))

(defun beeper-fake--title-hits (chat query)
  "How many words of QUERY match CHAT's title or network."
  (let ((hay (downcase (concat (or (beeper-fake--title chat) "") " "
                               (beeper-fake--network chat)))))
    (cl-count-if (lambda (w) (string-search w hay)) (split-string (downcase query) "[ \t]+" t))))

(defun beeper-fake--participant-match-p (chat query)
  "Non-nil when a participant of CHAT matches QUERY.
As the server indexes them (computeSearchThreadFields): full name,
nickname, user name and email as served, and the phone number's
digits, which a query of a phone number's characters matches by its
digits."
  (let* ((q (downcase query))
         (digits (and (string-match-p "\\`[-+0-9 ().]*[0-9][-+0-9 ().]*\\'" q)
                      (replace-regexp-in-string "[^0-9]" "" q))))
    (cl-some (lambda (p)
               (and (not (beeper-fake--true (alist-get 'isSelf p)))
                    (let ((ids (beeper-fake--identifiers p chat)))
                      (or (cl-some (lambda (v) (and (stringp v) (string-search q (downcase v))))
                                   (list (beeper-fake--val (alist-get 'fullName p))
                                         (beeper-fake--val (alist-get 'nickname p))
                                         (alist-get 'username ids) (alist-get 'email ids)))
                          (let ((phone (alist-get 'phoneNumber ids)))
                            (and digits phone
                                 (string-search digits (replace-regexp-in-string
                                                        "[^0-9]" "" phone))))))))
             (beeper-fake--active-participants chat))))

(defun beeper-fake--search-chats (input)
  "Search chats per INPUT; return the paginated result."
  (let* ((args (beeper-fake--validating
                 (list (beeper-fake--v-string input 'cursor)
                       (beeper-fake--v-enum input 'direction '("after" "before") :default "before")
                       (beeper-fake--v-enum input 'inbox '("primary" "low-priority" "archive"))
                       (beeper-fake--v-string input 'labelID)
                       (beeper-fake--v-bool input 'unreadOnly :query t)
                       (beeper-fake--v-int input 'limit :min 1 :max 200 :default 50)
                       (beeper-fake--v-enum input 'type '("single" "group" "any") :default "any")
                       (let ((q (alist-get 'query input)))
                         (when (stringp q) (setf (alist-get 'query input) (string-trim q)))
                         (beeper-fake--v-string input 'query :min 1))
                       (beeper-fake--v-enum input 'scope '("titles" "participants") :default "titles")
                       (beeper-fake--v-datetime input 'lastActivityBefore)
                       (beeper-fake--v-datetime input 'lastActivityAfter)
                       (beeper-fake--v-strings input 'accountIDs)
                       (beeper-fake--v-bool input 'includeMuted :query t :default t))))
         (cursor (nth 0 args)) (after (equal (nth 1 args) "after")) (inbox (nth 2 args))
         (label (nth 3 args)) (unread-only (nth 4 args)) (limit (nth 5 args)) (type (nth 6 args))
         (query (nth 7 args)) (participants (equal (nth 8 args) "participants"))
         (before-ms (and (nth 9 args) (beeper-fake--ms (nth 9 args))))
         (after-ms (and (nth 10 args) (beeper-fake--ms (nth 10 args))))
         (accounts (nth 11 args)) (include-muted (nth 12 args))
         (titles (and query (not participants)))
         (candidates nil)
         (entries nil))
    ;; One row per person: a member's match stands for its merged chat,
    ;; with the best hits of its members; with an account filter, a
    ;; merged chat comes only through a member on a selected account.
    (let ((unions nil))
      (dolist (chat (hash-table-values beeper-fake--chats))
        (let ((hits (cond ((null query) 0)
                          (participants (if (beeper-fake--participant-match-p chat query) 1 0))
                          (t (beeper-fake--title-hits chat query))))
              (union (beeper-fake--union-of (alist-get 'id chat)))
              (account-ok (or (null accounts) (member (alist-get 'accountID chat) accounts))))
          (when (or (null query) (> hits 0))
            (cond ((beeper-fake--union-p chat) (when (null accounts) (setq union chat)))
                  ((null union) (when account-ok (push (cons chat hits) candidates)))
                  ((not account-ok) (setq union nil)))
            (when union
              (let ((cell (assq union unions)))
                (if cell (setcdr cell (max (cdr cell) hits))
                  (push (cons union hits) unions)))))))
      (setq candidates (append candidates unions)))
    (pcase-dolist (`(,chat . ,hits) candidates)
      (let ((ts (beeper-fake--activity-ms chat)))
        (when (and (or (equal type "any") (equal type (alist-get 'type chat)))
                   (or (not unread-only) (> (car (beeper-fake--unread-counts chat)) 0))
                   (or (null label) (cl-find label (alist-get 'labels chat)
                                             :key (lambda (l) (alist-get 'id l)) :test #'equal))
                   (or include-muted (not (beeper-fake--true (alist-get 'isMuted chat))))
                   (or (null before-ms) (< ts before-ms))
                   (or (null after-ms) (> ts after-ms))
                   (pcase inbox
                     ("primary" (and (not (beeper-fake--archived-p chat))
                                     (not (beeper-fake--true (alist-get 'isLowPriority chat)))
                                     (beeper-fake--visibility-ok-p chat)))
                     ("low-priority" (beeper-fake--true (alist-get 'isLowPriority chat)))
                     ("archive" (beeper-fake--archived-p chat))
                     (_ t)))
          (push (list chat (if titles `((score . ,hits) (ts . ,ts) (id . ,(alist-get 'id chat)))
                             `((ts . ,ts) (id . ,(alist-get 'id chat)))))
                entries))))
    (let* ((cmp (lambda (a b)
                  (let ((sa (or (alist-get 'score a) 0)) (sb (or (alist-get 'score b) 0)))
                    (cond ((/= sa sb) (> sa sb))
                          ((/= (alist-get 'ts a) (alist-get 'ts b)) (> (alist-get 'ts a) (alist-get 'ts b)))
                          (t (string< (alist-get 'id a) (alist-get 'id b)))))))
           (sorted (sort entries (lambda (x y) (funcall cmp (cadr x) (cadr y)))))
           (key (and cursor (ignore-errors (beeper-fake--parse (base64-decode-string cursor)))))
           (eligible (if (consp key)
                         (cl-remove-if-not (lambda (e) (if after (funcall cmp (cadr e) key)
                                                         (funcall cmp key (cadr e))))
                                           sorted)
                       sorted))
           (page (seq-take eligible limit))
           (enc (lambda (k) (base64-encode-string (beeper-fake--json k) t))))
      `((items . ,(vconcat (mapcar (lambda (e) (beeper-fake--present-chat (car e) :max-participants 20))
                                   page)))
        (hasMore . ,(beeper-fake--bool (> (length eligible) limit)))
        (oldestCursor . ,(if page (funcall enc (cadr (car (last page)))) :null))
        (newestCursor . ,(if page (funcall enc (cadr (car page))) :null))))))

(defun beeper-fake--h-search-chats (request)
  "Answer GET /v1/chats/search for REQUEST."
  (beeper-fake--ok (beeper-fake--search-chats (beeper-fake--input request))))

(defun beeper-fake--h-get-chat (request)
  "Answer GET /v1/chats/{chatID} for REQUEST.
Changes to the chat announced but not saved are saved just after the
answer, see `beeper-fake--save-delay'."
  (let* ((input (beeper-fake--input request))
         (max (beeper-fake--validating
                (beeper-fake--v-int input 'maxParticipantCount :min -1 :max 500 :default 100)))
         (chat (beeper-fake--require-chat (alist-get 'chatID input)))
         (id (alist-get 'id chat)))
    (when (assoc id beeper-fake--unsaved)
      (beeper-fake--after 0 (lambda () (beeper-fake--save id))))
    (beeper-fake--ok (beeper-fake--present-chat chat :max-participants max))))

(defun beeper-fake--chat-response (chat)
  "CHAT as the write routes return it."
  (beeper-fake--ok (beeper-fake--present-chat chat :max-participants 100)))

(defun beeper-fake--h-patch-chat (request)
  "Answer PATCH /v1/chats/{chatID} for REQUEST."
  (let* ((input (beeper-fake--input request))
         (values (beeper-fake--validating
                   (dolist (k '(isArchived isLowPriority isPinned isMuted))
                     (beeper-fake--v-bool input k))
                   (dolist (k '(title description imgURL))
                     (beeper-fake--v-string input k :nullable t))
                   (let ((cell (assq 'messageExpirySeconds input)))
                     (when (and cell (not (eq (cdr cell) :null)))
                       (beeper-fake--v-int input 'messageExpirySeconds :min 0)))
                   (let ((cell (assq 'draft input)))
                     (when (and cell (not (eq (cdr cell) :null)))
                       (if (not (consp (cdr cell)))
                           (beeper-fake--type-issue 'draft "object" cell)
                         (unless (stringp (alist-get 'text (cdr cell)))
                           (beeper-fake--issue 'code "invalid_type" 'expected "string"
                                               'received (if (assq 'text (cdr cell)) "object" "undefined")
                                               'path ["draft" "text"] 'message "Required")))))
                   input))
         (chat (beeper-fake--require-chat (alist-get 'chatID values)))
         (id (alist-get 'id chat))
         (draft-cell (assq 'draft values))
         (new-draft nil))
    (when draft-cell
      (let* ((current (beeper-fake--val (alist-get 'draft chat)))
             (text (and (consp (cdr draft-cell)) (alist-get 'text (cdr draft-cell))))
             (has-content (and (stringp text) (not (string-empty-p text)))))
        (when (and has-content current)
          (beeper-fake--err 409 "DRAFT_NOT_EMPTY"
                            "Cannot overwrite a non-empty draft. Clear the draft first by setting draft to null or draft.text to an empty string."))
        (setq new-draft (if has-content
                            `((text . ,(mapconcat (lambda (line) (format "<p>%s</p>" (beeper-fake--markdown line)))
                                                  (split-string text "\n") "")))
                          :null))
        (beeper-fake--set chat 'draft new-draft)))
    (dolist (k '(isArchived isPinned isMuted isLowPriority))
      (when (assq k values)
        (beeper-fake--set chat k (beeper-fake--bool (beeper-fake--true (alist-get k values))))))
    (let ((response (beeper-fake--present-chat chat :max-participants 100))
          (late (cl-loop for k in (if (beeper-fake--union-p chat)
                                      ;; Room state for a union is lost (see the header).
                                      '(messageExpirySeconds)
                                    '(title description imgURL messageExpirySeconds))
                         when (assq k values) collect (assq k values))))
      (when draft-cell (setf (alist-get 'draft response) new-draft))
      (beeper-fake--after beeper-fake--echo-delay
                          (lambda ()
                            (dolist (cell late) (beeper-fake--set chat (car cell) (cdr cell)))
                            (when (or late (cl-some (lambda (k) (assq k values))
                                                    '(isArchived isPinned isMuted isLowPriority)))
                              (beeper-fake--emit-chat id))))
      (beeper-fake--ok response))))

(defun beeper-fake--h-archive (request)
  "Answer POST /v1/chats/{chatID}/archive for REQUEST."
  (let* ((input (beeper-fake--input request))
         (archived (beeper-fake--validating (beeper-fake--v-bool input 'archived :default t)))
         (chat (beeper-fake--require-chat (alist-get 'chatID input))))
    (beeper-fake--set chat 'isArchived (beeper-fake--bool archived))
    (beeper-fake--after beeper-fake--echo-delay
                        (lambda () (beeper-fake--emit-chat (alist-get 'id chat))))
    (beeper-fake--no-content)))

(defun beeper-fake--h-reminders (request)
  "Answer POST and DELETE /v1/chats/{chatID}/reminders for REQUEST."
  (let* ((input (beeper-fake--input request))
         (chat (beeper-fake--require-chat (alist-get 'chatID input))))
    (if (equal (plist-get request :method) "DELETE")
        (beeper-fake--set chat 'reminder :null)
      (let ((reminder (alist-get 'reminder input)))
        (beeper-fake--validating
          (if (not (consp reminder))
              (beeper-fake--type-issue 'reminder "object" (assq 'reminder input))
            (unless (beeper-fake--v-datetime reminder 'remindAt :offset t)
              (unless (assq 'remindAt reminder) (beeper-fake--type-issue 'remindAt "string" nil)))))
        (beeper-fake--set chat 'reminder
                          `((remindAt . ,(beeper-fake--iso (beeper-fake--ms (alist-get 'remindAt reminder))))
                            (dismissOnIncomingMessage
                             . ,(beeper-fake--bool (beeper-fake--true
                                                    (alist-get 'dismissOnIncomingMessage reminder))))))))
    (beeper-fake--after beeper-fake--echo-delay
                        (lambda () (beeper-fake--emit-chat (alist-get 'id chat))))
    (beeper-fake--no-content)))

(defun beeper-fake--h-read (request)
  "Answer POST /v1/chats/{chatID}/read for REQUEST."
  (let* ((input (beeper-fake--input request))
         (message-id (beeper-fake--validating (beeper-fake--v-string input 'messageID)))
         (chat (beeper-fake--require-chat (alist-get 'chatID input)))
         (id (alist-get 'id chat))
         (msg (if (and message-id (beeper-fake--member-chats chat))
                  ;; The receipt goes to the merged chat's own room, which
                  ;; holds no messages: no member is marked read.
                  (beeper-fake--find-message
                   (alist-get 'id (beeper-fake--message-chat chat message-id)) message-id)
                (if message-id
                    (or (beeper-fake--find-message id message-id t)
                        (beeper-fake--tool-error 'markChatRead))
                  (or (car (last (beeper-fake--chat-messages id)))
                      (beeper-fake--err 404 "NOT_FOUND"
                                        "Cannot mark chat read because no messages were found")))))
         (own (equal (alist-get 'chatID msg) id))
         (receipt (lambda ()
                    (let ((old (or (beeper-fake--last-read chat) most-negative-fixnum)))
                      (when (and own (> (beeper-fake--sk msg) old))
                        (beeper-fake--read-to chat msg (beeper-fake--iso))))))
         (seen (lambda ()
                 (when own
                   (beeper-fake--emit-message msg (list (alist-get '_eventID msg))))))
         (unmark (lambda () (beeper-fake--set chat 'isMarkedUnread :false))))
    (if beeper-fake--patched
        (beeper-fake--answer-when-saved
         chat (lambda ()
                (beeper-fake--sync id (lambda () (funcall receipt) (funcall unmark))
                                   seen)))
      (beeper-fake--after beeper-fake--echo-delay
                          (lambda ()
                            (beeper-fake--sync id receipt seen)
                            (beeper-fake--sync id unmark)))
      (beeper-fake--chat-response chat))))

(defun beeper-fake--h-unread (request)
  "Answer POST /v1/chats/{chatID}/unread for REQUEST."
  (let* ((input (beeper-fake--input request))
         (_ (beeper-fake--validating (beeper-fake--v-string input 'messageID)))
         (chat (beeper-fake--require-chat (alist-get 'chatID input)))
         (id (alist-get 'id chat))
         (mark (lambda () (beeper-fake--set chat 'isMarkedUnread t))))
    (if beeper-fake--patched
        (beeper-fake--answer-when-saved
         chat (lambda () (beeper-fake--sync id mark)))
      (beeper-fake--after beeper-fake--echo-delay
                          (lambda () (beeper-fake--sync id mark)))
      (beeper-fake--chat-response chat))))

(defun beeper-fake--answer-when-saved (chat echo &optional answer)
  "Run ECHO after the echo delay, then answer with CHAT as saved.
This is a patched server's read, unread and merge/name: the answer
waits for the sync that saves the change.  ANSWER, if given, makes
the JSON from the chat as served."
  (beeper-fake--schedule beeper-fake--echo-delay echo)
  (list :deferred (* 2 beeper-fake--echo-delay)
        :thunk (lambda ()
                 (let ((served (beeper-fake--present-chat chat :max-participants 100)))
                   (beeper-fake--ok (if answer (funcall answer served) served))))))

(defun beeper-fake--h-notify-anyway (request)
  "Answer POST /v1/chats/{chatID}/notify-anyway for REQUEST."
  (beeper-fake--chat-response
   (beeper-fake--require-chat (alist-get 'chatID (beeper-fake--input request)))))

;;;; Handlers: messages

(defun beeper-fake--listed-p (msg)
  "Non-nil when MSG appears in message lists."
  (not (equal (alist-get '_type msg) "HIDDEN")))

(defun beeper-fake--h-list-messages (request)
  "Answer GET /v1/chats/{chatID}/messages for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (list (beeper-fake--v-string input 'cursor)
                       (beeper-fake--v-enum input 'direction '("after" "before") :default "before"))))
         (chat (beeper-fake--require-chat (alist-get 'chatID input)))
         (cursor (car args)) (after (equal (cadr args) "after")))
    (if (beeper-fake--member-chats chat)
        (beeper-fake--ok (beeper-fake--merged-messages chat cursor after))
      (beeper-fake--list-messages chat cursor after))))

(defun beeper-fake--list-messages (chat cursor after)
  "The page of CHAT's messages at CURSOR, newer when AFTER.
A newer page is the 20 just after CURSOR, with no backfill
\(RoomMessageRepository.getRoomMessages, BridgedPlatformAPI.getMessages)."
  (let* ((bound (and cursor (string-to-number cursor)))
         (listed (cl-remove-if-not #'beeper-fake--listed-p
                                   (beeper-fake--chat-messages (alist-get 'id chat))))
         (forward (and after bound))
         (rows (if forward
                   (reverse (seq-take (cl-remove-if-not
                                       (lambda (m) (> (beeper-fake--sk m) bound))
                                       listed)
                                      20))
                 (seq-take (cl-remove-if-not
                            (lambda (m) (or (null bound) (< (beeper-fake--sk m) bound)))
                            (reverse listed))
                           20)))
         (full (beeper-fake--true (alist-get '_fullyPaginated chat)))
         (has-more (cond ((>= (length rows) 20) t)
                         ((or forward (and after rows)) nil)
                         (t (not full)))))
    (beeper-fake--ok
     `((items . ,(vconcat (mapcar (lambda (m) (beeper-fake--present-message m chat)) rows)))
       (hasMore . ,(beeper-fake--bool has-more))
       (oldestCursor . ,(if rows (alist-get 'sortKey (car (last rows))) :null))
       (newestCursor . ,(if rows (alist-get 'sortKey (car rows)) :null))))))

(defun beeper-fake--h-get-message (request)
  "Answer GET /v1/chats/{chatID}/messages/{messageID} for REQUEST."
  (let* ((input (beeper-fake--input request))
         (message-id (alist-get 'messageID input))
         (chat (beeper-fake--message-chat
                (beeper-fake--require-chat (alist-get 'chatID input)) message-id))
         (id (alist-get 'id chat))
         (msg (or (beeper-fake--find-message id message-id)
                  (cl-find message-id
                           (seq-take (reverse (beeper-fake--chat-messages id)) 20)
                           :key (lambda (m) (alist-get '_echoID m)) :test #'equal))))
    (if msg (beeper-fake--ok (beeper-fake--present-message msg chat))
      (beeper-fake--err 404 "NOT_FOUND" "Message not found"))))

(defun beeper-fake--upload-attachment (attachment)
  "The stored attachment and message type for the send input ATTACHMENT."
  (let* ((upload-id (alist-get 'uploadID attachment))
         (upload (gethash upload-id beeper-fake--uploads)))
    (unless upload
      (beeper-fake--err 404 "UPLOAD_NOT_FOUND"
                        (format "Upload not found: %s. File may have expired." upload-id)))
    (let* ((file-name (or (alist-get 'fileName attachment) (plist-get upload :file-name)))
           (mime (or (alist-get 'mimeType attachment) (plist-get upload :mime-type)))
           (hint (alist-get 'type attachment))
           (types (beeper-fake--attachment-type mime))
           (voice (equal hint "voice-note"))
           (sticker (equal hint "sticker"))
           (gif (or (equal hint "gif") (equal mime "image/gif")))
           (url (concat "mxc://example.invalid/" (beeper-fake--random-string 24)))
           (size (or (alist-get 'size attachment) (plist-get upload :size)))
           (duration (or (alist-get 'duration attachment) (plist-get upload :duration))))
      (cons `((id . ,url) (type . ,(car types)) (mimeType . ,mime) (fileName . ,file-name)
              (fileSize . ,(plist-get upload :file-size))
              (isGif . ,(beeper-fake--bool gif)) (isSticker . ,(beeper-fake--bool sticker))
              ,@(when voice '((isVoiceNote . t)))
              ,@(when duration `((duration . ,duration)))
              ,@(when size `((size . ,size)))
              (srcURL . ,url))
            (cond (sticker "STICKER") (voice "VOICE") (t (cdr types)))))))

(defun beeper-fake--h-send (request)
  "Answer POST /v1/chats/{chatID}/messages for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (let ((text (beeper-fake--v-string input 'text))
                       (attachment (alist-get 'attachment input)))
                   (beeper-fake--v-string input 'replyToMessageID)
                   (beeper-fake--v-string input 'chatID)
                   (when (assq 'attachment input)
                     (if (not (consp attachment))
                         (beeper-fake--type-issue 'attachment "object" (assq 'attachment input))
                       (unless (stringp (alist-get 'uploadID attachment))
                         (beeper-fake--issue 'code "invalid_type" 'expected "string"
                                             'received "undefined" 'path ["attachment" "uploadID"]
                                             'message "Required"))))
                   (unless (or attachment (and text (not (string-empty-p text))))
                     (beeper-fake--issue 'code "custom" 'message "Either text or attachment is required."
                                         'path []))
                   (list text attachment (alist-get 'replyToMessageID input)))))
         (chat (let ((chat (beeper-fake--require-chat (alist-get 'chatID input)))
                     (reply (nth 2 args)))
                 (if reply (beeper-fake--message-chat chat reply)
                   (beeper-fake--send-chat chat))))
         (chat-id (alist-get 'id chat))
         (text (nth 0 args))
         (upload (and (nth 1 args) (beeper-fake--upload-attachment (nth 1 args))))
         (reply (let ((r (nth 2 args)))
                  (and r (alist-get 'id (beeper-fake--find-message chat-id r)))))
         (outcome (prog1 beeper-fake--send-outcome (setq beeper-fake--send-outcome 'sent)))
         (mss (beeper-fake--send-status-p chat))
         (pending (beeper-fake--txn-id)))
    (when (and (eq outcome 'failed) (not mss))
      (beeper-fake--err 500 "TOOL_EXECUTION_ERROR" "Failed to execute tool: sendMessage" nil))
    (let ((msg nil))
      (beeper-fake--after
       beeper-fake--echo-delay
       (lambda ()
         (when (and (not (eq outcome 'lost)) (gethash chat-id beeper-fake--chats))
           (setq msg (beeper-fake--new-message
                      chat :sender (beeper-fake--self-id chat) :own t
                      :text (and text (not (string-empty-p text)) (beeper-fake--markdown text))
                      :type (if upload (cdr upload) "TEXT")
                      :attachments (and upload (list (car upload)))
                      :reply reply
                      :send-status (and mss `((reason . "Awaiting send confirmation")
                                              (status . "PENDING")
                                              (timestamp . ,(beeper-fake--iso))
                                              (deliveredToUsers . [])))))
           (beeper-fake--set msg '_echoID pending)
           (beeper-fake--append-message chat msg)
           (beeper-fake--emit-message msg)
           (beeper-fake--emit-chat chat-id))))
      (when (and mss (not (eq outcome 'pending)))
        (beeper-fake--after
         beeper-fake--confirm-delay
         (lambda ()
           (when msg
             (beeper-fake--set msg 'sendStatus
                               (if (eq outcome 'failed)
                                   `((reason . "m_foreign_network_error")
                                     (message . "The message could not be delivered")
                                     (status . "FAIL_PERMANENT") (timestamp . ,(beeper-fake--iso)))
                                 `((status . "SUCCESS") (timestamp . ,(beeper-fake--iso)))))
             (beeper-fake--emit-message msg (list (alist-get '_eventID msg))))))))
    (beeper-fake--ok `((chatID . ,chat-id) (pendingMessageID . ,pending)))))

(defun beeper-fake--age-ok-p (msg max-age)
  "Non-nil when MSG is younger than MAX-AGE seconds, or MAX-AGE is unset."
  (or (not (numberp max-age)) (<= max-age 0)
      (< (/ (- (beeper-fake--now-ms) (beeper-fake--ms (alist-get 'timestamp msg))) 1000.0) max-age)))

(defun beeper-fake--h-edit (request)
  "Answer PUT /v1/chats/{chatID}/messages/{messageID} for REQUEST."
  (let* ((input (beeper-fake--input request))
         (text (beeper-fake--validating (beeper-fake--v-string input 'text :required t :min 1)))
         (chat (beeper-fake--message-chat (beeper-fake--require-chat (alist-get 'chatID input))
                                          (alist-get 'messageID input)))
         (chat-id (alist-get 'id chat))
         (msg (or (beeper-fake--find-message chat-id (alist-get 'messageID input))
                  (beeper-fake--err 404 "NOT_FOUND" "Message not found")))
         (caps (alist-get 'capabilities chat))
         (attachments (length (alist-get 'attachments msg)))
         (type (alist-get 'type msg)))
    (unless (beeper-fake--age-ok-p msg (alist-get 'editMaxAge caps))
      (beeper-fake--err 400 "EDIT_NOT_ALLOWED" "This message is too old to edit on this network"))
    (when (or (> attachments 1)
              (and (= attachments 1) (not (member type '("IMAGE" "VIDEO" "AUDIO" "VOICE" "FILE")))))
      (beeper-fake--err 400 "EDIT_NOT_ALLOWED" "Cannot edit messages with attachments"))
    (unless (and (beeper-fake--true (alist-get 'isSender msg))
                 (member type '("TEXT" "IMAGE" "VIDEO" "AUDIO" "VOICE" "FILE")))
      (beeper-fake--tool-error 'editMessage))
    (let ((response (append (beeper-fake--present-message msg chat)
                            `((success . t) (messageID . ,(alist-get 'id msg))))))
      (beeper-fake--after beeper-fake--echo-delay
                          (lambda ()
                            (beeper-fake--set msg 'text (beeper-fake--markdown text))
                            (beeper-fake--set msg 'editedTimestamp (beeper-fake--iso))
                            (beeper-fake--emit-message msg)
                            (when (eq msg (beeper-fake--preview-message chat))
                              (beeper-fake--emit-chat chat-id))))
      (when (beeper-fake--send-status-p chat)
        (beeper-fake--after beeper-fake--confirm-delay
                            (lambda ()
                              (beeper-fake--set msg 'sendStatus `((status . "SUCCESS")
                                                                  (timestamp . ,(beeper-fake--iso))))
                              (beeper-fake--emit-message msg (list (beeper-fake--event-id))))))
      (beeper-fake--ok response))))

(defun beeper-fake--h-delete (request)
  "Answer DELETE /v1/chats/{chatID}/messages/{messageID} for REQUEST."
  (let* ((input (beeper-fake--input request))
         (everyone (beeper-fake--validating
                     (beeper-fake--v-bool input 'forEveryone :query t :default t)))
         (chat (beeper-fake--message-chat (beeper-fake--require-chat (alist-get 'chatID input))
                                          (alist-get 'messageID input)))
         (chat-id (alist-get 'id chat))
         (message-id (alist-get 'messageID input)))
    (when everyone
      (let ((msg (beeper-fake--find-message chat-id message-id)))
        (when (and msg (not (beeper-fake--true (alist-get 'isDeleted msg)))
                   (not (beeper-fake--age-ok-p msg (alist-get 'deleteMaxAge
                                                             (alist-get 'capabilities chat)))))
          (beeper-fake--err 400 "DELETE_NOT_ALLOWED"
                            "This message is too old to delete for everyone on this network")))
      (let ((msg (or (beeper-fake--find-message chat-id message-id t)
                     (beeper-fake--tool-error 'deleteMessage))))
        (beeper-fake--after
         beeper-fake--echo-delay
         (lambda ()
           (let ((was-preview (eq msg (beeper-fake--preview-message chat)))
                 (was-unread (beeper-fake--unread-p msg chat))
                 (text (alist-get 'text msg)))
             (unless (and (stringp text) (string-match-p "<[a-z]" text))
               (beeper-fake--unset msg 'text))
             (dolist (k '(attachments links)) (beeper-fake--unset msg k))
             (beeper-fake--set msg 'isHidden (or (alist-get 'isHidden msg) :false))
             (beeper-fake--set msg 'isDeleted t)
             (beeper-fake--set msg 'mentions :null)
             (beeper-fake--emit-message msg)
             (when (or was-preview was-unread) (beeper-fake--emit-chat chat-id)))))))
    (beeper-fake--no-content)))

(defun beeper-fake--reaction-target (chat-id message-id tool)
  "The message MESSAGE-ID of CHAT-ID for reactions, or the TOOL error."
  (or (if (string-prefix-p "$" message-id)
          (beeper-fake--find-message chat-id message-id)
        (beeper-fake--find-message chat-id message-id t))
      (beeper-fake--tool-error tool)))

(defun beeper-fake--h-react (request)
  "Answer POST /v1/chats/{chatID}/messages/{messageID}/reactions for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (list (beeper-fake--v-string input 'reactionKey :required t :min 1)
                       (beeper-fake--v-string input 'transactionID))))
         (key (car args))
         (chat (beeper-fake--message-chat (beeper-fake--require-chat (alist-get 'chatID input))
                                          (alist-get 'messageID input)))
         (chat-id (alist-get 'id chat))
         (msg (beeper-fake--reaction-target chat-id (alist-get 'messageID input) "addReaction"))
         (txn (or (cadr args) (beeper-fake--txn-id)))
         (caps (alist-get 'capabilities chat))
         (allowed (alist-get 'allowedReactions caps))
         (self (beeper-fake--self-id chat)))
    (beeper-fake--after
     beeper-fake--echo-delay
     (lambda ()
       (beeper-fake--add-reaction msg self key (not (equal (alist-get 'reactionCount caps) 1)))
       (beeper-fake--emit-message msg (list (alist-get '_eventID msg)))))
    (when (and (vectorp allowed) (not (seq-contains-p allowed key)))
      (beeper-fake--after beeper-fake--confirm-delay
                          (lambda () (beeper-fake--remove-reaction msg self key))))
    (beeper-fake--ok `((success . t) (chatID . ,chat-id) (messageID . ,(alist-get 'messageID input))
                       (reactionKey . ,key) (transactionID . ,txn)))))

(defun beeper-fake--add-reaction (msg participant key multiple)
  "Add PARTICIPANT's reaction KEY to MSG, replacing theirs unless MULTIPLE."
  (let ((reactions (cl-remove-if (lambda (r) (and (equal (alist-get 'participantID r) participant)
                                                  (or (not multiple)
                                                      (equal (alist-get 'reactionKey r) key))))
                                 (beeper-fake--list (alist-get 'reactions msg)))))
    (beeper-fake--set msg 'reactions
                      (vconcat reactions
                               (list `((id . ,(if multiple (concat participant key) participant))
                                       (participantID . ,participant) (emoji . t)
                                       (reactionKey . ,key)))))))

(defun beeper-fake--remove-reaction (msg participant key)
  "Remove PARTICIPANT's reaction KEY from MSG; return non-nil if it was there."
  (let* ((old (beeper-fake--list (alist-get 'reactions msg)))
         (new (cl-remove-if (lambda (r) (and (equal (alist-get 'participantID r) participant)
                                             (equal (alist-get 'reactionKey r) key)))
                            old)))
    (if new (beeper-fake--set msg 'reactions (vconcat new))
      (beeper-fake--unset msg 'reactions))
    (/= (length old) (length new))))

(defun beeper-fake--h-unreact (request)
  "Answer a reaction removal for REQUEST.
The key comes from the path, or from the reactionKey query parameter."
  (let* ((input (beeper-fake--input request))
         (key (let ((k (alist-get 'reactionKey input))) (and (stringp k) k)))
         (_ (unless (and key (not (string-empty-p key)))
              (beeper-fake--err 400 "INVALID_INPUT" "reactionKey is required")))
         (chat (beeper-fake--message-chat (beeper-fake--require-chat (alist-get 'chatID input))
                                          (alist-get 'messageID input)))
         (chat-id (alist-get 'id chat))
         (msg (beeper-fake--reaction-target chat-id (alist-get 'messageID input) "removeReaction"))
         (self (beeper-fake--self-id chat)))
    (unless (cl-find-if (lambda (r) (and (equal (alist-get 'participantID r) self)
                                         (equal (alist-get 'reactionKey r) key)))
                        (alist-get 'reactions msg))
      (beeper-fake--tool-error 'removeReaction))
    (beeper-fake--after beeper-fake--echo-delay
                        (lambda ()
                          (beeper-fake--remove-reaction msg self key)
                          (beeper-fake--emit "message.deleted" chat-id
                                             (list (alist-get '_eventID msg)))))
    (beeper-fake--ok `((success . t) (chatID . ,chat-id)
                       (messageID . ,(alist-get 'messageID input)) (reactionKey . ,key)))))

;;;; Handlers: search

(defun beeper-fake--plain-text (msg)
  "MSG's text without tags, lower case."
  (downcase (replace-regexp-in-string "<[^>]*>" " " (or (alist-get 'text msg) ""))))

(defun beeper-fake--words-match-p (msg query)
  "Non-nil when each word of QUERY is the start of a word of MSG's text."
  (let ((words (split-string (beeper-fake--plain-text msg) "[^[:alnum:]]+" t)))
    (cl-every (lambda (q) (cl-some (lambda (w) (string-prefix-p q w)) words))
              (split-string (downcase query) "[^[:alnum:]]+" t))))

(defun beeper-fake--media-match-p (msg types)
  "Non-nil when MSG has media of one of TYPES."
  (let ((kinds (mapcar (lambda (a) (alist-get 'type a)) (alist-get 'attachments msg))))
    (or (and (member "any" types) kinds)
        (and (member "image" types) (member "img" kinds))
        (and (member "video" types) (member "video" kinds))
        (and (member "file" types) (member "unknown" kinds))
        (and (member "link" types) (> (length (alist-get 'links msg)) 0)))))

(defun beeper-fake--search-messages (input)
  "Search messages per INPUT; return the result object."
  (let* ((args (beeper-fake--validating
                 (prog1 (list (beeper-fake--v-string input 'query)
                              (beeper-fake--v-string input 'cursor)
                              (beeper-fake--v-enum input 'direction '("after" "before") :default "before")
                              (beeper-fake--v-strings input 'chatIDs)
                              (beeper-fake--v-strings input 'accountIDs)
                              (beeper-fake--v-enum input 'chatType '("group" "single"))
                              (let ((m (beeper-fake--v-strings input 'mediaTypes)))
                                (dolist (x m m)
                                  (unless (member x '("any" "video" "image" "link" "file"))
                                    (beeper-fake--v-enum `((mediaTypes . ,x)) 'mediaTypes
                                                         '("any" "video" "image" "link" "file")))))
                              (beeper-fake--v-string input 'sender)
                              (beeper-fake--v-datetime input 'dateAfter :offset t)
                              (beeper-fake--v-datetime input 'dateBefore :offset t)
                              (beeper-fake--v-int input 'limit :min 1 :max 20 :default 20)
                              (beeper-fake--v-bool input 'excludeLowPriority :query t :default t)
                              (beeper-fake--v-bool input 'includeMuted :query t :default t))
                   (let ((a (alist-get 'dateAfter input)) (b (alist-get 'dateBefore input)))
                     (when (and (stringp a) (stringp b) (ignore-errors (>= (beeper-fake--ms a) (beeper-fake--ms b))))
                       (beeper-fake--issue 'code "custom"
                                           'message "'dateAfter' must be earlier than 'dateBefore' when both are provided."
                                           'path ["dateAfter"]))))))
         (query (or (nth 0 args) "")) (cursor (nth 1 args)) (after (equal (nth 2 args) "after"))
         (chat-ids (mapcan (lambda (id)
                             (let ((chat (beeper-fake--require-chat id)))
                               (or (copy-sequence (beeper-fake--union-members chat))
                                   (list (alist-get 'id chat)))))
                           (nth 3 args)))
         (accounts (nth 4 args)) (chat-type (nth 5 args)) (media (nth 6 args))
         (sender (nth 7 args))
         (after-ms (and (nth 8 args) (beeper-fake--ms (nth 8 args))))
         (before-ms (and (nth 9 args) (beeper-fake--ms (nth 9 args))))
         (limit (nth 10 args)) (exclude-low (nth 11 args)) (include-muted (nth 12 args))
         (keyset (and cursor (string-match "\\`\\(-?[0-9]+\\):\\(-?[0-9]+\\)\\'" cursor)
                      (cons (string-to-number (match-string 1 cursor))
                            (string-to-number (match-string 2 cursor)))))
         (hits nil))
    (maphash
     (lambda (chat-id chat)
       (when (and (or (null chat-ids) (member chat-id chat-ids))
                  (or (null accounts) (member (alist-get 'accountID chat) accounts))
                  (or (null chat-type) (equal chat-type (alist-get 'type chat)))
                  (not (and exclude-low (beeper-fake--true (alist-get 'isLowPriority chat))))
                  (or include-muted (not (beeper-fake--true (alist-get 'isMuted chat)))))
         (dolist (m (beeper-fake--chat-messages chat-id))
           (let ((ts (beeper-fake--ms (alist-get 'timestamp m)))
                 (id (string-to-number (alist-get 'id m))))
             (when (and (not (beeper-fake--true (alist-get 'isDeleted m)))
                        (not (beeper-fake--true (alist-get 'isHidden m)))
                        (or (string-empty-p query) (beeper-fake--words-match-p m query))
                        (pcase sender
                          ('nil t)
                          ("me" (beeper-fake--true (alist-get 'isSender m)))
                          ("others" (not (beeper-fake--true (alist-get 'isSender m))))
                          (_ (equal sender (alist-get 'senderID m))))
                        (or (null before-ms) (< ts before-ms))
                        (or (null after-ms) (> ts after-ms))
                        (or (null media) (beeper-fake--media-match-p m media))
                        (or (null keyset)
                            (if after
                                (or (> ts (car keyset)) (and (= ts (car keyset)) (> id (cdr keyset))))
                              (or (< ts (car keyset)) (and (= ts (car keyset)) (< id (cdr keyset)))))))
               (push (list ts id m chat) hits))))))
     beeper-fake--chats)
    (let* ((by-time (sort hits (lambda (a b) (if (/= (car a) (car b)) (> (car a) (car b))
                                               (> (cadr a) (cadr b))))))
           (page (seq-take by-time limit))
           (cursor-of (lambda (h) (format "%d:%d" (car h) (cadr h))))
           (items (sort (copy-sequence page)
                        (lambda (a b) (> (beeper-fake--sk (nth 2 a)) (beeper-fake--sk (nth 2 b))))))
           (chats nil))
      (dolist (h page)
        (let ((chat (nth 3 h)))
          (unless (assoc (alist-get 'id chat) chats)
            (push (cons (alist-get 'id chat) chat) chats))))
      `((items . ,(vconcat (mapcar (lambda (h) (beeper-fake--present-message (nth 2 h) (nth 3 h))) items)))
        (chats . ,(cl-loop for (id . chat) in (nreverse chats)
                           collect (cons (intern id) (beeper-fake--present-chat chat :max-participants -1))))
        (hasMore . ,(beeper-fake--bool (> (length by-time) limit)))
        (oldestCursor . ,(if page (funcall cursor-of (car (last page))) :null))
        (newestCursor . ,(if page (funcall cursor-of (car page)) :null))))))

(defun beeper-fake--h-search-messages (request)
  "Answer GET /v1/messages/search for REQUEST."
  (beeper-fake--ok (beeper-fake--search-messages (beeper-fake--input request))))

(defun beeper-fake--h-search (request)
  "Answer GET /v1/search for REQUEST."
  (let* ((input (beeper-fake--input request))
         (query (beeper-fake--validating (beeper-fake--v-string input 'query :required t :min 1))))
    (beeper-fake--ok
     `((results
        (chats . ,(alist-get 'items (beeper-fake--search-chats
                                     `((query . ,query) (scope . "titles") (limit . "30")))))
        (in_groups . ,(alist-get 'items (beeper-fake--search-chats
                                         `((query . ,query) (scope . "participants") (limit . "30")))))
        (messages . ,(beeper-fake--search-messages
                      `((query . ,query) (limit . "20") (includeMuted . t)
                        (excludeLowPriority . t)))))))))

;;;; Handlers: starting chats

(defun beeper-fake--new-chat-id (account-id)
  "A new chat ID in ACCOUNT-ID's format."
  (let ((login (alist-get 'loginID (beeper-fake--account account-id))))
    (cond ((string-prefix-p "local-" account-id)
           (format "!%s:%s.%s.localhost" (beeper-fake--random-string 27) login
                   (car (split-string account-id "_"))))
          ((equal account-id "matrix") (format "!%s:beeper.com" (beeper-fake--random-string 18)))
          (t (format "!%s:beeper.local" (beeper-fake--random-string 20))))))

(defun beeper-fake--make-chat (account-id type title people &optional id)
  "Create and store a chat on ACCOUNT-ID of TYPE with TITLE and PEOPLE.
ID is its chat ID, by default a new one."
  (let* ((account (beeper-fake--account account-id))
         (template (cl-loop for c being the hash-values of beeper-fake--chats
                            when (equal (alist-get 'accountID c) account-id) return c))
         (self `((id . ,(beeper-fake--self-id (or template '((participants . [])))))
                 (fullName . ,(alist-get 'fullName (alist-get 'user account)))
                 (cannotMessage . :false) (isSelf . t) (isAdmin . :false)
                 (isPending . :false) (isNetworkBot . :false)))
         (chat (copy-tree
                `((id . ,(or id (beeper-fake--new-chat-id account-id)))
                 (localChatID . ,(number-to-string (prog1 beeper-fake--next-local
                                                     (cl-incf beeper-fake--next-local))))
                 (accountID . ,account-id)
                 (network . ,(alist-get 'network account))
                 (title . ,title) (description . "") (imgURL . :null) (type . ,type)
                 (isReadOnly . :false)
                 (participants . ,(vconcat people (list self)))
                 (lastActivity . ,(beeper-fake--iso))
                 (lastReadMessageSortKey . "0")
                 (draft . :null) (reminder . :null) (snooze . :null)
                 (isArchived . :false) (isMarkedUnread . :false) (isMuted . :false)
                 (isPinned . :false) (isLowPriority . :false) (messageExpirySeconds . :null)))))
    (when-let* ((caps (alist-get 'capabilities template)))
      (beeper-fake--set chat 'capabilities (copy-tree caps)))
    (beeper-fake--set chat '_isMessageRequest :false)
    (beeper-fake--set chat '_fullyPaginated t)
    (puthash (alist-get 'id chat) chat beeper-fake--chats)
    (puthash (alist-get 'id chat) nil beeper-fake--messages)
    chat))

(defun beeper-fake--person (account-id user)
  "A participant record for USER on ACCOUNT-ID, from the contacts if known."
  (let* ((known (cl-find-if (lambda (u) (cl-some (lambda (k) (let ((v (alist-get k user)))
                                                               (and v (equal v (alist-get k u)))))
                                                 '(id phoneNumber username email)))
                            (cdr (assoc account-id beeper-fake--contacts))))
         (u (or known user)))
    (copy-tree
     `((id . ,(or (alist-get 'id u) (concat "@" (or (alist-get 'username u)
                                                   (alist-get 'phoneNumber u)
                                                   (alist-get 'email u))
                                           ":beeper.local")))
      ,@(cl-loop for k in '(username phoneNumber email) when (alist-get k u) collect (cons k (alist-get k u)))
      (fullName . ,(or (alist-get 'fullName u) (alist-get 'phoneNumber u) (alist-get 'username u)
                       (alist-get 'id u)))
      (cannotMessage . :false) (isSelf . :false) (isAdmin . :false) (isPending . :false)
      (isNetworkBot . :false)))))

(defun beeper-fake--first-message (chat text)
  "Send TEXT as the user's first message in CHAT."
  (when (and text (not (string-empty-p text)))
    (beeper-fake--append-message
     chat (beeper-fake--new-message chat :sender (beeper-fake--self-id chat) :own t
                                    :text (beeper-fake--markdown text) :type "TEXT"))))

(defun beeper-fake--start-chat (input)
  "Start a direct chat per INPUT."
  (let* ((user (alist-get 'user input))
         (account-id (beeper-fake--validating
                       (unless (consp user) (beeper-fake--type-issue 'user "object" (assq 'user input)))
                       (when (and (consp user)
                                  (not (cl-some (lambda (k) (stringp (alist-get k user)))
                                                '(id username phoneNumber email))))
                         (beeper-fake--issue 'code "custom"
                                             'message "At least one of id, username, phoneNumber, or email is required."
                                             'path ["user" "id"]))
                       (beeper-fake--v-string input 'messageText)
                       (beeper-fake--v-string input 'accountID :required t)))
         (person (beeper-fake--person account-id user))
         (existing (cl-loop for chat being the hash-values of beeper-fake--chats
                            when (and (equal (alist-get 'accountID chat) account-id)
                                      (equal (alist-get 'type chat) "single")
                                      (cl-find-if (lambda (p) (cl-some (lambda (k) (let ((v (alist-get k person)))
                                                                                     (and v (equal v (alist-get k p)))))
                                                                       '(id phoneNumber username email)))
                                                  (beeper-fake--active-participants chat)))
                            return chat)))
    (unless (beeper-fake--account account-id)
      (beeper-fake--err 400 "UNSUPPORTED_IDENTIFIER" "No supported identifiers for this account"))
    (if existing
        `(,@(beeper-fake--present-chat existing) (chatID . ,(alist-get 'id existing)) (status . "existing"))
      (let ((chat (beeper-fake--make-chat account-id "single" (alist-get 'fullName person) (list person))))
        (beeper-fake--first-message chat (alist-get 'messageText input))
        (beeper-fake--after beeper-fake--echo-delay (lambda () (beeper-fake--emit-chat (alist-get 'id chat))))
        `(,@(beeper-fake--present-chat chat) (chatID . ,(alist-get 'id chat)) (status . "created"))))))

(defun beeper-fake--h-start-chat (request)
  "Answer POST /v1/chats/start for REQUEST."
  (beeper-fake--ok (beeper-fake--start-chat (beeper-fake--input request))))

(defun beeper-fake--h-create-chat (request)
  "Answer POST /v1/chats for REQUEST."
  (let ((input (beeper-fake--input request)))
    (if (equal (alist-get 'mode input) "start")
        (beeper-fake--ok (beeper-fake--start-chat input))
      (let* ((args (beeper-fake--validating
                     (let ((account (beeper-fake--v-string input 'accountID :required t))
                           (type (beeper-fake--v-enum input 'type '("single" "group") :required t))
                           (ids (let ((cell (assq 'participantIDs input)))
                                  (cond ((null cell) (beeper-fake--type-issue 'participantIDs "array" nil) nil)
                                        ((not (vectorp (cdr cell)))
                                         (beeper-fake--type-issue 'participantIDs "array" cell) nil)
                                        ((= (length (cdr cell)) 0)
                                         (beeper-fake--issue 'code "too_small" 'minimum 1 'type "array"
                                                             'inclusive t 'exact :false
                                                             'message "Array must contain at least 1 element(s)"
                                                             'path ["participantIDs"])
                                         nil)
                                        (t (append (cdr cell) nil))))))
                       (beeper-fake--v-string input 'title)
                       (beeper-fake--v-string input 'messageText)
                       (when (and (equal type "single") ids (/= (length ids) 1))
                         (beeper-fake--issue 'code "custom" 'message "'single' chat must have exactly one participantID."
                                             'path ["participantIDs"]))
                       (list account type ids))))
             (account-id (nth 0 args)) (type (nth 1 args))
             (people (mapcar (lambda (id) (beeper-fake--person account-id `((id . ,id)))) (nth 2 args)))
             (chat (beeper-fake--make-chat account-id type
                                           (or (alist-get 'title input)
                                               (mapconcat (lambda (p) (alist-get 'fullName p)) people ", "))
                                           people)))
        (beeper-fake--first-message chat (alist-get 'messageText input))
        (beeper-fake--after beeper-fake--echo-delay (lambda () (beeper-fake--emit-chat (alist-get 'id chat))))
        (beeper-fake--ok `(,@(beeper-fake--present-chat chat) (chatID . ,(alist-get 'id chat))))))))

;;;; Handlers: assets

(defun beeper-fake--known-attachment (url)
  "The attachment record whose ID is URL, or nil."
  (catch 'found
    (maphash (lambda (_id messages)
               (dolist (m messages)
                 (cl-loop for a across (or (alist-get 'attachments m) [])
                          when (equal (alist-get 'id a) url) do (throw 'found a))))
             beeper-fake--messages)
    nil))

(defun beeper-fake--u32 (n)
  "N as four bytes, most significant first."
  (unibyte-string (logand (ash n -24) 255) (logand (ash n -16) 255)
                  (logand (ash n -8) 255) (logand n 255)))

(defun beeper-fake--crc32 (bytes)
  "The CRC-32 of the unibyte string BYTES."
  (let ((crc #xffffffff))
    (dotimes (i (length bytes))
      (setq crc (logxor crc (aref bytes i)))
      (dotimes (_ 8)
        (setq crc (if (zerop (logand crc 1))
                      (ash crc -1)
                    (logxor (ash crc -1) #xedb88320)))))
    (logxor crc #xffffffff)))

(defun beeper-fake--adler32 (bytes)
  "The Adler-32 checksum of the unibyte string BYTES."
  (let ((a 1) (b 0))
    (dotimes (i (length bytes))
      (setq a (% (+ a (aref bytes i)) 65521)
            b (% (+ b a) 65521)))
    (logior (ash b 16) a)))

(defun beeper-fake--png (width height red green blue)
  "A PNG of WIDTH by HEIGHT pixels, all of color RED, GREEN, BLUE.
The pixels are stored, not compressed, so the picture must be small."
  (let* ((row (concat (unibyte-string 0)
                      (apply #'concat (make-list width (unibyte-string red green blue)))))
         (raw (apply #'concat (make-list height row)))
         (chunk (lambda (type data)
                  (concat (beeper-fake--u32 (length data)) type data
                          (beeper-fake--u32 (beeper-fake--crc32 (concat type data)))))))
    (when (> (length raw) 65535) (error "Picture too large to store"))
    (concat (unibyte-string #x89 ?P ?N ?G ?\r ?\n #x1a ?\n)
            (funcall chunk "IHDR" (concat (beeper-fake--u32 width) (beeper-fake--u32 height)
                                          (unibyte-string 8 2 0 0 0)))
            (funcall chunk "IDAT"
                     (concat (unibyte-string #x78 #x01 #x01
                                             (logand (length raw) 255) (ash (length raw) -8)
                                             (logand (lognot (length raw)) 255)
                                             (logand (ash (lognot (length raw)) -8) 255))
                             raw (beeper-fake--u32 (beeper-fake--adler32 raw))))
            (funcall chunk "IEND" ""))))

(defun beeper-fake-media-color (url)
  "The color of the picture served for media URL, as (RED GREEN BLUE).
Each is from 0 to 255, and each URL has its own color."
  (let ((hash (secure-hash 'md5 url nil nil t)))
    (list (aref hash 0) (aref hash 1) (aref hash 2))))

(defun beeper-fake--picture-p (attachment file-name)
  "Non-nil when media with record ATTACHMENT and FILE-NAME is a picture.
Media no message carries is one: an avatar, a custom emoji or a
video's still."
  (let ((mime (alist-get 'mimeType attachment)))
    (cond ((null attachment) t)
          ((and (stringp mime) (not (string-empty-p mime))) (string-prefix-p "image/" mime))
          (t (string-prefix-p "image/" (beeper-fake--mime-for file-name))))))

(defun beeper-fake--media-file (url)
  "A local file for media URL, written on first use, or nil.
A picture is a small PNG of one color, `beeper-fake-media-color',
in the shape the attachment's record gives; other media is a line of
text."
  (when (string-match "\\`\\(?:mxc://example\\.invalid\\|localmxc://local-[a-z]+\\)/\\([A-Za-z0-9_-]+\\)" url)
    (let* ((name (match-string 1 url))
           (attachment (beeper-fake--known-attachment url))
           (file-name (or (alist-get 'fileName attachment) name))
           (dir (expand-file-name (concat "media/" name) beeper-fake--tmpdir))
           (file (expand-file-name (file-name-nondirectory file-name) dir)))
      (unless (file-exists-p file)
        (make-directory dir t)
        (let ((coding-system-for-write 'binary))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert
             (if (beeper-fake--picture-p attachment file-name)
                 (let* ((size (alist-get 'size attachment))
                        (w (or (alist-get 'width size) 1))
                        (h (or (alist-get 'height size) 1))
                        (scale (/ 16.0 (max w h))))
                   (apply #'beeper-fake--png
                          (max 1 (round (* w scale))) (max 1 (round (* h scale)))
                          (beeper-fake-media-color url)))
               (format "beeper-fake media for %s\n" url))))))
      file)))

(defun beeper-fake--h-download (request)
  "Answer POST /v1/assets/download for REQUEST."
  (let* ((input (beeper-fake--input request))
         (url (beeper-fake--validating
                (let ((u (beeper-fake--v-string input 'url :required t :min 1)))
                  (when (and u (not (string-match-p "\\`\\(mxc\\|localmxc\\)://" u)))
                    (beeper-fake--issue 'code "custom" 'message "URL must start with mxc:// or localmxc://"
                                        'path ["url"]))
                  u)))
         (file (beeper-fake--media-file url)))
    (beeper-fake--ok (if file `((srcURL . ,(concat "file://" file)))
                       '((error . "Failed to download asset: M_NOT_FOUND: Not found"))))))

(defun beeper-fake--h-serve (request)
  "Answer GET /v1/assets/serve for REQUEST."
  (let* ((query (beeper-fake--query-input (plist-get request :query)))
         (token (or (beeper-fake--token request) (alist-get 'dangerouslyUseTokenInQuery query))))
    (unless token (beeper-fake--err 401 "unauthorized" "Unauthorized: Missing token"))
    (unless (equal token beeper-fake--valid-token) (beeper-fake--err 401 "unauthorized" "Invalid token"))
    (let* ((url (let ((u (alist-get 'url query))) (and (stringp u) (not (string-empty-p u)) u)))
           (file (cond ((null url)
                        (beeper-fake--err 400 "MISSING_URL" "Missing required query parameter: url"))
                       ((string-prefix-p "file://" url)
                        (let ((path (beeper-fake--unhex (substring url 7))))
                          (cond ((not (file-exists-p path))
                                 (beeper-fake--err 404 "SERVE_ASSET_ERROR" "File not found"))
                                ((not (file-in-directory-p path beeper-fake--tmpdir))
                                 (beeper-fake--err 403 "SERVE_ASSET_ERROR"
                                                   "Access denied: Path must be within allowed attachment directories"))
                                (t path))))
                       ((not (string-match-p "\\`\\(mxc\\|localmxc\\)://" url))
                        (beeper-fake--err 400 "SERVE_ASSET_ERROR" "URL must be mxc:// or localmxc://"))
                       (t (or (beeper-fake--media-file url)
                              (beeper-fake--err 502 "SERVE_ASSET_ERROR"
                                                "Failed to download asset: M_NOT_FOUND: Not found")))))
           (data (with-temp-buffer (set-buffer-multibyte nil)
                                   (insert-file-contents-literally file) (buffer-string)))
           (range (beeper-fake--header request "range"))
           (headers `(("ETag" . ,(format "\"%d-%d\"" (length data)
                                         (truncate (* 1000 (float-time (file-attribute-modification-time
                                                                         (file-attributes file)))))))
                      ("Cache-Control" . "private, max-age=3600")
                      ("Content-Type" . ,(beeper-fake--mime-for file))
                      ("Accept-Ranges" . "bytes"))))
      (if (and range (string-match "\\`bytes=\\([0-9]*\\)-\\([0-9]*\\)\\'" range))
          (let* ((start (string-to-number (match-string 1 range)))
                 (end (if (string-empty-p (match-string 2 range)) (1- (length data))
                        (min (1- (length data)) (string-to-number (match-string 2 range))))))
            (if (or (>= start (length data)) (> start end))
                (list :status 416 :headers `(("Content-Range" . ,(format "bytes */%d" (length data)))))
              (list :status 206 :body (substring data start (1+ end))
                    :headers (append headers `(("Content-Range" . ,(format "bytes %d-%d/%d" start end
                                                                           (length data))))))))
        (list :status 200 :body data :headers headers)))))

(defun beeper-fake--store-upload (content file-name mime)
  "Store CONTENT, raw bytes, as an upload named FILE-NAME of type MIME."
  (let ((name (file-name-nondirectory (or file-name "file"))))
    (when (member name '("" "." "..")) (setq name "file"))
    (if (string-match-p "\\`\\.\\|::\\|~\\|\\`\\(con\\|prn\\|aux\\|nul\\|com[0-9]\\|lpt[0-9]\\)\\'" name)
        '((error . "Invalid filename: hidden files or reserved names not allowed"))
      (let* ((mime (or mime "application/octet-stream"))
             (name (if (file-name-extension name) name
                     (concat name "." (or (car (rassoc mime '(("jpg" . "image/jpeg") ("png" . "image/png")
                                                              ("gif" . "image/gif") ("mp4" . "video/mp4")
                                                              ("ogg" . "audio/ogg") ("mp3" . "audio/mpeg")
                                                              ("pdf" . "application/pdf") ("txt" . "text/plain"))))
                                          "bin"))))
             (upload-id (beeper-fake--uuid))
             (dir (expand-file-name (concat "uploads/" upload-id) beeper-fake--tmpdir))
             (file (expand-file-name name dir)))
        (make-directory dir t)
        (let ((coding-system-for-write 'binary))
          (with-temp-file file (set-buffer-multibyte nil) (insert content)))
        (puthash upload-id (list :file file :file-name name :mime-type mime
                                 :file-size (length content))
                 beeper-fake--uploads)
        `((uploadID . ,upload-id) (srcURL . ,(concat "file://" file)) (fileName . ,name)
          (mimeType . ,mime) (fileSize . ,(length content)))))))

(defun beeper-fake--h-upload (request)
  "Answer POST /v1/assets/upload for REQUEST."
  (let ((type (or (beeper-fake--header request "content-type" ) ""))
        (body (plist-get request :body)))
    (cond
     ((string-match-p "multipart/form-data" type)
      (let ((file (alist-get 'file body)))
        (unless (consp file)
          (beeper-fake--err 400 "MISSING_FILE" "No file uploaded. Use field name \"file\""))
        (beeper-fake--ok (beeper-fake--store-upload (alist-get '_content file) (alist-get 'filename file)
                                                    (alist-get 'contentType file)))))
     ((string-match-p "application/json" type)
      (let ((content (alist-get 'content body)) (name (alist-get 'fileName body))
            (mime (alist-get 'mimeType body)))
        (unless (and (stringp content) (not (string-empty-p content)))
          (beeper-fake--err 400 "MISSING_CONTENT" "Missing required field: content (base64 string)"))
        (unless (and (stringp name) (not (string-empty-p name)))
          (beeper-fake--err 400 "MISSING_FILENAME" "Missing required field: fileName"))
        (unless (and (stringp mime) (not (string-empty-p mime)))
          (beeper-fake--err 400 "MISSING_MIMETYPE" "Missing required field: mimeType"))
        (unless (string-match-p "\\`[A-Za-z0-9+/]*=\\{0,2\\}\\'" content)
          (beeper-fake--err 400 "INVALID_BASE64" "Invalid base64 content"))
        (beeper-fake--ok (beeper-fake--store-upload (base64-decode-string content) name mime))))
     (t (beeper-fake--err 400 "INVALID_CONTENT_TYPE" "Use application/json or multipart/form-data")))))

(defun beeper-fake--h-upload-base64 (request)
  "Answer POST /v1/assets/upload/base64 for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (list (let ((c (assq 'content input)))
                         (if (and c (stringp (cdr c)) (string-empty-p (cdr c)))
                             (progn (beeper-fake--issue 'code "too_small" 'minimum 1 'type "string"
                                                        'inclusive t 'exact :false
                                                        'message "content must not be empty"
                                                        'path ["content"])
                                    nil)
                           (beeper-fake--v-string input 'content :required t)))
                       (beeper-fake--v-string input 'fileName)
                       (beeper-fake--v-string input 'mimeType)))))
    (beeper-fake--ok (beeper-fake--store-upload (or (ignore-errors (base64-decode-string (nth 0 args))) "")
                                                (nth 1 args) (nth 2 args)))))

;;;; Handlers: bridges and logins

(defun beeper-fake--bridge (id)
  "The bridge record with ID, or nil."
  (cl-find id beeper-fake--bridges :key (lambda (b) (alist-get 'id b)) :test #'equal))

(defun beeper-fake--bridge-accounts (id)
  "Accounts on bridge ID."
  (cl-remove-if-not (lambda (a) (equal (alist-get 'id (alist-get 'bridge a)) id)) beeper-fake--accounts))

(defun beeper-fake--present-bridge (bridge)
  "BRIDGE as GET /v1/bridges serves it."
  (let* ((accounts (beeper-fake--bridge-accounts (alist-get 'id bridge)))
         (multiple (beeper-fake--true (alist-get 'supportsMultipleAccounts bridge))))
    `((id . ,(alist-get 'id bridge)) (type . ,(alist-get 'type bridge))
      (provider . ,(alist-get 'provider bridge)) (displayName . ,(alist-get 'displayName bridge))
      (network . ,(alist-get 'network bridge)) (activeAccountCount . ,(length accounts))
      (supportsMultipleAccounts . ,(beeper-fake--bool multiple))
      (status . ,(cond ((alist-get '_status bridge))
                       ((and accounts (not multiple)) "connected")
                       (t "available")))
      ,@(when (alist-get '_statusText bridge)
          `((statusText . ,(alist-get '_statusText bridge))))
      (accounts . ,(vconcat accounts)))))

(defun beeper-fake--require-bridge (request)
  "The bridge named in REQUEST, or the server's 400."
  (or (beeper-fake--bridge (alist-get 'bridgeID (plist-get request :params)))
      (beeper-fake--err 400 "invalid_parameter" "Invalid bridgeID")))

(defun beeper-fake--h-bridges (_request)
  "GET /v1/bridges."
  (beeper-fake--ok `((items . ,(vconcat (mapcar #'beeper-fake--present-bridge beeper-fake--bridges))))))

(defun beeper-fake--h-bridge (request)
  "Answer GET /v1/bridges/{bridgeID} for REQUEST."
  (let ((bridge (beeper-fake--bridge (alist-get 'bridgeID (plist-get request :params)))))
    (if bridge (beeper-fake--ok (beeper-fake--present-bridge bridge))
      (beeper-fake--err 404 "NOT_FOUND" "Bridge not found"))))

(defun beeper-fake--h-bridge-capabilities (request)
  "Answer GET /v1/bridges/{bridgeID}/capabilities for REQUEST."
  (beeper-fake--require-bridge request)
  (beeper-fake--ok '((resolveIdentifier (createDM . t) (lookupPhone . t) (lookupEmail . :false)
                                        (lookupUsername . :false) (anyPhone . :false)))))

(defun beeper-fake--h-login-flows (request)
  "Answer GET /v1/bridges/{bridgeID}/login-flows for REQUEST."
  (let ((bridge (beeper-fake--require-bridge request)))
    (beeper-fake--ok `((items . ,(vconcat (cl-loop for f across (alist-get 'flows bridge)
                                                   collect `((id . ,(alist-get 'id f))
                                                             (name . ,(alist-get 'name f))
                                                             (description . ,(alist-get 'description f))))))))))

(defun beeper-fake--present-login (account)
  "ACCOUNT as a bridge login record."
  (let ((status (alist-get 'status account))
        (bridge (alist-get 'bridge account)))
    `((loginID . ,(alist-get 'loginID account)) (bridgeID . ,(alist-get 'id bridge))
      (accountIDs . ,(vector (alist-get 'accountID account))) (user . ,(alist-get 'user account))
      (status . ,(pcase status ("connected" "connected")
                   ((or "connecting" "backfilling") "connecting")
                   ((or "reconnect_required" "connection_required") "needs_login")
                   ("disconnected" "logged_out") (_ "unknown")))
      ,@(when (alist-get 'statusText account) `((statusText . ,(alist-get 'statusText account))))
      (removeScopes . ,(pcase (alist-get 'provider bridge)
                         ("local" ["current-device" "all-devices"])
                         ("platform-sdk" [])
                         (_ ["all-devices"]))))))

(defun beeper-fake--h-logins (request)
  "Answer GET /v1/bridges/{bridgeID}/logins for REQUEST."
  (beeper-fake--ok `((items . ,(vconcat (mapcar #'beeper-fake--present-login
                                                (beeper-fake--bridge-accounts
                                                 (alist-get 'bridgeID (plist-get request :params)))))))))

(defun beeper-fake--login-account (request)
  "The account for the bridge login in REQUEST, or the server's 404."
  (let ((params (plist-get request :params)))
    (or (cl-find-if (lambda (a) (equal (alist-get 'loginID a) (alist-get 'loginID params)))
                    (beeper-fake--bridge-accounts (alist-get 'bridgeID params)))
        (beeper-fake--err 404 "NOT_FOUND" "Bridge login not found"))))

(defun beeper-fake--h-login (request)
  "Answer GET /v1/bridges/{bridgeID}/logins/{loginID} for REQUEST."
  (beeper-fake--ok (beeper-fake--present-login (beeper-fake--login-account request))))

(defun beeper-fake--h-login-remove (request)
  "Answer POST /v1/bridges/{bridgeID}/logins/{loginID}/remove for REQUEST."
  (let* ((input (beeper-fake--input request))
         (scope (beeper-fake--validating
                  (beeper-fake--v-enum input 'scope '("current-device" "all-devices") :required t)))
         (account (beeper-fake--login-account request))
         (scopes (alist-get 'removeScopes (beeper-fake--present-login account))))
    (unless (seq-contains-p scopes scope)
      (beeper-fake--err 400 "INVALID_SCOPE"
                        (format "Remove scope %s is not available for this bridge login" scope)))
    (setq beeper-fake--accounts (delq account beeper-fake--accounts))
    (beeper-fake--accounts-changed)
    (beeper-fake--ok `((bridgeID . ,(alist-get 'bridgeID input)) (loginID . ,(alist-get 'loginID input))
                       (affectedAccountIDs . ,(vector (alist-get 'accountID account)))
                       (status . "removed") (scope . ,scope)))))

(defun beeper-fake--session-status (step)
  "The login session status for STEP."
  (pcase (alist-get 'type step)
    ("user_input" "waiting_for_input") ("cookies" "waiting_for_cookies")
    ("display_and_wait" "waiting_for_display") ("complete" "complete") (_ "failed")))

(defun beeper-fake--present-session (session)
  "The login SESSION as served."
  (let* ((step (copy-tree (aref (plist-get session :steps) (plist-get session :index))))
         (account (plist-get session :account)))
    (when (and account (equal (alist-get 'type step) "complete"))
      (beeper-fake--set step 'account account)
      (beeper-fake--set step 'login (beeper-fake--present-login account)))
    `((loginSessionID . ,(plist-get session :id)) (bridgeID . ,(plist-get session :bridge))
      ,@(when (plist-get session :login) `((loginID . ,(plist-get session :login))))
      ,@(when (plist-get session :account-id) `((accountID . ,(plist-get session :account-id))))
      (status . ,(beeper-fake--session-status step))
      (currentStep . ,(beeper-fake--public step))
      ,@(when account `((account . ,account) (login . ,(beeper-fake--present-login account)))))))

(defun beeper-fake--h-session-create (request)
  "Answer POST /v1/bridges/{bridgeID}/login-sessions for REQUEST."
  (let* ((input (beeper-fake--input request))
         (args (beeper-fake--validating
                 (list (beeper-fake--v-string input 'flowID :min 1)
                       (beeper-fake--v-string input 'loginID :min 1)
                       (beeper-fake--v-string input 'accountID :min 1))))
         (bridge (beeper-fake--require-bridge request))
         (account-id (nth 2 args))
         (account (and account-id (beeper-fake--account account-id)))
         (flows (alist-get 'flows bridge))
         (flow (if (nth 0 args)
                   (cl-find (nth 0 args) flows :key (lambda (f) (alist-get 'id f)) :test #'equal)
                 (and (> (length flows) 0) (aref flows 0)))))
    (when (and account-id (not account))
      (beeper-fake--err 404 "NOT_FOUND" "Account not found or has no bridge login ID"))
    (when (and account (not (equal (alist-get 'id (alist-get 'bridge account)) (alist-get 'id bridge))))
      (beeper-fake--err 400 "INVALID_ACCOUNT" "Account does not belong to this bridge"))
    (unless flow (beeper-fake--err 409 "NO_LOGIN_FLOW" "No login flow is available for this bridge"))
    (let ((session (list :id (beeper-fake--random-string 16) :bridge (alist-get 'id bridge)
                         :login (or (nth 1 args) (alist-get 'loginID account)) :account-id account-id
                         :steps (alist-get 'steps flow) :index 0 :account nil)))
      (puthash (plist-get session :id) session beeper-fake--login-sessions)
      (beeper-fake--ok (beeper-fake--present-session session)))))

(defun beeper-fake--session (request)
  "The login session in REQUEST, or the server's 404."
  (let ((params (plist-get request :params)))
    (or (let ((s (gethash (alist-get 'loginSessionID params) beeper-fake--login-sessions)))
          (and s (equal (plist-get s :bridge) (alist-get 'bridgeID params)) s))
        (beeper-fake--err 404 "NOT_FOUND" "Bridge login session not found"))))

(defun beeper-fake--h-session-get (request)
  "Answer GET .../login-sessions/{loginSessionID} for REQUEST."
  (beeper-fake--ok (beeper-fake--present-session (beeper-fake--session request))))

(defun beeper-fake--advance-session (session)
  "Move SESSION to its next step and return it as served.
Reaching a `complete' step adds or reconnects the account: the login
being reconnected, else the step's `_account', else the account named
when the session was created, else the bridge's first account."
  (let ((steps (plist-get session :steps)))
    (plist-put session :index (min (1- (length steps)) (1+ (plist-get session :index))))
    (let ((next (aref steps (plist-get session :index))))
      (when (and (equal (alist-get 'type next) "complete") (not (plist-get session :account)))
        (let* ((bridge-accounts (beeper-fake--bridge-accounts (plist-get session :bridge)))
               (account (or (and (plist-get session :login)
                                 (cl-find (plist-get session :login) bridge-accounts
                                          :key (lambda (a) (alist-get 'loginID a)) :test #'equal))
                            (copy-tree (alist-get '_account next))
                            (beeper-fake--account (plist-get session :account-id))
                            (car bridge-accounts))))
          (when account
            (unless (beeper-fake--account (alist-get 'accountID account))
              (setq beeper-fake--accounts (append beeper-fake--accounts (list account))))
            (beeper-fake--set account 'status "connected")
            (beeper-fake--unset account 'statusText)
            (beeper-fake--accounts-changed)
            (plist-put session :account account)))))
    (beeper-fake--ok (beeper-fake--present-session session))))

(defun beeper-fake--h-session-step (request)
  "Answer a login step POST for REQUEST.
A display_and_wait step is answered after `beeper-fake--login-wait'
seconds, as the server holds the request until the bridge moves on; a
session cancelled meanwhile fails it."
  (let* ((input (beeper-fake--input request))
         (type (beeper-fake--validating
                 (beeper-fake--v-enum input 'type '("user_input" "cookies" "display_and_wait") :required t)))
         (session (beeper-fake--session request))
         (step (aref (plist-get session :steps) (plist-get session :index))))
    (unless (and (equal (alist-get 'stepID step) (alist-get 'stepID input))
                 (equal (alist-get 'type step) type))
      (beeper-fake--err 409 "INVALID_LOGIN_STEP" "Login step does not match the current session state"))
    (if (and (equal type "display_and_wait") (> beeper-fake--login-wait 0))
        (list :deferred beeper-fake--login-wait
              :thunk (lambda ()
                       (unless (eq (gethash (plist-get session :id) beeper-fake--login-sessions) session)
                         (beeper-fake--err 500 "UNKNOWN_ERROR" "Login process was cancelled"))
                       (beeper-fake--advance-session session)))
      (beeper-fake--advance-session session))))

(defun beeper-fake--h-session-cancel (request)
  "Answer DELETE .../login-sessions/{loginSessionID} for REQUEST."
  (let* ((params (plist-get request :params))
         (id (alist-get 'loginSessionID params)))
    (unless (gethash id beeper-fake--login-sessions)
      (beeper-fake--err 500 "UNKNOWN_ERROR" "No login process found to cancel"))
    (remhash id beeper-fake--login-sessions)
    (beeper-fake--ok `((bridgeID . ,(alist-get 'bridgeID params)) (loginSessionID . ,id)
                       (status . "cancelled")))))

;;;; Handlers: app setup

(defun beeper-fake--app-state ()
  "The app state name."
  (alist-get 'state beeper-fake--app))

(defun beeper-fake--h-setup-get (request)
  "Answer GET /v1/app/setup for REQUEST."
  (unless (equal (beeper-fake--app-state) "needs-login")
    (let ((e (beeper-fake--auth-error (beeper-fake--token request))))
      (when e (beeper-fake--err (car e) "unauthorized" (cdr e)))))
  (let ((polls (alist-get '_secretsPolls beeper-fake--app)))
    (when (and (equal (beeper-fake--app-state) "needs-secrets") (numberp polls) (> polls 0))
      (beeper-fake--set beeper-fake--app '_secretsPolls (1- polls))
      (when (= polls 1)
        (beeper-fake--set beeper-fake--app 'state "ready")
        (beeper-fake--after 0 #'beeper-fake--emit-app-state))))
  (beeper-fake--ok (beeper-fake--app-snapshot)))

(defun beeper-fake--assert-logged-out ()
  "Signal the server's 409 unless signed out."
  (unless (equal (beeper-fake--app-state) "needs-login")
    (beeper-fake--err 409 "already_logged_in" "Beeper Desktop is already signed in")))

(defun beeper-fake--h-setup-start (_request)
  "POST /v1/app/setup/start."
  (beeper-fake--assert-logged-out)
  (setq beeper-fake--setup-request (beeper-fake--random-string 24))
  (beeper-fake--ok `((setupRequestID . ,beeper-fake--setup-request) (signInMethods . ["email"]))))

(defun beeper-fake--h-setup-email (request)
  "Answer POST /v1/app/setup/email for REQUEST."
  (beeper-fake--assert-logged-out)
  (let ((input (beeper-fake--input request)))
    (beeper-fake--validating
      (beeper-fake--v-string input 'setupRequestID :required t :min 1)
      (beeper-fake--v-string input 'email :required t :min 1)))
  (beeper-fake--no-content))

(defun beeper-fake--h-setup-response (request)
  "Answer POST /v1/app/setup/response for REQUEST."
  (beeper-fake--assert-logged-out)
  (let* ((input (beeper-fake--input request))
         (code (beeper-fake--validating
                 (beeper-fake--v-string input 'setupRequestID :required t :min 1)
                 (beeper-fake--v-string input 'response :required t :min 1))))
    (unless (equal code (alist-get '_code beeper-fake--app))
      (beeper-fake--err 401 "invalid_sign_in_code" "Invalid login code"))
    (if (beeper-fake--true (alist-get '_register beeper-fake--app))
        (progn
          (setq beeper-fake--lead-token (beeper-fake--random-string 32))
          (beeper-fake--ok
           `((registrationRequired . t)
             (setupRequestID . ,(alist-get 'setupRequestID (beeper-fake--input request)))
             (leadToken . ,beeper-fake--lead-token)
             (usernameSuggestions . ,(or (alist-get '_usernameSuggestions beeper-fake--app)
                                         ["robin" "robin-k"]))
             (copy (title . "Choose your username") (usernamePlaceholder . "Username")
                   (submit . "Continue")
                   (terms . "By continuing, you agree to the Terms of Use and acknowledge the Privacy Policy.")))))
      (beeper-fake--signed-in "needs-verification"))))

(defun beeper-fake--signed-in (state)
  "Sign in, entering STATE, and answer as the server does.
The sign-in's Matrix token becomes the only API token the server
takes, as the server takes its own sign-in's token."
  (beeper-fake--set beeper-fake--app 'state state)
  (beeper-fake--after 0 #'beeper-fake--emit-app-state)
  (setq beeper-fake--valid-token "syt_ZmFrZQ_fakeMatrixAccessToken_0000")
  (let ((matrix (alist-get 'matrix beeper-fake--app)))
    (beeper-fake--ok `((matrix (userID . ,(alist-get 'userID matrix))
                               (deviceID . ,(alist-get 'deviceID matrix))
                               (accessToken . ,beeper-fake--valid-token)
                               (homeserver . ,(alist-get 'homeserver matrix)))
                       (session . ,(beeper-fake--app-snapshot))))))

(defun beeper-fake--h-setup-register (request)
  "Answer POST /v1/app/setup/register for REQUEST.
A new account has no cross-signing yet, so it needs a recovery key."
  (beeper-fake--assert-logged-out)
  (let* ((input (beeper-fake--input request))
         (lead (beeper-fake--validating
                 (beeper-fake--v-string input 'setupRequestID :required t :min 1)
                 (beeper-fake--v-string input 'username :required t :min 1)
                 (unless (eq (alist-get 'acceptTerms input) t)
                   (beeper-fake--issue 'code "invalid_literal" 'expected t
                                       'path ["acceptTerms"] 'message "Invalid literal value, expected true"))
                 (beeper-fake--v-string input 'leadToken :required t))))
    (unless (and lead (equal lead beeper-fake--lead-token))
      (beeper-fake--err 502 "invalid_registration_response" "Could not create the account"))
    (setq beeper-fake--lead-token nil)
    (beeper-fake--signed-in "needs-cross-signing-setup")))

(defun beeper-fake--h-setup-recovery (request)
  "Answer POST /v1/app/setup/verification/recovery-key for REQUEST."
  (when (equal (beeper-fake--app-state) "needs-login")
    (beeper-fake--err 409 "needs_login" "Sign in to Beeper Desktop first"))
  (when (equal (beeper-fake--app-state) "ready")
    (beeper-fake--err 409 "already_ready" "Beeper Desktop is already set up"))
  (let* ((input (beeper-fake--input request))
         (key (beeper-fake--validating (beeper-fake--v-string input 'recoveryKey :required t :min 1))))
    (unless (equal (replace-regexp-in-string "[ \t]" "" key)
                   (replace-regexp-in-string "[ \t]" "" (alist-get '_recoveryKey beeper-fake--app)))
      (beeper-fake--err 400 "invalid_recovery_code" "The recovery key is invalid"))
    (beeper-fake--set beeper-fake--app 'state "ready")
    (beeper-fake--after 0 #'beeper-fake--emit-app-state)
    (beeper-fake--ok `((session . ,(beeper-fake--app-snapshot))))))

(defun beeper-fake--assert-not-ready ()
  "Signal the server's 409 unless signed in and not yet set up."
  (when (equal (beeper-fake--app-state) "needs-login")
    (beeper-fake--err 409 "needs_login" "Sign in to Beeper Desktop first"))
  (when (equal (beeper-fake--app-state) "ready")
    (beeper-fake--err 409 "already_ready" "Beeper Desktop is already set up")))

(defun beeper-fake--h-setup-recovery-reset (request)
  "Answer POST .../recovery-key/reset for REQUEST with a new key."
  (beeper-fake--assert-not-ready)
  (let ((input (beeper-fake--input request)))
    (beeper-fake--validating (beeper-fake--v-string input 'existingRecoveryKey)))
  (setq beeper-fake--new-recovery-key
        (mapconcat #'identity (cl-loop repeat 12 collect (beeper-fake--random-string 4)) " "))
  (beeper-fake--ok `((recoveryKey . ,beeper-fake--new-recovery-key)
                     (session . ,(beeper-fake--app-snapshot)))))

(defun beeper-fake--h-setup-recovery-confirm (request)
  "Answer POST .../recovery-key/reset/confirm for REQUEST."
  (beeper-fake--assert-not-ready)
  (let* ((input (beeper-fake--input request))
         (key (beeper-fake--validating (beeper-fake--v-string input 'recoveryKey :required t :min 1))))
    (unless (and beeper-fake--new-recovery-key (equal key beeper-fake--new-recovery-key))
      (beeper-fake--err 400 "invalid_recovery_code" "The recovery key is invalid"))
    (beeper-fake--set beeper-fake--app '_recoveryKey key)
    (setq beeper-fake--new-recovery-key nil)
    (beeper-fake--set beeper-fake--app 'state "ready")
    (beeper-fake--after 0 #'beeper-fake--emit-app-state)
    (beeper-fake--ok `((session . ,(beeper-fake--app-snapshot))))))

;;;; Handlers: device verification

;; The other device is simulated: it accepts an outgoing request, shows
;; the emoji once SAS starts and finishes once both sides confirm, each
;; `beeper-fake--verify-delay' seconds after this device's request.
;; The world's app record may set _sasEmojis and _sasDecimals.  It
;; scans this device's QR code when `beeper-fake-scan-qr' says so.

(defconst beeper-fake--verify-delay 0.05
  "Seconds the simulated other device takes for each verification step.")

(defun beeper-fake--verification-qr (txn-id)
  "The QR code of verification TXN-ID, as the server serves it.
The SDK hands the raw bytes of mautrix's QRCode.Bytes to Go's JSON
encoder, which writes them as standard base64.  The bytes follow the
Matrix layout: \"MATRIX\", version 2, mode 2 (a new device of the same
user), the transaction ID with its length, two keys and a secret.
The keys and secret are fixed bytes covering 0 to 255."
  (let ((bytes (lambda (start n) (apply #'unibyte-string
                                        (number-sequence start (+ start n -1))))))
    (base64-encode-string
     (concat "MATRIX" (unibyte-string 2 2 0 (length txn-id))
             (encode-coding-string txn-id 'utf-8)
             (funcall bytes 0 32) (funcall bytes 224 32) (funcall bytes 112 16))
     t)))

(defun beeper-fake--verification-actions (v)
  "The actions available in verification V, as the server computes them."
  (pcase (alist-get 'state v)
    ("requested" (if (equal (alist-get 'direction v) "incoming") ["accept" "cancel"] ["cancel"]))
    ("ready" (if (seq-contains-p (alist-get 'methods v) "sas") ["cancel" "sas.start"] ["cancel"]))
    ("sas_ready" ["sas.confirm" "cancel"])
    ("qr_scanned" ["qr.confirmScanned" "cancel"])
    (_ [])))

(defun beeper-fake--present-verification ()
  "The verification as served."
  (let ((v (copy-tree beeper-fake--verification)))
    (beeper-fake--set v 'availableActions (beeper-fake--verification-actions v))
    v))

(defun beeper-fake--verification-update (alist)
  "Set the fields in ALIST on the verification, if there still is one."
  (when beeper-fake--verification
    (dolist (pair alist)
      (beeper-fake--set beeper-fake--verification (car pair) (cdr pair)))))

(defun beeper-fake--verification-response ()
  "The response of the verification routes."
  (beeper-fake--ok `((verification . ,(beeper-fake--present-verification))
                     (session . ,(beeper-fake--app-snapshot)))))

(defun beeper-fake--assert-logged-in ()
  "Signal the server's 409 when signed out."
  (when (equal (beeper-fake--app-state) "needs-login")
    (beeper-fake--err 409 "needs_login" "Sign in to Beeper Desktop first")))

(defun beeper-fake--verification-done ()
  "Finish the verification: this device is now trusted.
With _secretsPolls in the world's app record, the keys arrive only
after that many reads of the setup state."
  (beeper-fake--verification-update '((state . "done")))
  (let ((polls (alist-get '_secretsPolls beeper-fake--app)))
    (beeper-fake--set beeper-fake--app 'state
                      (if (and (numberp polls) (> polls 0)) "needs-secrets" "ready")))
  (beeper-fake--emit-app-state))

(defun beeper-fake--h-verifications (_request)
  "GET /v1/app/setup/verifications."
  (beeper-fake--assert-logged-in)
  (beeper-fake--ok `((items . ,(if beeper-fake--verification
                                   (vector (beeper-fake--present-verification))
                                 [])))))

(defun beeper-fake--h-verification-create (request)
  "Answer POST /v1/app/setup/verifications for REQUEST."
  (beeper-fake--assert-logged-in)
  (let* ((input (beeper-fake--input request))
         (purpose (beeper-fake--validating
                    (beeper-fake--v-string input 'userID)
                    (beeper-fake--v-enum input 'purpose '("login" "device") :default "device"))))
    (when (and beeper-fake--verification
               (not (member (alist-get 'state beeper-fake--verification) '("done" "cancelled" "error"))))
      (beeper-fake--err 409 "verification_in_progress" "A verification is already in progress"))
    ;; Copied: the record is changed in place later.
    (setq beeper-fake--verification
          (copy-tree
           `((id . ,(format "fake-verification-%d" (cl-incf beeper-fake--verification-count)))
             (purpose . ,purpose) (direction . "outgoing") (state . "requested")
             (methods . []) (availableActions . []))))
    (beeper-fake--after beeper-fake--verify-delay
                        (lambda ()
                          (let ((methods (or (alist-get '_verifyMethods beeper-fake--app)
                                             ["qr" "sas"])))
                            (beeper-fake--verification-update
                             `((state . "ready") (methods . ,methods)
                               (otherDevice (id . "FAKEPHONE") (name . "Phone"))))
                            (when (seq-contains-p methods "qr")
                              (beeper-fake--verification-update
                               `((qr (data . ,(beeper-fake--verification-qr
                                               (alist-get 'id beeper-fake--verification))))))))))
    (beeper-fake--verification-response)))

(defun beeper-fake--verification-for (request action)
  "The verification REQUEST names, checking ACTION is available in it."
  (beeper-fake--assert-logged-in)
  (let ((id (alist-get 'verificationID (plist-get request :params))))
    (unless (and beeper-fake--verification
                 (equal (alist-get 'id beeper-fake--verification) id)
                 (or (null action)
                     (seq-contains-p (beeper-fake--verification-actions beeper-fake--verification)
                                     action)))
      (if action
          (beeper-fake--err 409 "verification_action_not_available"
                            "Verification action is not available in the current app state")
        (beeper-fake--err 404 "verification_not_found" "Verification not found")))
    beeper-fake--verification))

(defun beeper-fake--h-verification (request)
  "Answer GET /v1/app/setup/verifications/{verificationID} for REQUEST."
  (beeper-fake--verification-for request nil)
  (beeper-fake--verification-response))

(defun beeper-fake--h-verification-accept (request)
  "Answer POST .../accept for REQUEST."
  (beeper-fake--verification-for request "accept")
  (beeper-fake--verification-update '((state . "ready") (methods . ["sas"])))
  (beeper-fake--verification-response))

(defun beeper-fake--h-verification-cancel (request)
  "Answer POST .../cancel for REQUEST."
  (beeper-fake--verification-for request "cancel")
  (let ((input (beeper-fake--input request)))
    (beeper-fake--verification-update
     `((state . "cancelled")
       (error (code . ,(or (alist-get 'code input) "m.user"))
              (reason . ,(or (alist-get 'reason input) "Verification cancelled"))))))
  (beeper-fake--verification-response))

(defun beeper-fake--h-sas-start (request)
  "Answer POST .../sas/start for REQUEST."
  (beeper-fake--verification-for request "sas.start")
  (beeper-fake--after beeper-fake--verify-delay
                      (lambda ()
                        (beeper-fake--verification-update
                         `((state . "sas_ready")
                           (sas (emojis . ,(or (alist-get '_sasEmojis beeper-fake--app)
                                               "🐶🐱🦁🐎🦄🐷🐘"))
                                (decimals . ,(or (alist-get '_sasDecimals beeper-fake--app)
                                                 "1234 5678 9012")))))))
  (beeper-fake--verification-response))

(defun beeper-fake--h-sas-confirm (request)
  "Answer POST .../sas/confirm for REQUEST."
  (beeper-fake--verification-for request "sas.confirm")
  (beeper-fake--after beeper-fake--verify-delay #'beeper-fake--verification-done)
  (beeper-fake--verification-response))

(defun beeper-fake--h-qr-scan (request)
  "Answer POST /v1/app/setup/verifications/qr/scan for REQUEST."
  (beeper-fake--assert-logged-in)
  (let ((input (beeper-fake--input request)))
    (beeper-fake--validating (beeper-fake--v-string input 'data :required t :min 1)))
  (beeper-fake--after beeper-fake--verify-delay #'beeper-fake--verification-done)
  (beeper-fake--ok `((verification . ,(and beeper-fake--verification
                                           (beeper-fake--present-verification)))
                     (session . ,(beeper-fake--app-snapshot)))))

(defun beeper-fake--h-qr-confirm (request)
  "Answer POST .../qr/confirm-scanned for REQUEST."
  (beeper-fake--verification-for request "qr.confirmScanned")
  (beeper-fake--after beeper-fake--verify-delay #'beeper-fake--verification-done)
  (beeper-fake--verification-response))

;;;; Handlers: the beeper-el patch

(defun beeper-fake--h-patch-info (_request)
  "GET /beeper-el/info."
  (beeper-fake--ok `((name . "beeper-el") (serverVersion . ,beeper-fake--server-version))))

(defun beeper-fake--patch-chat (request)
  "The chat named in the patch REQUEST."
  (beeper-fake--require-chat (alist-get 'chatID (plist-get request :params))))

(defun beeper-fake--patch-body (request)
  "The JSON object body of REQUEST, or nil."
  (let ((body (plist-get request :body))) (and (consp body) (consp (car body)) body)))

(defun beeper-fake--h-accept (request)
  "Answer POST /beeper-el/chats/{chatID}/accept for REQUEST."
  (let ((chat (beeper-fake--patch-chat request)))
    (beeper-fake--set chat '_isMessageRequest :false)
    (beeper-fake--after beeper-fake--echo-delay (lambda () (beeper-fake--emit-chat (alist-get 'id chat))))
    (beeper-fake--ok '((success . t)))))

(defun beeper-fake--h-decline (request)
  "Answer POST /beeper-el/chats/{chatID}/decline for REQUEST."
  (let* ((chat (beeper-fake--patch-chat request)) (id (alist-get 'id chat)))
    (beeper-fake--after beeper-fake--echo-delay
                        (lambda ()
                          (remhash id beeper-fake--chats)
                          (remhash id beeper-fake--messages)
                          (beeper-fake--emit-chat id "chat.deleted")))
    (beeper-fake--ok '((success . t)))))

(defun beeper-fake--h-delete-chat (request)
  "Answer DELETE /beeper-el/chats/{chatID}?forEveryone=B for REQUEST.
A Matrix chat is left, and only for the user; a merged chat is refused."
  (let* ((flag (alist-get 'forEveryone (beeper-fake--query-input (plist-get request :query))))
         (everyone (equal flag "true"))
         (chat (beeper-fake--patch-chat request))
         (id (alist-get 'id chat))
         (matrix (equal (alist-get 'accountID chat) "matrix")))
    (unless (member flag '(nil "true" "false"))
      (beeper-fake--err 400 "INVALID_INPUT" "forEveryone must be true or false"))
    (when (alist-get 'merge chat)
      (beeper-fake--err 400 "NOT_SUPPORTED" "A merged chat cannot be deleted; unmerge it first"))
    (when (and matrix everyone)
      (beeper-fake--err 400 "NOT_SUPPORTED" "A Matrix chat can only be left, not deleted for everyone"))
    (beeper-fake--after beeper-fake--echo-delay
                        (lambda ()
                          (remhash id beeper-fake--chats)
                          (remhash id beeper-fake--messages)
                          (beeper-fake--emit-chat id "chat.deleted")))
    (beeper-fake--ok `((success . t) (left . ,(beeper-fake--bool matrix))))))

(defun beeper-fake--h-block (request)
  "Answer POST /beeper-el/chats/{chatID}/block for REQUEST."
  (let* ((body (beeper-fake--patch-body request))
         (participant (alist-get 'participantID body))
         (spam (alist-get 'reportSpam body)))
    (when (and (assq 'participantID body) (not (stringp participant)))
      (beeper-fake--err 400 "INVALID_INPUT" "participantID must be a string"))
    (when (and (assq 'reportSpam body) (not (memq spam '(t :false))))
      (beeper-fake--err 400 "INVALID_INPUT" "reportSpam must be a boolean"))
    (let* ((chat (beeper-fake--patch-chat request))
           (others (cl-remove-if (lambda (p) (or (beeper-fake--true (alist-get 'isSelf p))
                                                 (beeper-fake--exited-p p)))
                                 (beeper-fake--participants chat))))
      (when (equal (alist-get 'type chat) "group")
        (beeper-fake--err 400 "NOT_SUPPORTED" "Blocking is only supported in single chats"))
      (when (and participant others
                 (not (member participant (mapcar (lambda (p) (alist-get 'id p)) others))))
        (beeper-fake--err 400 "INVALID_INPUT" "participantID must be the other party of this chat"))
      (beeper-fake--after beeper-fake--echo-delay
                          (lambda ()
                            (dolist (p others) (beeper-fake--set p 'cannotMessage t))
                            (beeper-fake--emit-chat (alist-get 'id chat))))
      (beeper-fake--ok '((success . t))))))

(defun beeper-fake--h-typing (request)
  "Answer POST /beeper-el/chats/{chatID}/typing for REQUEST."
  (unless (memq (alist-get 'typing (beeper-fake--patch-body request)) '(t :false))
    (beeper-fake--err 400 "INVALID_INPUT" "typing must be a boolean"))
  (beeper-fake--patch-chat request)
  (beeper-fake--ok '((success . t))))

(defun beeper-fake--h-draft-sync (request)
  "Answer POST /beeper-el/drafts/sync for REQUEST.
The fake has no other devices: the choice only shows in the requests."
  (let ((enabled (alist-get 'enabled (beeper-fake--patch-body request))))
    (unless (memq enabled '(t :false))
      (beeper-fake--err 400 "INVALID_INPUT" "enabled must be true or false"))
    (beeper-fake--ok `((enabled . ,enabled)))))

(defun beeper-fake--h-poll-vote (request)
  "Answer POST .../messages/{messageID}/poll-vote (patched) for REQUEST."
  (let ((answers (alist-get 'answerIDs (beeper-fake--patch-body request))))
    (unless (and (vectorp answers) (cl-every #'stringp answers))
      (beeper-fake--err 400 "INVALID_INPUT" "answerIDs must be an array of strings"))
    (let* ((chat (beeper-fake--patch-chat request))
           (id (alist-get 'messageID (plist-get request :params)))
           (msg (or (beeper-fake--find-message (alist-get 'id chat) id)
                    (beeper-fake--err 404 "NOT_FOUND" "Message not found")))
           (poll (or (alist-get '_poll msg) (beeper-fake--err 400 "NOT_A_POLL" "Message is not a poll")))
           (valid (mapcar (lambda (a) (alist-get 'id a)) (alist-get 'answers poll)))
           (unique (delete-dups (append answers nil)))
           (unknown (cl-remove-if (lambda (a) (member a valid)) unique))
           (max (alist-get 'maxSelections poll))
           (self (beeper-fake--self-id chat)))
      (when (beeper-fake--true (alist-get 'isFinal poll))
        (beeper-fake--err 400 "POLL_ENDED" "Poll has ended"))
      (when unknown
        (beeper-fake--err 400 "INVALID_INPUT" (format "Unknown answer IDs: %s" (string-join unknown ", "))))
      (when (and (numberp max) (> (length unique) max))
        (beeper-fake--err 400 "INVALID_INPUT" (format "At most %d answers allowed" max)))
      (beeper-fake--after
       beeper-fake--echo-delay
       (lambda ()
         (beeper-fake--set poll 'responses
                           (cl-loop for a in valid
                                    for voters = (cl-remove self (beeper-fake--list
                                                                  (alist-get (intern a) (alist-get 'responses poll)))
                                                            :test #'equal)
                                    collect (cons (intern a) (vconcat voters (when (member a unique)
                                                                               (list self))))))
         (beeper-fake--emit-message msg)))
      (beeper-fake--ok '((success . t))))))

(defun beeper-fake--union-chat (request)
  "The merged chat named in the patch REQUEST, or the patch's 400."
  (let ((chat (beeper-fake--patch-chat request)))
    (unless (beeper-fake--union-p chat)
      (beeper-fake--err 400 "NOT_A_MERGED_CHAT" "Not a merged chat"))
    chat))

(defun beeper-fake--member-room-id (id current)
  "The chat ID that ID names: ID itself when in CURRENT, else resolved.
A local chat ID is accepted.  Nil when ID names no chat."
  (if (member id current) id
    (alist-get 'id (beeper-fake--lookup-chat id))))

(defun beeper-fake--check-mergeable (id union-id)
  "Signal the patch's 400 unless the chat ID may join the merged chat UNION-ID."
  (let ((chat (gethash id beeper-fake--chats))
        (other (beeper-fake--union-of id)))
    (cond ((beeper-fake--union-p chat)
           (beeper-fake--err 400 "INVALID_INPUT" (format "A merged chat cannot be a member: %s" id)))
          ((equal (alist-get 'type chat) "group")
           (beeper-fake--err 400 "INVALID_INPUT" (format "Only single chats can be merged: %s" id)))
          ((and other (not (equal (alist-get 'id other) union-id)))
           (beeper-fake--err 400 "INVALID_INPUT" (format "Already in another merged chat: %s" id))))))

(defun beeper-fake--h-merge-members (request)
  "Answer POST /beeper-el/chats/{chatID}/merge/members for REQUEST.
The members become the request's chatIDs once the union's state
comes back from the homeserver; then, as the patch forwards the
server's union_child_updated, the merged chat and each member added
or removed are announced."
  (let ((ids (alist-get 'chatIDs (beeper-fake--patch-body request))))
    (unless (and (vectorp ids) (> (length ids) 0)
                 (cl-every (lambda (id) (and (stringp id) (not (string-empty-p id)))) ids))
      (beeper-fake--err 400 "INVALID_INPUT" "chatIDs must be a non-empty array of chat IDs"))
    (let* ((union (beeper-fake--union-chat request))
           (union-id (alist-get 'id union))
           (current (beeper-fake--union-members union))
           (wanted nil))
      (dolist (id (append ids nil))
        (let ((room (or (beeper-fake--member-room-id id current)
                        (beeper-fake--err 404 "NOT_FOUND" (format "Chat not found: %s" id)))))
          (when (equal room union-id)
            (beeper-fake--err 400 "INVALID_INPUT" "A merged chat cannot be its own member"))
          (unless (member room current) (beeper-fake--check-mergeable room union-id))
          (unless (member room wanted) (setq wanted (append wanted (list room))))))
      (let ((added (cl-remove-if (lambda (id) (member id current)) wanted))
            (removed (cl-remove-if (lambda (id) (member id wanted)) current)))
        (when (or added removed)
          (beeper-fake--after
           beeper-fake--echo-delay
           (lambda ()
             (beeper-fake--set (alist-get 'merge union) 'chatIDs
                               (vconcat (cl-remove-if (lambda (id) (member id removed))
                                                      (beeper-fake--union-members union))
                                        added))
             (dolist (id (cons union-id (append added removed)))
               (beeper-fake--emit-chat id)))))
        (beeper-fake--ok `((success . t) (added . ,(vconcat added)) (removed . ,(vconcat removed))))))))

(defun beeper-fake--h-merge-default (request)
  "Answer POST /beeper-el/chats/{chatID}/merge/default for REQUEST.
A local thread prop: set at once, and nothing is announced."
  (let ((member (alist-get 'chatID (beeper-fake--patch-body request))))
    (unless (and (stringp member) (not (string-empty-p member)))
      (beeper-fake--err 400 "INVALID_INPUT" "chatID must be a chat ID"))
    (let* ((union (beeper-fake--union-chat request))
           (current (beeper-fake--union-members union))
           (room (beeper-fake--member-room-id member current)))
      (unless (member room current)
        (beeper-fake--err 400 "INVALID_INPUT" "chatID is not a member of this merged chat"))
      (beeper-fake--set (alist-get 'merge union) 'defaultChatID room)
      (beeper-fake--ok '((success . t))))))

(defun beeper-fake--h-merge-name (request)
  "Answer POST /beeper-el/chats/{chatID}/merge/name for REQUEST."
  (let* ((name (alist-get 'name (beeper-fake--patch-body request)))
         (trimmed (if (stringp name) (string-trim name) "")))
    (when (string-empty-p trimmed)
      (beeper-fake--err 400 "INVALID_INPUT" "name must be a non-empty string"))
    (let ((union (beeper-fake--union-chat request)))
      (beeper-fake--answer-when-saved
       union
       (lambda ()
         (beeper-fake--sync (alist-get 'id union)
                            (lambda () (beeper-fake--set union 'title trimmed))))
       (lambda (chat) `((success . t) (chat . ,chat)))))))

;;;; Handlers: the Matrix proxy

(defun beeper-fake--h-create-room (request)
  "Answer POST /_matrix/client/v3/createRoom for REQUEST.
The homeserver takes any body; the room reaches the server, which
announces it, after the echo delay.  A `com.beeper.union' room is a
merged chat whose members are the `m.space.child' state keys with
content; any other room is a group with only the user (inferred)."
  (let* ((body (beeper-fake--patch-body request))
         (union (equal (alist-get 'type (alist-get 'creation_content body))
                       "com.beeper.union"))
         (state (beeper-fake--list (alist-get 'initial_state body)))
         (name (cl-loop for event in state
                        when (equal (alist-get 'type event) "m.room.name")
                        return (alist-get 'name (alist-get 'content event))))
         (members (cl-loop for event in state
                           when (and (equal (alist-get 'type event) "m.space.child")
                                     (alist-get 'content event))
                           collect (alist-get 'state_key event)))
         (id (beeper-fake--new-chat-id "matrix")))
    (beeper-fake--after
     beeper-fake--echo-delay
     (lambda ()
       (let ((chat (beeper-fake--make-chat "matrix" (if union "single" "group")
                                           (or name "") nil id)))
         (when union
           (beeper-fake--set chat 'merge `((chatIDs . ,(vconcat members))))))
       (beeper-fake--emit-chat id)))
    (beeper-fake--ok `((room_id . ,id)))))

(defun beeper-fake--h-leave (request)
  "Answer POST /_matrix/client/v3/rooms/{roomID}/leave for REQUEST.
The room leaves the server, which announces it, after the echo delay.
For a merged chat only its own room changes: its members, whose
`mergedIntoChatID' is computed, are listed again with no event of
their own (inferred)."
  (let ((id (alist-get 'roomID (plist-get request :params))))
    (unless (gethash id beeper-fake--chats)
      (beeper-fake--err 403 "M_FORBIDDEN" (format "User not in room %s" id)))
    (beeper-fake--after beeper-fake--echo-delay
                        (lambda ()
                          (remhash id beeper-fake--chats)
                          (remhash id beeper-fake--messages)
                          (beeper-fake--emit-chat id "chat.deleted")))
    (beeper-fake--ok '())))

;;;; Routes

(defun beeper-fake--routes ()
  "Routes as (METHOD PATTERN HANDLER AUTH), in the server's order."
  (append
   (when beeper-fake--patched
     '(("GET" ("beeper-el" "info") beeper-fake--h-patch-info none)
       ("POST" ("beeper-el" "chats" chatID "accept") beeper-fake--h-accept auth)
       ("POST" ("beeper-el" "chats" chatID "decline") beeper-fake--h-decline auth)
       ("DELETE" ("beeper-el" "chats" chatID) beeper-fake--h-delete-chat auth)
       ("POST" ("beeper-el" "chats" chatID "block") beeper-fake--h-block auth)
       ("POST" ("beeper-el" "chats" chatID "typing") beeper-fake--h-typing auth)
       ("POST" ("beeper-el" "drafts" "sync") beeper-fake--h-draft-sync auth)
       ("POST" ("beeper-el" "chats" chatID "messages" messageID "poll-vote")
        beeper-fake--h-poll-vote auth)
       ("POST" ("beeper-el" "chats" chatID "merge" "members") beeper-fake--h-merge-members auth)
       ("POST" ("beeper-el" "chats" chatID "merge" "default") beeper-fake--h-merge-default auth)
       ("POST" ("beeper-el" "chats" chatID "merge" "name") beeper-fake--h-merge-name auth)))
   '(("GET" () beeper-fake--h-root none)
     ("GET" ("v1" "info") beeper-fake--h-info none)
     ("POST" ("_matrix" "client" "v3" "createRoom") beeper-fake--h-create-room auth)
     ("POST" ("_matrix" "client" "v3" "rooms" roomID "leave") beeper-fake--h-leave auth)
     ("GET" ("v1" "app" "setup") beeper-fake--h-setup-get none)
     ("POST" ("v1" "app" "setup" "start") beeper-fake--h-setup-start none)
     ("POST" ("v1" "app" "setup" "email") beeper-fake--h-setup-email none)
     ("POST" ("v1" "app" "setup" "response") beeper-fake--h-setup-response none)
     ("POST" ("v1" "app" "setup" "register") beeper-fake--h-setup-register none)
     ("POST" ("v1" "app" "setup" "verification" "recovery-key") beeper-fake--h-setup-recovery auth)
     ("POST" ("v1" "app" "setup" "verification" "recovery-key" "reset")
      beeper-fake--h-setup-recovery-reset auth)
     ("POST" ("v1" "app" "setup" "verification" "recovery-key" "reset" "confirm")
      beeper-fake--h-setup-recovery-confirm auth)
     ("GET" ("v1" "app" "setup" "verifications") beeper-fake--h-verifications auth)
     ("POST" ("v1" "app" "setup" "verifications") beeper-fake--h-verification-create auth)
     ("POST" ("v1" "app" "setup" "verifications" "qr" "scan") beeper-fake--h-qr-scan auth)
     ("GET" ("v1" "app" "setup" "verifications" verificationID) beeper-fake--h-verification auth)
     ("POST" ("v1" "app" "setup" "verifications" verificationID "accept")
      beeper-fake--h-verification-accept auth)
     ("POST" ("v1" "app" "setup" "verifications" verificationID "cancel")
      beeper-fake--h-verification-cancel auth)
     ("POST" ("v1" "app" "setup" "verifications" verificationID "qr" "confirm-scanned")
      beeper-fake--h-qr-confirm auth)
     ("POST" ("v1" "app" "setup" "verifications" verificationID "sas" "start")
      beeper-fake--h-sas-start auth)
     ("POST" ("v1" "app" "setup" "verifications" verificationID "sas" "confirm")
      beeper-fake--h-sas-confirm auth)
     ("POST" ("v1" "assets" "upload") beeper-fake--h-upload auth)
     ("GET" ("v1" "assets" "serve") beeper-fake--h-serve none)
     ("DELETE" ("v1" "chats" chatID "messages" messageID "reactions") beeper-fake--h-unreact auth)
     ("GET" ("v1" "accounts") beeper-fake--h-accounts auth)
     ("GET" ("v1" "accounts" accountID) beeper-fake--h-account auth)
     ("GET" ("v1" "bridges") beeper-fake--h-bridges auth)
     ("GET" ("v1" "bridges" bridgeID) beeper-fake--h-bridge auth)
     ("GET" ("v1" "bridges" bridgeID "capabilities") beeper-fake--h-bridge-capabilities auth)
     ("GET" ("v1" "bridges" bridgeID "login-flows") beeper-fake--h-login-flows auth)
     ("GET" ("v1" "bridges" bridgeID "logins") beeper-fake--h-logins auth)
     ("GET" ("v1" "bridges" bridgeID "logins" loginID) beeper-fake--h-login auth)
     ("POST" ("v1" "bridges" bridgeID "logins" loginID "remove") beeper-fake--h-login-remove auth)
     ("POST" ("v1" "bridges" bridgeID "login-sessions") beeper-fake--h-session-create auth)
     ("GET" ("v1" "bridges" bridgeID "login-sessions" loginSessionID) beeper-fake--h-session-get auth)
     ("POST" ("v1" "bridges" bridgeID "login-sessions" loginSessionID "steps" stepID)
      beeper-fake--h-session-step auth)
     ("DELETE" ("v1" "bridges" bridgeID "login-sessions" loginSessionID)
      beeper-fake--h-session-cancel auth)
     ("GET" ("v1" "messages" "search") beeper-fake--h-search-messages auth)
     ("GET" ("v1" "chats" "search") beeper-fake--h-search-chats auth)
     ("GET" ("v1" "labels") beeper-fake--h-labels auth)
     ("GET" ("v1" "accounts" accountID "contacts") beeper-fake--h-contacts auth)
     ("GET" ("v1" "accounts" accountID "contacts" "list") beeper-fake--h-contacts-list auth)
     ("GET" ("v1" "search") beeper-fake--h-search auth)
     ("GET" ("v1" "chats") beeper-fake--h-list-chats auth)
     ("POST" ("v1" "chats") beeper-fake--h-create-chat auth)
     ("POST" ("v1" "chats" "start") beeper-fake--h-start-chat auth)
     ("GET" ("v1" "chats" chatID) beeper-fake--h-get-chat auth)
     ("POST" ("v1" "chats" chatID "archive") beeper-fake--h-archive auth)
     ("PATCH" ("v1" "chats" chatID) beeper-fake--h-patch-chat auth)
     ("POST" ("v1" "chats" chatID "reminders") beeper-fake--h-reminders auth)
     ("DELETE" ("v1" "chats" chatID "reminders") beeper-fake--h-reminders auth)
     ("POST" ("v1" "chats" chatID "read") beeper-fake--h-read auth)
     ("POST" ("v1" "chats" chatID "unread") beeper-fake--h-unread auth)
     ("POST" ("v1" "chats" chatID "notify-anyway") beeper-fake--h-notify-anyway auth)
     ("GET" ("v1" "chats" chatID "messages") beeper-fake--h-list-messages auth)
     ("POST" ("v1" "chats" chatID "messages") beeper-fake--h-send auth)
     ("GET" ("v1" "chats" chatID "messages" messageID) beeper-fake--h-get-message auth)
     ("PUT" ("v1" "chats" chatID "messages" messageID) beeper-fake--h-edit auth)
     ("DELETE" ("v1" "chats" chatID "messages" messageID) beeper-fake--h-delete auth)
     ("POST" ("v1" "chats" chatID "messages" messageID "reactions") beeper-fake--h-react auth)
     ("DELETE" ("v1" "chats" chatID "messages" messageID "reactions" reactionKey)
      beeper-fake--h-unreact auth)
     ("POST" ("v1" "assets" "download") beeper-fake--h-download auth)
     ("POST" ("v1" "assets" "upload" "base64") beeper-fake--h-upload-base64 auth))))

;;;; Control API

(defun beeper-fake--track-connection (_server client _message)
  "Remember the accepted CLIENT connection."
  (set-process-coding-system client 'binary 'binary)
  (push client beeper-fake--connections))

(defun beeper-fake--sentinel (proc _change)
  "Forget the HTTP connection PROC once closed."
  (unless (process-live-p proc)
    (setq beeper-fake--connections (delq proc beeper-fake--connections))))

(defun beeper-fake-start (&rest args)
  "Start the fake Beeper Server and return its port.
ARGS are keywords: `:port' (0, the default, picks a free one),
`:world' (a JSON file, default test/fixtures/world.json next to this
library) and `:patched' (serve the beeper-el patch routes and the
richer records).  A running fake is stopped first."
  (when beeper-fake--server (beeper-fake-stop))
  (beeper-fake--load-world (or (plist-get args :world)
                               (expand-file-name "fixtures/world.json" beeper-fake--library-dir)))
  (setq beeper-fake--patched (plist-get args :patched)
        beeper-fake--valid-token beeper-fake-token
        beeper-fake--requests nil
        beeper-fake--failures nil
        beeper-fake--delay 0
        beeper-fake--login-wait 0
        beeper-fake--send-outcome 'sent
        beeper-fake--clients nil
        beeper-fake--connections nil
        beeper-fake--ws-queues nil
        beeper-fake--unsaved nil)
  (setq beeper-fake--server
        (make-network-process :name "beeper-fake" :server t :host "127.0.0.1" :family 'ipv4
                              :service (or (plist-get args :port) 0) :coding 'binary :noquery t
                              :filter #'beeper-fake--filter :sentinel #'beeper-fake--sentinel
                              :log #'beeper-fake--track-connection))
  ;; Made once the server listens: a start that fails, as on a port
  ;; in use, leaves no directory behind.
  (setq beeper-fake--tmpdir (make-temp-file "beeper-fake-" t)
        beeper-fake--port (process-contact beeper-fake--server :service)))

(defun beeper-fake-stop ()
  "Stop the fake server, closing every connection and removing its files."
  (mapc #'cancel-timer beeper-fake--timers)
  (setq beeper-fake--timers nil
        beeper-fake--ws-queues nil
        beeper-fake--unsaved nil
        beeper-fake--accounts-push-pending nil)
  (dolist (client beeper-fake--clients)
    (let ((proc (websocket-conn (beeper-fake--client-ws client))))
      (when (process-live-p proc) (delete-process proc))))
  (dolist (proc beeper-fake--connections)
    (when (process-live-p proc) (delete-process proc)))
  (when (process-live-p beeper-fake--server) (delete-process beeper-fake--server))
  (when (and beeper-fake--tmpdir (file-directory-p beeper-fake--tmpdir))
    (delete-directory beeper-fake--tmpdir t))
  (setq beeper-fake--server nil beeper-fake--port nil beeper-fake--clients nil
        beeper-fake--connections nil beeper-fake--tmpdir nil))

(defun beeper-fake-url ()
  "The fake server's base URL, \"http://127.0.0.1:PORT\"."
  (format "http://127.0.0.1:%d" beeper-fake--port))

(defun beeper-fake-requests ()
  "HTTP requests received so far, oldest first.
Each is a plist (:method METHOD :path PATH :query ALIST :body JSON),
PATH percent-decoded, ALIST of (NAME . VALUE) strings, JSON parsed
into alists and vectors (nil without a JSON body)."
  (reverse beeper-fake--requests))

(defun beeper-fake-clear-requests ()
  "Forget the requests received so far."
  (setq beeper-fake--requests nil))

(defun beeper-fake-fail (method path-regexp status &optional code message count
                                details)
  "Make the next COUNT requests for METHOD on PATH-REGEXP fail with STATUS.
COUNT defaults to 1.  The body is the server's error body with CODE
and MESSAGE, which default to what the server sends for STATUS, and
DETAILS when non-nil; see `beeper-fake-sdk-error'.  PATH-REGEXP is
matched against the percent-decoded path."
  (setq beeper-fake--failures
        (append beeper-fake--failures
                (list (list :method method :regexp path-regexp :status status
                            :code code :message message :count (or count 1)
                            :details details)))))

(defun beeper-fake-sdk-error (sdk-method internal &optional display)
  "Return the details of a TOOL_EXECUTION_ERROR from SDK-METHOD.
The server sends the SDK's error as it is (createErrorResponse): its
SDKError's own fields, INTERNAL, the bridge's words, and DISPLAY, the
words meant for the user, empty when there are none."
  `((internalError . ,internal) (displayError . ,(or display ""))
    (canRetry . :false) (methodName . ,sdk-method) (name . "SDKError")))

(defun beeper-fake-login-wait (seconds)
  "Hold every display_and_wait login step for SECONDS before answering.
0, the default, answers at once, as if the code was scanned already."
  (setq beeper-fake--login-wait seconds))

(defun beeper-fake-delay (seconds)
  "Delay every HTTP response by SECONDS; 0 stops delaying."
  (setq beeper-fake--delay seconds))

(defun beeper-fake-send-outcome (outcome)
  "Set what the next message send does.
OUTCOME is `sent', `failed', `pending' or `lost'.  `sent' confirms
it, `failed' reports FAIL_PERMANENT (or fails the request in a Matrix
chat, which has no send status), `pending' never confirms it, and
`lost' answers the request but never records the message, as when
the server dies before the homeserver echoes it."
  (unless (memq outcome '(sent failed pending lost))
    (error "Unknown send outcome: %S" outcome))
  (setq beeper-fake--send-outcome outcome))

(defun beeper-fake-receive (chat-id text &rest keys)
  "Deliver an incoming message with TEXT to CHAT-ID and return it as served.
KEYS: `:sender-id' (default the first other participant), `:html'
\(the stored HTML; default TEXT escaped), `:attachments' (a list of
attachment alists), `:reply-to' (a message ID), `:mentions-self' and
`:quiet'.  Sends message.upserted then chat.upserted, as the server
usually does; with `:quiet' only message.upserted, as the server does
for the first message in a chat a bridge has just created."
  (let* ((chat (or (gethash chat-id beeper-fake--chats) (error "No chat %s" chat-id)))
         (self (beeper-fake--self-id chat))
         (sender (or (plist-get keys :sender-id)
                     (alist-get 'id (cl-find-if-not (lambda (p) (beeper-fake--true (alist-get 'isSelf p)))
                                                    (beeper-fake--active-participants chat)))
                     "@someone:beeper.local"))
         (attachments (plist-get keys :attachments))
         (html (or (plist-get keys :html) (and text (beeper-fake--escape text))))
         (msg (beeper-fake--new-message
               chat :sender sender :text html
               :type (if attachments (cdr (beeper-fake--attachment-type
                                           (or (alist-get 'mimeType (car attachments)) "")))
                       "TEXT")
               :attachments attachments :reply (plist-get keys :reply-to)
               :mentions (and (plist-get keys :mentions-self) (list self)))))
    (beeper-fake--append-message chat msg)
    (beeper-fake--emit-message msg)
    (unless (plist-get keys :quiet)
      (beeper-fake--emit-chat chat-id))
    (beeper-fake--present-message msg chat)))

(defun beeper-fake-read-by (chat-id participant-id message-id)
  "Move PARTICIPANT-ID's read receipt in CHAT-ID to message MESSAGE-ID.
Their `seen' leaves the message it was on for MESSAGE-ID, stamped
now, and message.upserted goes out with MESSAGE-ID's event ID, as the
server sends for another person's receipt (EventSyncContext, case
m.receipt: message_seen).  A receipt only moves forward: one already
at MESSAGE-ID or past it stays.  Return the message as served."
  (let* ((chat (or (gethash chat-id beeper-fake--chats) (error "No chat %s" chat-id)))
         (msgs (beeper-fake--chat-messages chat-id))
         (msg (or (beeper-fake--find-message chat-id message-id t)
                  (error "No message %s" message-id)))
         (key (intern participant-id))
         (at (cl-find-if (lambda (m) (assq key (beeper-fake--val (alist-get 'seen m))))
                         msgs)))
    (unless (and at (>= (beeper-fake--sk at) (beeper-fake--sk msg)))
      (when at
        (beeper-fake--set at 'seen (assq-delete-all key (alist-get 'seen at))))
      (beeper-fake--set msg 'seen
                        (append (beeper-fake--val (alist-get 'seen msg))
                                (list (cons key (beeper-fake--iso)))))
      (beeper-fake--emit-message msg (list (alist-get '_eventID msg))))
    (beeper-fake--present-message msg chat)))

(defun beeper-fake-add-older-messages (chat-id n)
  "Give CHAT-ID N more messages, older than all its others, sending nothing.
They copy its oldest message, a minute apart before it, with lower sort
keys and the text \"Old message I\".  Return their IDs, oldest first."
  (let* ((msgs (beeper-fake--chat-messages chat-id))
         (oldest (or (car msgs) (error "No messages in %s" chat-id)))
         (ms (beeper-fake--ms (alist-get 'timestamp oldest)))
         (sk (beeper-fake--sk oldest))
         (older (cl-loop for i from n downto 1
                         collect (let ((m (copy-tree oldest)))
                                   (beeper-fake--set m 'id (format "9%05d" i))
                                   (beeper-fake--set m '_eventID (format "$grown%d" i))
                                   (beeper-fake--set m 'sortKey (number-to-string (- sk i)))
                                   (beeper-fake--set m 'timestamp
                                                     (beeper-fake--iso (- ms (* i 60000))))
                                   (beeper-fake--set m 'text (format "Old message %d" i))
                                   m))))
    (puthash chat-id (append older msgs) beeper-fake--messages)
    (mapcar (lambda (m) (alist-get 'id m)) older)))

(defun beeper-fake-delete-chat (chat-id)
  "Remove CHAT-ID and its messages, as leaving it elsewhere does.
Send chat.deleted for it.  A merged chat listing it keeps it in its
members, as the server keeps the merged room's `m.space.child' state:
the server only serves members on this device."
  (unless (gethash chat-id beeper-fake--chats) (error "No chat %s" chat-id))
  (remhash chat-id beeper-fake--chats)
  (remhash chat-id beeper-fake--messages)
  (beeper-fake--emit-chat chat-id "chat.deleted"))

(defun beeper-fake-update-chat (chat-id alist)
  "Set the fields in ALIST on chat CHAT-ID and send chat.upserted."
  (let ((chat (or (gethash chat-id beeper-fake--chats) (error "No chat %s" chat-id))))
    (dolist (pair alist) (beeper-fake--set chat (car pair) (cdr pair)))
    (beeper-fake--emit-chat chat-id)
    (beeper-fake--present-chat chat :preview t)))

(defun beeper-fake-emit (alist)
  "Send the event ALIST to every WebSocket client, adding `seq' and `ts'."
  (dolist (client beeper-fake--clients)
    (beeper-fake--ws-send client (append (cl-remove-if (lambda (p) (memq (car p) '(seq ts))) alist)
                                         `((seq . ,(cl-incf (beeper-fake--client-seq client)))
                                           (ts . ,(or (alist-get 'ts alist) (beeper-fake--iso))))))))

(defun beeper-fake-set-account-status (account-id status &optional text)
  "Set ACCOUNT-ID's status to STATUS and its status text to TEXT.
This is what a bridge reporting a new state does.  STATUS is one of
the API's account statuses, such as \"disconnected\"; nil TEXT removes
the status text.  A patched fake then sends accounts.updated."
  (let ((account (or (beeper-fake--account account-id)
                     (error "No account %s" account-id))))
    (beeper-fake--set account 'status status)
    (if text
        (beeper-fake--set account 'statusText text)
      (beeper-fake--unset account 'statusText))
    (beeper-fake--accounts-changed)))

(defun beeper-fake-add-account (account)
  "Add ACCOUNT, a GET /v1/accounts record, as a login on another device does.
A patched fake then sends accounts.updated."
  (when (beeper-fake--account (alist-get 'accountID account))
    (error "Account %s exists" (alist-get 'accountID account)))
  (setq beeper-fake--accounts (append beeper-fake--accounts
                                      (list (copy-tree account))))
  (beeper-fake--accounts-changed))

(defun beeper-fake-skip-seq (n)
  "Advance every client's `seq' by N, so that the next event has a gap."
  (dolist (client beeper-fake--clients)
    (cl-incf (beeper-fake--client-seq client) n)))

(defun beeper-fake-drop-websockets ()
  "Close every WebSocket connection, as a server restart would."
  (dolist (client beeper-fake--clients)
    (let ((ws (beeper-fake--client-ws client)))
      (when (websocket-openp ws) (websocket-close ws))))
  (setq beeper-fake--clients nil))

(defun beeper-fake-typing (chat-id participant-id typing)
  "Send chat.typing for PARTICIPANT-ID in CHAT-ID; non-nil TYPING means started.
Only on a patched fake, and only to clients subscribed to CHAT-ID."
  (unless beeper-fake--patched (error "Typing events need a patched fake"))
  (let ((ts (beeper-fake--iso)))
    (dolist (client beeper-fake--clients)
      (when (beeper-fake--subscribed-p client chat-id)
        (beeper-fake--ws-send client `((type . "chat.typing")
                                       (seq . ,(cl-incf (beeper-fake--client-seq client)))
                                       (ts . ,ts) (chatID . ,chat-id) (participantID . ,participant-id)
                                       (typing . ,(beeper-fake--bool typing))
                                       (durationMs . ,(if typing 60000 0))))))))

(defun beeper-fake-scan-qr ()
  "Have the other device scan this device's QR code.
The verification must be ready and offer a QR code."
  (unless (and beeper-fake--verification
               (equal (alist-get 'state beeper-fake--verification) "ready")
               (alist-get 'qr beeper-fake--verification))
    (error "No QR code to scan"))
  (beeper-fake--verification-update '((state . "qr_scanned"))))

(defun beeper-fake-chat (chat-id)
  "The chat CHAT-ID as GET /v1/chats lists it, or nil when gone."
  (let ((chat (gethash chat-id beeper-fake--chats)))
    (and chat (beeper-fake--present-chat chat :preview t))))

(defun beeper-fake-messages (chat-id)
  "The messages of CHAT-ID as served, oldest first."
  (let ((chat (gethash chat-id beeper-fake--chats)))
    (and chat (mapcar (lambda (m) (beeper-fake--present-message m chat))
                      (beeper-fake--chat-messages chat-id)))))

(defun beeper-fake-serve-batch ()
  "Serve on the port given on the command line until killed.
The arguments after the function are PORT, optionally \"patched\",
and optionally the world file to load (any other argument)."
  (let* ((args command-line-args-left)
         (world (seq-find (lambda (a) (not (equal a "patched"))) (cdr args)))
         (port (beeper-fake-start :port (string-to-number (or (car args) "0"))
                                  :patched (member "patched" (cdr args))
                                  :world (and world (expand-file-name world)))))
    (setq command-line-args-left nil)
    (add-hook 'kill-emacs-hook #'beeper-fake-stop)
    ;; `princ' to stdout stays buffered in batch; this is written at once.
    (send-string-to-terminal (format "beeper-fake listening on %d\n" port))
    (while t (accept-process-output nil 1))))

(provide 'beeper-fake)
;;; beeper-fake.el ends here
