;;; beeper-store.el --- In-memory state and its change events  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Oleksii Sadovyi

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

;; The one copy of every chat and account, the connection state, and
;; the code that keeps them current: the initial load, the WebSocket
;; events, reconnecting, and the resynchronisation that at-most-once
;; delivery makes necessary after a reconnect or a gap in `seq'.
;;
;; Messages live in chat buffers; the store hands message events to
;; `beeper-store-message-functions'.  It keeps only chat previews and
;; the stand-ins for sent messages the server has no record of yet.
;;
;; `beeper-report' is here too, as every part of beeper loads this file:
;; it tells how an action went, through `beeper-report-functions' or
;; else in the echo area.
;;
;; The server sends events about a merged chat's messages and typing
;; under its member chats' IDs only, so the store passes each of them
;; on under the merged chat's ID as well.

;;; Code:

(require 'cl-lib)
(require 'beeper-api)

(defvar beeper-account-poll-interval 180
  "Seconds between checks of account health.
A server with the beeper.el patch also says at once when an account
changes; a stock server says nothing, see
`beeper-account-trouble-poll-interval'.")

(defvar beeper-account-trouble-poll-interval 15
  "Seconds between checks while an account is in trouble on a stock server.
Without the beeper.el patch the server does not say when an account
recovers, so while one is disconnected or needs a reconnect, accounts
are checked this often instead of every `beeper-account-poll-interval'.")

(defcustom beeper-sync-drafts t
  "Non-nil means share drafts with your other devices.
A draft left here then shows in Beeper on your phone and computers,
and one left there shows here, as Beeper's own apps share them.  Nil
keeps drafts on this server.  Needs a server with the beeper.el patch;
a stock server keeps no drafts at all."
  :type 'boolean
  :group 'beeper-input
  :initialize #'custom-initialize-default
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (and (beeper-store-ready-p) (beeper-store-patched-p))
           (beeper-store--send-sync-drafts))))

;;;; State

(defvar beeper-store--chats (make-hash-table :test #'equal)
  "Chat ID to `beeper-chat'.  The only copy of each chat.")

(defvar beeper-store--accounts nil
  "List of `beeper-account', in the server's order.")

(defvar beeper-store--labels nil
  "The user's labels, as raw alists.")

(defvar beeper-store--chat-buffers (make-hash-table :test #'equal)
  "Chat ID to the buffer showing it.")

(defvar beeper-store--typing (make-hash-table :test #'equal)
  "Chat ID to an alist of (PARTICIPANT-ID . TIMER) for people typing.")

(defvar beeper-store--newest-sort (make-hash-table :test #'equal)
  "Chat ID to the highest message sort number seen.
Used to tell a new message from an update to an old one.")

(defvar beeper-store--merged-of (make-hash-table :test #'equal)
  "Member chat ID to the ID of the merged chat it belongs to.
Filled from each merged chat's member list and from each member's own
`mergedIntoChatID', so whichever arrives first is enough.")

(defvar beeper-store--members-asked (make-hash-table :test #'equal)
  "Member chat IDs the store fetched on its own since connecting.
Each is asked for once, so a member not on this device costs one
request per connection, not one per refetch of its merged chat.")

(defvar beeper-store--merged-refreshes (make-hash-table :test #'equal)
  "Merged chat ID to the timer that refetches it after member changes.")

(defvar beeper-store--merged-refresh-delay 0.5
  "Seconds a merged chat's refetch waits, so a burst of changes costs one.")

(defvar beeper-store--activity-checks (make-hash-table :test #'equal)
  "Chat ID to (TIMER . TIME), TIME being that of its newest new message.
See `beeper-store--check-activity-soon'.")

(defvar beeper-store--activity-check-delay 0.5
  "Seconds after a new message before its chat's activity is checked.")

(defvar beeper-store--capabilities nil
  "Plist of server capabilities: :server-version, :patched.")

(defvar beeper-store-expect-seconds 3
  "Seconds a read or unread mark just made outweighs stale copies.
See `beeper-store--expect-mark'.")

(defvar beeper-store--expected (make-hash-table :test #'equal)
  "Chat ID to the mark the user just made on it, a plist.
:until is when it stops counting, in float seconds; :marked-unread is
the flag set, t or nil; :read-from, after a read through the latest
message, is the read position a stale copy still has.")

(defvar beeper-connection-state nil
  "State of the connection to the server.
One of nil (not connected), `connecting', `ready', `reconnecting',
`server-not-running', `needs-login' and `unauthorized' (the server
refused the access token; see `beeper-store-resume').")

(defvar beeper-store-loading nil
  "Non-nil while the chat list is being loaded.
Its value is the number of chats received so far.")

(defvar beeper-store--seq nil
  "The last WebSocket `seq' seen on this connection.")

(defvar beeper-store--reconnect-timer nil)
(defvar beeper-store--reconnect-delay 1)
(defvar beeper-store--account-timer nil
  "Timer for the next check of the accounts.")
(defvar beeper-store--accounts-push-timer nil
  "Timer for the refetch of accounts after the server said they changed.")
(defvar beeper-store--accounts-push-delay 0.3
  "Seconds a refetch of accounts waits, so a burst of changes costs one.")
(defvar beeper-store--load-seen nil
  "During a chat list load, a hash table of chat IDs stored since it began.")
(defvar beeper-store--load-state nil
  "Whether a chat list load runs: nil, `running', or `again' if another is due.")
(defvar beeper-store--chat-fetches (make-hash-table :test #'equal)
  "Chat ID to the fetch of it running, a cons made for that fetch.
Its car is non-nil if another fetch is due.  An answer is acted on
only while its fetch is the one here: see `beeper-store-refresh-chat'.")
(defvar beeper-store--preview-fetches (make-hash-table :test #'equal)
  "Merged chat ID to the state of the fetch of its newest message.
That is t while it runs, `again' if another is due, or, after an
answer with no message, the member IDs it was asked with.  See
`beeper-store--fetch-merged-preview'.")
(defvar beeper-store--preview-fills (make-hash-table :test #'equal)
  "Chat ID to the ID of the preview last fetched for.
Cleared on resync, as that message may have changed since.  See
`beeper-store--fill-preview'.")
(defvar beeper-store--connected-at nil
  "When the current connection was started, as float seconds, or nil.")
(defvar beeper-store--held (make-hash-table :test #'equal)
  "Chat ID to (TIMER . MSGS): new messages waiting for their chat's fetch.")
(defvar beeper-store--hold-seconds 30
  "Seconds new messages wait for their chat's fetch before being dropped.")
(defvar beeper-store--generation 0
  "Incremented on every connect and disconnect.
Timers, WebSocket events and request failures of an older connection
compare it and do nothing.  An answer to a request made while one was
open reaches only ELSE, as a `closed' error, see `beeper-api-request'.")
(defvar beeper-store--outgoing (make-hash-table :test #'equal)
  "Chat ID to the messages sent there that the server has not shown.
Each is a `beeper-msg' with OUTGOING set, oldest first.  The server
keeps no record of a message until its homeserver echoes it, so one
sent just before the server died would otherwise vanish.")

;;;; Hooks

(defvar beeper-chat-updated-functions nil
  "Abnormal hook run with OLD and NEW when a chat changes.
OLD is nil for a chat that is new to the store; NEW is nil for a chat
that went away.  Both are `beeper-chat' structs.")

(defvar beeper-message-received-functions nil
  "Abnormal hook run with MSG and CHAT for each newly arrived message.
Only new messages from other people, arriving live, run it: not the
user's own, not edits to older ones, nor history loaded later.
Hidden messages, reactions and changes to the room run it too.  Use
it to react to a new message whether or not its chat is open.  To
notify, define which messages matter with
`beeper-notify-important-function' and act on those selected with
`beeper-notify-functions'.  For every upsert, delete and drop, see
`beeper-store-message-functions'; for changes as an open chat buffer
shows them, `beeper-chat-message-functions'.")

(defvar beeper-connection-state-functions nil
  "Abnormal hook run with the new value of `beeper-connection-state'.")

(defvar beeper-typing-functions nil
  "Abnormal hook run with CHAT-ID and the list of participant IDs typing.
A change in a member of a merged chat runs it again for the merged
chat, with everyone typing in any of its members.")

(defvar beeper-store-message-functions nil
  "Abnormal hook run with CHAT-ID, KIND and DATA for message events.
This is the low-level hook: it runs for every event in every chat,
open or not, including edits and the user's own messages.  For new
messages from others, use `beeper-message-received-functions'; for
changes applied to an open chat buffer, `beeper-chat-message-functions'.
KIND is `upsert' with a list of `beeper-msg', or `delete' or `drop'
with a list of message IDs: `delete' when the messages were deleted,
`drop' when the user's own messages that the server has not shown
stop being shown.  An event in a member of a merged chat runs it again
with the merged chat's ID; each message keeps its member's chat ID.
The user's own messages that the server has not shown yet come and go
here too; see `beeper-store-add-outgoing'.")

(defvar beeper-store-resync-functions nil
  "Abnormal hook run with CHAT-ID for every open chat after a resync.
Chat buffers refetch their newest messages.")

(defvar beeper-store-accounts-hook nil
  "Hook run with no arguments after accounts or labels are fetched.
It runs once after each successful fetch of the accounts and again
after each of the labels, even when they are unchanged.")

(defvar beeper-store-chat-buffer-functions nil
  "Abnormal hook run with CHAT-ID when a buffer for it opens or closes.")

(defvar beeper-store-loading-hook nil
  "Hook run with no arguments when `beeper-store-loading' changes.")

(defvar beeper-report-functions nil
  "Abnormal hook run by `beeper-report' to tell how an action went.
Each function is called with ACTION, STATUS, TEXT and PROPS, as
passed to `beeper-report'.  A function that returns non-nil has dealt
with the report: the functions after it are not called, and TEXT is
not shown in the echo area.  A function that returns nil leaves the
report to the others, and to the echo area.")

;;;; Reporting

(defun beeper-report (action status text &rest props)
  "Tell the user how ACTION went: STATUS, with TEXT to show.
Run `beeper-report-functions' with ACTION, STATUS, TEXT and PROPS; if
none of them deals with the report, show TEXT in the echo area.  A
function that signals an error is taken not to have dealt with it.

STATUS is one of:
  `done'       the action succeeded;
  `failed'     the server or the network refused it, or it failed
               part of the way;
  `refused'    it was not attempted: not connected, still busy, or not
               possible here;
  `cancelled'  the user said no when asked;
  `none'       there was nothing to do;
  `progress'   the action goes on, and this is how far it got.

TEXT is the text for the echo area, or nil when the outcome has none,
as when a message was sent or a chat marked read.

Nothing is reported for a failure whose `:error' is a `closed' one,
see `beeper-api-error-closed-p': the connection the action was asked
on closed before its answer came, so its outcome is not known.

PROPS is a property list.  Most reports have `:chat', the
`beeper-chat' concerned; failures have `:error', the
`beeper-api-error'.  ACTION is a symbol, and the other properties
depend on it:

  `send', `edit'        sending the input, or saving an edit:
                        `:message' the message edited, `:reply-to' the
                        message replied to, `:file' the attachment.
                        Sending a failed message again: `:message'.
                        Sending files from Dired: `:files'.  A send
                        is refused while the chat's account is not
                        working.
  `save-draft'          writing the input to the server's draft.
  `sync-drafts'         telling a patched server whether to share
                        drafts with other devices, on connecting or
                        when `beeper-sync-drafts' is set.
  `send-through'        choosing the member a merged chat sends
                        through: `:member', that chat.
  `delete', `forward', `vote'
                        `:message', the message or list of messages;
                        for `vote', `:answers', the IDs voted for.
                        Deleting own messages the server never had
                        removes them here only.
  `react', `unreact'    `:message' and `:reaction', the key.
  `copy'                `:what' is `region', `link', `code', `message',
                        `message-link', `login-code' or `attachment';
                        `:message' the messages copied, or
                        `:attachment' and its local `:file'.
  `download', `save'    fetching an attachment, saving it to a file:
                        `:attachment', and `:file' saved to.
  `mark-read', `mark-unread'
                        `:automatic' is non-nil when the chat was
                        marked read by itself, having been seen.
  `pin', `mute', `archive', `low-priority'
                        `:value', the state asked for.
  `disappearing-timer'  `:seconds', nil for off.
  `accept-request', `decline-request', `block', `report-spam',
  `load-participants'
  `delete-chat'         `:left' is non-nil when the chat was left
                        rather than deleted.
  `start-chat'          `:existing' is non-nil when the chat was there
                        already.  `progress' while the contacts are
                        searched.
  `merge', `edit-members'
                        `:members', the member chats chosen.
  `rename', `unmerge'
  `set-default-member'  `:member', the chat chosen.
  `close-unmerged'      a merged chat's buffer closed, the chat having
                        been unmerged, here or elsewhere: `:chat', the
                        merged chat as it was.
  `show-merged'         a member's buffer replaced by its merged chat's,
                        the member having been merged: `:chat', the
                        merged chat, and `:member', the member.
  `add-account'
  `login'               logging in to a network account, which reports
                        `progress' with `:step', the step the network
                        asks for, each time a new one is shown, and
                        when a question waits for the user's RET.
  `remove-account'      `:account', the `beeper-account'.
  `refresh-accounts'    fetching the accounts again when asked to.
  `setup'               `beeper-setup' signing in to Beeper: each line
                        it shows, `progress' while it goes on.
  `load-older', `load-newer'
                        a page of a chat's history asked for by a
                        command, or by reaching an end of what is
                        loaded: `:count', the messages it added.
                        `none' when the network has not sent older
                        messages yet.
  `load'                any other loading of a chat's history.
  `jump'                a jump in a chat buffer that moved to a
                        message loaded already, `:message'; or the
                        chat list's jump to the next unread chat.
                        A jump that loads first reports only trouble,
                        and `none' for the oldest messages when the
                        network has not sent them yet.
                        A jump to a date with no messages reports
                        `progress' with `:date', the day gone to
                        instead, before it moves.
  `move'                moving by line, message or result, finding
                        no more.
  `search'              the search of chats and messages, once its
                        results are shown, and again when other
                        accounts are chosen: `:text' searched for,
                        `:accounts' the IDs of those chosen (nil for
                        all), and `:counts', the chats, groups and
                        messages shown, as a list of three numbers, or
                        nil when it failed.  Refused without text.
  `search-messages'     a page of the search buffer's results, once
                        shown: `:text' searched for, `:count' the
                        results shown, `:added' those the page added,
                        `:message' the first of them in the buffer,
                        and `:more' non-nil when there are more.
  `search-more', `search-chat-only', `search-accounts'
                        the search buffer's paging, its current-chat
                        criterion, and choosing accounts, refused in
                        a search of one chat.
  `open-link'           following a `beeper:' link: `progress' while
                        it waits for the connection.
  `button'              a button whose chat is gone."
  (unless (beeper-api-error-closed-p (plist-get props :error))
    (or (run-hook-wrapped 'beeper-report-functions
                          (lambda (fn)
                            (with-demoted-errors "Beeper report function error: %S"
                              (funcall fn action status text props))))
        (and text (message "%s" text)))))

(defun beeper-report-on-error (action what &rest props)
  "Return a function reporting that ACTION, WHAT in words, failed.
It is called with the `beeper-api-error', which the report carries as
`:error' after PROPS; see `beeper-report'."
  (lambda (err)
    (apply #'beeper-report action 'failed
           (format "Beeper: could not %s: %s" what
                   (beeper-api-error-string err))
           :error err props)))

;;;; Accessors

(defun beeper-store-chat (chat-id)
  "Return the `beeper-chat' with CHAT-ID, or nil."
  (gethash chat-id beeper-store--chats))

(defun beeper-store-chats ()
  "Return a list of every chat, in no particular order.
That includes members of merged chats; see `beeper-store-listed-chats'."
  (hash-table-values beeper-store--chats))

(defun beeper-store-listed-chats ()
  "Return the chats that belong in chat lists, in no particular order.
Members of merged chats are left out; see `beeper-store-listed-p'."
  (cl-remove-if-not #'beeper-store-listed-p (beeper-store-chats)))

(defun beeper-store-accounts ()
  "Return the list of `beeper-account'."
  beeper-store--accounts)

(defun beeper-store-account (account-id)
  "Return the `beeper-account' with ACCOUNT-ID, or nil."
  (cl-find account-id beeper-store--accounts
           :key #'beeper-account-id :test #'equal))

(defconst beeper-store--account-status-words
  '(("connected" . "connected")
    ("connecting" . "connecting")
    ("backfilling" . "backfilling")
    ("connection_required" . "not logged in")
    ("reconnect_required" . "reconnect required")
    ("attention_required" . "needs attention")
    ("disconnected" . "disconnected")
    ("disabled" . "disabled"))
  "Account status, as the server names it, to words.")

(defconst beeper-store--account-working '("connected" "connecting" "backfilling")
  "Account statuses that need nothing from the user.")

(defun beeper-store-account-status-words (account)
  "Return the status of ACCOUNT, a `beeper-account', in words."
  (let ((status (or (beeper-account-status account) "unknown")))
    (or (cdr (assoc status beeper-store--account-status-words))
        (string-replace "_" " " status))))

(defun beeper-store-account-note (account)
  "Return ACCOUNT's status in words when it is not working, else nil.
An account is working while connected, connecting or backfilling, or
when its status is not known."
  (and account
       (beeper-account-status account)
       (not (member (beeper-account-status account)
                    beeper-store--account-working))
       (beeper-store-account-status-words account)))

(defun beeper-store-account-trouble-p (account)
  "Return non-nil if ACCOUNT is not working and the user did not turn it off.
Those are the accounts that need the user: disconnected, logged out,
or needing a reconnect.  A disabled account is off, not in trouble."
  (and (beeper-store-account-note account)
       (not (equal (beeper-account-status account) "disabled"))))

(defun beeper-store-troubled-accounts ()
  "Return the accounts in trouble, in the server's order.
See `beeper-store-account-trouble-p'."
  (cl-remove-if-not #'beeper-store-account-trouble-p beeper-store--accounts))

(defun beeper-store-labels ()
  "Return the user's labels as raw alists with id and name."
  beeper-store--labels)

(defun beeper-store-chat-buffer (chat-id)
  "Return the live buffer showing CHAT-ID, or nil."
  (let ((buf (gethash chat-id beeper-store--chat-buffers)))
    (if (buffer-live-p buf)
        buf
      (remhash chat-id beeper-store--chat-buffers)
      nil)))

(defun beeper-store-register-buffer (chat-id buffer)
  "Record BUFFER as the buffer showing CHAT-ID."
  (puthash chat-id buffer beeper-store--chat-buffers)
  (run-hook-with-args 'beeper-store-chat-buffer-functions chat-id))

(defun beeper-store-unregister-buffer (chat-id)
  "Forget the buffer showing CHAT-ID."
  (remhash chat-id beeper-store--chat-buffers)
  (run-hook-with-args 'beeper-store-chat-buffer-functions chat-id))

(defun beeper-store-open-chat-ids ()
  "Return the IDs of chats that have a live buffer."
  (let (ids)
    (maphash (lambda (id buf) (when (buffer-live-p buf) (push id ids)))
             beeper-store--chat-buffers)
    ids))

(defun beeper-store-typing (chat-id)
  "Return the participant IDs typing in CHAT-ID.
In a merged chat, that is everyone typing in any of its members."
  (let (ids)
    ;; The chat list asks for every line it draws, mostly of nobody.
    (unless (hash-table-empty-p beeper-store--typing)
      (maphash (lambda (id entries)
                 (when (or (equal id chat-id)
                           (equal (gethash id beeper-store--merged-of) chat-id))
                   (dolist (entry entries)
                     (cl-pushnew (car entry) ids :test #'equal))))
               beeper-store--typing))
    (nreverse ids)))

(defun beeper-store-capability (key)
  "Return server capability KEY: :server-version or :patched."
  (plist-get beeper-store--capabilities key))

(defun beeper-store-patched-p ()
  "Return non-nil if the server has the beeper.el patch."
  (beeper-store-capability :patched))

(defun beeper-store-ready-p ()
  "Return non-nil if the connection is ready for commands."
  (eq beeper-connection-state 'ready))

(defun beeper-store-session ()
  "Return a value standing for the current connection.
Work begun on it checks it with `beeper-store-session-p' later, and
does nothing once the connection has been closed or replaced."
  beeper-store--generation)

(defun beeper-store-session-p (session)
  "Return non-nil if SESSION, from `beeper-store-session', is current.
A disconnect ends it before it empties the store, so what the emptying
sets off sees it ended."
  (eql session beeper-store--generation))

(defun beeper-store-merged-id-of (chat-id)
  "Return the ID of the merged chat that CHAT-ID is a member of, or nil.
That is known even while the merged chat is not in the store."
  (gethash chat-id beeper-store--merged-of))

(defun beeper-store-related-chat-ids (old new)
  "Return the IDs of the chats a change of a chat from OLD to NEW concerns.
That is the chat's own ID first, then the members it has or had if it
is merged, and the merged chat it is or was a member of: a merged
chat's members leave or rejoin lists as it changes, and its accounts
follow its members.  OLD or NEW is nil when the chat came or went."
  (let* ((id (beeper-chat-id (or new old)))
         (merged (beeper-store-merged-id-of id))
         (ids nil))
    (dolist (chat (list old new))
      (when chat
        (setq ids (append (beeper-chat-merged-ids chat) ids))
        (when (beeper-chat-merged-into chat)
          (push (beeper-chat-merged-into chat) ids))))
    (when merged (push merged ids))
    (delete-dups (cons id ids))))

(defun beeper-store-merged-chat-of (chat-id)
  "Return the merged chat that CHAT-ID is a member of, or nil.
Nil also while that merged chat is not in the store."
  (let ((merged (gethash chat-id beeper-store--merged-of)))
    (and merged (gethash merged beeper-store--chats))))

(defun beeper-store-member-chats (chat)
  "Return the member chats of the merged CHAT that are in the store.
Those CHAT lists come first, in its order; then any that name CHAT as
their merged chat before CHAT itself lists them."
  (let ((id (beeper-chat-id chat))
        (ids (reverse (beeper-chat-merged-ids chat))))
    (maphash (lambda (member merged)
               (when (equal merged id) (cl-pushnew member ids :test #'equal)))
             beeper-store--merged-of)
    (delq nil (mapcar (lambda (member)
                        (and (equal (gethash member beeper-store--merged-of) id)
                             (gethash member beeper-store--chats)))
                      (nreverse ids)))))

(defun beeper-store-chat-accounts (chat)
  "Return the IDs of the accounts under whose chat list CHAT appears.
A merged chat belongs to the Beeper account, but is shown under the
accounts of its members on this device, as the server's chat list
filtered by account does."
  (or (and (beeper-chat-merged-p chat)
           (delete-dups (mapcar #'beeper-chat-account-id
                                (beeper-store-member-chats chat))))
      (list (beeper-chat-account-id chat))))

(defun beeper-store--preview-holder (chat)
  "Return the ID of the member holding merged CHAT's preview, or nil.
A new member message kept as the preview names its member.  The chat
list gives the newest member's message under the merged chat's own ID
instead, naming no member: then the holder is the member in the store
whose own preview is that message, else the one with the latest
activity, first of equals, as the server chose it.  Nil when CHAT has
no preview, or no member of it is in the store to tell."
  (let ((preview (beeper-chat-preview chat)))
    (cond ((null preview) nil)
          ((not (equal (beeper-msg-chat-id preview) (beeper-chat-id chat)))
           (beeper-msg-chat-id preview))
          (t
           (let* ((members (beeper-store-member-chats chat))
                  (holder
                   (or (cl-find-if
                        (lambda (member)
                          (let ((own (beeper-chat-preview member)))
                            (and own (equal (beeper-msg-id own)
                                            (beeper-msg-id preview)))))
                        members)
                       (let (newest)
                         (dolist (member members newest)
                           (when (or (null newest)
                                     (> (beeper-chat-last-activity member)
                                        (beeper-chat-last-activity newest)))
                             (setq newest member)))))))
             (and holder (beeper-chat-id holder)))))))

(defun beeper-store-merged-preview (chat)
  "Return merged CHAT's preview as a message of the member holding it.
Its chat and account are the member's; see
`beeper-store--preview-holder' for how the member is found.  Nil when
CHAT has no preview, or the member holding it is not in the store."
  (let* ((preview (beeper-chat-preview chat))
         (id (beeper-store--preview-holder chat))
         (member (and id (cl-find id (beeper-store-member-chats chat)
                                  :key #'beeper-chat-id :test #'equal))))
    (when member
      (if (equal (beeper-msg-chat-id preview) id)
          preview
        (let ((msg (copy-sequence preview)))
          (setf (beeper-msg-chat-id msg) id
                (beeper-msg-account-id msg) (beeper-chat-account-id member))
          msg)))))

(defun beeper-store-other-person (chat)
  "Return the other person in the direct CHAT, a `beeper-user', or nil.
That is its first participant who is not the user and has not left."
  (cl-find-if (lambda (user)
                (not (or (beeper-user-self-p user)
                         (beeper-store-self-p (beeper-user-id user))
                         (eq (alist-get 'hasExited (beeper-user-raw user)) t))))
              (beeper-chat-participants chat)))

(defun beeper-store-members-changed-p (old new)
  "Return non-nil if OLD and NEW, copies of a chat, list other members.
Members are those of a merged chat; their order does not count.
Either chat may be nil, and lists none."
  (and (cl-set-exclusive-or (and old (beeper-chat-merged-ids old))
                            (and new (beeper-chat-merged-ids new))
                            :test #'equal)
       t))

(defun beeper-store-listed-p (chat)
  "Return non-nil if CHAT belongs in chat lists, counts and pickers.
A member of a merged chat does not: the merged chat stands for it, even
before the merged chat itself is in the store, as on the server.  CHAT
need not be stored: one that says it is a member is not listed either."
  (not (or (beeper-chat-merged-into chat)
           (gethash (beeper-chat-id chat) beeper-store--merged-of))))

(defun beeper-store-self-ids (chat)
  "Return the user's own IDs: account users and CHAT's own participants."
  (delete-dups
   (delq nil
         (append (mapcar (lambda (account)
                           (let ((user (beeper-account-user account)))
                             (and user (beeper-user-id user))))
                         beeper-store--accounts)
                 (and chat
                      (mapcar (lambda (user)
                                (and (beeper-user-self-p user)
                                     (beeper-user-id user)))
                              (beeper-chat-participants chat)))))))

(defun beeper-store-reactions-by (reaction target chat)
  "Return the reactions on TARGET by the sender of REACTION, in CHAT.
The user's own may be under any of their IDs, see
`beeper-store-self-ids'."
  (let ((ids (cons (beeper-msg-sender-id reaction)
                   (and (beeper-msg-sender-p reaction)
                        (beeper-store-self-ids chat)))))
    (cl-remove-if-not (lambda (r) (member (beeper-reaction-participant-id r) ids))
                      (beeper-msg-reactions target))))

(defun beeper-store-self-p (user-id)
  "Return non-nil if USER-ID is one of the user's own accounts.
The server always lists the Beeper (Matrix) account, whose user ID
is the user's Matrix ID: the one in a message's mentions and in
participant lists, which leave the user out of large groups."
  (cl-some (lambda (account)
             (let ((user (beeper-account-user account)))
               (and user (equal (beeper-user-id user) user-id))))
           beeper-store--accounts))

;;;; Changing the store

(defconst beeper-store--connection-state-words
  '((nil . "not connected")
    (connecting . "connecting")
    (ready . "connected")
    (reconnecting . "reconnecting")
    (server-not-running . "server not running")
    (needs-login . "server needs login")
    (unauthorized . "access token refused"))
  "Alist of connection state to the words describing it.")

(defun beeper-store-connection-state-words (state)
  "Return STATE, a value of `beeper-connection-state', in words."
  (or (cdr (assq state beeper-store--connection-state-words))
      (format "%s" state)))

(defun beeper-store--set-state (state)
  "Set `beeper-connection-state' to STATE and run its hook."
  (unless (eq state beeper-connection-state)
    (setq beeper-connection-state state)
    (run-hook-with-args 'beeper-connection-state-functions state)))

(defun beeper-store--set-loading (value)
  "Set `beeper-store-loading' to VALUE and run its hook."
  (setq beeper-store-loading value)
  (run-hooks 'beeper-store-loading-hook))

(defun beeper-store--note-sort (chat-id msg)
  "Record MSG's sort number as seen in CHAT-ID.
Return non-nil if MSG is newer than everything seen before.  Without
an earlier baseline only a message sent after the connection was made
counts as newer, so a reaction to an old message in a chat with no
preview is not taken for a new message."
  (let ((n (beeper-msg-sort-num msg))
        (old (gethash chat-id beeper-store--newest-sort)))
    (when (or (null old) (> n old))
      (puthash chat-id n beeper-store--newest-sort)
      (or (and old t)
          (let ((time (beeper-msg-time msg)))
            (and time beeper-store--connected-at
                 (>= time beeper-store--connected-at)))))))

(defun beeper-store--unindex (member-id merged-id)
  "Drop the entry of MEMBER-ID for MERGED-ID if no stored chat backs it.
When MEMBER-ID's own record names another merged chat, that one counts."
  (when (equal (gethash member-id beeper-store--merged-of) merged-id)
    (let ((member (gethash member-id beeper-store--chats))
          (merged (gethash merged-id beeper-store--chats)))
      (cond ((and member (beeper-chat-merged-into member))
             (puthash member-id (beeper-chat-merged-into member)
                      beeper-store--merged-of))
            ((and merged (member member-id (beeper-chat-merged-ids merged))))
            (t (remhash member-id beeper-store--merged-of))))))

(defun beeper-store--index (old new)
  "Update the member index for a chat that changed from OLD to NEW.
Either may be nil; the store already holds NEW.  Return the IDs of
member chats that OLD, a merged chat, listed and NEW no longer does."
  (let ((id (beeper-chat-id (or new old)))
        (dropped (cl-set-difference (and old (beeper-chat-merged-ids old))
                                    (and new (beeper-chat-merged-ids new))
                                    :test #'equal)))
    (dolist (member dropped)
      (beeper-store--unindex member id))
    (let ((into (and old (beeper-chat-merged-into old))))
      (when (and into (not (equal into (and new (beeper-chat-merged-into new)))))
        (beeper-store--unindex id into)))
    (when new
      (dolist (member (beeper-chat-merged-ids new))
        ;; A member's own `mergedIntoChatID' wins.
        (let ((own (gethash member beeper-store--chats)))
          (unless (and own (beeper-chat-merged-into own)
                       (not (equal (beeper-chat-merged-into own) id)))
            (puthash member id beeper-store--merged-of))))
      (when (beeper-chat-merged-into new)
        (puthash id (beeper-chat-merged-into new) beeper-store--merged-of)))
    dropped))

(defun beeper-store--refresh-merged-soon (chat-id)
  "Refetch the merged chat that CHAT-ID is a member of, if any.
The fetch waits `beeper-store--merged-refresh-delay', so the changes of
a burst cost one fetch."
  (let ((merged (gethash chat-id beeper-store--merged-of))
        (gen beeper-store--generation))
    (when (and merged (not (gethash merged beeper-store--merged-refreshes)))
      (puthash merged
               (run-at-time beeper-store--merged-refresh-delay nil
                            (lambda ()
                              (when (= gen beeper-store--generation)
                                (remhash merged beeper-store--merged-refreshes)
                                (beeper-store-refresh-chat merged))))
               beeper-store--merged-refreshes))))

(defun beeper-store--fetch-p ()
  "Return non-nil if the store may fetch chats of its own accord.
That is while connecting, as the chat list loads, and once ready."
  (memq beeper-connection-state '(connecting ready)))

(defun beeper-store-fetch-members (chat &optional again)
  "Fetch the member chats of merged CHAT that are not in the store.
The chat list never brings them, yet a merged chat's accounts, source
notes and send target come from them.  The store fetches each member
on its own once per connection, when its merged chat arrives or names
it; with AGAIN, members asked for before are fetched again, as when a
merged chat's buffer or info opens."
  (when (beeper-store--fetch-p)
    (dolist (id (beeper-chat-merged-ids chat))
      (unless (or (gethash id beeper-store--chats)
                  (gethash id beeper-store--chat-fetches)
                  (and (not again) (gethash id beeper-store--members-asked)))
        (puthash id t beeper-store--members-asked)
        (beeper-store-refresh-chat id)))))

(defun beeper-store--merge-marked-unread (chat)
  "Make merged CHAT marked unread when one of its stored members is.
Marking unread reaches a member, not the merged chat, and the server
does not sum this flag as it sums unread counts.  With no member
stored, CHAT keeps its own flag."
  (when-let* ((members (beeper-store-member-chats chat)))
    (setf (beeper-chat-marked-unread-p chat)
          (and (cl-some #'beeper-chat-marked-unread-p members) t))))

(defun beeper-store--expect-mark (chat marked-unread &optional latest)
  "Make the stored copies of CHAT show the mark the user just made.
CHAT is the server's answer to marking it unread, if MARKED-UNREAD is
t, or read, if nil; it is stored afterwards like any copy.  LATEST
means the chat was read through its latest message, so it has no
unread messages left.

A server without the patch answers with
the chat as it was, before the change comes back from the homeserver;
it announces the change before saving it, so the copy fetched on that
announcement is no newer; and of announcements within 250 ms it sends
only the first, so the one that would bring the saved chat may never
come (see server-patch/beeper-el.mjs).  So for
`beeper-store-expect-seconds', every copy of the chat stored, the
answer included, shows the flag the user set until one has it from
the server, and after a read through the latest message no unread
messages while its read position is still the one CHAT has.  With
the patch, the answer and the copies are as saved, and nothing is
changed: a change made elsewhere meanwhile shows at once."
  (unless (beeper-store-patched-p)
    (puthash (beeper-chat-id chat)
             `(:until ,(+ (float-time) beeper-store-expect-seconds)
               :marked-unread ,marked-unread
               ,@(when (and latest (or (> (beeper-chat-unread-count chat) 0)
                                       (> (beeper-chat-unread-mentions chat) 0)))
                   (list :read-from (beeper-chat-last-read-sort-key chat))))
             beeper-store--expected)))

(cl-defun beeper-store-mark-read (chat-id &key message-id then else)
  "Mark CHAT-ID read on the server, through MESSAGE-ID when given.
Without MESSAGE-ID, or when it is the stored chat's latest message,
the chat is read through its latest message.  The answer is stored
and shows the read at once, see `beeper-store--expect-mark'; THEN is
called with the chat as stored.  ELSE receives the `beeper-api-error'.
CHAT-ID must be a chat the server marks itself: a merged chat's own ID
reaches none of its members."
  (let* ((chat (beeper-store-chat chat-id))
         (preview (and chat (beeper-chat-preview chat)))
         (latest (or (null message-id)
                     (and preview (equal (beeper-msg-id preview) message-id)))))
    (beeper-api-mark-read
     chat-id :message-id message-id
     :then (lambda (new)
             (beeper-store--expect-mark new nil latest)
             (beeper-store-put-chat new)
             (when then (funcall then (beeper-store-chat (beeper-chat-id new)))))
     :else else)))

(cl-defun beeper-store-mark-unread (chat-id &key then else)
  "Mark CHAT-ID unread on the server.
The answer is stored and shows the mark at once, see
`beeper-store--expect-mark'; THEN is called with the chat as stored.
ELSE receives the `beeper-api-error'.  As for `beeper-store-mark-read',
CHAT-ID is not a merged chat's own ID."
  (beeper-api-mark-unread
   chat-id
   :then (lambda (new)
           (beeper-store--expect-mark new t)
           (beeper-store-put-chat new)
           (when then (funcall then (beeper-store-chat (beeper-chat-id new)))))
   :else else))

(defun beeper-store--as-expected (chat)
  "Return CHAT showing the mark the user just made.
See `beeper-store--expect-mark'.
What the server already shows is no longer expected."
  (let* ((id (beeper-chat-id chat))
         (expected (gethash id beeper-store--expected)))
    (cond
     ((null expected) chat)
     ((> (float-time) (plist-get expected :until))
      (remhash id beeper-store--expected)
      chat)
     (t
      (let ((new (copy-sequence chat))
            (left nil))
        (when (plist-member expected :marked-unread)
          (let ((want (plist-get expected :marked-unread)))
            (unless (eq (beeper-chat-marked-unread-p chat) want)
              (setf (beeper-chat-marked-unread-p new) want)
              (setq left (plist-put left :marked-unread want)))))
        (when (plist-member expected :read-from)
          (let ((from (plist-get expected :read-from)))
            (when (equal (beeper-chat-last-read-sort-key chat) from)
              (setf (beeper-chat-unread-count new) 0
                    (beeper-chat-unread-mentions new) 0)
              (setq left (plist-put left :read-from from)))))
        (if left
            (puthash id (plist-put left :until (plist-get expected :until))
                     beeper-store--expected)
          (remhash id beeper-store--expected))
        new)))))

(defun beeper-store-put-chat (chat &optional own)
  "Store CHAT, replacing any older copy, and run the change hook.
The single-chat routes return no preview, so a CHAT without one keeps
the preview of the copy it replaces, unless that is the message of a
member CHAT no longer lists; so does one whose preview is a bare copy
of it.  What a preview lacks to be shown is fetched, see
`beeper-store--fill-preview'.  A merged CHAT left with no preview
fetches its newest message for one, see
`beeper-store--fetch-merged-preview'.  A change to a member chat refetches its
merged chat; a merged chat fetches its members not in the store, see
`beeper-store-fetch-members'.  A mark the user just made shows on
CHAT, see `beeper-store--expect-mark'.  OWN means CHAT is a changed
copy of the stored one, not the server's: it shows that mark only
because the store gave it, so the mark is still waited for."
  (unless own
    (setq chat (beeper-store--as-expected chat)))
  (let* ((id (beeper-chat-id chat))
         (old (gethash id beeper-store--chats))
         (listed (beeper-chat-preview chat)))
    (when (and old (beeper-chat-preview old)
               (or (not listed)
                   (and (not own) (beeper-store--bare-p listed)
                        (equal (beeper-msg-id listed)
                               (beeper-msg-id (beeper-chat-preview old)))))
               (not (and (beeper-store-members-changed-p old chat)
                         (let ((holder (beeper-store--preview-holder old)))
                           (and holder
                                (not (member holder
                                             (beeper-chat-merged-ids chat))))))))
      (setf (beeper-chat-preview chat) (beeper-chat-preview old)))
    (puthash id chat beeper-store--chats)
    ;; Members that left come back with their own state, to be listed
    ;; again: those not stored too, which the chat list left out.
    (mapc #'beeper-store-refresh-chat (beeper-store--index old chat))
    (when (beeper-chat-merged-p chat)
      (beeper-store--merge-marked-unread chat)
      (beeper-store-fetch-members chat)
      (unless (beeper-chat-preview chat)
        (beeper-store--fetch-merged-preview chat)))
    (when beeper-store--load-seen
      (puthash id t beeper-store--load-seen))
    (when (beeper-chat-preview chat)
      (beeper-store--note-sort id (beeper-chat-preview chat)))
    (beeper-store--fill-preview id (and (not own) listed))
    (unless (and old
                 (equal (beeper-chat-raw old) (beeper-chat-raw chat))
                 (eq (beeper-chat-preview old) (beeper-chat-preview chat))
                 (eq (beeper-chat-marked-unread-p old)
                     (beeper-chat-marked-unread-p chat))
                 (eql (beeper-chat-unread-count old) (beeper-chat-unread-count chat))
                 (eql (beeper-chat-unread-mentions old)
                      (beeper-chat-unread-mentions chat)))
      (beeper-store--refresh-merged-soon id)
      (run-hook-with-args 'beeper-chat-updated-functions old chat))
    (when-let* ((held (gethash id beeper-store--held)))
      (remhash id beeper-store--held)
      (cancel-timer (car held))
      (unless (beeper-chat-preview chat)
        (beeper-store--set-preview id (car (last (cdr held)))))
      (dolist (msg (cdr held))
        (run-hook-with-args 'beeper-message-received-functions msg
                            (beeper-store-chat id))))))

(defun beeper-store--hold (chat-id msgs)
  "Keep new MSGS for CHAT-ID, which is not stored, until it is fetched.
They are dropped after `beeper-store--hold-seconds'."
  (if-let* ((held (gethash chat-id beeper-store--held)))
      (setcdr held (append (cdr held) msgs))
    (puthash chat-id
             (cons (run-at-time beeper-store--hold-seconds nil
                                #'remhash chat-id beeper-store--held)
                   msgs)
             beeper-store--held))
  (beeper-store-refresh-chat chat-id))

(defun beeper-store--set-preview (chat-id msg)
  "Make MSG the preview of CHAT-ID's chat."
  (when-let* ((chat (beeper-store-chat chat-id)))
    (let ((new (copy-sequence chat)))
      (setf (beeper-chat-preview new) msg)
      (beeper-store-put-chat new t))))

(defun beeper-store-remove-chat (chat-id)
  "Remove CHAT-ID from the store and run the change hook.
A merged chat's members are fetched, so they are listed again: those
not stored too, which the chat list left out while they were members.
A member's merged chat is fetched, as its row sums what is left.
A fetch of CHAT-ID running is dropped: its answer may be older."
  (remhash chat-id beeper-store--chat-fetches)
  (when-let* ((old (gethash chat-id beeper-store--chats)))
    (beeper-store--refresh-merged-soon chat-id)
    (remhash chat-id beeper-store--chats)
    (remhash chat-id beeper-store--newest-sort)
    (remhash chat-id beeper-store--preview-fills)
    (mapc #'beeper-store-refresh-chat (beeper-store--index old nil))
    (run-hook-with-args 'beeper-chat-updated-functions old nil)))

(defun beeper-store-refresh-chat (chat-id)
  "Fetch CHAT-ID from the server and store it.
Overlapping requests for one chat collapse into one more fetch.  A
fetch that fails after another was asked for is not acted on, and the
chat is fetched again: a chat just made can answer 404 to a fetch
that crosses the event announcing it.  Nor is a fetch acted on that
is answered after the chat was removed: a chat just left can answer
with itself to a fetch that crosses the event announcing it gone."
  (if-let* ((fetch (gethash chat-id beeper-store--chat-fetches)))
      (setcar fetch t)
    (let ((fetch (list nil)))
      (puthash chat-id fetch beeper-store--chat-fetches)
      (cl-flet ((current-p ()
                  ;; Not if the chat was removed, or the store emptied.
                  (when (eq (gethash chat-id beeper-store--chat-fetches) fetch)
                    (remhash chat-id beeper-store--chat-fetches)
                    t)))
        (beeper-api-get-chat
         chat-id
         :then (lambda (chat)
                 (when (current-p)
                   (beeper-store-put-chat chat)
                   (when (car fetch) (beeper-store-refresh-chat chat-id))))
         :else (lambda (err)
                 (when (current-p)
                   (cond ((car fetch) (beeper-store-refresh-chat chat-id))
                         ((eql (beeper-api-error-status err) 404)
                          (beeper-store-remove-chat chat-id))))))))))

;;;; Loading

(defun beeper-store--load-chats (gen &optional then)
  "Load every chat page by page for connection GEN, then call THEN.
Chats enter the store as pages arrive, so the list is usable from the
first page.  When the load completes, chats that were neither on a
page nor stored meanwhile are removed, but for members of a merged
chat that was on a page: the list never shows them, so they are
fetched again instead, as a reload after a reconnect may have missed
their changes.  A chat being fetched is left to its fetch, which
removing it would drop.  A load requested while one runs is done once
more after it."
  (if beeper-store--load-state
      (setq beeper-store--load-state 'again)
    (setq beeper-store--load-state 'running
          beeper-store--load-seen (make-hash-table :test #'equal))
    (let ((count 0))
      (beeper-store--set-loading 0)
      (cl-labels
          ((finish ()
             (let ((again (eq beeper-store--load-state 'again)))
               (setq beeper-store--load-state nil
                     beeper-store--load-seen nil)
               (if again
                   (beeper-store--load-chats gen then)
                 (beeper-store--set-loading nil)
                 (when then (funcall then)))))
           (page (cursor)
             (beeper-api-list-chats
              :cursor cursor
              :then
              (lambda (page)
                (when (= gen beeper-store--generation)
                  (dolist (chat (plist-get page :items))
                    (beeper-store-put-chat chat))
                  (cl-incf count (length (plist-get page :items)))
                  (if (and (plist-get page :has-more)
                           (plist-get page :items)
                           (plist-get page :oldest-cursor))
                      (progn (beeper-store--set-loading count)
                             (page (plist-get page :oldest-cursor)))
                    (let ((seen beeper-store--load-seen))
                      (dolist (chat (beeper-store-chats))
                        (let* ((id (beeper-chat-id chat))
                               (merged (gethash id beeper-store--merged-of)))
                          (unless (gethash id seen)
                            (cond ((and merged (gethash merged seen))
                                   ;; Not listed, so maybe stale: fetch
                                   ;; it, once more if a fetch is out.
                                   (beeper-store-refresh-chat id))
                                  ;; One being fetched is left to its
                                  ;; fetch, which removing would drop.
                                  ((not (gethash id beeper-store--chat-fetches))
                                   (beeper-store-remove-chat id)))))))
                    (finish))))
              :else
              (lambda (err)
                (when (= gen beeper-store--generation)
                  (setq beeper-store--load-state nil
                        beeper-store--load-seen nil)
                  (beeper-store--set-loading nil)
                  (message "Beeper: loading chats failed: %s"
                           (beeper-api-error-string err)))))))
        (page nil)))))

(defun beeper-store-refresh-accounts ()
  "Fetch accounts and labels and store them.
The next check of the accounts is due from when the answer comes; see
`beeper-store--schedule-account-poll'."
  (let ((gen beeper-store--generation))
    (beeper-api-accounts
     :then (lambda (accounts)
             (when (= gen beeper-store--generation)
               (setq beeper-store--accounts accounts)
               (beeper-store--schedule-account-poll gen)
               (run-hooks 'beeper-store-accounts-hook)))
     :else (lambda (_)
             (when (and (= gen beeper-store--generation)
                        (not (eq beeper-connection-state 'unauthorized)))
               (beeper-store--schedule-account-poll gen))))
    (beeper-api-labels
     :then (lambda (labels)
             (when (= gen beeper-store--generation)
               (setq beeper-store--labels labels)
               (run-hooks 'beeper-store-accounts-hook))))))

;;;; Account checks

(defun beeper-store--account-poll-delay ()
  "Return the seconds until the next check of the accounts.
That is `beeper-account-poll-interval', or on a stock server while an
account is in trouble `beeper-account-trouble-poll-interval', as only a
patched server says when an account recovers."
  (if (and (not (beeper-store-patched-p))
           (beeper-store-troubled-accounts))
      (min beeper-account-trouble-poll-interval beeper-account-poll-interval)
    beeper-account-poll-interval))

(defun beeper-store--schedule-account-poll (gen)
  "Arrange the next check of the accounts for connection GEN.
It replaces any check already due."
  (when (timerp beeper-store--account-timer)
    (cancel-timer beeper-store--account-timer))
  (setq beeper-store--account-timer
        (run-at-time (beeper-store--account-poll-delay) nil
                     (lambda ()
                       (when (= gen beeper-store--generation)
                         (setq beeper-store--account-timer nil)
                         (beeper-store-refresh-accounts))))))

(defun beeper-store--accounts-pushed (gen)
  "Refetch accounts for connection GEN soon: the server said they changed.
Several changes in a row cost one refetch."
  (unless (timerp beeper-store--accounts-push-timer)
    (setq beeper-store--accounts-push-timer
          (run-at-time beeper-store--accounts-push-delay nil
                       (lambda ()
                         (setq beeper-store--accounts-push-timer nil)
                         (when (= gen beeper-store--generation)
                           (beeper-store-refresh-accounts)))))))

;;;; WebSocket events

(defun beeper-store--run-message-hook (chat-id kind data)
  "Run `beeper-store-message-functions' with CHAT-ID, KIND and DATA.
Run it again with the ID of the merged chat CHAT-ID is a member of."
  (run-hook-with-args 'beeper-store-message-functions chat-id kind data)
  (when-let* ((merged (gethash chat-id beeper-store--merged-of)))
    (run-hook-with-args 'beeper-store-message-functions merged kind data)))

(defun beeper-store--set-merged-preview (chat-id msg)
  "Make MSG, new in member CHAT-ID, its merged chat's preview if newest.
The merged chat's refetch brings no preview, so it is kept here.  Sort
keys of different members do not compare, so time decides."
  (let* ((merged (beeper-store-merged-chat-of chat-id))
         (preview (and merged (beeper-chat-preview merged))))
    (when (and merged
               (or (null preview) (not (beeper-msg-merged-order< msg preview))))
      (beeper-store--set-preview (beeper-chat-id merged) msg))))

(defun beeper-store--shown-p (msg)
  "Return non-nil if MSG may be a chat's preview: not deleted or hidden."
  (not (or (beeper-msg-deleted-p msg) (beeper-msg-hidden-p msg))))

(defun beeper-store--bare-p (msg)
  "Return non-nil if MSG, a listed preview, has nothing to show.
The chat list keeps only a message's text, not its type or attachments."
  (and msg (null (beeper-msg-type msg))
       (string-empty-p (or (beeper-msg-text msg) ""))
       (not (beeper-msg-deleted-p msg))))

(defun beeper-store--unlinked-p (msg)
  "Return non-nil if MSG is a reaction without the message it is to."
  (and msg (equal (beeper-msg-type msg) "REACTION") (beeper-msg-reply-to-id msg)
       (not (beeper-msg-linked msg))))

(defun beeper-store--fill-preview (chat-id listed)
  "Fetch what the preview of CHAT-ID lacks to be shown.
LISTED is the preview the chat list gave, or nil.  One with no text,
as a picture's or a reaction's, is fetched in full, even when the
stored copy is, as it may have changed since; a reaction also fetches
the message it is to, which has its emoji and words.  Each preview is
fetched for once, and the answer is dropped if the preview is another
message by then."
  (let* ((preview (beeper-chat-preview (beeper-store-chat chat-id)))
         (id (and preview (beeper-msg-id preview)))
         (bare (beeper-store--bare-p listed)))
    (when (and (or bare (beeper-store--unlinked-p preview))
               (beeper-store--fetch-p)
               (not (equal (gethash chat-id beeper-store--preview-fills) id)))
      (puthash chat-id id beeper-store--preview-fills)
      (let ((gen beeper-store--generation))
        (cl-labels
            ((current-p ()
               (when-let* (((= gen beeper-store--generation))
                           (chat (beeper-store-chat chat-id))
                           (now (beeper-chat-preview chat)))
                 (equal (beeper-msg-id now) id)))
             (done (msg)
               (when (current-p)
                 (beeper-store--set-preview chat-id msg)))
             (link (msg)
               (cond
                ((not (current-p)))
                ((not (beeper-store--unlinked-p msg)) (done msg))
                (t
                 (beeper-api-get-message
                  (or (beeper-msg-chat-id msg) chat-id)
                  (beeper-msg-reply-to-id msg)
                  :then (lambda (target)
                          (when (current-p)
                            (beeper-store--take-target chat-id msg target)))
                  :else (lambda (_) (done msg)))))))
          (if bare
              (beeper-api-get-message chat-id id :then #'link :else #'ignore)
            (link preview)))))))

(defun beeper-store--reaction-holders (chat-id)
  "Return the IDs of the chats whose preview is a reaction in CHAT-ID.
That is CHAT-ID and its merged chat, when that one shows CHAT-ID's."
  (cl-loop for holder in (list chat-id (gethash chat-id beeper-store--merged-of))
           for chat = (and holder (beeper-store-chat holder))
           for preview = (and chat (beeper-chat-preview chat))
           when (and preview (equal (beeper-msg-type preview) "REACTION")
                     (beeper-msg-reply-to-id preview)
                     (not (beeper-msg-deleted-p preview))
                     (or (equal holder chat-id)
                         (equal (beeper-store--preview-holder chat) chat-id)))
           collect holder))

(defun beeper-store--take-target (holder reaction target)
  "Make REACTION, with TARGET as it is now, the preview of HOLDER.
A reaction no longer on TARGET was taken back: it gives way to the
newest message shown, see `beeper-store--replace-preview'.  A change
to TARGET the preview does not show, as a read receipt, stores
nothing, as each one stored redraws the chat's row."
  (let* ((chat (beeper-store-chat holder))
         (theirs (beeper-store-reactions-by reaction target chat))
         (old (beeper-msg-linked reaction))
         (msg (copy-sequence reaction)))
    (cond
     ((null theirs)
      (setf (beeper-msg-deleted-p msg) t)
      (beeper-store--set-preview holder msg)
      (beeper-store--replace-preview holder (beeper-msg-id reaction)))
     ((and old
           (equal (beeper-msg-text old) (beeper-msg-text target))
           (eq (beeper-msg-deleted-p old) (beeper-msg-deleted-p target))
           (equal (mapcar #'beeper-attachment-id (beeper-msg-attachments old))
                  (mapcar #'beeper-attachment-id (beeper-msg-attachments target)))
           (equal (mapcar #'beeper-reaction-key
                          (beeper-store-reactions-by reaction old chat))
                  (mapcar #'beeper-reaction-key theirs))))
     (t
      (setf (beeper-msg-linked msg) target)
      (beeper-store--set-preview holder msg)))))

(defun beeper-store--check-reactions (chat-id &optional target deleted)
  "Bring the reaction previews of CHAT-ID up to date with their message.
TARGET is a message of CHAT-ID as an event gives it.  Without it, the
IDs DELETED were deleted: the message deleted outright is marked so,
and any other deletion fetches it, as a reaction taken back arrives as
one of its message's event ID."
  (dolist (holder (beeper-store--reaction-holders chat-id))
    (let* ((preview (beeper-chat-preview (beeper-store-chat holder)))
           (id (beeper-msg-id preview))
           (target-id (beeper-msg-reply-to-id preview))
           (gen beeper-store--generation))
      (cond (target
             (when (equal (beeper-msg-id target) target-id)
               (beeper-store--take-target holder preview target)))
            ((member target-id deleted)
             (when-let* ((linked (beeper-msg-linked preview)))
               (let ((msg (copy-sequence preview))
                     (gone (copy-sequence linked)))
                 (setf (beeper-msg-deleted-p gone) t
                       (beeper-msg-linked msg) gone)
                 (beeper-store--set-preview holder msg))))
            ((beeper-store--fetch-p)
             (beeper-api-get-message
              chat-id target-id
              :then (lambda (target)
                      (when (and (= gen beeper-store--generation)
                                 (member holder (beeper-store--reaction-holders
                                                 chat-id))
                                 (equal (beeper-msg-id
                                         (beeper-chat-preview
                                          (beeper-store-chat holder)))
                                        id))
                        (beeper-store--take-target
                         holder (beeper-chat-preview (beeper-store-chat holder))
                         target)))
              :else #'ignore))))))

(defun beeper-store--update-preview (chat-id id &optional msg)
  "Take a change to message ID of CHAT-ID into the previews showing it.
MSG is the message as it is now; nil when it was deleted outright, as
`message.deleted' says.  An edit or a deletion keeps the message's sort
key, so `beeper-store--handle-messages' does not take it for a new
message, and a refetched chat brings no preview to replace it.  The
previews are CHAT-ID's own and its merged chat's when that one's is
CHAT-ID's message.  One no longer shown gives way to the newest message
that is, see `beeper-store--replace-preview'.

Only a change the chat list shows is taken, as each one stored redraws
the chat's row, and marking a chat read updates its last message."
  (dolist (holder (list chat-id (gethash chat-id beeper-store--merged-of)))
    (let* ((chat (and holder (beeper-store-chat holder)))
           (preview (and chat (beeper-chat-preview chat))))
      (when (and preview (equal (beeper-msg-id preview) id)
                 (or (equal holder chat-id)
                     (equal (beeper-store--preview-holder chat) chat-id)))
        (let ((now (or msg (let ((gone (copy-sequence preview)))
                             (setf (beeper-msg-deleted-p gone) t)
                             gone))))
          (cond
           ((not (beeper-store--shown-p now))
            (when (beeper-store--shown-p preview)
              (beeper-store--set-preview holder now)
              (beeper-store--replace-preview holder id)))
           ((not (and (equal (beeper-msg-text now) (beeper-msg-text preview))
                      ;; The chat list's copy differs in its raw fields.
                      (equal (mapcar #'beeper-attachment-id
                                     (beeper-msg-attachments now))
                             (mapcar #'beeper-attachment-id
                                     (beeper-msg-attachments preview)))))
            (beeper-store--set-preview holder now))))))))

(defun beeper-store--replace-preview (chat-id gone)
  "Make the newest shown message of CHAT-ID its preview, in place of GONE.
GONE is the ID of the preview that was deleted or hidden.  The server
takes the chat's activity back to that message too, so the chat is
fetched again with it.  The answer is dropped when the preview is no
longer GONE, as a new message took its place; with no shown message
in the newest page, GONE stays, shown as deleted."
  (when (beeper-store--fetch-p)
    (let ((gen beeper-store--generation))
      (beeper-api-list-messages
       chat-id
       :then (lambda (page)
               (when (= gen beeper-store--generation)
                 (let* ((chat (beeper-store-chat chat-id))
                        (preview (and chat (beeper-chat-preview chat)))
                        (msg (cl-find-if #'beeper-store--shown-p
                                         (plist-get page :items))))
                   (when (and msg preview (equal (beeper-msg-id preview) gone))
                     (beeper-store--set-preview chat-id msg)
                     (beeper-store-refresh-chat chat-id)))))
       :else #'ignore))))

(defun beeper-store--fetch-merged-preview (chat)
  "Fetch the newest message of merged CHAT to be its preview.
Only the chat list gives a merged chat a preview, so one fetched alone,
just merged, or whose preview was a member's it no longer has, would
show none.  The merged timeline gives each message its member's chat
ID, which tells `beeper-store--preview-holder' the member holding it.
It is fetched as members are, see `beeper-store--fetch-p'.  One fetch
per chat runs at a time, on the current connection; one asked for
meanwhile runs after it, as the members may have changed.
After an answer with no message it is asked again only once CHAT's
members change; a new message gives the preview anyway, see
`beeper-store--set-merged-preview'."
  (let* ((id (beeper-chat-id chat))
         (members (beeper-chat-merged-ids chat))
         (state (gethash id beeper-store--preview-fetches)))
    (cond
     ((not (beeper-store--fetch-p)))
     ((memq state '(t again)) (puthash id 'again beeper-store--preview-fetches))
     ((and state (equal state members)))
     (t
      (puthash id t beeper-store--preview-fetches)
      (let ((gen beeper-store--generation))
        (cl-flet ((done (msg)
                    (let ((again (eq (gethash id beeper-store--preview-fetches)
                                     'again))
                          (chat (beeper-store-chat id)))
                      (remhash id beeper-store--preview-fetches)
                      (when (and chat (beeper-chat-merged-p chat)
                                 (not (beeper-chat-preview chat)))
                        (cond
                         (again (beeper-store--fetch-merged-preview chat))
                         (msg (beeper-store--set-preview id msg))
                         (t (puthash id members
                                     beeper-store--preview-fetches)))))))
          (beeper-api-list-messages
           id
           :then (lambda (page)
                   (when (= gen beeper-store--generation)
                     (done (car (plist-get page :items)))))
           :else (lambda (_)
                   (when (= gen beeper-store--generation)
                     (remhash id beeper-store--preview-fetches))))))))))

(defun beeper-store--check-activity-soon (chat-id msg)
  "Refetch CHAT-ID soon unless its activity has caught up with MSG.
A new message changes its chat's activity, sort place and unread
count, which only the chat brings, and the server does not always
announce the chat after it: a chat a bridge has just created gets no
`chat.upserted' for its first message.  When the one that usually
follows has come, its fetch has brought MSG's time and nothing is
asked.  The wait, `beeper-store--activity-check-delay', also lets
the server save the chat, which it does after sending the message.
The messages of a burst cost one check, against the newest."
  (let ((time (beeper-msg-time msg))
        (check (gethash chat-id beeper-store--activity-checks))
        (gen beeper-store--generation))
    (cond
     ((null time))
     (check (setcdr check (max time (cdr check))))
     (t
      (puthash
       chat-id
       (cons (run-at-time
              beeper-store--activity-check-delay nil
              (lambda ()
                (when (= gen beeper-store--generation)
                  (let ((time (cdr (gethash chat-id
                                            beeper-store--activity-checks)))
                        (chat (beeper-store-chat chat-id)))
                    (remhash chat-id beeper-store--activity-checks)
                    (when (and chat (beeper-store--fetch-p)
                               (< (beeper-chat-last-activity chat) time))
                      (beeper-store-refresh-chat chat-id))))))
             time)
       beeper-store--activity-checks)))))

(defun beeper-store--handle-messages (chat-id msgs)
  "Apply upserted MSGS for CHAT-ID.
A message in a member chat refetches its merged chat; a new message
may refetch its own, see `beeper-store--check-activity-soon'."
  (let (fresh)
    (beeper-store--refresh-merged-soon chat-id)
    (dolist (msg msgs)
      (beeper-store--check-reactions chat-id msg)
      (if (not (beeper-store--note-sort chat-id msg))
          (beeper-store--update-preview chat-id (beeper-msg-id msg) msg)
        (beeper-store--check-activity-soon chat-id msg)
        (beeper-store--set-preview chat-id msg)
        (beeper-store--set-merged-preview chat-id msg)
        (unless (beeper-msg-sender-p msg)
          (push msg fresh))))
    (beeper-store--run-message-hook chat-id 'upsert msgs)
    (setq fresh (nreverse fresh))
    (dolist (msg fresh)
      (when (beeper-msg-sender-id msg)
        (beeper-store--clear-typing chat-id (beeper-msg-sender-id msg))))
    (if (or (null fresh) (beeper-store-chat chat-id))
        (dolist (msg fresh)
          (run-hook-with-args 'beeper-message-received-functions msg
                              (beeper-store-chat chat-id)))
      (beeper-store--hold chat-id fresh))
    (when (and (gethash chat-id beeper-store--outgoing)
               (cl-some #'beeper-msg-sender-p msgs))
      (beeper-store--check-outgoing chat-id))))

(defun beeper-store--set-typing (chat-id participant-id typing duration-ms)
  "Record whether PARTICIPANT-ID is TYPING in CHAT-ID for DURATION-MS."
  (let* ((entries (gethash chat-id beeper-store--typing))
         (cell (assoc participant-id entries)))
    (when cell
      (cancel-timer (cdr cell))
      (setq entries (delq cell entries)))
    (when typing
      (push (cons participant-id
                  (run-at-time (/ (or duration-ms 60000) 1000.0) nil
                               #'beeper-store--clear-typing chat-id participant-id))
            entries))
    (if entries
        (puthash chat-id entries beeper-store--typing)
      (remhash chat-id beeper-store--typing))
    (run-hook-with-args 'beeper-typing-functions chat-id
                        (beeper-store-typing chat-id))
    (when-let* ((merged (gethash chat-id beeper-store--merged-of)))
      (run-hook-with-args 'beeper-typing-functions merged
                          (beeper-store-typing merged)))))

(defun beeper-store--clear-typing (chat-id participant-id)
  "Forget that PARTICIPANT-ID is typing in CHAT-ID."
  (when (assoc participant-id (gethash chat-id beeper-store--typing))
    (beeper-store--set-typing chat-id participant-id nil nil)))

(defun beeper-store--handle-app-state (app-state)
  "React to APP-STATE from the server."
  (let ((state (alist-get 'state app-state)))
    (cond ((member state '("needs-login" "needs-cross-signing-setup"
                           "needs-verification" "needs-secrets"))
           (beeper-store--set-state 'needs-login))
          ((and (equal state "ready") (eq beeper-connection-state 'needs-login))
           (beeper-store--set-state 'ready)
           (beeper-store--resync)))))

(defun beeper-store--handle-event (gen event)
  "Apply WebSocket EVENT, a plist, for connection GEN."
  (when (= gen beeper-store--generation)
    (let ((seq (plist-get event :seq))
          (chat-id (plist-get event :chat-id)))
      (when (and seq beeper-store--seq (/= seq (1+ beeper-store--seq)))
        (beeper-store--resync))
      (when seq (setq beeper-store--seq seq))
      (pcase (plist-get event :type)
        ("subscriptions.updated"
         (setq beeper-store--reconnect-delay 1)
         (when (eq beeper-connection-state 'reconnecting)
           (beeper-store--resync)
           (beeper-store--check-all-outgoing))
         (unless (eq beeper-connection-state 'needs-login)
           (beeper-store--set-state 'ready)))
        ("app.state.updated"
         (beeper-store--handle-app-state (plist-get event :app-state)))
        ("accounts.updated" (beeper-store--accounts-pushed gen))
        ("chat.upserted" (beeper-store-refresh-chat chat-id))
        ("chat.deleted" (beeper-store-remove-chat chat-id))
        ("message.upserted"
         (beeper-store--handle-messages chat-id (plist-get event :messages)))
        ("message.deleted"
         (dolist (id (plist-get event :ids))
           (beeper-store--update-preview chat-id id))
         (beeper-store--check-reactions chat-id nil (plist-get event :ids))
         (beeper-store--run-message-hook chat-id 'delete
                                         (plist-get event :ids)))
        ("chat.typing"
         (unless (beeper-store-self-p (plist-get event :participant-id))
           (beeper-store--set-typing chat-id (plist-get event :participant-id)
                                     (plist-get event :typing)
                                     (plist-get event :duration-ms))))))))

(defun beeper-store--resync ()
  "Refetch what may have been missed: accounts, chats, open chats' tails."
  (let ((gen beeper-store--generation))
    (clrhash beeper-store--preview-fills)
    (beeper-store-refresh-accounts)
    (beeper-store--load-chats
     gen (lambda ()
           (dolist (id (beeper-store-open-chat-ids))
             (run-hook-with-args 'beeper-store-resync-functions id))))))

;;;; Outgoing messages

(defun beeper-store-outgoing (chat-id)
  "Return the messages sent in CHAT-ID that the server has not shown.
See `beeper-store--outgoing'."
  (gethash chat-id beeper-store--outgoing))

(defun beeper-store--find-outgoing (chat-id id)
  "Return the outgoing message of CHAT-ID with ID, or nil."
  (cl-find id (gethash chat-id beeper-store--outgoing)
           :key #'beeper-msg-id :test #'equal))

(defun beeper-store--put-outgoing (msg)
  "Store outgoing MSG, replacing the one with its ID, and show it."
  (let* ((chat-id (beeper-msg-chat-id msg))
         (msgs (gethash chat-id beeper-store--outgoing))
         (old (beeper-store--find-outgoing chat-id (beeper-msg-id msg))))
    (puthash chat-id (if old
                         (cl-substitute msg old msgs)
                       (append msgs (list msg)))
             beeper-store--outgoing)
    (beeper-store--run-message-hook chat-id 'upsert (list msg))))

(defun beeper-store-add-outgoing (msg)
  "Show MSG, which the server took to send, until its own record comes.
MSG has OUTGOING set, and the send's pendingMessageID as its ID.  The
server's own record can arrive before the answer to the send, so MSG
is looked up at once.  One the server never took, see
`beeper-store-outgoing-unsent-p', is only shown, until the sender
drops it or marks it failed."
  (beeper-store--put-outgoing msg)
  (beeper-store--check-outgoing (beeper-msg-chat-id msg) nil (list msg)))

(defun beeper-store-outgoing-unsent-p (msg)
  "Return non-nil if the server never took outgoing MSG to send.
Its attachment is still uploading, or failed to.  The server knows
nothing of it, so it is never looked up there."
  (plist-get (beeper-msg-outgoing msg) :unsent))

(defun beeper-store-outgoing-uploading-p (msg)
  "Return non-nil if outgoing MSG is still uploading its attachment."
  (and (beeper-store-outgoing-unsent-p msg)
       (not (beeper-store-outgoing-failed-p msg))))

(defun beeper-store--delete-temp (msg)
  "Delete the attachment of outgoing MSG when it is a temporary file.
That is one made only to send it, which OUTGOING marks `:temp'."
  (let ((outgoing (beeper-msg-outgoing msg)))
    (when (plist-get outgoing :temp)
      (ignore-errors (delete-file (plist-get outgoing :file))))))

(defun beeper-store-drop-outgoing (msg)
  "Stop showing outgoing MSG.
Its attachment goes too when OUTGOING marks it a temporary file
\(`:temp'): the message was the last to hold it."
  (beeper-store--delete-temp msg)
  (let* ((chat-id (beeper-msg-chat-id msg))
         (left (cl-remove (beeper-msg-id msg)
                          (gethash chat-id beeper-store--outgoing)
                          :key #'beeper-msg-id :test #'equal)))
    (if left
        (puthash chat-id left beeper-store--outgoing)
      (remhash chat-id beeper-store--outgoing))
    (beeper-store--run-message-hook chat-id 'drop
                                    (list (beeper-msg-id msg)))))

(defun beeper-store-outgoing-failed-p (msg)
  "Return non-nil if outgoing MSG is known not to have reached the server."
  (equal (alist-get 'status (beeper-msg-send-status msg)) "FAIL_RETRIABLE"))

(defun beeper-store-fail-outgoing (msg &optional reason)
  "Show outgoing MSG as failed: the server does not have it.
REASON says why; it defaults to \"not received by the server\"."
  (let ((failed (copy-sequence msg))
        (status `((status . "FAIL_RETRIABLE")
                  (message . ,(or reason "not received by the server")))))
    (setf (beeper-msg-send-status failed) status
          (beeper-msg-raw failed) (cons (cons 'sendStatus status)
                                        (assq-delete-all
                                         'sendStatus
                                         (copy-alist (beeper-msg-raw msg)))))
    (beeper-store--put-outgoing failed)))

(defun beeper-store--check-outgoing (chat-id &optional fail msgs)
  "Look up the outgoing messages of CHAT-ID, or only MSGS, on the server.
One the server has is dropped: its own record is shown already, or
comes with the event or the resync that set off the lookup.  With
FAIL, one the server does not have is shown as failed."
  (dolist (msg (cl-remove-if #'beeper-store-outgoing-unsent-p
                             (or msgs (gethash chat-id beeper-store--outgoing))))
    (let ((id (beeper-msg-id msg)))
      (beeper-api-get-message
       chat-id id
       :then (lambda (_)
               (when-let* ((current (beeper-store--find-outgoing chat-id id)))
                 (beeper-store-drop-outgoing current)))
       :else (lambda (err)
               (let ((current (beeper-store--find-outgoing chat-id id)))
                 (when (and fail current
                            (eql (beeper-api-error-status err) 404)
                            (not (beeper-store-outgoing-failed-p current)))
                   (beeper-store-fail-outgoing current))))))))

(defun beeper-store--check-all-outgoing ()
  "Look up every outgoing message, after the connection came back.
One the server still does not have was lost with the connection."
  (let (chat-ids)
    (maphash (lambda (chat-id _) (push chat-id chat-ids))
             beeper-store--outgoing)
    (dolist (chat-id chat-ids)
      (beeper-store--check-outgoing chat-id t))))

;;;; Connecting

(defun beeper-store--open-ws (gen)
  "Open the WebSocket for connection GEN."
  (setq beeper-store--seq nil)
  (let ((lost (lambda ()
                (when (= gen beeper-store--generation)
                  (beeper-store--set-state 'reconnecting)
                  (beeper-store--schedule-reconnect gen)))))
    (condition-case err
        (beeper-api-ws-open
         :on-event (lambda (event) (beeper-store--handle-event gen event))
         :on-close lost
         :on-refused (lambda () (beeper-store--refused gen)))
      (error
       (message "Beeper: WebSocket failed: %s" (error-message-string err))
       (funcall lost)))))

(defun beeper-store--refused (gen)
  "Stop connection GEN's retries: the server refused the access token.
A server signed out of Beeper refuses the one it had, as it takes its
sign-in's token as the API token."
  (when (= gen beeper-store--generation)
    (dolist (timer (list beeper-store--reconnect-timer
                         beeper-store--account-timer))
      (when (timerp timer) (cancel-timer timer)))
    (setq beeper-store--reconnect-timer nil
          beeper-store--account-timer nil
          beeper-store--reconnect-delay 1)
    (beeper-store--set-state 'unauthorized)
    (let ((say (lambda (signed-out)
                 (message "%s" (substitute-command-keys
                                (if signed-out
                                    "Beeper: the server is signed out of \
Beeper; \\[beeper-setup] signs it in"
                                  "Beeper: the server refused the access \
token; set a valid one, then \\[beeper]"))))))
      (beeper-api-setup-state
       :then (lambda (setup)
               (funcall say (equal (alist-get 'state setup) "needs-login")))
       :else (lambda (_) (funcall say nil))))))

(defun beeper-store-resume ()
  "Connect again after the server refused the access token.
The profile and its token are read again first."
  (when (eq beeper-connection-state 'unauthorized)
    (beeper-api-reread-profile)
    (beeper-store--set-state 'reconnecting)
    (beeper-store--reconnect beeper-store--generation)))

(defun beeper-store--schedule-reconnect (gen)
  "Try to reconnect connection GEN after the current backoff delay."
  (when (timerp beeper-store--reconnect-timer)
    (cancel-timer beeper-store--reconnect-timer))
  (setq beeper-store--reconnect-timer
        (run-at-time beeper-store--reconnect-delay nil
                     #'beeper-store--reconnect gen))
  (setq beeper-store--reconnect-delay
        (min 60 (* 2 beeper-store--reconnect-delay))))

(defun beeper-store--fetch-patched (gen then)
  "Ask the server of connection GEN whether it is patched, then call THEN.
The answer is asked again on every connect, as the server may have
restarted with or without the patch."
  (let ((done (lambda (patched)
                (when (= gen beeper-store--generation)
                  (setq beeper-store--capabilities
                        (plist-put beeper-store--capabilities :patched patched))
                  (when patched
                    (beeper-store--send-sync-drafts))
                  (funcall then)))))
    (beeper-api-patch-info
     :then (lambda (json)
             (funcall done (and (listp json)
                                (equal (alist-get 'name json) "beeper-el"))))
     :else (lambda (_) (funcall done nil)))))

(defun beeper-store--send-sync-drafts ()
  "Tell the patched server whether to share drafts, per `beeper-sync-drafts'.
The server keeps the choice, so it holds before a chat is opened."
  (beeper-api-set-draft-sync
   beeper-sync-drafts
   :else (lambda (err)
           (beeper-report 'sync-drafts 'failed
                          (format "Beeper: could not %s sharing drafts: %s"
                                  (if beeper-sync-drafts "start" "stop")
                                  (beeper-api-error-string err))
                          :error err))))

(defun beeper-store--reconnect (gen)
  "Reconnect connection GEN if the server answers, else try again later.
The server may have restarted with or without the patch, so that is
asked again before the WebSocket reopens, and on another port, so the
target file is read again first."
  (when (= gen beeper-store--generation)
    (beeper-api-reread-target)
    (beeper-api-info
     :then (lambda (_)
             (when (= gen beeper-store--generation)
               (beeper-store--fetch-patched
                gen (lambda () (beeper-store--open-ws gen)))))
     :else (lambda (_)
             (when (= gen beeper-store--generation)
               (beeper-store--schedule-reconnect gen))))))

(defun beeper-store--version<= (a b)
  "Return non-nil if version string A is not newer than B."
  (not (version< b a)))

(defun beeper-store--after-info (gen info then)
  "Continue connecting GEN once the server answered INFO; THEN at the end."
  (let ((version (alist-get 'version (alist-get 'app info))))
    (setq beeper-store--capabilities (list :server-version version))
    (if (and version
             (not (beeper-store--version<= beeper-api-minimum-server-version
                                           version)))
        (progn
          (beeper-store--set-state nil)
          (message "Beeper: server %s is older than the supported %s"
                   version beeper-api-minimum-server-version))
      ;; The patch decides how chats and messages are shown, so whether
      ;; it is there is known before anything loads.
      (let ((continue
             (lambda ()
               (when (= gen beeper-store--generation)
                 (beeper-store-refresh-accounts)
                 (beeper-store--load-chats gen then)
                 (beeper-store--open-ws gen)))))
        (beeper-store--fetch-patched gen continue)))))

(defun beeper-store--wait-for-server (gen tries then)
  "Wait for the server started for connection GEN to answer.
Give up after TRIES more probes.  THEN is for `beeper-store-connect'.
Each probe reads the target file again for the port the server writes
there once it runs."
  (when (= gen beeper-store--generation)
    (beeper-api-reread-target)
    (beeper-api-info
     :then (lambda (info)
             (when (= gen beeper-store--generation)
               (beeper-store--after-info gen info then)))
     :else (lambda (_)
             (when (= gen beeper-store--generation)
               (if (and (> tries 0) (beeper-api-server-running-p))
                   (run-at-time 0.5 nil #'beeper-store--wait-for-server
                                gen (1- tries) then)
                 (beeper-store--set-state 'server-not-running)))))))

(defun beeper-store-kill-buffers (&optional keep)
  "Kill Beeper's buffers, but those whose major mode is in the list KEEP.
Those are the buffers whose major mode is named beeper-.  A chat
buffer writes its unsent text as a draft when killed, which needs the
connection, so they go before it does."
  (dolist (buffer (buffer-list))
    (let ((mode (buffer-local-value 'major-mode buffer)))
      (when (and (string-prefix-p "beeper-" (symbol-name mode))
                 (not (memq mode keep)))
        (kill-buffer buffer)))))

(defun beeper-store-connect (&optional then)
  "Connect to the active profile's server and load the chat list.
The profile is read once, here: the connection keeps to its server
until it is closed, see `beeper-api-open-connection'.  Start a local
server first when none answers and a command is configured.  Call
THEN when the chat list is loaded.

Beeper's buffers but the chat list are killed first, see
`beeper-store-kill-buffers': what they show and wait for belongs to
the connection replaced, which may have been to another server."
  (beeper-store-kill-buffers '(beeper-root-mode))
  (beeper-store-disconnect)
  (beeper-api-open-connection)
  (setq beeper-store--connected-at (float-time))
  (let ((gen beeper-store--generation))
    (beeper-store--set-state 'connecting)
    (beeper-api-info
     :then (lambda (info)
             (when (= gen beeper-store--generation)
               (beeper-store--after-info gen info then)))
     :else (lambda (_)
             (when (= gen beeper-store--generation)
               (if (beeper-api-server-start)
                   (beeper-store--wait-for-server gen 120 then)
                 (beeper-store--set-state 'server-not-running)))))))

(defun beeper-store-disconnect ()
  "Close the connection and empty the store."
  (cl-incf beeper-store--generation)
  (beeper-api-close-connection)
  (dolist (timer (list beeper-store--reconnect-timer beeper-store--account-timer
                       beeper-store--accounts-push-timer))
    (when (timerp timer) (cancel-timer timer)))
  (setq beeper-store--reconnect-timer nil
        beeper-store--account-timer nil
        beeper-store--accounts-push-timer nil
        beeper-store--reconnect-delay 1
        beeper-store--seq nil
        beeper-store--load-state nil
        beeper-store--load-seen nil
        beeper-store--accounts nil
        beeper-store--labels nil
        beeper-store--capabilities nil
        beeper-store--connected-at nil)
  (maphash (lambda (_ held) (cancel-timer (car held))) beeper-store--held)
  (clrhash beeper-store--held)
  (maphash (lambda (_ timer) (cancel-timer timer)) beeper-store--merged-refreshes)
  (clrhash beeper-store--merged-refreshes)
  (maphash (lambda (_ check) (cancel-timer (car check)))
           beeper-store--activity-checks)
  (clrhash beeper-store--activity-checks)
  (clrhash beeper-store--merged-of)
  (clrhash beeper-store--members-asked)
  (maphash (lambda (_ entries)
             (dolist (cell entries) (cancel-timer (cdr cell))))
           beeper-store--typing)
  (clrhash beeper-store--typing)
  (clrhash beeper-store--chat-fetches)
  (clrhash beeper-store--preview-fetches)
  (clrhash beeper-store--preview-fills)
  (clrhash beeper-store--newest-sort)
  (clrhash beeper-store--expected)
  ;; The store forgets them, and with them the last hold on these files.
  (maphash (lambda (_ msgs) (mapc #'beeper-store--delete-temp msgs))
           beeper-store--outgoing)
  (clrhash beeper-store--outgoing)
  ;; The store is empty and its state set before any observer runs: one
  ;; that signals leaves it disconnected all the same.
  (let ((old (beeper-store-chats))
        (state-changed beeper-connection-state))
    (clrhash beeper-store--chats)
    (setq beeper-store-loading nil
          beeper-connection-state nil)
    (dolist (chat old)
      (run-hook-with-args 'beeper-chat-updated-functions chat nil))
    (run-hooks 'beeper-store-loading-hook)
    (when state-changed
      (run-hook-with-args 'beeper-connection-state-functions nil))))

(provide 'beeper-store)

;;; beeper-store.el ends here
