;;; beeper-notify.el --- Notifications and the mode line counter  -*- lexical-binding: t; -*-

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

;; Which messages are important to the user is decided by
;; `beeper-notify-important-function', which is where rules of one's
;; own go.  Every message that arrives from someone else is tested with
;; `beeper-notify-predicate', by default important and not already on
;; screen; those that pass run `beeper-notify-functions' with the
;; message and its chat.  The hook
;; runs once this file is loaded, which either mode below does.  A
;; message in a member of a merged chat is judged and shown as the
;; merged chat's: the chat passed on is the merged chat.
;;
;; Two consumers ship here:
;;
;; - `beeper-mode-line-mode' shows the number of unread chats in the
;;   Inbox, of unread mentions and of accounts in trouble, or the
;;   connection state when it is not ready, in `global-mode-string'.
;; - `beeper-notifications-mode' shows desktop notifications through
;;   the built-in `notifications' library (D-Bus), falling back to the
;;   echo area where there is no notification server.
;;
;; Other packages attach to the hook.  With `tracking' (from Circe),
;; to list open chats with new messages in the mode line:
;;
;;   (require 'beeper-notify)
;;   (add-hook 'beeper-notify-functions
;;             (lambda (_msg chat)
;;               (let ((buf (beeper-store-chat-buffer (beeper-chat-id chat))))
;;                 (when buf (tracking-add-buffer buf)))))
;;
;; With `alert':
;;
;;   (require 'beeper-notify)
;;   (add-hook 'beeper-notify-functions
;;             (lambda (msg chat)
;;               (alert (beeper-html-preview (beeper-msg-text msg))
;;                      :title (beeper-chat-title chat)
;;                      :category 'beeper)))

;;; Code:

(require 'cl-lib)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-msg)
(require 'beeper-root)
(require 'beeper-image)

(autoload 'beeper "beeper" nil t)
(autoload 'beeper-chat-open "beeper-chat")
(declare-function beeper-chat-shows-message-p "beeper-chat" (message-id window))
(declare-function notifications-notify "notifications" (&rest params))
(defvar notifications-on-action-map)
(defvar notifications-on-close-map)

(defgroup beeper-notify nil
  "Notifications of new messages."
  :group 'beeper
  :prefix "beeper-notify-")

;;;; Policy

(defcustom beeper-notify-important-function #'beeper-notify-default-important-p
  "Function deciding which messages are important to you.
It is called with MSG and CHAT, a `beeper-msg' and a `beeper-chat', and
returns non-nil if MSG matters.  Your own rules go here, for instance to
hear from a busy group only when you are mentioned.  The default,
`beeper-notify-default-important-p', counts every message except those
in archived chats, message requests, and muted or low priority chats,
where only a mention counts.  Hidden messages, reactions and changes to
the room, as someone joining, never reach it.  Desktop notifications
follow it, as can any package that reacts to new messages, through
`beeper-notify-important-p'.

MSG may be the user's own message, when a package asks about a reaction
to it.  For a message in a member of a merged chat, CHAT is the merged
chat."
  :type 'function
  :group 'beeper-notify)

(defcustom beeper-notify-predicate #'beeper-notify-default-predicate
  "Function deciding whether a new message is notified.
It is called with MSG and CHAT, a `beeper-msg' and a `beeper-chat',
for every message that arrives from someone else, and returns non-nil
to run `beeper-notify-functions'.  The default notifies a message that
is important, by `beeper-notify-important-p', and not already on
screen.  To change which messages matter everywhere, set
`beeper-notify-important-function'; change this only to change when
notifications themselves appear.  For a message in a member of a
merged chat, CHAT is the merged chat, so its mute, low priority,
archived state, request state and buffer decide, not the member's."
  :type 'function
  :group 'beeper-notify)

(defcustom beeper-notify-archived nil
  "Non-nil means messages in archived chats are important."
  :type 'boolean
  :group 'beeper-notify)

(defcustom beeper-notify-requests nil
  "Non-nil means messages in message requests are important."
  :type 'boolean
  :group 'beeper-notify)

(defvar beeper-notify-functions nil
  "Abnormal hook run with MSG and CHAT for each message to notify.
Only messages accepted by `beeper-notify-predicate' run it.  CHAT is
the merged chat for a message in one of its members.")

(defun beeper-notify--chat (chat)
  "Return the chat that stands for CHAT in notifications.
That is the merged chat CHAT is a member of when it is in the store,
otherwise CHAT."
  (or (beeper-store-merged-chat-of (beeper-chat-id chat)) chat))

(defun beeper-notify-mentions-me-p (msg chat)
  "Return non-nil if MSG mentions the user, or the whole room, in CHAT.
The user's participants in the chat holding MSG count too, which for a
merged CHAT is the member the message arrived in."
  (let ((mentions (beeper-msg-mentions msg))
        (holder (beeper-store-chat (beeper-msg-chat-id msg))))
    (and (listp mentions)
         (or (member "@room" mentions)
             (cl-some #'beeper-store-self-p mentions)
             (cl-some (lambda (user)
                        (and (beeper-user-self-p user)
                             (member (beeper-user-id user) mentions)))
                      (append (beeper-chat-participants chat)
                              (and holder (not (eq holder chat))
                                   (beeper-chat-participants holder))))))))

(defun beeper-notify--seen-p (msg chat)
  "Return non-nil if MSG is on screen in CHAT's buffer, in a focused frame.
Any window of a visible frame counts, selected or not.  A message the
buffer has not added yet counts as on screen when the end of the
history is, see `beeper-chat-shows-message-p'; scrolled back, it does
not.  A frame whose focus cannot be known counts as focused."
  (let ((buffer (beeper-store-chat-buffer (beeper-chat-id chat))))
    (and buffer
         (cl-some (lambda (window)
                    (and (memq (frame-focus-state (window-frame window))
                               '(t unknown))
                         (beeper-chat-shows-message-p (beeper-msg-id msg)
                                                      window)))
                  (get-buffer-window-list buffer nil 'visible)))))

(defun beeper-notify-default-important-p (msg chat)
  "Return non-nil if MSG in CHAT is important by the default rules.
Archived chats and message requests are not, unless
`beeper-notify-archived' or `beeper-notify-requests' say so; a mention
does not change that.  Otherwise a message mentioning the user or the
whole room is, and the rest are unless the chat is muted or low
priority."
  (and (or beeper-notify-archived (not (beeper-chat-archived-p chat)))
       (or beeper-notify-requests (not (beeper-chat-request-p chat)))
       (or (beeper-notify-mentions-me-p msg chat)
           (not (or (beeper-chat-muted-p chat)
                    (beeper-chat-low-priority-p chat))))))

(defun beeper-notify-important-p (msg chat)
  "Return non-nil if MSG, in CHAT, is important to the user.
Hidden messages, reactions and changes to the room, as someone
joining, are not; `beeper-notify-important-function' decides the
rest.  Matrix does not notify changes to the room either.  When CHAT
is a member of a merged chat, the merged chat is judged instead.  An
error in the function is reported, and counts as not important.
Being on screen plays no part."
  (let ((chat (and chat (beeper-notify--chat chat))))
    (and chat
         (not (beeper-msg-hidden-p msg))
         (not (equal (beeper-msg-type msg) "REACTION"))
         (not (beeper-msg-room-change-p msg))
         (with-demoted-errors "Beeper importance function error: %S"
           (funcall beeper-notify-important-function msg chat)))))

(defun beeper-notify-default-predicate (msg chat)
  "Return non-nil if MSG, which arrived in CHAT, should be notified.
It is if `beeper-notify-important-p' says so and MSG is not on screen
in a focused frame; being on screen holds back even a mention."
  (and chat
       (beeper-notify-important-p msg chat)
       (not (beeper-notify--seen-p msg chat))))

(defun beeper-notify--accepts-p (msg chat)
  "Return non-nil if `beeper-notify-predicate' accepts MSG in CHAT."
  (with-demoted-errors "Beeper notification predicate error: %S"
    (funcall beeper-notify-predicate msg chat)))

(defun beeper-notify--call (function msg chat)
  "Call FUNCTION with MSG and CHAT, reporting an error instead of signalling.
Return nil, so that `run-hook-wrapped' goes on to the next function."
  (with-demoted-errors "Beeper notification error: %S"
    (funcall function msg chat))
  nil)

(defun beeper-notify--on-message (msg chat)
  "Run `beeper-notify-functions' for MSG in CHAT if the predicate accepts it.
When CHAT is a member of a merged chat, the predicate and the hook get
the merged chat instead, see `beeper-notify--chat'.  Errors are
reported, not signalled, since the caller is the store's event
handler, and one failing function does not stop the others."
  (let ((chat (and chat (beeper-notify--chat chat))))
    (when (beeper-notify--accepts-p msg chat)
      (run-hook-wrapped 'beeper-notify-functions #'beeper-notify--call
                        msg chat))))

(add-hook 'beeper-message-received-functions #'beeper-notify--on-message)

;;;; Mode line

(defcustom beeper-mode-line-function #'beeper-mode-line-default-text
  "Function returning the text `beeper-mode-line-mode' shows.
It is called with UNREAD, the number of unread chats in the Inbox,
MENTIONS, the number of unread mentions outside archived chats and
requests, and STATE, the value of `beeper-connection-state'."
  :type 'function
  :group 'beeper-notify)

(defun beeper-mode-line-default-text (unread mentions state)
  "Return \"[B 3 @1]\" for UNREAD chats and MENTIONS when STATE is `ready'.
A zero count is left out.  Accounts in trouble, such as one that is
disconnected, are counted last, as \"[B 3 !1]\"; see
`beeper-store-troubled-accounts'.  In any other STATE return the state
in words, as \"[B: reconnecting]\"."
  (if (eq state 'ready)
      (let ((trouble (length (beeper-store-troubled-accounts))))
        (concat "[B"
                (if (> unread 0) (format " %d" unread) "")
                (if (> mentions 0) (format " @%d" mentions) "")
                (if (> trouble 0)
                    (propertize (format " !%d" trouble)
                                'face 'beeper-mode-line-trouble)
                  "")
                "]"))
    (format "[B: %s]" (beeper-store-connection-state-words state))))

(defface beeper-mode-line-trouble '((t :inherit warning))
  "Face for the count of accounts in trouble in the mode line."
  :group 'beeper-notify)

(defvar beeper-mode-line--string ""
  "The text `beeper-mode-line-mode' puts in `global-mode-string'.")
(put 'beeper-mode-line--string 'risky-local-variable t)

(defvar beeper-mode-line--timer nil
  "Timer for the next mode line update, or nil.")

(defconst beeper-mode-line--delay 0.05
  "Seconds after a store change before it reaches the mode line.")

(defvar-keymap beeper-mode-line-map
  :doc "Keymap for the Beeper mode line text."
  "<mode-line> <mouse-1>" #'beeper)

(defun beeper-mode-line--counts ()
  "Return (UNREAD . MENTIONS) over the listed chats in the store.
Members of merged chats count through their merged chat.  UNREAD
counts the unread chats in the Inbox; MENTIONS sums unread mentions
over chats that are neither archived nor requests, since a mention is
notified even in a muted or low priority chat."
  (let ((unread 0) (mentions 0))
    (dolist (chat (beeper-store-listed-chats))
      (when (and (beeper-root-inbox-p chat)
                 (or (> (beeper-chat-unread-count chat) 0)
                     (beeper-chat-marked-unread-p chat)))
        (cl-incf unread))
      (when (and (not (beeper-chat-archived-p chat))
                 (or beeper-root-requests-in-inbox
                     (not (beeper-chat-request-p chat))))
        (cl-incf mentions (beeper-chat-unread-mentions chat))))
    (cons unread mentions)))

(defun beeper-mode-line--help (unread mentions state)
  "Return the help text for UNREAD chats, MENTIONS and STATE.
Each account in trouble is named with its state."
  (format "Beeper: %s\n%d unread %s in the Inbox\n%d unread %s\n%smouse-1: show the chat list"
          (beeper-store-connection-state-words state)
          unread (if (= unread 1) "chat" "chats")
          mentions (if (= mentions 1) "mention" "mentions")
          (if (eq state 'ready)
              (mapconcat (lambda (account)
                           (format "%s: %s\n"
                                   (or (beeper-account-network account)
                                       (beeper-account-id account))
                                   (beeper-store-account-status-words account)))
                         (beeper-store-troubled-accounts) "")
            "")))

(defun beeper-mode-line--update ()
  "Recompute `beeper-mode-line--string' and redraw the mode lines."
  (when (timerp beeper-mode-line--timer)
    (cancel-timer beeper-mode-line--timer))
  (setq beeper-mode-line--timer nil)
  (let* ((counts (beeper-mode-line--counts))
         (unread (car counts))
         (mentions (cdr counts))
         (state beeper-connection-state))
    (setq beeper-mode-line--string
          (propertize (funcall beeper-mode-line-function unread mentions state)
                      'help-echo (beeper-mode-line--help unread mentions state)
                      'mouse-face 'mode-line-highlight
                      'local-map beeper-mode-line-map)))
  (force-mode-line-update t))

(defun beeper-mode-line--on-option (&rest _)
  "Update the mode line after a change to `beeper-root-requests-in-inbox'."
  (beeper-mode-line--schedule))

(defun beeper-mode-line--schedule (&rest _)
  "Arrange for the mode line to be updated in a moment.
An ordinary timer, not an idle one; see beeper-chat.el's Commentary."
  (unless beeper-mode-line--timer
    (setq beeper-mode-line--timer
          (run-at-time beeper-mode-line--delay nil
                       #'beeper-mode-line--update))))

(defconst beeper-mode-line--hooks
  '(beeper-chat-updated-functions
    beeper-connection-state-functions
    beeper-store-accounts-hook)
  "Store hooks after which the mode line is updated.")

;;;###autoload
(define-minor-mode beeper-mode-line-mode
  "Show Beeper's unread chats, mentions and connection state in the mode line.
The text, from `beeper-mode-line-function', is added to
`global-mode-string'.  Clicking it shows the chat list.  Accounts that
are disconnected or need a reconnect are counted after a \"!\", and
named in the help text.

The counts are across all accounts, whichever account the chat list
shows.  Unread chats are those of the Inbox view, so they include
message requests when `beeper-root-requests-in-inbox' is set."
  :global t
  :group 'beeper-notify
  (when (timerp beeper-mode-line--timer)
    (cancel-timer beeper-mode-line--timer))
  (setq beeper-mode-line--timer nil)
  (setq global-mode-string (delq 'beeper-mode-line--string
                                 (if (listp global-mode-string)
                                     global-mode-string
                                   (list "" global-mode-string))))
  (dolist (hook beeper-mode-line--hooks)
    (remove-hook hook #'beeper-mode-line--schedule))
  (remove-variable-watcher 'beeper-root-requests-in-inbox
                           #'beeper-mode-line--on-option)
  (when beeper-mode-line-mode
    (setq global-mode-string
          (append global-mode-string '(beeper-mode-line--string)))
    (dolist (hook beeper-mode-line--hooks)
      (add-hook hook #'beeper-mode-line--schedule))
    (add-variable-watcher 'beeper-root-requests-in-inbox
                          #'beeper-mode-line--on-option)
    (beeper-mode-line--update))
  (force-mode-line-update t))

;;;; Desktop notifications

(defvar beeper-notify--coalesce-seconds 2
  "Seconds within which notifications for one chat replace each other.")

(defvar beeper-notify--retry-seconds 300
  "Seconds before desktop notifications are tried again after a failure.")

(defvar beeper-notify--recent (make-hash-table :test #'equal)
  "Chat ID to a plist describing its notifications.
:id is the last notification's ID and :time when it was shown;
:pending is the newest message waiting to be shown, :timer the timer
that shows it, and :replace non-nil if it is to replace the last one.")

(defvar beeper-notify--retry-at nil
  "Time before which desktop notifications are not tried, or nil.")

(defvar beeper-notify--warned nil
  "Non-nil once the user was told desktop notifications are unavailable.")

(defun beeper-notify--title (msg chat)
  "Return the notification title for MSG in CHAT."
  (if (eq (beeper-chat-type chat) 'group)
      (format "%s in %s" (or (beeper-msg-sender-name msg) "Someone")
              (beeper-chat-title chat))
    (beeper-chat-title chat)))

(defun beeper-notify--body (msg)
  "Return the notification body for MSG."
  (or (beeper-msg-summary msg) "New message"))

(defun beeper-notify--open (chat-id message-id)
  "Show chat CHAT-ID at MESSAGE-ID in a focused frame."
  (select-frame-set-input-focus (selected-frame))
  (beeper-chat-open chat-id message-id))

(defun beeper-notify--forget-handlers (id)
  "Remove the `notifications' library's handlers for notification ID.
The library adds one per call and removes one only when its signal
arrives, so replaced and closed notifications would accumulate."
  (let ((other (lambda (entry) (not (eql (nth 2 (car entry)) id)))))
    (when (boundp 'notifications-on-action-map)
      (setq notifications-on-action-map
            (seq-filter other notifications-on-action-map)))
    (when (boundp 'notifications-on-close-map)
      (setq notifications-on-close-map
            (seq-filter other notifications-on-close-map)))))

(defun beeper-notify--picture (msg chat)
  "Return the file of the picture for a notification of MSG in CHAT.
It is the sender's avatar, or else the chat's, and only when that
file is already here: a notification never waits for a picture."
  (let* ((sender (cl-find (beeper-msg-sender-id msg)
                          (beeper-chat-participants chat)
                          :key #'beeper-user-id :test #'equal))
         (url (and sender (beeper-user-img-url sender))))
    (or (beeper-image-cached-file url)
        (beeper-image-cached-file (beeper-image-chat-url chat)))))

(defun beeper-notify--desktop (msg chat title body replaces)
  "Show a desktop notification for MSG in CHAT; return its ID or nil.
TITLE and BODY are its text; REPLACES is the ID it replaces, or nil."
  (let ((chat-id (beeper-chat-id chat))
        (message-id (beeper-msg-id msg)))
    ;; `notifications-notify' demotes its own errors to a message and
    ;; returns nil, so nil is a failure too.
    (condition-case nil
        (progn
          (unless (fboundp 'notifications-notify)
            (require 'notifications))
          (when replaces
            (beeper-notify--forget-handlers replaces))
          (notifications-notify
           :title title :body body :app-name "Emacs Beeper"
           :image-path (beeper-notify--picture msg chat)
           :replaces-id replaces
           :actions '("default" "Open")
           :on-action (lambda (_id _key)
                        (beeper-notify--open chat-id message-id))
           :on-close (lambda (id _reason)
                       (beeper-notify--forget-handlers id))))
      (error nil))))

(defun beeper-notify--show (msg chat replaces)
  "Show a notification for MSG in CHAT.
With REPLACES, a notification ID, the new one takes its place.  Return
the new notification's ID, or nil when it went to the echo area.
After a failure, desktop notifications are not tried again for
`beeper-notify--retry-seconds'."
  (let* ((title (beeper-notify--title msg chat))
         (body (beeper-notify--body msg))
         (try (or (null beeper-notify--retry-at)
                  (>= (float-time) beeper-notify--retry-at)))
         (id (and try (beeper-notify--desktop msg chat title body replaces))))
    (if id
        (setq beeper-notify--retry-at nil)
      (when try
        (setq beeper-notify--retry-at
              (+ (float-time) beeper-notify--retry-seconds)))
      (unless beeper-notify--warned
        (setq beeper-notify--warned t)
        (message "Beeper: desktop notifications are unavailable; \
showing them in the echo area"))
      (message "%s: %s" title body))
    id))

(defun beeper-notify--flush (chat-id session)
  "Show the message pending for CHAT-ID, if store SESSION is current.
SESSION is from `beeper-store-session'.  The message is dropped if its
chat no longer passes the predicate, for example because the user has
opened it since."
  (when-let* ((state (gethash chat-id beeper-notify--recent)))
    (let ((msg (plist-get state :pending))
          (replace (plist-get state :replace))
          (chat (beeper-store-chat chat-id)))
      (setq state (plist-put state :pending nil))
      (setq state (plist-put state :timer nil))
      (setq state (plist-put state :replace nil))
      (when (and msg chat (beeper-store-session-p session)
                 (beeper-notify--accepts-p msg chat))
        (let ((id (beeper-notify--show msg chat
                                       (and replace (plist-get state :id)))))
          (setq state (plist-put state :id (or id (plist-get state :id))))
          (setq state (plist-put state :time (float-time)))))
      (puthash chat-id state beeper-notify--recent))))

(defun beeper-notify--notify (msg chat)
  "Show a desktop notification for MSG in CHAT.
It is shown from a timer, outside the store's event handler, since
D-Bus calls are synchronous.  Within `beeper-notify--coalesce-seconds'
of the last one for CHAT, only the newest message is kept and shown
when the interval ends, replacing the last notification."
  (let* ((chat-id (beeper-chat-id chat))
         (state (plist-put (gethash chat-id beeper-notify--recent)
                           :pending msg)))
    (unless (plist-get state :timer)
      (let* ((last (plist-get state :time))
             (wait (if last
                       (- (+ last beeper-notify--coalesce-seconds) (float-time))
                     0)))
        (setq state (plist-put state :replace (> wait 0)))
        (setq state (plist-put state :timer
                               (run-at-time (max wait 0) nil
                                            #'beeper-notify--flush chat-id
                                            (beeper-store-session))))))
    (puthash chat-id state beeper-notify--recent)))

(defun beeper-notify--clear ()
  "Cancel pending notifications and forget the recent ones."
  (maphash (lambda (_ state)
             (when (timerp (plist-get state :timer))
               (cancel-timer (plist-get state :timer))))
           beeper-notify--recent)
  (clrhash beeper-notify--recent))

(defun beeper-notify--on-state (state)
  "Forget pending notifications when the connection STATE becomes nil."
  (unless state
    (beeper-notify--clear)))

(add-hook 'beeper-connection-state-functions #'beeper-notify--on-state)

;;;###autoload
(define-minor-mode beeper-notifications-mode
  "Show a desktop notification for messages `beeper-notify-predicate' accepts.
Notifications go through the `notifications' library over D-Bus;
their Open action shows the chat at the message.  Without a
notification server they are shown in the echo area, and the
server is tried again after five minutes.  Messages arriving in one
chat within two seconds of each other replace the previous
notification."
  :global t
  :group 'beeper-notify
  (beeper-notify--clear)
  (setq beeper-notify--retry-at nil
        beeper-notify--warned nil)
  (if beeper-notifications-mode
      (add-hook 'beeper-notify-functions #'beeper-notify--notify)
    (remove-hook 'beeper-notify-functions #'beeper-notify--notify)))

(provide 'beeper-notify)

;;; beeper-notify.el ends here
