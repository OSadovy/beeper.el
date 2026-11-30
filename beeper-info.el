;;; beeper-info.el --- Chat info, chat settings, switching and starting chats  -*- lexical-binding: t; -*-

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

;; Commands that act on a whole chat: pin, mute, archive, low priority,
;; mark read or unread, the disappearing-message timer, accepting,
;; declining or blocking a message request, and deleting a chat; the
;; chat info buffer that shows these with buttons; `beeper-chat-switch',
;; which jumps to any chat by name; and `beeper-start-chat', which
;; starts a direct chat with a contact.
;;
;; A merged chat is archived by archiving each of its member chats; its
;; mute, pin and low priority are its own.  Its info lists the member
;; chats, each a button to that member's own info, and has buttons for
;; the commands of beeper-merge.el, which merge, change and unmerge
;; merged chats.
;;
;; The chat commands act on the chat at point in the chat list, on the
;; chat of a chat buffer, or on the chat of an info buffer.  Nothing
;; changes on screen until the server answers with the changed chat,
;; which goes into the store like any other update.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'button)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-image)
(require 'beeper-network)

(defvar beeper-chat-show-avatars)

(autoload 'beeper-chat-open "beeper-chat")
(autoload 'beeper-chat-merge "beeper-merge" nil t)
(autoload 'beeper-chat-rename "beeper-merge" nil t)
(autoload 'beeper-chat-edit-members "beeper-merge" nil t)
(autoload 'beeper-chat-set-default-member "beeper-merge" nil t)
(autoload 'beeper-chat-unmerge "beeper-merge" nil t)
(autoload 'beeper-merge-mergeable-p "beeper-merge")
(autoload 'beeper-chat-at-point "beeper-root")
(autoload 'beeper-input-kill-keeping-text "beeper-input")

(defgroup beeper-info nil
  "Chat information and chat settings."
  :group 'beeper
  :prefix "beeper-info-")

(defcustom beeper-info-disappearing-timers '(3600 86400 604800 7776000)
  "Disappearing-message timers offered when a chat allows any, in seconds.
Chats that allow only some timers offer those instead."
  :type '(repeat (natnum :tag "Seconds"))
  :group 'beeper-info)

(defface beeper-info-title '((t :inherit bold))
  "Face for the chat title at the top of a chat info buffer."
  :group 'beeper-info)

(defface beeper-info-label '((t :inherit font-lock-keyword-face))
  "Face for the labels of a chat info buffer."
  :group 'beeper-info)

(defface beeper-info-note '((t :inherit shadow))
  "Face for notes in a chat info buffer, such as \"(you)\"."
  :group 'beeper-info)

;;;; Helpers

(defvar-local beeper-info--id nil
  "The ID of the chat an info buffer shows.")

(defun beeper-info--chat-here ()
  "Return the chat the current buffer or point is about, or nil."
  (if beeper-info--id
      (beeper-store-chat beeper-info--id)
    (beeper-chat-at-point)))

(defun beeper-info--chat-arg ()
  "Return the current copy of the chat at point, or signal a user error."
  (let ((chat (or (beeper-info--chat-here) (user-error "No chat here"))))
    (or (beeper-store-chat (beeper-chat-id chat)) chat)))

(defun beeper-info--require-connection (&optional consequence)
  "Signal a user error unless the connection is ready.
CONSEQUENCE says what did not happen; it defaults to the chat not
changing."
  (unless (beeper-store-ready-p)
    (user-error "Not connected; %s" (or consequence "chat not changed"))))

(defun beeper-info--unread-p (chat)
  "Return non-nil if CHAT has unread messages or is marked unread."
  (or (> (beeper-chat-unread-count chat) 0)
      (beeper-chat-marked-unread-p chat)))

(defun beeper-info--account-name (account-id)
  "Return a name for ACCOUNT-ID: its network and the user's name."
  (let* ((account (beeper-store-account account-id))
         (user (and account (beeper-account-user account)))
         (name (and user (beeper-user-name user))))
    (if (null account)
        account-id
      (let ((network (beeper-network-propertize
                      (or (beeper-account-network account) account-id)
                      (beeper-account-bridge-type account))))
        (if name (format "%s (%s)" network name) network)))))

(defun beeper-info--duration (seconds)
  "Return SECONDS in words, in the largest unit that divides it."
  (cl-loop for (size . unit) in '((604800 . "week") (86400 . "day")
                                  (3600 . "hour") (60 . "minute"))
           when (and (> seconds 0) (zerop (% seconds size)))
           return (let ((n (/ seconds size)))
                    (format "%d %s%s" n unit (if (= n 1) "" "s")))
           finally return (format "%d second%s" seconds
                                  (if (= seconds 1) "" "s"))))

;;;; Chat settings

(defun beeper-info--toggle (chat field accessor action on off)
  "Flip the boolean FIELD of CHAT on the server.
ACCESSOR reads the current value from a chat.  ON and OFF are (DONE
. WHAT): DONE is said when the chat is switched that way, WHAT names
the action in an error.  ACTION is reported, see `beeper-report'."
  (beeper-info--require-connection)
  (let* ((want (not (funcall accessor chat)))
         (words (if want on off)))
    (beeper-api-patch-chat
     (beeper-chat-id chat) `((,field . ,(if want t :false)))
     :then (lambda (new)
             (beeper-store-put-chat new)
             (if (eq (and (funcall accessor new) t) want)
                 (beeper-report action 'done (car words) :chat new :value want)
               (beeper-report action 'failed
                              (format "Beeper did not %s" (cdr words))
                              :chat new :value want)))
     :else (beeper-report-on-error action (cdr words) :chat chat :value want))))

(defun beeper-chat-toggle-pin (chat)
  "Pin CHAT, or unpin it if it is pinned.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--toggle chat 'isPinned #'beeper-chat-pinned-p 'pin
                       '("Pinned" . "pin the chat")
                       '("Unpinned" . "unpin the chat")))

(defun beeper-chat-toggle-mute (chat)
  "Mute CHAT, or unmute it if it is muted.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--toggle chat 'isMuted #'beeper-chat-muted-p 'mute
                       '("Muted" . "mute the chat")
                       '("Unmuted" . "unmute the chat")))

(defun beeper-chat-toggle-archive (chat)
  "Archive CHAT, or move it back out of the archive.
A merged chat is archived or unarchived through each of its members.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  ;; The server keeps pinned chats out of the archive: it answers
  ;; success and leaves the chat where it was.
  (when (and (beeper-chat-pinned-p chat) (not (beeper-chat-archived-p chat)))
    (user-error "Pinned chats cannot be archived; unpin it first"))
  (if (beeper-chat-merged-p chat)
      (beeper-info--archive-members chat (not (beeper-chat-archived-p chat)))
    (beeper-info--toggle chat 'isArchived #'beeper-chat-archived-p 'archive
                         '("Archived" . "archive the chat")
                         '("Unarchived" . "unarchive the chat"))))

(defun beeper-info--to-members (chat send report words &optional check)
  "Call SEND for every member of the merged CHAT; report once all answered.
SEND is called with a member's ID and the THEN and ELSE callbacks of
the request it makes; it stores the answer, and THEN receives the
member chat.  REPORT is (ACTION . PROPS), for `beeper-report'.
WORDS is (DONE . WHAT): DONE is said when every member answered and
CHECK, if given, returned non-nil for each answer, a member chat; else
\"Beeper did not WHAT\", or the error.  A member the server does not
have (404) is not on this device and is left out; if none is left,
that is said.  Members not on this device as far as the store knows
are sent the request too: the chat list never brings any member."
  (let* ((ids (beeper-chat-merged-ids chat))
         (left (length ids))
         (changed 0)
         (failed nil)
         (action (car report))
         (props (cl-list* :chat chat (cdr report)))
         (fail (apply #'beeper-report-on-error action (cdr words) props))
         (done (lambda ()
                 (when (and (zerop (cl-decf left)) (not (eq failed 'reported)))
                   (cond (failed
                          (apply #'beeper-report action 'failed
                                 (format "Beeper did not %s" (cdr words))
                                 props))
                         ((zerop changed)
                          (apply #'beeper-report action 'refused
                                 (format "Beeper did not %s: none of its \
chats is on this device" (cdr words))
                                 props))
                         (t (apply #'beeper-report action 'done (car words)
                                   props)))))))
    (dolist (id ids)
      (funcall send id
               (lambda (new)
                 (cl-incf changed)
                 (unless (or failed (null check) (funcall check new))
                   (setq failed t))
                 (funcall done))
               (lambda (err)
                 (unless (eql (beeper-api-error-status err) 404)
                   (setq failed 'reported)
                   (funcall fail err))
                 (funcall done))))))

(defun beeper-info--archive-members (chat want)
  "Archive every member of the merged CHAT, or unarchive them if WANT is nil.
The server reads a merged chat as archived when all its members are,
and ignores the merged chat's own archive mark, so nothing goes to
CHAT's own ID."
  (beeper-info--require-connection)
  (beeper-info--to-members
   chat
   (lambda (id then else)
     (beeper-api-patch-chat id `((isArchived . ,(if want t :false)))
                            :then (lambda (new)
                                    (beeper-store-put-chat new)
                                    (funcall then new))
                            :else else))
   (list 'archive :value want)
   (if want
       '("Archived" . "archive the chat")
     '("Unarchived" . "unarchive the chat"))
   (lambda (new) (eq (and (beeper-chat-archived-p new) t) want))))

(defun beeper-chat-toggle-low-priority (chat)
  "Mark CHAT low priority, or no longer low priority.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--toggle chat 'isLowPriority #'beeper-chat-low-priority-p
                       'low-priority
                       '("Marked low priority" . "mark the chat low priority")
                       '("No longer low priority"
                         . "remove the chat from low priority")))

(defun beeper-info--confirm-read (chat)
  "Return non-nil if CHAT may be marked read.
A message request is asked about first."
  (or (null chat)
      (not (beeper-chat-request-p chat))
      (y-or-n-p "This is a message request; marking it read may tell the \
sender you saw it.  Mark it read? ")))

(defun beeper-info--unread-member (chat)
  "Return the ID of the member of merged CHAT to mark unread, or nil.
That is the member holding its latest message, else its default
member, see `beeper-info--default-member', among those on this device:
the server answers for no other.  Nil when none is here."
  (let* ((members (beeper-store-member-chats chat))
         (preview (beeper-store-merged-preview chat))
         (holder (and preview
                      (cl-find (beeper-msg-chat-id preview) members
                               :key #'beeper-chat-id :test #'equal))))
    (let ((member (or holder (beeper-info--default-member chat members))))
      (and member (beeper-chat-id member)))))

(defun beeper-chat-mark-all-read (chat)
  "Mark CHAT read, through its latest message.
In a merged chat, that is each member through its own latest message:
the merged chat's own ID reaches none.
Interactively, CHAT is the chat at point or of the current buffer.
A message request is marked read only after confirmation.
The chat shows read at once, see `beeper-store-mark-read'."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--require-connection)
  (if (not (beeper-info--confirm-read chat))
      (beeper-report 'mark-read 'cancelled "Not marked read" :chat chat)
    (if (beeper-chat-merged-p chat)
        (beeper-info--to-members
         chat
         (lambda (id then else)
           (beeper-store-mark-read id :then then :else else))
         '(mark-read)
         '("Marked read" . "mark the chat read"))
      (beeper-store-mark-read (beeper-chat-id chat)
                              :then (lambda (new)
                                      (beeper-report 'mark-read 'done "Marked read"
                                                     :chat new))
                              :else (beeper-report-on-error 'mark-read
                                                            "mark the chat read"
                                                            :chat chat)))))

(defun beeper-chat-mark-unread (chat)
  "Mark CHAT unread.
In a merged chat, the member holding its latest message is marked
unread: the merged chat's own ID reaches no member.
Interactively, CHAT is the chat at point or of the current buffer.
The chat shows unread at once, see `beeper-store-mark-unread'."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--require-connection)
  (beeper-store-mark-unread (if (beeper-chat-merged-p chat)
                                (or (beeper-info--unread-member chat)
                                    (user-error "No chat of %s is on this \
device; not marked unread" (beeper-chat-title chat)))
                              (beeper-chat-id chat))
                            :then (lambda (new)
                                    ;; The merged chat, not the member.
                                    (beeper-report 'mark-unread 'done
                                                   "Marked unread"
                                                   :chat (if (beeper-chat-merged-p
                                                              chat)
                                                             chat
                                                           new)))
                            :else (beeper-report-on-error 'mark-unread
                                                          "mark the chat unread"
                                                          :chat chat)))

(defun beeper-chat-toggle-read (chat)
  "Mark CHAT read if it is unread, otherwise mark it unread.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (if (beeper-info--unread-p chat)
      (beeper-chat-mark-all-read chat)
    (beeper-chat-mark-unread chat)))

(defun beeper-info--timers (chat)
  "Return the timers, in seconds, that CHAT accepts, or `unsupported'.
A merged chat has no timer of its own: its members' networks keep
them."
  (let ((caps (alist-get 'disappearingTimer (beeper-chat-capabilities chat))))
    (cond ((or (null caps) (beeper-chat-merged-p chat)) 'unsupported)
          ((alist-get 'timers caps)
           (mapcar (lambda (ms) (/ ms 1000)) (alist-get 'timers caps)))
          (t beeper-info-disappearing-timers))))

(defun beeper-info--read-timer (chat)
  "Read a disappearing timer for CHAT: seconds, or nil for off."
  (let ((timers (beeper-info--timers chat)))
    (when (eq timers 'unsupported)
      (user-error "This chat does not support disappearing messages"))
    (let* ((current (beeper-chat-expiry-seconds chat))
           (choices (cons (cons "Off" nil)
                          (mapcar (lambda (s) (cons (beeper-info--duration s) s))
                                  timers)))
           (default (car (rassoc current choices)))
           (table (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity)
                                   (cycle-sort-function . identity))
                      (complete-with-action action choices string pred))))
           (name (completing-read
                  (format-prompt "Disappearing messages" default)
                  table nil t nil nil default)))
      (cdr (assoc name choices)))))

(defun beeper-chat-set-disappearing-timer (chat seconds)
  "Make messages in CHAT disappear after SECONDS, or never if nil.
Interactively, CHAT is the chat at point or of the current buffer,
and the timer is chosen from those the chat allows."
  (interactive (let ((chat (beeper-info--chat-arg)))
                 (beeper-info--require-connection)
                 (list chat (beeper-info--read-timer chat))))
  (beeper-info--require-connection)
  ;; The answer still carries the old timer; the new one arrives with
  ;; the chat update the server sends shortly after.
  (beeper-api-patch-chat
   (beeper-chat-id chat) `((messageExpirySeconds . ,(or seconds :null)))
   :then (lambda (new)
           (beeper-store-put-chat new)
           (beeper-report 'disappearing-timer 'done
                          (if seconds
                              (format "Disappearing messages: %s"
                                      (beeper-info--duration seconds))
                            "Disappearing messages off")
                          :chat chat :seconds seconds))
   :else (beeper-report-on-error 'disappearing-timer
                                 "change the disappearing-message timer"
                                 :chat chat :seconds seconds)))

;;;; Message requests

(defvar beeper-info--leaving nil
  "Alist of chats given up: (CHAT-ID :session SESSION :kill KILL).
SESSION is the store's when it was given up, see
`beeper-store-session'.  Declined requests,
deleted chats and unmerged chats: the buffer of each is killed when
the chat leaves the store, by KILL if non-nil.")

(defun beeper-info--require-patch (what)
  "Signal a user error unless the server has the patch; WHAT needs it."
  (unless (beeper-store-patched-p)
    (user-error "%s needs the beeper.el server patch" what)))

(defun beeper-info--require-request (chat)
  "Signal a user error unless CHAT is a message request."
  (unless (beeper-chat-request-p chat)
    (user-error "%s is not a message request" (beeper-chat-title chat))))

(defun beeper-info--network (chat)
  "Return the name of CHAT's network, for questions to the user.
That is the name the account buttons and the chat info show."
  (or (beeper-network-chat-network chat) "the network"))

(defun beeper-info--kill-chat-buffer (chat-id &optional kill)
  "Kill the buffer of CHAT-ID, if there is one.
KILL, if non-nil, is called with the buffer to kill it."
  (when-let* ((buffer (beeper-store-chat-buffer chat-id)))
    (funcall (or kill #'kill-buffer) buffer)))

(defun beeper-info--on-leaving-removed (old new)
  "Kill the buffer of a chat given up once it changed from OLD to NEW, nil.
A store emptied by a disconnect, which ends the session, kills
nothing."
  (when (and old (null new))
    (when-let* ((cell (assoc (beeper-chat-id old) beeper-info--leaving)))
      (setq beeper-info--leaving (delq cell beeper-info--leaving))
      (when (beeper-store-session-p (plist-get (cdr cell) :session))
        (beeper-info--kill-chat-buffer (car cell)
                                       (plist-get (cdr cell) :kill)))))
  (unless beeper-info--leaving
    (remove-hook 'beeper-chat-updated-functions
                 #'beeper-info--on-leaving-removed)))

(defun beeper-info--kill-when-removed (chat-id &optional kill)
  "Kill the buffer of CHAT-ID, a chat given up, when it is out of the store.
If it is out already, kill it now.  KILL, if non-nil, is called with
the buffer to kill it."
  (if (null (beeper-store-chat chat-id))
      (beeper-info--kill-chat-buffer chat-id kill)
    (push (list chat-id :session (beeper-store-session) :kill kill)
          beeper-info--leaving)
    (add-hook 'beeper-chat-updated-functions
              #'beeper-info--on-leaving-removed)))

(defun beeper-chat-accept-request (chat)
  "Accept the message request CHAT, after confirmation.
Interactively, CHAT is the chat at point or of the current buffer.
The chat stops being a request when the server sends it again."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--require-patch "Accepting a message request")
  (beeper-info--require-request chat)
  (beeper-info--require-connection "request not accepted")
  (if (not (y-or-n-p (format "Accept the message request from %s and move \
it to your inbox? " (beeper-chat-title chat))))
      (beeper-report 'accept-request 'cancelled "Not accepted" :chat chat)
    (beeper-info--require-connection "request not accepted")
    (let ((id (beeper-chat-id chat)))
      (beeper-api-accept-request
       id
       :then (lambda (_)
               (beeper-report 'accept-request 'done "Request accepted"
                              :chat chat)
               (beeper-store-refresh-chat id))
       :else (beeper-report-on-error 'accept-request "accept the request"
                                     :chat chat)))))

(defun beeper-chat-decline-request (chat)
  "Decline the message request CHAT, after confirmation.
Interactively, CHAT is the chat at point or of the current buffer.
On most networks this deletes the chat; its buffer is then killed."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--require-patch "Declining a message request")
  (beeper-info--require-request chat)
  (beeper-info--require-connection "request not declined")
  (if (not (yes-or-no-p (format "On most networks declining deletes the \
chat.  Decline the message request from %s? " (beeper-chat-title chat))))
      (beeper-report 'decline-request 'cancelled "Not declined" :chat chat)
    (beeper-info--require-connection "request not declined")
    (let ((id (beeper-chat-id chat)))
      (beeper-api-decline-request
       id
       :then (lambda (_)
               (beeper-report 'decline-request 'done "Request declined"
                              :chat chat)
               ;; The deletion may have arrived before this answer.
               (beeper-info--kill-when-removed id))
       :else (beeper-report-on-error 'decline-request "decline the request"
                                     :chat chat)))))

(defun beeper-info--block (chat report-spam)
  "Block the other person in CHAT, reporting spam if REPORT-SPAM."
  (beeper-info--require-patch "Blocking")
  (when (eq (beeper-chat-type chat) 'group)
    (user-error "Blocking works only in direct chats"))
  ;; As in Beeper Desktop, the bridge says what it can do.
  (cond ((not (beeper-chat-can-block-p chat))
         (user-error "Blocking is not possible on %s"
                     (beeper-info--network chat)))
        ((and report-spam (not (beeper-chat-can-report-spam-p chat)))
         (user-error "Spam cannot be reported on %s, only blocked"
                     (beeper-info--network chat))))
  (let ((consequence (if report-spam "nobody reported" "nobody blocked"))
        (title (beeper-chat-title chat))
        (action (if report-spam 'report-spam 'block)))
    (beeper-info--require-connection consequence)
    (if (not (yes-or-no-p
              (if report-spam
                  (format "Report %s as spam to %s and block them? "
                          title (beeper-info--network chat))
                (format "Block %s on %s, so that they cannot message \
you? " title (beeper-info--network chat)))))
        (beeper-report action 'cancelled
                       (if report-spam "Not reported" "Not blocked")
                       :chat chat)
      (beeper-info--require-connection consequence)
      (beeper-api-block
       (beeper-chat-id chat) :report-spam report-spam
       :then (lambda (_)
               (beeper-report action 'done
                              (format (if report-spam
                                          "Reported %s as spam and blocked them"
                                        "Blocked %s")
                                      title)
                              :chat chat))
       :else (beeper-report-on-error action
                                     (if report-spam "report and block" "block")
                                     :chat chat)))))

(defun beeper-chat-block (chat)
  "Block the other person in the direct chat CHAT, after confirmation.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--block chat nil))

(defun beeper-chat-report-spam (chat)
  "Report the other person in the direct chat CHAT as spam and block them.
Interactively, CHAT is the chat at point or of the current buffer.
Asks for confirmation first."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--block chat t))

;;;; Deleting a chat

(defun beeper-info--read-for-everyone (chat)
  "Return whether to delete CHAT for everyone, asking when both can be.
Signal a user error when CHAT can be deleted in neither way.  As in
Beeper Desktop, a chat that can be deleted only for everyone is."
  (let* ((caps (beeper-chat-capabilities chat))
         (for-me (alist-get 'deleteChat caps))
         (for-everyone (alist-get 'deleteChatForEveryone caps)))
    (cond ((and for-me for-everyone)
           (y-or-n-p (format "Delete %s for everyone in it, not only for \
you? " (beeper-chat-title chat))))
          (for-everyone t)
          (for-me nil)
          (t (user-error "%s cannot be deleted on %s"
                         (beeper-chat-title chat) (beeper-info--network chat))))))

(defun beeper-chat-delete (chat)
  "Delete CHAT on its network, after confirmation.
Interactively, CHAT is the chat at point or of the current buffer.
When CHAT can be deleted both for you and for everyone in it, asks
which.  Its buffer is killed, its unsent text kept on the kill ring.
A merged chat is not deleted: unmerge it first."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-info--require-patch "Deleting a chat")
  (when (beeper-chat-merged-p chat)
    (user-error "A merged chat cannot be deleted; unmerge it first"))
  (beeper-info--require-connection "chat not deleted")
  (let* ((title (beeper-chat-title chat))
         (for-everyone (beeper-info--read-for-everyone chat)))
    (if (not (yes-or-no-p
              (format (if for-everyone
                          "Permanently delete %s on %s, for everyone in it? "
                        "Permanently delete %s on %s, for you only? ")
                      title (beeper-info--network chat))))
        (beeper-report 'delete-chat 'cancelled "Not deleted" :chat chat)
      (beeper-info--require-connection "chat not deleted")
      (let ((id (beeper-chat-id chat)))
        (beeper-api-delete-chat
         id :for-everyone for-everyone
         :then (lambda (answer)
                 (let* ((left (and (alist-get 'left answer) t))
                        (done (format (if left "Left %s" "Deleted %s") title)))
                   (beeper-report 'delete-chat 'done done :chat chat
                                  :left left)
                   (beeper-info--kill-when-removed
                    id
                    (lambda (buffer)
                      (when-let* ((note (beeper-input-kill-keeping-text
                                         buffer)))
                        (beeper-report 'delete-chat 'done (concat done note)
                                       :chat chat :left left))))
                   ;; The server announces it once the room is gone;
                   ;; meanwhile it may still list it.  Desktop drops it
                   ;; at once, as here.
                   (beeper-store-remove-chat id)))
         :else (beeper-report-on-error 'delete-chat "delete the chat"
                                       :chat chat))))))

;;;; Chat info buffer

(defun beeper-info--change-timer (chat)
  "Ask for a disappearing-message timer for CHAT and set it."
  (beeper-info--require-connection)
  (beeper-chat-set-disappearing-timer chat (beeper-info--read-timer chat)))

(defvar beeper-info--buffers nil
  "Live chat info buffers.")

(defvar-local beeper-info--participants nil
  "The chat's full participant list as last fetched, or nil.")

(defvar-local beeper-info--total nil
  "The participant total reported with `beeper-info--participants'.")

(defvar-local beeper-info--loading nil
  "Non-nil while the participant list is being fetched.")

(defun beeper-info--label (label)
  "Return LABEL followed by a colon, in the label face."
  (propertize (concat label ":") 'face 'beeper-info-label))

(defun beeper-info--button (label action chat-id)
  "Insert a button reading [LABEL] to call ACTION with the chat CHAT-ID."
  (insert " ")
  (insert-text-button (concat "[" label "]")
                      'action (lambda (button)
                                (if-let* ((chat (beeper-store-chat
                                                 (button-get button 'beeper-chat-id))))
                                    (funcall action chat)
                                  (beeper-report
                                   'button 'refused
                                   "This chat is no longer available")))
                      'beeper-chat-id chat-id
                      'follow-link t
                      'help-echo label))

(defun beeper-info--state-line (label on chat-id command on-button off-button)
  "Insert the line LABEL saying ON as yes or no, with a button.
The button reads ON-BUTTON when ON, else OFF-BUTTON, and calls COMMAND
with the chat CHAT-ID."
  (insert (beeper-info--label label) " " (if on "yes" "no"))
  (beeper-info--button (if on on-button off-button) command chat-id)
  (insert "\n"))

(defun beeper-info--participant-line (user)
  "Insert the line for participant USER."
  (insert "  ")
  (when-let* ((avatar (and (beeper-info--avatars-p)
                           (beeper-image-user-avatar user 1))))
    (insert (beeper-image-avatar-string avatar 1 0) " "))
  (insert (or (beeper-user-name user) (beeper-user-id user) "?"))
  (when (or (beeper-user-self-p user) (beeper-store-self-p (beeper-user-id user)))
    (insert " " (propertize "(you)" 'face 'beeper-info-note)))
  (when (beeper-user-admin-p user)
    (insert " " (propertize "(admin)" 'face 'beeper-info-note)))
  (insert "\n"))

(define-button-type 'beeper-info-member
  'face nil
  'follow-link t
  'action #'beeper-info--open-member
  'help-echo "RET or mouse-1: this member chat's own info")

(defun beeper-info--open-member (button)
  "Show the info of the member chat that BUTTON names."
  (if-let* ((chat (beeper-store-chat (button-get button 'beeper-chat-id))))
      (beeper-chat-info chat)
    (beeper-report 'button 'refused "This chat is no longer available")))

(defun beeper-info--default-member (chat members)
  "Return the default member among MEMBERS, those of merged CHAT here.
That is the one CHAT names as its default, else the first; nil when
MEMBERS is empty.  This is Beeper Desktop's rule."
  (or (cl-find (beeper-chat-merge-default chat) members
               :key #'beeper-chat-id :test #'equal)
      (car members)))

(defun beeper-info--member-line (member members default)
  "Insert the line for MEMBER, one of MEMBERS of a merged chat.
It reads its title and network, the identifier telling it apart when
another member shares the network, and \"(default)\" when it is
DEFAULT.  The line is a button showing MEMBER's own info."
  (let ((id (beeper-chat-id member)))
    (insert "  ")
    (insert (make-text-button
             (beeper-network-member-text member members t)
             nil :type 'beeper-info-member 'beeper-chat-id id))
    (when (eq member default)
      (insert " " (propertize "(default)" 'face 'beeper-info-note)))
    (insert "\n")))

(defun beeper-info--insert-members (chat)
  "Insert the member chats of the merged CHAT that are on this device."
  (let* ((members (beeper-store-member-chats chat))
         (default (beeper-info--default-member chat members)))
    (if (null members)
        (insert "  " (propertize "none on this device" 'face 'beeper-info-note)
                "\n")
      (dolist (member members)
        (beeper-info--member-line member members default)))))

(defun beeper-info--avatars-p ()
  "Return non-nil if avatars are to be shown in this buffer.
The option is `beeper-chat-show-avatars', which is loaded with the chat
buffers: the info may be opened from the chat list before any is."
  (require 'beeper-chat)
  (and beeper-chat-show-avatars (beeper-image-available-p)))

(defun beeper-info--insert (chat)
  "Insert the description of CHAT."
  (let* ((id (beeper-chat-id chat))
         (people (or beeper-info--participants (beeper-chat-participants chat)))
         (total (max (length people) (or (beeper-chat-participants-total chat) 0)))
         (expiry (beeper-chat-expiry-seconds chat))
         (description (beeper-chat-description chat))
         (merged (beeper-chat-merged-p chat)))
    ;; The avatar is three lines tall, beside the first three lines.
    (let* ((avatar (and (beeper-info--avatars-p)
                        (beeper-image-chat-avatar chat 3)))
           (beside (lambda (line)
                     (when avatar
                       (insert (beeper-image-avatar-string avatar 3 line)
                               " ")))))
      (funcall beside 0)
      (insert (propertize (or (beeper-chat-title chat) id)
                          'face 'beeper-info-title)
              "\n")
      (funcall beside 1)
      (insert (beeper-info--label "Type") " "
              (cond (merged "merged chat")
                    ((eq (beeper-chat-type chat) 'group) "group")
                    (t "direct chat"))
              "\n")
      (funcall beside 2)
      (if merged
          ;; Its own network and account are Beeper's: its members'
          ;; are the ones that say something.
          (insert (beeper-info--label
                   (format "Members (%d)"
                           (length (beeper-store-member-chats chat))))
                  "\n")
        (insert (beeper-info--label "Network") " "
                (or (beeper-network-chat-name chat) "unknown") "\n")))
    (if merged
        (beeper-info--insert-members chat)
      (insert (beeper-info--label "Account") " "
              (beeper-info--account-name (beeper-chat-account-id chat)) "\n"))
    (when (and description (not (string-empty-p description)))
      (insert (beeper-info--label "Description") "\n")
      (dolist (line (split-string description "\n"))
        (insert "  " line "\n")))
    (insert "\n")
    (beeper-info--state-line "Muted" (beeper-chat-muted-p chat) id
                             #'beeper-chat-toggle-mute "Unmute" "Mute")
    (beeper-info--state-line "Pinned" (beeper-chat-pinned-p chat) id
                             #'beeper-chat-toggle-pin "Unpin" "Pin")
    (beeper-info--state-line "Archived" (beeper-chat-archived-p chat) id
                             #'beeper-chat-toggle-archive "Unarchive" "Archive")
    (beeper-info--state-line "Low priority" (beeper-chat-low-priority-p chat) id
                             #'beeper-chat-toggle-low-priority
                             "Remove low priority" "Make low priority")
    (cond
     (merged
      (insert (beeper-info--label "Manage"))
      (beeper-info--button "Rename" #'beeper-chat-rename id)
      (beeper-info--button "Edit members" #'beeper-chat-edit-members id)
      (beeper-info--button "Set default member" #'beeper-chat-set-default-member id)
      (beeper-info--button "Unmerge" #'beeper-chat-unmerge id)
      (insert "\n"))
     ((beeper-merge-mergeable-p chat)
      (insert (beeper-info--label "Merged") " no")
      (beeper-info--button "Merge with…" #'beeper-chat-merge id)
      (insert "\n")))
    ;; A merged chat has no timer, and its people are its members'.
    (unless merged
      (insert (beeper-info--label "Disappearing messages") " "
              (if (and expiry (> expiry 0)) (beeper-info--duration expiry) "off"))
      (beeper-info--button "Change" #'beeper-info--change-timer id)
      (insert "\n\n")
      (insert (beeper-info--label (format "Participants (%d)" total)))
      (when (and beeper-info--loading (< (length people) total))
        (insert " " (propertize "loading the full list" 'face 'beeper-info-note)))
      (insert "\n")
      (mapc #'beeper-info--participant-line people))))

(defun beeper-info--render ()
  "Redraw the current info buffer from the store."
  (let ((inhibit-read-only t)
        (chat (beeper-store-chat beeper-info--id))
        (lines (mapcar (lambda (w) (cons w (line-number-at-pos (window-point w))))
                       (get-buffer-window-list nil nil t)))
        (line (line-number-at-pos))
        (column (current-column)))
    (erase-buffer)
    (if chat
        (progn
          (rename-buffer (format "*Beeper info: %s*" (beeper-chat-title chat)) t)
          (beeper-info--insert chat))
      (insert "This chat is no longer available.\n"))
    (goto-char (point-min))
    (forward-line (1- line))
    (move-to-column column)
    (pcase-dolist (`(,window . ,n) lines)
      (set-window-point window (save-excursion
                                 (goto-char (point-min))
                                 (forward-line (1- n))
                                 (point))))))

(defun beeper-info--fetch (buffer)
  "Fetch the full participant list of BUFFER's chat.
For a merged chat, fetch instead its member chats not in the store:
the chat list never brings them."
  (with-current-buffer buffer
    (let ((chat (beeper-store-chat beeper-info--id)))
      (cond
       ((not (beeper-store-ready-p)))
       ((beeper-chat-merged-p chat) (beeper-store-fetch-members chat t))
       (t
        (setq beeper-info--loading t)
        (beeper-api-get-chat
         beeper-info--id :max-participants -1
         :then (lambda (chat)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (setq beeper-info--participants (beeper-chat-participants chat)
                           beeper-info--total (beeper-chat-participants-total chat)
                           beeper-info--loading nil)))
                 ;; Not stored: a newer refresh may have overtaken this
                 ;; answer, which would bring back an older state.
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer (beeper-info--render))))
         :else (lambda (err)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (setq beeper-info--loading nil)
                     (beeper-info--render)))
                 (beeper-report 'load-participants 'failed
                                (format "Beeper: could not load the \
participants: %s" (beeper-api-error-string err))
                                :chat chat :error err))))))))

(defun beeper-info--on-chat-updated (old new)
  "Redraw the info buffers of the chat that changed from OLD to NEW.
A merged chat's info also lists its members, so it is redrawn when one
of them changes."
  (let ((id (beeper-chat-id (or new old))))
    (dolist (buffer beeper-info--buffers)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (cond
           ((equal beeper-info--id id)
            ;; Membership changed: the list held here is out of date.
            (when (and new beeper-info--total (not beeper-info--loading)
                       (beeper-chat-participants-total new)
                       (/= (beeper-chat-participants-total new) beeper-info--total))
              (beeper-info--fetch buffer))
            ;; Members joined: fetch those not here yet.
            (when (and new (beeper-store-members-changed-p old new))
              (beeper-info--fetch buffer))
            (beeper-info--render))
           ((or (equal (beeper-store-merged-id-of id) beeper-info--id)
                (and old (equal (beeper-chat-merged-into old) beeper-info--id)))
            (beeper-info--render))))))))

(defun beeper-info--teardown ()
  "Forget the info buffer, on a kill or a change of mode.
With the last one gone, stop following the store."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-info--teardown t)
  (setq beeper-info--buffers (delq (current-buffer) beeper-info--buffers))
  (unless beeper-info--buffers
    (remove-hook 'beeper-chat-updated-functions #'beeper-info--on-chat-updated)))

(defun beeper-info-refresh ()
  "Fetch the chat's participants again and redraw."
  (interactive nil beeper-info-mode)
  (beeper-info--render)
  (beeper-info--fetch (current-buffer)))

(defvar-keymap beeper-info-mode-map
  :doc "Keymap for `beeper-info-mode'."
  :parent special-mode-map
  "TAB" #'forward-button
  "<backtab>" #'backward-button
  "g" #'beeper-info-refresh
  "P" #'beeper-chat-toggle-pin
  "^" #'beeper-chat-toggle-pin
  "M" #'beeper-chat-toggle-mute
  "A" #'beeper-chat-toggle-archive
  "L" #'beeper-chat-toggle-low-priority
  "T" #'beeper-chat-set-disappearing-timer
  "r" #'beeper-chat-toggle-read
  "R" #'beeper-chat-rename
  "E" #'beeper-chat-edit-members
  "D" #'beeper-chat-set-default-member
  "U" #'beeper-chat-unmerge
  "K" #'beeper-chat-delete)

(define-derived-mode beeper-info-mode special-mode "Beeper Info"
  "Major mode for a Beeper chat's information.

\\{beeper-info-mode-map}"
  (setq buffer-undo-list t)
  (push (current-buffer) beeper-info--buffers)
  (add-hook 'beeper-chat-updated-functions #'beeper-info--on-chat-updated)
  (add-hook 'kill-buffer-hook #'beeper-info--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-info--teardown nil t))

(defun beeper-info--buffer (chat-id)
  "Return the info buffer of CHAT-ID, or nil."
  (cl-find-if (lambda (buffer)
                (and (buffer-live-p buffer)
                     (equal (buffer-local-value 'beeper-info--id buffer) chat-id)))
              beeper-info--buffers))

(defun beeper-chat-info (chat)
  "Show the information and settings of CHAT.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (let* ((id (beeper-chat-id chat))
         (buffer (beeper-info--buffer id)))
    (unless buffer
      (setq buffer (generate-new-buffer
                    (format "*Beeper info: %s*" (beeper-chat-title chat))))
      (with-current-buffer buffer
        (beeper-info-mode)
        (setq beeper-info--id id)
        (beeper-info--render)
        (goto-char (point-min))))
    (with-current-buffer buffer
      (beeper-info--fetch buffer))
    (pop-to-buffer buffer)
    buffer))

;;;; Switching chats

(defun beeper-info--more-recent-p (a b)
  "Return non-nil if chat A was active more recently than chat B.
Of two as recent, the one with the smaller ID comes first."
  (if (/= (beeper-chat-last-activity a) (beeper-chat-last-activity b))
      (> (beeper-chat-last-activity a) (beeper-chat-last-activity b))
    (string< (beeper-chat-id a) (beeper-chat-id b))))

(defun beeper-info--activity-date (chat)
  "Return the date of CHAT's last activity, as \"2026-04-11\", or nil.
That is how the chat list gives a date older than a week."
  (let ((time (beeper-chat-last-activity chat)))
    (and (> time 0) (format-time-string "%Y-%m-%d" time))))

(defun beeper-info--date-annotation (chat)
  "Return the annotation of CHAT giving the date of its last activity.
It tells apart chats offered under names alike.  Empty when CHAT has
no activity."
  (if-let* ((date (beeper-info--activity-date chat)))
      (propertize (concat "  " date) 'face 'completions-annotations)
    ""))

(defun beeper-info--switch-candidates ()
  "Return an alist of unique names to chats, in the order to offer them.
Unread chats come first, then by most recent activity.  Chats with the
same title get their network added, and a number if still the same.
Members of merged chats are left out: their merged chat stands for them."
  (beeper-info--unique-names
   (sort (beeper-store-listed-chats)
         (lambda (a b)
           (let ((ua (beeper-info--unread-p a))
                 (ub (beeper-info--unread-p b)))
             (cond ((and ua (not ub)) t)
                   ((and ub (not ua)) nil)
                   (t (beeper-info--more-recent-p a b))))))))

(defun beeper-info--unique-names (chats)
  "Return an alist of a unique name to each of CHATS, in their order.
Chats with the same title get their network added, and a number if
still the same."
  (let ((title (lambda (chat) (or (beeper-chat-title chat) (beeper-chat-id chat))))
        (counts (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'equal)))
    (dolist (chat chats)
      (cl-incf (gethash (funcall title chat) counts 0)))
    (mapcar (lambda (chat)
              (let* ((name (funcall title chat))
                     (name (if (> (gethash name counts) 1)
                               (format "%s (%s)" name
                                       (or (beeper-network-chat-name chat) "?"))
                             name))
                     (n (cl-incf (gethash name seen 0))))
                (cons (if (> n 1) (format "%s <%d>" name n) name) chat)))
            chats)))

(defun beeper-info--read-chat (prompt)
  "Read a chat with completion, with PROMPT; return its ID."
  (unless (beeper-store-chats)
    (user-error (if beeper-connection-state
                    "No chats loaded yet"
                  "Not connected; run `M-x beeper' first")))
  (let* ((choices (beeper-info--switch-candidates))
         (annotate
          (lambda (name)
            (when-let* ((chat (cdr (assoc name choices))))
              (let ((n (beeper-chat-unread-count chat)))
                (concat
                 "  "
                 (or (beeper-network-chat-name chat 'completions-annotations)
                     "")
                 (beeper-info--date-annotation chat)
                 (propertize
                  (cond ((> n 0) (format "  %d unread" n))
                        ((beeper-chat-marked-unread-p chat) "  unread")
                        (t ""))
                  'face 'completions-annotations))))))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata (category . beeper-chat)
                                 (annotation-function . ,annotate)
                                 (display-sort-function . identity)
                                 (cycle-sort-function . identity))
                    (complete-with-action action choices string pred))))
         (name (completing-read prompt table nil t)))
    (beeper-chat-id (or (cdr (assoc name choices))
                        (user-error "No chat called %s" name)))))

;;;###autoload
(defun beeper-chat-switch (chat-id)
  "Open the chat CHAT-ID, read by name with completion.
Unread chats are offered first, then the most recently active."
  (interactive (list (beeper-info--read-chat "Chat: ")))
  (beeper-chat-open chat-id))

;;;; Starting a direct chat

(defun beeper-info--read-account ()
  "Read an account with completion and return its ID.
With a single account, return it without asking."
  (let* ((accounts (or (beeper-store-accounts) (user-error "No accounts")))
         (choices (mapcar (lambda (account)
                            (cons (beeper-info--account-name
                                   (beeper-account-id account))
                                  (beeper-account-id account)))
                          accounts)))
    ;; Two accounts on one network as the same user: add the ID.
    (when (/= (length (delete-dups (mapcar #'car choices))) (length choices))
      (setq choices (mapcar (lambda (cell)
                              (cons (format "%s %s" (car cell) (cdr cell))
                                    (cdr cell)))
                            choices)))
    (if (cdr choices)
        (or (cdr (assoc (completing-read "Account: " choices nil t) choices))
            (user-error "No account chosen"))
      (cdar choices))))

(defun beeper-info--contact-name (user)
  "Return the completion candidate for contact USER."
  (let ((detail (or (beeper-user-username user) (beeper-user-phone user)
                    (beeper-user-email user))))
    (if (and detail (not (equal detail (beeper-user-name user))))
        (format "%s (%s)" (beeper-user-name user) detail)
      (beeper-user-name user))))

(defun beeper-info--choose-contact (account-id query users)
  "Ask which of USERS, found for QUERY on ACCOUNT-ID, to start a chat with."
  (if (null users)
      (beeper-report 'start-chat 'none
                     (format "No contacts match \"%s\"" query))
    (let* ((seen (make-hash-table :test #'equal))
           ;; The server lists a WhatsApp contact under both its LID and its ghost MXID.
           (users (cl-remove-duplicates
                   users :test (lambda (a b) (and a b (equal a b)))
                   :key #'beeper-user-phone :from-end t))
           (choices (mapcar (lambda (user)
                              (let* ((name (beeper-info--contact-name user))
                                     (n (cl-incf (gethash name seen 0))))
                                (cons (if (> n 1) (format "%s <%d>" name n) name)
                                      user)))
                            users))
           (annotate (lambda (name)
                       (let ((user (cdr (assoc name choices))))
                         (when (and user (beeper-user-cannot-message-p user))
                           (propertize "  cannot be messaged"
                                       'face 'completions-annotations)))))
           (table (lambda (string pred action)
                    (if (eq action 'metadata)
                        `(metadata (annotation-function . ,annotate)
                                   (display-sort-function . identity))
                      (complete-with-action action choices string pred))))
           ;; Timers run with quitting inhibited; the prompt must allow it.
           (inhibit-quit nil)
           (user (cdr (assoc (completing-read "Start a chat with: " table nil t)
                             choices))))
      (if user
          (beeper-info--start account-id user)
        (beeper-report 'start-chat 'cancelled "No contact chosen")))))

(defun beeper-info--start (account-id user)
  "Start or find the direct chat with USER on ACCOUNT-ID and open it."
  (cond
   ((beeper-user-cannot-message-p user)
    (beeper-report 'start-chat 'refused
                   (format "%s cannot be messaged from this account"
                           (beeper-user-name user))))
   ((not (beeper-store-ready-p))
    (beeper-report 'start-chat 'refused "Not connected; no chat started"))
   (t
    (beeper-api-start-chat
     account-id (beeper-user-id user)
     :then (lambda (json)
             (let ((chat-id (or (alist-get 'id json) (alist-get 'chatID json)))
                   (existing (equal (alist-get 'status json) "existing")))
               (beeper-api-get-chat
                chat-id
                :then (lambda (chat)
                        (beeper-store-put-chat chat)
                        (beeper-chat-open chat-id)
                        (beeper-report 'start-chat 'done
                                       (format (if existing
                                                   "Opened your chat with %s"
                                                 "Started a chat with %s")
                                               (beeper-user-name user))
                                       :chat (beeper-store-chat chat-id)
                                       :existing existing))
                :else (beeper-report-on-error 'start-chat "load the new chat"))))
     :else (beeper-report-on-error 'start-chat "start the chat")))))

;;;###autoload
(defun beeper-start-chat (account-id query)
  "Start a direct chat on ACCOUNT-ID with a contact found by QUERY.
Interactively, ask for the account, then for the search text, then
which of the contacts found to write to."
  (interactive (progn
                 (beeper-info--require-connection "no chat started")
                 (list (beeper-info--read-account)
                       (read-string "Search contacts: "))))
  (beeper-info--require-connection "no chat started")
  (when (string-empty-p (string-trim query))
    (user-error "Nothing to search for"))
  (beeper-report 'start-chat 'progress "Searching contacts...")
  (beeper-api-search-contacts
   account-id query
   :then (lambda (users)
           (message nil)
           ;; Prompt from a timer, not from inside the process filter.
           (run-at-time 0 nil #'beeper-info--choose-contact
                        account-id query users))
   :else (beeper-report-on-error 'start-chat "search the contacts")))

(provide 'beeper-info)

;;; beeper-info.el ends here
