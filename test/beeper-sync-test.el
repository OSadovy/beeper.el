;;; beeper-sync-test.el --- The store against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Connects the real API layer and store to test/beeper-fake.el:
;; initial load, live updates, a gap in seq, a dropped WebSocket and
;; changes to accounts.

;;; Code:

(require 'ert)
(require 'beeper-store)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defun beeper-sync-test--first-chat (pred)
  "Return the ID of a stored chat satisfying PRED."
  (beeper-chat-id (seq-find pred (sort (beeper-store-listed-chats) #'beeper-chat-order<))))

(defun beeper-sync-test--world-chat-count ()
  "Return the number of chats the fake's world file lists.
That is every chat but the members of merged chats."
  (with-temp-buffer
    (insert-file-contents
     (expand-file-name "fixtures/world.json"
                       (file-name-directory (locate-library "beeper-fake"))))
    (let* ((chats (alist-get 'chats (json-parse-buffer :object-type 'alist
                                                       :array-type 'list)))
           (members (mapcan (lambda (c) (copy-sequence
                                         (alist-get 'chatIDs (alist-get 'merge c))))
                            chats)))
      (cl-count-if-not (lambda (c) (member (alist-get 'id c) members)) chats))))

(ert-deftest beeper-sync-test-load ()
  (beeper-test-with-fake ()
    ;; The members of merged chats are fetched too, but not listed.
    (should (= (length (beeper-store-listed-chats))
               (beeper-sync-test--world-chat-count)))
    (should (cl-some #'beeper-chat-merged-into (beeper-store-chats)))
    (should (beeper-store-accounts))
    (should-not (beeper-store-patched-p))))

(ert-deftest beeper-sync-test-receive ()
  (beeper-test-with-fake ()
    (let* ((id (beeper-sync-test--first-chat
                (lambda (c) (and (beeper-chat-preview c)
                                 (not (beeper-chat-archived-p c))))))
           (before (beeper-chat-unread-count (beeper-store-chat id)))
           (received nil)
           (beeper-message-received-functions
            (list (lambda (msg _chat) (push msg received)))))
      (beeper-fake-receive id "Hello from the fake")
      (beeper-test-wait (lambda () received))
      (beeper-test-wait
       (lambda () (> (beeper-chat-unread-count (beeper-store-chat id))
                     before)))
      (should (string-match-p
               "Hello from the fake"
               (beeper-msg-text (beeper-chat-preview
                                 (beeper-store-chat id))))))))

(defun beeper-sync-test--chat-gets (id)
  "Return how many times the fake was asked for chat ID."
  (cl-count-if (lambda (r) (and (equal (plist-get r :method) "GET")
                                (equal (plist-get r :path)
                                       (concat "/v1/chats/" id))))
               (beeper-fake-requests)))

(defun beeper-sync-test--receive-checked (id &rest keys)
  "Receive a message in chat ID with KEYS, as `beeper-fake-receive' does.
Wait until it is the chat's preview and nothing is in flight, and
return the timer that checks the chat's activity, not yet run."
  (apply #'beeper-fake-receive id "Hello from the fake" keys)
  (beeper-test-wait
   (lambda () (let ((preview (beeper-chat-preview (beeper-store-chat id))))
                (and preview (string-match-p "Hello from the fake"
                                             (beeper-msg-text preview))))))
  (beeper-test-wait-idle)
  (car (gethash id beeper-store--activity-checks)))

(ert-deftest beeper-sync-test-receive-unannounced ()
  ;; A message with no chat.upserted after it, as in a chat a bridge
  ;; has just created: the chat is fetched once the check runs, and
  ;; moves to the top of the unpinned chats.
  (beeper-test-with-fake ()
    (let* ((beeper-store--activity-check-delay 60)
           (unpinned (lambda ()
                       (cl-remove-if #'beeper-chat-pinned-p
                                     (sort (beeper-store-listed-chats)
                                           #'beeper-chat-order<))))
           (id (beeper-chat-id
                (seq-find (lambda (c) (and (beeper-chat-preview c)
                                           (not (beeper-chat-archived-p c))
                                           (not (beeper-chat-muted-p c))))
                          (cdr (funcall unpinned)))))
           (before (beeper-chat-unread-count (beeper-store-chat id)))
           (timer (beeper-sync-test--receive-checked id :quiet t))
           (time (beeper-msg-time (beeper-chat-preview (beeper-store-chat id)))))
      (should timer)
      (should (= (beeper-chat-unread-count (beeper-store-chat id)) before))
      (should (< (beeper-chat-last-activity (beeper-store-chat id)) time))
      (beeper-test-run-timer timer)
      (beeper-test-wait
       (lambda () (> (beeper-chat-unread-count (beeper-store-chat id)) before)))
      (should (>= (beeper-chat-last-activity (beeper-store-chat id)) time))
      (should (eq (car (funcall unpinned)) (beeper-store-chat id))))))

(ert-deftest beeper-sync-test-receive-announced ()
  ;; With the usual chat.upserted, the check asks for nothing more.
  (beeper-test-with-fake ()
    (let* ((beeper-store--activity-check-delay 60)
           (id (beeper-sync-test--first-chat
                (lambda (c) (and (beeper-chat-preview c)
                                 (not (beeper-chat-archived-p c))))))
           timer)
      (beeper-fake-clear-requests)
      (setq timer (beeper-sync-test--receive-checked id))
      (should timer)
      (should (= (beeper-sync-test--chat-gets id) 1))
      (beeper-test-run-timer timer)
      (beeper-test-wait-idle)
      (should (= (beeper-sync-test--chat-gets id) 1)))))

(ert-deftest beeper-sync-test-gap-resyncs ()
  (beeper-test-with-fake ()
    (let* ((id (beeper-sync-test--first-chat (lambda (_) t)))
           (resynced nil))
      (cl-letf* ((orig (symbol-function 'beeper-store--resync))
                 ((symbol-function 'beeper-store--resync)
                  (lambda () (setq resynced t) (funcall orig))))
        (beeper-fake-skip-seq 3)
        (beeper-fake-update-chat id '((title . "Renamed in the gap")))
        (beeper-test-wait (lambda () resynced))
        (beeper-test-wait
         (lambda () (equal (beeper-chat-title (beeper-store-chat id))
                           "Renamed in the gap")))))))

(ert-deftest beeper-sync-test-reconnect ()
  (beeper-test-with-fake ()
    (beeper-test-reconnect)
    (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))
    ;; Live updates flow again on the new socket.
    (let ((id (beeper-sync-test--first-chat (lambda (_) t))))
      (beeper-fake-update-chat id '((title . "After reconnect")))
      (beeper-test-wait
       (lambda () (equal (beeper-chat-title (beeper-store-chat id))
                         "After reconnect"))))))

(defconst beeper-sync-test--whatsapp
  "local-whatsapp_ba_Kq3vT9mZpW2xLr8NfYc4HdJ7sBe"
  "The first WhatsApp account of the fake's world.")

(defconst beeper-sync-test--signal
  "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1"
  "The Signal account of the fake's world, which needs a reconnect.")

(defun beeper-sync-test--status (account-id)
  "Return the stored status of ACCOUNT-ID."
  (beeper-account-status (beeper-store-account account-id)))

(defun beeper-sync-test--account-fetches ()
  "Return how many times the fake was asked for the accounts."
  (cl-count-if (lambda (r) (equal (plist-get r :path) "/v1/accounts"))
               (beeper-fake-requests)))

(ert-deftest beeper-sync-test-account-state-pushed ()
  "A patched server says when an account changes; the store refetches."
  (beeper-test-with-fake (:patched t)
    (let* ((runs 0)
           (beeper-store-accounts-hook (list (lambda () (cl-incf runs)))))
      ;; The patch tells, so the usual slow pace stands, with Signal in
      ;; trouble.
      (should (= (beeper-store--account-poll-delay)
                 beeper-account-poll-interval))
      (beeper-fake-set-account-status beeper-sync-test--whatsapp
                                      "disconnected" "Phone offline")
      (beeper-test-wait
       (lambda () (equal (beeper-sync-test--status beeper-sync-test--whatsapp)
                         "disconnected"))
       3)
      (should (> runs 0))
      (should (equal (beeper-account-status-text
                      (beeper-store-account beeper-sync-test--whatsapp))
                     "Phone offline"))
      (should (equal (mapcar #'beeper-account-id
                             (beeper-store-troubled-accounts))
                     (list beeper-sync-test--whatsapp
                           beeper-sync-test--signal)))
      ;; Both recover at once: one refetch brings both.
      (beeper-test-wait-idle)
      (let ((before (beeper-sync-test--account-fetches)))
        (beeper-fake-set-account-status beeper-sync-test--whatsapp "connected")
        (beeper-fake-set-account-status beeper-sync-test--signal "connected")
        (beeper-test-wait (lambda () (null (beeper-store-troubled-accounts))) 3)
        (beeper-test-wait-idle)
        (should (= (beeper-sync-test--account-fetches) (1+ before)))))))

(ert-deftest beeper-sync-test-account-state-polled-on-stock ()
  "A stock server tells nothing; while an account is in trouble it is asked often."
  (let ((beeper-account-trouble-poll-interval 0.3))
    (beeper-test-with-fake ()
      ;; Signal needs a reconnect in the fake's world.
      (should (= (beeper-store--account-poll-delay) 0.3))
      (beeper-fake-set-account-status beeper-sync-test--whatsapp "disconnected")
      (beeper-test-wait
       (lambda () (equal (beeper-sync-test--status beeper-sync-test--whatsapp)
                         "disconnected"))
       3)
      (beeper-fake-set-account-status beeper-sync-test--whatsapp "connected")
      (beeper-fake-set-account-status beeper-sync-test--signal "connected")
      (beeper-test-wait (lambda () (null (beeper-store-troubled-accounts))) 3)
      ;; All working again: back to the usual pace.
      (should (= (beeper-store--account-poll-delay) beeper-account-poll-interval))
      (should (< (- beeper-account-poll-interval 2)
                 (float-time (time-subtract
                              (timer--time beeper-store--account-timer) nil)))))))

(ert-deftest beeper-sync-test-account-added-pushed ()
  "A new login reaches a patched client without asking."
  (beeper-test-with-fake (:patched t)
    (let ((before (length (beeper-store-accounts))))
      (beeper-test-wait-idle)
      ;; As a login completing elsewhere: the fake adds the account and
      ;; tells, and nothing here asks for it.
      (beeper-fake-add-account
       '((accountID . "local-dummy_ba_new") (loginID . "ba_new")
         (bridge (id . "local-dummy") (type . "dummy") (provider . "local"))
         (network . "Dummy Bridge")
         (user (id . "ba_new") (fullName . "New") (isSelf . t))
         (status . "connected")))
      (beeper-test-wait (lambda () (= (length (beeper-store-accounts)) (1+ before)))
                        3))))

(provide 'beeper-sync-test)

;;; beeper-sync-test.el ends here
