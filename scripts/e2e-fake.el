;;; e2e-fake.el --- Drive the writing flow end to end against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Usage:
;;   emacs -Q --batch -L . -L test -l scripts/init.el -l scripts/e2e-fake.el \
;;     -f beeper-e2e-run OUTDIR
;;
;; Starts the fake server (patched) in this Emacs, connects the client to
;; it over real HTTP and WebSocket, and goes through the writing flow
;; with the real keymaps: send, reply, edit, react, delete, forward, a
;; draft, and the failure paths (a server error, a failed send, sending
;; while disconnected).  Writes the chat buffer's text and the fake's
;; request log to OUTDIR and exits non-zero on the first failed check.

;;; Code:

(require 'beeper)
(require 'beeper-root)
(require 'beeper-chat)
(require 'beeper-input)
(require 'beeper-fake)

(defvar beeper-e2e--failures 0)

(defun beeper-e2e--run-idle-timers ()
  "Run the idle timers, as an idle interactive Emacs would.
Batch Emacs never becomes idle while waiting for process output."
  (dolist (timer (copy-sequence timer-idle-list))
    (when (memq timer timer-idle-list)
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))))

(defun beeper-e2e--wait (pred &optional seconds)
  "Wait up to SECONDS (default 5) for PRED; return its value."
  (let ((end (+ (float-time) (or seconds 5))) v)
    (while (and (not (setq v (funcall pred))) (< (float-time) end))
      (accept-process-output nil 0.02)
      (beeper-e2e--run-idle-timers))
    v))

(defun beeper-e2e--check (what ok)
  "Report check WHAT as passed if OK."
  (message "%s %s" (if ok "PASS" "FAIL") what)
  (unless ok (cl-incf beeper-e2e--failures)))

(defun beeper-e2e--keys (keys)
  "Type KEYS through the current buffer's keymaps."
  (execute-kbd-macro (kbd keys)))

(defun beeper-e2e--type (text)
  "Insert TEXT at the end of the input, as typing would."
  (goto-char (point-max))
  (execute-kbd-macro (vconcat text)))

(defun beeper-e2e--requests (method)
  "Return the fake's logged requests with METHOD."
  (seq-filter (lambda (r) (equal (plist-get r :method) method))
              (beeper-fake-requests)))

(defun beeper-e2e--buffer-has (buf regexp)
  "Return non-nil if BUF's history matches REGEXP."
  (with-current-buffer buf
    (save-excursion (goto-char (point-min)) (re-search-forward regexp nil t))))

(defun beeper-e2e--shown (text mark)
  "Return a regexp for message TEXT followed by MARK, a status or `edited'.
A status is looked up in `beeper-msg-status-symbols'."
  (concat (regexp-quote text) " "
          (regexp-quote (if (eq mark 'edited)
                            beeper-msg-edited-symbol
                          (alist-get mark beeper-msg-status-symbols)))))

(defun beeper-e2e--goto-msg (buf pred)
  "Move point in BUF to the last message satisfying PRED; return it."
  (with-current-buffer buf
    (goto-char beeper-chat--input-start)
    (let (found)
      (while (and (not found) (> (point) (point-min)))
        (backward-char)
        (let ((m (get-text-property (point) 'beeper-msg)))
          (when (and m (funcall pred m)) (setq found m))))
      (when found
        (goto-char (or (text-property-any (point-min) (point-max)
                                          'beeper-msg found)
                       (point))))
      found)))

(defun beeper-e2e-run ()
  "Run the flow; see the Commentary."
  (let* ((outdir (expand-file-name (pop command-line-args-left)))
         (port (beeper-fake-start :patched t))
         (beeper-profiles `(("fake" :url ,(beeper-fake-url)
                             :token ,beeper-fake-token :server-command nil)))
         (beeper-profile "fake")
         (beeper-chat-auto-mark-read nil)
         (beeper-input-send-typing nil))
    (ignore port)
    (make-directory outdir t)
    (beeper-store-connect)
    (beeper-e2e--check "connected and loaded"
                       (beeper-e2e--wait (lambda () (and (beeper-store-ready-p)
                                                         (null beeper-store-loading)))))
    (let* ((chat (seq-find (lambda (c) (string-match-p "Design" (beeper-chat-title c)))
                           (beeper-store-chats)))
           (other (seq-find (lambda (c) (and (eq (beeper-chat-type c) 'single)
                                             (not (beeper-chat-read-only-p c))
                                             (not (beeper-chat-request-p c))))
                            (beeper-store-chats)))
           (buf (beeper-chat-open (beeper-chat-id chat))))
      (beeper-e2e--wait (lambda () (with-current-buffer buf
                                     (and (> (buffer-size) 0)
                                          (not (eq (beeper-chat-history-state)
                                                   'loading))))))
      (set-buffer buf)
      (beeper-fake-clear-requests)

      ;; Send.
      (beeper-e2e--type "Hello **from** the e2e run")
      (beeper-e2e--keys "RET")
      (beeper-e2e--check "send: POST with the Markdown text"
                         (beeper-e2e--wait
                          (lambda () (seq-find
                                      (lambda (r) (equal (alist-get 'text (plist-get r :body))
                                                         "Hello **from** the e2e run"))
                                      (beeper-e2e--requests "POST")))))
      (beeper-e2e--check "send: echo appears and reaches sent"
                         (beeper-e2e--wait
                          (lambda () (beeper-e2e--buffer-has
                                      buf (beeper-e2e--shown "Hello from the e2e run" 'sent)))))
      (beeper-e2e--check "send: input cleared"
                         (string-empty-p (beeper-input-text)))

      ;; Reply to someone else's message.
      (let ((target (beeper-e2e--goto-msg buf (lambda (m) (and (not (beeper-msg-sender-p m))
                                                               (not (beeper-msg-hidden-p m))
                                                               (beeper-msg-text m))))))
        (beeper-e2e--keys "r")
        (beeper-e2e--type "A reply")
        (beeper-e2e--keys "RET")
        (beeper-e2e--check "reply: replyToMessageID sent"
                           (beeper-e2e--wait
                            (lambda () (seq-find
                                        (lambda (r) (equal (alist-get 'replyToMessageID
                                                                      (plist-get r :body))
                                                           (beeper-msg-id target)))
                                        (beeper-e2e--requests "POST"))))))
      (beeper-e2e--wait (lambda () (beeper-e2e--buffer-has buf (beeper-e2e--shown "A reply" 'sent))))

      ;; Edit the message just sent.
      (beeper-e2e--goto-msg buf (lambda (m) (and (beeper-msg-sender-p m)
                                                 (string-match-p "A reply"
                                                                 (or (beeper-msg-text m) "")))))
      (beeper-e2e--keys "e")
      (beeper-e2e--check "edit: input filled with the old text"
                         (equal (beeper-input-text) "A reply"))
      (goto-char (point-max))
      (beeper-e2e--type ", edited")
      (beeper-e2e--keys "RET")
      (beeper-e2e--check "edit: PUT and the new text shown"
                         (and (beeper-e2e--wait (lambda () (beeper-e2e--requests "PUT")))
                              (beeper-e2e--wait (lambda () (beeper-e2e--buffer-has
                                                            buf (beeper-e2e--shown "A reply, edited" 'edited))))))

      ;; React, then remove the reaction.
      (beeper-e2e--goto-msg buf (lambda (m) (string-match-p "e2e run" (or (beeper-msg-text m) ""))))
      (beeper-msg-react nil "👍")
      (beeper-e2e--check "react: POST reactions"
                         (beeper-e2e--wait
                          (lambda () (seq-find (lambda (r) (string-match-p "/reactions\\'"
                                                                           (plist-get r :path)))
                                               (beeper-e2e--requests "POST")))))
      (beeper-e2e--check "react: shown"
                         (beeper-e2e--wait (lambda () (beeper-e2e--buffer-has buf "^👍 1"))))
      (beeper-e2e--goto-msg buf (lambda (m) (string-match-p "e2e run" (or (beeper-msg-text m) ""))))
      (beeper-msg-react nil "👍")
      (beeper-e2e--check "unreact: DELETE reaction and gone"
                         (and (beeper-e2e--wait
                               (lambda () (seq-find (lambda (r) (string-match-p "/reactions/"
                                                                                (plist-get r :path)))
                                                    (beeper-e2e--requests "DELETE"))))
                              (beeper-e2e--wait (lambda () (not (beeper-e2e--buffer-has
                                                                 buf "^👍 1"))))))

      ;; Delete own message, declining first.
      (beeper-e2e--goto-msg buf (lambda (m) (string-match-p "edited" (or (beeper-msg-text m) ""))))
      (let ((n (length (beeper-e2e--requests "DELETE"))))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
          (beeper-e2e--keys "d"))
        (beeper-e2e--wait #'ignore 0.2)
        (beeper-e2e--check "delete declined: no request"
                           (= n (length (beeper-e2e--requests "DELETE"))))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
          (beeper-e2e--keys "d"))
        (beeper-e2e--check "delete: forEveryone=true"
                           (beeper-e2e--wait
                            (lambda () (seq-find (lambda (r) (equal (cdr (assoc "forEveryone"
                                                                                (plist-get r :query)))
                                                                    "true"))
                                                 (beeper-e2e--requests "DELETE"))))))

      ;; Forward a message to another chat.
      (beeper-e2e--goto-msg buf (lambda (m) (string-match-p "e2e run" (or (beeper-msg-text m) ""))))
      (beeper-msg-forward nil (beeper-chat-id other))
      (beeper-e2e--check "forward: POST to the other chat"
                         (beeper-e2e--wait
                          (lambda () (seq-find (lambda (r) (string-match-p
                                                            (regexp-quote (beeper-chat-id other))
                                                            (plist-get r :path)))
                                               (beeper-e2e--requests "POST")))))

      ;; Failure: the server refuses the send.
      (set-buffer buf)
      (beeper-fake-fail "POST" "/messages\\'" 500 "TOOL_EXECUTION_ERROR" "Bridge unavailable")
      (beeper-e2e--type "This one fails")
      (beeper-e2e--keys "RET")
      (beeper-e2e--wait #'ignore 0.5)
      (beeper-e2e--check "send failure: text kept"
                         (equal (beeper-input-text) "This one fails"))
      ;; Failure: the network reports a failed send.
      (beeper-fake-send-outcome 'failed)
      (beeper-e2e--keys "RET")
      (beeper-e2e--check "failed send: marked failed in the buffer"
                         (beeper-e2e--wait (lambda () (beeper-e2e--buffer-has
                                                       buf (beeper-e2e--shown "This one fails" 'failed)))))
      ;; Failure: disconnected.
      (beeper-e2e--type "Not while offline")
      (let ((n (length (beeper-e2e--requests "POST"))))
        (beeper-fake-drop-websockets)
        (beeper-e2e--wait (lambda () (not (beeper-store-ready-p))))
        (beeper-e2e--keys "RET")
        (beeper-e2e--check "offline: refused, no request, text kept"
                           (and (= n (length (beeper-e2e--requests "POST")))
                                (equal (beeper-input-text) "Not while offline"))))
      (beeper-e2e--check "reconnects"
                         (beeper-e2e--wait #'beeper-store-ready-p 15))

      ;; Draft written when leaving the buffer with unsent text.
      (beeper-fake-clear-requests)
      (kill-buffer buf)
      (beeper-e2e--check "draft: written on kill"
                         (beeper-e2e--wait
                          (lambda () (seq-find (lambda (r) (equal (let ((d (alist-get 'draft (plist-get r :body))))
                                                                    (and (listp d) (alist-get 'text d)))
                                                                  "Not while offline"))
                                               (beeper-e2e--requests "PATCH")))))
      (with-temp-file (expand-file-name "requests.txt" outdir)
        (dolist (r (beeper-fake-requests))
          (insert (format "%s %s %S\n" (plist-get r :method) (plist-get r :path)
                          (plist-get r :body))))))
    (beeper-store-disconnect)
    (beeper-fake-stop)
    (message "%d failed checks" beeper-e2e--failures)
    (kill-emacs (if (zerop beeper-e2e--failures) 0 1))))

;;; e2e-fake.el ends here
