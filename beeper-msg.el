;;; beeper-msg.el --- Print messages in a chat buffer  -*- lexical-binding: t; -*-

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

;; The message printer of a chat buffer.  `beeper-msg-insert' draws one
;; message: a day separator, a note naming its member chat in a merged
;; chat, and the unread separator, each when due; a header line with
;; the sender and time unless the message continues the previous
;; sender's run; then the body: reply line, text, attachments,
;; link previews, poll and reactions, with the edited mark and the send
;; status at the end of the last line.
;;
;; Every character carries the message in the `beeper-msg' property;
;; each part carries `beeper-msg-part', a cons (KIND . DATA).  Parts
;; that have an action carry `beeper-msg-part-map', where RET acts.
;;
;; Attachments are downloaded through `beeper-api-resolve-asset' and
;; opened with `beeper-open-file-function'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'mailcap)
(require 'image)
(require 'parse-time)
(require 'url-parse)
(require 'url-util)
(require 'beeper-api)
(require 'beeper-html)
(require 'beeper-image)
(require 'beeper-store)
(require 'beeper-network)
(require 'beeper-view)
(require 'json)
(require 'crm)
(require 'transient)

(declare-function beeper-chat-goto-message "beeper-chat" (message-id))
(declare-function beeper-input-start-reply "beeper-input" (msg))
(declare-function beeper-input-start-edit "beeper-input" (msg))
(autoload 'beeper-input-retry "beeper-input")

(defgroup beeper-msg nil
  "Messages in chat buffers."
  :group 'beeper
  :prefix "beeper-msg-")

;;;; Options

(defcustom beeper-open-file-function #'beeper-open-file-default
  "Function that opens a downloaded attachment.
It is called with the local FILE name and the MIME-TYPE, a string or
nil when unknown."
  :type '(choice (function-item beeper-open-file-default)
                 (function :tag "Other function"))
  :group 'beeper-msg)

(defcustom beeper-msg-copy-attachment-function #'kill-new
  "Function that copies a downloaded attachment.
It is called with the local file name.  The default puts the name in
the kill ring."
  :type 'function
  :group 'beeper-msg)

(defcustom beeper-msg-favorite-reactions '("👍" "❤️" "😂" "😮" "😢" "🙏" "🔥" "🎉")
  "Reactions offered first by `beeper-msg-react'.
Chats that allow only some reactions offer those instead."
  :type '(repeat string)
  :group 'beeper-msg)

(defcustom beeper-msg-status-symbols
  '((sending . "⌛") (sent . "✓") (read . "✔") (failed . "⛔"))
  "Strings that show the send status of your own messages.
An alist from the status, one of the symbols `sending', `sent', `read'
and `failed', to the string shown after the message.  A failed message
shows the reason after its string.  A status with no entry is shown as
its name."
  :type '(alist :key-type (choice (const sending) (const sent)
                                  (const read) (const failed))
                :value-type string)
  :group 'beeper-msg)

(defcustom beeper-msg-edited-symbol "✏️"
  "String shown after a message that was edited."
  :type 'string
  :group 'beeper-msg)

(defcustom beeper-msg-body-indent 2
  "Width in columns of the margin drawn left of each message.
Where avatars are shown the margin is as wide as an avatar instead.
The header line and the lines of the body are drawn after a margin
this wide, which also holds `beeper-msg-mention-mark'; separator lines
start at the left edge.  The margin is drawn with the `line-prefix'
and `wrap-prefix' text properties, so it is not part of the buffer
text.  Zero means no margin and no mark."
  :type 'natnum
  :group 'beeper-msg)

(defcustom beeper-msg-mention-mark "@"
  "String drawn in the margin of an unread message that mentions you.
It is cut to `beeper-msg-body-indent' columns."
  :type 'string
  :group 'beeper-msg)

(declare-function beeper-chat-redraw-all "beeper-chat" ())

(defcustom beeper-chat-show-membership t
  "Non-nil means show people joining and leaving chats.
That is lines such as \"Someone joined the chat\", which bridges also
add for each new poster in a large group.  Beeper Desktop shows them
too unless \"Show membership events\" is off in its settings.  Needs a
server with the beeper.el patch: a stock server does not tell them
from other messages.  Setting this with Customize or `setopt' redraws
open chats."
  :type 'boolean
  :group 'beeper-chat
  :initialize #'custom-initialize-default
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'beeper-chat-redraw-all)
           (beeper-chat-redraw-all))))

(defvar beeper-msg-retry-function #'beeper-input-retry
  "Function called with a failed own message to send it again, or nil.")

;;;; Faces

(defface beeper-msg-sender '((t :inherit (bold font-lock-function-name-face)))
  "Face for the sender's name in a message header."
  :group 'beeper-msg)

(defface beeper-msg-sender-self '((t :inherit (bold font-lock-keyword-face)))
  "Face for the user's own name in a message header."
  :group 'beeper-msg)

(defface beeper-msg-header-time '((t :inherit shadow))
  "Face for the time in a message header."
  :group 'beeper-msg)

(defface beeper-msg-day-separator '((t :inherit shadow))
  "Face for the line between days."
  :group 'beeper-msg)

(defface beeper-msg-unread-separator '((t :inherit warning))
  "Face for the line above the first unread message."
  :group 'beeper-msg)

(defface beeper-msg-reply '((t :inherit shadow))
  "Face for the line quoting the message replied to."
  :group 'beeper-msg)

(defface beeper-msg-notice '((t :inherit font-lock-comment-face))
  "Face for notices, membership changes and other service messages."
  :group 'beeper-msg)

(defface beeper-msg-deleted '((t :inherit (italic shadow)))
  "Face for the placeholder of a deleted message."
  :group 'beeper-msg)

(defface beeper-msg-attachment '((t :inherit font-lock-type-face))
  "Face for an attachment line."
  :group 'beeper-msg)

(defface beeper-msg-transcript '((t :inherit italic))
  "Face for the transcript of a voice message."
  :group 'beeper-msg)

(defface beeper-msg-link-preview '((t :inherit link))
  "Face for a link preview line."
  :group 'beeper-msg)

(defface beeper-msg-poll-question '((t :inherit bold))
  "Face for the question of a poll."
  :group 'beeper-msg)

(defface beeper-msg-poll-self '((t :inherit success))
  "Face for a poll answer the user voted for."
  :group 'beeper-msg)

(defface beeper-msg-reaction-line '((t :inherit default))
  "Face for the reactions line."
  :group 'beeper-msg)

(defface beeper-msg-reaction-self '((t :inherit success))
  "Face for a reaction the user gave."
  :group 'beeper-msg)

(defface beeper-msg-mention-mark '((t :inherit warning))
  "Face for the mark of an unread message that mentions you."
  :group 'beeper-msg)

(defface beeper-msg-trailer '((t :inherit shadow))
  "Face for the edited mark and the send status."
  :group 'beeper-msg)

(defface beeper-msg-failed '((t :inherit error))
  "Face for the status of a message that failed to send."
  :group 'beeper-msg)

;;;; Keymaps

(defvar-keymap beeper-msg-part-map
  :doc "Keymap on the parts of a message that have an action."
  "RET" #'beeper-msg--activate)

(defvar-keymap beeper-msg--attachment-map
  :doc "Keymap on attachment lines."
  :parent beeper-msg-part-map
  "s" #'beeper-msg-save-attachment)

(defvar-keymap beeper-msg--poll-map
  :doc "Keymap on polls."
  :parent beeper-msg-part-map
  "v" #'beeper-msg-poll-voters)

;;;; Accessors

(defun beeper-msg-room-change-p (msg)
  "Return non-nil if MSG is a change to the room, not a message.
That is someone joining or leaving, or a new name or other state.  A
stock server gives such a change no type, so it is told only with the
beeper.el patch."
  (member (beeper-msg-type msg) '("MEMBERSHIP" "NAME" "STATE")))

(defun beeper-msg-shown-p (msg)
  "Return non-nil if MSG is drawn in a chat buffer.
A hidden message is not, nor is someone joining or leaving when
`beeper-chat-show-membership' is nil."
  (not (or (beeper-msg-hidden-p msg)
           (and (not beeper-chat-show-membership)
                (equal (beeper-msg-type msg) "MEMBERSHIP")))))

(defun beeper-msg-at-point (&optional pos)
  "Return the `beeper-msg' at POS, or at point."
  (get-text-property (or pos (point)) 'beeper-msg))

(defun beeper-msg-part-at-point (&optional pos)
  "Return the message part at POS, or at point, as (KIND . DATA)."
  (get-text-property (or pos (point)) 'beeper-msg-part))

;;;; Helpers

(defun beeper-msg--name (ctx user-id &optional fallback)
  "Return the display name of USER-ID through CTX's `:sender-name'.
FALLBACK, or USER-ID itself, is used when the function knows none."
  (let ((fn (plist-get ctx :sender-name)))
    (or (and fn user-id (funcall fn user-id))
        fallback
        user-id
        "")))

(defun beeper-msg--self-p (ctx user-id)
  "Return non-nil if USER-ID is one of CTX's `:self-ids'."
  (and user-id (member user-id (plist-get ctx :self-ids))))

(defun beeper-msg--notice-p (msg)
  "Return non-nil if MSG is a notice or a message of no type.
Untyped messages are polls on a stock server, membership changes and
the like."
  (let ((type (beeper-msg-type msg)))
    (or (null type) (equal type "NOTICE"))))

(defun beeper-msg--day (msg)
  "Return the local date of MSG as an integer YYYYMMDD."
  (let ((d (decode-time (or (beeper-msg-time msg) 0))))
    (+ (* 10000 (decoded-time-year d))
       (* 100 (decoded-time-month d))
       (decoded-time-day d))))

(defun beeper-msg--duration (seconds)
  "Return SECONDS as M:SS, or H:MM:SS from an hour on."
  (let* ((s (round seconds))
         (h (/ s 3600))
         (m (/ (% s 3600) 60)))
    (if (> h 0)
        (format "%d:%02d:%02d" h m (% s 60))
      (format "%d:%02d" m (% s 60)))))

(defun beeper-msg--size (bytes)
  "Return BYTES as a human-readable size such as \"1.2 MB\"."
  (string-replace "kB" "KB" (file-size-human-readable bytes nil " " "B")))

(defun beeper-msg--part (string kind data &optional face keymap)
  "Return a copy of STRING with part (KIND . DATA), FACE and KEYMAP added."
  (let ((string (copy-sequence string))
        (props (list 'beeper-msg-part (cons kind data)
                     'rear-nonsticky t)))
    (when keymap
      (setq props (nconc props (list 'keymap keymap))))
    (add-text-properties 0 (length string) props string)
    (when face
      (add-face-text-property 0 (length string) face t string))
    string))

;;;; Separators and header

(defun beeper-msg--previous-in-buffer (pos)
  "Return the `beeper-msg' of the text just before POS, or nil."
  (and (> pos (point-min))
       (get-text-property (1- pos) 'beeper-msg)))

(defun beeper-msg--visible-prev (prev)
  "Return the message displayed before point, given PREV.
A PREV not shown prints nothing, so the message really displayed above is
the one whose text precedes point."
  (if (and prev (not (beeper-msg-shown-p prev)))
      (beeper-msg--previous-in-buffer (point))
    prev))

(defun beeper-msg--unread-p (msg from)
  "Return non-nil if MSG is from someone else and was unread.
FROM is the sort number of the last read message, or a function of a
message returning that of the message's own chat, or nil when nothing
in that chat was unread.  MSG was unread when it is newer than that."
  (let ((read (if (functionp from) (funcall from msg) from)))
    (and read
         (not (beeper-msg-sender-p msg))
         (beeper-msg-shown-p msg)
         (> (beeper-msg-sort-num msg) read))))

(defun beeper-msg--first-unread-p (msg prev from)
  "Return non-nil if MSG is the first unread message after PREV.
FROM is as for `beeper-msg--unread-p'.  Own messages may come between,
so this looks back through the buffer past them.  When FROM is a
function, as in a merged chat, a message read in one chat says nothing
of the others, so this looks back to the first message."
  (and from
       (beeper-msg--unread-p msg from)
       (let ((pos (point))
             (result 'unknown))
         (while (eq result 'unknown)
           (cond ((or (null prev)
                      (and (not (functionp from))
                           (<= (beeper-msg-sort-num prev) from)))
                  (setq result t))
                 ((beeper-msg--unread-p prev from)
                  (setq result nil))
                 (t
                  (setq pos (or (previous-single-property-change
                                 pos 'beeper-msg)
                                (point-min))
                        prev (beeper-msg--previous-in-buffer pos)))))
         result)))

(defun beeper-msg--grouped-p (msg prev)
  "Return non-nil if MSG continues PREV's run and needs no header.
The caller has checked that both are on the same day."
  (and prev
       (equal (beeper-msg-sender-id msg) (beeper-msg-sender-id prev))
       (not (beeper-msg--notice-p msg))
       (not (beeper-msg--notice-p prev))
       (let ((time (or (beeper-msg-time msg) 0))
             (prev-time (or (beeper-msg-time prev) 0)))
         (<= 0 (- time prev-time) 300))))

(defun beeper-msg--insert-separator (text kind face)
  "Insert separator line TEXT of KIND in FACE."
  (insert (propertize (concat "── " text " ──\n")
                      'face face
                      'beeper-msg-part (cons 'separator kind))))

(defun beeper-msg--source-note (msg prev ctx)
  "Return the source note to draw before MSG after PREV, or nil.
CTX's `:source' gives it, where MSG comes from another chat than PREV:
in a merged chat, the member chat the messages from MSG on come from."
  (let ((fn (plist-get ctx :source)))
    (and fn
         (not (and prev (equal (beeper-msg-chat-id prev) (beeper-msg-chat-id msg))))
         (funcall fn msg))))

(defun beeper-msg--insert-header (msg ctx)
  "Insert the header line of MSG using CTX.
The user's own message whose sender has no name but its ID is headed
\"You\"."
  (let* ((id (beeper-msg-sender-id msg))
         (name (beeper-msg--name ctx id (beeper-msg-sender-name msg)))
         (name (if (and (beeper-msg-sender-p msg)
                        (or (string-empty-p name) (equal name id)))
                   "You"
                 name)))
    (insert (propertize
             (concat (propertize name 'face
                                 (if (beeper-msg-sender-p msg)
                                     'beeper-msg-sender-self
                                   'beeper-msg-sender))
                     "  "
                     (propertize (format-time-string
                                  "%H:%M" (or (beeper-msg-time msg) 0))
                                 'face 'beeper-msg-header-time)
                     "\n")
             'beeper-msg-part (cons 'header msg)))))

;;;; Body parts

(defun beeper-msg--attachment-kind (att)
  "Return the kind word of attachment ATT, such as \"Image\"."
  (cond ((beeper-attachment-sticker-p att) "Sticker")
        ((beeper-attachment-gif-p att) "GIF")
        ((beeper-attachment-voice-note-p att) "Voice message")
        (t (pcase (beeper-attachment-type att)
             ("img" "Image")
             ("video" "Video")
             ("audio" "Audio")
             (_ "File")))))

(defun beeper-msg--name-is-text-p (name msg)
  "Return non-nil if the file NAME of an attachment of MSG is MSG's text.
Without a file name the server gives the message's text instead, and
then mostly hides the text; a placeholder for media not yet fetched
keeps it.  A name over several lines is the text, never a file's."
  (let ((html (beeper-msg-text msg)))
    (and (stringp html) (not (string-empty-p html))
         (or (string-search "\n" name)
             (equal (beeper-html-one-line name)
                    (beeper-html-preview html))))))

(defun beeper-msg--attachment-label (att &optional msg)
  "Return the one-line description of attachment ATT.
With MSG, the message ATT is in, a file name that only repeats MSG's
text, which is shown already, is left out."
  (let* ((kind (beeper-msg--attachment-kind att))
         (duration (beeper-attachment-duration att))
         (name (beeper-attachment-file-name att))
         (size (beeper-attachment-file-size att))
         (show-name (and (member kind '("Image" "Video" "Audio" "File"))
                         (stringp name)
                         (not (and msg (beeper-msg--name-is-text-p name msg)))))
         (show-size (member kind '("Image" "Video" "File"))))
    (string-join
     (delq nil
           (list (concat "[" kind
                         (and duration
                              (member kind '("Video" "Audio" "Voice message"))
                              (concat " " (beeper-msg--duration duration)))
                         "]")
                 (and show-name name (not (string-empty-p name)) name)
                 (and show-size (numberp size) (beeper-msg--size size))))
     " ")))

(defun beeper-msg--attachment-summary (attachment)
  "Return a short description of ATTACHMENT, as \"Photo\".
These are the chat list's words: an image is a photo, and a GIF or
an audio file is not told apart.  The chat itself describes an
attachment with `beeper-msg--attachment-label'."
  (cond ((beeper-attachment-sticker-p attachment) "Sticker")
        ((beeper-attachment-voice-note-p attachment) "Voice message")
        ((equal (beeper-attachment-type attachment) "img") "Photo")
        ((equal (beeper-attachment-type attachment) "video") "Video")
        (t (format "File: %s" (or (beeper-attachment-file-name attachment)
                                  "unnamed")))))

(defun beeper-msg-summary-parts (msg)
  "Return the chat list's words for MSG as (LABEL . TEXT), or nil.
TEXT is MSG's text on one line, or a poll's question.  LABEL, for a
message with no text, describes its attachment, as \"Photo\", or says
it is a poll.  Either may be nil.  A deleted MSG, whose text the server
keeps, is \"Message deleted\", as in the chat."
  (let ((text (beeper-msg--one-line msg))
        (attachment (car (beeper-msg-attachments msg)))
        (poll (beeper-msg-poll msg)))
    (cond ((beeper-msg-deleted-p msg) (cons nil "Message deleted"))
          (text (cons nil text))
          (attachment (cons (beeper-msg--attachment-summary attachment) nil))
          (poll (cons "Poll"
                      (let ((question (beeper-poll-question poll)))
                        (and question (not (string-empty-p question))
                             (beeper-html-one-line question))))))))

(defun beeper-msg-summary (msg)
  "Return MSG's text as one line, or a description of it, or nil.
This is what the chat list shows of a chat's last message; a
description is bracketed, as \"[Photo]\" or \"[Poll] Lunch?\".  See
`beeper-msg-summary-parts'."
  (when-let* ((parts (beeper-msg-summary-parts msg)))
    (if (car parts)
        (concat "[" (car parts) "]" (and (cdr parts) (concat " " (cdr parts))))
      (cdr parts))))

(defun beeper-msg--one-line (msg)
  "Return MSG's text as one line, or nil if it has none."
  (let* ((html (beeper-msg-text msg))
         (text (and html (not (string-empty-p html))
                    ;; Plain text skips the HTML parser, which doubled the
                    ;; time to draw 1000 chats (33 ms against 17 ms).
                    (if (string-match-p "[<&]" html)
                        (beeper-html-preview html)
                      (beeper-html-one-line html)))))
    (and text (not (string-empty-p text)) text)))

(defconst beeper-msg--reaction-verbs
  '(("❤" . "loved") ("♥" . "loved") ("👍" . "liked") ("👎" . "disliked")
    ("😂" . "laughed at") ("😹" . "laughed at") ("❓" . "questioned")
    ("🤔" . "questioned") ("❗" . "emphasized") ("‼" . "emphasized"))
  "Beeper Desktop's verbs for a reaction with these emoji.
They are looked up without variation selector or skin tone.")

(defun beeper-msg-reaction-summary (msg sender &optional chat)
  "Return reaction MSG in CHAT as the chat list words it, as Desktop does.
SENDER names who reacted; nil leaves them out.  The emoji and what was
reacted to come from MSG's linked message.  When the sender has more
than one reaction on it, which this one is cannot be told."
  (let* ((linked (beeper-msg-linked msg))
         (theirs (and linked (beeper-store-reactions-by msg linked chat)))
         (reaction (and (null (cdr theirs)) (car theirs)))
         (key (and reaction
                   (replace-regexp-in-string
                    "[\uFE0F\U0001F3FB-\U0001F3FF[:space:]]" ""
                    (or (beeper-reaction-key reaction) ""))))
         (verb (cond ((or (null reaction)
                          (and (not (beeper-reaction-emoji-p reaction))
                               (beeper-reaction-img-url reaction)))
                      "reacted to")
                     ((cdr (assoc key beeper-msg--reaction-verbs)))
                     (t (format "reacted %s to"
                                (beeper-msg--reaction-key reaction)))))
         (att (and linked (car (beeper-msg-attachments linked))))
         (text (and linked (beeper-msg--one-line linked))))
    (string-join
     (delq nil
           (list sender verb
                 (cond ((or (null linked) (beeper-msg-deleted-p linked))
                        ;; The server keeps a deleted message's text.
                        "a message")
                       (text (format "\"%s\"" text))
                       (att (beeper-msg--reaction-attachment
                             att (beeper-msg-sender-p linked)))
                       (t "a message"))))
     " ")))

(defun beeper-msg--reaction-attachment (attachment yours)
  "Return how a reaction preview names ATTACHMENT; YOURS if you sent it."
  (let ((noun (cond ((beeper-attachment-sticker-p attachment) "sticker")
                    ((beeper-attachment-voice-note-p attachment) "voice note")
                    (t (pcase (beeper-attachment-type attachment)
                         ("img" "photo")
                         ("audio" "audio file")
                         ((or "unknown" 'nil) "file")
                         (type type))))))
    (concat (cond (yours "your ")
                  ((string-match-p "\\`[aeiou]" noun) "an ")
                  (t "a "))
            noun)))

(defun beeper-msg--transcript (att)
  "Return the transcript text of attachment ATT, or nil."
  (let* ((tr (beeper-attachment-transcription att))
         (text (if (stringp tr) tr (and (consp tr)
                                        (alist-get 'transcription tr)))))
    (and (stringp text) (not (string-empty-p text)) text)))

(defun beeper-msg--picture (att)
  "Return the strings showing attachment ATT in the chat, or nil.
Each string shows one line of the picture; see
`beeper-image-picture-lines'.
Pictures and stickers show themselves and videos their still frame.
A picture larger than `beeper-image-auto-download-limit' is shown
only once it has been fetched by opening it."
  (let* ((sticker (beeper-attachment-sticker-p att))
         (video (equal (beeper-attachment-type att) "video"))
         (url (cond (video (beeper-attachment-poster att))
                    ((or sticker (equal (beeper-attachment-type att) "img"))
                     (or (beeper-attachment-src-url att)
                         (beeper-attachment-id att)))))
         (size (beeper-attachment-file-size att)))
    (when (and (stringp url) (not (string-empty-p url))
               (or video
                   (beeper-image-cached-file url)
                   (and (> beeper-image-auto-download-limit 0)
                        (or (not (numberp size))
                            (<= size beeper-image-auto-download-limit)))))
      (beeper-image-picture-lines
                            url
                            (and (not video) (beeper-attachment-width att))
                            (and (not video) (beeper-attachment-height att))
                            (if sticker
                                beeper-image-sticker-size
                              beeper-image-max-size)))))

(defun beeper-msg--insert-attachment (att &optional ctx msg)
  "Insert the line of attachment ATT, and its transcript if any.
When CTX allows images, lines showing the picture come first.  MSG is
the message ATT is in."
  (let ((transcript (beeper-msg--transcript att))
        (picture (and (plist-get ctx :images) (beeper-msg--picture att))))
    (when picture
      (insert (beeper-msg--part
               (mapconcat (lambda (line) (concat line "\n")) picture)
               'picture att nil beeper-msg--attachment-map)))
    (insert (beeper-msg--part
             (concat (propertize (beeper-msg--attachment-label att msg)
                                 'face 'beeper-msg-attachment)
                     "\n"
                     (and transcript
                          (concat (propertize transcript
                                              'face 'beeper-msg-transcript)
                                  "\n")))
             'attachment att nil beeper-msg--attachment-map))))

(defun beeper-msg--insert-link (link)
  "Insert the preview line of LINK, an alist from the API."
  (let* ((url (alist-get 'url link))
         (title (alist-get 'title link)))
    (when (and (stringp url) (not (string-empty-p url)))
      (let ((start (point)))
        (insert-text-button
         (if (and (stringp title) (not (string-empty-p title))
                  (not (equal title url)))
             (concat "🔗 " title " — " url)
           (concat "🔗 " url))
         'type 'beeper-html-link 'beeper-url url 'help-echo url
         'face 'beeper-msg-link-preview)
        (insert "\n")
        (add-text-properties start (point)
                             (list 'beeper-msg-part (cons 'link url)
                                   'rear-nonsticky t))))))

(defun beeper-msg--reply-preview (target ctx)
  "Return \"NAME: PREVIEW\" for the replied-to message TARGET using CTX."
  (let ((name (beeper-msg--name ctx (beeper-msg-sender-id target)
                                (beeper-msg-sender-name target)))
        (atts (beeper-msg-attachments target))
        (poll (beeper-msg-poll target))
        (text (beeper-msg-text target)))
    (concat name ": "
            (cond ((beeper-msg-deleted-p target) "Message deleted")
                  (poll (or (beeper-poll-question poll) ""))
                  ((and text (not (string-empty-p text)))
                   (beeper-html-preview text))
                  (atts (concat "[" (beeper-msg--attachment-kind (car atts))
                                "]"))
                  (t "")))))

(defun beeper-msg--insert-reply (msg ctx)
  "Insert the reply line of MSG using CTX.
It is cut to fit beside the margin, in `beeper-view-width', or 80
columns in a buffer that keeps no width."
  (let* ((id (beeper-msg-reply-to-id msg))
         (fn (plist-get ctx :reply-target))
         (target (and fn (funcall fn id)))
         (line (concat "↳ " (if target
                                (beeper-msg--reply-preview target ctx)
                              "Reply to an earlier message"))))
    (insert (beeper-msg--part
             (concat (truncate-string-to-width
                      (string-replace "\n" " " line)
                      (max 10 (- (or beeper-view-width 80)
                                 (beeper-msg--margin-width ctx)))
                      nil nil "…")
                     "\n")
             'reply id 'beeper-msg-reply beeper-msg-part-map))))

(defun beeper-msg--emoji-image (url msg ctx)
  "Return the one-line image of the custom emoji at URL, or nil.
MSG is the message it is in and CTX the printing context.  Until the
picture is here the value is nil, and MSG is drawn again when it
arrives."
  (when (plist-get ctx :images)
    (let ((redraw (plist-get ctx :redraw)))
      (beeper-image-inline url (and redraw
                                    (lambda () (funcall redraw msg)))))))

(defun beeper-msg--show-emoji (start end msg ctx)
  "Show the custom emoji between START and END as pictures.
MSG is the message they are in and CTX the printing context.  Their
text stays in the buffer under the picture."
  (when (plist-get ctx :images)
    (let ((pos start))
      (while (setq pos (text-property-not-all pos end 'beeper-emoji-src nil))
        (let* ((url (get-text-property pos 'beeper-emoji-src))
               (next (or (next-single-property-change
                          pos 'beeper-emoji-src nil end)
                         end))
               (image (beeper-msg--emoji-image url msg ctx)))
          (when image
            (put-text-property pos next 'display image))
          (setq pos next))))))

(defun beeper-msg--insert-text (msg &optional ctx)
  "Insert the text of MSG, or the deleted placeholder.
When CTX allows images, custom emoji are shown as pictures."
  (if (beeper-msg-deleted-p msg)
      (insert (beeper-msg--part "Message deleted\n" 'text msg
                                'beeper-msg-deleted))
    (let ((text (beeper-msg-text msg)))
      (when (and text (not (string-empty-p text)))
        (let ((rendered (beeper-html-render text)))
          (unless (string-empty-p rendered)
            (let ((start (point)))
              (insert (beeper-msg--part
                       (concat rendered "\n") 'text msg
                       (and (beeper-msg--notice-p msg) 'beeper-msg-notice)))
              (beeper-msg--show-emoji start (point) msg ctx))))))))

(defun beeper-msg--insert-poll (msg ctx)
  "Insert the poll of MSG using CTX."
  (let* ((poll (beeper-msg-poll msg))
         (responses (beeper-poll-responses poll))
         (lines
          (cons (concat (propertize (or (beeper-poll-question poll) "Poll")
                                    'face 'beeper-msg-poll-question)
                        (and (beeper-poll-final-p poll) " (closed)")
                        "\n")
                (mapcar
                 (lambda (answer)
                   (let* ((voters (cdr (assoc (car answer) responses)))
                          (mine (cl-some (lambda (id)
                                           (beeper-msg--self-p ctx id))
                                         voters))
                          (line (format "%s %s  %d"
                                        (if mine "◉" "◯")
                                        (or (cdr answer) "")
                                        (length voters))))
                     (concat (if mine
                                 (propertize line 'face 'beeper-msg-poll-self)
                               line)
                             "\n")))
                 (beeper-poll-answers poll)))))
    (insert (beeper-msg--part (apply #'concat lines) 'poll msg
                              nil beeper-msg--poll-map))))

(defun beeper-msg--reaction-key (reaction)
  "Return the displayed key of REACTION.
Custom image reactions show their shortcode between colons."
  (let ((key (or (beeper-reaction-key reaction) "?")))
    (if (or (beeper-reaction-emoji-p reaction)
            (string-prefix-p ":" key))
        key
      (concat ":" key ":"))))

(defun beeper-msg--reaction-groups (msg)
  "Return MSG's reactions as ((KEY . PARTICIPANT-IDS) ...) in first-seen order."
  (let ((groups nil))
    (dolist (r (beeper-msg-reactions msg))
      (let* ((key (beeper-msg--reaction-key r))
             (cell (assoc key groups)))
        (if cell
            (push (beeper-reaction-participant-id r) (cdr cell))
          (push (list key (beeper-reaction-participant-id r)) groups))))
    (mapcar (lambda (g) (cons (car g) (nreverse (cdr g))))
            (nreverse groups))))

(defun beeper-msg--insert-reactions (msg ctx)
  "Insert the reactions line of MSG using CTX."
  (let ((items
         (mapcar (lambda (group)
                   (let* ((key (car group))
                          (custom (cl-find-if
                                   (lambda (r)
                                     (and (stringp (beeper-reaction-img-url r))
                                          (equal (beeper-msg--reaction-key r)
                                                 key)))
                                   (beeper-msg-reactions msg)))
                          (image (and custom
                                      (beeper-msg--emoji-image
                                       (beeper-reaction-img-url custom)
                                       msg ctx)))
                          (item (format "%s %d"
                                        (if image
                                            (propertize key 'display image)
                                          key)
                                        (length (cdr group)))))
                     (if (cl-some (lambda (id) (beeper-msg--self-p ctx id))
                                  (cdr group))
                         (propertize item 'face 'beeper-msg-reaction-self)
                       item)))
                 (beeper-msg--reaction-groups msg))))
    (insert (beeper-msg--part (concat (string-join items "  ") "\n")
                              'reactions msg 'beeper-msg-reaction-line
                              beeper-msg-part-map))))

(defun beeper-msg--seen-by-other-p (seen ctx)
  "Return non-nil if anyone outside CTX's self IDs saw it, per SEEN.
SEEN is t, an ISO time, or an alist of participant ID to t or a time."
  (cond ((eq seen t) t)
        ((stringp seen) t)
        ((consp seen)
         (cl-some (lambda (cell)
                    (and (cdr cell)
                         (not (beeper-msg--self-p
                               ctx (format "%s" (car cell))))))
                  seen))))

(defun beeper-msg-status (msg ctx)
  "Return the send status of own MSG using CTX.
The value is `sending', `failed', `read' or `sent'.  CTX is the
printing context, as for `beeper-msg-insert'; the one a drawn message
was printed with is returned by `beeper-msg-context-at'.  MSG is read
when its own `seen' names someone else, or CTX's `:read-p' says so."
  (let ((status (alist-get 'status (beeper-msg-send-status msg))))
    (cond ((equal status "PENDING") 'sending)
          ((and (stringp status) (string-prefix-p "FAIL" status)) 'failed)
          ((or (beeper-msg--seen-by-other-p (beeper-msg-seen msg) ctx)
               (let ((read-p (plist-get ctx :read-p)))
                 (and read-p (funcall read-p msg))))
           'read)
          (t 'sent))))

(defun beeper-msg--failure-text (msg)
  "Return the error text of failed MSG."
  (let ((status (beeper-msg-send-status msg)))
    (or (alist-get 'message status)
        (alist-get 'reason status)
        "not sent")))

(defun beeper-msg--trailer (msg ctx)
  "Return the trailer of MSG using CTX: edited mark and send status.
The status part carries the status symbol in the `beeper-msg-status'
text property, and both marks say what they mean in `help-echo'."
  (concat
   (and (beeper-msg-edited-time msg)
        (concat " "
                (propertize
                 (beeper-msg--part beeper-msg-edited-symbol 'edited msg
                                   'beeper-msg-trailer)
                 'help-echo "Edited")))
   (when (beeper-msg-sender-p msg)
     (let* ((status (beeper-msg-status msg ctx))
            (symbol (or (alist-get status beeper-msg-status-symbols)
                        (symbol-name status)))
            (failure (and (eq status 'failed)
                          (beeper-msg--failure-text msg)))
            (uploading (and (eq status 'sending)
                            (beeper-store-outgoing-uploading-p msg))))
       (concat " "
               (propertize
                (beeper-msg--part
                 (cond (failure (concat symbol " " failure))
                       (uploading (concat symbol " uploading"))
                       (t symbol))
                 'status msg
                 (if failure 'beeper-msg-failed 'beeper-msg-trailer)
                 beeper-msg-part-map)
                'beeper-msg-status status
                'help-echo (cond (failure (concat "Failed: " failure))
                                 (uploading "Uploading")
                                 (t (capitalize (symbol-name status))))))))))

(defun beeper-msg--insert-body (msg ctx)
  "Insert the body of MSG using CTX."
  (let ((start (point)))
    (when (beeper-msg-reply-to-id msg)
      (beeper-msg--insert-reply msg ctx))
    (if (beeper-msg-deleted-p msg)
        (beeper-msg--insert-text msg)
      (unless (beeper-msg-poll msg)
        (beeper-msg--insert-text msg ctx))
      (dolist (att (beeper-msg-attachments msg))
        (beeper-msg--insert-attachment att ctx msg))
      (mapc #'beeper-msg--insert-link (beeper-msg-links msg))
      (when (beeper-msg-poll msg)
        (beeper-msg--insert-poll msg ctx))
      (when (beeper-msg-reactions msg)
        (beeper-msg--insert-reactions msg ctx))
      (let ((trailer (beeper-msg--trailer msg ctx)))
        (unless (string-empty-p trailer)
          (if (> (point) start)
              (progn (backward-char)
                     (insert trailer)
                     (forward-char))
            (insert (string-trim-left trailer) "\n")))))))

;;;; Margin

(defun beeper-msg--mention-mark (msg ctx width)
  "Return the mention mark of MSG padded to WIDTH columns, or nil.
CTX is the printing context.  The mark is due when MSG is unread and
mentions the user."
  (when (and (> width 0)
             (plist-get ctx :unread-from)
             (beeper-msg--unread-p msg (plist-get ctx :unread-from))
             (beeper-msg-mentions-self-p msg (plist-get ctx :self-ids)))
    (let ((mark (truncate-string-to-width beeper-msg-mention-mark width)))
      (concat (propertize mark 'face 'beeper-msg-mention-mark)
              (make-string (max 0 (- width (string-width mark))) ?\s)))))

(defun beeper-msg--margin-width (ctx)
  "Return the width of the margin left of a message printed with CTX.
That is an avatar's and a column where CTX gives avatars, else
`beeper-msg-body-indent'."
  (let ((columns (and (plist-get ctx :avatar)
                      (beeper-image-avatar-columns 2))))
    (if columns (1+ columns) beeper-msg-body-indent)))

(defun beeper-msg--add-margin (start end msg ctx header)
  "Draw the margin over the header and body of MSG from START to END.
CTX is the printing context and HEADER is non-nil when the text
starts with the header line.  Where CTX gives avatars, the margin is
as wide as one and a message with a header shows the sender's: its
top half beside the header and its bottom half beside the next line.
The first line carries the mention mark when it is due."
  (let ((avatar-fn (plist-get ctx :avatar))
        (width (beeper-msg--margin-width ctx)))
    (when (and (> width 0) (< start end))
      (let* ((blank (make-string width ?\s))
             (first-end (save-excursion (goto-char start)
                                        (line-end-position)))
             (avatar (and avatar-fn header (funcall avatar-fn msg)))
             (mark (beeper-msg--mention-mark
                    msg ctx (if avatar 1 width))))
        (add-text-properties start end
                             (list 'line-prefix blank 'wrap-prefix blank))
        (cond
         (avatar
          (put-text-property
           start first-end 'line-prefix
           (concat (beeper-image-avatar-string avatar 2 0) (or mark " ")))
          (when (< (1+ first-end) end)
            (put-text-property
             (1+ first-end)
             (save-excursion (goto-char (1+ first-end)) (line-end-position))
             'line-prefix
             (concat (beeper-image-avatar-string avatar 2 1) " "))))
         (mark
          (put-text-property start first-end 'line-prefix mark)))))))

;;;; Printer

(defun beeper-msg-insert (msg prev ctx)
  "Insert the display of message MSG at point, ending with a newline.
PREV is the message of the previous node, or nil.  A day separator,
then a note naming the chat MSG comes from, then the unread separator
come before the message, each when due, as in Beeper Desktop.  A
hidden message inserts nothing.

CTX is a plist:

:unread-from -- the sort number after which the first message from
  someone else gets the unread separator, or nil.  It may instead be
  a function of a message returning that number for the message's own
  chat, its member in a merged chat.
:sender-name -- a function of a user ID returning a display name, or
  nil.
:reply-target -- a function of a message ID returning that
  `beeper-msg', or nil while it is unknown.
:self-ids -- the user's own IDs.
:read-p -- a function of an own message returning non-nil if someone
  else read it.  The message's own `seen' may not say so: the server
  marks only the newest message each person read.
:readers -- a function of an own message returning the IDs of those
  who read it, with t for someone not named.
:avatar -- a function of a message returning its sender's avatar
  image object, or nil for no avatars.
:images -- non-nil to show pictures.
:redraw -- a function of a message that draws it again, called when a
  custom emoji's picture arrives.
:source -- a function of a message returning the text of the note
  naming the chat it comes from, or nil.  It is called where a message
  comes from another chat than PREV: in a merged chat, another member."
  (when (beeper-msg-shown-p msg)
    (let* ((start (point))
           (prev (beeper-msg--visible-prev prev))
           (new-day (or (null prev)
                        (/= (beeper-msg--day msg) (beeper-msg--day prev))))
           (source (beeper-msg--source-note msg prev ctx))
           (unread (beeper-msg--first-unread-p
                    msg prev (plist-get ctx :unread-from))))
      (when new-day
        (beeper-msg--insert-separator
         (format-time-string "%A, %-d %B %Y" (or (beeper-msg-time msg) 0))
         'day 'beeper-msg-day-separator))
      (when source
        (insert (propertize (concat source "\n")
                            'beeper-msg-part (cons 'separator 'source))))
      (when unread
        (beeper-msg--insert-separator "New messages" 'unread
                                      'beeper-msg-unread-separator))
      (let ((margin-start (point))
            (header (not (and (not new-day) (not source) (not unread)
                              (beeper-msg--grouped-p msg prev)))))
        (when header
          (beeper-msg--insert-header msg ctx))
        (beeper-msg--insert-body msg ctx)
        (beeper-msg--add-margin margin-start (point) msg ctx header))
      (add-text-properties start (point)
                           (list 'beeper-msg msg 'beeper-msg--ctx ctx)))))

;;;; Actions

(defun beeper-msg-context-at (pos)
  "Return the context the message at POS was printed with, or nil.
That is the CTX given to `beeper-msg-insert'."
  (get-text-property pos 'beeper-msg--ctx))

(defun beeper-msg--names (ctx ids)
  "Return the display names of user IDS through CTX, joined by commas."
  (mapconcat (lambda (id) (beeper-msg--name ctx id)) ids ", "))

(defun beeper-msg--describe-reactions (msg ctx)
  "Return a description of who gave which reaction to MSG, using CTX.
It reads as \"👍 Ann, Bob; ❤ Cy\": each reaction with the names of
those who gave it, as CTX names them (see `beeper-msg-context-at')."
  (mapconcat (lambda (group)
               (concat (car group) " " (beeper-msg--names ctx (cdr group))))
             (beeper-msg--reaction-groups msg)
             "; "))

(defun beeper-msg--describe-poll (msg ctx)
  "Return the vote counts and voters of MSG's poll, using CTX."
  (let ((poll (beeper-msg-poll msg)))
    (mapconcat (lambda (answer)
                 (let ((voters (cdr (assoc (car answer)
                                           (beeper-poll-responses poll)))))
                   (format "%s: %d%s" (cdr answer) (length voters)
                           (if voters
                               (concat " (" (beeper-msg--names ctx voters) ")")
                             ""))))
               (beeper-poll-answers poll)
               "; ")))

(defun beeper-msg-describe-status (msg ctx)
  "Return a description of own MSG's send status, using CTX.
That is \"Sending\", \"Sent\", \"Read\", \"Read by\" and the readers'
names, \"Read at\" and a time, or \"Failed:\" and the reason.  CTX is
as for `beeper-msg-status'."
  (let* ((seen (beeper-msg-seen msg))
         (readers (plist-get ctx :readers))
         (ids (delete-dups
               (append (and (consp seen)
                            (cl-loop for (id . v) in seen
                                     for sid = (format "%s" id)
                                     when (and v (not (beeper-msg--self-p
                                                       ctx sid)))
                                     collect sid))
                       (and readers (remq t (funcall readers msg)))))))
    (pcase (beeper-msg-status msg ctx)
      ('sending "Sending")
      ('sent "Sent")
      ('read
       (cond (ids (concat "Read by " (beeper-msg--names ctx ids)))
             ((stringp seen)
              (if-let* ((time (ignore-errors (parse-iso8601-time-string seen))))
                  (format-time-string "Read at %H:%M" time)
                "Read"))
             (t "Read")))
      ('failed (concat "Failed: " (beeper-msg--failure-text msg)))
      (_ ""))))

(defun beeper-msg--status-action (msg ctx)
  "Act on the send status of own MSG, using CTX."
  (if (eq (beeper-msg-status msg ctx) 'failed)
      (if beeper-msg-retry-function
          (funcall beeper-msg-retry-function msg)
        (message "Failed: %s.  Retrying a message is not available"
                 (beeper-msg--failure-text msg)))
    (message "%s" (beeper-msg-describe-status msg ctx))))

(defun beeper-msg--activate (&optional pos)
  "Do the action of the message part at POS, or at point."
  (interactive)
  (let* ((pos (or pos (point)))
         (part (beeper-msg-part-at-point pos))
         (ctx (beeper-msg-context-at pos)))
    (pcase (car part)
      ('reply (beeper-chat-goto-message (cdr part)))
      ((or 'attachment 'picture) (beeper-msg-open-attachment (cdr part)))
      ('reactions
       (message "%s" (beeper-msg--describe-reactions (cdr part) ctx)))
      ('poll (beeper-msg-poll-vote (cdr part)))
      ('status (beeper-msg--status-action (cdr part) ctx))
      (_ (user-error "Nothing to do here")))))

;;;; Attachments

(defvar beeper-msg--open-dir nil
  "Temporary directory for named links to downloaded attachments.")

(defun beeper-msg-attachment-at-point ()
  "Return the `beeper-attachment' at point, or nil."
  (let ((part (beeper-msg-part-at-point)))
    (and (memq (car part) '(attachment picture)) (cdr part))))

(defun beeper-msg--attachment-at-point ()
  "Return the attachment at point, or signal a user error."
  (or (beeper-msg-attachment-at-point)
      (user-error "No attachment at point")))

(defun beeper-msg--part-bounds (att)
  "Return (BEG . END) of the label of attachment ATT around point, or nil.
The label is the part's first line, up to a trailer that may follow it."
  (let ((part (beeper-msg-part-at-point)))
    (when (and (eq (car part) 'attachment) (eq (cdr part) att))
      ;; A trailer inserted into the part splits it into several runs,
      ;; so look for the first one from the start of the message.
      (let* ((pos (point))
             (msg-start (if (and (> pos (point-min))
                                 (get-text-property (1- pos) 'beeper-msg))
                            (or (previous-single-property-change
                                 pos 'beeper-msg)
                                (point-min))
                          pos))
             (beg (text-property-any msg-start (1+ pos) 'beeper-msg-part part)))
        (cons beg
              (min (save-excursion (goto-char beg) (line-end-position))
                   (or (next-single-property-change beg 'beeper-msg-part)
                       (point-max))))))))

(defun beeper-msg--mime-type (att file)
  "Return the MIME type of attachment ATT downloaded to FILE, or nil."
  (let ((mime (beeper-attachment-mime-type att)))
    (if (and (stringp mime) (not (string-empty-p mime)))
        mime
      (mailcap-file-name-to-mime-type file))))

(defun beeper-msg--base-name (name)
  "Return the last part of the server's file NAME, or nil if it has none.
Without a file name the server gives the message's text, which may
run over several lines and end in a URL with a slash."
  (when (stringp name)
    (let ((base (string-trim
                 (replace-regexp-in-string
                  "[[:cntrl:]]+" " "
                  (file-name-nondirectory
                   (replace-regexp-in-string "/+\\'" "" (string-trim name)))))))
      (and (not (member base '("" "." ".."))) base))))

(defun beeper-msg--wanted-name (att &optional file)
  "Return a file name with an extension for attachment ATT, or nil.
The extension comes from ATT's file name, else from its MIME type, else,
given FILE holding ATT, from the kind of image FILE begins as: some
bridges, Viber's among them, send pictures with neither."
  (let ((name (beeper-msg--base-name (beeper-attachment-file-name att)))
        (mime (beeper-attachment-mime-type att)))
    (cond ((and name (file-name-extension name)) name)
          ((and (stringp mime) (not (string-empty-p mime))
                (mailcap-mime-type-to-extension mime))
           (format "%s.%s" (or name "attachment")
                   (mailcap-mime-type-to-extension mime)))
          ((and file (file-readable-p file))
           ;; Not `image-type-from-file-header': it knows only the
           ;; types this Emacs can show.
           (when-let* ((type (image-type-from-data
                              (with-temp-buffer
                                (set-buffer-multibyte nil)
                                (insert-file-contents-literally file nil 0 256)
                                (buffer-string)))))
             (format "%s.%s" (or name "attachment")
                     (if (eq type 'jpeg) "jpg" (symbol-name type))))))))

(defun beeper-msg--name-needed (file att)
  "Return the name FILE should have as attachment ATT, or nil if it is fine.
The server keeps media under names without an extension, which defeats
`auto-mode-alist', mailcap viewers and upload type guessing."
  (and (not (file-name-extension file))
       (beeper-msg--wanted-name att file)))

(defun beeper-msg--file-at-hand (att)
  "Return a local file holding attachment ATT if one needs no fetching, or nil.
That is a file of a server on this machine, or a picture already
fetched to be shown."
  (when-let* ((url (beeper-msg--attachment-url att)))
    (or (and (beeper-api-local-p) (beeper-msg--server-path url))
        (beeper-image-cached-file url))))

;; A hard link, not a symbolic one: a viewer that cannot follow a symbolic
;; link resolves it and gets the server's name, which has no extension.
;; Windows opening a file inside WSL is one such viewer.
(defun beeper-msg--link (file dir name)
  "Return a hard link to FILE named NAME in directory DIR, made if needed.
Where FILE is on another file system it is copied instead."
  (let ((link (expand-file-name name dir)))
    (make-directory dir t)
    (unless (file-exists-p link)
      (condition-case nil
          (add-name-to-file file link)
        (file-error (copy-file file link))))
    link))

(defun beeper-msg--remove-open-dir ()
  "Delete the directory of links to opened attachments."
  (when (and beeper-msg--open-dir (file-directory-p beeper-msg--open-dir))
    (delete-directory beeper-msg--open-dir t))
  (setq beeper-msg--open-dir nil))

(defun beeper-msg--named-file (file att)
  "Return FILE, or a link to it named after attachment ATT.
The links stay until Emacs exits, since a viewer may still have them
open."
  (let ((name (beeper-msg--name-needed file att)))
    (if (not name)
        file
      (unless (and beeper-msg--open-dir (file-directory-p beeper-msg--open-dir))
        (setq beeper-msg--open-dir (make-temp-file "beeper-open" t))
        (add-hook 'kill-emacs-hook #'beeper-msg--remove-open-dir))
      (beeper-msg--link file (expand-file-name (md5 file) beeper-msg--open-dir)
                        name))))

(defun beeper-msg--server-path (url)
  "Return the file name on the server's machine URL stands for, or nil."
  (cond ((string-prefix-p "file://" url)
         (url-unhex-string (url-filename (url-generic-parse-url url))))
        ((file-name-absolute-p url) url)))

(defun beeper-msg--attachment-url (att)
  "Return the URL of attachment ATT's file, or nil if it has none."
  (let ((url (or (beeper-attachment-src-url att) (beeper-attachment-id att))))
    (and (stringp url) url)))

(defun beeper-msg--download-failed (att err)
  "Report that attachment ATT could not be downloaded, for ERR."
  (beeper-report 'download 'failed
                 (format "Could not download %s: %s"
                         (beeper-msg--attachment-label att)
                         (or (beeper-api-error-message err)
                             (beeper-api-error-kind err)))
                 :attachment att :error err))

(defun beeper-msg--fetch (att then)
  "Download attachment ATT and call THEN with the local file name.
Progress shows on ATT's line when point is on it."
  (let ((bounds (beeper-msg--part-bounds att))
        (ov nil))
    (when (and bounds
               (cl-some (lambda (o) (overlay-get o 'beeper-msg--progress))
                        (overlays-in (car bounds) (1+ (cdr bounds)))))
      (user-error "Already downloading"))
    (unless (beeper-msg--attachment-url att)
      (user-error "This attachment has no file"))
    (beeper-msg--local-file
     att
     (lambda (file)
       (when ov (delete-overlay ov))
       (funcall then file))
     (lambda (err)
       (when ov (delete-overlay ov))
       (beeper-msg--download-failed att err))
     (lambda ()
       (when bounds
         (setq ov (make-overlay (car bounds) (cdr bounds) nil t nil))
         (overlay-put ov 'beeper-msg--progress t)
         (overlay-put ov 'evaporate t)
         (overlay-put ov 'after-string
                      (propertize " downloading…" 'face 'shadow)))))))

(defun beeper-msg-attachment-file (attachment then &optional else)
  "Call THEN with a local file holding ATTACHMENT, downloading it if needed.
ATTACHMENT is a `beeper-attachment', such as the data of an
`attachment' or `picture' part (see `beeper-msg-part-at-point').  The
file's name has an extension matching its type; a link made to give it
one stays until Emacs exits.  A picture already shown is not fetched
again.  THEN may be called before this function returns.  When the
file cannot be had, ELSE is called with a `beeper-api-error'; without
ELSE, the failure is reported as `download' through `beeper-report'.
Return non-nil if the file is being fetched, THEN or ELSE to be called
once it has come or failed; nil if one of them has been called."
  (beeper-msg--local-file
   attachment
   (lambda (file)
     (funcall then (beeper-msg--named-file file attachment)))
   (lambda (err)
     (if else
         (funcall else err)
       (beeper-msg--download-failed attachment err)))))

(defun beeper-msg--local-file (att then else &optional fetching)
  "Call THEN with a local file holding attachment ATT, or ELSE with an error.
A file of a server on this machine, or a picture already fetched to be
shown, is given at once; anything else is fetched, after calling
FETCHING if given.  A file name from a server elsewhere names a file on
that machine, so the server is asked for it too.  The file's name may
not suit ATT; see `beeper-msg--named-file'.  ELSE receives a
`beeper-api-error'.  Return non-nil if the file is being fetched."
  (let* ((url (beeper-msg--attachment-url att))
         (path (and url (beeper-api-local-p) (beeper-msg--server-path url)))
         (cached (and url (not path) (beeper-image-cached-file url))))
    (cond ((not url)
           (funcall else (beeper-api-error--make
                          :kind 'parse :message "The attachment has no file"))
           nil)
          (path
           (if (file-readable-p path)
               (funcall then path)
             (funcall else (beeper-api-error--make
                            :kind 'parse
                            :message (format "No such file: %s" path))))
           nil)
          (cached (funcall then cached) nil)
          (t
           (when fetching (funcall fetching))
           (beeper-api-resolve-asset
            (if (file-name-absolute-p url) (concat "file://" url) url)
            :then then :else else)
           t))))

(defun beeper-msg-open-attachment (&optional attachment)
  "Download ATTACHMENT and open it with `beeper-open-file-function'.
Interactively, or when ATTACHMENT is nil, use the attachment at point."
  (interactive)
  (let ((att (or attachment (beeper-msg--attachment-at-point))))
    (beeper-msg--fetch
     att (lambda (file)
           (let ((file (beeper-msg--named-file file att)))
             (funcall beeper-open-file-function file
                      (beeper-msg--mime-type att file)))))))

(defun beeper-msg-save-attachment (&optional attachment file)
  "Download ATTACHMENT and copy it to FILE.
Interactively, or when they are nil, use the attachment at point and
read FILE in the minibuffer."
  (interactive)
  (let* ((att (or attachment (beeper-msg--attachment-at-point)))
         (name (file-name-nondirectory
                (or (beeper-msg--wanted-name att (beeper-msg--file-at-hand att))
                    "attachment")))
         (file (expand-file-name
                (or file (read-file-name "Save attachment to: "
                                         nil nil nil name)))))
    (when (file-directory-p file)
      (setq file (expand-file-name name file)))
    (when (and (file-exists-p file)
               (not (y-or-n-p (format "%s exists; overwrite? " file))))
      (user-error "Not saved"))
    (beeper-msg--fetch att (lambda (src)
                             (copy-file src file t)
                             (beeper-report 'save 'done (format "Saved %s" file)
                                            :attachment att :file file)))))

(defun beeper-msg-copy-attachment (&optional attachment)
  "Download ATTACHMENT and copy it with `beeper-msg-copy-attachment-function'.
Interactively, or when ATTACHMENT is nil, use the attachment at point."
  (interactive)
  (let ((att (or attachment (beeper-msg--attachment-at-point))))
    (beeper-msg--fetch
     att (lambda (file)
           (let ((file (beeper-msg--named-file file att)))
             (funcall beeper-msg-copy-attachment-function file)
             (beeper-report 'copy 'done
                            (format "Copied %s" (file-name-nondirectory file))
                            :what 'attachment :attachment att :file file))))))

;; Not `auto-mode-alist': doc-view claims PDF and Office files there even
;; without a converter to show them, and then displays the raw bytes.
(defun beeper-msg--native-p (file mime-type)
  "Return non-nil if Emacs displays FILE of MIME-TYPE itself."
  (or (image-supported-file-p file)
      (and mime-type (string-prefix-p "text/" mime-type))))

(defun beeper-open-file-default (file mime-type)
  "Open FILE of MIME-TYPE in Emacs if it can display it, else externally.
External viewers come from mailcap and run asynchronously; without one
the file is visited anyway."
  (let ((viewer (and (not (beeper-msg--native-p file mime-type))
                     mime-type
                     (progn (mailcap-parse-mailcaps)
                            (mailcap-mime-info mime-type)))))
    (if (stringp viewer)
        (let ((quoted (shell-quote-argument (expand-file-name file))))
          ;; A pipe: openers such as xdg-open start the viewer and exit,
          ;; and a pty's hangup at their exit kills the viewer (Bug#44824).
          (make-process
           :name "beeper-open"
           :connection-type 'pipe
           :noquery t
           :command
           (list shell-file-name shell-command-switch
                 (if (string-search "%s" viewer)
                     (string-replace "%s" quoted
                                     (replace-regexp-in-string
                                      "['\"]%s['\"]" "%s" viewer t t))
                   (concat viewer " " quoted)))))
      (find-file file))))

;;;; Commands on messages

(defconst beeper-msg--other-emoji "Other emoji…"
  "The reaction choice that reads any emoji by name.")

(defconst beeper-msg--editable-types '("TEXT" "IMAGE" "VIDEO" "AUDIO" "VOICE" "FILE")
  "Message types whose text can be edited.")

(defvar beeper-msg--emoji-names nil
  "Alist of emoji name to emoji string, built on first use.")

(defun beeper-msg--targets (msgs)
  "Return MSGS as a list, or the message at point when MSGS is nil."
  (cond ((beeper-msg-p msgs) (list msgs))
        (msgs msgs)
        ((beeper-msg-at-point) (list (beeper-msg-at-point)))
        (t (user-error "No message at point"))))

(defun beeper-msg--one (msgs verb)
  "Return the only message of MSGS, or complain that VERB takes one."
  (let ((msgs (beeper-msg--targets msgs)))
    (when (cdr msgs)
      (user-error "Can only %s one message at a time" verb))
    (car msgs)))

(defun beeper-msg--chat (msg)
  "Return the `beeper-chat' MSG belongs to, or nil."
  (beeper-store-chat (beeper-msg-chat-id msg)))

(defun beeper-msg--network (chat)
  "Return CHAT's network name for messages to the user."
  (or (and chat (beeper-chat-network chat)) "this network"))

(defun beeper-msg--allowed-p (chat key)
  "Return non-nil if CHAT's capabilities allow KEY.
A chat that lists no capabilities (Matrix rooms) allows everything."
  (let ((caps (and chat (beeper-chat-capabilities chat))))
    (or (null caps)
        (let ((value (alist-get key caps)))
          (or (eq value t) (and (numberp value) (> value 0)))))))

(defun beeper-msg--require (chat key what)
  "Signal a user error unless CHAT has capability KEY.
WHAT names the action, as in \"editing messages\"."
  (unless (beeper-msg--allowed-p chat key)
    (user-error "%s does not allow %s in this chat"
                (beeper-msg--network chat) what)))

(defun beeper-msg--check-age (msg chat key what)
  "Signal a user error if MSG is too old for CHAT's capability KEY.
WHAT names the action."
  (let ((limit (alist-get key (and chat (beeper-chat-capabilities chat)))))
    (when (and (numberp limit) (> limit 0) (beeper-msg-time msg)
               (> (- (float-time) (beeper-msg-time msg)) limit))
      (user-error "Too old for %s: %s allows it for %s"
                  what (beeper-msg--network chat)
                  (format-seconds "%Y, %D, %H, %M%z" limit)))))

(defun beeper-msg--refuse-request (chat)
  "Signal a user error if CHAT is a message request.
On most networks writing into a request accepts it."
  (when (and chat (beeper-chat-request-p chat))
    (user-error "This is a message request; accept it first")))

(defun beeper-msg--refuse-exited (chat)
  "Signal a user error if the user is no longer in CHAT."
  (when (and chat (beeper-chat-exited-p chat))
    (user-error "You are no longer in this chat")))

(defun beeper-msg--require-ready ()
  "Signal a user error unless the connection is ready."
  (unless (beeper-store-ready-p)
    (user-error "Not connected; not sent")))

(defun beeper-msg--name-in (chat user-id)
  "Return the display name of USER-ID among CHAT's participants."
  (or (and chat
           (let ((user (cl-find user-id (beeper-chat-participants chat)
                                :key #'beeper-user-id :test #'equal)))
             (and user (beeper-user-name user))))
      user-id))

(defun beeper-msg--refuse-outgoing (msgs)
  "Signal a user error if one of MSGS has not been shown by the server.
The server knows no such message by the ID it has here."
  (when (cl-some #'beeper-msg-outgoing msgs)
    (user-error "This message has not reached the server yet")))

(defun beeper-msg--require-input (fn)
  "Make sure the input area function FN is defined."
  (unless (fboundp fn)
    (require 'beeper-input nil t))
  (unless (fboundp fn)
    (user-error "The input area is not available")))

(defun beeper-msg-reply (&optional msgs)
  "Start a reply to the message in MSGS, by default the one at point."
  (interactive)
  (let* ((msg (beeper-msg--one msgs "reply to"))
         (chat (beeper-msg--chat msg)))
    (beeper-msg--refuse-outgoing (list msg))
    (beeper-msg--require chat 'reply "replies")
    (beeper-msg--require-input 'beeper-input-start-reply)
    (beeper-input-start-reply msg)))

(defun beeper-msg-edit (&optional msgs)
  "Start editing the own message in MSGS, by default the one at point."
  (interactive)
  (let* ((msg (beeper-msg--one msgs "edit"))
         (chat (beeper-msg--chat msg)))
    (beeper-msg--refuse-outgoing (list msg))
    (unless (beeper-msg-sender-p msg)
      (user-error "Only your own messages can be edited"))
    (when (beeper-msg-deleted-p msg)
      (user-error "This message is deleted"))
    (unless (member (beeper-msg-type msg) beeper-msg--editable-types)
      (user-error "This kind of message cannot be edited"))
    (beeper-msg--require chat 'edit "editing messages")
    (beeper-msg--check-age msg chat 'editMaxAge "editing")
    (beeper-msg--require-input 'beeper-input-start-edit)
    (beeper-input-start-edit msg)))

(defun beeper-msg--remove-outgoing (msgs)
  "Remove MSGS, own messages that failed before the server had them.
Nothing of them is on the server, so nothing is deleted there."
  (unless (cl-every (lambda (msg)
                      (and (beeper-msg-outgoing msg)
                           (beeper-store-outgoing-failed-p msg)))
                    msgs)
    (user-error "This message is still being sent"))
  (if (not (y-or-n-p (if (cdr msgs)
                         (format "Remove %d unsent messages? " (length msgs))
                       "Remove this unsent message? ")))
      (beeper-report 'delete 'cancelled "Not removed"
                     :chat (beeper-msg--chat (car msgs)) :message msgs)
    (mapc #'beeper-store-drop-outgoing msgs)
    (beeper-report 'delete 'done "Removed"
                   :chat (beeper-msg--chat (car msgs)) :message msgs)))

(defun beeper-msg-delete (&optional msgs)
  "Delete own MSGS, by default the message at point, for everyone.
Beeper cannot delete a message only for you, so others' messages are
refused, and the question says that everyone loses the message.  A
message that failed before the server had it is only removed here."
  (interactive)
  (let* ((msgs (beeper-msg--targets msgs))
         (chat (beeper-msg--chat (car msgs))))
    (if (cl-some #'beeper-msg-outgoing msgs)
        (beeper-msg--remove-outgoing msgs)
      (unless (cl-every #'beeper-msg-sender-p msgs)
        (user-error "Beeper cannot delete messages only for you; \
only your own messages can be deleted, for everyone"))
      (when (cl-some #'beeper-msg-deleted-p msgs)
        (user-error "Already deleted"))
      (beeper-msg--refuse-exited chat)
      (beeper-msg--require chat 'delete "deleting messages")
      (dolist (msg msgs)
        (beeper-msg--check-age msg chat 'deleteMaxAge "deleting"))
      (beeper-msg--require-ready)
      (if (not (yes-or-no-p
                (if (cdr msgs)
                    (format "Delete %d messages for everyone in the chat? "
                            (length msgs))
                  "Delete this message for everyone in the chat? ")))
          (beeper-report 'delete 'cancelled "Not deleted"
                         :chat chat :message msgs)
        (beeper-msg--require-ready)
        (dolist (msg msgs)
          (beeper-api-delete
           (beeper-msg-chat-id msg) (beeper-msg-id msg) :for-everyone t
           :then (lambda (_)
                   (beeper-report 'delete 'done "Deleted"
                                  :chat chat :message msg))
           :else (beeper-report-on-error 'delete "delete"
                                         :chat chat :message msg)))))))

(defun beeper-msg--own-reactions (msg self-ids)
  "Return the reaction keys on MSG given by one of SELF-IDS."
  (delete-dups
   (cl-loop for r in (beeper-msg-reactions msg)
            when (member (beeper-reaction-participant-id r) self-ids)
            collect (beeper-reaction-key r))))

(defun beeper-msg--emoji-names ()
  "Return an alist of emoji name to emoji, from the function `ucs-names'."
  (or beeper-msg--emoji-names
      (setq beeper-msg--emoji-names
            (let ((names nil))
              (maphash (lambda (name char)
                         (when (eq (aref char-script-table char) 'emoji)
                           (push (cons (downcase name) (string char)) names)))
                       (ucs-names))
              (sort names (lambda (a b) (string< (car a) (car b))))))))

(defun beeper-msg--read-emoji ()
  "Read an emoji by name and return it as a string."
  (let* ((names (beeper-msg--emoji-names))
         (name (completing-read "Emoji: " names nil t)))
    (or (cdr (assoc name names))
        (user-error "No emoji chosen"))))

(defun beeper-msg--emoji-name (emoji)
  "Return the name of EMOJI, a string, or nil.
The names are the ones `emoji-insert' shows, such as \"red heart\";
failing those, the Unicode name of its first character."
  (or (emoji-describe emoji)
      (let ((name (and (> (length emoji) 0)
                       (get-char-code-property (aref emoji 0) 'name))))
        (and name (downcase name)))))

(defun beeper-msg--read-reaction (chat own)
  "Read a reaction key for CHAT, where OWN are the user's current ones."
  (let* ((allowed (alist-get 'allowedReactions
                             (and chat (beeper-chat-capabilities chat))))
         (choices (delete-dups
                   (append (or allowed beeper-msg-favorite-reactions) own
                           (and (not allowed)
                                (list beeper-msg--other-emoji)))))
         (completion-extra-properties
          (list :annotation-function
                (lambda (key)
                  (let ((name (and (not (equal key beeper-msg--other-emoji))
                                   (beeper-msg--emoji-name key)))
                        (yours (and (member key own) "(yours: removes it)")))
                    (and (or name yours)
                         (concat "  " (string-join (delq nil (list name yours))
                                                   " ")))))))
         (key (completing-read "React with: " choices nil (and allowed t))))
    (cond ((string-empty-p key) (user-error "No reaction chosen"))
          ((equal key beeper-msg--other-emoji) (beeper-msg--read-emoji))
          (t key))))

(defun beeper-msg-react (&optional msgs key)
  "React to MSGS, by default the message at point, with KEY.
Interactively KEY is read: the chat's allowed reactions when it limits
them, otherwise `beeper-msg-favorite-reactions' and any emoji by name.
A KEY the user already reacted with is removed instead.  When the chat
allows one reaction per person, a new one replaces the old."
  (interactive)
  (let* ((msgs (beeper-msg--targets msgs))
         (chat (beeper-msg--chat (car msgs)))
         (self-ids (beeper-store-self-ids chat))
         (limit (alist-get 'reactionCount
                           (and chat (beeper-chat-capabilities chat)))))
    (beeper-msg--refuse-outgoing msgs)
    (beeper-msg--refuse-exited chat)
    (beeper-msg--refuse-request chat)
    (beeper-msg--require chat 'reaction "reactions")
    (beeper-msg--require-ready)
    (let ((key (or key (beeper-msg--read-reaction
                        chat (beeper-msg--own-reactions (car msgs) self-ids))))
          (notes nil)
          (refused nil))
      (beeper-msg--require-ready)
      (dolist (msg msgs)
        (let ((own (beeper-msg--own-reactions msg self-ids))
              (chat-id (beeper-msg-chat-id msg))
              (id (beeper-msg-id msg)))
          (cond
           ((member key own)
            (beeper-api-unreact chat-id id key
                                :then (lambda (_)
                                        (beeper-report 'unreact 'done
                                                       (format "Removed %s" key)
                                                       :chat chat :message msg
                                                       :reaction key))
                                :else (beeper-report-on-error
                                       'unreact "remove the reaction"
                                       :chat chat :message msg :reaction key)))
           ((and (numberp limit) (> limit 1) (>= (length own) limit))
            (setq refused t)
            (push (format "You already gave %d reactions, the most this chat \
allows; remove one first" limit)
                  notes))
           (t
            (when (and (eql limit 1) own)
              (push (format "Replacing your %s with %s" (car own) key) notes))
            (beeper-api-react chat-id id key
                              :then (lambda (_)
                                      (beeper-report 'react 'done
                                                     (unless notes
                                                       (format "Reacted %s" key))
                                                     :chat chat :message msg
                                                     :reaction key))
                              :else (beeper-report-on-error
                                     'react "react"
                                     :chat chat :message msg :reaction key))))))
      (when notes
        (beeper-report 'react (if refused 'refused 'progress)
                       (string-join (nreverse notes) "; ")
                       :chat chat :message msgs :reaction key)))))

(defun beeper-msg-copy-text (&optional msgs)
  "Copy what is at point: a region, a link, a code block or a message.
With an active region, copy its text.  With point on a link, copy its
address.  With point in a code block, copy the code.  Otherwise copy
the text of the message at point as Markdown.

From Lisp, MSGS is a message or a list of messages whose text is
copied as Markdown, joined by blank lines, whatever is at point."
  (interactive)
  (let ((url (and (not msgs) (get-text-property (point) 'beeper-url)))
        (code (and (not msgs)
                   (get-text-property (point) 'beeper-html-code-block))))
    (cond
     ((and (not msgs) (use-region-p))
      (kill-new (buffer-substring-no-properties (region-beginning)
                                                (region-end)))
      (deactivate-mark)
      (beeper-report 'copy 'done "Copied the region" :what 'region))
     ((stringp url)
      (kill-new url)
      (beeper-report 'copy 'done (format "Copied link %s" url) :what 'link))
     ((stringp code)
      (kill-new code)
      (beeper-report 'copy 'done "Copied the code block" :what 'code))
     (t
      (let* ((msgs (beeper-msg--targets msgs))
             (texts (delq nil
                          (mapcar
                           (lambda (msg)
                             (let ((text (beeper-msg-text msg)))
                               (and text (not (beeper-msg-deleted-p msg))
                                    (not (string-empty-p text))
                                    (beeper-html-to-markdown text))))
                           msgs))))
        (unless texts
          (user-error "No text to copy"))
        (kill-new (string-join texts "\n\n"))
        (beeper-report 'copy 'done
                       (format "Copied %d message%s" (length texts)
                               (if (cdr texts) "s" ""))
                       :what 'message :message msgs))))))

(defun beeper-msg--permalink (msg)
  "Return the matrix.to link of MSG, or nil without its event ID."
  (let ((event (alist-get 'eventID (beeper-msg-raw msg))))
    (and (stringp event)
         (format "https://matrix.to/#/%s/%s" (beeper-msg-chat-id msg) event))))

(defun beeper-msg-copy-link (&optional msgs)
  "Copy a matrix.to link to MSGS, by default the message at point.
The link needs the message's Matrix event ID, which only a server with
a recent beeper.el patch reports."
  (interactive)
  (let* ((msgs (beeper-msg--targets msgs))
         (links (mapcar #'beeper-msg--permalink msgs)))
    (beeper-msg--refuse-outgoing msgs)
    (when (memq nil links)
      (user-error "A link to a message needs a newer beeper.el server patch"))
    (kill-new (string-join links "\n"))
    (beeper-report 'copy 'done (format "Copied %s" (string-join links " "))
                   :what 'message-link :message msgs)))

(defun beeper-msg--chat-candidates ()
  "Return an alist of display string to chat for choosing a target.
Unread chats come first, then by last activity.  Read-only chats,
chats the user is no longer in, and message requests, which writing to
would accept, are left out, and so are members of merged chats, which
their merged chat stands for."
  (let ((chats (sort (cl-remove-if (lambda (chat)
                                     (or (beeper-chat-read-only-p chat)
                                         (beeper-chat-exited-p chat)
                                         (beeper-chat-request-p chat)))
                                   (beeper-store-listed-chats))
                     (lambda (a b)
                       (let ((ua (or (> (beeper-chat-unread-count a) 0)
                                     (beeper-chat-marked-unread-p a)))
                             (ub (or (> (beeper-chat-unread-count b) 0)
                                     (beeper-chat-marked-unread-p b))))
                         (if (eq (not ua) (not ub))
                             (> (or (beeper-chat-last-activity a) 0)
                                (or (beeper-chat-last-activity b) 0))
                           ua)))))
        (seen (make-hash-table :test #'equal))
        (result nil))
    (dolist (chat chats)
      (let ((label (format "%s (%s)" (beeper-chat-title chat)
                           (beeper-network-chat-name chat))))
        (when (gethash label seen)
          (setq label (format "%s <%s>" label (beeper-chat-id chat))))
        (puthash label t seen)
        (push (cons label chat) result)))
    (nreverse result)))

(defun beeper-msg--read-chat (prompt)
  "Read a chat with completion using PROMPT, keeping the candidates' order."
  (let* ((candidates (beeper-msg--chat-candidates))
         (choice (completing-read
                  prompt
                  (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity)
                                   (cycle-sort-function . identity))
                      (complete-with-action action candidates string pred)))
                  nil t)))
    (or (cdr (assoc choice candidates))
        (user-error "No chat chosen"))))

(defun beeper-msg--resolve-file (att then else)
  "Fetch attachment ATT to a local file with a proper name.
THEN receives the file name and a function that removes any temporary
copy made for it; ELSE receives a `beeper-api-error'."
  (beeper-msg--local-file
   att
   (lambda (file)
     (let ((name (beeper-msg--name-needed file att)))
       (if (not name)
           (funcall then file #'ignore)
         (let ((dir (make-temp-file "beeper-forward" t)))
           (funcall then (beeper-msg--link file dir name)
                    (lambda () (delete-directory dir t)))))))
   else))

(defun beeper-msg--forward-attachment (att chat-id text then else)
  "Re-upload attachment ATT and send it to CHAT-ID with caption TEXT.
Then call THEN, or ELSE with a `beeper-api-error'."
  (beeper-msg--resolve-file
   att
   (lambda (file cleanup)
     (beeper-api-upload
      file
      :mime-type (beeper-attachment-mime-type att)
      :then (lambda (response)
              (funcall cleanup)
              (let ((upload-id (alist-get 'uploadID response)))
                (if (not upload-id)
                    ;; The server answers 200 with only `error' when
                    ;; it refuses a file.
                    (funcall else
                             (beeper-api-error--make
                              :kind 'parse
                              :message (format "The upload was refused: %s"
                                               (or (alist-get 'error response)
                                                   "no upload ID returned"))))
                  (beeper-api-send chat-id text :upload-id upload-id
                                   :then (lambda (_) (funcall then))
                                   :else else))))
      :else (lambda (err)
              (funcall cleanup)
              (funcall else err))))
   else))

(defun beeper-msg--forward-one (msg chat-id then else)
  "Send a copy of MSG to CHAT-ID, then call THEN, or ELSE with an error.
A message can be sent with one attachment only, so each of MSG's
attachments goes as a message of its own, the first with MSG's text
as its caption."
  (let ((text (let ((html (beeper-msg-text msg)))
                (and html (not (string-empty-p html))
                     (beeper-html-to-markdown html))))
        (atts (beeper-msg-attachments msg)))
    (if (not atts)
        (beeper-api-send chat-id text :then (lambda (_) (funcall then))
                         :else else)
      (cl-labels ((next (rest text)
                    (if (null rest)
                        (funcall then)
                      (beeper-msg--forward-attachment
                       (car rest) chat-id text
                       (lambda () (next (cdr rest) nil))
                       else))))
        (next atts text)))))

(defun beeper-msg-forward (&optional msgs chat-id)
  "Send a copy of MSGS, by default the message at point, to CHAT-ID.
Interactively the chat is read with completion.  Beeper has no
forwarding, so the recipient sees a new message from you: the text as
Markdown and each attachment re-uploaded, the first with the text as
its caption.  A message with several attachments arrives as several
messages."
  (interactive)
  (let ((msgs (beeper-msg--targets msgs)))
    (beeper-msg--refuse-outgoing msgs)
    (when (cl-some #'beeper-msg-deleted-p msgs)
      (user-error "Cannot forward a deleted message"))
    (unless (cl-every (lambda (m) (or (beeper-msg-attachments m)
                                      (not (string-empty-p
                                            (or (beeper-msg-text m) "")))))
                      msgs)
      (user-error "Nothing to forward"))
    (beeper-msg--require-ready)
    (let* ((chat-id (or chat-id
                        (beeper-chat-id
                         (beeper-msg--read-chat
                          "Send a copy to (not shown as forwarded): "))))
           (target (beeper-store-chat chat-id))
           (title (if target (beeper-chat-title target) chat-id)))
      (beeper-msg--require-ready)
      (cl-labels ((next (rest)
                    (cond
                     ((null rest)
                      (beeper-report 'forward 'done
                                     (format "Sent a copy to %s" title)
                                     :chat target :message msgs))
                     ((not (beeper-store-ready-p))
                      (beeper-report 'forward 'failed
                                     (format "Not connected; %d of %d messages \
not sent" (length rest) (length msgs))
                                     :chat target :message msgs))
                     (t
                      (beeper-msg--forward-one
                       (car rest) chat-id
                       (lambda () (next (cdr rest)))
                       (beeper-report-on-error 'forward "forward"
                                               :chat target :message msgs))))))
        (next msgs)))))

;;;; Polls

(defun beeper-msg--poll-ctx (chat)
  "Return a context for describing a poll in CHAT."
  (list :sender-name (lambda (id) (beeper-msg--name-in chat id))
        :self-ids (beeper-store-self-ids chat)))

(defun beeper-msg--poll-at (msgs)
  "Return the poll message among MSGS, by default the one at point."
  (let ((msg (beeper-msg--one msgs "vote in")))
    (unless (beeper-msg-poll msg)
      (user-error "Not a poll"))
    msg))

(defun beeper-msg-poll-voters (&optional msgs)
  "Show the votes and voters of the poll in MSGS, by default at point."
  (interactive)
  (let ((msg (beeper-msg--poll-at msgs)))
    (message "%s" (beeper-msg--describe-poll
                   msg (or (and (null msgs) (beeper-msg-context-at (point)))
                           (beeper-msg--poll-ctx (beeper-msg--chat msg)))))))

(defconst beeper-msg--withdraw "Withdraw my vote"
  "The choice that withdraws the user's vote in a poll.")

(defun beeper-msg--poll-labels (poll)
  "Return an alist of a unique label to answer ID for POLL's answers.
An empty or repeated answer text gets a number, and so does one that
reads like the choice that withdraws a vote."
  (let ((labels nil)
        (n 0))
    (dolist (answer (beeper-poll-answers poll))
      (cl-incf n)
      (let* ((text (string-trim (or (cdr answer) "")))
             (label text)
             (k n))
        (while (or (string-empty-p label) (assoc label labels)
                   (equal label beeper-msg--withdraw))
          (setq label (string-trim (format "%s (%d)" text k))
                k (1+ k)))
        (push (cons label (car answer)) labels)))
    (nreverse labels)))

(defun beeper-msg--read-votes (poll labels mine)
  "Read answer IDs for POLL; LABELS from `beeper-msg--poll-labels'.
MINE are the IDs of the answers the user voted for.  Return the IDs
chosen, or nil to withdraw the vote."
  (let* ((max (beeper-poll-max-selections poll))
         (multi (and (numberp max) (> max 1)))
         (responses (beeper-poll-responses poll))
         (choices (append (mapcar #'car labels)
                          (and mine (list beeper-msg--withdraw))))
         (annotate
          (lambda (label)
            (let ((id (cdr (assoc label labels))))
              (and id
                   (let ((n (length (cdr (assoc id responses)))))
                     (format "  %d vote%s%s" n (if (= n 1) "" "s")
                             (if (member id mine) ", your vote" "")))))))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata (annotation-function . ,annotate)
                                 (display-sort-function . identity))
                    (complete-with-action action choices string pred))))
         (yours (and mine
                     (format " (yours: %s)"
                             (mapconcat (lambda (id) (car (rassoc id labels)))
                                        mine ", "))))
         (question (or (beeper-poll-question poll) "the poll")))
    (if multi
        ;; Answers may contain commas, the usual separator.
        (let* ((commas (cl-some (lambda (l) (string-search "," l)) choices))
               (crm-separator (if commas "[ \t]*;[ \t]*" crm-separator))
               (picked (completing-read-multiple
                        (format "Vote in \"%s\", up to %d%s%s: " question max
                                (if commas ", separated by ;" "")
                                (or yours ""))
                        table nil t)))
          (cond ((member beeper-msg--withdraw picked)
                 (when (cdr picked)
                   (user-error "Withdrawing cannot be combined with answers"))
                 nil)
                ((null picked) (user-error "Nothing chosen; not voted"))
                ((> (length (delete-dups (copy-sequence picked))) max)
                 (user-error "Choose at most %d answers" max))
                (t (delete-dups (mapcar (lambda (l) (cdr (assoc l labels)))
                                        picked)))))
      (let ((pick (completing-read (format "Vote in \"%s\"%s: " question
                                           (or yours ""))
                                   table nil t)))
        (cond ((equal pick beeper-msg--withdraw) nil)
              ((string-empty-p pick) (user-error "Nothing chosen; not voted"))
              (t (list (cdr (assoc pick labels)))))))))

(defun beeper-msg-poll-vote (&optional msgs)
  "Vote in the poll in MSGS, by default the one at point.
Choosing again replaces your vote; you can also withdraw it.  The new
counts appear when the server sends the poll again.  Needs the
beeper.el server patch."
  (interactive)
  (let* ((msg (beeper-msg--poll-at msgs))
         (poll (beeper-msg-poll msg))
         (chat (beeper-msg--chat msg)))
    (unless (beeper-store-patched-p)
      (user-error "Voting in polls needs the beeper.el server patch"))
    (beeper-msg--refuse-exited chat)
    (beeper-msg--refuse-request chat)
    (when (beeper-poll-final-p poll)
      (user-error "This poll is closed"))
    (unless (beeper-store-ready-p)
      (user-error "Not connected; not voted"))
    (let* ((labels (beeper-msg--poll-labels poll))
           (self-ids (beeper-store-self-ids chat))
           (mine (cl-loop for (id . voters) in (beeper-poll-responses poll)
                          when (and (rassoc id labels)
                                    (cl-intersection voters self-ids
                                                     :test #'equal))
                          collect id))
           (ids (beeper-msg--read-votes poll labels mine)))
      (unless (beeper-store-ready-p)
        (user-error "Not connected; not voted"))
      (beeper-api-poll-vote
       (beeper-msg-chat-id msg) (beeper-msg-id msg) ids
       :then (lambda (_)
               (beeper-report 'vote 'done
                              (if ids
                                  (format "Voted for %s"
                                          (mapconcat
                                           (lambda (id) (car (rassoc id labels)))
                                           ids ", "))
                                "Vote withdrawn")
                              :chat chat :message msg :answers ids))
       :else (beeper-report-on-error 'vote "vote" :chat chat :message msg)))))

;;;; Details

(defun beeper-msg--insert-details (msg &optional origin)
  "Insert the details of MSG into the current buffer.
ORIGIN is the printing context of the buffer MSG was taken from, or
nil; it tells who read MSG, see `beeper-msg-insert'."
  (let* ((chat (beeper-msg--chat msg))
         (self-ids (beeper-store-self-ids chat))
         (ctx (list :sender-name (lambda (id) (beeper-msg--name-in chat id))
                    :self-ids self-ids
                    :read-p (plist-get origin :read-p)
                    :readers (plist-get origin :readers)))
         (time (lambda (s) (if s (format-time-string "%F %T" s) "unknown"))))
    (insert (format "From: %s <%s>\n"
                    (beeper-msg--name ctx (beeper-msg-sender-id msg)
                                      (beeper-msg-sender-name msg))
                    (or (beeper-msg-sender-id msg) "?"))
            (format "Chat: %s\n" (if chat (beeper-chat-title chat)
                                   (beeper-msg-chat-id msg)))
            (format "Time: %s\n" (funcall time (beeper-msg-time msg))))
    (when (beeper-msg-edited-time msg)
      (insert (format "Edited: %s\n" (funcall time (beeper-msg-edited-time msg)))))
    (when (beeper-msg-deleted-p msg)
      (insert "Deleted\n"))
    (when (beeper-msg-sender-p msg)
      (insert (format "Status: %s\n" (beeper-msg-describe-status msg ctx))))
    (when (beeper-msg-reactions msg)
      (insert "Reactions:\n")
      (dolist (group (beeper-msg--reaction-groups msg))
        (insert (format "  %s %s\n" (car group)
                        (beeper-msg--names ctx (cdr group))))))
    (when-let* ((poll (beeper-msg-poll msg)))
      (insert (format "Poll: %s%s\n" (or (beeper-poll-question poll) "")
                      (if (beeper-poll-final-p poll) " (closed)" "")))
      (dolist (answer (beeper-poll-answers poll))
        (let ((voters (cdr (assoc (car answer) (beeper-poll-responses poll)))))
          (insert (format "  %s: %d%s\n" (or (cdr answer) "") (length voters)
                          (if voters
                              (concat " (" (beeper-msg--names ctx voters) ")")
                            ""))))))
    (when (beeper-msg-attachments msg)
      (insert "Attachments:\n")
      (dolist (att (beeper-msg-attachments msg))
        (insert "  " (beeper-msg--attachment-label att)
                (let ((mime (beeper-attachment-mime-type att)))
                  (if (and mime (not (string-empty-p mime)))
                      (format " (%s)" mime)
                    ""))
                "\n")))
    (insert "Raw:\n"
            (let ((json-encoding-pretty-print t))
              (json-encode (beeper-msg-raw msg)))
            "\n")))

(defun beeper-msg-details (&optional msgs)
  "Show the details of MSGS, by default the message at point."
  (interactive)
  (let ((msgs (beeper-msg--targets msgs))
        (origin (beeper-msg-context-at (point)))
        (buffer (get-buffer-create "*Beeper message*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (dolist (msg msgs)
          (unless (bobp) (insert "\n"))
          (beeper-msg--insert-details msg origin))
        (goto-char (point-min)))
      (special-mode))
    (pop-to-buffer buffer)
    buffer))

;;;; The message menu

(defun beeper-msg--age-ok-p (msg chat key)
  "Return non-nil unless MSG is too old for CHAT's capability KEY."
  (let ((limit (alist-get key (and chat (beeper-chat-capabilities chat)))))
    (not (and (numberp limit) (> limit 0) (beeper-msg-time msg)
              (> (- (float-time) (beeper-msg-time msg)) limit)))))

(defun beeper-msg-can-p (action msg)
  "Return non-nil if ACTION can be done to MSG.
ACTION is one of `reply', `react', `forward', `edit', `delete',
`copy-text', `copy-link', `vote', `voters', `attachment' and `details'.
This is what the message menu offers; the commands themselves say why
they refuse.  Nothing that writes into the chat is offered in a chat
the user is no longer in, and no answer in a message request.  A
read-only chat has no input, so replying and editing are not offered
there; reacting, deleting and voting are, as whether the chat takes
them depends on power levels the API does not report.  A message the
server has not shown yet can only be copied and looked at, and
deleted, which only removes it here, once it failed."
  (let* ((chat (beeper-msg--chat msg))
         (live (not (beeper-msg-deleted-p msg)))
         (request (and chat (beeper-chat-request-p chat)))
         (exited (and chat (beeper-chat-exited-p chat)))
         (read-only (and chat (beeper-chat-read-only-p chat)))
         (text (let ((text (beeper-msg-text msg)))
                 (and text (not (string-empty-p text))))))
    (if (beeper-msg-outgoing msg)
        (pcase action
          ('copy-text text)
          ('delete (beeper-store-outgoing-failed-p msg))
          ('details t))
      (pcase action
        ('reply (and live (not request) (not exited) (not read-only)
                     (beeper-msg--allowed-p chat 'reply)))
        ('react (and live (not request) (not exited)
                    (beeper-msg--allowed-p chat 'reaction)))
        ('forward (and live (or text (beeper-msg-attachments msg)) t))
        ('edit (and live (not exited) (not read-only) (beeper-msg-sender-p msg)
                    (member (beeper-msg-type msg) beeper-msg--editable-types)
                    (beeper-msg--allowed-p chat 'edit)
                    (beeper-msg--age-ok-p msg chat 'editMaxAge)))
        ('delete (and live (not exited) (beeper-msg-sender-p msg)
                      (beeper-msg--allowed-p chat 'delete)
                      (beeper-msg--age-ok-p msg chat 'deleteMaxAge)))
        ('copy-text (and live text))
        ('copy-link (and (beeper-msg--permalink msg) t))
        ('vote (let ((poll (beeper-msg-poll msg)))
                 (and poll live (not request) (not exited)
                      (beeper-store-patched-p)
                      (not (beeper-poll-final-p poll)))))
        ('voters (and (beeper-msg-poll msg) t))
        ('attachment (and live (beeper-msg-attachments msg) t))
        ('details t)))))

(defun beeper-msg--menu-any (actions)
  "Return non-nil if one of ACTIONS can be done to the menu's message.
A section of the menu with nothing to offer is left out."
  (let ((msg (transient-scope)))
    (cl-some (lambda (action) (beeper-msg-can-p action msg)) actions)))

(defun beeper-msg--menu-title ()
  "Return the title of the message menu: whose message, and when."
  (let ((msg (transient-scope)))
    (format "Message from %s%s"
            (if (beeper-msg-sender-p msg) "you" (beeper-msg-sender-name msg))
            (if (beeper-msg-time msg)
                (format-time-string ", %a %e %b %H:%M" (beeper-msg-time msg))
              ""))))

(defun beeper-msg--menu-attachment ()
  "Return the attachment at point, or else the first of the menu's message."
  (or (beeper-msg-attachment-at-point)
      (car (beeper-msg-attachments (transient-scope)))))

(transient-define-suffix beeper-msg-menu-open-attachment ()
  "Open the attachment at point, or the message's first."
  (interactive)
  (beeper-msg-open-attachment (beeper-msg--menu-attachment)))

(transient-define-suffix beeper-msg-menu-save-attachment ()
  "Save the attachment at point, or the message's first."
  (interactive)
  (beeper-msg-save-attachment (beeper-msg--menu-attachment)))

(transient-define-suffix beeper-msg-menu-copy-attachment ()
  "Copy the attachment at point, or the message's first."
  (interactive)
  (beeper-msg-copy-attachment (beeper-msg--menu-attachment)))

(transient-define-prefix beeper-msg-menu (msg)
  "Act on MSG, the message at point, offering only what it allows."
  [:description beeper-msg--menu-title
   ["Answer"
    :if (lambda () (beeper-msg--menu-any '(reply react forward)))
    ("r" "Reply" beeper-msg-reply :if (lambda () (beeper-msg-can-p 'reply (transient-scope))))
    ("!" "React" beeper-msg-react :if (lambda () (beeper-msg-can-p 'react (transient-scope))))
    ("f" "Send a copy to another chat" beeper-msg-forward
     :if (lambda () (beeper-msg-can-p 'forward (transient-scope))))]
   ["Change"
    :if (lambda () (beeper-msg--menu-any '(edit delete)))
    ("e" "Edit" beeper-msg-edit :if (lambda () (beeper-msg-can-p 'edit (transient-scope))))
    ("d" "Delete for everyone" beeper-msg-delete
     :if (lambda () (beeper-msg-can-p 'delete (transient-scope))))]
   ["Poll"
    :if (lambda () (beeper-msg-poll (transient-scope)))
    ("RET" "Vote" beeper-msg-poll-vote :if (lambda () (beeper-msg-can-p 'vote (transient-scope))))
    ("v" "Votes and voters" beeper-msg-poll-voters)]
   ["Attachment"
    :if (lambda () (beeper-msg-can-p 'attachment (transient-scope)))
    ("a" "Open" beeper-msg-menu-open-attachment)
    ("s" "Save" beeper-msg-menu-save-attachment)
    ("w" "Copy" beeper-msg-menu-copy-attachment)]
   ["Copy and look"
    ("c" "Copy text" beeper-msg-copy-text
     :if (lambda () (beeper-msg-can-p 'copy-text (transient-scope))))
    ("l" "Copy link" beeper-msg-copy-link
     :if (lambda () (beeper-msg-can-p 'copy-link (transient-scope))))
    ("i" "Details" beeper-msg-details)]]
  (interactive (list (beeper-msg--one nil "act on")))
  (transient-setup 'beeper-msg-menu nil nil :scope msg))

(provide 'beeper-msg)

;;; beeper-msg.el ends here
