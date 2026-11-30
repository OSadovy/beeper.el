;;; beeper-chat.el --- Chat buffers  -*- lexical-binding: t; -*-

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

;; One buffer per open chat.  The history is an ewoc with one node per
;; message, whose data is the `beeper-msg' itself: messages are kept
;; nowhere else, but for the store's stand-ins for messages being
;; sent.  The ewoc's header says whether older messages are loading or
;; the start of history was reached; its footer says who is typing.
;; The input area goes after `beeper-chat--input-start'.
;;
;; Text wraps at `beeper-view-width', by `visual-line-mode'.  With
;; `beeper-chat-auto-fill-mode' on, the default through
;; `beeper-chat-mode-hook', that is the window's edge.  With it off,
;; `visual-fill-column-mode' sets a right margin so that text wraps at
;; `beeper-chat-fill-column', as in telega; it is turned on and off
;; with each window showing the buffer selected, as it sets the
;; selected window's margins, whatever buffer is in it.
;;
;; A buffer always holds one unbroken run of history.  Jumping outside
;; it clears the buffer and loads around the target.  A buffer that is
;; not at the live end ignores new messages until it pages forward.
;;
;; A merged chat's timeline holds the messages of its member chats.
;; Sort keys of different rooms cannot be compared, so such a buffer
;; pages with the server's opaque cursors, keeps the loaded sort key
;; range of each member, and cannot be loaded around a message: a jump
;; pages back from the newest messages instead.  Where the member
;; changes from one message to the next, a note names the new one by
;; its network; the buffer fetches the member chats for this, as the
;; chat list never brings them.
;;
;; Store events are queued in a set keyed by message ID and applied in
;; one batch a moment later, on an ordinary timer, whether the buffer
;; is displayed or not, or sooner when it is displayed.  Not an idle
;; timer: Emacs runs none after a prompt read from a timer until the
;; next command, which would hold back every chat meanwhile.  Redrawing
;; every message, as when names change, waits until a hidden buffer is
;; displayed: nothing but the screen needs it.

;;; Code:

(require 'cl-lib)
(require 'ewoc)
(require 'iso8601)
(require 'subr-x)
(require 'transient)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-view)
(require 'beeper-msg)
(require 'beeper-network)
(require 'visual-fill-column)

(autoload 'beeper-input-setup "beeper-input")
(autoload 'beeper-input-send "beeper-input" nil t)
(autoload 'beeper-input-newline "beeper-input" nil t)
(autoload 'beeper-input-cancel "beeper-input" nil t)
(autoload 'beeper-input-attach-file "beeper-input" nil t)
(autoload 'beeper-input-attach-clipboard "beeper-input" nil t)
(autoload 'beeper-input-pick-target "beeper-input" nil t)
(autoload 'beeper-input-history-previous "beeper-input" nil t)
(autoload 'beeper-input-history-next "beeper-input" nil t)
(autoload 'beeper-input-complete "beeper-input" nil t)
(autoload 'beeper-input-kill-keeping-text "beeper-input")
(autoload 'beeper-search-messages "beeper-search" nil t)
(autoload 'beeper-chat-info "beeper-info" nil t)
(autoload 'beeper-chat-toggle-pin "beeper-info" nil t)
(autoload 'beeper-chat-toggle-mute "beeper-info" nil t)
(autoload 'beeper-chat-toggle-archive "beeper-info" nil t)
(autoload 'beeper-chat-delete "beeper-info" nil t)
(autoload 'beeper-chat-toggle-low-priority "beeper-info" nil t)
(autoload 'beeper-chat-toggle-read "beeper-info" nil t)
(autoload 'beeper-chat-set-disappearing-timer "beeper-info" nil t)
(autoload 'beeper-chat-switch "beeper-info" nil t)
(autoload 'beeper-info--confirm-read "beeper-info")

(defgroup beeper-chat nil
  "Chat buffers."
  :group 'beeper
  :prefix "beeper-chat-")

;;;; Options, faces and hooks

(defcustom beeper-chat-fill-column fill-column
  "Width of a chat without auto fill: its text wraps there.
That is while `beeper-chat-auto-fill-mode' is off; while it is on, a
chat is as wide as its window."
  :type 'natnum
  :set #'beeper-view-set-fill-column
  :group 'beeper-chat)

(define-minor-mode beeper-chat-auto-fill-mode
  "Toggle drawing the chat for the width of its windows.
When on, the chat is drawn for the width of the narrowest window
showing it, and drawn again when it changes, as when a window is
split or resized or the text is scaled.  When off, its text wraps at
`beeper-chat-fill-column', whatever the window.  It is turned on in
every chat from `beeper-chat-mode-hook', where loading this library
puts it.  To turn it off for all chats, remove it from there once the
library is loaded, as with

  (with-eval-after-load \\='beeper-chat
    (remove-hook \\='beeper-chat-mode-hook #\\='beeper-chat-auto-fill-mode))

As telega's `telega-chat-auto-fill-mode'."
  :group 'beeper-chat
  (when beeper-view--fill-column
    (beeper-view-refit)
    (beeper-chat--wrap)))

(add-hook 'beeper-chat-mode-hook #'beeper-chat-auto-fill-mode)

(defcustom beeper-chat-show-avatars t
  "Non-nil means show the senders' avatars beside their messages.
They are shown on displays that can show images."
  :type 'boolean
  :group 'beeper-chat)

(defcustom beeper-chat-show-images t
  "Non-nil means show pictures, stickers and video stills in chats.
They are shown on displays that can show images; see also
`beeper-image-auto-download-limit'."
  :type 'boolean
  :group 'beeper-chat)

(defcustom beeper-chat-auto-mark-read t
  "Non-nil means mark a chat read as far as its messages are read.
A message is read once point reaches it in the selected window of a
focused frame, and every message is once point is in the input area.
Scrolling counts as far as it drags point along.  A message that
arrives while visible in a window of a focused frame is read too.  A
second after, the chat is marked read through the newest message read
then.  When nil, chats are marked read only with
`beeper-chat-mark-read'."
  :type 'boolean
  :group 'beeper-chat)

(defcustom beeper-chat-jump-max-pages 10
  "Most pages of older history loaded to reach a message in a merged chat.
A merged chat's history cannot be loaded around a message, so jumping
to one not loaded pages back until it is found.  After this many pages
the jump gives up and says so.  nil means no limit."
  :type '(choice (natnum :tag "Pages") (const :tag "No limit" nil))
  :group 'beeper-chat)

(defcustom beeper-chat-open-position 'first-unread
  "Where point goes when a chat is opened, or loaded again from its end.
`first-unread' means the first unread message, or the end when there
is none; `end' means the end, in the input area.  Opening a chat at a
message, as from a search hit or a link, goes to that message either
way."
  :type '(choice (const :tag "First unread message" first-unread)
                 (const :tag "End" end))
  :group 'beeper-chat)

(defface beeper-chat-history-state '((t :inherit shadow))
  "Face of the line above the history: loading, or start of history."
  :group 'beeper-chat)

(defface beeper-chat-account-trouble '((t :inherit warning))
  "Face for trouble shown in the header line.
That is the connection's state while it is not ready, and the chat's
account's when the account is disconnected or needs a reconnect."
  :group 'beeper-chat)

(defface beeper-chat-typing '((t :inherit (italic shadow)))
  "Face of the line saying who is typing."
  :group 'beeper-chat)

(defface beeper-chat-source-note '((t :inherit shadow))
  "Face of the note naming the member chat of the messages below it.
Such notes are drawn in a merged chat where the member changes; the
network's name in them keeps its color."
  :group 'beeper-chat)

(defvar beeper-chat-opened-hook nil
  "Hook run in a chat buffer just created by `beeper-chat-open'.")

(defvar beeper-chat-reopened-hook nil
  "Hook run in a chat buffer `beeper-chat-open' shows that was open already.
Not when it is asked to go to a message, which moves as a jump does.")

(defvar beeper-chat-landed-hook nil
  "Hook run in a chat buffer once loading has placed point.
That is when the chat is opened or reloaded, and when a jump had to
load history before it could move: point is then on the message
jumped to, or where opening puts it.  A jump to a message already
loaded moves at once and reports `jump' through `beeper-report'
instead.  Loading asks the server, so the hook runs after
`beeper-chat-open' has returned, and after `beeper-chat-mode-hook'
and `beeper-chat-opened-hook'.")

(defvar beeper-chat-message-functions nil
  "Abnormal hook run with OLD and NEW when a live event changes a message.
It runs in the chat buffer once the buffer shows the change, whether
the buffer is displayed or not.  Events are taken in a moment after
they come, or once a running command is done;
`beeper-chat-change-time' tells when the event came.  OLD nil
means NEW is a message just added; NEW nil means OLD was removed; with
both, NEW replaces OLD, as when it is edited, reacted to, or its
status changes.  Hidden messages run it too (`beeper-msg-hidden-p').
Messages loaded with a page of history do not run it, nor do those
taken out with a member that left a merged chat, nor the user's own
messages no longer shown as being sent, nor redrawing.  A function
that signals an error does not keep the change from the others.
Use it to follow what an open chat shows.  For new messages from
others in any chat, see `beeper-message-received-functions'; for
every raw upsert, delete and drop, `beeper-store-message-functions'.")

(defvar beeper-chat-change-time nil
  "When the event `beeper-chat-message-functions' runs for came.
It is bound while the hook runs, to a float time, or to nil when the
change did not come as an event of its own.  The hook runs a moment
after the event, in a buffer displayed or not, or once a running
command is done, so this is that much earlier.")

(defvar beeper-chat--newest-loaded-hook nil
  "Hook run in a chat buffer once its newest messages have loaded.
They may be newer than the chat's preview.")

(defvar beeper-chat-message-inserted-functions nil
  "Abnormal hook run with MSG, START and END after a message is printed.
It runs in the chat buffer each time a node is printed or reprinted,
with START and END the region of its text.  Hidden messages print
nothing and do not run it.  Functions may change text properties but
not the text.")

;;;; State

(defconst beeper-chat--flush-delay 0.05
  "Seconds after an event before pending message events are applied.
Events coming within it are applied in one batch.")

(defvar beeper-chat--load-retry-delay 2
  "Seconds before the newest messages are asked for again after a server error.
The server sometimes fails a chat it has only just made: it cannot
find the room's bridge yet.  Asking again a moment later works.")

(defconst beeper-chat--initial-count 50
  "Messages to load on open at least.")

(defconst beeper-chat--initial-cap 300
  "Most messages loaded on open while looking for the first unread one.
That is when the history is loaded from the newest messages back; see
`beeper-chat--opens-at-read-p' for when it is not.")

(defconst beeper-chat--prefetch-margin 10
  "Messages from an end of the loaded history where the next page loads.
Fewer than a page: the page takes point out of the margin again, so
it does not ask for another.")

(defconst beeper-chat--before-all "-9007199254740991"
  "A sort key below every message's.")

(defvar beeper-chat--read-delay 1.0
  "Seconds after messages come into view that they are marked read.")

(defvar-local beeper-chat--id nil "The ID of this buffer's chat.")

(defvar-local beeper-chat--ewoc nil)

(defvar-local beeper-chat--nodes nil
  "Hash table of message ID to ewoc node.")

(defvar-local beeper-chat--events nil
  "Hash table of Matrix event ID to the ID of a loaded message.")

(defvar-local beeper-chat--input-start nil
  "Marker at the end of the history, where the input area goes.
Its insertion type is t so that it follows the ewoc's footer, which is
redrawn just before it; code that inserts text at it moves it too.")

(defvar-local beeper-chat--unread-from nil
  "Sort number of the last read message when the buffer was opened.
It is nil when nothing was unread then, and in a merged chat, whose
read positions are its members' own: see
`beeper-chat--member-unread-from'.")

(defvar-local beeper-chat--member-unread-from nil
  "In a merged chat, hash table of member chat ID to its read position.
That is the sort number of the member's last read message when the
buffer was opened, or when the member first reached the store if that
was later; nil when nothing in the member was unread then.  A member
not seen yet has no entry.")

(defvar-local beeper-chat--receipts nil
  "Hash table of chat ID to where others' read receipts are, as loaded.
The value is (NEWEST . READERS): NEWEST is the newest loaded message
whose `seen' names someone other than the user, and READERS an alist
of each reader so named to the newest loaded message naming them.  A
reader is a participant ID, or t for a `seen' of t or a time, which
names no one.  The server gives another person's `seen' only to the
newest message they read, where their receipt is, and a receipt reads
everything before it: so a message was read by every reader whose
message is no older.  A receipt only moves forward, so a message that
loses its mark, its receipt having moved on, keeps its place here.
In a merged chat, each member has its own entry; any other chat's
messages are its own.")

(defvar-local beeper-chat--oldest nil "Lowest sort number loaded.")
(defvar-local beeper-chat--newest nil "Highest sort number loaded.")

(defvar-local beeper-chat--merged nil
  "Non-nil when the buffer's run of history is a merged chat's timeline.
It is set when the run is started, from the chat stored then.")

(defun beeper-chat--order< (a b)
  "Return non-nil if message A comes before message B in this buffer.
A merged chat's timeline is ordered by `beeper-msg-merged-order<',
any other chat by `beeper-msg-order<'."
  (if beeper-chat--merged
      (beeper-msg-merged-order< a b)
    (beeper-msg-order< a b)))

(defvar-local beeper-chat--older-cursor nil
  "In a merged chat, the server's cursor for the page before the run.")

(defvar-local beeper-chat--newer-cursor nil
  "In a merged chat, the server's cursor for the page after the run.")

(defvar-local beeper-chat--ranges nil
  "In a merged chat, hash table of member chat ID to its loaded range.
The range is (OLDEST . NEWEST), the member's lowest and highest sort
numbers loaded.  `beeper-chat--oldest' and `beeper-chat--newest' are
not kept for a merged chat.")

(defvar-local beeper-chat--start-p nil
  "Non-nil when the oldest message of the chat is loaded.")

(defvar-local beeper-chat--backfill-p nil
  "Non-nil when the network may still send messages older than the loaded.
The server answered with no older messages, but said there may be
more: it asked the network for them, which did not answer in time.
Nothing asks again on its own; the commands that load older messages
do.  Never non-nil with `beeper-chat--start-p'.")

(defvar-local beeper-chat--live-p nil
  "Non-nil when the newest messages are loaded and live ones are added.")

(defvar-local beeper-chat--loading nil
  "What is being fetched: nil, `older' or `newer'.")

(defvar-local beeper-chat--gen 0
  "Incremented when the buffer is cleared; older callbacks do nothing.")

(defvar-local beeper-chat--dirty nil
  "Hash table of message ID to a pending event.
The event is (upsert . MSG), `delete', `drop' or `refetch'.  `drop'
takes the message out, as `delete' does, for a reason other than its
deletion.")

(defvar-local beeper-chat--received nil
  "Hash table of message ID to when the store last passed on its event.")

(defvar-local beeper-chat--redraw-all nil
  "Non-nil when every node must be redrawn at the next flush.")

(defvar-local beeper-chat--timer nil)

(defvar-local beeper-chat--failed-p nil
  "Non-nil after a page failed to load, until a retry is due.
Reaching an edge of the history does not fetch meanwhile; the load
commands and a backoff timer clear it.")

(defvar-local beeper-chat--retry-delay 5
  "Seconds before automatic paging is tried again after a failure.")

(defvar-local beeper-chat--target-id nil
  "The message the buffer was last loaded around, or nil.")

(defvar-local beeper-chat--held nil
  "Live messages that arrived while a forward page was being fetched.
Each is (MSG . TIME), TIME being when its event came.")

(defvar-local beeper-chat--held-gone nil
  "IDs of messages deleted while a forward page was being fetched.
None was loaded, but the page, made before, may bring them.")

(defvar-local beeper-chat--targets nil
  "Hash table of reply target ID to its `beeper-msg', `pending' or `failed'.")

(defvar-local beeper-chat--waiting nil
  "Hash table of reply target ID to the IDs of the messages replying to it.")

(defvar-local beeper-chat--names nil
  "Hash table of participant ID to display name, or nil until needed.")

(defvar-local beeper-chat--self-ids nil
  "The user's own IDs for this chat, or nil until needed.")

(defvar-local beeper-chat--typing nil
  "Participant IDs typing in this chat.")

(defvar-local beeper-chat--footer ""
  "The ewoc's footer as last drawn.")

(defvar-local beeper-chat--jump-origin nil
  "Anchor of where the last jump started, see `beeper-chat--anchor'.")

(defvar-local beeper-chat--read-timer nil)

(defvar-local beeper-chat--read-arrived nil
  "IDs of messages from someone else that arrived while the buffer was shown.
One still visible when the mark-read delay is over is read, see
`beeper-chat--arrived-candidate'.")

(defvar-local beeper-chat--read-marked nil
  "Sort number of the message this buffer last marked read through.")

(defvar-local beeper-chat--member-read-marked nil
  "In a merged chat, hash table of member chat ID to a sort number.
That of the member's message this buffer last marked read through.")

(defvar-local beeper-chat--ctx nil
  "The printing context, or nil until it is next needed.")

(defvar-local beeper-chat--name-fn nil)
(defvar-local beeper-chat--target-fn nil)

(defvar beeper-chat--print-prev nil
  "The message before a node being entered, while it is printed.")

(defvar beeper-chat--printing nil
  "The message being printed.")

(defvar beeper-chat--composed-maps nil
  "Alist of a part's keymap to that keymap over the history keymap.")

;;;; Accessors

(defun beeper-chat-buffer-chat ()
  "Return the `beeper-chat' of the current chat buffer, or nil."
  (and beeper-chat--id (beeper-store-chat beeper-chat--id)))

(defun beeper-chat-history-state ()
  "Return the state of the top of the current chat buffer's history.
That is `loading' while older messages are fetched, `start' once the
oldest message is loaded, `pending' while the network may still send
older ones (see `beeper-chat--backfill-p'), and nil otherwise."
  (cond ((eq beeper-chat--loading 'older) 'loading)
        (beeper-chat--start-p 'start)
        (beeper-chat--backfill-p 'pending)))

(defun beeper-chat-live-newest-message ()
  "Return the newest loaded message of the current chat buffer, or nil.
That is nil unless the buffer is at the live end, its newest messages
loaded, so that the message returned is the chat's newest one."
  (and beeper-chat--ewoc beeper-chat--live-p
       (let ((last (ewoc-nth beeper-chat--ewoc -1)))
         (and last (ewoc-data last)))))

(defun beeper-chat--last-read-num (chat)
  "Return the sort number of CHAT's last read message, or nil.
A chat never read, such as a message request, has no read position:
it is then below every message, all of it unread.  Nil without CHAT."
  (and chat
       (beeper-api--sort-num (or (beeper-chat-last-read-sort-key chat)
                                 beeper-chat--before-all))))

(defun beeper-chat--self-ids ()
  "Return the user's own user IDs, from the accounts and the chat."
  (or beeper-chat--self-ids
      (setq beeper-chat--self-ids
            (delete-dups
             (delq nil
                   (append
                    (mapcar (lambda (account)
                              (let ((user (beeper-account-user account)))
                                (and user (beeper-user-id user))))
                            (beeper-store-accounts))
                    (let ((chat (beeper-chat-buffer-chat)))
                      (and chat
                           (mapcar (lambda (u)
                                     (and (beeper-user-self-p u)
                                          (beeper-user-id u)))
                                   (beeper-chat-participants chat))))))))))

(defun beeper-chat--sender-name (user-id)
  "Return the display name of participant USER-ID, or nil."
  (unless beeper-chat--names
    (setq beeper-chat--names (make-hash-table :test #'equal))
    (dolist (user (let ((chat (beeper-chat-buffer-chat)))
                    (and chat (beeper-chat-participants chat))))
      (puthash (beeper-user-id user) (beeper-user-name user)
               beeper-chat--names)))
  (gethash user-id beeper-chat--names))

(defun beeper-chat--avatar (msg)
  "Return the avatar image object of the sender of MSG, or nil."
  (let* ((id (beeper-msg-sender-id msg))
         (chat (beeper-chat-buffer-chat))
         (user (and id chat
                    (cl-find id (beeper-chat-participants chat)
                             :key #'beeper-user-id :test #'equal)))
         (name (or (and id (beeper-chat--sender-name id))
                   (beeper-msg-sender-name msg)
                   id "")))
    (if user
        (beeper-image-user-avatar user 2)
      (beeper-image-avatar (or id "") name nil 2))))

;;;; Event IDs

(defun beeper-chat--event-id (msg)
  "Return MSG's Matrix event ID, or nil.
Only a patched server reports it."
  (let ((id (alist-get 'eventID (beeper-msg-raw msg))))
    (and (stringp id) (string-prefix-p "$" id) id)))

(defun beeper-chat--node (id)
  "Return the node of the loaded message with message or event ID ID, or nil."
  (or (gethash id beeper-chat--nodes)
      (let ((msg-id (gethash id beeper-chat--events)))
        (and msg-id (gethash msg-id beeper-chat--nodes)))))

(defun beeper-chat--index-event (msg)
  "Record the event ID of loaded MSG, if it has one."
  (when-let* ((event (beeper-chat--event-id msg)))
    (puthash event (beeper-msg-id msg) beeper-chat--events)))

;;;; Point

(defun beeper-chat--history-end ()
  "Return the end of the history, before the footer, where new messages go."
  (- beeper-chat--input-start (length beeper-chat--footer)))

(defun beeper-chat--node-end (node)
  "Return the end of NODE's text."
  (if-let* ((next (ewoc-next beeper-chat--ewoc node)))
      (ewoc-location next)
    (beeper-chat--history-end)))

(defun beeper-chat--part-key (pos)
  "Return the kind of message part at POS, as an anchor knows it.
A separator is told apart by its own kind, the day's or the unread
one; text outside any part, as before a trailer, is nil."
  (let ((part (get-text-property pos 'beeper-msg-part)))
    (if (eq (car-safe part) 'separator) part (car-safe part))))

(defun beeper-chat--part-runs (node)
  "Return the parts of NODE's text in order, each (KEY START END)."
  (let ((pos (ewoc-location node))
        (end (beeper-chat--node-end node))
        (runs nil))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'beeper-msg-part nil end)))
        (push (list (beeper-chat--part-key pos) pos next) runs)
        (setq pos next)))
    (nreverse runs)))

(defvar beeper-input--start)

(defun beeper-chat--text-start ()
  "Return the start of the text typed in the input, after its prompt.
That is the end of the buffer while there is no input area."
  (or (and (bound-and-true-p beeper-input--start)
           (marker-position beeper-input--start))
      (point-max)))

(defun beeper-chat--anchor (pos)
  "Return what is at POS, for finding it again after a redraw.
A position in a message is kept as the part it is in, which of the
message's parts of that kind it is, and its distance from the part's
start: separators and the header above it, and reactions and marks
after it, come and go with a redraw.  A position above the first
message stays there while that message is first, and goes to it when
older messages come above it.  One below the last message is anchored
to that message's last character.  A position in the input's state
lines and prompt is kept as its distance from the end of the history,
and one in the text typed after them as its distance from that text's
start."
  (let ((first (and beeper-chat--ewoc (ewoc-nth beeper-chat--ewoc 0))))
    (cond
     ((>= pos (beeper-chat--text-start))
      (list 'input (- pos (beeper-chat--text-start))))
     ((>= pos beeper-chat--input-start)
      (list 'prompt (- pos beeper-chat--input-start)))
     ((and first (< pos (ewoc-location first)))
      (list 'header pos (beeper-msg-id (ewoc-data first))
            (beeper-chat--anchor (ewoc-location first))))
     (t (beeper-chat--message-anchor pos)))))

(defun beeper-chat--message-anchor (pos)
  "Return what is at POS in the messages; see `beeper-chat--anchor'."
  (let ((node (ewoc-locate beeper-chat--ewoc pos)))
    (when node
      ;; Hidden messages print nothing and share their position with
      ;; the next node; take the last node starting at or before POS.
      (let ((next (ewoc-next beeper-chat--ewoc node)))
        (while (and next (<= (ewoc-location next) pos))
          (setq node next
                next (ewoc-next beeper-chat--ewoc node)))))
    (if (not node)
        (list 'top)
      (let ((id (beeper-msg-id (ewoc-data node)))
            (pos (max pos (ewoc-location node)))
            (seen 0)
            (anchor nil))
        (pcase-dolist (`(,key ,start ,end) (beeper-chat--part-runs node))
          (unless anchor
            (if (and (<= start pos) (< pos end))
                (setq anchor (list 'node id key seen (- pos start)))
              (when (equal key (beeper-chat--part-key pos))
                (cl-incf seen)))))
        ;; Below the last message, as on the line of who is typing.
        (or anchor (list 'after id))))))

(defun beeper-chat--anchor-position (anchor)
  "Return the position of ANCHOR from `beeper-chat--anchor', or nil.
A part no longer drawn gives the message's start when it was above
the body, and its last character otherwise."
  (pcase anchor
    (`(input ,offset) (min (+ (beeper-chat--text-start) offset) (point-max)))
    (`(prompt ,offset) (min (+ beeper-chat--input-start offset)
                            (beeper-chat--text-start)))
    (`(header ,pos ,id ,below)
     (let ((first (ewoc-nth beeper-chat--ewoc 0)))
       (if (and first (equal (beeper-msg-id (ewoc-data first)) id))
           (min pos (ewoc-location first))
         (beeper-chat--anchor-position below))))
    (`(node ,id ,key ,nth ,offset)
     (let ((node (gethash id beeper-chat--nodes)))
       (and node
            (let* ((start (ewoc-location node))
                   (last (max start (1- (beeper-chat--node-end node))))
                   (runs (cl-remove-if-not (lambda (run) (equal (car run) key))
                                           (beeper-chat--part-runs node)))
                   (run (or (nth nth runs) (car (last runs)))))
              (cond (run (min (+ (nth 1 run) offset) (1- (nth 2 run))))
                    ((or (eq key 'header) (eq (car-safe key) 'separator))
                     start)
                    (t last))))))
    (`(after ,id)
     (let ((node (gethash id beeper-chat--nodes)))
       (and node
            (max (ewoc-location node) (1- (beeper-chat--node-end node))))))
    (_ (point-min))))

;;;; Editing above the input

;; The input area is the end of the buffer, and only its text records
;; undo.  Everything above it -- the history, the typing line, and the
;; input's own state lines and prompt -- changes only through
;; `beeper-chat--edit-above-input'.  Undo records buffer positions, so
;; each such change moves every recorded position by what it added or
;; removed; without that, an undo after a message arrives would cut
;; into the history (`primitive-undo' binds `inhibit-read-only') and
;; leave the input as it was.

(defvar beeper-chat--editing-above nil
  "The buffer `beeper-chat--edit-above-input' is running in, or nil.")

(defun beeper-chat--shift-undo-entry (entry delta)
  "Return undo ENTRY with its buffer positions moved by DELTA."
  (pcase entry
    ((pred integerp) (+ entry delta))
    (`(,(and beg (pred integerp)) . ,(and end (pred integerp)))
     (cons (+ beg delta) (+ end delta)))
    (`(,(and text (pred stringp)) . ,(and pos (pred integerp)))
     (cons text (if (< pos 0) (- pos delta) (+ pos delta))))
    (`(nil ,prop ,val ,(and beg (pred integerp)) . ,(and end (pred integerp)))
     (cl-list* nil prop val (+ beg delta) (+ end delta)))
    (`(apply ,(and d (pred integerp)) ,(and beg (pred integerp))
             ,(and end (pred integerp)) . ,rest)
     (cl-list* 'apply d (+ beg delta) (+ end delta) rest))
    (_ entry)))

(defun beeper-chat--shift-undo (delta)
  "Move the positions recorded for undo by DELTA.
The lists are changed in place: `undo-equiv-table' and a pending undo
refer to their cells."
  (unless (zerop delta)
    (let ((seen (make-hash-table :test #'eq))
          (tail buffer-undo-list))
      (while (consp tail)
        (puthash tail t seen)
        (setcar tail (beeper-chat--shift-undo-entry (car tail) delta))
        (setq tail (cdr tail)))
      ;; A pending undo usually continues down the same list; its own
      ;; cells (an undo in region) belong to this buffer only when the
      ;; last command undid here.
      (when (and (memq last-command '(undo undo-only undo-redo))
                 (eq (current-buffer) (window-buffer (selected-window))))
        (setq tail pending-undo-list)
        (while (and (consp tail) (not (gethash tail seen)))
          (setcar tail (beeper-chat--shift-undo-entry (car tail) delta))
          (setq tail (cdr tail)))))))

(defun beeper-chat--call-editing-above (fn)
  "Call FN to edit only the text above the input.
See `beeper-chat--edit-above-input'."
  (if (eq beeper-chat--editing-above (current-buffer))
      (funcall fn)
    (let ((saved (beeper-view-save-positions #'beeper-chat--anchor))
          (size (buffer-size))
          (beeper-chat--editing-above (current-buffer))
          (inhibit-read-only t))
      (unwind-protect
          (let ((buffer-undo-list t))
            (funcall fn))
        ;; The input is the buffer's tail, so it moved by what the
        ;; buffer gained or lost, however far FN got.
        (beeper-chat--shift-undo (- (buffer-size) size))
        (beeper-view-restore-positions saved #'beeper-chat--anchor-position)))))

(defmacro beeper-chat--edit-above-input (&rest body)
  "Run BODY to edit only the text above the input.
BODY may change read-only text, and its changes are not recorded for
undo.  Afterwards, or after an error, the positions recorded for undo
in the input have moved with the text, and point, the windows and the
mark are back on their messages or in the input; see beeper-view.el.
A use inside another in the same buffer is part of the outer one."
  (declare (indent 0) (debug t))
  `(beeper-chat--call-editing-above (lambda () ,@body)))

;;;; Reply targets

(defun beeper-chat--reply-target (target-id)
  "Return the message TARGET-ID, or nil and fetch it.
The message being printed is recorded as waiting for it, and redrawn
when it arrives."
  (if-let* ((node (beeper-chat--node target-id)))
      (ewoc-data node)
    (let ((cached (gethash target-id beeper-chat--targets)))
      (cond ((beeper-msg-p cached) cached)
            ((eq cached 'failed) nil)
            (t
             (when beeper-chat--printing
               (cl-pushnew (beeper-msg-id beeper-chat--printing)
                           (gethash target-id beeper-chat--waiting)
                           :test #'equal))
             (unless cached
               (puthash target-id 'pending beeper-chat--targets)
               (beeper-chat--fetch-target target-id))
             nil)))))

(defun beeper-chat--fetch-target (target-id)
  "Fetch reply target TARGET-ID and redraw the messages waiting for it."
  (beeper-api-get-message
   beeper-chat--id target-id
   :then (beeper-chat--guard
          (lambda (msg)
            (puthash target-id msg beeper-chat--targets)
            (let ((ids (gethash target-id beeper-chat--waiting)))
              (remhash target-id beeper-chat--waiting)
              (dolist (id ids)
                (beeper-chat-redraw-message id)))))
   :else (beeper-chat--guard
          (lambda (_err)
            (puthash target-id 'failed beeper-chat--targets)
            (remhash target-id beeper-chat--waiting)))))

;;;; Printing

(defvar-keymap beeper-chat-history-map
  :doc "Keymap on the history of a chat buffer."
  "n" #'beeper-chat-next-message
  "p" #'beeper-chat-previous-message
  "<" #'beeper-chat-load-older
  ">" #'beeper-chat-load-newer
  "g" #'beeper-chat-refresh
  "q" #'quit-window
  "?" #'beeper-chat-menu
  "r" #'beeper-msg-reply
  "e" #'beeper-msg-edit
  "d" #'beeper-msg-delete
  "!" #'beeper-msg-react
  "c" #'beeper-msg-copy-text
  "l" #'beeper-msg-copy-link
  "f" #'beeper-msg-forward
  "i" #'beeper-msg-details
  "o" #'beeper-msg-menu)

(defun beeper-chat--keymap-over (map)
  "Return the keymap for text whose own keymap is MAP, or nil."
  (cond ((null map) beeper-chat-history-map)
        ((eq map beeper-chat-history-map) map)
        (t (or (cdr (assq map beeper-chat--composed-maps))
               (let ((composed (make-composed-keymap
                                (list map beeper-chat-history-map))))
                 (push (cons map composed) beeper-chat--composed-maps)
                 (push (cons composed composed) beeper-chat--composed-maps)
                 composed)))))

(defun beeper-chat--decorate (start end)
  "Make the text from START to END read-only history."
  (let ((pos start))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'keymap nil end)))
        (put-text-property pos next 'keymap
                           (beeper-chat--keymap-over
                            (get-text-property pos 'keymap)))
        (setq pos next))))
  (put-text-property start end 'read-only t))

(defun beeper-chat--ctx ()
  "Return the printing context for `beeper-msg-insert'.
It is built once and kept until the chat or the accounts change."
  (or beeper-chat--ctx
      (setq beeper-chat--ctx
            (list :unread-from (if beeper-chat--merged
                                   (let ((table beeper-chat--member-unread-from))
                                     (lambda (msg)
                                       (gethash (beeper-msg-chat-id msg) table)))
                                 beeper-chat--unread-from)
                  :sender-name beeper-chat--name-fn
                  :reply-target beeper-chat--target-fn
                  :self-ids (beeper-chat--self-ids)
                  :read-p (let ((buffer (current-buffer)))
                            (lambda (msg)
                              (and (buffer-live-p buffer)
                                   (with-current-buffer buffer
                                     (beeper-chat--read-p msg)))))
                  :readers (let ((buffer (current-buffer)))
                             (lambda (msg)
                               (and (buffer-live-p buffer)
                                    (with-current-buffer buffer
                                      (beeper-chat--readers msg)))))
                  :avatar (and beeper-chat-show-avatars
                               (beeper-image-available-p)
                               (let ((buffer (current-buffer)))
                                 (lambda (msg)
                                   (with-current-buffer buffer
                                     (beeper-chat--avatar msg)))))
                  :images (and beeper-chat-show-images
                               (beeper-image-available-p))
                  :source (and beeper-chat--merged
                               (let ((buffer (current-buffer)))
                                 (lambda (msg)
                                   (with-current-buffer buffer
                                     (beeper-chat--source-note msg)))))
                  :redraw (let ((buffer (current-buffer)))
                            (lambda (msg)
                              (when (buffer-live-p buffer)
                                (with-current-buffer buffer
                                  (beeper-chat-redraw-message
                                   (beeper-msg-id msg))))))))))

(defun beeper-chat--print (msg)
  "Print MSG at point, as the ewoc's printer."
  (let* ((start (point))
         (node (gethash (beeper-msg-id msg) beeper-chat--nodes))
         (prev (if node
                   (let ((p (ewoc-prev beeper-chat--ewoc node)))
                     (and p (ewoc-data p)))
                 beeper-chat--print-prev))
         (beeper-chat--printing msg))
    (beeper-msg-insert msg prev (beeper-chat--ctx))
    (let ((end (point)))
      (when (> end start)
        (beeper-chat--decorate start end)
        (run-hook-with-args 'beeper-chat-message-inserted-functions
                            msg start end)))))

(defun beeper-chat--source-note (msg)
  "Return the note naming the member chat MSG comes from, or nil.
That is the member's network, and what tells it apart from another
member on the same network; see `beeper-network-member-label'.  Nil
while the member chat is not in the store."
  (let* ((chat (beeper-chat-buffer-chat))
         (members (and chat (beeper-store-member-chats chat)))
         (member (cl-find (beeper-msg-chat-id msg) members
                          :key #'beeper-chat-id :test #'equal))
         (label (and member (beeper-network-member-label
                             member members 'beeper-chat-source-note))))
    (and label
         (concat (propertize "── " 'face 'beeper-chat-source-note)
                 label
                 (propertize " ──" 'face 'beeper-chat-source-note)))))

(defun beeper-chat--line (text face)
  "Return TEXT as a history line in FACE, or \"\" when TEXT is nil."
  (if text
      (let ((s (propertize (concat text "\n") 'face face 'read-only t)))
        (put-text-property 0 (length s) 'keymap beeper-chat-history-map s)
        s)
    ""))

(defun beeper-chat--typing-text ()
  "Return the sentence saying who is typing, or nil.
A name is said once: in a merged chat, one person may be typing in two
of its members."
  (let ((names (delete-dups
                (mapcar (lambda (id) (or (beeper-chat--sender-name id) id))
                        beeper-chat--typing))))
    (pcase (length names)
      (0 nil)
      (1 (format "%s is typing…" (car names)))
      (_ (format "%s and %s are typing…"
                 (string-join (butlast names) ", ")
                 (car (last names)))))))

(defun beeper-chat--update-hf ()
  "Redraw the ewoc's header and footer."
  (beeper-chat--edit-above-input
    (setq beeper-chat--footer (beeper-chat--line (beeper-chat--typing-text)
                                                 'beeper-chat-typing))
    (ewoc-set-hf beeper-chat--ewoc
                 (beeper-chat--line
                  (pcase (beeper-chat-history-state)
                    ('loading "Loading older messages")
                    ('start "Start of history")
                    ('pending "Older messages not received yet"))
                  'beeper-chat-history-state)
                 beeper-chat--footer)))

;;;; Nodes

(defun beeper-chat--member-id (msg)
  "Return the ID of the chat holding MSG: a member, in a merged chat."
  (or (beeper-msg-chat-id msg) beeper-chat--id))

(defun beeper-chat--member-range (msg)
  "Return the loaded range of MSG's member in a merged chat, or nil.
See `beeper-chat--ranges'."
  (gethash (beeper-chat--member-id msg) beeper-chat--ranges))

(defun beeper-chat--note-range (msg)
  "Widen the loaded sort number range to include MSG.
In a merged chat, that is the range of MSG's member."
  (let ((n (beeper-msg-sort-num msg)))
    (if beeper-chat--merged
        (let ((range (beeper-chat--member-range msg)))
          (if (null range)
              (puthash (beeper-chat--member-id msg) (cons n n)
                       beeper-chat--ranges)
            (when (< n (car range)) (setcar range n))
            (when (> n (cdr range)) (setcdr range n))))
      (when (or (null beeper-chat--oldest) (< n beeper-chat--oldest))
        (setq beeper-chat--oldest n))
      (when (or (null beeper-chat--newest) (> n beeper-chat--newest))
        (setq beeper-chat--newest n)))))

(defun beeper-chat--redraw-node (node)
  "Redraw NODE if it is non-nil."
  (when node
    (ewoc-invalidate beeper-chat--ewoc node)))

(defun beeper-chat--redraw-from (node)
  "Redraw the nodes from NODE on whose display may depend on what precedes.
That is the first visible node, whose separators and grouping depend
on the message above it, and further on through own messages and
hidden ones, up to the first visible message from someone else: which
unread message carries the unread separator depends on every own
message before it.  In a merged chat, see
`beeper-chat--redraw-from-merged'."
  (if beeper-chat--merged
      (beeper-chat--redraw-from-merged node)
    (let ((from beeper-chat--unread-from)
          (seen nil))
      (while node
        (let* ((msg (ewoc-data node))
               (later (and from (> (beeper-msg-sort-num msg) from)))
               (next (ewoc-next beeper-chat--ewoc node)))
          (if (not (beeper-msg-shown-p msg))
              (setq node (and (or (not seen) later) next))
            (beeper-chat--redraw-node node)
            (setq seen t
                  node (and later (beeper-msg-sender-p msg) next))))))))

(defun beeper-chat--redraw-from-merged (node)
  "Redraw the nodes from NODE on that may depend on what precedes, merged.
That is the first visible node, and the first unread message from NODE
on: whether it carries the unread separator depends on every message
before it, since each member was read up to its own point."
  (let ((seen nil)
        (unread (beeper-chat--member-unread-p)))
    (while node
      (let* ((msg (ewoc-data node))
             (here (beeper-chat--unread-p msg)))
        (when (beeper-msg-shown-p msg)
          (when (or (not seen) here)
            (beeper-chat--redraw-node node))
          (setq seen t))
        (setq node (and (or (not seen) (and unread (not here)))
                        (ewoc-next beeper-chat--ewoc node)))))))

(defun beeper-chat--redraw-after (node)
  "Redraw what depends on NODE among the nodes after it."
  (beeper-chat--redraw-from (ewoc-next beeper-chat--ewoc node)))

;;;; Read receipts

(defun beeper-chat--readers-of (msg)
  "Return the readers MSG's own `seen' names, other than the user.
See `beeper-chat--receipts'."
  (let ((seen (beeper-msg-seen msg)))
    (cond ((or (eq seen t) (stringp seen)) (list t))
          ((consp seen)
           (let ((self (beeper-chat--self-ids)))
             (cl-loop for (id . value) in seen
                      for reader = (format "%s" id)
                      when (and value (not (member reader self)))
                      collect reader))))))

(defun beeper-chat--note-receipts (msg)
  "Note the read receipts on MSG, and redraw what they newly mark read.
That is the user's messages up to MSG that no receipt had reached.
See `beeper-chat--receipts'."
  (when-let* ((readers (beeper-chat--readers-of msg)))
    (let* ((member (beeper-chat--member-id msg))
           (entry (or (gethash member beeper-chat--receipts)
                      (puthash member (list nil) beeper-chat--receipts)))
           (newest (car entry)))
      (dolist (reader readers)
        (let ((cell (assoc reader (cdr entry))))
          (cond ((null cell) (push (cons reader msg) (cdr entry)))
                ((beeper-chat--order< (cdr cell) msg) (setcdr cell msg)))))
      (when (or (null newest) (beeper-chat--order< newest msg))
        (setcar entry msg)
        (beeper-chat--redraw-own member newest msg)))))

(defun beeper-chat--redraw-own (member after upto)
  "Redraw the user's messages in MEMBER after message AFTER, up to UPTO.
AFTER nil means from the first loaded.  The walk starts at UPTO's
node, or from the last node when UPTO has none yet."
  (let* ((ewoc beeper-chat--ewoc)
         (node (or (gethash (beeper-msg-id upto) beeper-chat--nodes)
                   (let ((n (ewoc-nth ewoc -1)))
                     (while (and n (beeper-chat--order< upto (ewoc-data n)))
                       (setq n (ewoc-prev ewoc n)))
                     n))))
    (while (and node (or (null after)
                         (beeper-chat--order< after (ewoc-data node))))
      (let ((msg (ewoc-data node)))
        (when (and (beeper-msg-sender-p msg)
                   (equal (beeper-chat--member-id msg) member))
          (beeper-chat--redraw-node node)))
      (setq node (ewoc-prev ewoc node)))))

(defun beeper-chat--read-p (msg)
  "Return non-nil if someone other than the user read MSG.
That is when a receipt is on MSG or a later message of its chat.  See
`beeper-chat--receipts'."
  (let ((newest (car (gethash (beeper-chat--member-id msg)
                              beeper-chat--receipts))))
    (and newest (not (beeper-chat--order< newest msg)))))

(defun beeper-chat--readers (msg)
  "Return who other than the user read MSG, as `beeper-chat--receipts' has it.
Each is a participant ID, or t for a reader no one names."
  (cl-loop for (reader . at) in (cdr (gethash (beeper-chat--member-id msg)
                                              beeper-chat--receipts))
           unless (beeper-chat--order< at msg)
           collect reader))

(defun beeper-chat--enter (msg before)
  "Insert MSG before node BEFORE, or last if BEFORE is nil; return its node."
  (let* ((ewoc beeper-chat--ewoc)
         (prev (if before (ewoc-prev ewoc before) (ewoc-nth ewoc -1)))
         (beeper-chat--print-prev (and prev (ewoc-data prev)))
         (node (if before
                   (ewoc-enter-before ewoc before msg)
                 (ewoc-enter-last ewoc msg))))
    (puthash (beeper-msg-id msg) node beeper-chat--nodes)
    (beeper-chat--index-event msg)
    (beeper-chat--note-receipts msg)
    ;; A message the server has not shown has no sort key to page by.
    (unless (beeper-msg-outgoing msg)
      (beeper-chat--note-range msg))
    node))

(defun beeper-chat--update (node msg)
  "Make NODE show MSG, redrawing it and the node after it if MSG changed.
Return non-nil if it changed."
  (unless (equal (beeper-msg-raw (ewoc-data node)) (beeper-msg-raw msg))
    (let ((old (beeper-chat--event-id (ewoc-data node))))
      (when (and old (not (equal old (beeper-chat--event-id msg))))
        (remhash old beeper-chat--events)))
    (ewoc-set-data node msg)
    (beeper-chat--index-event msg)
    (beeper-chat--note-receipts msg)
    (beeper-chat--redraw-node node)
    (beeper-chat--redraw-after node)
    t))

(defun beeper-chat--delete (id)
  "Remove message ID from the buffer; return it, or nil if it was not there."
  (let ((node (gethash id beeper-chat--nodes))
        (inhibit-read-only t))
    (when node
      (let* ((msg (ewoc-data node))
             (next (ewoc-next beeper-chat--ewoc node))
             (event (beeper-chat--event-id msg)))
        (when event (remhash event beeper-chat--events))
        (remhash id beeper-chat--nodes)
        (ewoc-delete beeper-chat--ewoc node)
        (beeper-chat--redraw-from next)
        msg))))

(defun beeper-chat--insert-one (msg)
  "Insert MSG, which is not in the buffer, at its place.
It is compared with the last node, then the first, and only then
placed by walking from the end nearer in time."
  (let* ((ewoc beeper-chat--ewoc)
         (first (ewoc-nth ewoc 0))
         (last (ewoc-nth ewoc -1)))
    (cond
     ((or (null last) (beeper-chat--order< (ewoc-data last) msg))
      (beeper-chat--enter msg nil))
     ((beeper-chat--order< msg (ewoc-data first))
      (beeper-chat--redraw-after (beeper-chat--enter msg first)))
     (t
      (let* ((time (or (beeper-msg-time msg) 0))
             (node
              (if (< (- time (or (beeper-msg-time (ewoc-data first)) 0))
                     (- (or (beeper-msg-time (ewoc-data last)) 0) time))
                  (let ((n first))
                    (while (and n (not (beeper-chat--order< msg (ewoc-data n))))
                      (setq n (ewoc-next ewoc n)))
                    n)
                (let ((n last))
                  (while (and n (not (beeper-chat--order< (ewoc-data n) msg)))
                    (setq n (ewoc-prev ewoc n)))
                  (if n (ewoc-next ewoc n) first)))))
        (beeper-chat--redraw-after (beeper-chat--enter msg node)))))))

(defun beeper-chat--insert-page (msgs direction)
  "Insert the page MSGS, in any order, as DIRECTION `older' or `newer'.
Messages already present are updated in place.  A page that fits
wholly before the first node or after the last is entered there
without a search; otherwise each message is placed on its own."
  (let ((seen (make-hash-table :test #'equal))
        (fresh nil))
    ;; A later copy of a message replaces an earlier one.
    (dolist (msg msgs)
      (puthash (beeper-msg-id msg) msg seen))
    ;; The page's receipts first, so that its messages are drawn read.
    (maphash (lambda (_ msg) (beeper-chat--note-receipts msg)) seen)
    (maphash (lambda (id msg)
               (if-let* ((node (gethash id beeper-chat--nodes)))
                   (beeper-chat--update node msg)
                 (push msg fresh)))
             seen)
    (setq fresh (sort fresh #'beeper-chat--order<))
    (when fresh
      (let* ((ewoc beeper-chat--ewoc)
             (first (ewoc-nth ewoc 0))
             (last (ewoc-nth ewoc -1)))
        (cond
         ((null first)
          (dolist (msg fresh) (beeper-chat--enter msg nil)))
         ((and (eq direction 'older)
               (beeper-chat--order< (car (last fresh)) (ewoc-data first)))
          (let (node)
            (dolist (msg fresh) (setq node (beeper-chat--enter msg first)))
            (beeper-chat--redraw-after node)))
         ((and (eq direction 'newer)
               (beeper-chat--order< (ewoc-data last) (car fresh)))
          (dolist (msg fresh) (beeper-chat--enter msg nil)))
         (t (mapc #'beeper-chat--insert-one fresh)))))))

(defun beeper-chat--message-start (node)
  "Return the start of NODE's message, after its separators."
  (let* ((start (ewoc-location node))
         (next (ewoc-next beeper-chat--ewoc node))
         (end (if next (ewoc-location next) beeper-chat--input-start))
         (pos start))
    (while (and (< pos end)
                (eq (car-safe (get-text-property pos 'beeper-msg-part))
                    'separator))
      (setq pos (next-single-property-change pos 'beeper-msg-part nil end)))
    (if (< pos end) pos start)))

(defun beeper-chat--goto-node (node)
  "Move point, in the buffer and its windows, to NODE's message."
  (let ((pos (beeper-chat--message-start node)))
    (goto-char pos)
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window pos))))

;;;; Loading

(defun beeper-chat--guard (fn)
  "Return a callback running FN in this buffer while its run is unchanged."
  (let ((buffer (current-buffer))
        (gen beeper-chat--gen))
    (lambda (&rest args)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (= gen beeper-chat--gen)
            (apply fn args)))))))

(defun beeper-chat--report (action status text &rest props)
  "Report ACTION's STATUS and TEXT about the current buffer's chat.
PROPS are passed on to `beeper-report'."
  (apply #'beeper-report action status text
         :chat (beeper-chat-buffer-chat) props))

(defun beeper-chat--failed (err &optional action)
  "Report the failed request ERR and stop loading.
ACTION is what failed, by default `load'; see `beeper-report'.
Automatic paging pauses for a delay that doubles with each failure."
  (setq beeper-chat--loading nil
        beeper-chat--held nil
        beeper-chat--held-gone nil
        beeper-chat--failed-p t)
  (run-at-time beeper-chat--retry-delay nil
               (beeper-chat--guard
                (lambda () (setq beeper-chat--failed-p nil))))
  (setq beeper-chat--retry-delay (min 300 (* 2 beeper-chat--retry-delay)))
  (beeper-chat--update-hf)
  (beeper-chat--report (or action 'load) 'failed
                       (format "Beeper: loading messages failed: %s"
                               (beeper-api-error-string err))
                       :error err))

(defun beeper-chat--succeeded ()
  "Note that a page loaded."
  (setq beeper-chat--failed-p nil
        beeper-chat--retry-delay 5))

(defun beeper-chat--reset ()
  "Empty the buffer and forget its run of history."
  (cl-incf beeper-chat--gen)
  (let ((inhibit-read-only t))
    ;; The input area after the history stays, and point in it.
    (if (marker-position beeper-chat--input-start)
        (beeper-chat--edit-above-input
          (delete-region (point-min) beeper-chat--input-start))
      (erase-buffer))
    (clrhash beeper-chat--nodes)
    (clrhash beeper-chat--events)
    (clrhash beeper-chat--dirty)
    (clrhash beeper-chat--received)
    (clrhash beeper-chat--targets)
    (clrhash beeper-chat--waiting)
    (clrhash beeper-chat--ranges)
    (clrhash beeper-chat--receipts)
    (setq beeper-chat--merged (beeper-chat-merged-p
                               (beeper-chat-buffer-chat))
          beeper-chat--older-cursor nil
          beeper-chat--newer-cursor nil
          beeper-chat--oldest nil
          beeper-chat--newest nil
          beeper-chat--start-p nil
          beeper-chat--backfill-p nil
          beeper-chat--live-p nil
          beeper-chat--loading nil
          beeper-chat--held nil
          beeper-chat--held-gone nil
          beeper-chat--redraw-all nil
          beeper-chat--failed-p nil
          beeper-chat--target-id nil
          beeper-chat--ctx nil
          beeper-chat--ewoc (save-excursion
                              (goto-char (point-min))
                              (ewoc-create #'beeper-chat--print "" "" t)))
    (set-marker beeper-chat--input-start (point-min))
    (set-marker-insertion-type beeper-chat--input-start t)))

(defun beeper-chat--unread-loaded-p ()
  "Return non-nil if the first unread message is loaded, or there is none.
In a merged chat, that of every member with unread messages."
  (if beeper-chat--merged
      (catch 'missing
        (maphash (lambda (member from)
                   (let ((range (gethash member beeper-chat--ranges)))
                     (when (and from (not (and range (<= (car range) from))))
                       (throw 'missing nil))))
                 beeper-chat--member-unread-from)
        t)
    (or (null beeper-chat--unread-from)
        (and beeper-chat--oldest
             (<= beeper-chat--oldest beeper-chat--unread-from)))))

(defun beeper-chat--member-unread-p ()
  "Return non-nil if a member of the merged chat had unread messages.
That is when the buffer was opened, or when the member was first seen."
  (catch 'found
    (maphash (lambda (_ from) (when from (throw 'found t)))
             beeper-chat--member-unread-from)
    nil))

(defun beeper-chat--note-members-read (chat)
  "Note the read position of the members of merged CHAT not seen yet.
Return nil if none was new, `unread' if a new one has unread messages,
else t.  See `beeper-chat--member-unread-from'."
  (let ((new nil))
    (dolist (member (beeper-store-member-chats chat))
      (let ((id (beeper-chat-id member)))
        ;; An entry of nil is a member seen with nothing unread.
        (when (eq (gethash id beeper-chat--member-unread-from 'unseen) 'unseen)
          (let ((from (and (> (beeper-chat-unread-count member) 0)
                           (beeper-chat--last-read-num member))))
            (setq new (if (or from (eq new 'unread)) 'unread t))
            (puthash id from beeper-chat--member-unread-from)))))
    new))

(defun beeper-chat--note-history-end (page end)
  "Note whether PAGE, of older messages, reached the start of history.
END non-nil means PAGE brought nothing new.  The start is reached at
END, or when the server says there is no more; but an empty page that
says there is more only means the network has not sent it yet."
  (setq beeper-chat--backfill-p (and (null (plist-get page :items))
                                    (plist-get page :has-more)
                                    t)
        beeper-chat--start-p (and (not beeper-chat--backfill-p)
                                  (or end (not (plist-get page :has-more)))
                                  t)))

(defun beeper-chat--fetch-older (then &optional automatic)
  "Fetch the page before the oldest loaded message, then call THEN.
THEN nil means report the page as `load-older'; see `beeper-report'.
AUTOMATIC non-nil means the user did not ask for the page: nothing is
then said of older messages the network has not sent yet.
A merged chat pages with the cursor the server gave last."
  (setq beeper-chat--loading 'older)
  (beeper-chat--update-hf)
  (beeper-api-list-messages
   beeper-chat--id
   :cursor (if beeper-chat--merged
               beeper-chat--older-cursor
             (and beeper-chat--oldest (number-to-string beeper-chat--oldest)))
   :direction "before"
   :then (beeper-chat--guard
          (lambda (page)
            (let* ((items (plist-get page :items))
                   (before beeper-chat--oldest)
                   (count (hash-table-count beeper-chat--nodes))
                   (then (or then
                             (lambda ()
                               (unless (and (not automatic)
                                            (beeper-chat--say-pending
                                             'load-older))
                                 (beeper-chat--report
                                  'load-older 'done nil
                                  :count (- (hash-table-count beeper-chat--nodes)
                                            count)))))))
              (setq beeper-chat--loading nil)
              (beeper-chat--succeeded)
              (when beeper-chat--merged
                (setq beeper-chat--older-cursor
                      (or (plist-get page :oldest-cursor)
                          beeper-chat--older-cursor)))
              (beeper-chat--edit-above-input
                (beeper-chat--insert-page items 'older))
              (beeper-chat--note-history-end
               page
               ;; A page that brought nothing new would only come again.
               (or (null items)
                   (if beeper-chat--merged
                       (= count (hash-table-count beeper-chat--nodes))
                     (and before (eql before beeper-chat--oldest)))))
              (beeper-chat--update-hf)
              (funcall then))))
   :else (beeper-chat--guard
          (lambda (err)
            (beeper-chat--failed err (and (null then) 'load-older))))))

(defun beeper-chat--first-unread-node ()
  "Return the node of the first loaded unread message, or nil.
In a merged chat, the first message unread in its own member."
  (when (if beeper-chat--merged
            (beeper-chat--member-unread-p)
          beeper-chat--unread-from)
    (let ((node (ewoc-nth beeper-chat--ewoc 0)))
      (while (and node (not (beeper-chat--unread-p (ewoc-data node))))
        (setq node (ewoc-next beeper-chat--ewoc node)))
      node)))

(defun beeper-chat--goto-end ()
  "Move point, in the buffer and its windows, to the end of the buffer.
Each window shows the end on its last line, with what history fits
above.  A window's start would otherwise stay where the input began
when the buffer was empty, below the history drawn since."
  (goto-char (point-max))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-point window (point-max))
    (with-selected-window window
      (recenter -1))))

(defun beeper-chat--fill (then)
  "Page older until enough is loaded, and the first unread; call THEN."
  (if (and (not beeper-chat--start-p) (not beeper-chat--backfill-p)
           (< (hash-table-count beeper-chat--nodes) beeper-chat--initial-cap)
           (or (< (hash-table-count beeper-chat--nodes)
                  beeper-chat--initial-count)
               (not (beeper-chat--unread-loaded-p))))
      (beeper-chat--fetch-older (lambda () (beeper-chat--fill then)))
    (funcall then)))

(defun beeper-chat--reach-unread ()
  "Page older to the first unread message, then go there.
For a merged chat's member whose unread messages became known only
after the buffer was placed."
  (beeper-chat--fill
   (lambda ()
     (let ((node (beeper-chat--first-unread-node)))
       (when node (beeper-chat--goto-node node))
       (beeper-chat--maybe-schedule-read)
       (when node (run-hooks 'beeper-chat-landed-hook))))))

(defun beeper-chat--load-latest (&optional at-end then)
  "Clear the buffer and load the newest messages.
Older pages follow until enough are loaded, or the first unread one.
Point then goes where `beeper-chat-open-position' says, or with
AT-END always to the end.  With THEN, THEN is called instead, to place
point itself.  A server error is met by asking once more, after
`beeper-chat--load-retry-delay'."
  (beeper-chat--reset)
  (setq beeper-chat--live-p t)
  (cl-labels
      ((fill ()
         (beeper-chat--fill
          (lambda ()
            (if then
                (funcall then)
              (if-let* ((node (and (not at-end)
                                   (eq beeper-chat-open-position 'first-unread)
                                   (beeper-chat--first-unread-node))))
                  (beeper-chat--goto-node node)
                (beeper-chat--goto-end))
              (beeper-chat--maybe-schedule-read)
              (run-hooks 'beeper-chat-landed-hook)))))
       (ask (again)
         (beeper-api-list-messages
          beeper-chat--id
          :then (beeper-chat--guard
                 (lambda (page)
                   (let ((items (plist-get page :items)))
                     (setq beeper-chat--loading nil)
                     (beeper-chat--succeeded)
                     (when beeper-chat--merged
                       (setq beeper-chat--older-cursor (plist-get page :oldest-cursor)
                             beeper-chat--newer-cursor (plist-get page :newest-cursor)))
                     (beeper-chat--edit-above-input
                       (beeper-chat--insert-page items 'newer))
                     (beeper-chat--note-history-end page (null items))
                     (beeper-chat--update-hf)
                     (run-hooks 'beeper-chat--newest-loaded-hook)
                     (fill))))
          :else (beeper-chat--guard
                 (lambda (err)
                   ;; Once, still loading meanwhile; see
                   ;; `beeper-chat--load-retry-delay'.
                   (if (and again (eq (beeper-api-error-kind err) 'http)
                            (>= (or (beeper-api-error-status err) 0) 500))
                       (run-at-time beeper-chat--load-retry-delay nil
                                    (beeper-chat--guard (lambda () (ask nil))))
                     (beeper-chat--failed err)))))))
    (setq beeper-chat--loading 'older)
    (beeper-chat--update-hf)
    (ask t)))

(defun beeper-chat--opens-at-read-p ()
  "Return non-nil if the buffer is loaded around its read position.
That is when something was unread at opening, point is to go to the
first unread message (see `beeper-chat-open-position'), and the chat
is not a merged one.  Otherwise the buffer is loaded from the newest
messages back, at most `beeper-chat--initial-cap' of them while
looking for the first unread one."
  (and beeper-chat--unread-from
       (not beeper-chat--merged)
       (eq beeper-chat-open-position 'first-unread)))

(defun beeper-chat--load-start ()
  "Clear the buffer and load the history where the chat opens.
That is around the read position, see `beeper-chat--load-at-read',
or else the newest messages."
  (if (beeper-chat--opens-at-read-p)
      (beeper-chat--load-at-read)
    (beeper-chat--load-latest)))

(defun beeper-chat--load-at-read ()
  "Clear the buffer and load the history around the read position.
As a jump to a message does, however far back it is: the page up to
the last read message, then pages after it until the first unread
message is loaded, or the newest; reading on pages newer history in.
Point goes to the first unread message, or to the end when none is.
When the server fails the first page, the newest messages are loaded
instead, see `beeper-chat--load-latest'."
  (let ((from beeper-chat--unread-from))
    (beeper-chat--reset)
    (setq beeper-chat--loading 'older)
    (beeper-chat--update-hf)
    (cl-labels
        ((finish ()
           (if-let* ((node (beeper-chat--first-unread-node)))
               (beeper-chat--goto-node node)
             (beeper-chat--goto-end))
           (beeper-chat--maybe-schedule-read)
           (run-hooks 'beeper-chat-landed-hook))
         (forward ()
           (let ((newest beeper-chat--newest))
             (beeper-chat--fetch-after
              (lambda ()
                ;; A page that brought nothing new would only come again.
                (if (or beeper-chat--live-p
                        (eql newest beeper-chat--newest)
                        (beeper-chat--first-unread-node))
                    (finish)
                  (forward)))
              from))))
      (beeper-api-list-messages
       beeper-chat--id
       :cursor (number-to-string (1+ from))
       :direction "before"
       :then (beeper-chat--guard
              (lambda (page)
                (let ((items (plist-get page :items)))
                  (setq beeper-chat--loading nil)
                  (beeper-chat--succeeded)
                  (beeper-chat--edit-above-input
                    (beeper-chat--insert-page items 'older))
                  (beeper-chat--note-history-end page (null items))
                  (beeper-chat--update-hf)
                  (forward))))
       :else (beeper-chat--guard
              (lambda (_err) (beeper-chat--load-latest)))))))

(defun beeper-chat--forward-p ()
  "Return non-nil if the buffer can page forward without reloading.
A merged chat pages forward with the server's cursor, any other chat
from its newest sort key."
  (if beeper-chat--merged
      beeper-chat--newer-cursor
    beeper-chat--newest))

(defun beeper-chat--fetch-after (then &optional from)
  "Fetch the page after the newest loaded message, then call THEN.
THEN nil means report the page as `load-newer'; see `beeper-report'.
FROM is the sort number to page after when nothing is loaded.
A page saying there is no more puts the buffer at the live end."
  (setq beeper-chat--loading 'newer
        beeper-chat--held nil
        beeper-chat--held-gone nil)
  (let* ((action (and (null then) 'load-newer))
         (else (beeper-chat--guard
                (lambda (err) (beeper-chat--failed err action)))))
    (beeper-api-list-messages
     beeper-chat--id
     :cursor (if beeper-chat--merged
                 beeper-chat--newer-cursor
               (number-to-string (or beeper-chat--newest from)))
     :direction "after"
     :then (beeper-chat--after-page then action)
     :else else)))

(defun beeper-chat--reconcile-page (items held gone keep-p)
  "Reconcile the forward page ITEMS with what came while it loaded.
HELD and GONE are as `beeper-chat--held' and `beeper-chat--held-gone'.
KEEP-P says whether a held message the page does not bring belongs in
the buffer.  Return (PAGE . CHANGES), CHANGES being the (OLD . NEW) to
put in after PAGE and tell `beeper-chat-message-functions'.  A held
message is new here even when the page brings it."
  (let ((page (cl-remove-if (lambda (msg) (member (beeper-msg-id msg) gone))
                            items))
        (told (make-hash-table :test #'equal))
        (changes nil))
    (pcase-dolist (`(,msg . ,_) (reverse held))
      (let* ((id (beeper-msg-id msg))
             (prev (gethash id told)))
        (when (if prev
                  (not (equal (beeper-msg-raw prev) (beeper-msg-raw msg)))
                (or (cl-find id page :key #'beeper-msg-id :test #'equal)
                    (funcall keep-p msg)))
          (puthash id msg told)
          (push (cons prev msg) changes))))
    (cons page (nreverse changes))))

(defun beeper-chat--after-page (then &optional action)
  "Return the callback inserting a page after the run, then calling THEN.
ACTION non-nil is reported done, with `:count' the messages the page
added; the live messages held while it loaded are not counted.  See
`beeper-chat--reconcile-page' for those and the messages deleted."
  (beeper-chat--guard
   (lambda (page)
     ;; An event not taken in yet may be of a message the page brings;
     ;; held first, it is still told as new.
     (when (beeper-chat--pending-p)
       (beeper-chat--flush))
     (let ((held beeper-chat--held)
           (gone beeper-chat--held-gone)
           (received (make-hash-table :test #'equal))
           (before (hash-table-count beeper-chat--nodes))
           (added nil))
       (setq beeper-chat--loading nil
             beeper-chat--held nil
             beeper-chat--held-gone nil)
       (beeper-chat--succeeded)
       (when beeper-chat--merged
         (setq beeper-chat--newer-cursor
               (or (plist-get page :newest-cursor) beeper-chat--newer-cursor)))
       (unless (plist-get page :has-more)
         (setq beeper-chat--live-p t))
       (pcase-dolist (`(,msg . ,time) (reverse held))
         (puthash (beeper-msg-id msg) time received))
       (pcase-let ((`(,msgs . ,changes)
                    (beeper-chat--reconcile-page
                     (plist-get page :items) held gone
                     (lambda (msg)
                       (or (gethash (beeper-msg-id msg) beeper-chat--nodes)
                           (beeper-chat--accepts-p msg))))))
         (beeper-chat--edit-above-input
           (beeper-chat--insert-page msgs 'newer)
           (setq added (- (hash-table-count beeper-chat--nodes) before))
           (beeper-chat--insert-page (mapcar #'cdr changes) 'newer))
         (beeper-chat--update-hf)
         (when beeper-chat--live-p
           (run-hooks 'beeper-chat--newest-loaded-hook))
         (when then (funcall then))
         (when action (beeper-chat--report action 'done nil :count added))
         (beeper-chat--run-message-functions changes received))))))

(defun beeper-chat--load-around (message-id)
  "Clear the buffer and load the messages around MESSAGE-ID.
Point goes to it.  MESSAGE-ID may also be a Matrix event ID.  A merged
chat cannot be loaded around a message; see `beeper-chat--seek'."
  (if beeper-chat--merged
      (beeper-chat--seek message-id)
    (beeper-chat--load-around-1 message-id)))

(defun beeper-chat--load-around-1 (message-id)
  "Clear the buffer and load the messages around MESSAGE-ID, not merged."
  (let ((origin beeper-chat--jump-origin))
    (beeper-chat--reset)
    (setq beeper-chat--jump-origin origin
          beeper-chat--target-id message-id))
  (setq beeper-chat--loading 'older)
  (beeper-chat--update-hf)
  (beeper-api-get-message
   beeper-chat--id message-id
   :then
   (beeper-chat--guard
    (lambda (target)
      (beeper-api-list-messages
       beeper-chat--id
       :cursor (number-to-string (1+ (beeper-msg-sort-num target)))
       :direction "before"
       :then
       (beeper-chat--guard
        (lambda (page)
          (let ((items (plist-get page :items)))
            (setq beeper-chat--loading nil)
            (beeper-chat--succeeded)
            (beeper-chat--edit-above-input
              (beeper-chat--insert-page (cons target items) 'older))
            (beeper-chat--note-history-end page (null items))
            (beeper-chat--update-hf)
            (beeper-chat--fetch-after
             (lambda ()
               (when-let* ((node (gethash (beeper-msg-id target)
                                          beeper-chat--nodes)))
                 (beeper-chat--goto-node node))
               (beeper-chat--maybe-schedule-read)
               (run-hooks 'beeper-chat-landed-hook))))))
       :else (beeper-chat--guard #'beeper-chat--failed))))
   :else
   (beeper-chat--guard
    (lambda (err)
      (beeper-chat--report 'jump 'failed
                           (format "Beeper: cannot load that message: %s"
                                   (beeper-api-error-string err))
                           :error err)
      (beeper-chat--load-latest)))))

(defun beeper-chat--seek (message-id)
  "Go to MESSAGE-ID in a merged chat, paging older until it is loaded.
A merged chat's history cannot be loaded around a message, so the run
from the newest messages is extended back, at most
`beeper-chat-jump-max-pages' pages; then the jump gives up and says
so.  An empty buffer, or one still loading, is loaded from the newest
first.  MESSAGE-ID may also be a Matrix event ID."
  (when (or beeper-chat--loading (null (ewoc-nth beeper-chat--ewoc 0)))
    ;; Start again from the newest; a page on its way is dropped.
    (let ((origin beeper-chat--jump-origin))
      (beeper-chat--reset)
      (setq beeper-chat--jump-origin origin)))
  (let ((empty (null (ewoc-nth beeper-chat--ewoc 0)))
        (pages 0))
    (setq beeper-chat--loading 'older)
    (beeper-chat--update-hf)
    (beeper-api-get-message
     beeper-chat--id message-id
     :then
     (beeper-chat--guard
      (lambda (target)
        (setq beeper-chat--loading nil)
        (cl-labels
            ((step ()
               (let ((node (or (beeper-chat--node message-id)
                               (beeper-chat--node (beeper-msg-id target)))))
                 (cond
                  (node
                   (beeper-chat--goto-node node)
                   (beeper-chat--maybe-schedule-read)
                   (run-hooks 'beeper-chat-landed-hook))
                  ;; Within the run but not listed, as the target of a
                  ;; jump into any other chat may be: shown all the same.
                  ((beeper-chat--accepts-p target)
                   (beeper-chat--edit-above-input
                     (beeper-chat--insert-one target))
                   (beeper-chat--goto-node
                    (gethash (beeper-msg-id target) beeper-chat--nodes))
                   (beeper-chat--maybe-schedule-read)
                   (run-hooks 'beeper-chat-landed-hook))
                  ((and beeper-chat-jump-max-pages
                        (>= pages beeper-chat-jump-max-pages))
                   (beeper-chat--update-hf)
                   (beeper-chat--report
                    'jump 'failed
                    (format "Beeper: that message is more than %d pages \
back; not reached" pages)))
                  (t
                   (cl-incf pages)
                   (beeper-chat--fetch-older #'step))))))
          (if empty
              (beeper-chat--load-latest nil #'step)
            (beeper-chat--update-hf)
            (step)))))
     :else
     (beeper-chat--guard
      (lambda (err)
        (setq beeper-chat--loading nil)
        (beeper-chat--report 'jump 'failed
                             (format "Beeper: cannot load that message: %s"
                                     (beeper-api-error-string err))
                             :error err)
        (if empty
            (beeper-chat--load-latest)
          (beeper-chat--update-hf)))))))

(defun beeper-chat--merge-newest ()
  "Fetch the newest page and merge it into a buffer at the live end.
When the page does not reach what is loaded, the buffer is reloaded."
  (when beeper-chat--live-p
    (beeper-api-list-messages
     beeper-chat--id
     :then (beeper-chat--guard
            (lambda (page)
              (let ((items (plist-get page :items)))
                (if (and items (plist-get page :has-more)
                         (beeper-chat--page-gap-p page))
                    (beeper-chat--load-latest)
                  (when beeper-chat--merged
                    (setq beeper-chat--newer-cursor
                          (or (plist-get page :newest-cursor)
                              beeper-chat--newer-cursor)))
                  (beeper-chat--edit-above-input
                    (beeper-chat--insert-page items 'newer))
                  (beeper-chat--maybe-schedule-read)))))
     :else (beeper-chat--guard
            (lambda (err)
              (beeper-chat--report 'load 'failed
                                   (format "Beeper: loading new messages failed: %s"
                                           (beeper-api-error-string err))
                                   :error err))))))

(defun beeper-chat--page-gap-p (page)
  "Return non-nil if there is a gap between what is loaded and PAGE.
PAGE is the newest page.
A merged chat's page holds every message of its members from the time
of its oldest one on, so it reaches what is loaded when it holds a
loaded message, or when that time is earlier than the newest loaded
message's.  Equal times count as a gap: messages of different members
sent at the same moment have no order between them.  Its cursor is
opaque."
  (if beeper-chat--merged
      (let ((last (ewoc-nth beeper-chat--ewoc -1))
            (items (plist-get page :items)))
        (and last
             (not (cl-some (lambda (msg)
                             (gethash (beeper-msg-id msg) beeper-chat--nodes))
                           items))
             (>= (apply #'min (mapcar (lambda (msg) (or (beeper-msg-time msg) 0))
                                      items))
                 (or (beeper-msg-time (ewoc-data last)) 0))))
    (let* ((cursor (plist-get page :oldest-cursor))
           (oldest (and cursor (beeper-api--sort-num cursor))))
      (and beeper-chat--newest oldest (> oldest beeper-chat--newest)))))

;;;; Store events

(defun beeper-chat--accepts-p (msg)
  "Return non-nil if MSG, not in the buffer, belongs to its run.
In a merged chat, MSG is compared with what is loaded of its member;
when nothing is, with the time of the oldest message loaded.  A
message the server has not shown yet belongs to a run at the live
end.  Older messages are taken at the start of history, and while
the network may still send them, as they are what it sends."
  (let ((n (beeper-msg-sort-num msg)))
    (cond
     ((beeper-msg-outgoing msg) beeper-chat--live-p)
     (beeper-chat--merged
      (let ((range (beeper-chat--member-range msg))
            (first (ewoc-nth beeper-chat--ewoc 0)))
        (and (or beeper-chat--start-p beeper-chat--backfill-p
                 (if range
                     (>= n (car range))
                   (or (null first)
                       (>= (or (beeper-msg-time msg) 0)
                           (or (beeper-msg-time (ewoc-data first)) 0)))))
             (or beeper-chat--live-p
                 (and range (<= n (cdr range)))))))
     (t
      (and (or beeper-chat--start-p beeper-chat--backfill-p
               (null beeper-chat--oldest) (>= n beeper-chat--oldest))
           (or beeper-chat--live-p
               (and beeper-chat--newest (<= n beeper-chat--newest))))))))

(defun beeper-chat--apply-upsert (msg &optional time)
  "Apply the live upsert of MSG, whose event came at TIME.
Return (OLD . MSG) if the buffer changed, OLD nil when MSG is new."
  (let ((node (gethash (beeper-msg-id msg) beeper-chat--nodes)))
    (cond (node
           (let ((old (ewoc-data node)))
             (and (beeper-chat--update node msg) (cons old msg))))
          ((beeper-chat--accepts-p msg)
           (beeper-chat--insert-one msg)
           (cons nil msg))
          ((eq beeper-chat--loading 'newer)
           (push (cons msg time) beeper-chat--held)
           nil))))

(defun beeper-chat--apply-delete (id)
  "Apply the live deletion of message ID; return the message removed, or nil."
  (or (beeper-chat--delete id)
      (progn
        (when (eq beeper-chat--loading 'newer)
          (push id beeper-chat--held-gone)
          (setq beeper-chat--held
                (cl-remove id beeper-chat--held
                           :key (lambda (held) (beeper-msg-id (car held)))
                           :test #'equal)))
        nil)))

(defun beeper-chat--run-message-functions (pairs &optional received)
  "Run `beeper-chat-message-functions' on each of PAIRS, (OLD . NEW).
RECEIVED maps a message ID to when its event came."
  (pcase-dolist (`(,old . ,new) pairs)
    (let ((beeper-chat-change-time
           (and received (gethash (beeper-msg-id (or new old)) received))))
      (run-hook-wrapped 'beeper-chat-message-functions
                        (lambda (fn)
                          (with-demoted-errors "Beeper message function error: %S"
                            (funcall fn old new))
                          nil)))))

(defun beeper-chat--outgoing ()
  "Return the messages sent in this chat that the server has not shown.
In a merged chat, those of its members."
  (let ((chat (beeper-chat-buffer-chat)))
    (if beeper-chat--merged
        (cl-mapcan (lambda (member)
                     (copy-sequence (beeper-store-outgoing
                                     (beeper-chat-id member))))
                   (and chat (beeper-store-member-chats chat)))
      (beeper-store-outgoing beeper-chat--id))))

(defun beeper-chat--show-outgoing ()
  "Insert the messages sent here that the server has not shown.
A reload of the newest messages does not bring them, as the server has
no record of them."
  (beeper-chat--edit-above-input
    (dolist (msg (beeper-chat--outgoing))
      (unless (gethash (beeper-msg-id msg) beeper-chat--nodes)
        (beeper-chat--insert-one msg)))))

(defun beeper-chat--refetch (id)
  "Fetch the message with message or event ID ID again; queue it as an upsert."
  (beeper-api-get-message
   beeper-chat--id id
   :then (beeper-chat--guard
          (lambda (msg)
            (puthash (beeper-msg-id msg) (cons 'upsert msg)
                     beeper-chat--dirty)
            (beeper-chat--schedule)))
   :else #'ignore))

(defun beeper-chat--flush ()
  "Apply the pending events of the current chat buffer."
  (setq beeper-chat--timer nil)
  (let ((events nil)
        (changes nil)
        (received beeper-chat--received))
    (maphash (lambda (id event) (push (cons id event) events))
             beeper-chat--dirty)
    (clrhash beeper-chat--dirty)
    (setq beeper-chat--received (make-hash-table :test #'equal))
    (beeper-chat--edit-above-input
      ;; A hidden buffer redraws everything when next displayed.
      (when (and beeper-chat--redraw-all (get-buffer-window nil t))
        (setq beeper-chat--redraw-all nil)
        (let ((node (ewoc-nth beeper-chat--ewoc 0)))
          (while node
            (beeper-chat--redraw-node node)
            (setq node (ewoc-next beeper-chat--ewoc node)))))
      (pcase-dolist (`(,id . ,event) (nreverse events))
        (when-let* ((change
                     (pcase event
                       (`(upsert . ,msg)
                        (beeper-chat--apply-upsert msg (gethash id received)))
                       ('delete (let ((old (beeper-chat--apply-delete id)))
                                  (and old (list old))))
                       ('drop (beeper-chat--delete id) nil)
                       ('refetch (beeper-chat--refetch id) nil))))
          (push change changes))))
    (when (beeper-chat--viewing-windows)
      (pcase-dolist (`(,old . ,new) changes)
        (when (and (null old) new (beeper-chat--readable-p new))
          (push (beeper-msg-id new) beeper-chat--read-arrived))))
    (beeper-chat--maybe-schedule-read)
    (beeper-chat--run-message-functions (nreverse changes) received)))

(defun beeper-chat--pending-p ()
  "Return non-nil if the buffer has events to apply.
A redraw of every message, left for display time in a hidden buffer,
does not count."
  (> (hash-table-count beeper-chat--dirty) 0))

(defun beeper-chat--on-timer (buffer)
  "Flush BUFFER, displayed or not.
Code following `beeper-chat-message-functions' hears of changes to a
chat not on screen at once.  Drawing them then costs no more than it
would when the buffer is next displayed; a redraw of every message
waits for that."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (beeper-chat--flush))))

(defun beeper-chat--schedule ()
  "Arrange for the current chat buffer to be flushed in a moment.
This is an ordinary timer, so that it runs whether or not Emacs has
been idle since; see the Commentary."
  (unless beeper-chat--timer
    (setq beeper-chat--timer
          (run-at-time beeper-chat--flush-delay nil
                       #'beeper-chat--on-timer (current-buffer)))))

(defmacro beeper-chat--in-buffer (chat-id &rest body)
  "Run BODY in the chat buffer of CHAT-ID, if there is one."
  (declare (indent 1) (debug t))
  (let ((buffer (make-symbol "buffer")))
    `(let ((,buffer (beeper-store-chat-buffer ,chat-id)))
       (when (and ,buffer
                  (eq (buffer-local-value 'major-mode ,buffer)
                      'beeper-chat-mode))
         (with-current-buffer ,buffer ,@body)))))

(defun beeper-chat--on-message-event (chat-id kind data)
  "Queue the message event KIND with DATA for CHAT-ID's buffer."
  (beeper-chat--in-buffer chat-id
    (let ((now (float-time)))
      (cl-flet ((queue (id event)
                  (puthash id event beeper-chat--dirty)
                  (puthash id now beeper-chat--received)))
        (pcase kind
          ('upsert
           (dolist (msg data)
             (queue (beeper-msg-id msg) (cons 'upsert msg))))
          ('delete
           ;; A removed reaction arrives as a deletion of its message's
           ;; Matrix event ID; the message itself is still there.
           (dolist (id data)
             (if (not (string-prefix-p "$" id))
                 (queue id 'delete)
               (let ((msg-id (beeper-chat--event-message-id id)))
                 (cond (msg-id (queue msg-id 'refetch))
                       ((beeper-chat--may-hold-event-p)
                        (queue id 'refetch)))))))
          ('drop
           (dolist (id data)
             (queue id 'drop))))))
    (beeper-chat--schedule)))

(defun beeper-chat--event-message-id (event-id)
  "Return the ID of the loaded or held message with EVENT-ID, or nil."
  (or (gethash event-id beeper-chat--events)
      (let ((held (cl-find event-id beeper-chat--held
                           :key (lambda (held) (beeper-chat--event-id (car held)))
                           :test #'equal)))
        (and held (beeper-msg-id (car held))))))

(defun beeper-chat--may-hold-event-p ()
  "Return non-nil if an unknown event ID may still be one of this buffer's.
That is so without the patch, while a forward page is on its way, and
while some loaded message came without its event ID."
  (or (not (beeper-store-patched-p))
      (eq beeper-chat--loading 'newer)
      (< (hash-table-count beeper-chat--events)
         (hash-table-count beeper-chat--nodes))))

(defun beeper-chat--on-resync (chat-id)
  "Refetch the newest messages of CHAT-ID's buffer after a resync."
  (beeper-chat--in-buffer chat-id
    (beeper-chat--merge-newest)))

(defun beeper-chat--on-typing (chat-id ids)
  "Show that IDS are typing in CHAT-ID's buffer."
  (beeper-chat--in-buffer chat-id
    (unless (equal ids beeper-chat--typing)
      (setq beeper-chat--typing ids)
      (beeper-chat--update-hf))))

(defun beeper-chat--participant-names (chat)
  "Return an alist of CHAT's participant IDs to names."
  (and chat (mapcar (lambda (u) (cons (beeper-user-id u) (beeper-user-name u)))
                    (beeper-chat-participants chat))))

(defun beeper-chat--member-shown (chat)
  "Return what the source notes of a merged chat show of member CHAT."
  (and chat
       (list (beeper-chat-account-id chat)
             (beeper-chat-network chat)
             (mapcar #'beeper-user-raw (beeper-chat-participants chat)))))

(defun beeper-chat--on-member-updated (old new)
  "Redraw the merged chat buffer that NEW, a member chat, belongs to.
Its source notes name NEW by its network and account, and by the other
person in it, which may only now be known, as OLD did not say.  A
member first seen gives its read position, which decides which of its
messages are shown unread.  When it has unread messages and the
buffer, loaded already, still has point at its end, where it opened
for want of anything unread, it pages back to them as on opening,
when `beeper-chat-open-position' is `first-unread'."
  (when-let* ((merged (beeper-store-merged-chat-of (beeper-chat-id new))))
    (beeper-chat--in-buffer (beeper-chat-id merged)
      (when beeper-chat--merged
        (let ((noted (beeper-chat--note-members-read merged)))
          (when (and (or noted
                         (not (equal (beeper-chat--member-shown old)
                                     (beeper-chat--member-shown new))))
                     (> (hash-table-count beeper-chat--nodes) 0))
            (setq beeper-chat--redraw-all t)
            (beeper-chat--schedule))
          (when (and (eq noted 'unread) beeper-chat--live-p
                     (eq beeper-chat-open-position 'first-unread)
                     (not beeper-chat--loading)
                     (> (hash-table-count beeper-chat--nodes) 0)
                     (>= (point) beeper-chat--input-start))
            (beeper-chat--reach-unread)))))))

(defun beeper-chat--on-member-removed (old)
  "Take the messages of OLD, a member chat gone, out of its merged buffer.
The merged timeline no longer has them.  An emptied store, on
disconnecting, has no merged chat left, so this takes nothing out."
  (let* ((id (beeper-chat-id old))
         (merged (or (beeper-store-merged-id-of id)
                     (beeper-chat-merged-into old))))
    (when (and merged (beeper-store-chat merged))
      (beeper-chat--in-buffer merged
        (when beeper-chat--merged
          (maphash (lambda (msg-id node)
                     (when (equal (beeper-msg-chat-id (ewoc-data node)) id)
                       (puthash msg-id 'drop beeper-chat--dirty)))
                   beeper-chat--nodes)
          (remhash id beeper-chat--ranges)
          (beeper-chat--schedule))))))

(defun beeper-chat--on-merged-removed (old)
  "Kill the buffer of OLD, a merged chat, if it stays out of the store.
It leaves the store when it is unmerged, here or on another device;
its members are then listed on their own.  Text not yet sent goes to
the kill ring, as no chat is left to keep it as a draft.  The check
waits a moment, so a store emptied on disconnecting, which is no
longer ready by then, kills nothing."
  (let ((id (beeper-chat-id old)))
    (beeper-chat--in-buffer id
      (when beeper-chat--merged
        (let ((buffer (current-buffer)))
          (run-at-time
           0 nil
           (lambda ()
             (when (and (buffer-live-p buffer)
                        (beeper-store-ready-p)
                        (null (beeper-store-chat id))
                        (eq (beeper-store-chat-buffer id) buffer))
               (beeper-report 'close-unmerged 'done
                              (format "Beeper: %s was unmerged; its chats \
are listed on their own%s"
                                      (beeper-chat-title old)
                                      (or (beeper-input-kill-keeping-text buffer)
                                          ""))
                              :chat old)))))))))

(defun beeper-chat--replace-member-buffer (id buffer)
  "Show the merged chat of member ID in place of BUFFER, ID's buffer.
BUFFER is killed, its unsent text kept on the kill ring, and the merged
chat's buffer takes its windows.  A merged chat's buffer already open
is taken as it is: nobody asked to show it again, so
`beeper-chat-reopened-hook' does not run."
  (let ((merged (beeper-store-merged-id-of id)))
    (when (and merged (buffer-live-p buffer)
               (eq (beeper-store-chat-buffer id) buffer))
      (let* ((windows (get-buffer-window-list buffer nil t))
             (title (with-current-buffer buffer
                      (if-let* ((chat (beeper-chat-buffer-chat)))
                          (beeper-chat-title chat)
                        id)))
             (target (or (beeper-store-chat-buffer merged)
                         (save-window-excursion (beeper-chat-open merged)))))
        (dolist (window windows)
          (when (window-live-p window)
            (set-window-buffer window target)))
        (beeper-report 'show-merged 'done
                       (format "Beeper: %s is in a merged chat, shown instead%s"
                               title
                               (or (beeper-input-kill-keeping-text buffer) ""))
                       :chat (beeper-store-chat merged)
                       :member (beeper-store-chat id))))))

(defun beeper-chat--on-member-known (chat)
  "Show merged chats in place of the buffers of members of them.
A member never shows alone (see `beeper-chat-open'), but its buffer
may have opened before the store knew it for one: while it was not
stored, or before it was merged.  CHAT changed: when it is a member,
its buffer is replaced, and when it is a merged chat, its members'
buffers; see `beeper-chat--replace-member-buffer'.  That waits a
moment, as this runs within a change to the store."
  (dolist (id (cons (beeper-chat-id chat) (beeper-chat-merged-ids chat)))
    (let ((buffer (beeper-store-chat-buffer id)))
      (when (and buffer (beeper-store-merged-id-of id))
        (run-at-time 0 nil #'beeper-chat--replace-member-buffer id buffer)))))

(defun beeper-chat--on-chat-updated (old new)
  "Follow the change of a chat from OLD to NEW in its buffer."
  (when (and old (null new))
    (beeper-chat--on-member-removed old)
    (beeper-chat--on-merged-removed old))
  (when new
    (beeper-chat--on-member-known new)
    (beeper-chat--on-member-updated old new)
    (beeper-chat--in-buffer (beeper-chat-id new)
      (setq beeper-chat--self-ids nil
            beeper-chat--ctx nil)
      (unless (equal (beeper-chat--participant-names old)
                     (beeper-chat--participant-names new))
        (setq beeper-chat--names nil)
        (when (> (hash-table-count beeper-chat--nodes) 0)
          (setq beeper-chat--redraw-all t)
          (beeper-chat--schedule)))
      ;; Asking for an avatar again shows a new picture or name
      ;; wherever that avatar already is, with no redrawing.
      (when (and beeper-chat-show-avatars (beeper-image-available-p))
        (dolist (user (beeper-chat-participants new))
          (beeper-image-user-avatar user 2)))
      (unless (equal (and old (beeper-chat-title old)) (beeper-chat-title new))
        (rename-buffer (beeper-chat--buffer-name new) t))
      (when (beeper-chat-merged-p new)
        (beeper-chat--note-members-read new))
      ;; A chat merged or unmerged since the run began, or not yet
      ;; stored then, pages another way, and a merged chat whose
      ;; members changed has another timeline: start the run again.
      (when (or (not (eq (beeper-chat-merged-p new) beeper-chat--merged))
                (and beeper-chat--merged (beeper-chat-merged-p old)
                     (beeper-store-members-changed-p old new)))
        (beeper-chat--load-latest))
      (when (or (null old) (beeper-store-members-changed-p old new))
        (beeper-store-fetch-members new t))
      (force-mode-line-update)
      (beeper-chat--maybe-schedule-read))))

(defun beeper-chat--on-accounts ()
  "Forget the cached own IDs of every chat buffer, and redraw header lines.
The header line shows the state of the chat's account."
  (dolist (id (beeper-store-open-chat-ids))
    (beeper-chat--in-buffer id
      (setq beeper-chat--self-ids nil
            beeper-chat--ctx nil)
      (force-mode-line-update))))

(defun beeper-chat--on-state (_state)
  "Redraw the header lines, which show the connection's state."
  (dolist (id (beeper-store-open-chat-ids))
    (beeper-chat--in-buffer id
      (force-mode-line-update))))

(defconst beeper-chat--hooks
  '((beeper-store-message-functions . beeper-chat--on-message-event)
    (beeper-connection-state-functions . beeper-chat--on-state)
    (beeper-store-resync-functions . beeper-chat--on-resync)
    (beeper-typing-functions . beeper-chat--on-typing)
    (beeper-chat-updated-functions . beeper-chat--on-chat-updated)
    (beeper-store-accounts-hook . beeper-chat--on-accounts))
  "Store hooks every chat buffer relies on.
They are added with the first chat buffer and removed with the last,
by `beeper-chat--teardown'.")

;;;; Marking read

(defun beeper-chat--visible-p (pos window)
  "Return non-nil if POS is visible in WINDOW."
  (pos-visible-in-window-p pos window))

(defun beeper-chat-shows-message-p (message-id window)
  "Return non-nil if message MESSAGE-ID is visible in WINDOW's chat buffer.
A message the buffer has not added yet, as a new one just received,
counts as visible when the buffer is at the live end and the end of
its history is visible in WINDOW, since that is where it goes."
  (with-current-buffer (window-buffer window)
    (when (and (derived-mode-p 'beeper-chat-mode) beeper-chat--ewoc)
      (let ((node (gethash message-id beeper-chat--nodes)))
        (cond (node (beeper-chat--visible-p
                     (beeper-chat--message-start node) window))
              (beeper-chat--live-p
               (beeper-chat--visible-p (beeper-chat--history-end) window)))))))

(defun beeper-chat--focused-p (frame)
  "Return non-nil if FRAME has focus, or its focus cannot be known."
  (memq (frame-focus-state frame) '(t unknown)))

(defun beeper-chat--room-event-p (msg)
  "Return non-nil if MSG is a change to the room, as someone joining.
The network has no message for it, so it must not carry a read
receipt: given one, the Discord bridge marks the whole chat read on
Discord, which then marks it read here.  A stock server gives such
a change no type, as it gives none to a poll; an untyped message
counts as one, as a poll left unread is the lesser harm."
  (or (null (beeper-msg-type msg)) (beeper-msg-room-change-p msg)))

(defun beeper-chat--readable-p (msg)
  "Return non-nil if MSG is a shown message from someone else.
A change to the room is none, see `beeper-chat--room-event-p'."
  (not (or (beeper-msg-sender-p msg) (beeper-msg-hidden-p msg)
           (beeper-chat--room-event-p msg))))

(defun beeper-chat--newest-node (pred)
  "Return the node of the newest loaded message satisfying PRED, or nil."
  (let ((node (ewoc-nth beeper-chat--ewoc -1)))
    (while (and node (not (funcall pred (ewoc-data node))))
      (setq node (ewoc-prev beeper-chat--ewoc node)))
    node))

(defun beeper-chat--read-candidate ()
  "Return the node of the newest loaded message from someone else, or nil."
  (beeper-chat--newest-node #'beeper-chat--readable-p))

(defun beeper-chat--in-view-p (node window)
  "Return non-nil if some of NODE's message is visible in WINDOW.
That is its start, or, when its start is above the window, as with a
message taller than the window, the window's start."
  (let ((start (beeper-chat--message-start node))
        (top (window-start window)))
    (or (beeper-chat--visible-p start window)
        (and (< start top) (< top (beeper-chat--node-end node))))))

(defun beeper-chat--viewing-windows ()
  "Return the windows of focused frames that show the buffer."
  (seq-filter (lambda (window)
                (beeper-chat--focused-p (window-frame window)))
              (get-buffer-window-list nil nil t)))

(defun beeper-chat--readable-before (node)
  "Return NODE, or the nearest node before it, of a message read by moving.
That is one from someone else, see `beeper-chat--readable-p'; nil
when there is none."
  (while (and node (not (beeper-chat--readable-p (ewoc-data node))))
    (setq node (ewoc-prev beeper-chat--ewoc node)))
  node)

(defun beeper-chat--point-candidate ()
  "Return the node of the message read through by point, or nil.
Only when the buffer is in the selected window of a focused frame.
That is the newest message from someone else when point is below the
history, in the input area; else the message point is on, after its
separators, or the nearest one before it from someone else."
  (let ((window (selected-window)))
    (when (and (eq (window-buffer window) (current-buffer))
               (beeper-chat--focused-p (window-frame window)))
      (let ((pos (window-point window)))
        (if (>= pos (beeper-chat--history-end))
            (beeper-chat--read-candidate)
          (when-let* ((node (beeper-chat--node-at pos)))
            (beeper-chat--readable-before
             (if (< pos (beeper-chat--message-start node))
                 (ewoc-prev beeper-chat--ewoc node)
               node))))))))

(defun beeper-chat--arrived-candidate ()
  "Return the node of the newest message that arrived in view, or nil.
That is of those in `beeper-chat--read-arrived', one visible in a
window of a focused frame."
  (let ((windows (beeper-chat--viewing-windows))
        (found nil))
    (dolist (id beeper-chat--read-arrived)
      (when-let* ((node (gethash id beeper-chat--nodes)))
        (when (and (or (null found)
                       (> (ewoc-location node) (ewoc-location found)))
                   (seq-some (lambda (window)
                               (beeper-chat--in-view-p node window))
                             windows))
          (setq found node))))
    found))

(defun beeper-chat--reached-candidate ()
  "Return the node of the newest message read so far, or nil.
That is the one read through by point, see
`beeper-chat--point-candidate', or one that arrived in view, see
`beeper-chat--arrived-candidate', whichever is newer."
  (let ((at-point (beeper-chat--point-candidate))
        (arrived (beeper-chat--arrived-candidate)))
    (if (and at-point arrived)
        (if (> (ewoc-location arrived) (ewoc-location at-point))
            arrived
          at-point)
      (or at-point arrived))))

(defun beeper-chat--read-due (&optional reached)
  "Return the message to mark read through now, or nil.
Only when `beeper-chat-auto-mark-read' is on, the buffer is in a window
of a focused frame, the chat has unread messages and the newest loaded
message from someone else is newer than what was read (in a merged
chat, newer than what some member with unread messages read, by time).
With REACHED, the message is instead the newest one read so far, see
`beeper-chat--reached-candidate'.  A message request is never marked
read on its own: the receipt would tell the sender it was seen before
the user decided."
  (when beeper-chat-auto-mark-read
    (let ((chat (beeper-chat-buffer-chat)))
      (when (and chat
                 (not (beeper-chat-request-p chat))
                 (beeper-chat--viewing-windows)
                 (> (beeper-chat-unread-count chat) 0))
        (let* ((node (if reached
                         (beeper-chat--reached-candidate)
                       (beeper-chat--read-candidate)))
               (msg (and node (ewoc-data node)))
               (num (and msg (beeper-msg-sort-num msg)))
               (read (beeper-chat--last-read-num chat)))
          (and msg
               (if beeper-chat--merged
                   (beeper-chat--read-targets msg)
                 (and (or (null beeper-chat--read-marked)
                          (> num beeper-chat--read-marked))
                      (> num read)))
               msg))))))

(defun beeper-chat--maybe-schedule-read ()
  "Start the mark-read delay if some loaded message is unread.
Where point rests and what is in view are known only when the delay
is over, so the timer looks when it fires."
  (when (and beeper-chat-auto-mark-read
             (not beeper-chat--read-timer)
             (beeper-chat--read-due))
    (setq beeper-chat--read-timer
          (run-at-time beeper-chat--read-delay nil
                       #'beeper-chat--on-read-timer (current-buffer)))))

(defun beeper-chat--on-read-timer (buffer)
  "Mark BUFFER's chat read through the newest message read, if unread.
See `beeper-chat--reached-candidate'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq beeper-chat--read-timer nil)
      (let ((msg (beeper-chat--read-due t)))
        (setq beeper-chat--read-arrived nil)
        (when msg
          (beeper-chat--mark-read-through msg nil t))))))

(defun beeper-chat--read-targets (msg &optional all)
  "Return where to mark a merged chat's members read through MSG.
Each is (MEMBER-ID . TARGET), TARGET being the member's newest loaded
message from someone else no newer than MSG: a member's sort keys
cannot be compared with another's, so times are.  A member with no
such message is left out.  Without ALL, so is a member with nothing
unread, or read through TARGET already, or marked through it by this
buffer; and as only members in the store are then kept, the walk
back stops once each has its target."
  (let* ((time (or (beeper-msg-time msg) 0))
         (node (ewoc-nth beeper-chat--ewoc -1))
         (chat (beeper-chat-buffer-chat))
         (left (and (not all) chat
                    (mapcar #'beeper-chat-id (beeper-store-member-chats chat))))
         (targets nil))
    (while (and node (or all left))
      (let* ((m (ewoc-data node))
             (member (beeper-chat--member-id m)))
        (when (and (not (assoc member targets))
                   (beeper-chat--readable-p m)
                   (<= (or (beeper-msg-time m) 0) time))
          (setq left (delete member left))
          (push (cons member m) targets)))
      (setq node (ewoc-prev beeper-chat--ewoc node)))
    (if all
        (nreverse targets)
      (cl-remove-if-not
       (lambda (target)
         (let* ((chat (beeper-store-chat (car target)))
                (num (beeper-msg-sort-num (cdr target)))
                (read (beeper-chat--last-read-num chat))
                (marked (gethash (car target) beeper-chat--member-read-marked)))
           (and chat
                (> (beeper-chat-unread-count chat) 0)
                (> num read)
                (or (null marked) (> num marked)))))
       (nreverse targets)))))

(defun beeper-chat--mark-read-through (msg &optional all automatic)
  "Mark the chat read through MSG and store the chat in the answer.
A merged chat's own ID reaches no member: each member is marked read
through its newest message no newer than MSG, see
`beeper-chat--read-targets', which ALL is passed to.  AUTOMATIC is
passed to `beeper-chat--send-read'."
  (if (not beeper-chat--merged)
      (progn
        (setq beeper-chat--read-marked (beeper-msg-sort-num msg))
        (beeper-chat--send-read (list (list beeper-chat--id (beeper-msg-id msg)))
                                automatic))
    (beeper-chat--send-read
     (mapcar (pcase-lambda (`(,member . ,target))
               (puthash member (beeper-msg-sort-num target)
                        beeper-chat--member-read-marked)
               (list member (beeper-msg-id target)))
             (beeper-chat--read-targets msg all))
     automatic)))

(defun beeper-chat--send-read (targets &optional automatic)
  "Mark read each of TARGETS, and store the chats in the answers.
TARGETS is a list of (CHAT-ID MESSAGE-ID), each marked read through
MESSAGE-ID, or through its latest message when that is nil, see
`beeper-store-mark-read'.  Once every target has answered, the
buffer's chat reports the outcome once, the first error if any failed;
with no targets, a command reports that there is nothing to mark.
AUTOMATIC means the chat was not marked read by a command; it goes
into the report."
  (when (and (null targets) (not automatic))
    (beeper-chat--report 'mark-read 'none "Nothing to mark read"))
  (let ((id beeper-chat--id)
        (left (length targets))
        (failure nil))
    (cl-flet ((answered ()
                (when (zerop (cl-decf left))
                  (if failure
                      (beeper-report 'mark-read 'failed
                                     (format "Beeper: marking read failed: %s"
                                             (beeper-api-error-string failure))
                                     :chat (beeper-store-chat id) :error failure
                                     :automatic automatic)
                    (beeper-report 'mark-read 'done nil
                                   :chat (beeper-store-chat id)
                                   :automatic automatic)))))
      (pcase-dolist (`(,chat-id ,message-id) targets)
        (beeper-store-mark-read
         chat-id :message-id message-id
         :then (lambda (_) (answered))
         :else (lambda (err)
                 (setq failure (or failure err))
                 (answered)))))))

(defun beeper-chat--on-focus-change ()
  "Consider marking read the chat buffer in the selected window."
  (let ((buffer (window-buffer (selected-window))))
    (when (eq (buffer-local-value 'major-mode buffer) 'beeper-chat-mode)
      (with-current-buffer buffer
        (beeper-chat--maybe-schedule-read)))))

;;;; Window events

(defun beeper-chat--near-end-p (node forward)
  "Return non-nil if NODE is near the last loaded message, or the first.
Near the last with FORWARD non-nil.  That is fewer than
`beeper-chat--prefetch-margin' shown messages beyond NODE."
  (let ((count 0))
    (while (and node (< count beeper-chat--prefetch-margin))
      (setq node (if forward (ewoc-next beeper-chat--ewoc node)
                   (ewoc-prev beeper-chat--ewoc node)))
      (when (and node (beeper-msg-shown-p (ewoc-data node)))
        (cl-incf count)))
    (null node)))

(defun beeper-chat--near-top-p (pos)
  "Return non-nil if POS is above the first message or near it."
  (and (< pos beeper-chat--input-start)
       (let ((node (beeper-chat--node-at pos)))
         (or (null node) (beeper-chat--near-end-p node nil)))))

(defun beeper-chat--near-bottom-p (pos)
  "Return non-nil if POS is in the input or near the last message."
  (or (>= pos beeper-chat--input-start)
      (let ((node (beeper-chat--node-at pos)))
        (and node (beeper-chat--near-end-p node t)))))

(defun beeper-chat--check-edges (&optional window)
  "Load more history when point, or WINDOW's text, nears an edge.
WINDOW's text nears the first message at its start, the last at its
end.  Newer history is loaded only with point in the history: in the
input, a page inserted above it would scroll the window, which would
ask for the next.  Nothing is fetched into an empty buffer, or after
a failure, or while the network may still send older messages: the
server waited for them already, and asking again is left to the user."
  (unless (or beeper-chat--loading beeper-chat--failed-p
              (null (ewoc-nth beeper-chat--ewoc 0)))
    (let ((point (if window (window-point window) (point))))
      (cond ((and (not beeper-chat--start-p) (not beeper-chat--backfill-p)
                  (beeper-chat--near-top-p
                   (if window (window-start window) point)))
             (beeper-chat--fetch-older nil t))
            ((and (not beeper-chat--live-p)
                  (beeper-chat--forward-p)
                  (beeper-chat--node-at point)
                  (beeper-chat--near-bottom-p
                   (if window (window-end window t) point)))
             (beeper-chat--fetch-after nil))))))

(defun beeper-chat--post-command ()
  "Load more history at the edges and consider marking read."
  (when beeper-chat--ewoc
    (beeper-chat--check-edges)
    (beeper-chat--maybe-schedule-read)))

(defun beeper-chat--on-scroll (window _start)
  "Load more history if WINDOW scrolled near an edge.
Also consider marking read what scrolled into view.  Redisplay runs
this, and text it inserted above point, such as the loading line,
would leave point behind, so loading waits until redisplay is over."
  (let ((buffer (window-buffer window)))
    (with-current-buffer buffer
      (when beeper-chat--ewoc
        (beeper-chat--maybe-schedule-read)
        (run-at-time 0 nil #'beeper-chat--check-window-edges window buffer)))))

(defun beeper-chat--check-window-edges (window buffer)
  "Load more history if WINDOW, still showing BUFFER, is near an edge."
  (when (and (window-live-p window) (eq (window-buffer window) buffer))
    (with-current-buffer buffer
      (when beeper-chat--ewoc
        (beeper-chat--check-edges window)))))

(defun beeper-chat--on-window-buffer (window)
  "Apply the events pending when the buffer is shown in WINDOW.
They are applied before their timer, so the window shows them, and so
is a redraw of every message left for display time, at the width
WINDOW gives the buffer, and wrapped at it, see `beeper-chat--wrap'."
  (with-current-buffer (window-buffer window)
    (beeper-view-refit)
    (beeper-chat--wrap)
    (when (or (beeper-chat--pending-p) beeper-chat--redraw-all)
      (beeper-chat--flush))
    (beeper-chat--maybe-schedule-read)))

(defun beeper-chat--wrap ()
  "Make text wrap at `beeper-view-width' in each window showing the chat.
With `beeper-chat-auto-fill-mode' on, that is the window's width: text
wraps at its edge, with no margin.  With it off, it is a fixed width,
and `visual-fill-column-mode' gives each window the right margin that
leaves that many columns.  The mode counts the whole text area, so
it is given what the window keeps from the text besides: the column
of the wrap glyph where there is no fringe, and line numbers."
  (let ((windows (get-buffer-window-list nil nil t)))
    (cond
     (beeper-chat-auto-fill-mode
      ;; Turned off only with a window of the chat selected: it resets
      ;; the selected window's margins.  A hidden chat waits until shown.
      (when (and visual-fill-column-mode windows)
        (with-selected-window (car windows)
          (visual-fill-column-mode -1))
        (dolist (window windows)
          (set-window-margins window nil)
          (set-window-fringes window nil))))
     (t
      (dolist (window windows)
        (with-selected-window window
          (setq-local visual-fill-column-width
                      (+ beeper-view-width
                         (- (window-body-width nil 'remap)
                            (window-max-chars-per-line))))
          (if visual-fill-column-mode
              (visual-fill-column-adjust)
            (visual-fill-column-mode 1))))))))

(defun beeper-chat--on-width ()
  "Wrap at the new width, and redraw every message for it.
The windows showing the chat wrap at it now; the messages are
redrawn at the next flush, or, in no window, when next shown.
Run too when the text is scaled, even at a fixed width: avatars,
pictures and the margin beside them are sized in pixels of the
buffer's font when drawn, see `beeper-image--char-height'."
  (beeper-chat--wrap)
  (when (> (hash-table-count beeper-chat--nodes) 0)
    (setq beeper-chat--redraw-all t)
    (beeper-chat--schedule)))

(defun beeper-chat--on-selection (window)
  "Consider marking read when WINDOW, showing the buffer, is selected."
  (with-current-buffer (window-buffer window)
    (beeper-chat--maybe-schedule-read)))

(defun beeper-chat-other-buffer-p ()
  "Return non-nil if a chat buffer other than the current one exists."
  (let ((current (current-buffer)))
    (cl-some (lambda (buffer)
               (and (not (eq buffer current))
                    (eq (buffer-local-value 'major-mode buffer)
                        'beeper-chat-mode)))
             (buffer-list))))

(defun beeper-chat--teardown ()
  "Forget the buffer and stop its timers, on a kill or a change of mode.
A buffer in another mode is no chat buffer: left registered, it would
be shown again as one.  With the last chat buffer gone, stop following
the store and the focus."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-chat--teardown t)
  (dolist (timer (list beeper-chat--timer beeper-chat--read-timer))
    (when (timerp timer) (cancel-timer timer)))
  (when (and beeper-chat--id
             (eq (beeper-store-chat-buffer beeper-chat--id) (current-buffer)))
    (beeper-store-unregister-buffer beeper-chat--id))
  (unless (beeper-chat-other-buffer-p)
    (pcase-dolist (`(,hook . ,fn) beeper-chat--hooks)
      (remove-hook hook fn))
    (remove-function after-focus-change-function
                     #'beeper-chat--on-focus-change)))

;;;; Commands

(defun beeper-chat--node-at (pos)
  "Return the node of the message at POS, or nil above the first one."
  (and beeper-chat--ewoc
       (< pos beeper-chat--input-start)
       (let ((node (ewoc-locate beeper-chat--ewoc pos)))
         (and node (>= pos (ewoc-location node)) node))))

(defun beeper-chat--msg-at-point ()
  "Return the message at point, or signal a user error."
  (if-let* ((node (beeper-chat--node-at (point))))
      (ewoc-data node)
    (user-error "No message here")))

(defun beeper-chat-next-message (&optional n)
  "Move to the next message, or the Nth next."
  (interactive "p" beeper-chat-mode)
  (let ((n (or n 1)))
    (if (< n 0)
        (beeper-chat-previous-message (- n))
      (let ((ewoc beeper-chat--ewoc)
            (node (beeper-chat--node-at (point)))
            (found nil))
        (setq node (if node (ewoc-next ewoc node)
                     (and (< (point) beeper-chat--input-start)
                          (ewoc-nth ewoc 0))))
        (while (and node (> n 0))
          (when (beeper-msg-shown-p (ewoc-data node))
            (when (> (beeper-chat--message-start node) (point))
              (setq found node)
              (cl-decf n)))
          (when (> n 0) (setq node (ewoc-next ewoc node))))
        (cond (found (goto-char (beeper-chat--message-start found)))
              ;; Point stays where it is, as at the start of history,
              ;; so the history keys still apply; M-> reaches the input.
              (beeper-chat--live-p
               (beeper-chat--report 'move 'none "No more messages"))
              ;; Point stays on the last message, so that the next
              ;; move reaches the page, which is drawn below it.
              (t (beeper-chat-load-newer)))))))

(defun beeper-chat-previous-message (&optional n)
  "Move to the previous message, or the Nth previous."
  (interactive "p" beeper-chat-mode)
  (let ((n (or n 1)))
    (if (< n 0)
        (beeper-chat-next-message (- n))
      (let ((ewoc beeper-chat--ewoc)
            (node (or (beeper-chat--node-at (point))
                      (and (>= (point) beeper-chat--input-start)
                           (ewoc-nth beeper-chat--ewoc -1))))
            (found nil))
        (while (and node (> n 0))
          (when (beeper-msg-shown-p (ewoc-data node))
            (when (< (beeper-chat--message-start node) (point))
              (setq found node)
              (cl-decf n)))
          (when (> n 0) (setq node (ewoc-prev ewoc node))))
        (if found
            (goto-char (beeper-chat--message-start found))
          (if beeper-chat--start-p
              (beeper-chat--report 'move 'none "Start of history")
            (beeper-chat-load-older)))))))

(defun beeper-chat-load-older ()
  "Load the page of messages before the oldest one shown."
  (interactive nil beeper-chat-mode)
  (setq beeper-chat--failed-p nil)
  (cond (beeper-chat--loading nil)
        ((null (ewoc-nth beeper-chat--ewoc 0)) (beeper-chat--reload))
        (beeper-chat--start-p
         (beeper-chat--report 'load-older 'none "Start of history"))
        (t (beeper-chat--fetch-older nil))))

(defun beeper-chat--say-pending (action)
  "Report that ACTION found nothing, if older messages are not sent yet.
That is when the network has not sent them to the server.  Return
non-nil if it reported."
  (when beeper-chat--backfill-p
    (beeper-chat--report action 'none
                         "Older messages not received yet; ask again later")
    t))

(defun beeper-chat-load-newer ()
  "Load the page of messages after the newest one shown.
A merged chat without a cursor to page from is reloaded at the newest
messages."
  (interactive nil beeper-chat-mode)
  (setq beeper-chat--failed-p nil)
  (cond (beeper-chat--loading nil)
        ((null (ewoc-nth beeper-chat--ewoc 0)) (beeper-chat--reload))
        (beeper-chat--live-p
         (when (called-interactively-p 'interactive)
           (beeper-chat--report 'load-newer 'none
                                "These are the newest messages")))
        ((not (beeper-chat--forward-p)) (beeper-chat--load-latest))
        (t (beeper-chat--fetch-after nil))))

(defun beeper-chat-refresh ()
  "Fetch the newest messages again, or reload around point in old history."
  (interactive nil beeper-chat-mode)
  (setq beeper-chat--failed-p nil)
  (beeper-store-refresh-chat beeper-chat--id)
  (cond ((null (ewoc-nth beeper-chat--ewoc 0)) (beeper-chat--reload))
        (beeper-chat--live-p (beeper-chat--merge-newest))
        ((beeper-chat--node-at (point))
         (beeper-chat--load-around
          (beeper-msg-id (ewoc-data (beeper-chat--node-at (point))))))
        (t (beeper-chat--load-latest))))

(defun beeper-chat--reload ()
  "Load the empty buffer again: around its target, or where it opens.
See `beeper-chat--load-start'."
  (if (and beeper-chat--target-id (not beeper-chat--live-p))
      (beeper-chat--load-around beeper-chat--target-id)
    (beeper-chat--load-start)))

(defun beeper-chat-redraw-all ()
  "Redraw every message of every chat buffer.
For an option that changes how messages are drawn.  A buffer not
shown is redrawn when it is next displayed."
  (dolist (id (beeper-store-open-chat-ids))
    (beeper-chat--in-buffer id
      (when (> (hash-table-count beeper-chat--nodes) 0)
        (setq beeper-chat--redraw-all t)
        (beeper-chat--schedule)))))

(defun beeper-chat-redraw-message (message-id)
  "Redraw the message MESSAGE-ID in the current chat buffer."
  (when-let* ((node (beeper-chat--node message-id)))
    (beeper-chat--edit-above-input
      (beeper-chat--redraw-node node))))

(defun beeper-chat--note-origin ()
  "Remember point as the origin of a jump."
  (setq beeper-chat--jump-origin (beeper-chat--anchor (point))))

(defun beeper-chat--jumped ()
  "Report a jump that moved point without loading."
  (let ((node (beeper-chat--node-at (point))))
    (beeper-chat--report 'jump 'done nil
                         :message (and node (ewoc-data node)))))

(defun beeper-chat-goto-message (message-id)
  "Move to the message MESSAGE-ID, loading the history around it if needed.
MESSAGE-ID may also be the message's Matrix event ID.  The mark is
pushed when the message is already loaded."
  (interactive (list (read-string "Message ID: ")) beeper-chat-mode)
  (beeper-chat--note-origin)
  (if-let* ((node (beeper-chat--node message-id)))
      (progn
        (push-mark nil t)
        (beeper-chat--goto-node node)
        (beeper-chat--jumped))
    (beeper-chat--load-around message-id)))

(defun beeper-chat-goto-reply-target ()
  "Move to the message that the message at point replies to."
  (interactive nil beeper-chat-mode)
  (if-let* ((id (beeper-msg-reply-to-id (beeper-chat--msg-at-point))))
      (beeper-chat-goto-message id)
    (user-error "This message is not a reply")))

(defun beeper-chat-jump-back ()
  "Return to where the last jump started."
  (interactive nil beeper-chat-mode)
  (let ((origin (or beeper-chat--jump-origin (user-error "No jump to return from"))))
    (beeper-chat--note-origin)
    (pcase origin
      ((or `(node ,id . ,_) `(after ,id))
       (if (gethash id beeper-chat--nodes)
           (progn (goto-char (beeper-chat--anchor-position origin))
                  (beeper-chat--jumped))
         (beeper-chat--load-around id)))
      ;; The end of a buffer at the live end, which a jump left.
      (_ (if beeper-chat--live-p
             (progn (goto-char (beeper-chat--anchor-position origin))
                    (beeper-chat--jumped))
           (beeper-chat--load-latest t))))))

(defun beeper-chat--read-from (msg)
  "Return the sort number MSG's chat was read through at opening, or nil.
In a merged chat, that is MSG's member's; see
`beeper-chat--member-unread-from'.  Nil when nothing was unread."
  (if beeper-chat--merged
      (gethash (beeper-chat--member-id msg) beeper-chat--member-unread-from)
    beeper-chat--unread-from))

(defun beeper-chat--unread-p (msg)
  "Return non-nil if MSG was unread when the buffer was opened.
In a merged chat, unread is judged within MSG's member."
  (let ((from (beeper-chat--read-from msg)))
    (and from
         (not (beeper-msg-sender-p msg))
         (beeper-msg-shown-p msg)
         (> (beeper-msg-sort-num msg) from))))

(defun beeper-chat--mentions-me-p (msg)
  "Return non-nil if MSG mentions the user or the whole room."
  (beeper-msg-mentions-self-p msg (beeper-chat--self-ids)))

(defun beeper-chat--find-node (pred &optional after)
  "Return the first node whose message satisfies PRED.
With AFTER, start after that node and wrap around to the first."
  (let* ((ewoc beeper-chat--ewoc)
         (node (if after (ewoc-next ewoc after) (ewoc-nth ewoc 0)))
         (found nil))
    (while (and node (not found))
      (if (funcall pred (ewoc-data node))
          (setq found node)
        (setq node (ewoc-next ewoc node))))
    (or found
        (and after (beeper-chat--find-node pred)))))

(defun beeper-chat-goto-next-mention ()
  "Move to the next unread message mentioning you or the whole room."
  (interactive nil beeper-chat-mode)
  (if-let* ((node (beeper-chat--find-node
                   (lambda (msg) (and (beeper-chat--unread-p msg)
                                      (beeper-chat--mentions-me-p msg)))
                   (beeper-chat--node-at (point)))))
      (progn (beeper-chat--note-origin)
             (push-mark nil t)
             (beeper-chat--goto-node node)
             (beeper-chat--jumped))
    (beeper-chat--report 'jump 'none "No unread mentions")))

(defun beeper-chat-goto-first-unread ()
  "Move to the first unread message."
  (interactive nil beeper-chat-mode)
  (if-let* ((node (beeper-chat--first-unread-node)))
      (progn (beeper-chat--note-origin)
             (push-mark nil t)
             (beeper-chat--goto-node node)
             (beeper-chat--jumped))
    (beeper-chat--report 'jump 'none "No unread messages")))

(defun beeper-chat--shown-node (node step)
  "Return NODE, or the first node from it by STEP whose message is shown.
STEP is `ewoc-next' or `ewoc-prev'."
  (while (and node (not (beeper-msg-shown-p (ewoc-data node))))
    (setq node (funcall step beeper-chat--ewoc node)))
  node)

(defun beeper-chat--show-top ()
  "Show the buffer from its top in each window on the oldest message.
The line above it, such as the start of history, is then in view;
loading kept the window on the messages, below it."
  (when-let* ((first (beeper-chat--shown-node (ewoc-nth beeper-chat--ewoc 0)
                                              #'ewoc-next)))
    (dolist (window (get-buffer-window-list nil nil t))
      (when (eq (beeper-chat--node-at (window-point window)) first)
        (set-window-start window (point-min))))))

(defun beeper-chat--goto-oldest ()
  "Move to the oldest loaded message that is shown, the top in view."
  (when-let* ((node (beeper-chat--shown-node (ewoc-nth beeper-chat--ewoc 0)
                                             #'ewoc-next)))
    (beeper-chat--goto-node node)
    (beeper-chat--show-top)))

(defun beeper-chat--page-back (pages then)
  "Page older at most PAGES times, or to the start; then call THEN.
PAGES nil means no limit.  Paging also stops when the network has not
sent older messages yet."
  (if (or beeper-chat--start-p beeper-chat--backfill-p
          (and pages (<= pages 0)))
      (funcall then)
    (beeper-chat--fetch-older
     (lambda () (beeper-chat--page-back (and pages (1- pages)) then)))))

(defun beeper-chat--load-oldest ()
  "Clear the buffer, load the oldest messages and go to the first.
Not for a merged chat.  The page before them is asked for next: the
server answers it from the network when it can still fetch older
history there."
  (let ((origin beeper-chat--jump-origin))
    (beeper-chat--reset)
    (setq beeper-chat--jump-origin origin))
  (setq beeper-chat--loading 'newer)
  (beeper-chat--update-hf)
  (beeper-api-list-messages
   beeper-chat--id :cursor beeper-chat--before-all :direction "after"
   :then (beeper-chat--after-page
          (lambda ()
            (beeper-chat--goto-oldest)
            (beeper-chat--maybe-schedule-read)
            (run-hooks 'beeper-chat-landed-hook)
            (when beeper-chat--oldest
              (beeper-chat--fetch-older #'beeper-chat--show-top))))
   :else (beeper-chat--guard #'beeper-chat--failed)))

(defun beeper-chat-goto-first-message ()
  "Move to the oldest message.
An ordinary chat's oldest messages are loaded at once.  In a merged
chat older pages are loaded, at most `beeper-chat-jump-max-pages' each
time, and pressing again loads more.  On the oldest message at the
start of history, or while the network may still send older messages,
pressing again asks the server for older messages once more."
  (interactive nil beeper-chat-mode)
  (setq beeper-chat--failed-p nil)
  (let ((first (beeper-chat--shown-node (ewoc-nth beeper-chat--ewoc 0)
                                        #'ewoc-next))
        (repeat (and this-command (eq last-command this-command))))
    (cond
     (beeper-chat--loading
      (beeper-chat--report 'jump 'refused "Beeper: still loading"))
     ((null (ewoc-nth beeper-chat--ewoc 0))
      (if beeper-chat--start-p
          (beeper-chat--report 'jump 'none "No messages")
        (beeper-chat--reload)))
     (t
      (unless repeat (beeper-chat--note-origin))
      (cond
       ((and (or beeper-chat--start-p beeper-chat--backfill-p) first
             (not (eq (beeper-chat--node-at (point)) first)))
        (unless repeat (push-mark nil t))
        (beeper-chat--goto-node first)
        (beeper-chat--jumped))
       ((and (not beeper-chat--start-p) (not beeper-chat--backfill-p)
             (not beeper-chat--merged))
        (beeper-chat--load-oldest))
       (t
        (unless repeat (push-mark nil t))
        (setq beeper-chat--start-p nil
              beeper-chat--backfill-p nil)
        (beeper-chat--page-back beeper-chat-jump-max-pages
                                (lambda ()
                                  (beeper-chat--goto-oldest)
                                  (run-hooks 'beeper-chat-landed-hook)
                                  (beeper-chat--say-pending 'jump)))))))))

(defun beeper-chat-goto-last-message ()
  "Move to the newest message, loading the newest messages if needed."
  (interactive nil beeper-chat-mode)
  (setq beeper-chat--failed-p nil)
  (let ((last (beeper-chat--shown-node (ewoc-nth beeper-chat--ewoc -1)
                                       #'ewoc-prev))
        (repeat (and this-command (eq last-command this-command)))
        (finish (lambda ()
                  (when-let* ((node (beeper-chat--shown-node
                                     (ewoc-nth beeper-chat--ewoc -1)
                                     #'ewoc-prev)))
                    (beeper-chat--goto-node node)
                    ;; As `beeper-chat--goto-end' shows the end.
                    (dolist (window (get-buffer-window-list nil nil t))
                      (with-selected-window window
                        (save-excursion
                          (goto-char (point-max))
                          (recenter -1)))))
                  (beeper-chat--maybe-schedule-read))))
    (unless repeat (beeper-chat--note-origin))
    (cond
     ((and beeper-chat--live-p last)
      (unless repeat (push-mark nil t))
      (funcall finish)
      (beeper-chat--jumped))
     ((and beeper-chat--live-p beeper-chat--loading)
      (beeper-chat--report 'jump 'refused "Beeper: still loading"))
     (beeper-chat--live-p (beeper-chat--report 'jump 'none "No messages"))
     (t (beeper-chat--load-latest nil (lambda ()
                                        (funcall finish)
                                        (run-hooks 'beeper-chat-landed-hook)))))))

(defvar org-read-date-prefer-future)
(declare-function org-read-date "org")

(defun beeper-chat--read-date ()
  "Read a date with Org's date prompt, in the past; return \"YYYY-MM-DD\"."
  (require 'org)
  (let ((org-read-date-prefer-future nil))
    (format-time-string "%F" (org-read-date nil t nil "Go to"))))

(defun beeper-chat--day-bounds (date)
  "Return (START . END) of DATE, \"YYYY-MM-DD\", in local time.
Both are in milliseconds since the epoch."
  (let ((d (condition-case nil (iso8601-parse-date date)
             (error (user-error "Not a date: %s" date)))))
    (unless (and (decoded-time-year d) (decoded-time-month d)
                 (decoded-time-day d))
      (user-error "Not a date: %s" date))
    (cl-flet ((ms (day)
                (* 1000 (time-convert
                         (encode-time (list 0 0 0 day (decoded-time-month d)
                                            (decoded-time-year d) nil -1 nil))
                         'integer))))
      (cons (ms (decoded-time-day d)) (ms (1+ (decoded-time-day d)))))))

(defun beeper-chat--search-window (from to limit cursor then)
  "Search the chat for messages sent from FROM up to TO, in milliseconds.
LIMIT and CURSOR page the search.  THEN receives the page."
  (beeper-api-search-messages
   :chat-ids (list beeper-chat--id)
   ;; Both bounds are exclusive.
   :date-after (format-time-string "%FT%T.%3NZ" (cons (1- from) 1000) t)
   :date-before (format-time-string "%FT%T.%3NZ" (cons to 1000) t)
   :limit limit :cursor cursor
   :then (beeper-chat--guard then)
   :else (beeper-chat--guard
          (lambda (err)
            (beeper-chat--report 'jump 'failed
                                 (format "Beeper: searching by date failed: %s"
                                         (beeper-api-error-string err))
                                 :error err)))))

(defun beeper-chat--oldest-of (msgs)
  "Return the oldest of MSGS, which may come from several member chats."
  (car (sort (copy-sequence msgs) #'beeper-msg-merged-order<)))

(defun beeper-chat--find-first-from (start end then)
  "Call THEN with the chat's oldest message sent at or after START, or nil.
START and END, in milliseconds, bound the first window searched, a
day.  Message search returns the newest first, so when that window is
empty, windows doubling in size find one holding a message, and it is
halved down to a day, with searches of one message; that day's
messages are then paged to the oldest."
  (let ((stop (+ (* 1000 (time-convert nil 'integer)) (- end start))))
    (cl-labels
        ((probe (from to found empty)
           (beeper-chat--search-window
            from to 1 nil
            (lambda (page)
              (if (plist-get page :items) (funcall found) (funcall empty)))))
         ;; Nothing was sent from START up to HI.
         (grow (hi)
           (let ((next (+ start (* 2 (- hi start)))))
             (if (> hi stop)
                 (funcall then nil)
               (probe hi next (lambda () (narrow hi next))
                      (lambda () (grow next))))))
         ;; Nothing was sent from START up to LO; something up to HI.
         (narrow (lo hi)
           (if (<= (- hi lo) (- end start))
               (oldest lo hi nil nil)
             (let ((mid (+ lo (/ (- hi lo) 2))))
               (probe lo mid (lambda () (narrow lo mid))
                      (lambda () (narrow mid hi))))))
         (oldest (from to cursor best)
           (beeper-chat--search-window
            from to nil cursor
            (lambda (page)
              (let* ((items (plist-get page :items))
                     (best (beeper-chat--oldest-of
                            (if best (cons best items) items))))
                (if (and items (plist-get page :has-more))
                    (oldest from to (plist-get page :oldest-cursor) best)
                  (funcall then best)))))))
      (probe start end (lambda () (oldest start end nil nil))
             (lambda () (grow end))))))

(defun beeper-chat-goto-date (date)
  "Move to the first message sent on DATE, or the first one after it.
DATE is \"YYYY-MM-DD\".  Interactively it is read with Org's date
prompt, which also takes forms such as \"mar 5\", \"-2w\" or \"fri\",
meaning a date in the past."
  (interactive (list (beeper-chat--read-date)) beeper-chat-mode)
  (pcase-let ((`(,start . ,end) (beeper-chat--day-bounds date)))
    (beeper-chat--find-first-from
     start end
     (lambda (msg)
       (if (null msg)
           (beeper-chat--report 'jump 'none
                                (format "No messages on or after %s" date))
         (let ((day (format-time-string "%F" (beeper-msg-time msg))))
           (unless (equal day date)
             (beeper-chat--report 'jump 'progress
                                  (format "No messages on %s; going to %s"
                                          date day)
                                  :date day)))
         (beeper-chat-goto-message (beeper-msg-id msg)))))))

(defun beeper-chat-mark-read ()
  "Mark the chat read through the newest message shown.
A change to the room, as someone joining, is passed over for the
message before it, see `beeper-chat--room-event-p'.  In a merged
chat, each member is marked read through its newest message no newer
than that one; with no message shown, each member on this device
through its latest.  A message request is marked read only after
confirmation."
  (interactive nil beeper-chat-mode)
  (let ((last (beeper-chat--newest-node
               (lambda (msg) (not (beeper-chat--room-event-p msg))))))
    (cond
     ((not (beeper-info--confirm-read (beeper-chat-buffer-chat)))
      (beeper-chat--report 'mark-read 'cancelled "Not marked read"))
     (last
      (beeper-chat--mark-read-through (ewoc-data last) t))
     (beeper-chat--merged
      (beeper-chat--send-read
       (mapcar (lambda (member) (list (beeper-chat-id member) nil))
               (let ((chat (beeper-chat-buffer-chat)))
                 (and chat (beeper-store-member-chats chat))))))
     (t (beeper-chat--send-read (list (list beeper-chat--id nil)))))))

(transient-define-prefix beeper-chat-menu ()
  "Commands of a Beeper chat buffer."
  [["Move"
    ("n" "Next message" beeper-chat-next-message)
    ("p" "Previous message" beeper-chat-previous-message)
    ("<" "Load older" beeper-chat-load-older)
    (">" "Load newer" beeper-chat-load-newer)]
   ["Jump"
    ("M-g <" "First message" beeper-chat-goto-first-message)
    ("M-g >" "Newest message" beeper-chat-goto-last-message)
    ("M-g d" "To a date" beeper-chat-goto-date)
    ("M-g u" "First unread" beeper-chat-goto-first-unread)
    ("M-g @" "Next mention" beeper-chat-goto-next-mention)
    ("M-g r" "Replied-to message" beeper-chat-goto-reply-target)
    ("M-g x" "Back" beeper-chat-jump-back)]
   ["Chat"
    ("o" "Act on the message" beeper-msg-menu
     :if (lambda () (beeper-msg-at-point)))
    ("C-c C-r" "Mark read" beeper-chat-mark-read)
    ("C-c C-s" "Search messages" beeper-search-messages)
    ("C-c C-i" "Info" beeper-chat-info)
    ("C-c C-j" "Switch to chat" beeper-chat-switch)
    ("C-c C-o" "Send through member" beeper-input-pick-target
     :if (lambda () (beeper-chat-merged-p (beeper-chat-buffer-chat))))
    ("g" "Refresh" beeper-chat-refresh)
    ("q" "Quit" quit-window)]
   ["Change chat (C-c C-t)"
    ("C-c C-t p" "Pin" beeper-chat-toggle-pin)
    ("C-c C-t m" "Mute" beeper-chat-toggle-mute)
    ("C-c C-t a" "Archive" beeper-chat-toggle-archive)
    ("C-c C-t l" "Low priority" beeper-chat-toggle-low-priority)
    ("C-c C-t r" "Read or unread" beeper-chat-toggle-read)
    ("C-c C-t t" "Disappearing messages" beeper-chat-set-disappearing-timer)
    ("C-c C-t k" "Delete chat" beeper-chat-delete)]])

(defvar-keymap beeper-chat-mode-map
  :doc "Keymap for `beeper-chat-mode'."
  "RET" #'beeper-input-send
  "S-<return>" #'beeper-input-newline
  "C-j" #'beeper-input-newline
  "C-c C-k" #'beeper-input-cancel
  "C-c C-a" #'beeper-input-attach-file
  "C-c C-v" #'beeper-input-attach-clipboard
  "C-c C-o" #'beeper-input-pick-target
  "M-p" #'beeper-input-history-previous
  "M-n" #'beeper-input-history-next
  "TAB" #'beeper-input-complete
  "M-g d" #'beeper-chat-goto-date
  "M-g u" #'beeper-chat-goto-first-unread
  "M-g @" #'beeper-chat-goto-next-mention
  "M-g r" #'beeper-chat-goto-reply-target
  "M-g x" #'beeper-chat-jump-back
  "M-g <" #'beeper-chat-goto-first-message
  "M-g >" #'beeper-chat-goto-last-message
  "C-c C-r" #'beeper-chat-mark-read
  "C-c C-s" #'beeper-search-messages
  "C-c C-i" #'beeper-chat-info
  "C-c C-j" #'beeper-chat-switch
  "C-c C-t p" #'beeper-chat-toggle-pin
  "C-c C-t m" #'beeper-chat-toggle-mute
  "C-c C-t a" #'beeper-chat-toggle-archive
  "C-c C-t l" #'beeper-chat-toggle-low-priority
  "C-c C-t r" #'beeper-chat-toggle-read
  "C-c C-t t" #'beeper-chat-set-disappearing-timer
  "C-c C-t k" #'beeper-chat-delete
  "C-c ?" #'beeper-chat-menu)

;;;; Mode and opening

(defun beeper-chat--account-notes (chat)
  "Return the state of CHAT's account in words if it is not working, or nil.
For a merged chat, each member's account that is not working is named
with its state, as \"WhatsApp disconnected\"."
  (if (beeper-chat-merged-p chat)
      (let (notes)
        (dolist (account-id (delete-dups
                             (mapcar #'beeper-chat-account-id
                                     (beeper-store-member-chats chat))))
          (let* ((account (beeper-store-account account-id))
                 (note (beeper-store-account-note account)))
            (when note
              (push (concat (or (beeper-account-network account) account-id)
                            " " note)
                    notes))))
        (and notes (string-join (nreverse notes) ", ")))
    (beeper-store-account-note
     (beeper-store-account (beeper-chat-account-id chat)))))

(defun beeper-chat--header-line ()
  "Return the header line: the chat's title and network.
When the connection to the server is not ready, its state follows;
when it is, the state of the chat's account if that is not working."
  (let* ((chat (beeper-chat-buffer-chat))
         (trouble (if (beeper-store-ready-p)
                      (and chat (beeper-chat--account-notes chat))
                    (beeper-store-connection-state-words
                     beeper-connection-state))))
    (concat (if chat
                (concat (propertize (beeper-chat-title chat) 'face 'bold)
                        (let ((network (beeper-network-chat-network chat))
                              ;; The header line keeps its font as the
                              ;; buffer's text scales; so must the badge.
                              (beeper-image-font-face 'header-line))
                          (and network
                               (concat "  " (beeper-network-label
                                             (beeper-network-type
                                              (beeper-chat-account-id chat))
                                             network)))))
              beeper-chat--id)
            (and trouble
                 (concat " · " (propertize
                                trouble 'face 'beeper-chat-account-trouble))))))

(defvar beeper-chat--opening nil
  "ID of the chat whose buffer `beeper-chat-open' is making, or nil.
`beeper-chat-mode' sets the buffer up for it.")

(define-derived-mode beeper-chat-mode nil "Beeper Chat"
  "Major mode for a Beeper chat.

The history is read-only; on it these keys apply:
\\{beeper-chat-history-map}
Everywhere in the buffer:
\\{beeper-chat-mode-map}
In a buffer `beeper-chat-open' makes, `beeper-chat-mode-hook' finds
the chat, see `beeper-chat-buffer-chat', and the input area ready.
No history is loaded yet: that comes later, and
`beeper-chat-landed-hook' runs once it has placed point."
  (setq buffer-undo-list t)
  (beeper-view-setup-width 'beeper-chat-fill-column 'beeper-chat-auto-fill-mode)
  (add-hook 'beeper-view-width-change-hook #'beeper-chat--on-width nil t)
  (setq-local header-line-format '(:eval (beeper-chat--header-line)))
  (visual-line-mode 1)
  ;; Emacs 29 and later count the window's columns in the scaled font
  ;; already; the package's own allowance for scaling would count it
  ;; again, and leave no margin at all.
  (setq-local visual-fill-column-adjust-for-text-scale nil)
  (setq beeper-chat--nodes (make-hash-table :test #'equal)
        beeper-chat--events (make-hash-table :test #'equal)
        beeper-chat--dirty (make-hash-table :test #'equal)
        beeper-chat--received (make-hash-table :test #'equal)
        beeper-chat--targets (make-hash-table :test #'equal)
        beeper-chat--waiting (make-hash-table :test #'equal)
        beeper-chat--ranges (make-hash-table :test #'equal)
        beeper-chat--receipts (make-hash-table :test #'equal)
        beeper-chat--member-unread-from (make-hash-table :test #'equal)
        beeper-chat--member-read-marked (make-hash-table :test #'equal)
        beeper-chat--input-start (make-marker))
  (let ((buffer (current-buffer)))
    (setq beeper-chat--name-fn
          (lambda (id)
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (beeper-chat--sender-name id))))
          beeper-chat--target-fn
          (lambda (id)
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (beeper-chat--reply-target id))))))
  (add-hook 'post-command-hook #'beeper-chat--post-command nil t)
  (add-hook 'window-scroll-functions #'beeper-chat--on-scroll nil t)
  (add-hook 'window-buffer-change-functions #'beeper-chat--on-window-buffer nil t)
  (add-hook 'window-selection-change-functions #'beeper-chat--on-selection nil t)
  (add-hook 'kill-buffer-hook #'beeper-chat--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-chat--teardown nil t)
  (add-hook 'beeper-chat--newest-loaded-hook #'beeper-chat--show-outgoing nil t)
  (pcase-dolist (`(,hook . ,fn) beeper-chat--hooks)
    (add-hook hook fn))
  (add-function :after after-focus-change-function
                #'beeper-chat--on-focus-change)
  ;; Before the mode's hook, so that it finds the chat and the input
  ;; area, as `telega-chat-mode' does.
  (when beeper-chat--opening
    (beeper-chat--set-up beeper-chat--opening)))

(defun beeper-chat--set-up (chat-id)
  "Make the current buffer the buffer of chat CHAT-ID, with no history.
It gets its input area, and loads nothing."
  (let ((chat (beeper-store-chat chat-id)))
    (setq beeper-chat--id chat-id
          beeper-chat--typing (beeper-store-typing chat-id)
          beeper-chat--unread-from
          (and chat (> (beeper-chat-unread-count chat) 0)
               (not (beeper-chat-merged-p chat))
               (beeper-chat--last-read-num chat)))
    (when (beeper-chat-merged-p chat)
      (beeper-chat--note-members-read chat))
    (beeper-store-register-buffer chat-id (current-buffer))
    (beeper-chat--reset)
    (beeper-input-setup)))

(defun beeper-chat--buffer-name (chat)
  "Return the name for the buffer of CHAT."
  (format "*Beeper: %s*" (beeper-chat-title chat)))

(defun beeper-chat-open (chat-id &optional message-id)
  "Show the buffer of chat CHAT-ID, creating it if needed, and return it.
With MESSAGE-ID, go to that message, loading the history around it.
A member of a merged chat is never shown on its own: its merged chat
is, at MESSAGE-ID."
  (setq chat-id (or (beeper-store-merged-id-of chat-id) chat-id))
  (let ((buffer (beeper-store-chat-buffer chat-id))
        (chat (beeper-store-chat chat-id))
        (new nil))
    (unless buffer
      (setq new t
            buffer (generate-new-buffer
                    (if chat (beeper-chat--buffer-name chat)
                      (format "*Beeper: %s*" chat-id))))
      ;; Registered before its mode hook runs: if that fails, kill the
      ;; buffer, or the next open would take it as open already.
      (let ((done nil))
        (unwind-protect
            (with-current-buffer buffer
              (let ((beeper-chat--opening chat-id))
                (beeper-chat-mode))
              (setq done t))
          (unless done (kill-buffer buffer)))))
    (pop-to-buffer-same-window buffer)
    (with-current-buffer buffer
      (cond (new
             (when (beeper-store-ready-p)
               (beeper-store-refresh-chat chat-id))
             (when chat
               (beeper-store-fetch-members chat t))
             (if message-id
                 (beeper-chat--load-around message-id)
               (beeper-chat--load-start))
             (run-hooks 'beeper-chat-opened-hook))
            (message-id (beeper-chat-goto-message message-id))
            (t (run-hooks 'beeper-chat-reopened-hook))))
    buffer))

(provide 'beeper-chat)

;;; beeper-chat.el ends here
