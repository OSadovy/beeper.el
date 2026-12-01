;;; beeper-root.el --- The chat list  -*- lexical-binding: t; -*-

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

;; The root buffer, *Beeper*: a status line, a row of account buttons,
;; a row of view buttons, and one line per chat matching the active
;; account and view.
;;
;; The list is an ewoc holding only the matching chats.  Store events
;; only record which chats changed; a moment later an ordinary timer
;; applies them in one pass, touching only the nodes concerned, whether
;; the list is shown or not, as chat buffers and search results do.
;; Not an idle timer, which would wait for a command after a prompt
;; read from a timer; see beeper-chat.el.  The list is built afresh
;; when what it is drawn for changes: the account, the view, the width,
;; the day, the accounts' names, or whether the frame shows images and
;; the size of its characters.  It is drawn at `beeper-view-width', and
;; for the frame of the window that last came to show it or changed
;; size, or the selected frame before any did.  Shown in a window of
;; another frame, or on another day, it is drawn again.

;;; Code:

(require 'cl-lib)
(require 'ewoc)
(require 'subr-x)
(require 'transient)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-html)
(require 'beeper-image)
(require 'beeper-msg)
(require 'beeper-network)
(require 'beeper-view)

(autoload 'beeper-chat-open "beeper-chat")
(declare-function beeper-chat-buffer-chat "beeper-chat" ())
(declare-function beeper-accounts "beeper-accounts" ())
(autoload 'beeper-search "beeper-search" nil t)
(autoload 'beeper-search-messages "beeper-search" nil t)
(autoload 'beeper-chat-info "beeper-info" nil t)
(autoload 'beeper-chat-toggle-pin "beeper-info" nil t)
(autoload 'beeper-chat-toggle-mute "beeper-info" nil t)
(autoload 'beeper-chat-toggle-archive "beeper-info" nil t)
(autoload 'beeper-chat-toggle-low-priority "beeper-info" nil t)
(autoload 'beeper-chat-toggle-read "beeper-info" nil t)
(autoload 'beeper-chat-switch "beeper-info" nil t)
(autoload 'beeper-start-chat "beeper-info" nil t)
(autoload 'beeper-chat-merge "beeper-merge" nil t)
(autoload 'beeper-chat-accept-request "beeper-info" nil t)
(autoload 'beeper-chat-decline-request "beeper-info" nil t)
(autoload 'beeper-chat-block "beeper-info" nil t)
(autoload 'beeper-chat-delete "beeper-info" nil t)
(autoload 'beeper-chat-report-spam "beeper-info" nil t)
(autoload 'beeper-setup "beeper-setup" nil t)

(defgroup beeper-root nil
  "The chat list."
  :group 'beeper
  :prefix "beeper-root-")

;;;; Options

(defcustom beeper-root-requests-in-inbox nil
  "Non-nil means message requests also appear in the Inbox view."
  :type 'boolean
  :group 'beeper-root)

(defcustom beeper-root-views
  '(("Inbox" . beeper-root-inbox-p)
    ("Unread" . beeper-root-unread-p)
    ("Low priority" . beeper-root-low-priority-p)
    ("Archive" . beeper-root-archive-p)
    ("Requests" . beeper-root-request-p)
    labels)
  "Views in the views row, in order.
Each entry is (NAME . PREDICATE), where PREDICATE is called with a
`beeper-chat' and returns non-nil for chats the view shows, or the
symbol `labels', which stands for one view per Beeper label."
  :type '(repeat (choice (cons :tag "View"
                               (string :tag "Name")
                               (function :tag "Predicate"))
                         (const :tag "One view per Beeper label" labels)))
  :group 'beeper-root)

(defcustom beeper-root-account-names nil
  "Names of account buttons, as (ACCOUNT-ID . NAME).
A NAME of nil hides the account's button; its chats still appear
under All.  Accounts not listed are named after their network."
  :type '(alist :key-type (string :tag "Account ID")
                :value-type (choice (string :tag "Name")
                                    (const :tag "Hide" nil)))
  :group 'beeper-root)

(defcustom beeper-root-show-avatars t
  "Non-nil means show chat avatars in the chat list.
They are shown by the `avatar' field of `beeper-root-line-format', on
displays that can show images."
  :type 'boolean
  :group 'beeper-root)

(defcustom beeper-root-line-format
  '(avatar title unread network markers time preview)
  "Fields of a chat line, in order.
`unread' is the unread count, `title' the chat's name in the
brackets of `beeper-root-brackets', `network' the
account's network or name, in the network's color and, where images
show, under its badge (omitted when one account is selected), `markers' the
pinned, muted, mention, draft and typing markers from
`beeper-root-markers', `time' the last activity, `preview' the last
message.  `avatar' is the chat's picture, shown when
`beeper-root-show-avatars' allows and the display can show images."
  :type '(repeat (choice (const unread) (const title) (const network)
                         (const markers) (const time) (const preview)
                         (const avatar)))
  :group 'beeper-root)

(defcustom beeper-root-fill-column fill-column
  "Width of the chat list and search results without auto fill.
That is while `beeper-root-auto-fill-mode' is off; while it is on,
they are as wide as their window."
  :type 'natnum
  :set #'beeper-view-set-fill-column
  :group 'beeper-root)

;;;###autoload
(define-minor-mode beeper-root-auto-fill-mode
  "Toggle drawing the chat list and search results for their windows.
When on, they are drawn for the width of the narrowest window
showing them, and drawn again when it changes, as when a window is
split or resized or the text is scaled; in no window, they keep the
width they were last shown at.  When off, they are drawn
`beeper-root-fill-column' wide, whatever the window.  As telega's
`telega-root-auto-fill-mode'."
  :global t :init-value t :group 'beeper-root
  (beeper-view-refit-all))

(defcustom beeper-root-title-width 24
  "Width of the title field of a chat line; 0 means no padding."
  :type 'natnum
  :group 'beeper-root)

(defcustom beeper-root-brackets
  '((merged "«" "»") (read-only "<" ">") (group "[" "]") (single "{" "}"))
  "Brackets around a chat's title in the chat list, by kind of chat.
Each element is (KIND OPEN CLOSE).  KIND is `merged' for a merged
chat, one person's chats across networks; `read-only' for a chat you
cannot write to, such as a channel, `group' for a group and `single'
for a direct message, a chat with a bot included.  The first of these
that applies is used.  A kind left out has no brackets.  The brackets
are part of the title field, within `beeper-root-title-width'."
  :type '(repeat (list (choice (const merged) (const read-only)
                               (const group) (const single))
                       (string :tag "Open") (string :tag "Close")))
  :group 'beeper-root)

(defcustom beeper-root-markers
  '(:pinned "📌" :muted "🔕" :mention "@" :draft "📝" :typing "💬")
  "Strings shown in the markers field of a chat line.
Keys: :pinned, :muted, :mention (unread mentions), :draft and :typing."
  :type '(plist :key-type (choice (const :pinned) (const :muted)
                                  (const :mention) (const :draft)
                                  (const :typing))
                :value-type string)
  :group 'beeper-root)

;;;; Faces

(defface beeper-root-unread '((t :inherit warning))
  "Face for the unread count of a chat line."
  :group 'beeper-root)

(defface beeper-root-title '((t :inherit default))
  "Face for the title of a read chat."
  :group 'beeper-root)

(defface beeper-root-title-unread '((t :inherit bold))
  "Face for the title of a chat with unread messages."
  :group 'beeper-root)

(defface beeper-root-brackets-open '((t :inherit bold))
  "Face added to the brackets of a chat that has a buffer open."
  :group 'beeper-root)

(defface beeper-root-network '((t :inherit font-lock-type-face))
  "Face for the network field of a chat line."
  :group 'beeper-root)

(defface beeper-root-markers '((t :inherit font-lock-constant-face))
  "Face for the markers of a chat line."
  :group 'beeper-root)

(defface beeper-root-time '((t :inherit shadow))
  "Face for the time of a chat line."
  :group 'beeper-root)

(defface beeper-root-preview '((t :inherit font-lock-comment-face))
  "Face for the last-message preview of a chat line."
  :group 'beeper-root)

(defface beeper-root-button '((t :inherit button))
  "Face for an inactive account or view button."
  :group 'beeper-root)

(defface beeper-root-button-active '((t :inherit (bold highlight)))
  "Face for the active account or view button."
  :group 'beeper-root)

(defface beeper-root-account-trouble '((t :inherit warning))
  "Face for the state of an account that is not working.
It marks the state on the account's button and in the status line."
  :group 'beeper-root)

(defface beeper-root-status '((t :inherit font-lock-doc-face))
  "Face for the status line and notes in the chat list."
  :group 'beeper-root)

;;;; View predicates

(defun beeper-root--unread-p (chat)
  "Return non-nil if CHAT has unread messages or is marked unread."
  (or (> (beeper-chat-unread-count chat) 0)
      (beeper-chat-marked-unread-p chat)))

(defun beeper-root-inbox-p (chat)
  "Return non-nil if CHAT belongs in the Inbox view.
That is every chat neither archived nor low priority, and not a
message request unless `beeper-root-requests-in-inbox' is set."
  (and (not (beeper-chat-archived-p chat))
       (not (beeper-chat-low-priority-p chat))
       (or beeper-root-requests-in-inbox
           (not (beeper-chat-request-p chat)))))

(defun beeper-root-unread-p (chat)
  "Return non-nil if CHAT belongs in the Unread view.
That is an unread chat that is not archived, and not a message request
unless `beeper-root-requests-in-inbox' is set."
  (and (beeper-root--unread-p chat)
       (not (beeper-chat-archived-p chat))
       (or beeper-root-requests-in-inbox
           (not (beeper-chat-request-p chat)))))

(defun beeper-root-low-priority-p (chat)
  "Return non-nil if CHAT is low priority and not archived."
  (and (beeper-chat-low-priority-p chat)
       (not (beeper-chat-archived-p chat))))

(defun beeper-root-archive-p (chat)
  "Return non-nil if CHAT is archived."
  (beeper-chat-archived-p chat))

(defun beeper-root-request-p (chat)
  "Return non-nil if CHAT is a message request.
Only a patched server reports requests."
  (beeper-chat-request-p chat))

;;;; State

(defconst beeper-root--buffer-name "*Beeper*")

(defconst beeper-root--flush-delay 0.05
  "Seconds after a change before pending changes are drawn.")

(defconst beeper-root--rebuild-threshold 400
  "Pending changes above which a flush rebuilds the list instead.")

(defconst beeper-root--network-width 10
  "Most columns the network field of a chat line takes.")

(defvar-local beeper-root--ewoc nil)

(defvar-local beeper-root--nodes nil
  "Hash table of chat ID to ewoc node.")

(defvar-local beeper-root--dirty nil
  "Hash table of chat IDs changed since the last flush.")

(defvar-local beeper-root--timer nil)

(defvar-local beeper-root--account nil
  "ID of the account the user chose, or nil for All.")

(defvar-local beeper-root--view nil
  "Name of the view the user chose, or nil for the first.")

(defvar-local beeper-root--shown nil
  "What the list was last built for.
A list (ACCOUNT VIEW-NAME WIDTH DAY NAMES NETWORK-FIELDS DISPLAY), where
DISPLAY is as `beeper-root--display' returns.")

(defvar-local beeper-root--frame nil
  "The frame the list is drawn for, that of the window last showing it.
Nil until a window has shown it, when the selected frame stands in.")

(defvar-local beeper-root--effective-account nil
  "The account filtering the list: `beeper-root--account' if it exists.")

(defvar-local beeper-root--names nil
  "Alist of account ID to (NAME . HIDDEN) at the last flush.")

(defvar-local beeper-root--network-fields nil
  "The network field of each account's chat lines, at the last flush.
An alist of account ID to the field, a string carrying its width.")

(cl-defstruct (beeper-root--lines (:constructor beeper-root--lines-make)
                                  (:copier nil))
  "What chat lines are drawn for.
WIDTH is the column lines are cut at.  ACCOUNT, an account ID, leaves
the network field out, as when the list shows that account alone.
NETWORK-FIELDS is as `beeper-root--network-fields' returns.  TODAY and
WEEK are the starts of today and of the day six days before, in
seconds."
  width account network-fields today week)

(defvar-local beeper-root--lines nil
  "What the list's lines are drawn for, a `beeper-root--lines'.")

(defvar-local beeper-root--header nil
  "The header and footer strings last drawn, as a cons.")

(defvar-local beeper-root--list-anchor nil
  "Where point was in the list when a button command last left it.
An anchor from `beeper-root--anchor', for coming back to it.")

;;;; Accounts and views

(defun beeper-root--account-names ()
  "Return an alist of account ID to (NAME . HIDDEN), in the server's order.
Two accounts on one network are told apart by their user's name."
  (let* ((accounts (beeper-store-accounts))
         (networks (mapcar #'beeper-account-network accounts)))
    (mapcar
     (lambda (account)
       (let* ((id (beeper-account-id account))
              (custom (assoc id beeper-root-account-names))
              (network (or (beeper-account-network account) id))
              (user (beeper-account-user account)))
         (cons id
               (cons (or (cdr custom)
                         (if (and user (> (cl-count network networks
                                                    :test #'equal)
                                          1))
                             (format "%s (%s)" network (beeper-user-name user))
                           network))
                     (and custom (null (cdr custom)))))))
     accounts)))

(defun beeper-root--visible-accounts ()
  "Return the (ID . NAME) of every account with a button."
  (cl-loop for (id name . hidden) in beeper-root--names
           unless hidden collect (cons id name)))

(defun beeper-root--account-p (chat account)
  "Return non-nil if CHAT appears in the chat list of ACCOUNT, an account ID."
  (member account (beeper-store-chat-accounts chat)))

(defun beeper-root--label-p (chat label-id)
  "Return non-nil if CHAT carries the label LABEL-ID."
  (cl-some (lambda (label) (equal (alist-get 'id label) label-id))
           (beeper-chat-labels chat)))

(defun beeper-root--views ()
  "Return the views as a list of (NAME . PREDICATE), labels expanded."
  (cl-loop for entry in beeper-root-views
           if (eq entry 'labels)
           append (mapcar (lambda (label)
                            (let ((id (alist-get 'id label)))
                              (cons (or (alist-get 'name label) id)
                                    (lambda (chat)
                                      (beeper-root--label-p chat id)))))
                          (beeper-store-labels))
           else collect entry))

(defun beeper-root--active-view (views)
  "Return the active entry of VIEWS."
  (or (assoc beeper-root--view views) (car views)))

(defun beeper-root--compute-account ()
  "Return the account the list should show, or nil for All.
The chosen account stands while accounts are unknown."
  (and beeper-root--account
       (or (null beeper-root--names)
           (assoc beeper-root--account (beeper-root--visible-accounts)))
       beeper-root--account))

(defun beeper-root--account-label (id)
  "Return the name shown for account ID in chat lines."
  (or (cadr (assoc id beeper-root--names)) id))

(defun beeper-root--network-field-width (lines)
  "Return the width of the network fields of LINES, a `beeper-root--lines'."
  (let ((field (cdar (beeper-root--lines-network-fields lines))))
    (or (and field (get-text-property 0 'beeper-root-width field))
        beeper-root--network-width)))

(defun beeper-root--account-network (id)
  "Return (TYPE . NETWORK) of account ID: its bridge type and network name.
Either is nil when not known."
  (let ((account (beeper-store-account id)))
    (cons (and account (beeper-account-bridge-type account))
          (and account (beeper-account-network account)))))

(defun beeper-root--network-fields (names)
  "Return the network field of each account in NAMES, as an alist by ID.
NAMES is as `beeper-root--names'.  Where badges show, the field is the
network's name under its badge, then whatever else the account's name
says, such as its user; all fields are as wide as the widest, which
is at most `beeper-root--network-width'.  Otherwise the field is the
account's name, `beeper-root--network-width' wide.  Either way it is
in the network's color."
  (let* ((rows
          (cl-loop for (id name . _) in names
                   for pair = (beeper-root--account-network id)
                   for type = (car pair)
                   for network = (or (cdr pair) name)
                   for badge = (beeper-network-badge-image type network)
                   for rest = (cond ((not badge) nil)
                                    ((string-prefix-p network name)
                                     (substring name (length network)))
                                    (t (concat " " name)))
                   collect (list id name type network badge rest)))
         (columns (beeper-network-badge-columns))
         (width (if (cl-some (lambda (row) (nth 4 row)) rows)
                    (min beeper-root--network-width
                         (+ columns
                            (cl-loop for row in rows
                                     maximize (string-width (or (nth 5 row) "")))))
                  beeper-root--network-width)))
    (cl-loop
     for (id name type network badge rest) in rows
     collect
     (cons id
           (propertize
            (if badge
                (concat (propertize network 'display badge
                                    'face 'beeper-root-network)
                        (beeper-network-propertize
                         (beeper-root--pad rest (max 0 (- width columns)))
                         type 'beeper-root-network))
              (beeper-network-propertize (beeper-root--pad name width)
                                         type 'beeper-root-network))
            'beeper-root-width width)))))

;;;; Chat lines

(defun beeper-root--day-start (offset)
  "Return the start of the day OFFSET days from today, in seconds."
  (let ((time (decode-time)))
    (setf (decoded-time-second time) 0
          (decoded-time-minute time) 0
          (decoded-time-hour time) 0
          (decoded-time-day time) (+ (decoded-time-day time) offset)
          (decoded-time-dst time) -1)
    (float-time (encode-time time))))

(defun beeper-root--format-time (time lines)
  "Format TIME, in seconds, for LINES, a `beeper-root--lines'.
That is a clock time today, a weekday this week, else a date."
  (format-time-string (cond ((>= time (beeper-root--lines-today lines)) "%H:%M")
                            ((>= time (beeper-root--lines-week lines)) "%a")
                            (t "%Y-%m-%d"))
                      time))

(defun beeper-root--make-lines (width account names)
  "Return a `beeper-root--lines' for WIDTH, ACCOUNT and today.
NAMES is as `beeper-root--account-names' returns."
  (beeper-root--lines-make
   :width width :account account
   :network-fields (beeper-root--network-fields names)
   :today (beeper-root--day-start 0) :week (beeper-root--day-start -6)))

(defun beeper-root--first-name (name)
  "Return the first word of NAME, or all of NAME if it has no letters.
A name without letters is a phone number, whose first word means
nothing."
  (if (string-match-p "[[:alpha:]]" name)
      (car (split-string name))
    name))

(defun beeper-root--preview-sender (chat msg)
  "Return the name to put before MSG in CHAT's preview, or nil.
That is the sender's first name in a group, as Beeper Desktop shows
it; in a direct chat, only a network bot is named, as its messages are
not the other person's."
  (let* ((id (beeper-msg-sender-id msg))
         (user (cl-find id (beeper-chat-participants chat)
                        :key #'beeper-user-id :test #'equal)))
    (when (or (eq (beeper-chat-type chat) 'group)
              (and user (beeper-user-bot-p user)))
      (beeper-root--first-name
       (beeper-html-one-line (or (and user (beeper-user-name user))
                                  (beeper-msg-sender-name msg)
                                  id
                                  "?"))))))

(defun beeper-root-preview-parts (chat)
  "Return the parts of CHAT's line that tell its last message, or nil.
That is a plist: `:sender', the name put before it, \"You\" for your
own, or nil; `:label', a description of it, as \"Photo\", or nil;
`:text', its text on one line, or nil; and `:sentence', non-nil when
the sender begins TEXT as a sentence, as a reaction's \"You liked
...\".  See `beeper-msg-summary-parts'."
  (when-let* ((msg (beeper-chat-preview chat)))
    (cl-flet ((sender ()
                (if (beeper-msg-sender-p msg) "You"
                  (beeper-root--preview-sender chat msg))))
      (if (equal (beeper-msg-type msg) "REACTION")
          ;; One taken back shows nothing until the message before it
          ;; is fetched.
          (unless (beeper-msg-deleted-p msg)
            (list :sender (sender)
                  :text (beeper-msg-reaction-summary msg nil chat)
                  :sentence t))
        (when-let* ((parts (beeper-msg-summary-parts msg)))
          (list :sender (sender) :label (car parts) :text (cdr parts)))))))

(defun beeper-root--preview (chat typing)
  "Return the preview field of CHAT; TYPING non-nil if someone types."
  (if typing
      (propertize "typing…" 'face 'beeper-root-preview)
    (when-let* ((parts (beeper-root-preview-parts chat)))
      (let* ((label (plist-get parts :label))
             (text (plist-get parts :text))
             (sender (plist-get parts :sender))
             (body (if label
                       (concat "[" label "]" (and text (concat " " text)))
                     text)))
        (if sender
            (beeper-root--put (concat sender
                                      (if (plist-get parts :sentence) " " ": ")
                                      body)
                              'face 'beeper-root-preview)
          ;; BODY may be the message's own text.
          (propertize body 'face 'beeper-root-preview))))))

(defun beeper-root--markers (chat typing)
  "Return the markers field of CHAT, or nil; TYPING as for the preview."
  (let ((markers (concat
                  (and (beeper-chat-pinned-p chat)
                       (plist-get beeper-root-markers :pinned))
                  (and (beeper-chat-muted-p chat)
                       (plist-get beeper-root-markers :muted))
                  (and (> (beeper-chat-unread-mentions chat) 0)
                       (plist-get beeper-root-markers :mention))
                  (and (beeper-chat-draft chat)
                       (not (string-empty-p (beeper-chat-draft chat)))
                       (plist-get beeper-root-markers :draft))
                  (and typing (plist-get beeper-root-markers :typing)))))
    (unless (string-empty-p markers)
      (beeper-root--put markers 'face 'beeper-root-markers))))

(defun beeper-root--put (string &rest properties)
  "Put PROPERTIES on all of STRING, a fresh one, and return it.
Unlike `propertize', this makes no copy: a chat line is made of
several such strings, and the copies were most of what drawing the
list allocated."
  (add-text-properties 0 (length string) properties string)
  string)

(defun beeper-root--pad (text width)
  "Truncate or pad TEXT to WIDTH columns, recording WIDTH on it.
The recorded width is what `beeper-root--join-parts' lays out by, as
`string-width' may count the padded text otherwise.  The result is a
fresh string."
  ;; `truncate-string-to-width' always returns a fresh string.
  (beeper-root--put (truncate-string-to-width text width nil ?\s "…")
                    'beeper-root-width width))

(defun beeper-root--chat-kind (chat)
  "Return CHAT's kind for `beeper-root-brackets'."
  (cond ((beeper-chat-merged-p chat) 'merged)
        ((or (beeper-chat-read-only-p chat) (beeper-chat-exited-p chat))
         'read-only)
        ((eq (beeper-chat-type chat) 'group) 'group)
        (t 'single)))

(defun beeper-root--title (chat)
  "Return the title field of CHAT, in the brackets for its kind.
The brackets of a chat with an open buffer are emphasized."
  (let* ((title (beeper-html-one-line (or (beeper-chat-title chat) "")))
         (face (if (beeper-root--unread-p chat)
                   'beeper-root-title-unread
                 'beeper-root-title))
         (brackets (cdr (assq (beeper-root--chat-kind chat)
                              beeper-root-brackets)))
         (open (or (car brackets) ""))
         (close (or (cadr brackets) ""))
         (bracket-face (if (beeper-store-chat-buffer (beeper-chat-id chat))
                           (list 'beeper-root-brackets-open face)
                         face))
         (width (- beeper-root-title-width
                   (string-width open) (string-width close)))
         (field (concat open
                        (if (> beeper-root-title-width 0)
                            (truncate-string-to-width
                             title (max width 1) nil nil "…")
                          title)
                        close)))
    (put-text-property 0 (length field) 'face face field)
    (unless (eq bracket-face face)
      (put-text-property 0 (length open) 'face bracket-face field)
      (put-text-property (- (length field) (length close)) (length field)
                         'face bracket-face field))
    (if (> beeper-root-title-width 0)
        (beeper-root--pad field beeper-root-title-width)
      field)))

(defun beeper-root--field (field chat typing lines)
  "Return the string for FIELD of CHAT, or nil to omit it.
TYPING is non-nil when someone is typing in CHAT.  LINES is what the
line is drawn for, a `beeper-root--lines'."
  (pcase field
    ('unread
     (let ((n (beeper-chat-unread-count chat)))
       (beeper-root--put (cond ((zerop n) (make-string 4 ?\s))
                               ((> n 999) (copy-sequence "999+"))
                               (t (format "%4d" n)))
                         'face 'beeper-root-unread 'beeper-root-width 4)))
    ('title (beeper-root--title chat))
    ('network
     (unless (beeper-root--lines-account lines)
       (or (cdr (assoc (beeper-chat-account-id chat)
                       (beeper-root--lines-network-fields lines)))
           (beeper-root--put (beeper-root--pad (or (beeper-chat-network chat) "")
                                               (beeper-root--network-field-width lines))
                             'face 'beeper-root-network))))
    ('avatar
     (when (and beeper-root-show-avatars (beeper-image-available-p))
       (let ((image (beeper-image-chat-avatar chat 1)))
         (and image (beeper-image-avatar-string image 1 0)))))
    ('markers (beeper-root--markers chat typing))
    ('time
     (let ((time (beeper-chat-last-activity chat)))
       (when (and time (> time 0))
         (beeper-root--put (beeper-root--format-time time lines)
                           'face 'beeper-root-time))))
    ('preview (beeper-root--preview chat typing))
    (_ nil)))

(defvar beeper-root--separators (make-hash-table)
  "The space before a field, by the column the field starts at.
The same few strings serve every line.")

(defun beeper-root--separator (column)
  "Return a space reaching to COLUMN; see `beeper-root--join-parts'.
COLUMN counts characters of the buffer's own font: a plain number
would count the frame's, which text scaling leaves as it was, and the
fields would run together."
  (or (gethash column beeper-root--separators)
      (puthash column (propertize " " 'display
                                  `(space :align-to (,column . width)))
               beeper-root--separators)))

(defun beeper-root--join-parts (fields width)
  "Return FIELDS joined with spaces, as a list of the strings to join.
Each field starts at the column it is due.  A field of fixed width
carries it in the `beeper-root-width' property.  Padding counts emoji
joined into one glyph part by part, while a graphical frame draws
them as one, so the space before a field stretches to its column
instead of being one column wide.

The line is cut at WIDTH columns, counted as the fields are laid out:
a field of fixed width may show narrower than its text, as a network
under its badge does."
  (let ((column 0) parts)
    (catch 'full
      (dolist (field fields)
        (when parts
          (cl-incf column)
          (push (beeper-root--separator column) parts))
        (let ((columns (or (get-text-property 0 'beeper-root-width field)
                           (string-width field))))
          (when (> (+ column columns) width)
            (push (truncate-string-to-width field (max 0 (- width column))
                                            nil nil "…")
                  parts)
            (throw 'full nil))
          (push field parts)
          (cl-incf column columns))))
    (nreverse parts)))

(defun beeper-root--line-parts (chat lines)
  "Return the parts of the line for CHAT, without its newline.
LINES is what it is drawn for, a `beeper-root--lines'.  The parts are
strings, some shared: they are to be joined, not changed."
  (let ((typing (beeper-store-typing (beeper-chat-id chat))))
    (beeper-root--join-parts
     (delq nil (mapcar (lambda (field)
                         (beeper-root--field field chat typing lines))
                       beeper-root-line-format))
     (beeper-root--lines-width lines))))

(defun beeper-root--line (chat lines)
  "Return the line for CHAT, newline included, carrying the chat.
LINES is what it is drawn for, a `beeper-root--lines'."
  (let ((line (apply #'concat (nconc (beeper-root--line-parts chat lines)
                                     (list "\n")))))
    (put-text-property 0 (length line) 'beeper-chat chat line)
    line))

(defun beeper-root--print (chat)
  "Insert the line for CHAT; the ewoc's printer.
One string goes in, not its parts one by one: each insertion goes over
every marker in the buffer, and the list has one per chat."
  (insert (beeper-root--line chat beeper-root--lines)))

;;;; Header

(defun beeper-root--trouble ()
  "Return the accounts in trouble, as a button to the account list, or \"\".
One account is named with its state; more are counted."
  (let ((accounts (beeper-store-troubled-accounts)))
    (if (null accounts)
        ""
      (concat
       (propertize " · " 'face 'beeper-root-status)
       (make-text-button
        (if (cdr accounts)
            (format "%d accounts need attention" (length accounts))
          (format "%s %s" (beeper-root--account-label
                           (beeper-account-id (car accounts)))
                  (beeper-store-account-status-words (car accounts))))
        nil
        'face 'beeper-root-account-trouble
        'action (lambda (_)
                  (require 'beeper-accounts)
                  (beeper-accounts))
        'follow-link t
        'help-echo
        (concat (mapconcat
                 (lambda (account)
                   (let ((text (beeper-account-status-text account)))
                     (concat (beeper-root--account-label
                              (beeper-account-id account))
                             ": " (beeper-store-account-status-words account)
                             (if (and text (not (string-empty-p text)))
                                 (concat ". " text)
                               ""))))
                 accounts "\n")
                "\nRET: show the accounts"))))))

(defun beeper-root--status-line ()
  "Return the status line: connection state, profile, loading.
When the connection is ready, accounts in trouble follow its state."
  (concat
   (propertize (pcase beeper-connection-state
                 ('connecting "Connecting")
                 ('ready "Connected")
                 ('reconnecting "Reconnecting")
                 ('server-not-running "Server not running")
                 ('needs-login (substitute-command-keys
                                "Server needs login: \\[beeper-setup] signs in"))
                 ('unauthorized "Access token refused")
                 (_ "Not connected"))
               'face 'beeper-root-status)
   (if (eq beeper-connection-state 'ready)
       (beeper-root--trouble)
     "")
   (propertize
    (concat " · Profile: " (beeper-api-profile-name)
            (cond ((null beeper-store-loading) "")
                  ((zerop beeper-store-loading) " · Loading chats")
                  (t (format " · Loading chats, %d so far"
                             beeper-store-loading))))
    'face 'beeper-root-status)))

(defun beeper-root--button (name count select active &optional network note)
  "Return a button labelled NAME with COUNT, selecting SELECT.
ACTIVE non-nil marks the active button of its row.  NETWORK, for an
account's button, is (TYPE . NAME) of the account's network: NAME is
then in the network's color, after the network's badge.  NOTE, for an
account that is not working, is its state in words, shown last."
  (let* ((count-text (if (> count 0) (format " %d" count) ""))
         (button (make-text-button
                  (format "[%s%s%s]" name count-text
                          (if note (concat " · " note) ""))
                  nil
                  'face (if active 'beeper-root-button-active 'beeper-root-button)
                  'action #'beeper-root--push-button
                  'follow-link t
                  'help-echo (if note
                                 (format "Show %s (%s)" name note)
                               (format "Show %s" name))
                  'beeper-root-select select
                  'beeper-active active))
         (color (and network (beeper-network-face (car network))))
         (badge (and network
                     (beeper-network-badge (car network) (cdr network)))))
    (when color
      (add-face-text-property 1 (1+ (length name)) color nil button))
    (when note
      (add-face-text-property (- (length button) 1 (length note))
                              (1- (length button))
                              'beeper-root-account-trouble nil button))
    (if badge (concat badge " " button) button)))

(defun beeper-root--row (buttons)
  "Return BUTTONS joined into lines no wider than `fill-column'."
  (let ((column 0) (parts nil))
    (dolist (button buttons)
      (let ((width (string-width button)))
        (cond ((zerop column))
              ((> (+ column 1 width) fill-column)
               (push "\n" parts)
               (setq column 0))
              (t (push " " parts)
                 (cl-incf column)))
        (push button parts)
        (cl-incf column width)))
    (apply #'concat (nreverse parts))))

(defun beeper-root--counts (views view)
  "Count unread chats for the buttons, in one pass over the store.
VIEWS is the expanded view list and VIEW the active entry.  Return
\(ACCOUNTS . VIEW-COUNTS): ACCOUNTS is a hash table of account ID, and
t for All, to the unread chats in VIEW; VIEW-COUNTS is a vector of the
unread chats in each of VIEWS for the active account."
  (let ((accounts (make-hash-table :test #'equal))
        (counts (make-vector (length views) 0))
        (account beeper-root--effective-account)
        (pred (cdr view)))
    (dolist (chat (beeper-store-listed-chats))
      (when (beeper-root--unread-p chat)
        (when (funcall pred chat)
          (cl-incf (gethash t accounts 0))
          (dolist (id (beeper-store-chat-accounts chat))
            (cl-incf (gethash id accounts 0))))
        (when (or (null account) (beeper-root--account-p chat account))
          (cl-loop for (_ . p) in views
                   for i from 0
                   when (funcall p chat) do (cl-incf (aref counts i))))))
    (cons accounts counts)))

(defun beeper-root--header-strings (views view)
  "Return (HEADER . FOOTER) for the ewoc, given VIEWS and the active VIEW."
  (let* ((counts (beeper-root--counts views view))
         (accounts (car counts))
         (account beeper-root--effective-account)
         (header
          (concat
           (beeper-root--status-line) "\n"
           (beeper-root--row
            (cons (beeper-root--button "All" (gethash t accounts 0)
                                       '(account) (null account))
                  (cl-loop for (id . name) in (beeper-root--visible-accounts)
                           for (type . network) = (beeper-root--account-network id)
                           collect (beeper-root--button
                                    name (gethash id accounts 0)
                                    (cons 'account id) (equal id account)
                                    (cons type (or network name))
                                    (beeper-store-account-note
                                     (beeper-store-account id))))))
           "\n"
           (beeper-root--row
            (cl-loop for (name . _) in views
                     for i from 0
                     collect (beeper-root--button
                              name (aref (cdr counts) i)
                              (cons 'view name) (equal (car view) name))))
           "\n\n"))
         (footer
          (cond ((and (eq (cdr view) 'beeper-root-request-p)
                      beeper-connection-state
                      (not (beeper-store-patched-p)))
                 "Message requests need the beeper.el server patch.\n")
                ((and (null (ewoc-nth beeper-root--ewoc 0))
                      (not beeper-store-loading))
                 "No chats.\n")
                (t ""))))
    (cons header (propertize footer 'face 'beeper-root-status))))

(defun beeper-root--update-header (views view)
  "Redraw the header, footer and header line for VIEWS and active VIEW."
  (let ((strings (beeper-root--header-strings views view)))
    (unless (and beeper-root--header
                 (equal-including-properties strings beeper-root--header))
      (setq beeper-root--header strings)
      (ewoc-set-hf beeper-root--ewoc (car strings) (cdr strings))))
  (setq header-line-format
        (string-replace
         "%" "%%"
         (format "%s · %s"
                 (if beeper-root--effective-account
                     (beeper-root--account-label beeper-root--effective-account)
                   "All")
                 (car view)))))

;;;; Point

(defun beeper-root--anchor (pos)
  "Return what is at POS, for finding it again after a redraw."
  (save-excursion
    (goto-char pos)
    (let ((chat (get-text-property pos 'beeper-chat)))
      (list (and chat (beeper-chat-id chat))
            (get-text-property pos 'beeper-root-select)
            (line-number-at-pos)
            (current-column)))))

(defun beeper-root--anchor-position (anchor)
  "Return the position of ANCHOR from `beeper-root--anchor'."
  (pcase-let ((`(,id ,select ,line ,column) anchor))
    (save-excursion
      (let ((node (and id (gethash id beeper-root--nodes)))
            (match nil))
        (cond (node (goto-char (ewoc-location node))
                    (move-to-column column))
              ((and select
                    (progn (goto-char (point-min))
                           (setq match (text-property-search-forward
                                        'beeper-root-select select #'equal))))
               (goto-char (prop-match-beginning match)))
              (t (goto-char (point-min))
                 (forward-line (1- line))
                 (move-to-column column))))
      (point))))

;;;; Drawing

(defun beeper-root--matcher (view)
  "Return a predicate for chats in VIEW and the active account.
Members of merged chats match nothing: their merged chat stands for
them."
  (let ((account beeper-root--effective-account)
        (pred (cdr view)))
    (lambda (chat)
      (and (beeper-store-listed-p chat)
           (or (null account) (beeper-root--account-p chat account))
           (funcall pred chat)))))

(defun beeper-root--rebuild (view)
  "Rebuild the list from the store for VIEW."
  (let ((inhibit-read-only t)
        (match (beeper-root--matcher view)))
    (erase-buffer)
    (clrhash beeper-root--nodes)
    (clrhash beeper-root--dirty)
    (setq beeper-root--header nil
          beeper-root--ewoc (ewoc-create #'beeper-root--print nil nil t))
    (dolist (chat (sort (cl-remove-if-not match (beeper-store-chats))
                        #'beeper-chat-order<))
      (puthash (beeper-chat-id chat)
               (ewoc-enter-last beeper-root--ewoc chat)
               beeper-root--nodes))))

(defun beeper-root--insert (chat)
  "Insert CHAT at its place in the list and return its node.
New activity puts a chat just below the pinned ones, so the walk from
the top is short in the common case."
  (let ((ewoc beeper-root--ewoc)
        (last (ewoc-nth beeper-root--ewoc -1)))
    (if (or (null last) (beeper-chat-order< (ewoc-data last) chat))
        (ewoc-enter-last ewoc chat)
      (let ((node (ewoc-nth ewoc 0)))
        (while (not (beeper-chat-order< chat (ewoc-data node)))
          (setq node (ewoc-next ewoc node)))
        (ewoc-enter-before ewoc node chat)))))

(defun beeper-root--apply-dirty (view)
  "Update the nodes of the chats in `beeper-root--dirty' for VIEW."
  (let ((match (beeper-root--matcher view))
        (ewoc beeper-root--ewoc)
        (nodes beeper-root--nodes))
    (maphash
     (lambda (id _)
       (let* ((chat (beeper-store-chat id))
              (node (gethash id nodes))
              (show (and chat (funcall match chat))))
         (cond ((not (or node show)))
               ((not show)
                (ewoc-delete ewoc node)
                (remhash id nodes))
               ((and node (equal (beeper-chat-order (ewoc-data node))
                                 (beeper-chat-order chat)))
                (ewoc-set-data node chat)
                (ewoc-invalidate ewoc node))
               (t
                (when node (ewoc-delete ewoc node))
                (puthash id (beeper-root--insert chat) nodes)))))
     beeper-root--dirty)
    (clrhash beeper-root--dirty)))

(defun beeper-root--display ()
  "Return what of the selected frame chat lines depend on.
That is whether it shows images and the size of the buffer's
characters, which avatars and badges are drawn for: those of its
font, scaled with the text, not the frame's."
  (list (beeper-image-available-p) (default-font-width) (default-font-height)))

(defun beeper-root--draw-frame ()
  "Return the frame to draw the current root buffer for.
That is `beeper-root--frame' while it lives, else the selected one."
  (if (frame-live-p beeper-root--frame) beeper-root--frame (selected-frame)))

(defun beeper-root--flush ()
  "Bring the current root buffer up to date with the store.
Rebuild the list when what it was built for changed or too many chats
did, otherwise redraw only the changed chats; then redraw the header.
The list is drawn with the frame it is for selected, as whether lines
have pictures depends on the selected frame; see
`beeper-root--draw-frame'."
  (let ((buffer (current-buffer))
        (frame (beeper-root--draw-frame)))
    (with-selected-frame frame
      (with-current-buffer buffer
        (beeper-root--flush-here)))))

(defun beeper-root--flush-here ()
  "Bring the current root buffer up to date, for the selected frame.
See `beeper-root--flush'."
  (let* ((inhibit-read-only t)
         (saved (beeper-view-save-positions #'beeper-root--anchor))
         (rebuild nil)
         (views (progn (setq beeper-root--names (beeper-root--account-names)
                             beeper-root--network-fields
                             (beeper-root--network-fields beeper-root--names))
                       (beeper-root--views)))
         (view (beeper-root--active-view views))
         (shown (list (beeper-root--compute-account) (car view)
                      beeper-view-width (beeper-root--day-start 0)
                      beeper-root--names beeper-root--network-fields
                      (beeper-root--display))))
    (unless (equal shown beeper-root--shown)
      (setq rebuild t
            beeper-root--shown shown
            beeper-root--effective-account (nth 0 shown)
            beeper-root--lines (beeper-root--lines-make
                                :width (nth 2 shown) :account (nth 0 shown)
                                :network-fields beeper-root--network-fields
                                :today (nth 3 shown)
                                :week (beeper-root--day-start -6))))
    (when (or (null beeper-root--ewoc)
              (> (hash-table-count beeper-root--dirty)
                 beeper-root--rebuild-threshold))
      (setq rebuild t))
    (if rebuild
        (beeper-root--rebuild view)
      (beeper-root--apply-dirty view))
    (beeper-root--update-header views view)
    (beeper-view-restore-positions saved #'beeper-root--anchor-position
                                   (not rebuild))
    (restore-buffer-modified-p nil)))

(defun beeper-root--on-timer (buffer)
  "Flush BUFFER, shown or not."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq beeper-root--timer nil)
      (beeper-root--flush))))

(defun beeper-root--schedule ()
  "Arrange for the current root buffer to be flushed in a moment."
  (unless beeper-root--timer
    (setq beeper-root--timer
          (run-at-time beeper-root--flush-delay nil
                       #'beeper-root--on-timer (current-buffer)))))

(defun beeper-root--on-window-change (window)
  "Draw the root buffer for WINDOW if drawn for another one.
That is a window of another width or frame, which the list takes as
its own, or another day: a list in no window may not have changed
since yesterday.  Run when WINDOW comes to show the buffer, or
changes size."
  (with-current-buffer (window-buffer window)
    (let* ((frame (window-frame window))
           (stale (not (and (eq frame beeper-root--frame)
                            (eql (nth 3 beeper-root--shown)
                                 (beeper-root--day-start 0))))))
      (setq beeper-root--frame frame)
      ;; A refit for another width flushes already.
      (when (and (not (beeper-view-refit)) stale)
        (beeper-root--flush)))))

;;;; Store hooks

(defun beeper-root--live-buffer ()
  "Return the root buffer if it exists."
  (let ((buffer (get-buffer beeper-root--buffer-name)))
    (and buffer
         (eq (buffer-local-value 'major-mode buffer) 'beeper-root-mode)
         buffer)))

(defun beeper-root--note-chat (chat-id)
  "Record that CHAT-ID changed and schedule a flush."
  (when-let* ((buffer (beeper-root--live-buffer)))
    (with-current-buffer buffer
      (puthash chat-id t beeper-root--dirty)
      (beeper-root--schedule))))

(defun beeper-root--on-chat-updated (old new)
  "Note the chat that changed from OLD to NEW, and the chats it concerns.
See `beeper-store-related-chat-ids'."
  (dolist (changed (beeper-store-related-chat-ids old new))
    (beeper-root--note-chat changed)))

(defun beeper-root--on-typing (chat-id _ids)
  "Note that typing changed in CHAT-ID."
  (beeper-root--note-chat chat-id))

(defun beeper-root--on-state (&rest _)
  "Schedule a flush, which redraws the header."
  (when-let* ((buffer (beeper-root--live-buffer)))
    (with-current-buffer buffer (beeper-root--schedule))))

(defconst beeper-root--hooks
  '((beeper-chat-updated-functions . beeper-root--on-chat-updated)
    (beeper-typing-functions . beeper-root--on-typing)
    (beeper-store-chat-buffer-functions . beeper-root--note-chat)
    (beeper-connection-state-functions . beeper-root--on-state)
    (beeper-store-accounts-hook . beeper-root--on-state)
    (beeper-store-loading-hook . beeper-root--on-state)))

(defun beeper-root--teardown ()
  "Stop listening to the store, on a kill or a change of mode."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-root--teardown t)
  (when (timerp beeper-root--timer)
    (cancel-timer beeper-root--timer))
  (pcase-dolist (`(,hook . ,fn) beeper-root--hooks)
    (remove-hook hook fn)))

;;;; Commands

(defun beeper-chat-at-point (&optional pos)
  "Return the `beeper-chat' on the line at POS, or at point.
In a chat buffer, return that buffer's chat."
  (or (get-text-property (or pos (point)) 'beeper-chat)
      (and (derived-mode-p 'beeper-chat-mode) (beeper-chat-buffer-chat))))

(defun beeper-root--move (n)
  "Move point N chat lines forward, or backward if N is negative."
  (let ((dir (if (< n 0) -1 1))
        (count (abs n))
        (pos (point))
        (found t))
    (save-excursion
      (while (and (> count 0) found)
        (setq found nil)
        (while (and (not found) (zerop (forward-line dir)) (not (eobp)))
          (when (get-text-property (point) 'beeper-chat)
            (setq found (point) pos found)))
        (cl-decf count)))
    (if (= pos (point))
        (beeper-report 'move 'none "No more chats")
      (goto-char pos))))

(defun beeper-root-next-chat (&optional n)
  "Move to the next chat line, or the Nth next."
  (interactive "p" beeper-root-mode)
  (beeper-root--move (or n 1)))

(defun beeper-root-previous-chat (&optional n)
  "Move to the previous chat line, or the Nth previous."
  (interactive "p" beeper-root-mode)
  (beeper-root--move (- (or n 1))))

(defun beeper-root--goto-node (n)
  "Move point to the Nth chat line; -1 is the last."
  (let ((node (ewoc-nth beeper-root--ewoc n)))
    (unless node (user-error "No chats"))
    (goto-char (ewoc-location node))))

(defun beeper-root-first-chat ()
  "Move to the first chat line."
  (interactive nil beeper-root-mode)
  (beeper-root--goto-node 0))

(defun beeper-root-last-chat ()
  "Move to the last chat line."
  (interactive nil beeper-root-mode)
  (beeper-root--goto-node -1))

(defun beeper-root--list-start ()
  "Return the start of the list's first line, or nil if it is empty."
  (let ((first (and beeper-root--ewoc (ewoc-nth beeper-root--ewoc 0))))
    (and first (ewoc-location first))))

(defun beeper-root--stops (list)
  "Return the positions the button commands stop at, in order.
They are the start of every button and LIST, the start of the list."
  (let ((stops (and list (list list)))
        (pos (point-min))
        button)
    (while (setq button (next-button pos (= pos (point-min))))
      (setq pos (button-start button))
      (push pos stops))
    (delete-dups (sort stops #'<))))

(defun beeper-root--list-position (list)
  "Return where to come back to the list starting at LIST.
That is the line `beeper-root--list-anchor' names if it is still
shown, otherwise LIST."
  (let* ((id (car beeper-root--list-anchor))
         (node (and id (gethash id beeper-root--nodes))))
    (if node (ewoc-location node) list)))

(defun beeper-root--step (n)
  "Move point to the Nth next stop, or Nth previous if N is negative.
The stops are the buttons and the list as a whole, which is entered
at the line it was last left from; past either end, start again from
the other."
  (let* ((list (beeper-root--list-start))
         (stops (or (beeper-root--stops list)
                    (user-error "Nothing to move to")))
         (button (button-at (point)))
         (here (cond (button (button-start button))
                     ((and list (>= (point) list)) list)
                     (t (point))))
         (target here))
    (dotimes (_ (abs n))
      (setq target
            (if (> n 0)
                (or (cl-find-if (lambda (s) (> s target)) stops)
                    (car stops))
              (or (cl-find-if (lambda (s) (< s target)) stops :from-end t)
                  (car (last stops))))))
    (when (and (eql here list) (not button))
      (setq beeper-root--list-anchor (beeper-root--anchor (point))))
    (goto-char (if (eql target list)
                   (beeper-root--list-position list)
                 target))))

(defun beeper-root-forward-button (&optional n)
  "Move to the next button, or to the list after the last header button.
With N, move N times; the list counts once, however long it is.
Coming back to the list returns to the line point left it from."
  (interactive "p" beeper-root-mode)
  (beeper-root--step (or n 1)))

(defun beeper-root-backward-button (&optional n)
  "Move to the previous button, or to the list before the first one.
With N, move N times; the list counts once, however long it is.
Coming back to the list returns to the line point left it from."
  (interactive "p" beeper-root-mode)
  (beeper-root--step (- (or n 1))))

(defun beeper-root--jump-unread-p (node)
  "Return non-nil if `beeper-root-next-unread-chat' should stop at NODE.
That is a chat that is unread and not muted."
  (let ((chat (ewoc-data node)))
    (and (beeper-root--unread-p chat)
         (not (beeper-chat-muted-p chat)))))

(defun beeper-root--find-node (node pred)
  "Return NODE or the first node after it that satisfies PRED."
  (while (and node (not (funcall pred node)))
    (setq node (ewoc-next beeper-root--ewoc node)))
  node)

(defun beeper-root-next-unread-chat ()
  "Move to the next unread chat that is not muted.
After the last one, start again from the top."
  (interactive nil beeper-root-mode)
  (let* ((ewoc beeper-root--ewoc)
         (current (and (beeper-chat-at-point) (ewoc-locate ewoc)))
         (start (if current
                    (ewoc-next ewoc current)
                  (beeper-root--find-node
                   (ewoc-nth ewoc 0)
                   (lambda (node) (< (point) (ewoc-location node))))))
         (found (beeper-root--find-node start #'beeper-root--jump-unread-p))
         (wrapped nil))
    (unless found
      (setq found (beeper-root--find-node (ewoc-nth ewoc 0)
                                          #'beeper-root--jump-unread-p)
            wrapped t))
    (unless found (user-error "No unread chats"))
    (goto-char (ewoc-location found))
    (when wrapped
      (if (eq found current)
          (beeper-report 'jump 'none "No other unread chats"
                         :chat (ewoc-data found))
        (beeper-report 'jump 'done "Wrapped"
                       :chat (ewoc-data found))))))

(defun beeper-root-open-chat (chat)
  "Open CHAT, by default the chat at point."
  (interactive (list (or (beeper-chat-at-point) (user-error "No chat here")))
               beeper-root-mode)
  (beeper-chat-open (beeper-chat-id chat)))

(defun beeper-root-choose-account (account-id)
  "Show the chats of ACCOUNT-ID, or of every account if it is nil."
  (interactive
   (let* ((choices (cons '("All") (mapcar (lambda (cell)
                                            (cons (cdr cell) (car cell)))
                                          (beeper-root--visible-accounts))))
          (name (completing-read "Account: " choices nil t)))
     (list (cdr (assoc name choices))))
   beeper-root-mode)
  (setq beeper-root--account account-id)
  (beeper-root--flush))

(defun beeper-root-choose-view (name)
  "Show the view called NAME."
  (interactive (list (completing-read "View: " (beeper-root--views) nil t))
               beeper-root-mode)
  (setq beeper-root--view name)
  (beeper-root--flush))

(defun beeper-root--push-button (button)
  "Activate the account or view BUTTON."
  (pcase (button-get button 'beeper-root-select)
    (`(account . ,id) (beeper-root-choose-account id))
    (`(view . ,name) (beeper-root-choose-view name))))

(defun beeper-root-refresh ()
  "Redraw the chat list, connecting first if not connected."
  (interactive nil beeper-root-mode)
  (unless beeper-connection-state
    (beeper-store-connect))
  (setq beeper-root--shown nil)
  (beeper-root--flush))

(transient-define-prefix beeper-root-menu ()
  "Commands of the Beeper chat list."
  [["Chat"
    ("RET" "Open" beeper-root-open-chat)
    ("n" "Next" beeper-root-next-chat)
    ("p" "Previous" beeper-root-previous-chat)
    ("M-g <" "First" beeper-root-first-chat)
    ("M-g >" "Last" beeper-root-last-chat)
    ("M-g u" "Next unread" beeper-root-next-unread-chat)]
   ["Show"
    ("a" "Account" beeper-root-choose-account)
    ("v" "View" beeper-root-choose-view)]
   ["Search"
    ("s" "Chats and messages" beeper-search)
    ("S" "Messages" beeper-search-messages)]
   ["Change chat"
    ("i" "Info" beeper-chat-info)
    ("P" "Pin" beeper-chat-toggle-pin)
    ("M" "Mute" beeper-chat-toggle-mute)
    ("A" "Archive" beeper-chat-toggle-archive)
    ("L" "Low priority" beeper-chat-toggle-low-priority)
    ("r" "Read or unread" beeper-chat-toggle-read)
    ("=" "Merge with other chats" beeper-chat-merge)
    ("K" "Delete" beeper-chat-delete)]
   ["Message request (m)"
    ("m a" "Accept" beeper-chat-accept-request)
    ("m d" "Decline" beeper-chat-decline-request)
    ("m b" "Block" beeper-chat-block)
    ("m r" "Report spam and block" beeper-chat-report-spam)]
   ["Go"
    ("j" "Switch to chat" beeper-chat-switch)
    ("N" "New direct chat" beeper-start-chat)]
   ["Buffer"
    ("g" "Refresh" beeper-root-refresh)
    ("q" "Quit" quit-window)]])

(defvar-keymap beeper-root-chat-map
  :doc "Keys acting on the chat at point.
The chat list has them, and every buffer whose lines carry their chat
as the chat list's do, such as the search results."
  "i" #'beeper-chat-info
  "P" #'beeper-chat-toggle-pin
  "^" #'beeper-chat-toggle-pin
  "M" #'beeper-chat-toggle-mute
  "A" #'beeper-chat-toggle-archive
  "L" #'beeper-chat-toggle-low-priority
  "r" #'beeper-chat-toggle-read
  "K" #'beeper-chat-delete
  "m a" #'beeper-chat-accept-request
  "m d" #'beeper-chat-decline-request
  "m b" #'beeper-chat-block
  "m r" #'beeper-chat-report-spam)

(defvar-keymap beeper-root-mode-map
  :doc "Keymap for `beeper-root-mode'."
  :parent (make-composed-keymap beeper-root-chat-map special-mode-map)
  "TAB" #'beeper-root-forward-button
  "<backtab>" #'beeper-root-backward-button
  ;; A button's own keymap binds TAB and S-TAB to these.
  "<remap> <forward-button>" #'beeper-root-forward-button
  "<remap> <backward-button>" #'beeper-root-backward-button
  "n" #'beeper-root-next-chat
  "p" #'beeper-root-previous-chat
  "M-g <" #'beeper-root-first-chat
  "M-g >" #'beeper-root-last-chat
  "M-g u" #'beeper-root-next-unread-chat
  "RET" #'beeper-root-open-chat
  "a" #'beeper-root-choose-account
  "v" #'beeper-root-choose-view
  "g" #'beeper-root-refresh
  "s" #'beeper-search
  "S" #'beeper-search-messages
  "j" #'beeper-chat-switch
  "C-c C-j" #'beeper-chat-switch
  "N" #'beeper-start-chat
  "+" #'beeper-start-chat
  "?" #'beeper-root-menu)

(define-derived-mode beeper-root-mode special-mode "Beeper"
  "Major mode for the Beeper chat list.

\\{beeper-root-mode-map}"
  (setq-local truncate-lines t)
  (setq buffer-undo-list t)
  (beeper-view-setup-width 'beeper-root-fill-column 'beeper-root-auto-fill-mode)
  (add-hook 'beeper-view-width-change-hook #'beeper-root--flush nil t)
  (setq beeper-root--nodes (make-hash-table :test #'equal)
        beeper-root--dirty (make-hash-table :test #'equal))
  (add-hook 'window-size-change-functions #'beeper-root--on-window-change nil t)
  (add-hook 'kill-buffer-hook #'beeper-root--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-root--teardown nil t)
  (pcase-dolist (`(,hook . ,fn) beeper-root--hooks)
    (add-hook hook fn)))

;;;; For other parts of beeper.el

;; Whatever shows chats as the chat list does uses these and
;; `beeper-chat-at-point' above.  `beeper-store-chat-accounts' tells
;; under which accounts a chat appears, and `beeper-msg-summary' gives
;; a chat's last message on one line.

(defun beeper-root-chat-lines (chats width &optional account)
  "Return the chat list's line for each of CHATS, in order.
Each line has the fields of `beeper-root-line-format', is cut at WIDTH
columns, ends in a newline, and carries its chat in the `beeper-chat'
property, which `beeper-chat-at-point' reads.  ACCOUNT, an account ID,
leaves out the network field, as the chat list does while that account
is active.  The lines can go in any buffer."
  (let ((lines (beeper-root--make-lines width account
                                       (beeper-root--account-names))))
    (mapcar (lambda (chat) (beeper-root--line chat lines)) chats)))

(defun beeper-root-time-formatter ()
  "Return a function formatting times as the chat list's lines show them.
It is called with a time in seconds, and returns a clock time if the
time is today, a weekday if it is this week, else a date; today is
the day this function was called on."
  (let ((lines (beeper-root--make-lines 0 nil nil)))
    (lambda (time) (beeper-root--format-time time lines))))

(defun beeper-root-account-name-alist ()
  "Return an alist of account ID to name, in the server's order.
The names are those of the account buttons, as the option
`beeper-root-account-names' sets them; accounts whose button it hides
are included."
  (mapcar (lambda (cell) (cons (car cell) (cadr cell)))
          (beeper-root--account-names)))

(defun beeper-root-active-account ()
  "Return the ID of the account active in the chat list.
Return nil when All is, or when there is no chat list."
  (let ((buffer (beeper-root--live-buffer)))
    (and buffer (buffer-local-value 'beeper-root--effective-account buffer))))

(defun beeper-root-buffer ()
  "Return the root buffer, creating and drawing it if needed."
  (or (beeper-root--live-buffer)
      (with-current-buffer (get-buffer-create beeper-root--buffer-name)
        (beeper-root-mode)
        (beeper-root--flush)
        (current-buffer))))

(provide 'beeper-root)

;;; beeper-root.el ends here
