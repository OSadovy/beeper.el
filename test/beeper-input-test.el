;;; beeper-input-test.el --- The input area against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Sends, edits, drafts and typing notifications from a chat buffer's
;; input area, against test/beeper-fake.el.

;;; Code:

(require 'ert)
(require 'beeper-input)
(require 'url-util)
(require 'beeper-chat-test)

(defun beeper-input-test--chat ()
  "Return the ID of the chat with the long history."
  (beeper-chat-test--big-chat))

(defun beeper-input-test--type (text)
  "Insert TEXT at the end of the input as the user would."
  (goto-char (point-max))
  (insert text))

(defun beeper-input-test--requests (method regexp)
  "Return the fake's requests with METHOD whose path matches REGEXP."
  (seq-filter (lambda (r) (and (equal (plist-get r :method) method)
                               (string-match-p regexp (plist-get r :path))))
              (beeper-fake-requests)))

(defun beeper-input-test--sends ()
  "Return the send requests the fake received."
  (beeper-input-test--requests "POST" "/messages\\'"))

(defun beeper-input-test--find-node (pred)
  "Return the first node whose message satisfies PRED, or nil."
  (let ((node (ewoc-nth beeper-chat--ewoc 0)))
    (while (and node (not (funcall pred (ewoc-data node))))
      (setq node (ewoc-next beeper-chat--ewoc node)))
    node))

(defun beeper-input-test--own-text (text)
  "Return the printed text of the own message whose text contains TEXT."
  (when-let* ((node (beeper-input-test--find-node
                     (lambda (m) (and (beeper-msg-sender-p m) (beeper-msg-text m)
                                      (string-search text (beeper-msg-text m)))))))
    (beeper-chat-test--node-text node)))

(defun beeper-input-test--wait-mark (text mark &optional settled)
  "Wait until the own message with TEXT shows MARK.
With SETTLED, also until no local copy of a send is left."
  (beeper-test-wait
   (lambda () (let ((shown (beeper-input-test--own-text text)))
                (and shown (string-search mark shown)
                     (or (not settled)
                         (null (beeper-store-outgoing beeper-chat--id))))))))

(defun beeper-input-test--arrive (text &optional chat-id)
  "Receive TEXT in CHAT-ID, or the current chat, and wait until it shows."
  (let ((id (alist-get 'id (beeper-fake-receive (or chat-id beeper-chat--id)
                                                text))))
    (beeper-test-wait (lambda () (gethash id beeper-chat--nodes)))))

(defmacro beeper-input-test--with-chat (patched &rest body)
  "Run BODY in the open long chat of a fake server, PATCHED or not."
  (declare (indent 1) (debug t))
  (let ((id (make-symbol "id")))
    `(let ((beeper-input-save-draft nil))
       (beeper-chat-test--in-big-chat (,id :patched ,patched)
         (beeper-fake-clear-requests)
         ,@body))))

(cl-defmacro beeper-input-test--with-file ((var suffix &optional (text "attached\n"))
                                           &rest body)
  "Run BODY with VAR bound to a new file named with SUFFIX, holding TEXT."
  (declare (indent 1) (debug ((symbolp form &optional form) body)))
  `(let ((,var (make-temp-file "beeper-input-test-" nil ,suffix ,text)))
     (unwind-protect (progn ,@body)
       (ignore-errors (delete-file ,var)))))

(defun beeper-input-test--saved-draft (id html)
  "Give chat ID the draft HTML on the fake, and wait until the store has it."
  (beeper-fake--set (gethash id beeper-fake--chats) 'draft `((text . ,html)))
  (beeper-store-refresh-chat id)
  (beeper-test-wait (lambda () (beeper-chat-draft (beeper-store-chat id)))))

(defun beeper-input-test--make-read-only ()
  "Make the current buffer's chat read-only in the store."
  (let ((chat (copy-sequence (beeper-chat-buffer-chat))))
    (setf (beeper-chat-read-only-p chat) t
          (beeper-chat-raw chat) (cons '(isReadOnly . t) (beeper-chat-raw chat)))
    (beeper-store-put-chat chat)))

;;;; Layout and keys

(ert-deftest beeper-input-test-layout-and-keys ()
  (beeper-input-test--with-chat nil
    (should (string-suffix-p beeper-input-prompt (buffer-string)))
    (should (equal (beeper-input-text) ""))
    ;; Letters type in the input...
    (goto-char (point-max))
    (execute-kbd-macro "hi n?")
    (should (equal (beeper-input-text) "hi n?"))
    (should (eq (key-binding "n") #'self-insert-command))
    ;; ...and run commands on the history.
    (beeper-chat--goto-node (ewoc-nth beeper-chat--ewoc 3))
    (should (eq (key-binding "n") #'beeper-chat-next-message))
    ;; Nothing can be typed into the prompt or the history.
    (should-error (progn (goto-char beeper-chat--input-start) (insert "x"))
                  :type 'text-read-only)
    (should-error (progn (goto-char (1- beeper-input--start)) (insert "x"))
                  :type 'text-read-only)))

(ert-deftest beeper-input-test-modified-only-by-typing ()
  "The buffer is modified by what the user types, not by what comes in."
  (beeper-input-test--with-chat nil
    (should-not (buffer-modified-p))
    (beeper-input-test--arrive "Comes in")
    (should-not (buffer-modified-p))
    (beeper-input-test--type "typed")
    (should (buffer-modified-p))
    ;; It stays so while messages come in, and ends with the send.
    (beeper-input-test--arrive "Comes in too")
    (should (buffer-modified-p))
    (beeper-input-send)
    (beeper-test-wait (lambda () (equal (beeper-input-text) "")))
    (should-not (buffer-modified-p)))
  ;; A draft restored on opening is not the user's typing.
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-input-test--chat))
          (beeper-input-save-draft nil))
      (beeper-input-test--saved-draft id "<p>Saved draft</p>")
      (with-current-buffer (beeper-chat-test--open id)
        (should (equal (beeper-input-text) "Saved draft"))
        (should-not (buffer-modified-p))))))

(ert-deftest beeper-input-test-read-only-chat ()
  (beeper-input-test--with-chat nil
    ;; The input area follows the chat record.
    (beeper-input-test--make-read-only)
    (should (string-suffix-p "This chat is read-only.\n" (buffer-string)))
    (should-not (string-search beeper-input-prompt
                               (buffer-substring beeper-chat--input-start
                                                 (point-max))))
    (goto-char (point-max))
    (should-error (insert "x") :type 'text-read-only)
    (should-error (beeper-input-send) :type 'user-error)))

;; The commands refuse replying and editing for want of an input area,
;; so the menu must not offer them; reacting, deleting and voting are
;; sent and left to the server.
(ert-deftest beeper-input-test-read-only-menu ()
  "The message menu offers no reply or edit in a read-only chat."
  (beeper-input-test--with-chat nil
    (beeper-input-test--arrive "mine")
    ;; A message of the user's own, just sent, so that every write
    ;; is offered before.
    (let ((mine (copy-sequence
                 (seq-find (lambda (m) (equal (beeper-msg-text m) "mine"))
                           (beeper-chat-test--msgs))))
          (kept '(react delete forward copy-text details)))
      (setf (beeper-msg-sender-p mine) t)
      (should (seq-every-p (lambda (a) (beeper-msg-can-p a mine))
                           (append '(reply edit) kept)))
      (beeper-input-test--make-read-only)
      (should-not (beeper-msg-can-p 'reply mine))
      (should-not (beeper-msg-can-p 'edit mine))
      ;; As the commands themselves say.
      (dolist (command '(beeper-msg-reply beeper-msg-edit))
        (should (equal (cadr (should-error (funcall command (list mine))
                                           :type 'user-error))
                       "This chat is read-only")))
      (should (seq-every-p (lambda (a) (beeper-msg-can-p a mine)) kept)))))

(defun beeper-input-test--type-steps (&rest texts)
  "Type TEXTS at the end of the input, each an undo step of its own."
  (goto-char (point-max))
  (undo-boundary)
  (dolist (text texts)
    (insert text)
    (undo-boundary)))

(ert-deftest beeper-input-test-undo-across-changes-above ()
  "Undo in the input passes over a message coming in, a prompt redraw, a reset.
What changed above the input stays."
  (pcase-dolist
      (`(,change . ,kept)
       `((,(lambda () (beeper-input-test--arrive "Arrives meanwhile"))
          . "Arrives meanwhile")
         (,(lambda ()
             (goto-char (1- (point-max)))
             (let ((size (buffer-size)))
               ;; A state line more above the prompt.
               (setq beeper-input--edit (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
               (beeper-input--redraw)
               (should (> (buffer-size) size)))
             (should (equal (buffer-substring-no-properties beeper-input--start
                                                            (point))
                            "ab")))
          . "Editing your message")
         (,(lambda ()
             (beeper-chat--reset)
             (should (= (point) (point-max)))))))
    (beeper-input-test--with-chat nil
      (beeper-input-test--type-steps "abc")
      (funcall change)
      (should (equal (beeper-input-text) "abc"))
      (goto-char (point-max))
      (let ((last-command nil)) (undo))
      (should (equal (beeper-input-text) ""))
      (when kept
        (should (string-search kept (buffer-string)))))))

(ert-deftest beeper-input-test-undo-twice-across-nested-edit ()
  (beeper-input-test--with-chat nil
    (should (eq (window-buffer) (current-buffer)))
    (beeper-input-test--type-steps "abc" "def")
    (let ((last-command nil)) (undo))
    (should (equal (beeper-input-text) "abc"))
    ;; The undo under way moves with the edit, and only once.
    (let ((last-command 'undo))
      (beeper-chat--edit-above-input
        (goto-char beeper-chat--input-start)
        (insert "outer\n")
        (beeper-chat--edit-above-input
          (goto-char beeper-chat--input-start)
          (insert "inner\n"))))
    (goto-char (point-max))
    (let ((last-command 'undo)) (undo))
    (should (equal (beeper-input-text) ""))))

;;;; Sending

(ert-deftest beeper-input-test-send-plain ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--type "Hello from the input")
    (beeper-input-send)
    (beeper-test-wait (lambda () (equal (beeper-input-text) "")))
    (let ((sends (beeper-input-test--sends)))
      (should (= (length sends) 1))
      (should (equal (alist-get 'text (plist-get (car sends) :body))
                     "Hello from the input")))
    ;; The server's echo appears, then its confirmation; its copy
    ;; replaces the local one.
    (beeper-input-test--wait-mark "Hello from the input" " ✓" t)
    (beeper-test-wait-idle)
    (beeper-chat--flush)
    (should (= (beeper-input-test--own-count "Hello from the input") 1))
    (should-not (beeper-input-test--outgoing-node "Hello from the input"))
    (should (equal beeper-input--history '("Hello from the input")))))

(ert-deftest beeper-input-test-sending-status ()
  (beeper-input-test--with-chat nil
    (beeper-fake-send-outcome 'pending)
    (beeper-input-test--type "Pending one")
    (beeper-input-send)
    (beeper-input-test--wait-mark "Pending one" " ⌛")))

(ert-deftest beeper-input-test-failed-and-retry ()
  (beeper-input-test--with-chat nil
    (beeper-fake-send-outcome 'failed)
    (beeper-input-test--type "Doomed")
    (beeper-input-send)
    (beeper-input-test--wait-mark "Doomed" "⛔")
    (let ((msg (seq-find (lambda (m) (and (beeper-msg-sender-p m)
                                          (string-search "Doomed" (or (beeper-msg-text m) ""))))
                         (beeper-chat-test--msgs))))
      (beeper-fake-clear-requests)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (funcall beeper-msg-retry-function msg))
      (beeper-test-wait (lambda () (beeper-input-test--sends)))
      (should (equal (alist-get 'text (plist-get (car (beeper-input-test--sends)) :body))
                     "Doomed")))))

(ert-deftest beeper-input-test-reply ()
  (beeper-input-test--with-chat nil
    (let ((target (ewoc-data (ewoc-nth beeper-chat--ewoc -1))))
      (beeper-input-start-reply target)
      (should (= (point) (point-max)))
      (should (string-search "Replying to " (buffer-substring beeper-chat--input-start
                                                              (point-max))))
      (beeper-input-test--type "Answer")
      (beeper-input-send)
      (beeper-test-wait (lambda () (beeper-input-test--sends)))
      (should (equal (alist-get 'replyToMessageID
                                (plist-get (car (beeper-input-test--sends)) :body))
                     (beeper-msg-id target)))
      (beeper-test-wait (lambda () (null beeper-input--reply)))
      (should-not (string-search "Replying to" (buffer-string))))))

(ert-deftest beeper-input-test-reply-cut-to-last-window ()
  "A reply line is cut to the window that last showed the chat.
Hidden, the chat keeps that width."
  (beeper-input-test--with-chat nil
    (save-window-excursion
      (delete-other-windows)
      (let* ((chat (current-buffer))
             (narrow (progn (set-window-buffer (selected-window)
                                               (other-buffer chat))
                            (split-window-right -30))))
        (set-window-buffer narrow chat)
        (beeper-chat--on-window-buffer narrow)
        (should (= beeper-view-width (window-max-chars-per-line narrow)))
        (dolist (window (get-buffer-window-list chat nil t))
          (set-window-buffer window (other-buffer chat)))
        (should-not (get-buffer-window chat t))
        (beeper-input-start-reply (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
        (save-excursion
          (goto-char beeper-chat--input-start)
          (search-forward "Replying to ")
          (let ((line (buffer-substring (line-beginning-position)
                                        (line-end-position))))
            (should (string-suffix-p "…" line))
            (should (= (string-width line)
                       (1- (window-max-chars-per-line narrow))))))))))

(defmacro beeper-input-test--counting-redraws (var &rest body)
  "Run BODY with VAR counting the messages redrawn meanwhile."
  (declare (indent 1) (debug (symbolp body)))
  (let ((count (make-symbol "count")))
    `(let* ((,var 0)
            (,count (lambda (&rest _) (cl-incf ,var))))
       (advice-add 'beeper-chat--redraw-node :before ,count)
       (unwind-protect (progn ,@body)
         (advice-remove 'beeper-chat--redraw-node ,count)))))

(ert-deftest beeper-input-test-fill-column-without-auto-fill ()
  "Without auto fill a chat is `beeper-chat-fill-column' wide.
Turning the mode off wraps text there, and draws every message and
the reply line again; turning it on fills the window again."
  (beeper-input-test--with-chat nil
    (save-window-excursion
      (delete-other-windows)
      (switch-to-buffer (current-buffer))
      (beeper-input-start-reply (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
      ;; On in every chat, from the mode's hook.
      (should beeper-chat-auto-fill-mode)
      (let ((old beeper-chat-fill-column))
        (unwind-protect
            (beeper-input-test--counting-redraws redrawn
              (setq beeper-chat-fill-column 30)
              (beeper-chat-auto-fill-mode -1)
              (should (= beeper-view-width 30))
              ;; Text wraps at it: a right margin leaves 30 columns.
              (should visual-fill-column-mode)
              (should (= (window-max-chars-per-line) 30))
              (save-excursion
                (goto-char beeper-chat--input-start)
                (search-forward "Replying to ")
                (should (= (string-width
                            (buffer-substring (line-beginning-position)
                                              (line-end-position)))
                           29)))
              (beeper-test-wait
               (lambda ()
                 (>= redrawn (hash-table-count beeper-chat--nodes)))))
          (beeper-chat-auto-fill-mode 1)
          (set-default 'beeper-chat-fill-column old))
        ;; Back on, text fills the window again, with no margin.
        (should-not visual-fill-column-mode)
        (should (equal (window-margins) '(nil)))
        (should (= beeper-view-width (window-max-chars-per-line)))))))

;; Avatars and the margin beside them are drawn in pixels of the
;; buffer's font; scaling the text changes them, not the width.
(ert-deftest beeper-input-test-scale-redraws-at-fixed-width ()
  "Scaling the text draws every message again, even at a fixed width."
  (beeper-input-test--with-chat nil
    (save-window-excursion
      (delete-other-windows)
      (switch-to-buffer (current-buffer))
      (let ((old beeper-chat-fill-column))
        (unwind-protect
            (progn
              (setq beeper-chat-fill-column 30)
              (beeper-chat-auto-fill-mode -1)
              ;; The redraw for the new width is done.
              (beeper-test-wait (lambda () (not beeper-chat--redraw-all)))
              (beeper-test-wait-idle)
              (beeper-input-test--counting-redraws redrawn
                (text-scale-set 2)
                (should (= beeper-view-width 30))
                (beeper-test-wait
                 (lambda ()
                   (>= redrawn (hash-table-count beeper-chat--nodes))))))
          (text-scale-set 0)
          (beeper-chat-auto-fill-mode 1)
          (set-default 'beeper-chat-fill-column old))))))

(ert-deftest beeper-input-test-cancel ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--type "Kept")
    (beeper-input-start-reply (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
    (beeper-input-cancel)
    (should-not beeper-input--reply)
    (should (equal (beeper-input-text) "Kept"))
    (should-not (string-search "Replying to" (buffer-string)))))

(ert-deftest beeper-input-test-edit ()
  "An edit is sent as such; the text unsent before it comes back after."
  (beeper-input-test--with-chat nil
    ;; The message can show before the send's answer, and a second
    ;; send waits for that.  Its local copy cannot be edited: the
    ;; server knows it only once it echoes it.
    (beeper-input-test--send-and-wait "First version")
    (let ((msg (beeper-input-test--echo "First version"))
          (history beeper-input--history))
      (beeper-input-test--type "unsent")
      (beeper-input-start-edit msg)
      (should (equal (beeper-input-text) "First version"))
      (should (string-search "Editing your message" (buffer-string)))
      (beeper-input--set-text "Second version")
      (beeper-fake-clear-requests)
      (beeper-input-send)
      (beeper-test-wait
       (lambda () (beeper-input-test--requests "PUT" "/messages/")))
      (should (equal (alist-get 'text (plist-get (car (beeper-input-test--requests
                                                        "PUT" "/messages/"))
                                                 :body))
                     "Second version"))
      (beeper-test-wait (lambda () (beeper-input-test--own-text "Second version")))
      (beeper-test-wait (lambda () (not beeper-input--sending)))
      (should-not beeper-input--edit)
      (should (equal (beeper-input-text) "unsent"))
      (should (equal beeper-input--history history))
      (should-not (beeper-input-test--requests "PATCH" "")))))

(ert-deftest beeper-input-test-edit-refused ()
  (beeper-input-test--with-chat nil
    (let ((others (seq-find (lambda (m) (not (beeper-msg-sender-p m)))
                            (beeper-chat-test--msgs)))
          (own (seq-find #'beeper-msg-sender-p (beeper-chat-test--msgs))))
      (should-error (beeper-input-start-edit others) :type 'user-error)
      ;; Nor a message still being sent, known by its pending ID only.
      (should-error (beeper-input-start-edit
                     (beeper-input--outgoing beeper-chat--id "mautrix-go_1_1" "Hi" nil nil))
                    :type 'user-error)
      (should-not beeper-input--edit)
      ;; The server refuses an old message with its own explanation.
      (beeper-input-start-edit own)
      (beeper-input--set-text "Too late")
      (beeper-input-send)
      (beeper-test-wait
       (lambda () (cl-some (lambda (m) (string-search "too old" m))
                           beeper-test-messages)))
      (should (equal (beeper-input-text) "Too late"))
      (should beeper-input--edit)
      (beeper-input-cancel)
      ;; A chat without the edit capability refuses before asking.
      (let ((chat (copy-sequence (beeper-chat-buffer-chat))))
        (setf (beeper-chat-capabilities chat) '((edit . 0) (reply . 2)))
        (puthash beeper-chat--id chat beeper-store--chats))
      (beeper-fake-clear-requests)
      (should-error (beeper-input-start-edit own) :type 'user-error)
      (should-not (beeper-fake-requests)))))

(ert-deftest beeper-input-test-attachment ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (file ".txt")
      (beeper-input-attach-file file)
      (should (string-search "Attachment: " (buffer-string)))
      (beeper-input-test--type "With a caption")
      (beeper-input-send)
      (beeper-test-wait (lambda () (beeper-input-test--sends)))
      (let* ((requests (seq-filter (lambda (r) (equal (plist-get r :method) "POST"))
                                   (beeper-fake-requests)))
             (upload (nth 0 requests))
             (send (nth 1 requests)))
        (should (equal (plist-get upload :path) "/v1/assets/upload"))
        (should (string-suffix-p "/messages" (plist-get send :path)))
        (should (stringp (alist-get 'uploadID (alist-get 'attachment
                                                         (plist-get send :body)))))
        (should (equal (alist-get 'text (plist-get send :body)) "With a caption")))
      (beeper-test-wait (lambda () (null beeper-input--attachment))))))

(ert-deftest beeper-input-test-not-ready ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--type "Offline")
    (let ((beeper-connection-state 'reconnecting))
      (beeper-input-send))
    (beeper-test-wait-idle)
    (should-not (beeper-fake-requests))
    (should (equal (beeper-input-text) "Offline"))))

(defconst beeper-input-test--partial
  "Sent 1 of 2 parts of this message, then: boom. Retry only the unsent text."
  "The server's message for a send that went out only in part.")

(ert-deftest beeper-input-test-split-note ()
  "A text longer than the chat takes is reported as sent in several."
  (beeper-input-test--with-chat nil
    (beeper-input-test--set-caps '((maxTextLength . 10)))
    (beeper-test-recording-reports
      (beeper-input-test--type "Longer than ten")
      (beeper-input-send)
      (let ((report (beeper-test-wait
                     (lambda () (assq 'send beeper-test-reports)))))
        (should (eq (nth 1 report) 'done))
        (should (string-search "several messages" (nth 2 report)))))))

(ert-deftest beeper-input-test-partial-send ()
  "A send that went out in part says so; the input keeps the whole text."
  (beeper-input-test--with-chat nil
    (beeper-fake-fail "POST" "/messages\\'" 502 "PARTIAL_SEND"
                      beeper-input-test--partial)
    (beeper-test-recording-reports
      (beeper-input-test--type "Long text")
      (beeper-input-send)
      (let ((report (beeper-test-wait
                     (lambda () (assq 'send beeper-test-reports)))))
        (should (equal (beeper-input-text) "Long text"))
        (should (eq (nth 1 report) 'failed))
        (should (equal (nth 2 report)
                       (concat "Beeper: " beeper-input-test--partial
                               "  The input still holds the whole text.")))))))

(ert-deftest beeper-input-test-partial-send-upload ()
  "An upload sent in part leaves no copy to send again; its text is kept."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (file ".txt")
      (let ((kill-ring nil))
        (beeper-fake-fail "POST" "/messages\\'" 502 "PARTIAL_SEND"
                          beeper-input-test--partial)
        (beeper-input-attach-file file)
        (beeper-test-recording-reports
          (beeper-input-test--type "A long caption")
          (beeper-input-send)
          (let ((report (beeper-test-wait
                         (lambda () (assq 'send beeper-test-reports)))))
            (should-not (beeper-store-outgoing beeper-chat--id))
            (should (equal (car kill-ring) "A long caption"))
            (should (string-suffix-p "The whole text is in the kill ring."
                                     (nth 2 report)))))))))

(ert-deftest beeper-input-test-send-failure-keeps-text ()
  (beeper-input-test--with-chat nil
    (beeper-fake-fail "POST" "/messages\\'" 500)
    (beeper-input-start-reply (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
    (beeper-input-test--type "Will fail")
    (beeper-input-send)
    (beeper-test-wait (lambda () (and (beeper-input-test--sends)
                                            (not beeper-input--sending))))
    (should (equal (beeper-input-text) "Will fail"))
    (should beeper-input--reply)))

;;;; Sent messages the server has not shown

(defun beeper-input-test--outgoing-node (text)
  "Return the node of the local copy of a sent message containing TEXT."
  (beeper-input-test--find-node
   (lambda (msg) (and (beeper-msg-outgoing msg)
                      (string-search text (or (beeper-msg-text msg) ""))))))

(defun beeper-input-test--own-count (text)
  "Return how many own messages in the buffer contain TEXT."
  (seq-count (lambda (m) (and (beeper-msg-sender-p m)
                              (string-search text (or (beeper-msg-text m) ""))))
             (beeper-chat-test--msgs)))

(ert-deftest beeper-input-test-sent-lost-then-retried ()
  "A message the server took but never recorded shows, fails, and is resent."
  (beeper-input-test--with-chat nil
    (beeper-fake-send-outcome 'lost)
    (beeper-input-test--type "Into the void <3")
    (beeper-input-send)
    (beeper-test-wait (lambda () (beeper-input-test--outgoing-node "Into the void")))
    (should (equal (beeper-input-text) ""))
    (let ((node (beeper-input-test--outgoing-node "Into the void")))
      (should (string-search "Into the void <3 ⌛"
                             (beeper-chat-test--node-text node)))
      ;; Only what the server can do without the message is offered.
      (let ((msg (ewoc-data node)))
        (should-not (beeper-msg-can-p 'reply msg))
        (should-not (beeper-msg-can-p 'react msg))
        (should-not (beeper-msg-can-p 'delete msg))
        (should (beeper-msg-can-p 'copy-text msg))
        (should-error (beeper-msg-reply msg) :type 'user-error)
        (should-error (beeper-msg-delete msg) :type 'user-error)))
    ;; A reload of the newest messages keeps it.
    (beeper-chat--load-latest t)
    (beeper-test-wait (lambda () (and (beeper-chat-test--settled-p)
                                      (beeper-input-test--outgoing-node
                                       "Into the void"))))
    ;; After the connection comes back, the server still does not have it.
    (beeper-test-reconnect)
    (beeper-test-wait
     (lambda () (let ((node (beeper-input-test--outgoing-node "Into the void")))
                  (and node (string-search "⛔ not received by the server"
                                           (progn (beeper-chat--flush)
                                                  (beeper-chat-test--node-text
                                                   node)))))))
    (should (beeper-msg-can-p 'delete (ewoc-data (beeper-input-test--outgoing-node
                                                  "Into the void"))))
    ;; Sending it again replaces it with the new send.
    (beeper-fake-clear-requests)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (funcall beeper-msg-retry-function
               (ewoc-data (beeper-input-test--outgoing-node "Into the void"))))
    (beeper-test-wait (lambda () (beeper-input-test--sends)))
    (should (equal (alist-get 'text (plist-get (car (beeper-input-test--sends)) :body))
                   "Into the void <3"))
    (beeper-input-test--wait-mark "Into the void" " ✓" t)
    (beeper-test-wait-idle)
    (beeper-chat--flush)
    (should (= (beeper-input-test--own-count "Into the void") 1))))

(ert-deftest beeper-input-test-sent-uploading ()
  "A message with an attachment leaves the input and shows as uploading."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (file ".png" "png")
      (beeper-input-attach-file file)
      (beeper-input-test--type "Look")
      (beeper-fake-delay 0.3)
      (beeper-input-send)
      ;; The input lets go of it at once.
      (should (equal (beeper-input-text) ""))
      (should-not beeper-input--attachment)
      (should-not (string-search "Attachment: " (buffer-string)))
      (beeper-chat--flush)
      (let ((node (beeper-input-test--find-node
                   #'beeper-store-outgoing-uploading-p)))
        (should node)
        (should (string-match-p
                 "\nLook\n\\[Image\\] beeper-input-test-.*\\.png 3 B ⌛ uploading\n\\'"
                 (beeper-chat-test--node-text node)))
        (should (equal (beeper-attachment-file-name
                        (car (beeper-msg-attachments (ewoc-data node))))
                       (file-name-nondirectory file)))
        ;; It cannot be removed while it is on its way.
        (should-error (beeper-msg-delete (ewoc-data node))
                      :type 'user-error))
      (should-not (beeper-input-test--requests "GET" "/messages/beeper-el-upload"))
      (beeper-input-test--wait-mark "Look" " ✓" t)
      (beeper-fake-delay 0)
      (beeper-test-wait-idle)
      (beeper-chat--flush)
      (should-not (beeper-input-test--find-node #'beeper-store-outgoing-uploading-p))
      (should (= (beeper-input-test--own-count "Look") 1))
      ;; A file of the user's own is never deleted.
      (should (file-exists-p file)))))

(ert-deftest beeper-input-test-upload-failed-then-retried ()
  "A failed upload stays in the history as failed, and is sent again."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (file ".png" "png")
      (beeper-fake-fail "POST" "/v1/assets/upload\\'" 500)
      (beeper-input-attach-file file)
      (beeper-input-test--type "Lost upload")
      (beeper-input-send)
      (should (equal (beeper-input-text) ""))
      (beeper-test-wait (lambda () (not beeper-input--sending)))
      (beeper-chat--flush)
      (let ((node (beeper-input-test--outgoing-node "Lost upload")))
        (should node)
        (should (beeper-store-outgoing-failed-p (ewoc-data node)))
        (should (string-search "⛔ not sent: "
                               (beeper-chat-test--node-text node))))
      (should-not (beeper-input-test--sends))
      ;; Never looked up: the server knows nothing of it.
      (beeper-test-reconnect)
      (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))
      (beeper-test-wait-idle)
      (should-not (beeper-input-test--requests "GET" "/messages/beeper-el-upload"))
      ;; Sending it again uploads it again, shown as uploading.
      (beeper-fake-clear-requests)
      (beeper-fake-delay 0.3)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (funcall beeper-msg-retry-function
                 (ewoc-data (beeper-input-test--outgoing-node "Lost upload"))))
      (beeper-chat--flush)
      (should (beeper-input-test--find-node #'beeper-store-outgoing-uploading-p))
      (beeper-input-test--wait-mark "Lost upload" " ✓" t)
      (beeper-fake-delay 0)
      (beeper-test-wait-idle)
      (beeper-chat--flush)
      (should (= (length (beeper-input-test--requests "POST" "/v1/assets/upload\\'"))
                 1))
      (should (= (beeper-input-test--own-count "Lost upload") 1)))))

(ert-deftest beeper-input-test-upload-temporary-file-kept ()
  "A temporary attachment lives as long as the message that holds it."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (file ".png" "png")
      (beeper-fake-fail "POST" "/v1/assets/upload\\'" 500)
      (beeper-input-attach-file file t)
      (goto-char (point-max))
      (beeper-input-send)
      (beeper-test-wait (lambda () (not beeper-input--sending)))
      (beeper-chat--flush)
      ;; The failed message still needs it to be sent again.
      (should (file-exists-p file))
      (let ((msg (car (beeper-store-outgoing beeper-chat--id))))
        (should (beeper-store-outgoing-failed-p msg))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (beeper-msg-delete msg)))
      (should-not (beeper-store-outgoing beeper-chat--id))
      (should-not (file-exists-p file))
      ;; Once the server takes a send, it is deleted.
      (with-temp-file file (insert "png"))
      (beeper-input-attach-file file t)
      (goto-char (point-max))
      (beeper-input-send)
      (beeper-test-wait (lambda () (not beeper-input--sending)))
      (should-not (file-exists-p file)))))

(ert-deftest beeper-input-test-failed-local-copy-removed ()
  "A message the server never had can be removed; nothing is deleted there."
  (beeper-input-test--with-chat nil
    (beeper-fake-send-outcome 'lost)
    (beeper-input-test--type "Remove me")
    (beeper-input-send)
    (beeper-test-wait (lambda () (beeper-input-test--outgoing-node "Remove me")))
    (beeper-test-reconnect)
    (beeper-test-wait
     (lambda () (cl-some #'beeper-store-outgoing-failed-p
                         (beeper-store-outgoing beeper-chat--id))))
    (beeper-chat--flush)
    (beeper-fake-clear-requests)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (beeper-msg-delete (ewoc-data (beeper-input-test--outgoing-node "Remove me"))))
    (beeper-chat--flush)
    (should-not (beeper-store-outgoing beeper-chat--id))
    (should-not (beeper-input-test--outgoing-node "Remove me"))
    (beeper-test-wait-idle)
    (should-not (beeper-input-test--requests "DELETE" "/messages/"))))

(ert-deftest beeper-input-test-account-down-refuses ()
  "Nothing is sent while the chat's account is not working."
  (beeper-input-test--with-chat t
    (let* ((account-id (beeper-chat-account-id (beeper-chat-buffer-chat)))
           (network (beeper-account-network (beeper-store-account account-id))))
      (beeper-fake-set-account-status account-id "disconnected")
      (beeper-test-wait
       (lambda () (beeper-store-account-note (beeper-store-account account-id))))
      (beeper-fake-clear-requests)
      (beeper-input-test--type "Not now")
      (beeper-input-send)
      (should (member (format "Not sent: %s disconnected" network)
                      beeper-test-messages))
      (beeper-test-wait-idle)
      (should-not (beeper-input-test--sends))
      (should (equal (beeper-input-text) "Not now"))
      ;; A send that fails on its way says what the account's state is.
      (should (equal (beeper-input--failure
                      beeper-chat--id
                      (beeper-api-error--make :kind 'http :status 500
                                              :message "Operation timeout"))
                     (format "%s disconnected (%s)" network
                             (beeper-api-error-string
                              (beeper-api-error--make :kind 'http :status 500
                                                      :message "Operation timeout"))))))))

(ert-deftest beeper-input-test-before-send ()
  (beeper-input-test--with-chat nil
    (let ((beeper-input-before-send-functions (list #'upcase)))
      (beeper-input-test--type "shout")
      (beeper-input-send)
      (beeper-test-wait (lambda () (beeper-input-test--sends)))
      (should (equal (alist-get 'text (plist-get (car (beeper-input-test--sends)) :body))
                     "SHOUT")))
    (beeper-test-wait (lambda () (equal (beeper-input-text) "")))
    (beeper-fake-clear-requests)
    (let ((beeper-input-before-send-functions (list #'upcase #'ignore)))
      (beeper-input-test--type "vetoed")
      (beeper-input-send)
      (beeper-test-wait-idle)
      (should-not (beeper-input-test--sends))
      (should (equal (beeper-input-text) "vetoed")))))

(ert-deftest beeper-input-test-history ()
  (beeper-input-test--with-chat nil
    (dolist (text '("one" "two"))
      (beeper-input-test--type text)
      (beeper-input-send)
      (beeper-test-wait (lambda () (equal (beeper-input-text) ""))))
    (beeper-input-test--type "unsent")
    (beeper-input-history-previous)
    (should (equal (beeper-input-text) "two"))
    (beeper-input-history-previous)
    (should (equal (beeper-input-text) "one"))
    (should-error (beeper-input-history-previous) :type 'user-error)
    (beeper-input-history-next)
    (should (equal (beeper-input-text) "two"))
    (beeper-input-history-next)
    (should (equal (beeper-input-text) "unsent"))
    (should-error (beeper-input-history-previous -1) :type 'user-error)
    (should (equal (beeper-input-text) "unsent"))))

;;;; Drafts

(ert-deftest beeper-input-test-draft ()
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-input-test--chat))
          (beeper-input-save-draft t))
      (beeper-input-test--saved-draft id "<p>Saved <strong>draft</strong></p>")
      (let ((buffer (beeper-chat-test--open id)))
        (with-current-buffer buffer
          (should (equal (beeper-input-text) "Saved **draft**"))
          (beeper-fake-clear-requests)
          ;; Leaving without a change writes nothing.
          (switch-to-buffer (get-buffer-create "*elsewhere*"))
          (beeper-input--on-window-change nil)
          (beeper-test-wait-idle)
          (should-not (beeper-fake-requests))
          (switch-to-buffer buffer)
          (beeper-input-test--type " and more")
          (switch-to-buffer "*elsewhere*")
          (beeper-input--on-window-change nil)
          (beeper-test-wait
           (lambda () (= (length (beeper-input-test--requests "PATCH" "")) 2)))
          (let ((patches (beeper-input-test--requests "PATCH" "")))
            (should (eq (alist-get 'draft (plist-get (nth 0 patches) :body)) :null))
            (should (equal (alist-get 'text (alist-get 'draft (plist-get (nth 1 patches)
                                                                         :body)))
                           "Saved **draft** and more")))
          ;; A second departure with nothing new writes nothing.
          (beeper-input--on-window-change nil)
          (beeper-test-wait-idle)
          (should (= (length (beeper-input-test--requests "PATCH" "")) 2))
          ;; Sending clears the draft.
          (switch-to-buffer buffer)
          (beeper-fake-clear-requests)
          (beeper-input-send)
          (beeper-test-wait
           (lambda () (beeper-input-test--requests "PATCH" "")))
          (should (equal beeper-input--draft "")))))))

(ert-deftest beeper-input-test-draft-off ()
  (beeper-input-test--with-chat nil
    (let ((beeper-input-save-draft nil))
      (beeper-input-test--type "not saved")
      (switch-to-buffer (get-buffer-create "*elsewhere*"))
      (beeper-input--on-window-change nil)
      (beeper-test-wait-idle)
      (should-not (beeper-fake-requests)))))

(ert-deftest beeper-input-test-draft-kept-when-offline ()
  "A chat buffer killed while not connected keeps its text on the kill ring."
  (beeper-input-test--with-chat nil
    (let ((beeper-input-save-draft t)
          (kill-ring nil))
      (beeper-input-test--type "typed offline")
      (beeper-store--set-state 'reconnecting)
      (kill-buffer (current-buffer))
      (should (equal (car kill-ring) "typed offline"))
      (beeper-test-wait-message
       "Not connected; draft not saved.  Your unsent text is on the kill ring"))))

;;;; Mentions

(ert-deftest beeper-input-test-mention ()
  (beeper-input-test--with-chat nil
    (let* ((user (seq-find (lambda (u) (and (not (beeper-user-self-p u))
                                            (string-prefix-p "Yan" (beeper-user-name u))))
                           (beeper-chat-participants (beeper-chat-buffer-chat)))))
      (beeper-input-test--type "Hi @yan")
      (completion-at-point)
      (should (equal (beeper-input-text)
                     (format "Hi [%s](https://matrix.to/#/%s)"
                             (beeper-user-name user) (beeper-user-id user)))))))

(defun beeper-input-test--mention-of (text)
  "Type TEXT after @, complete it, and return the input."
  (beeper-input--set-text "")
  (beeper-input-test--type (concat "Hi @" text))
  (completion-at-point)
  (beeper-input-text))

(ert-deftest beeper-input-test-mention-spaces ()
  "Names with spaces, and names that share their first words, complete."
  (beeper-input-test--with-chat nil
    (let* ((id (beeper-input-test--chat))
           ;; Not unique, completion says so and waits.
           (minibuffer-message-timeout 0)
           (added '(("@dummy2:x" . "Dummy User 2") ("@dummy3:x" . "Dummy User 3")
                    ("@ghost1:x" . "Unknown (zkvqrt)")
                    ("@ghost2:x" . "Unknown (abcdef)")))
           (link (lambda (id) (format "Hi [%s](https://matrix.to/#/%s)"
                                      (cdr (assoc id added)) id))))
      (beeper-fake-update-chat
       id `((participants
             . ,(vconcat (beeper-fake--participants (gethash id beeper-fake--chats))
                         (mapcar (lambda (p) `((id . ,(car p)) (fullName . ,(cdr p))))
                                 added)))))
      (beeper-test-wait
       (lambda () (seq-find (lambda (u) (equal (beeper-user-id u) "@ghost2:x"))
                            (beeper-chat-participants (beeper-chat-buffer-chat)))))
      ;; The shared words complete, then the rest of one name.
      (should (equal (beeper-input-test--mention-of "dum") "Hi @Dummy User "))
      (beeper-input-test--type "3")
      (completion-at-point)
      (should (equal (beeper-input-text) (funcall link "@dummy3:x")))
      (should (equal (beeper-input-test--mention-of "Unk") "Hi @Unknown ("))
      (beeper-input-test--type "zk")
      (completion-at-point)
      (should (equal (beeper-input-text) (funcall link "@ghost1:x")))
      ;; Text from the middle of a name.
      (should (equal (beeper-input-test--mention-of "zkv") (funcall link "@ghost1:x")))
      ;; Words typed after a whole name are not taken for a name.
      (should-not (progn (beeper-input-test--mention-of "Vince says hi")
                         (beeper-input--complete-mention)))
      ;; And with orderless, as a vertico or corfu setup has it.
      (when (require 'orderless nil t)
        (let ((completion-styles '(orderless basic))
              (completion-category-defaults nil))
          (should (equal (beeper-input-test--mention-of "user 2")
                         (funcall link "@dummy2:x")))
          (should (equal (beeper-input-test--mention-of "abc")
                         (funcall link "@ghost2:x"))))))))

;;;; Typing

(defun beeper-input-test--typing ()
  "Return the typing values sent, oldest first."
  (mapcar (lambda (r) (alist-get 'typing (plist-get r :body)))
          (beeper-input-test--requests "POST" "/typing\\'")))

(ert-deftest beeper-input-test-typing ()
  (let ((beeper-input--typing-interval 0.4)
        (beeper-input--typing-idle 0.2))
    (beeper-input-test--with-chat t
      ;; Code edits do not count.
      (beeper-input--set-text "restored")
      (beeper-input-start-reply (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
      (beeper-test-wait-idle)
      (should-not (beeper-input-test--typing))
      ;; A burst of typing sends one notification, then the stop.
      (dotimes (_ 3) (beeper-input-test--type "x"))
      (beeper-test-wait #'beeper-input-test--typing)
      (should (equal (beeper-input-test--typing) '(t)))
      (beeper-test-wait (lambda () (equal (beeper-input-test--typing) '(t :false))))
      ;; Typing for longer repeats it; sending stops it.
      (beeper-fake-clear-requests)
      (dotimes (_ 6)
        (beeper-input-test--type "y")
        (sit-for 0.1))
      (beeper-input-send)
      (beeper-test-wait (lambda () (beeper-input-test--sends)))
      (beeper-test-wait-idle)
      (let ((values (beeper-input-test--typing)))
        (should (equal (last values) '(:false)))
        (should (>= (cl-count t values) 2))
        (should (= (cl-count :false values) 1))))))

(ert-deftest beeper-input-test-no-typing-on-stock ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--type "quiet")
    (beeper-test-wait-idle)
    (should-not (beeper-fake-requests))))

;;;; Files from elsewhere

(ert-deftest beeper-input-test-from-dired ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (a ".txt")
      (beeper-input-test--with-file (b ".txt")
        (let ((asked 0))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _) (cl-incf asked) t)))
            (beeper-input-attach-from-dired (list a b) beeper-chat--id)
            (beeper-test-wait
             (lambda () (= (length (beeper-input-test--sends)) 2)))
            (should (= asked 1))
            (should (= (length (beeper-input-test--requests
                                "POST" "/v1/assets/upload\\'"))
                       2))))))))

(defmacro beeper-input-test--with-clipboard (types &rest body)
  "Run BODY with a clipboard holding TYPES, an alist of type to data."
  (declare (indent 1) (debug t))
  `(let ((types ,types))
     (cl-letf (((symbol-function 'gui-get-selection)
                (lambda (_selection type)
                  (if (eq type 'TARGETS)
                      (vconcat (mapcar #'car types))
                    (alist-get type types)))))
       ,@body)))

(ert-deftest beeper-input-test-clipboard ()
  "A clipboard image is attached as a file, deleted once cancelled or sent."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-clipboard nil
      (should-error (beeper-input-attach-clipboard) :type 'user-error))
    (beeper-input-test--with-clipboard
        `((image/jpeg . ,(unibyte-string 255 216 255)))
      (beeper-input-attach-clipboard)
      (let ((file beeper-input--attachment))
        (unwind-protect
            (progn
              (should (string-suffix-p ".jpg" file))
              (should (= (file-attribute-size (file-attributes file)) 3))
              (beeper-input-cancel)
              (should-not (file-exists-p file)))
          (ignore-errors (delete-file file)))))
    (beeper-input-test--with-clipboard
        `((image/png . ,(unibyte-string 137 80 78 71)))
      (beeper-input-attach-clipboard)
      (let ((file beeper-input--attachment))
        (should (string-suffix-p ".png" file))
        (goto-char (point-max))
        (beeper-input-send)
        (beeper-test-wait (lambda () (and (beeper-input-test--sends)
                                          (not beeper-input--sending))))
        (should-not (file-exists-p file))))))

(ert-deftest beeper-input-test-clipboard-files ()
  "Copied files come before an image; several are sent one by one."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (a " ф.txt")
      (beeper-input-test--with-file (b ".txt")
        (let ((uri (concat "file://"
                           (url-hexify-string
                            (encode-coding-string a 'utf-8)
                            url-path-allowed-chars)))
              (image `(image/png . ,(unibyte-string 137 80 78 71))))
          ;; A link to a page is no file: the image is taken.
          (beeper-input-test--with-clipboard
              `((text/uri-list . "https://example.invalid/\r\n") ,image)
            (beeper-input-attach-clipboard)
            (should (string-suffix-p ".png" beeper-input--attachment))
            (beeper-input-cancel))
          (beeper-input-test--with-clipboard
              `((text/uri-list . ,(concat "# copied\r\n" uri "\r\n")) ,image)
            (beeper-input-attach-clipboard)
            (should (equal beeper-input--attachment a))
            (should-not beeper-input--attachment-temp)
            (beeper-input-cancel)
            (should (file-exists-p a)))
          (beeper-input-test--with-clipboard
              `((text/uri-list
                 . ,(concat uri "\r\nfile://" (string-replace " " "%20" b) "\r\n")))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (beeper-input-attach-clipboard))
            (beeper-test-wait
             (lambda () (= (length (beeper-input-test--sends)) 2)))
            (should-not beeper-input--attachment)))))))

;;;; Regressions

(defun beeper-input-test--echo (text)
  "Return the server's own message whose text contains TEXT, or nil.
The local copy shown while it is sent does not count."
  (seq-find (lambda (m) (and (beeper-msg-sender-p m)
                             (not (beeper-msg-outgoing m))
                             (string-search text (or (beeper-msg-text m) ""))))
            (beeper-chat-test--msgs)))

(defun beeper-input-test--send-and-wait (text)
  "Send TEXT from the input; return once the server's echo of it is in."
  (beeper-input-test--type text)
  (beeper-input-send)
  (beeper-test-wait (lambda () (beeper-input-test--echo text)))
  (beeper-test-wait (lambda () (not beeper-input--sending)))
  (beeper-test-wait (lambda () (null (beeper-store-outgoing beeper-chat--id))))
  (beeper-test-wait-idle))

(defun beeper-input-test--own-msg (text)
  "Return the own message whose text contains TEXT."
  (seq-find (lambda (m) (and (beeper-msg-sender-p m)
                             (string-search text (or (beeper-msg-text m) ""))))
            (beeper-chat-test--msgs)))

(defun beeper-input-test--set-caps (caps)
  "Give the current buffer's chat the capabilities CAPS."
  (let ((chat (copy-sequence (beeper-chat-buffer-chat))))
    (setf (beeper-chat-capabilities chat) caps)
    (puthash beeper-chat--id chat beeper-store--chats)))

(ert-deftest beeper-input-test-input-during-send ()
  "Text added while a send is on its way stays; else the input is cleared.
A reply begun meanwhile stays either way."
  (dolist (more '(" more" nil))
    (beeper-input-test--with-chat nil
      (let ((target (ewoc-data (ewoc-nth beeper-chat--ewoc -1))))
        (beeper-fake-delay 0.3)
        (beeper-input-test--type "first")
        (beeper-input-send)
        (beeper-input-start-reply target)
        (when more
          (beeper-input-test--type more))
        (beeper-test-wait (lambda () (not beeper-input--sending)))
        (beeper-fake-delay 0)
        (should (equal (beeper-input-text) (if more "first more" "")))
        (should (eq beeper-input--reply target))))))

(ert-deftest beeper-input-test-missing-attachment-not-stuck ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (file ".txt")
      (beeper-input-attach-file file)
      (delete-file file)
      (ignore-errors (beeper-input-send))
      (should-not beeper-input--sending)
      (should-not (beeper-fake-requests))
      (setq beeper-input--sending t)
      (beeper-input-cancel)
      (should-not beeper-input--sending))))

(ert-deftest beeper-input-test-undo-twice-across-history-change ()
  (beeper-input-test--with-chat nil
    (goto-char (point-max))
    (undo-boundary)
    (insert "abc")
    (undo-boundary)
    (insert "def")
    (undo-boundary)
    (let ((last-command nil)) (undo))
    (should (equal (beeper-input-text) "abc"))
    (beeper-input-test--arrive "Arrives between undos")
    (goto-char (point-max))
    (let ((last-command 'undo)) (undo))
    (should (equal (beeper-input-text) ""))
    (should (string-search "Arrives between undos" (buffer-string)))))

(ert-deftest beeper-input-test-no-draft-for-minibuffer ()
  (beeper-input-test--with-chat nil
    (let ((beeper-input-save-draft t)
          (chat-window (selected-window)))
      (beeper-input-test--type "composing")
      (cl-letf (((symbol-function 'active-minibuffer-window)
                 (lambda () (minibuffer-window)))
                ((symbol-function 'minibuffer-selected-window)
                 (lambda () chat-window))
                ((symbol-function 'selected-window)
                 (lambda () (minibuffer-window))))
        (beeper-input--on-window-change nil))
      (beeper-test-wait-idle)
      (should-not (beeper-input-test--requests "PATCH" ""))
      ;; Really leaving still writes.
      (switch-to-buffer (get-buffer-create "*elsewhere*"))
      (beeper-input--on-window-change nil)
      (beeper-test-wait (lambda () (beeper-input-test--requests "PATCH" ""))))))

(ert-deftest beeper-input-test-typing-capability ()
  (beeper-input-test--with-chat t
    (beeper-input-test--set-caps '((reply . 2) (edit . 2)))
    (beeper-input-test--type "x")
    (beeper-test-wait-idle)
    (should-not (beeper-input-test--typing))
    (beeper-input--stop-typing)))

(ert-deftest beeper-input-test-attachment-capability ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (text ".txt")
      (beeper-input-test--set-caps '((reply . 2)))
      (should-error (beeper-input-attach-file text) :type 'user-error)
      (beeper-input-test--set-caps
       '((attachments (m.image (mimeTypes (image/png . 2)) (maxSize . 100)))))
      (should-error (beeper-input-attach-file text) :type 'user-error)
      (beeper-input-test--set-caps
       '((attachments (m.file (mimeTypes (*/* . 2)) (maxSize . 2)))))
      (should-error (beeper-input-attach-file text) :type 'user-error)
      (should-not beeper-input--attachment)
      (beeper-input-test--set-caps
       '((attachments (m.file (mimeTypes (*/* . 2)) (maxSize . 100)))))
      (beeper-input-attach-file text)
      (should beeper-input--attachment))))

(ert-deftest beeper-input-test-dired-rechecks-connection ()
  "Files from Dired stop being sent once the connection is lost."
  (beeper-input-test--with-chat nil
    (beeper-input-test--with-file (a ".txt")
      (beeper-input-test--with-file (b ".txt")
        (let ((checks 0))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                    ((symbol-function 'beeper-store-ready-p)
                     (lambda () (<= (cl-incf checks) 2))))
            (beeper-input-attach-from-dired (list a b) beeper-chat--id)
            (beeper-test-wait (lambda () (beeper-input-test--sends)))
            (beeper-test-wait-idle)
            (should (= (length (beeper-input-test--sends)) 1))))))))

(ert-deftest beeper-input-test-states-do-not-mix ()
  (beeper-input-test--with-chat nil
    (beeper-input-test--send-and-wait "Mine")
    (let ((own (beeper-input-test--own-msg "Mine"))
          (other (ewoc-data (ewoc-nth beeper-chat--ewoc 0))))
      (beeper-input-test--with-file (file ".txt")
        (beeper-input-start-edit own)
        (should-error (beeper-input-start-reply other) :type 'user-error)
        (should (eq beeper-input--edit own))
        (beeper-input-cancel)
        (beeper-input-attach-file file)
        (should-error (beeper-input-start-edit own) :type 'user-error)
        (should (equal beeper-input--attachment (expand-file-name file)))))))

(ert-deftest beeper-input-test-dired-target-not-a-member ()
  "A merged chat's member, though stored, is not offered; its merged chat is."
  (beeper-chat-test--with-fake nil
    (beeper-test-live-member "Sophie Morgan")
    (let ((offered nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (setq offered (all-completions "" table))
                   (car offered))))
        (beeper-input--read-chat))
      (should (= 1 (cl-count-if (lambda (name) (string-prefix-p "Sophie Morgan" name))
                                offered))))))

;;;; Send target in a merged chat

(defun beeper-input-test--msg (chat-id time &optional own)
  "Return a message of CHAT-ID at TIME, the user's OWN or not."
  (beeper-msg--make :id (format "%s-%s" chat-id time) :chat-id chat-id
                    :time time :sender-p own))

(ert-deftest beeper-input-test-send-target-rule ()
  "Beeper's rule: latest activity, unless it is your own and stale."
  (let ((ids '("a" "b" "c"))
        (now 100000.0)
        (hold beeper-input--target-hold))
    ;; The member with the latest message, whoever sent it.
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "a" (- now 50))
                              (beeper-input-test--msg "b" (- now 10)))
                    "c" now)
                   "b"))
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "a" (- now 50))
                              (beeper-input-test--msg "b" (- now 10) t))
                    "c" now)
                   "b"))
    ;; Your own, 30 minutes old: the default member.
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "a" (- now 4000))
                              (beeper-input-test--msg "b" (- now hold) t))
                    "c" now)
                   "c"))
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "b" (- now hold -1) t))
                    "c" now)
                   "b"))
    ;; Someone else's, however old, still counts.
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "b" (- now 99999)))
                    "c" now)
                   "b"))
    ;; No messages: the default member, else the first.
    (should (equal (beeper-input-send-target ids nil "c" now) "c"))
    (should (equal (beeper-input-send-target ids nil nil now) "a"))
    ;; A default that is not a member, and messages of no member, count
    ;; for nothing.
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "z" now)) "z" now)
                   "a"))
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "b" (- now hold) t))
                    nil now)
                   "a"))
    ;; Ties: the first given.
    (should (equal (beeper-input-send-target
                    ids (list (beeper-input-test--msg "c" now)
                              (beeper-input-test--msg "a" now))
                    nil now)
                   "c"))
    (should-not (beeper-input-send-target nil nil nil now))))

(defun beeper-input-test--accounts-working ()
  "Make every account on the fake work, and wait until the store knows.
A message to an account that does not work is not sent."
  (dolist (account (beeper-store-accounts))
    (when (beeper-store-account-note account)
      (beeper-fake-set-account-status (beeper-account-id account) "connected")))
  (beeper-store-refresh-accounts)
  (beeper-test-wait
   (lambda () (not (cl-some #'beeper-store-account-note (beeper-store-accounts)))))
  (beeper-test-wait-idle))

(defmacro beeper-input-test--with-merged (title patched &rest body)
  "Run BODY in the open merged chat TITLE of a fake server, PATCHED or not.
Its members are in the store, and every account works.  `wa', `other'
are bound to the IDs of its first and second member."
  (declare (indent 2) (debug t))
  `(beeper-chat-test--with-fake ,patched
     (let ((beeper-input-save-draft nil))
       (beeper-input-test--accounts-working)
       (with-current-buffer (beeper-chat-test--open-merged ,title)
         (let* ((merged (beeper-chat-buffer-chat))
                (wa (car (beeper-chat-merged-ids merged)))
                (other (cadr (beeper-chat-merged-ids merged))))
           (ignore merged wa other)
           (beeper-fake-clear-requests)
           ,@body)))))

(defun beeper-input-test--target-line ()
  "Return the text of the send target line above the prompt, or nil."
  (let ((area (buffer-substring-no-properties beeper-chat--input-start
                                              beeper-input--start)))
    (and (string-match "^→ \\(.*\\)$" area)
         (string-trim (match-string 1 area)))))

(defun beeper-input-test--sent-to ()
  "Return the chat IDs the sends the fake received went to, in order."
  (mapcar (lambda (r)
            (and (string-match "\\`/v1/chats/\\(.*\\)/messages\\'" (plist-get r :path))
                 (match-string 1 (plist-get r :path))))
          (beeper-input-test--sends)))

(defun beeper-input-test--last-of (member)
  "Return the last message in the buffer from the merged chat's MEMBER."
  (cl-find member (reverse (beeper-chat-test--msgs))
           :key #'beeper-msg-chat-id :test #'equal))

(defun beeper-input-test--send-from-phone (member)
  "Send a message to MEMBER from elsewhere; wait until it is the target."
  (let ((sent nil))
    (beeper-api-send member "From the phone" :then (lambda (_) (setq sent t)))
    (beeper-test-wait (lambda () sent)))
  (beeper-test-wait (lambda () (equal beeper-input--target member))))

(defmacro beeper-input-test--with-merged-unopened (&rest body)
  "Run BODY on a fake server, Sophie Morgan's merged chat not yet open.
`merged' is bound to the merged chat, `id' to its ID, `wa' and `other'
to its first and second member's."
  (declare (indent 0) (debug t))
  `(beeper-chat-test--with-merged (merged id wa other)
     (let ((beeper-input-save-draft nil)
           (beeper-chat-auto-mark-read nil))
       (beeper-test-wait
        (lambda () (= (length (beeper-store-member-chats merged)) 2)))
       (beeper-test-wait-idle)
       ,@body)))

(defun beeper-input-test--goto-target ()
  "Move point from the input up to the send target line, as `C-p' does."
  (goto-char (point-max))
  (forward-line -1))

(ert-deftest beeper-input-test-merged-target-shown-and-used ()
  "The line above the prompt names the member a message goes to."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    ;; Her latest message is on Signal.
    (should (equal beeper-input--target other))
    (should (equal (beeper-input-test--target-line) "Signal"))
    (should (string-suffix-p (concat "→ Signal\n" beeper-input-prompt)
                             (buffer-substring-no-properties
                              beeper-chat--input-start (point-max))))
    (beeper-input-test--send-and-wait "Via Signal")
    (should (equal (beeper-input-test--sent-to) (list other)))
    (should (equal (beeper-msg-chat-id (beeper-input-test--own-msg "Via Signal"))
                   other))
    ;; Nothing is sent to the merged chat's own ID.
    (should-not (cl-find-if (lambda (r)
                              (and (not (equal (plist-get r :method) "GET"))
                                   (string-search (beeper-chat-id merged)
                                                  (plist-get r :path))))
                            (beeper-fake-requests)))
    ;; Not in a chat that is not merged.
    (with-current-buffer (beeper-chat-test--open (beeper-input-test--chat))
      (should-not beeper-input--target)
      (should-not (beeper-input-test--target-line)))))

(ert-deftest beeper-input-test-merged-target-pick-keeps-point ()
  "Point on the target line stays at its start when the line is redrawn."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (dolist (to (list wa other))
      (goto-char beeper-chat--input-start)
      (beeper-input-pick-target to)
      (should (= (point) beeper-chat--input-start)))))

(ert-deftest beeper-input-test-merged-sent-shown ()
  "In a merged chat, a sent message the server has not shown is shown last."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (beeper-fake-send-outcome 'lost)
    (beeper-input-test--type "Not delivered yet")
    (beeper-input-send)
    (beeper-test-wait (lambda () (beeper-input-test--outgoing-node "Not delivered yet")))
    (let ((msg (ewoc-data (beeper-input-test--outgoing-node "Not delivered yet"))))
      (should (equal (beeper-msg-chat-id msg) other))
      (should (eq (ewoc-data (ewoc-nth beeper-chat--ewoc -1)) msg)))))

(ert-deftest beeper-input-test-merged-pick-target ()
  "`C-c C-o' and RET on the target line pick the member; the pick holds."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (beeper-test-with-prompts
      (push (cons "Send through" "WhatsApp") beeper-test-answers)
      (call-interactively #'beeper-input-pick-target))
    (should (equal beeper-input--target wa))
    (should beeper-input--target-picked)
    (should (equal (beeper-input-test--target-line) "WhatsApp"))
    (beeper-input-test--send-and-wait "Via WhatsApp")
    ;; RET on the target line is a button picking the member.
    (beeper-input-test--goto-target)
    (should (eq (key-binding (kbd "RET")) #'push-button))
    (should (button-at (point)))
    (should (string-search "C-c C-o" (get-char-property (point) 'help-echo)))
    (beeper-test-with-prompts
      (push (cons "Send through" "Signal") beeper-test-answers)
      (push-button))
    (should (equal (beeper-input-test--target-line) "Signal"))
    (beeper-input-test--send-and-wait "Signal again")
    (should (equal (beeper-input-test--sent-to) (list wa other)))
    ;; A message from her in WhatsApp does not move a pick.
    (beeper-input-test--arrive "Write here" wa)
    (beeper-test-wait-idle)
    (should (equal beeper-input--target other))
    ;; Refused outside a merged chat, and while a reply is open.
    (beeper-input-start-reply (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
    (should-error (beeper-input-pick-target wa) :type 'user-error)
    (beeper-input-cancel)
    (with-current-buffer (beeper-chat-test--open (beeper-input-test--chat))
      (should-error (beeper-input-pick-target) :type 'user-error))))

(ert-deftest beeper-input-test-merged-target-follows-and-holds ()
  "The target follows her latest message, unless there is a draft."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (should (equal beeper-input--target other))
    (beeper-input-test--arrive "I am on WhatsApp now" wa)
    (beeper-test-wait (lambda () (equal beeper-input--target wa)))
    (should (equal (beeper-input-test--target-line) "WhatsApp"))
    ;; A draft holds it.
    (beeper-input-test--type "My draft")
    (beeper-fake-receive other "And now on Signal")
    (beeper-test-wait-idle (+ beeper-store--merged-refresh-delay 0.1))
    (should (equal beeper-input--target wa))
    (should (equal (beeper-input-text) "My draft"))
    ;; Sending it lets go, and the next message moves it again.
    (beeper-input-send)
    (beeper-test-wait (lambda () (beeper-input-test--own-text "My draft")))
    (beeper-test-wait (lambda () (null beeper-input--sending)))
    (should (equal (beeper-input-test--sent-to) (list wa)))
    (beeper-fake-receive other "Signal again")
    (beeper-test-wait (lambda () (equal beeper-input--target other)))
    (should (equal (beeper-input-test--target-line) "Signal"))))

(ert-deftest beeper-input-test-merged-target-default ()
  "Your own message holds its member for 30 minutes, then the default."
  (beeper-input-test--with-merged "Evelyn Turner" nil
    ;; Your own message, long ago, was the latest: the default member.
    (should (equal (beeper-chat-merge-default merged) other))
    (should (equal beeper-input--target other))
    (should-not beeper-input--target-timer)
    ;; Two WhatsApp accounts: each named by your number on it.
    (should (equal (beeper-input-test--target-line) "WhatsApp • +1 555-010-0177"))
    ;; Your own message, sent elsewhere, takes the target, for a while.
    (beeper-input-test--send-from-phone wa)
    (should (equal (beeper-input-test--target-line) "WhatsApp • +1 555-010-0100"))
    (should (timerp beeper-input--target-timer))
    ;; The timer is due when the message's hold lapses.
    (let ((own (beeper-test-wait
                (lambda () (beeper-input-test--own-msg "From the phone")))))
      (should (< (abs (- (float-time (timer--time beeper-input--target-timer))
                         (+ (beeper-msg-time own) beeper-input--target-hold)))
                 1)))
    ;; Its lapse redraws the input area, and says so.
    (let* ((later (+ (float-time) beeper-input--target-hold 1))
           (buffer (current-buffer))
           (drawn nil)
           (beeper-input-redraw-hook
            (list (lambda () (push (beeper-input-test--target-line) drawn)))))
      (cl-letf (((symbol-function 'float-time) (lambda (&optional _) later)))
        (beeper-input--target-lapsed buffer))
      (should (equal drawn '("WhatsApp • +1 555-010-0177"))))
    (should (equal beeper-input--target other))
    (should-not beeper-input--target-timer)
    (should (equal (beeper-input-test--target-line) "WhatsApp • +1 555-010-0177"))))

(ert-deftest beeper-input-test-merged-typing-follows-reply ()
  "Typing stops where it started when a reply sends it to another member."
  (let ((beeper-input--typing-interval 0.4)
        (beeper-input--typing-idle 30))
    (beeper-input-test--with-merged "Sophie Morgan" t
      (let* ((sent nil)
             (orig (symbol-function 'beeper-api-send-typing)))
        ;; In the order sent: requests in flight together may reach the
        ;; server in another.
        (cl-letf (((symbol-function 'beeper-api-send-typing)
                   (lambda (id typing &rest keys)
                     (push (list id typing) sent)
                     (apply orig id typing keys))))
          (should (equal beeper-input--target other))
          (beeper-input-test--type "x")
          (beeper-test-wait (lambda () (= (length (beeper-input-test--typing)) 1)))
          ;; A reply to her WhatsApp message: the message goes there now.
          (beeper-input-start-reply (beeper-input-test--last-of wa))
          (beeper-input-test--type "y")
          (beeper-test-wait (lambda () (= (length (beeper-input-test--typing)) 3)))
          (should (equal (nreverse sent)
                         (list (list other t) (list other nil) (list wa t))))
          (beeper-input-cancel)
          (beeper-input--set-text ""))))))

(ert-deftest beeper-input-test-merged-capabilities-per-member ()
  "A reply is checked against the capabilities of its message's member."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    ;; The WhatsApp member takes no replies; Signal does.
    (let ((chat (copy-sequence (beeper-store-chat wa))))
      (setf (beeper-chat-capabilities chat) '((edit . 1)))
      (puthash wa chat beeper-store--chats))
    (let ((wa-msg (beeper-input-test--last-of wa))
          (other-msg (beeper-input-test--last-of other)))
      (should (equal (cadr (should-error (beeper-input-start-reply wa-msg)
                                         :type 'user-error))
                     "Replies are not supported in this chat"))
      (should-not beeper-input--reply)
      (beeper-input-start-reply other-msg)
      (should (eq beeper-input--reply other-msg))
      (beeper-input-cancel))))

(ert-deftest beeper-input-test-merged-reply-and-edit ()
  "A reply or an edit goes to the member holding its message."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (should (equal beeper-input--target other))
    ;; Her last WhatsApp message.
    (let ((target (beeper-input-test--last-of wa)))
      (beeper-input-start-reply target)
      (should (equal (beeper-input-test--target-line) "WhatsApp"))
      (beeper-input-test--type "My reply")
      (beeper-input-send)
      (beeper-test-wait (lambda () (beeper-input-test--sends)))
      (should (equal (beeper-input-test--sent-to) (list wa)))
      (should (equal (alist-get 'replyToMessageID
                                (plist-get (car (beeper-input-test--sends)) :body))
                     (beeper-msg-id target)))
      (beeper-test-wait (lambda () (beeper-input-test--own-text "My reply")))
      (beeper-test-wait (lambda () (null beeper-input--sending))))
    ;; Your fresh reply is the latest: WhatsApp it is now.
    (beeper-test-wait (lambda () (equal beeper-input--target wa)))
    (beeper-input-pick-target other)
    (beeper-test-wait-idle)
    ;; The local copy cannot be edited; the server's replaces it.
    (let ((own (beeper-test-wait
                (lambda () (beeper-input-test--echo "My reply")))))
      (should (equal (beeper-msg-chat-id own) wa))
      (beeper-fake-clear-requests)
      (beeper-input-start-edit own)
      (should (equal (beeper-input-test--target-line) "WhatsApp"))
      (beeper-input--set-text "Corrected reply")
      (beeper-input-send)
      (beeper-test-wait (lambda () (beeper-input-test--requests "PUT" "/messages/")))
      (should (equal (plist-get (car (beeper-input-test--requests "PUT" "/messages/"))
                                :path)
                     (format "/v1/chats/%s/messages/%s" wa (beeper-msg-id own))))
      (beeper-test-wait (lambda () (null beeper-input--edit))))
    ;; The pick is shown again.
    (should (equal (beeper-input-test--target-line) "Signal"))))

(ert-deftest beeper-input-test-kill-keeping-text-during-edit ()
  "Killing a merged buffer during an edit keeps the edit and the text before it."
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (beeper-input-test--send-and-wait "My message")
    (let ((own (beeper-test-wait
                (lambda () (beeper-input-test--echo "My message"))))
          (buffer (current-buffer))
          (kill-ring nil))
      (beeper-input-test--type "My draft")
      (beeper-input-start-edit own)
      (beeper-input--set-text "Corrected")
      (should (equal (beeper-input-kill-keeping-text buffer)
                     ".  Your unsent text and edit are on the kill ring"))
      (should-not (buffer-live-p buffer))
      ;; The text from before the edit is yanked first.
      (should (equal kill-ring '("My draft" "Corrected"))))))

(ert-deftest beeper-input-test-merged-target-lapsed-while-held ()
  "A hold that lapses while a draft holds the target chooses once it is gone.
A change meanwhile leaves the lapse timer running."
  (let ((beeper-input--target-hold 3))
    (beeper-input-test--with-merged "Evelyn Turner" nil
      (should (equal beeper-input--target other))
      (beeper-input-test--send-from-phone wa)
      (beeper-input-test--type "My draft")
      (let ((timer beeper-input--target-timer))
        (should (timerp timer))
        ;; A member changes while the draft holds the target.
        (beeper-input--on-chat-updated (beeper-store-chat wa) (beeper-store-chat wa))
        (should (equal beeper-input--target wa))
        (should (eq beeper-input--target-timer timer))
        (should (memq timer timer-list)))
      ;; The hold lapses while the draft holds the target.
      (beeper-test-wait (lambda () (null beeper-input--target-timer)))
      (should (equal beeper-input--target wa))
      ;; The draft deleted, the default member it is.
      (delete-region beeper-input--start (point-max))
      (beeper-test-wait (lambda () (equal beeper-input--target other)))
      (should (equal (beeper-input-test--target-line)
                     "WhatsApp • +1 555-010-0177")))))

(ert-deftest beeper-input-test-merged-target-from-loaded-history ()
  "With no previews, the newest messages loaded choose the target.
A draft restored on opening holds it only from then on: the target
chosen before then knew less."
  (dolist (draft '(nil "saved draft"))
    (beeper-input-test--with-merged-unopened
      ;; No previews: the merged chat's and its members' are gone.
      (dolist (chat (cons merged (beeper-store-member-chats merged)))
        (let ((copy (copy-sequence chat)))
          (setf (beeper-chat-preview copy) nil)
          (when (and draft (beeper-chat-merged-p copy))
            (setf (beeper-chat-draft copy) draft))
          (puthash (beeper-chat-id copy) copy beeper-store--chats)))
      ;; Nothing fetched brings them back.
      (cl-letf (((symbol-function 'beeper-store-refresh-chat) #'ignore))
        (with-current-buffer (beeper-chat-open id)
          ;; The default member before anything loaded.
          (should (equal (beeper-input-text) (or draft "")))
          (should (equal beeper-input--target wa))
          (beeper-test-wait #'beeper-chat-test--settled-p)
          (beeper-test-wait-idle)
          ;; Her latest message is on Signal.
          (should (equal beeper-input--target other))
          (should (equal (beeper-input-test--target-line) "Signal"))
          (should (equal (beeper-input-text) (or draft "")))
          (should (eq (and (beeper-input--target-held-p) t) (and draft t))))))))

(ert-deftest beeper-input-test-merged-target-from-listed-preview ()
  "The listed preview, under the merged chat's own ID, chooses the target.
Members fetched on their own bring no preview to match it."
  (beeper-input-test--with-merged-unopened
    (should (equal (beeper-msg-chat-id
                    (beeper-chat-preview (beeper-store-chat id)))
                   id))
    (should-not (cl-some #'beeper-chat-preview (beeper-store-member-chats merged)))
    ;; Nothing loads: the preview alone decides.
    (cl-letf (((symbol-function 'beeper-api-list-messages) #'ignore)
              ((symbol-function 'beeper-store-refresh-chat) #'ignore))
      (with-current-buffer (beeper-chat-open id)
        ;; Her latest message is on Signal, not the default WhatsApp.
        (should (equal beeper-input--target other))))))

(provide 'beeper-input-test)

;;; beeper-input-test.el ends here
