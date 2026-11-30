;;; beeper-input.el --- The input area of chat buffers  -*- lexical-binding: t; -*-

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

;; The input area at the bottom of a chat buffer: an optional line
;; saying what the next message replies to, edits or attaches, a
;; read-only prompt, and the editable Markdown text after it, to the
;; end of the buffer.  Messages are sent with RET.  A sent message
;; shows as a stand-in under the send's pendingMessageID until the
;; server has its own record; see `beeper-store-add-outgoing'.
;;
;; Unsent text is also written to the server's draft when the buffer
;; is left, and typing notifications are sent on a patched server.  A
;; patched server also shares drafts with your other devices (see
;; `beeper-sync-drafts'); one left there shows in an input that holds
;; nothing typed since.
;;
;; In a merged chat, a line above the prompt names the member chat the
;; next message goes to, chosen by Beeper's rule and held while there
;; is a draft; `C-c C-o', or RET on that line, picks another.  Replies
;; and edits go to the member holding their message.
;;
;; A message request has an action bar instead (accept, decline, block,
;; report spam), which gives way to the input area once the server
;; sends the chat again without the request flag.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'mailcap)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-html)
(require 'beeper-msg)
(require 'beeper-chat)
(require 'beeper-network)

(declare-function dired-get-marked-files "dired")
(declare-function dnd-get-local-file-name "dnd" (uri &optional must-exist))

(autoload 'beeper-chat-accept-request "beeper-info" nil t)
(autoload 'beeper-chat-decline-request "beeper-info" nil t)
(autoload 'beeper-chat-block "beeper-info" nil t)
(autoload 'beeper-chat-report-spam "beeper-info" nil t)
(autoload 'beeper-info--date-annotation "beeper-info")
(autoload 'beeper-merge-read-member "beeper-merge")

(defgroup beeper-input nil
  "The input area of chat buffers."
  :group 'beeper
  :prefix "beeper-input-")

;;;; Options, faces and hooks

(defcustom beeper-input-prompt ">>> "
  "The prompt before the text of the next message."
  :type 'string
  :group 'beeper-input)

(defcustom beeper-input-save-draft t
  "Non-nil means write unsent text to the server's draft on leaving a chat."
  :type 'boolean
  :group 'beeper-input)

(defcustom beeper-input-send-typing t
  "Non-nil means tell the chat while you type, on a patched server."
  :type 'boolean
  :group 'beeper-input)

(defface beeper-input-prompt '((t :inherit minibuffer-prompt))
  "Face of the input prompt."
  :group 'beeper-input)

(defface beeper-input-state '((t :inherit shadow))
  "Face of the line saying what the next message replies to or attaches."
  :group 'beeper-input)

(defvar beeper-input-before-send-functions nil
  "Abnormal hook run with the TEXT about to be sent.
Each function returns the text to send, possibly changed, or nil to
cancel sending.")

;;;; State

(defvar beeper-input-redraw-hook nil
  "Hook run in a chat buffer once its input area has been drawn again.
The lines above the prompt, and the prompt or what stands in its place,
may then say something new: who the next message goes to, the reply,
edit or attachment, or that the chat is a request or read-only.  Some
redraws come from timers, such as a merged chat's send target changing
once a message no longer holds it.")

(defvar beeper-input--typing-interval 25
  "Seconds between repeated typing notifications while typing.
The server's typing notification lapses after 30 seconds.")

(defvar beeper-input--typing-idle 5
  "Seconds without edits after which typing is reported as stopped.")

(defvar-local beeper-input--start nil
  "Marker at the start of the editable text, after the prompt.")

(defvar-local beeper-input--read-only nil
  "What replaces the prompt when the chat takes no input, or nil.
That is `exited' for a chat the user left or was removed from,
`read-only' for a read-only chat, `request' for a message request, and
`request-stock' for one on a server without the patch.")

(defvar-local beeper-input--reply nil "The message the next one replies to.")
(defvar-local beeper-input--edit nil "The own message being edited.")
(defvar-local beeper-input--edit-saved nil
  "The input text from before the edit began.")
(defvar-local beeper-input--attachment nil "The file to attach.")
(defvar-local beeper-input--attachment-temp nil
  "Non-nil when the attachment is a temporary file to delete after use.")
(defvar-local beeper-input--sending nil "Non-nil while a send is on its way.")

(defvar-local beeper-input--history nil "Texts sent from this buffer, newest first.")
(defvar-local beeper-input--history-index nil
  "Index into `beeper-input--history' being shown, or nil.")
(defvar-local beeper-input--history-saved nil
  "The unsent text from before browsing the history.")

(defvar-local beeper-input--draft ""
  "The text last written to, or read from, the server's draft.")

(defvar-local beeper-input--draft-html nil
  "The server's draft as last written or read here, its HTML, or nil.
A chat whose draft is something else got it from another device.")

(defvar-local beeper-input--was-modified nil
  "Whether the buffer was modified before the change being made.")

(defvar-local beeper-input--typing-sent nil
  "When typing was last reported, as float seconds, or nil.")
(defvar-local beeper-input--typing-timer nil)
(defvar-local beeper-input--typing-chat nil
  "The ID of the chat typing was last reported to, or nil.")

(defconst beeper-input--target-hold (* 30 60)
  "Seconds your own latest message keeps a merged chat's send target.
Once it is older, the default member is chosen again, as in Beeper.")

(defvar-local beeper-input--target nil
  "In a merged chat, the ID of the member chat messages are sent to.
Nil in any other chat, and in a merged chat with no members.")

(defvar-local beeper-input--target-picked nil
  "Non-nil once the send target was picked by hand; it is kept then.")

(defvar-local beeper-input--restored-draft nil
  "The draft put in the input when the buffer opened, until the newest load.
While the input holds just that text it does not hold a merged chat's
send target: the target was chosen before the messages loaded, by
less than they tell, and the draft does not record one.  Nil once the
newest messages have loaded.")

(defvar-local beeper-input--target-timer nil
  "Timer choosing the send target again when your own message's hold lapses.")

(defvar-local beeper-input--target-shown nil
  "The text of the send target line as last drawn, or nil.")

(defvar beeper-input--code-edit nil
  "Non-nil while the input is changed by code rather than by typing.")

;;;; Text

(defun beeper-input--area-p ()
  "Return non-nil if the current buffer has an editable input area."
  (and beeper-input--start (marker-position beeper-input--start)
       (not beeper-input--read-only)))

(defun beeper-input-text ()
  "Return the current input text."
  (if (beeper-input--area-p)
      (buffer-substring-no-properties beeper-input--start (point-max))
    ""))

(defun beeper-input--set-text (text)
  "Replace the input with TEXT, as code: no typing notification, no undo."
  (when (beeper-input--area-p)
    (let ((beeper-input--code-edit t)
          (inhibit-read-only t))
      (save-excursion
        (delete-region beeper-input--start (point-max))
        (goto-char (point-max))
        (insert text))
      (unless (eq buffer-undo-list t)
        (setq buffer-undo-list nil)))))

(defun beeper-input--goto-input ()
  "Move point, in the buffer and its windows, to the end of the input."
  (goto-char (point-max))
  (dolist (window (get-buffer-window-list nil nil t))
    (set-window-point window (point-max))))

;;;; Drawing

(defun beeper-input--size (file)
  "Return the size of FILE in human-readable form, or nil."
  (let ((size (file-attribute-size (file-attributes file))))
    (and size (file-size-human-readable size nil " " "B"))))

(defun beeper-input--state-lines ()
  "Return the lines saying what the next message replies to, edits or attaches.
In a merged chat, the first says which member it goes to."
  (let ((lines nil)
        (target (beeper-input--target-line)))
    (setq beeper-input--target-shown (and target (substring-no-properties target)))
    (when target
      (push target lines))
    (when beeper-input--reply
      (let ((msg beeper-input--reply))
        (push (truncate-string-to-width
               (string-replace
                "\n" " "
                (format "Replying to %s: %s"
                        (or (beeper-chat--sender-name (beeper-msg-sender-id msg))
                            (beeper-msg-sender-name msg) "")
                        (let ((text (beeper-msg-text msg)))
                          (if (and text (not (string-empty-p text)))
                              (beeper-html-preview text)
                            ""))))
               (max 20 (1- beeper-view-width))
               nil nil "…")
              lines)))
    (when beeper-input--edit
      (push "Editing your message" lines))
    (when beeper-input--attachment
      (push (string-join (delq nil (list "Attachment:"
                                         (file-name-nondirectory
                                          beeper-input--attachment)
                                         (beeper-input--size
                                          beeper-input--attachment)))
                         " ")
            lines))
    (nreverse lines)))

(defvar-keymap beeper-input-request-map
  :doc "Keymap on the action bar of a message request."
  :parent button-map
  "a" #'beeper-chat-accept-request
  "d" #'beeper-chat-decline-request
  "b" #'beeper-chat-block
  "r" #'beeper-chat-report-spam)

(defun beeper-input--push-request-button (button)
  "Run the command of request action BUTTON."
  (call-interactively (button-get button 'beeper-input-command)))

(defun beeper-input--request-bar (state chat)
  "Return the action bar of message request CHAT for STATE."
  (if (eq state 'request-stock)
      (propertize "This is a message request.  Accepting or declining it \
needs the beeper.el server patch.\n"
                  'face 'beeper-input-state)
    (let ((buttons
           (mapconcat
            (pcase-lambda (`(,label ,command ,key))
              (make-text-button (concat "[" label "]") nil
                                'action #'beeper-input--push-request-button
                                'beeper-input-command command
                                'help-echo (format "%s: %s" key label)))
            (append '(("Accept" beeper-chat-accept-request "a")
                      ("Decline" beeper-chat-decline-request "d"))
                    ;; The server blocks only the other person of a
                    ;; direct chat, and only where the network can.
                    (and chat (not (eq (beeper-chat-type chat) 'group))
                         (beeper-chat-can-block-p chat)
                         '(("Block" beeper-chat-block "b")))
                    (and chat (not (eq (beeper-chat-type chat) 'group))
                         (beeper-chat-can-report-spam-p chat)
                         '(("Report spam and block" beeper-chat-report-spam
                            "r"))))
            " ")))
      (let ((text (concat (propertize "This is a message request.  Accept \
it to reply.\n"
                                      'face 'beeper-input-state)
                          buttons "\n")))
        (put-text-property 0 (length text) 'keymap beeper-input-request-map
                           text)
        text))))

(defun beeper-input--prompt-string (state)
  "Return the state lines and the prompt, or the note or bar for STATE.
STATE is a value of `beeper-input--read-only'."
  (let* ((text (concat
                (mapconcat (lambda (line)
                             ;; Under the faces a line has of its own,
                             ;; such as a network's color.
                             (let ((line (concat line "\n")))
                               (add-face-text-property 0 (length line)
                                                       'beeper-input-state t line)
                               line))
                           (beeper-input--state-lines) "")
                (pcase state
                  ('nil (propertize beeper-input-prompt
                                    'face 'beeper-input-prompt))
                  ('exited (propertize "You are no longer in this chat.\n"
                                       'face 'beeper-input-state))
                  ('read-only (propertize "This chat is read-only.\n"
                                          'face 'beeper-input-state))
                  (_ (beeper-input--request-bar state
                                                (beeper-chat-buffer-chat)))))))
    ;; Front-sticky so that nothing is inserted before the prompt;
    ;; rear-nonsticky so that text can be typed after it, except
    ;; after a note or bar, whose keys then also apply at the end.
    (add-text-properties 0 (length text)
                         (list 'read-only t 'field 'beeper-input-prompt
                               'front-sticky t
                               'rear-nonsticky (not state))
                         text)
    text))

(defun beeper-input--state ()
  "Return what should replace the prompt now; see `beeper-input--read-only'."
  (let ((chat (beeper-chat-buffer-chat)))
    (cond ((null chat) nil)
          ((beeper-chat-exited-p chat) 'exited)
          ((beeper-chat-request-p chat)
           (if (beeper-store-patched-p) 'request 'request-stock))
          ((beeper-chat-read-only-p chat) 'read-only))))

(defun beeper-input--redraw ()
  "Redraw the state lines and the prompt, keeping point in the input."
  (when beeper-input--start
    (let ((state (beeper-input--state))
          (start beeper-chat--input-start))
      (beeper-chat--edit-above-input
        (let ((beeper-input--code-edit t))
          (save-excursion
            (delete-region start (or (marker-position beeper-input--start) start))
            (goto-char start)
            (set-marker-insertion-type start nil)
            (unwind-protect
                (insert (beeper-input--prompt-string state))
              (set-marker-insertion-type start t))
            (set-marker beeper-input--start (point)))))
      (setq beeper-input--read-only state))
    (run-hooks 'beeper-input-redraw-hook)))

;;;; Setup

(defconst beeper-input--hooks
  '((window-selection-change-functions . beeper-input--on-window-change)
    (window-buffer-change-functions . beeper-input--on-window-change)
    (beeper-chat-updated-functions . beeper-input--on-chat-updated)
    (beeper-connection-state-functions . beeper-input--on-state))
  "Hooks the input areas follow while there is a chat buffer.
They are added with each input area and removed with the last chat
buffer, by `beeper-input--teardown'.")

(defun beeper-input-setup ()
  "Insert the input area at the end of the current chat buffer."
  (setq beeper-input--start (make-marker))
  (setq buffer-undo-list nil)
  ;; The draft restored below holds it only once the newest messages
  ;; load: they may tell more than what is known now.
  (beeper-input--choose-target)
  (beeper-input--redraw)
  (when (beeper-input--area-p)
    (let* ((chat (beeper-chat-buffer-chat))
           (draft (and chat (beeper-chat-draft chat))))
      (when (and draft (string-empty-p (beeper-input-text)))
        (let ((text (beeper-html-to-markdown draft)))
          (beeper-input--set-text text)
          (setq beeper-input--draft text
                beeper-input--draft-html draft
                beeper-input--restored-draft text)))))
  ;; Drawing the prompt and the draft marked the buffer modified.
  (restore-buffer-modified-p nil)
  (add-hook 'before-change-functions #'beeper-input--before-change nil t)
  (add-hook 'beeper-view-width-change-hook #'beeper-input--redraw nil t)
  (add-hook 'after-change-functions #'beeper-input--after-change nil t)
  (add-hook 'beeper-chat--newest-loaded-hook #'beeper-input--on-newest-loaded nil t)
  (add-hook 'completion-at-point-functions #'beeper-input--complete-mention nil t)
  (add-hook 'kill-buffer-hook #'beeper-input--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-input--teardown nil t)
  (pcase-dolist (`(,hook . ,fn) beeper-input--hooks)
    (add-hook hook fn)))

(defun beeper-input--follow-state (&optional bar-changed)
  "Redraw the input area if the current chat's request or read-only state changed.
BAR-CHANGED non-nil means the buttons of a message request's bar did."
  (when (and beeper-input--start
             (or (not (eq (beeper-input--state) beeper-input--read-only))
                 (and bar-changed (eq beeper-input--read-only 'request))))
    (beeper-input--redraw)))

(defun beeper-input--on-chat-updated (old new)
  "Follow the change of a chat from OLD to NEW in its buffer.
That is an accepted request.  A change to a merged chat or one of its
members, such as a new message, a member gone or one that left, may
choose another send target in the merged chat's buffer."
  (when new
    (beeper-chat--in-buffer (beeper-chat-id new)
      (beeper-input--follow-draft old new)
      (beeper-input--follow-target)
      (beeper-input--follow-state
       (and old (not (and (eq (beeper-chat-can-block-p old)
                              (beeper-chat-can-block-p new))
                          (eq (beeper-chat-can-report-spam-p old)
                              (beeper-chat-can-report-spam-p new))))))))
  (dolist (id (delete-dups
               (delq nil (list (beeper-store-merged-id-of
                                (beeper-chat-id (or new old)))
                               (and old (beeper-chat-merged-into old))))))
    (beeper-chat--in-buffer id
      (beeper-input--follow-target))))

(defun beeper-input--on-state (state)
  "Redraw the input areas whose state depends on the patch, once STATE is ready."
  (when (eq state 'ready)
    (dolist (id (beeper-store-open-chat-ids))
      (when-let* ((buffer (beeper-store-chat-buffer id)))
        (with-current-buffer buffer
          (when (derived-mode-p 'beeper-chat-mode)
            (beeper-input--follow-state)))))))

;;;; Typing notifications

(defun beeper-input--before-change (_beg _end)
  "Note whether the buffer is modified, before a change."
  (setq beeper-input--was-modified (buffer-modified-p)))

(defun beeper-input--after-change (beg _end _len)
  "Follow a change at BEG to the buffer.
When the user changed the input, report typing.  In a merged chat, an
input left empty no longer holds the send target, so it is chosen
again, a moment later.

Any other change, to the history, the prompt or the input by code,
leaves the buffer modified only if it was and there is input still:
the buffer is modified by what the user typed, not by messages coming
in, and no longer once it is sent."
  (if (and (not beeper-input--code-edit)
           (beeper-input--area-p)
           (>= beg beeper-input--start))
      (progn
        (beeper-input--typing)
        (when (and (string-empty-p (beeper-input-text))
                   (beeper-input--merged-chat))
          (run-at-time 0 nil #'beeper-input--refollow-target
                       (current-buffer))))
    (restore-buffer-modified-p
     (and beeper-input--was-modified
          (beeper-input--area-p)
          (< beeper-input--start (point-max))))))

(defun beeper-input--send-typing (typing)
  "Tell the chat whether the user is TYPING.
In a merged chat, that is the member the message goes to; that typing
stopped goes where its start went."
  (let ((id (if typing
                (setq beeper-input--typing-chat (beeper-input--send-chat-id))
              (prog1 (or beeper-input--typing-chat beeper-chat--id)
                (setq beeper-input--typing-chat nil)))))
    (beeper-api-send-typing id typing :else #'ignore)))

(defun beeper-input--typing ()
  "Report typing, at most every `beeper-input--typing-interval' seconds."
  (when (and beeper-input-send-typing beeper-chat--id
             (beeper-store-patched-p) (beeper-store-ready-p)
             (beeper-input--typing-allowed-p))
    ;; The message now goes elsewhere in a merged chat: a reply began.
    (when (and beeper-input--typing-sent beeper-input--typing-chat
               (not (equal beeper-input--typing-chat
                           (beeper-input--send-chat-id))))
      (beeper-input--stop-typing))
    (let ((now (float-time)))
      (when (or (null beeper-input--typing-sent)
                (>= (- now beeper-input--typing-sent)
                    beeper-input--typing-interval))
        (setq beeper-input--typing-sent now)
        (beeper-input--send-typing t)))
    (when (timerp beeper-input--typing-timer)
      (cancel-timer beeper-input--typing-timer))
    (setq beeper-input--typing-timer
          (run-at-time beeper-input--typing-idle nil
                       #'beeper-input--typing-idle-stop (current-buffer)))))

(defun beeper-input--typing-idle-stop (buffer)
  "Report that typing stopped in BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq beeper-input--typing-timer nil)
      (beeper-input--stop-typing))))

(defun beeper-input--stop-typing ()
  "Report that typing stopped, if it was reported as going on."
  (when (timerp beeper-input--typing-timer)
    (cancel-timer beeper-input--typing-timer))
  (setq beeper-input--typing-timer nil)
  (when beeper-input--typing-sent
    (setq beeper-input--typing-sent nil)
    (when (beeper-store-ready-p)
      (beeper-input--send-typing nil))))

;;;; Drafts

(defun beeper-input--follow-draft (old new)
  "Show the draft of chat NEW, left on another device, in the input.
OLD is the chat before.  That is when the input holds nothing typed
since the draft was last written or read here, as Beeper's own apps
take a draft from another device only into an untouched composer."
  (when (beeper-input--area-p)
    (let ((html (beeper-chat-draft new)))
      (unless (or (equal html (and old (beeper-chat-draft old)))
                  (equal html beeper-input--draft-html)
                  beeper-input--edit
                  (not (equal (string-trim-right (beeper-input-text))
                              beeper-input--draft)))
        (let ((text (if html (beeper-html-to-markdown html) "")))
          (beeper-input--set-text text)
          (setq beeper-input--draft text
                beeper-input--draft-html html))))))

(defun beeper-input--draft-written (buffer)
  "Return a function taking the chat whose draft BUFFER wrote, and storing it."
  (lambda (chat)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq beeper-input--draft-html (beeper-chat-draft chat))))
    (beeper-store-put-chat chat)))

(defun beeper-input--save-draft (&optional killing)
  "Write the input to the server's draft if it changed since the last write.
KILLING means the buffer is being killed or leaving `beeper-chat-mode':
then text that cannot be written, not being connected or refused by the
server, goes to the kill ring, as no chat buffer holds it any more."
  (when (and beeper-input-save-draft beeper-chat--id (beeper-input--area-p)
             (not beeper-input--edit))
    (let* ((text (string-trim-right (beeper-input-text)))
           (keep (and killing (not (string-empty-p text))))
           (kept (if keep ".  Your unsent text is on the kill ring" "")))
      (unless (equal text beeper-input--draft)
        (if (not (beeper-store-ready-p))
            (progn
              (when keep (kill-new text))
              (beeper-report 'save-draft 'refused
                             (concat "Not connected; draft not saved" kept)
                             :chat (beeper-chat-buffer-chat)))
          (setq beeper-input--draft text)
          (let ((chat (beeper-chat-buffer-chat)))
            (beeper-api-set-draft
             beeper-chat--id (and (not (string-empty-p text)) text)
             :then (beeper-input--draft-written (current-buffer))
             :else (lambda (err)
                     (when keep (kill-new text))
                     (beeper-report 'save-draft 'failed
                                    (format "Beeper: draft not saved: %s%s"
                                            (beeper-api-error-string err) kept)
                                    :chat chat :error err)))))))))

(defun beeper-input--on-window-change (_frame)
  "Save the drafts of chat buffers that are no longer selected.
While the minibuffer is active, the buffer it was entered from is
still the one in use."
  (let* ((window (or (and (active-minibuffer-window)
                          (minibuffer-selected-window))
                     (selected-window)))
         (selected (window-buffer window)))
    (dolist (id (beeper-store-open-chat-ids))
      (let ((buffer (beeper-store-chat-buffer id)))
        (when (and buffer (not (eq buffer selected)))
          (with-current-buffer buffer
            (when (derived-mode-p 'beeper-chat-mode)
              (beeper-input--save-draft))))))))

(defun beeper-input--teardown ()
  "Save the draft and stop typing, on a kill or a change of mode.
With the last chat buffer gone, stop following the store and the windows."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-input--teardown t)
  (beeper-input--save-draft t)
  (beeper-input--stop-typing)
  (beeper-input--drop-attachment)
  (when (timerp beeper-input--target-timer)
    (cancel-timer beeper-input--target-timer))
  (unless (beeper-chat-other-buffer-p)
    (pcase-dolist (`(,hook . ,fn) beeper-input--hooks)
      (remove-hook hook fn))))

(defun beeper-input-kill-keeping-text (buffer)
  "Kill chat BUFFER, keeping its unsent text on the kill ring.
That is for a buffer whose chat can no longer keep a draft of it: a
merged chat unmerged, or a chat found to be a member, which never
opens alone.  Nothing is written as a draft.  During an edit, both
the edit and the text from before it are kept, the latter yanked
first.  Return the note to add to a message saying so, or nil if
there was no text."
  (let* ((texts (with-current-buffer buffer
                  (let ((text (string-trim-right (beeper-input-text))))
                    ;; Marked saved, so killing writes no draft.
                    (setq beeper-input--draft text)
                    (if beeper-input--edit
                        (list text (string-trim-right
                                    (or beeper-input--edit-saved "")))
                      (list text)))))
         (kept (cl-remove-if #'string-blank-p texts)))
    (mapc #'kill-new kept)
    (kill-buffer buffer)
    (pcase (length kept)
      (0 nil)
      (1 ".  Your unsent text is on the kill ring")
      (_ ".  Your unsent text and edit are on the kill ring"))))

;;;; Send target in a merged chat

(defun beeper-input--newest-of (member-ids msgs)
  "Return the newest of MSGS held by one of MEMBER-IDS, or nil.
Of two as new, the first given."
  (let (newest)
    (dolist (msg msgs)
      (when (and msg (beeper-msg-time msg)
                 (member (beeper-msg-chat-id msg) member-ids)
                 (or (null newest)
                     (> (beeper-msg-time msg) (beeper-msg-time newest))))
        (setq newest msg)))
    newest))

(defun beeper-input--hold-end (msg)
  "Return when MSG stops holding the send target, or nil if it does not.
Only your own message holds it, for `beeper-input--target-hold'."
  (and (beeper-msg-sender-p msg)
       (+ (beeper-msg-time msg) beeper-input--target-hold)))

(defun beeper-input-send-target (member-ids msgs default &optional now)
  "Return the one of MEMBER-IDS to send a merged chat's next message to.
MEMBER-IDS are the merged chat's members, in its order; MSGS are
messages of its members, of which the newest counts; DEFAULT is the
ID of its default member, or nil; NOW is the time in seconds,
default the current time.

That is the member holding the newest message, unless there is none,
or it is your own and `beeper-input--target-hold' seconds old or
more: then DEFAULT if it is one of MEMBER-IDS, else the first.  This
is Beeper's rule, Desktop's and the server's.  Return nil when there
are no members."
  (when member-ids
    (car (beeper-input--target-rule member-ids msgs default
                                    (or now (float-time))))))

(defun beeper-input--target-rule (member-ids msgs default now)
  "Return (TARGET . END) for `beeper-input-send-target', which see.
MEMBER-IDS, MSGS, DEFAULT and NOW are as there, NOW not optional.
END is when your own message that chose TARGET stops holding it, or
nil when TARGET holds no matter the time."
  (let* ((newest (beeper-input--newest-of member-ids msgs))
         (end (and newest (beeper-input--hold-end newest))))
    (if (and newest (or (null end) (< now end)))
        (cons (beeper-msg-chat-id newest) end)
      (cons (if (member default member-ids) default (car member-ids)) nil))))

(defun beeper-input--merged-chat ()
  "Return the current buffer's chat if it is a merged chat, or nil."
  (let ((chat (beeper-chat-buffer-chat)))
    (and (beeper-chat-merged-p chat) chat)))

(defun beeper-input--send-chat-id ()
  "Return the ID of the chat to send the next message to.
In a merged chat, that is the member holding the message replied to
or edited, or else the send target; in any other chat, the chat."
  (or (and (beeper-input--merged-chat)
           (cond (beeper-input--edit (beeper-msg-chat-id beeper-input--edit))
                 (beeper-input--reply (beeper-msg-chat-id beeper-input--reply))
                 (t beeper-input--target)))
      beeper-chat--id))

(defun beeper-input--send-chat ()
  "Return the stored chat to send the next message to, or the buffer's chat."
  (or (beeper-store-chat (beeper-input--send-chat-id))
      (beeper-chat-buffer-chat)))

(defun beeper-input--member-ids (chat)
  "Return the IDs of merged CHAT's members on this device, in its order.
Those are the members in the store; a member the server still names
but this device does not have is never sent to, as in Desktop."
  (mapcar #'beeper-chat-id (beeper-store-member-chats chat)))

(defun beeper-input--latest-msgs (chat)
  "Return the messages that may be the newest of merged CHAT's members.
Those are the previews of CHAT, as its member's message (see
`beeper-store-merged-preview'), and of its stored members, and the
last message in the buffer when it is at the live end."
  (delq nil (append (list (beeper-store-merged-preview chat)
                          (beeper-chat-live-newest-message))
                    (mapcar #'beeper-chat-preview
                            (beeper-store-member-chats chat)))))

(defun beeper-input--target-held-p ()
  "Return non-nil if the send target must not change on its own.
It is held after a pick by hand, and while there is a draft, a reply,
an edit or an attachment.  The draft restored when the buffer opened
holds it only once the newest messages have loaded, see
`beeper-input--restored-draft'."
  (or beeper-input--target-picked beeper-input--reply beeper-input--edit
      beeper-input--attachment
      (let ((text (beeper-input-text)))
        (not (or (string-empty-p text)
                 (equal text beeper-input--restored-draft))))))

(defun beeper-input--choose-target ()
  "Choose the send target of the current merged chat, unless it is held.
A target that is no longer a member on this device is never held.
With no member here there is no target, and nothing is sent: the
server would route it to a member this device does not have.  When
your own message decided it, a timer chooses again once its hold
lapses; while the target is held, that timer runs on.  The choice is
made again once nothing holds it: the input emptied, the reply, edit
or attachment cancelled, or the message sent.  It is also made again
when the newest messages load, which may be newer than the previews;
until then the draft restored on opening does not hold it."
  (let* ((chat (beeper-input--merged-chat))
         (ids (and chat (beeper-input--member-ids chat))))
    (unless (and chat (member beeper-input--target ids)
                 (beeper-input--target-held-p))
      (when (timerp beeper-input--target-timer)
        (cancel-timer beeper-input--target-timer))
      (setq beeper-input--target-timer nil)
      (if (null chat)
          (setq beeper-input--target nil
                beeper-input--target-picked nil)
        (unless (member beeper-input--target ids)
          (setq beeper-input--target-picked nil))
        (let ((now (float-time)))
          (pcase-let ((`(,target . ,end)
                       (and ids (beeper-input--target-rule
                                 ids (beeper-input--latest-msgs chat)
                                 (beeper-chat-merge-default chat) now))))
            (setq beeper-input--target target)
            (when end
              (setq beeper-input--target-timer
                    (run-at-time (- end now) nil #'beeper-input--target-lapsed
                                 (current-buffer))))))))))

(defun beeper-input--target-lapsed (buffer)
  "Choose the send target of BUFFER again, as a message's hold lapsed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq beeper-input--target-timer nil)
      (beeper-input--follow-target))))

(defun beeper-input--refollow-target (buffer)
  "Choose the send target of chat BUFFER again, if it is still live."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (beeper-input--follow-target))))

(defun beeper-input--on-newest-loaded ()
  "Choose the send target again, as the newest messages loaded.
From now on the restored draft holds it like any other text."
  (beeper-input--follow-target)
  (setq beeper-input--restored-draft nil))

(defun beeper-input--follow-target ()
  "Choose the send target again; redraw the input area if its line changed.
It changes with the target, and with what is known of the members."
  (when beeper-input--start
    (beeper-input--choose-target)
    (let ((line (beeper-input--target-line)))
      (unless (equal beeper-input--target-shown
                     (and line (substring-no-properties line)))
        (beeper-input--redraw)))))

(defun beeper-input--member-name (id chat &optional face)
  "Return the name of member ID of merged CHAT, with FACE.
That is its label, see `beeper-network-member-text'; with FACE nil,
its plain name.  A member not in the store is named by its ID."
  (let* ((members (beeper-store-member-chats chat))
         (member (cl-find id members :key #'beeper-chat-id :test #'equal)))
    (if member
        (beeper-network-member-text member members nil (not face) face)
      id)))

(define-button-type 'beeper-input-target
  'face nil
  'follow-link t
  'action (lambda (_button) (call-interactively #'beeper-input-pick-target))
  'help-echo "RET or mouse-1: send through another member (C-c C-o)")

(defun beeper-input--target-line ()
  "Return the line naming the member to send the next message to, or nil.
Only in a merged chat.  The line is a button picking another member."
  (let ((chat (beeper-input--merged-chat))
        (id (beeper-input--send-chat-id)))
    (when (and chat (not (equal id beeper-chat--id)))
      (make-text-button
       (concat "→ " (beeper-input--member-name id chat 'beeper-input-state))
       nil :type 'beeper-input-target))))

(defun beeper-input--read-member (chat)
  "Read a member of merged CHAT with completion; return its ID.
The current send target is the default."
  (let ((members (beeper-store-member-chats chat))
        (default-id (beeper-chat-merge-default chat)))
    (beeper-chat-id
     (beeper-merge-read-member
      "Send through" members
      (lambda (member) (beeper-input--member-name (beeper-chat-id member) chat))
      (cl-find beeper-input--target members :key #'beeper-chat-id :test #'equal)
      (lambda (member)
        (and (equal (beeper-chat-id member) default-id) "  default"))))))

(defun beeper-input-pick-target (&optional chat-id)
  "Pick the member of this merged chat that messages are sent to.
Interactively, read it with completion; from Lisp, CHAT-ID.  The pick
is kept for as long as the buffer lives.  A reply or an edit always
goes to the member holding its message."
  (interactive nil beeper-chat-mode)
  (let ((chat (beeper-input--merged-chat)))
    (unless chat
      (user-error "Only a merged chat sends through one of its members"))
    (beeper-input--check-writable)
    (when (or beeper-input--reply beeper-input--edit)
      (user-error "A reply or an edit goes to the chat of its message; \
cancel it first (C-c C-k)"))
    (let ((here (length (beeper-input--member-ids chat))))
      (when (and (null chat-id) (< here 2))
        (user-error "%s" (if (zerop here)
                             "No member of this merged chat is on this device"
                           "Only one member of this merged chat is on \
this device"))))
    (let ((id (or chat-id (beeper-input--read-member chat))))
      (unless (member id (beeper-input--member-ids chat))
        (user-error "Not a member of this chat: %s" id))
      (unless (equal id beeper-input--target)
        (beeper-input--stop-typing))
      (when (timerp beeper-input--target-timer)
        (cancel-timer beeper-input--target-timer))
      (setq beeper-input--target id
            beeper-input--target-picked t
            beeper-input--target-timer nil)
      (beeper-input--redraw)
      (beeper-report 'send-through 'done
                     (format "Sending through %s"
                             (beeper-input--member-name id chat))
                     :chat chat :member (beeper-store-chat id)))))

;;;; States

(defun beeper-input--msg-chat (msg)
  "Return the stored chat holding MSG, or the buffer's chat."
  (or (beeper-store-chat (beeper-msg-chat-id msg))
      (beeper-chat-buffer-chat)))

(defun beeper-input--capable-p (key &optional chat)
  "Return non-nil if CHAT's capabilities allow KEY.
CHAT defaults to the chat the next message goes to.  A chat that
reports no capabilities allows everything."
  (let* ((chat (or chat (beeper-input--send-chat)))
         (caps (and chat (beeper-chat-capabilities chat))))
    (or (null caps)
        (let ((value (alist-get key caps)))
          (and (numberp value) (> value 0))))))

(defun beeper-input--flag-p (value)
  "Return non-nil if capability VALUE means supported."
  (or (eq value t) (and (numberp value) (> value 0))))

(defun beeper-input--attachment-kind (mime)
  "Return the capability key under which a file of type MIME is sent."
  (cond ((string-prefix-p "image/" mime) 'm.image)
        ((string-prefix-p "video/" mime) 'm.video)
        ((string-prefix-p "audio/" mime) 'm.audio)
        (t 'm.file)))

(defun beeper-input--accepting (kinds kind mime)
  "Return the entry of KINDS for KIND if it accepts type MIME, or nil."
  (let* ((entry (alist-get kind kinds))
         (types (alist-get 'mimeTypes entry))
         (major (car (split-string mime "/"))))
    (and entry
         (cl-some (lambda (key)
                    (beeper-input--flag-p (alist-get (intern key) types)))
                  (list mime (concat major "/*") "*/*"))
         entry)))

(defun beeper-input--attachment-refusal (chat file)
  "Return why CHAT does not accept FILE as an attachment, or nil.
A chat that reports no capabilities accepts any file."
  (when-let* ((caps (and chat (beeper-chat-capabilities chat))))
    (let ((kinds (alist-get 'attachments caps)))
      (if (null kinds)
          "This chat does not accept attachments"
        (let* ((mime (or (mailcap-file-name-to-mime-type file)
                         "application/octet-stream"))
               (entry (or (beeper-input--accepting
                           kinds (beeper-input--attachment-kind mime) mime)
                          (beeper-input--accepting kinds 'm.file mime)))
               (max (alist-get 'maxSize entry))
               (size (file-attribute-size (file-attributes file))))
          (cond ((null entry)
                 (format "This chat does not accept %s files" mime))
                ((and (numberp max) size (> size max))
                 (format "%s is larger than this chat accepts (%s)"
                         (file-name-nondirectory file)
                         (file-size-human-readable max nil " " "B")))))))))

(defun beeper-input--typing-allowed-p ()
  "Return non-nil if the chat takes typing notifications.
That is the chat the next message goes to.  A chat that reports no
capabilities is assumed to."
  (let* ((chat (beeper-input--send-chat))
         (caps (and chat (beeper-chat-capabilities chat))))
    (or (null caps)
        (beeper-input--flag-p (alist-get 'typingNotifications caps)))))

(defun beeper-input--check-writable ()
  "Signal a user error if the current chat takes no input."
  (unless (beeper-input--area-p)
    (pcase beeper-input--read-only
      ((or 'request 'request-stock)
       (user-error "This is a message request; accept it to reply"))
      ('exited (user-error "You are no longer in this chat"))
      (_ (user-error "This chat is read-only")))))

(defun beeper-input-start-reply (msg)
  "Make the next message a reply to MSG and move point to the input."
  (beeper-input--check-writable)
  (unless (beeper-input--capable-p 'reply (beeper-input--msg-chat msg))
    (user-error "Replies are not supported in this chat"))
  (when beeper-input--edit
    (user-error "Finish or cancel the edit first"))
  (setq beeper-input--reply msg)
  (beeper-input--redraw)
  (beeper-input--goto-input))

(defun beeper-input-start-edit (msg)
  "Edit own message MSG: fill the input with its text."
  (beeper-input--check-writable)
  (unless (beeper-msg-sender-p msg)
    (user-error "You can only edit your own messages"))
  ;; Its local copy has the send's pending ID, which the server never
  ;; serves a message under: an edit of it would fail.
  (when (beeper-msg-outgoing msg)
    (user-error "This message is still being sent"))
  (unless (beeper-input--capable-p 'edit (beeper-input--msg-chat msg))
    (user-error "Editing is not supported in this chat"))
  (when beeper-input--attachment
    (user-error "Remove the attachment first (C-c C-k)"))
  (unless beeper-input--edit
    (setq beeper-input--edit-saved (beeper-input-text)))
  (setq beeper-input--edit msg
        beeper-input--reply nil)
  (beeper-input--set-text (beeper-html-to-markdown (beeper-msg-text msg)))
  (beeper-input--redraw)
  (beeper-input--goto-input))

(defun beeper-input-cancel ()
  "Leave the reply or edit state and drop the attachment."
  (interactive nil beeper-chat-mode)
  (let ((editing beeper-input--edit))
    (beeper-input--drop-attachment)
    ;; A send whose request never started must not block the next one.
    (setq beeper-input--reply nil
          beeper-input--edit nil
          beeper-input--sending nil)
    (when editing
      (beeper-input--set-text (or beeper-input--edit-saved ""))
      (setq beeper-input--edit-saved nil))
    (beeper-input--stop-typing)
    (beeper-input--choose-target)
    (beeper-input--redraw)))

;;;; Attachments

(defun beeper-input--drop-attachment ()
  "Forget the attachment, deleting it if it is a temporary file."
  (when (and beeper-input--attachment beeper-input--attachment-temp)
    (ignore-errors (delete-file beeper-input--attachment)))
  (setq beeper-input--attachment nil
        beeper-input--attachment-temp nil))

(defun beeper-input-attach-file (file &optional temporary)
  "Attach FILE to the next message.
TEMPORARY non-nil means FILE is deleted once sent or dropped."
  (interactive (list (read-file-name "Attach file: " nil nil t))
               beeper-chat-mode)
  (beeper-input--check-writable)
  (unless (file-regular-p file)
    (user-error "Not a file: %s" file))
  (when beeper-input--edit
    (user-error "An edited message cannot gain an attachment"))
  (when-let* ((refusal (beeper-input--attachment-refusal
                        (beeper-input--send-chat) file)))
    (when temporary (ignore-errors (delete-file file)))
    (user-error "%s" refusal))
  (beeper-input--drop-attachment)
  (setq beeper-input--attachment (expand-file-name file)
        beeper-input--attachment-temp temporary)
  (beeper-input--redraw))

(defun beeper-input--clipboard-files ()
  "Return the local files copied to the clipboard, or nil.
They come from its `text/uri-list', read as a drop of one is."
  (when (cl-find 'text/uri-list
                 (ignore-errors (gui-get-selection 'CLIPBOARD 'TARGETS)))
    (require 'dnd)
    (let ((uris (ignore-errors (gui-get-selection 'CLIPBOARD 'text/uri-list))))
      (when (stringp uris)
        (cl-remove-if-not
         #'file-regular-p
         (delq nil (mapcar (lambda (uri) (dnd-get-local-file-name uri t))
                           (split-string uris "[\0\r\n]" t))))))))

(defun beeper-input--clipboard-image ()
  "Return (DATA . EXTENSION) of the image on the clipboard, or nil."
  (cl-loop for (type . extension) in '((image/png . ".png") (image/jpeg . ".jpg"))
           for data = (ignore-errors (gui-get-selection 'CLIPBOARD type))
           when (and (stringp data) (> (length data) 0))
           return (cons data extension)))

(defun beeper-input-attach-clipboard ()
  "Attach the files or the image on the clipboard to the next message.
Copied files come first.  Several are sent each as its own message,
after asking, as `beeper-input-attach-from-dired' sends them."
  (interactive nil beeper-chat-mode)
  (beeper-input--check-writable)
  (let ((files (beeper-input--clipboard-files)))
    (cond ((cdr files)
           (beeper-input-attach-from-dired files (beeper-input--send-chat-id)))
          (files (beeper-input-attach-file (car files)))
          (t (beeper-input--attach-image
              (or (beeper-input--clipboard-image)
                  (user-error "No files or image on the clipboard")))))))

(defun beeper-input--attach-image (image)
  "Attach IMAGE, a (DATA . EXTENSION), as a temporary file."
  (let ((file (make-temp-file "beeper-clipboard-" nil (cdr image))))
    (let ((coding-system-for-write 'binary))
      (with-temp-file file
        (set-buffer-multibyte nil)
        (insert (string-to-unibyte (car image)))))
    (condition-case err
        (beeper-input-attach-file file t)
      (error (ignore-errors (delete-file file))
             (signal (car err) (cdr err))))))

;;;; Sending

(defun beeper-input--account-trouble (chat-id)
  "Return why the account of CHAT-ID cannot send, as \"WhatsApp disconnected\".
Return nil while the account is working, or its state is not known."
  (let* ((chat (beeper-store-chat chat-id))
         (account (and chat (beeper-store-account (beeper-chat-account-id chat))))
         (note (beeper-store-account-note account)))
    (and note
         (concat (or (beeper-account-network account) (beeper-account-id account))
                 " " note))))

(defun beeper-input--failure (chat-id err)
  "Return why a send to CHAT-ID failed with ERR, for the echo area.
The server's own explanation of a refused edit is kept; any other
error comes with the state of the account when that is not working,
which the error alone hides behind a timeout."
  (let ((reason (if (equal (beeper-api-error-code err) "EDIT_NOT_ALLOWED")
                    (beeper-api-error-message err)
                  (beeper-api-error-string err)))
        (trouble (beeper-input--account-trouble chat-id)))
    (if trouble (format "%s (%s)" trouble reason) reason)))

(defun beeper-input--partial-p (err)
  "Return non-nil if ERR is the answer to a send that went out in part.
The server sends text longer than the network takes as several
messages, and answers so when one after the first failed."
  (equal (beeper-api-error-code err) "PARTIAL_SEND"))

(defun beeper-input--report-partial (err msg text props)
  "Report a send that went out only in part, with ERR the answer.
MSG, the local copy of the send if any, goes: what was sent shows as
the server's own messages.  TEXT, the whole text, is put in the kill
ring when non-nil, to send the rest from.  PROPS are as for
`beeper-report'."
  (when msg
    (beeper-store-drop-outgoing msg))
  (when text
    (kill-new text))
  (apply #'beeper-report 'send 'failed
         (concat "Beeper: " (beeper-api-error-message err)
                 (if text "  The whole text is in the kill ring."
                   "  The input still holds the whole text."))
         props))

(defun beeper-input--split-note (chat-id text)
  "Return a note that TEXT went to CHAT-ID as several messages, or nil.
The server splits text longer than the chat's `maxTextLength', which
it counts in UTF-16 code units."
  (let* ((chat (beeper-store-chat chat-id))
         (limit (alist-get 'maxTextLength
                           (and chat (beeper-chat-capabilities chat)))))
    (when (and (natnump limit) (> limit 0) text
               (> (/ (length (encode-coding-string text 'utf-16le)) 2) limit))
      (format "Beeper: sent as several messages; %s takes at most %d \
characters in one"
              (or (beeper-chat-network chat) "this network") limit))))

(defun beeper-input--self (chat)
  "Return (ID . NAME) of the user in CHAT, from its participants or account."
  (let ((user (or (and chat (cl-find-if #'beeper-user-self-p
                                        (beeper-chat-participants chat)))
                  (let ((account (and chat (beeper-store-account
                                            (beeper-chat-account-id chat)))))
                    (and account (beeper-account-user account))))))
    (cons (and user (beeper-user-id user))
          (or (and user (beeper-user-name user)) "You"))))

(defun beeper-input--html (text)
  "Return plain TEXT as HTML showing it as typed."
  (string-replace
   "\n" "<br>"
   (replace-regexp-in-string
    "[&<>]" (lambda (c) (pcase c ("&" "&amp;") ("<" "&lt;") (_ "&gt;")))
    text t t)))

(defun beeper-input--outgoing (chat-id pending-id text file reply-to
                                       &optional unsent temp)
  "Return the message standing for one the server took to send to CHAT-ID.
PENDING-ID is the send's pendingMessageID.  TEXT, Markdown, FILE and
REPLY-TO, a message ID, are what was sent.  The text is shown as
typed, without its Markdown formatting.  UNSENT non-nil means FILE
is still on its way to the server, which has not taken the send yet;
see `beeper-store-outgoing-unsent-p'.  TEMP non-nil means FILE is a
temporary file, deleted with the message; see
`beeper-store-drop-outgoing'."
  (let* ((chat (beeper-store-chat chat-id))
         (self (beeper-input--self chat))
         (status '((status . "PENDING")))
         (mime (and file (mailcap-file-name-to-mime-type file)))
         (kind (cond ((null mime) nil)
                     ((string-prefix-p "image/" mime) '("img" . "IMAGE"))
                     ((string-prefix-p "video/" mime) '("video" . "VIDEO"))
                     ((string-prefix-p "audio/" mime) '("audio" . "AUDIO"))
                     (t '("file" . "FILE")))))
    (beeper-msg--make
     :id pending-id :chat-id chat-id
     :account-id (and chat (beeper-chat-account-id chat))
     :sender-id (car self) :sender-name (cdr self)
     :time (float-time) :sort-num 1.0e+INF
     :type (if file (or (cdr kind) "FILE") "TEXT")
     :text (and text (beeper-input--html text))
     :sender-p t :send-status status
     :attachments (and file
                       (list (beeper-attachment--make
                              :type (or (car kind) "file") :mime-type mime
                              :file-name (file-name-nondirectory file)
                              :file-size (file-attribute-size
                                          (file-attributes file)))))
     :reply-to-id reply-to
     :raw `((id . ,pending-id) (sendStatus . ,status))
     :outgoing (list :text text :file file :reply-to reply-to
                     :unsent unsent :temp temp))))

(defvar beeper-input--upload-count 0
  "Number of uploads started, for the local IDs of their messages.")

(defun beeper-input--show-uploading (chat-id text file reply-to temp)
  "Show the message to CHAT-ID whose FILE is being uploaded, and return it.
TEXT, REPLY-TO and TEMP are as for `beeper-input--outgoing'.  An upload can
take a while, and the server knows nothing of the message until it is
done; this stands for the message until then, and holds it if the
upload fails."
  (let ((msg (beeper-input--outgoing
              chat-id (format "beeper-el-upload-%d"
                              (cl-incf beeper-input--upload-count))
              text file reply-to t temp)))
    (beeper-store-add-outgoing msg)
    msg))

(defun beeper-input--fail-upload (msg reason props)
  "Show MSG, whose upload or send failed for REASON, as failed.
It holds what was sent: the input let go of it when the upload began.
PROPS are those of the `send' report; see `beeper-report'.  Nothing
is done when its `:error' is that the connection closed first: the
store that held MSG is gone, and whether it was sent is not known."
  (unless (beeper-api-error-closed-p (plist-get props :error))
    (beeper-store-fail-outgoing msg (concat "not sent: " reason))
    (apply #'beeper-report 'send 'failed
           (format "Beeper: not sent: %s.  RET on its %s sends it again" reason
                   (alist-get 'failed beeper-msg-status-symbols))
           props)))

(defun beeper-input--show-sent (chat-id answer text file reply-to)
  "Show the message the server took to send to CHAT-ID, until it has it.
ANSWER is the send's answer.  TEXT, FILE and REPLY-TO are what was
sent; see `beeper-input--outgoing'."
  (when-let* ((pending (alist-get 'pendingMessageID answer)))
    (beeper-store-add-outgoing
     (beeper-input--outgoing chat-id pending text file reply-to))))

(cl-defun beeper-input--send-message (chat-id text &key reply-to file then else)
  "Send TEXT to CHAT-ID, replying to REPLY-TO, with FILE attached.
FILE is uploaded first.  THEN is called with the send's answer, which
holds its pendingMessageID, ELSE with a `beeper-api-error'."
  (if (null file)
      (beeper-api-send chat-id text :reply-to reply-to :then then :else else)
    (beeper-api-upload
     file
     :then (lambda (json)
             (if-let* ((id (alist-get 'uploadID json)))
                 (beeper-api-send chat-id text :reply-to reply-to
                                  :upload-id id :then then :else else)
               (funcall else (beeper-api-error--make
                              :kind 'http
                              :message (or (alist-get 'error json)
                                           "Upload failed")))))
     :else else)))

(defun beeper-input--run-before-send (text)
  "Return TEXT as changed by `beeper-input-before-send-functions', or nil."
  (run-hook-wrapped 'beeper-input-before-send-functions
                    (lambda (fn)
                      (setq text (funcall fn text))
                      (null text)))
  text)

(defun beeper-input--sent (input text reply edit attachment)
  "Clear what was sent once the server accepted it.
INPUT is the input as it was when sent and TEXT what was sent; REPLY,
EDIT and ATTACHMENT the states then.  Text and states changed while
the request was on its way are kept.  A saved edit gives back the
input from before the edit began."
  (let ((unchanged (equal (string-trim-right (beeper-input-text)) input)))
    (if edit
        (when (eq beeper-input--edit edit)
          (setq beeper-input--edit nil)
          (when unchanged
            (beeper-input--set-text (or beeper-input--edit-saved "")))
          (setq beeper-input--edit-saved nil))
      (when (and text (not (string-empty-p text)))
        (push text beeper-input--history))
      (setq beeper-input--history-index nil
            beeper-input--history-saved nil)
      (when (and reply (eq beeper-input--reply reply))
        (setq beeper-input--reply nil))
      (when (and attachment (eq beeper-input--attachment attachment))
        (beeper-input--drop-attachment))
      (when unchanged
        (beeper-input--set-text ""))
      (let ((chat (beeper-chat-buffer-chat)))
        (when (or (not (string-empty-p beeper-input--draft))
                  (and chat (beeper-chat-draft chat)))
          (setq beeper-input--draft "")
          (beeper-api-set-draft beeper-chat--id nil
                                :then (beeper-input--draft-written
                                       (current-buffer))
                                :else #'ignore)))))
  (beeper-input--choose-target)
  (beeper-input--redraw))

(defun beeper-input-send ()
  "Send the input, or save the edit of a message.
Once the server takes it, the message shows as sending until the
server's own record of it replaces it; see `beeper-store-add-outgoing'.
A message with an attachment shows as uploading from the start, and
leaves the input at once: if it fails, it stays in the history as
failed, and RET on its status sends it again.
Text longer than the chat takes goes as several messages.
Nothing is sent while the connection or the chat's account is down.
In a merged chat, the message goes to the member named above the
prompt; see `beeper-input-pick-target'."
  (interactive nil beeper-chat-mode)
  (beeper-input--check-writable)
  (when (< (point) beeper-input--start)
    (user-error "Not in the input area"))
  (when (and (beeper-input--merged-chat) (null beeper-input--target)
             (not (or beeper-input--reply beeper-input--edit)))
    (user-error "No member of this merged chat is on this device; not sent"))
  (let ((action (if beeper-input--edit 'edit 'send))
        (chat (beeper-chat-buffer-chat))
        (trouble (beeper-input--account-trouble (beeper-input--send-chat-id))))
    (cond
     ((not (beeper-store-ready-p))
      (beeper-report action 'refused "Not connected; not sent" :chat chat))
     (beeper-input--sending
      (beeper-report action 'refused "Still sending the previous message"
                     :chat chat))
     (trouble
      (beeper-report action 'refused (format "Not sent: %s" trouble)
                     :chat chat))
     (t
      (let* ((input (string-trim-right (beeper-input-text)))
             (text input)
             (chat-id (beeper-input--send-chat-id))
             (buffer (current-buffer))
             (reply beeper-input--reply)
             (edit beeper-input--edit)
             (attachment beeper-input--attachment))
        (when (and (string-empty-p text) (not attachment))
          (user-error "Nothing to send"))
        (when (and attachment (not (file-readable-p attachment)))
          (user-error "Cannot read the attachment %s" attachment))
        (setq text (beeper-input--run-before-send text))
        (when (and edit text (string-empty-p text))
          (user-error "An edit cannot be empty"))
        (if (null text)
            (beeper-report action 'cancelled "Not sent" :chat chat)
          (let* ((uploading nil)
                 (props (list :chat chat :message edit :reply-to reply
                              :file attachment))
                 (done (lambda (&optional answer)
                         (unless edit
                           (beeper-input--show-sent
                            chat-id answer (and (not (string-empty-p text)) text)
                            attachment (and reply (beeper-msg-id reply))))
                         ;; After the message that replaces it is shown.
                         (when uploading
                           (beeper-store-drop-outgoing uploading))
                         (when (buffer-live-p buffer)
                           (with-current-buffer buffer
                             (setq beeper-input--sending nil)
                             ;; An upload left the input when it began.
                             (unless uploading
                               (beeper-input--sent input text reply edit
                                                   attachment))))
                         (apply #'beeper-report action 'done
                                (and (not edit)
                                     (beeper-input--split-note chat-id text))
                                props)))
                 (failed (lambda (err)
                           (let ((reason (beeper-input--failure chat-id err))
                                 (props (append (list :error err) props)))
                             (when (buffer-live-p buffer)
                               (with-current-buffer buffer
                                 (setq beeper-input--sending nil)))
                             (cond ((beeper-input--partial-p err)
                                    ;; An upload's text has left the input.
                                    (beeper-input--report-partial
                                     err uploading
                                     (and uploading (not (string-empty-p text))
                                          text)
                                     props))
                                   ((not uploading)
                                    ;; The input still holds the text.
                                    (apply #'beeper-report action 'failed
                                           (format "Beeper: not sent: %s"
                                                   reason)
                                           props))
                                   (t (beeper-input--fail-upload
                                       uploading reason props)))))))
            (beeper-input--stop-typing)
            (setq beeper-input--sending t)
            (when (and attachment (not edit))
              (setq uploading (beeper-input--show-uploading
                               chat-id (and (not (string-empty-p text)) text)
                               attachment (and reply (beeper-msg-id reply))
                               beeper-input--attachment-temp))
              ;; The message holds the file now, a temporary one too.
              (setq beeper-input--attachment-temp nil)
              (beeper-input--sent input text reply nil attachment))
            (condition-case err
                (if edit
                    (beeper-api-edit chat-id (beeper-msg-id edit) text
                                     :then (lambda (_) (funcall done))
                                     :else failed)
                  (beeper-input--send-message
                   chat-id (and (not (string-empty-p text)) text)
                   :reply-to (and reply (beeper-msg-id reply))
                   :file attachment
                   :then done :else failed))
              (error
               (setq beeper-input--sending nil)
               (if uploading
                   (beeper-input--fail-upload uploading
                                              (error-message-string err) props)
                 (apply #'beeper-report action 'failed
                        (format "Beeper: not sent: %s" (error-message-string err))
                        props)))))))))))

(defun beeper-input-newline ()
  "Insert a newline in the input."
  (interactive nil beeper-chat-mode)
  (beeper-input--check-writable)
  (when (< (point) beeper-input--start)
    (beeper-input--goto-input))
  (newline))

(defun beeper-input-retry (msg)
  "Send failed message MSG again, after confirmation.
Only the text of a message the server has is sent.  One the server
never had is sent as it was, attachment and reply included, and the
new send takes its place."
  (let* ((outgoing (beeper-msg-outgoing msg))
         (text (or (if outgoing
                       (plist-get outgoing :text)
                     (beeper-html-to-markdown (beeper-msg-text msg)))
                   ""))
         (file (plist-get outgoing :file))
         (reply-to (if outgoing
                       (plist-get outgoing :reply-to)
                     (beeper-msg-reply-to-id msg)))
         (chat-id (beeper-msg-chat-id msg))
         (chat (beeper-store-chat chat-id))
         (trouble (beeper-input--account-trouble chat-id)))
    (cond ((and (string-empty-p text) (not file))
           (user-error "Only the text of a message can be sent again"))
          ((and file (not (file-readable-p file)))
           (user-error "Cannot read the attachment %s" file))
          ((not (beeper-store-ready-p))
           (beeper-report 'send 'refused "Not connected; not sent"
                          :chat chat :message msg))
          (trouble
           (beeper-report 'send 'refused (format "Not sent: %s" trouble)
                          :chat chat :message msg))
          ((y-or-n-p (format "Send \"%s\" again? "
                             (truncate-string-to-width
                              (string-replace "\n" " "
                                              (if (string-empty-p text)
                                                  (file-name-nondirectory file)
                                                text))
                              40 nil nil "…")))
           (let* ((text (and (not (string-empty-p text)) text))
                  ;; Shown as uploading in its place, under its ID.
                  (uploading (and file
                                  (beeper-input--outgoing
                                   chat-id (beeper-msg-id msg) text file
                                   reply-to t (plist-get outgoing :temp))))
                  (failed (lambda (reason &optional err)
                            (let ((props (list :chat chat :message msg
                                               :error err)))
                              (if uploading
                                  (beeper-input--fail-upload uploading reason
                                                             props)
                                (apply #'beeper-report 'send 'failed
                                       (format "Beeper: not sent: %s" reason)
                                       props))))))
             (when uploading
               (beeper-store-add-outgoing uploading))
             (condition-case err
                 (beeper-input--send-message
                  chat-id text :reply-to reply-to :file file
                  :then (lambda (answer)
                          (beeper-input--show-sent chat-id answer text file
                                                   reply-to)
                          ;; After the message that replaces it is shown.
                          (when outgoing
                            (beeper-store-drop-outgoing (or uploading msg)))
                          (beeper-report 'send 'done
                                         (beeper-input--split-note chat-id text)
                                         :chat chat :message msg))
                  :else (lambda (err)
                          (if (beeper-input--partial-p err)
                              (beeper-input--report-partial
                               err (and outgoing (or uploading msg)) text
                               (list :chat chat :message msg :error err))
                            (funcall failed (beeper-input--failure chat-id err)
                                     err))))
               (error (funcall failed (error-message-string err))))))
          (t (beeper-report 'send 'cancelled nil :chat chat :message msg)))))

;;;; History

(defun beeper-input-history-previous (&optional n)
  "Replace the input with the Nth previous text sent from this buffer."
  (interactive "p" beeper-chat-mode)
  (beeper-input--check-writable)
  (let* ((n (or n 1))
         (index (+ (or beeper-input--history-index -1) n)))
    (cond
     ((null beeper-input--history) (user-error "No history"))
     ((>= index (length beeper-input--history))
      (user-error "Beginning of history"))
     ((and (< index 0) (null beeper-input--history-index))
      (user-error "End of history"))
     ((< index 0)
      (setq beeper-input--history-index nil)
      (beeper-input--set-text (or beeper-input--history-saved ""))
      (setq beeper-input--history-saved nil))
     (t
      (unless beeper-input--history-index
        (setq beeper-input--history-saved (beeper-input-text)))
      (setq beeper-input--history-index index)
      (beeper-input--set-text (nth index beeper-input--history))))
    (beeper-input--goto-input)))

(defun beeper-input-history-next (&optional n)
  "Replace the input with the Nth next text sent, or the unsent one."
  (interactive "p" beeper-chat-mode)
  (if (null beeper-input--history-index)
      (user-error "End of history")
    (beeper-input-history-previous (- (or n 1)))))

;;;; Mentions

(add-to-list 'completion-category-defaults
             '(beeper-mention (styles basic substring)))

(defun beeper-input--mention-start (names)
  "Return the start of the name being typed after @ before point, or nil.
That is just after the nearest @ on the line, as long as the text from
there has no more spaces than one of NAMES, so that a name with spaces
completes to its end."
  (let ((end (point))
        (spaces (apply #'max 0 (mapcar (lambda (name) (cl-count ?\s name))
                                       names))))
    (save-excursion
      (when (search-backward "@" (max beeper-input--start (pos-bol)) t)
        (let ((beg (1+ (point))))
          (and (<= (cl-count ?\s (buffer-substring beg end)) spaces)
               beg))))))

(defun beeper-input--complete-mention ()
  "Complete a participant's name after @ in the input.
The name may have spaces, and matches in its middle too, as the
`beeper-mention' completion category's styles allow.  Text after @
that matches no name is left to the other completion functions.  The
completed name becomes a Markdown link to the participant."
  (when (and (beeper-input--area-p) (>= (point) beeper-input--start))
    (let* ((chat (beeper-chat-buffer-chat))
           (people (and chat
                        (cl-remove-if #'beeper-user-self-p
                                      (beeper-chat-participants chat))))
           (names (mapcar (lambda (u) (cons (beeper-user-name u)
                                            (beeper-user-id u)))
                          people))
           (beg (beeper-input--mention-start (mapcar #'car names)))
           (cases (completion-table-case-fold (mapcar #'car names)))
           (table (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (category . beeper-mention))
                      (complete-with-action action cases string pred)))))
      ;; Claimed only when a name matches by the completion styles.
      ;; With :exclusive no instead, `completion-at-point' would pass
      ;; over a match that is not a prefix, such as one in mid-name.
      (when (and beg
                 (let ((text (buffer-substring-no-properties beg (point))))
                   (completion-all-completions
                    text table nil (length text)
                    (completion-metadata text table nil))))
        (let ((at (copy-marker (1- beg))))
          (list beg (point) table
                :exit-function
                (lambda (name status)
                  (when (eq status 'finished)
                    (when-let* ((id (cdr (assoc name names))))
                      (delete-region at (point))
                      (insert (format "[%s](https://matrix.to/#/%s)"
                                      name id)))))))))))

(defun beeper-input-complete ()
  "Complete a mention in the input; elsewhere move to the next button."
  (interactive nil beeper-chat-mode)
  (if (and (beeper-input--area-p) (>= (point) beeper-input--start))
      (completion-at-point)
    (forward-button 1 t)))

;;;; Sending files from Dired

(defun beeper-input--read-chat ()
  "Read a chat with completion, unread chats first; return its ID.
Message requests, which sending to would accept, chats the user is no
longer in, and members of merged chats, which their merged chat stands
for, are left out."
  (let* ((chats (sort (cl-remove-if (lambda (chat)
                                      (or (beeper-chat-request-p chat)
                                          (beeper-chat-exited-p chat)))
                                    (beeper-store-listed-chats))
                      (lambda (a b)
                        (let ((ua (> (beeper-chat-unread-count a) 0))
                              (ub (> (beeper-chat-unread-count b) 0)))
                          (if (eq ua ub) (beeper-chat-order< a b) ua)))))
         (choices nil))
    (dolist (chat chats)
      (let ((name (format "%s (%s)" (beeper-chat-title chat)
                          (or (beeper-network-chat-name chat) ""))))
        (when (assoc name choices)
          (setq name (format "%s %s" name (beeper-chat-id chat))))
        (push (cons name (beeper-chat-id chat)) choices)))
    (setq choices (nreverse choices))
    (cdr (assoc (completing-read
                 "Send to chat: "
                 (lambda (string pred action)
                   (if (eq action 'metadata)
                       `(metadata
                         (display-sort-function . identity)
                         (annotation-function
                          . ,(lambda (name)
                               (let ((chat (beeper-store-chat
                                            (cdr (assoc name choices)))))
                                 (and chat (beeper-info--date-annotation chat))))))
                     (complete-with-action action choices string pred)))
                 nil t)
                choices))))

(defun beeper-input-attach-from-dired (files chat-id)
  "Send each of FILES as its own message to CHAT-ID.
Interactively, the marked files of the Dired buffer, and a chat read
with completion."
  (interactive (list (cl-remove-if-not #'file-regular-p
                                       (dired-get-marked-files))
                     (beeper-input--read-chat))
               dired-mode)
  (let* ((chat (beeper-store-chat chat-id))
         (refusals (delq nil (mapcar (lambda (file)
                                       (beeper-input--attachment-refusal
                                        chat file))
                                     files))))
    (cond
     ((null files) (user-error "No files to send"))
     (refusals (user-error "%s" (string-join (delete-dups refusals) "; ")))
     ((not (beeper-store-ready-p))
      (beeper-report 'send 'refused "Not connected; not sent"
                     :chat chat :files files))
     ((beeper-input--account-trouble chat-id)
      (beeper-report 'send 'refused
                     (format "Not sent: %s"
                             (beeper-input--account-trouble chat-id))
                     :chat chat :files files))
     ((y-or-n-p (format "Send %d file%s to %s: %s? "
                        (length files) (if (cdr files) "s" "")
                        (if chat (beeper-chat-title chat) chat-id)
                        (mapconcat #'file-name-nondirectory files ", ")))
      (let ((count 0)
            (total (length files)))
        (cl-labels ((next (rest)
                      (cond
                       ((null rest)
                        (beeper-report 'send 'done
                                       (format "Sent %d file%s" count
                                               (if (= count 1) "" "s"))
                                       :chat chat :files files))
                       ((not (beeper-store-ready-p))
                        (beeper-report 'send 'failed
                                       (format "Not connected; sent %d of %d"
                                               count total)
                                       :chat chat :files files))
                       ((beeper-input--account-trouble chat-id)
                        (beeper-report 'send 'failed
                                       (format "%s; sent %d of %d"
                                               (beeper-input--account-trouble
                                                chat-id)
                                               count total)
                                       :chat chat :files files))
                       (t
                        (beeper-input--send-message
                         chat-id nil :file (car rest)
                         :then (lambda (answer)
                                 (cl-incf count)
                                 (beeper-input--show-sent chat-id answer nil
                                                          (car rest) nil)
                                 (next (cdr rest)))
                         :else (lambda (err)
                                 (beeper-report
                                  'send 'failed
                                  (format "Beeper: sent %d of %d; %s failed: %s"
                                          count total
                                          (file-name-nondirectory (car rest))
                                          (beeper-input--failure chat-id err))
                                  :chat chat :files files :error err)))))))
          (next files)))))))

(provide 'beeper-input)

;;; beeper-input.el ends here
