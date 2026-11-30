;;; beeper-harness-test.el --- Chat buffers against the real server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Some of the chat buffer tests of beeper-chat-test.el and
;; beeper-patch-features-test.el again, against the real Beeper Server
;; on the fake's world (test/beeper-harness.el): what arrives is
;; injected as Matrix events, and the server makes of it what it serves,
;; so these check beeper.el against the server's own reading rather than
;; the fake's.
;;
;; Run with `make harness-test'; anywhere else the tests skip.  Not part
;; of `make check'.

;;; Code:

(require 'ert)
(require 'beeper-harness)
(require 'beeper-chat-test)

(defmacro beeper-harness-test--with (&rest body)
  "Run BODY connected to a fresh harness on the fake's world."
  (declare (indent 0) (debug t))
  `(let ((beeper-chat--read-delay 0.1))
     (beeper-test-with-harness ()
       ,@body)))

(defun beeper-harness-test--msg (event-id)
  "Return the message of EVENT-ID in the current chat buffer, or nil."
  (cl-find event-id (beeper-chat-test--msgs)
           :key #'beeper-harness-event-id :test #'equal))

(defun beeper-harness-test--wait-id (event-id)
  "Wait until EVENT-ID is shown in the current chat buffer; return its ID."
  (beeper-test-wait (lambda () (beeper-harness-test--msg event-id)))
  (beeper-msg-id (beeper-harness-test--msg event-id)))

(defun beeper-harness-test--count (regexp)
  "Return how many times REGEXP matches in the current buffer."
  (save-excursion (goto-char (point-min)) (how-many regexp)))

(defun beeper-harness-test--unread (chat-id)
  "Return the unread count the store has for CHAT-ID."
  (beeper-chat-unread-count (beeper-store-chat chat-id)))

;;;; Unread

(ert-deftest beeper-harness-test-unread-new-messages ()
  "Messages that arrive count unread, and the chat opens at the first.
One \"New messages\" line goes above it, and stays the only one when
more arrive while the chat is open."
  (beeper-harness-test--with
    (let ((id (beeper-chat-test--titled "Eleanor Shaw")))
      (should (= (beeper-harness-test--unread id) 0))
      (let ((a (beeper-harness-receive id "Are you here yet?"))
            (b (beeper-harness-receive id "I am by the fountain")))
        (beeper-test-wait (lambda () (= (beeper-harness-test--unread id) 2)))
        (with-current-buffer (beeper-chat-test--open id)
          (let ((a-id (beeper-harness-test--wait-id a))
                (b-id (beeper-harness-test--wait-id b)))
            (should (equal (beeper-chat-test--id-at-point) a-id))
            (should (= (beeper-harness-test--count "New messages") 1))
            (should (string-match-p "New messages"
                                    (beeper-chat-test--node-text a-id)))
            (should-not (string-match-p "New messages"
                                        (beeper-chat-test--node-text b-id))))
          (let ((c (beeper-harness-receive id "Hello?")))
            (beeper-harness-test--wait-id c)
            (beeper-test-wait (lambda () (= (beeper-harness-test--unread id) 3)))
            (should (= (beeper-harness-test--count "New messages") 1))
            (should (beeper-chat-test--ordered-p))))))))

(ert-deftest beeper-harness-test-unread-read-elsewhere ()
  "Reading the chat on another device takes its unread count down."
  (beeper-harness-test--with
    (let* ((id (beeper-chat-test--titled "Eleanor Shaw"))
           (a (beeper-harness-receive id "Ping one"))
           (b (beeper-harness-receive id "Ping two")))
      (beeper-test-wait (lambda () (= (beeper-harness-test--unread id) 2)))
      (beeper-harness-read-by id (beeper-harness-self) a)
      (beeper-test-wait (lambda () (= (beeper-harness-test--unread id) 1)))
      (beeper-harness-read-by id (beeper-harness-self) b)
      (beeper-test-wait (lambda () (= (beeper-harness-test--unread id) 0))))))

;;;; Read receipts

(ert-deftest beeper-harness-test-read-through-receipt ()
  "An own message is read once a receipt is on it or on a later message.
The server gives another person's `seen' only to the newest message
they read."
  (beeper-harness-test--with
    (let* ((id (beeper-chat-test--titled "Eleanor Shaw"))
           (eleanor (beeper-harness-other id))
           (self (beeper-harness-self)))
      (with-current-buffer (beeper-chat-test--open id)
        ;; Sent from another device: unread until her receipt reaches
        ;; the second, when the first is read too, though nothing says
        ;; so of it.
        (let* ((a-event (beeper-harness-receive id "First" :sender self))
               (b-event (beeper-harness-receive id "Second" :sender self))
               (a (beeper-harness-test--wait-id a-event))
               (b (beeper-harness-test--wait-id b-event)))
          (beeper-test-wait-idle)
          (should-not (eq (beeper-chat-test--shown-status a) 'read))
          (should-not (eq (beeper-chat-test--shown-status b) 'read))
          (beeper-harness-read-by id eleanor b-event)
          (beeper-test-wait (lambda () (eq (beeper-chat-test--shown-status a) 'read)))
          (should-not (beeper-chat--readers-of (ewoc-data (gethash a beeper-chat--nodes))))
          (should (eq (beeper-chat-test--shown-status b) 'read))
          (should (equal (beeper-chat-test--status-words a)
                         "Read by Eleanor Shaw"))
          (should (equal (beeper-chat-test--status-words b)
                         "Read by Eleanor Shaw")))))))

;;;; Leaving and coming back

(ert-deftest beeper-harness-test-removed-and-added ()
  "Removed from a chat, the user can no longer write to it; added back, can."
  (beeper-harness-test--with
    (let ((id (beeper-chat-test--titled "Book club 📚")))
      (with-current-buffer (beeper-chat-test--open id)
        (should (string-suffix-p beeper-input-prompt (buffer-string)))
        (beeper-harness-remove-self id)
        (beeper-test-wait (lambda () (beeper-chat-exited-p (beeper-store-chat id))))
        ;; The input gives way to a notice, as for a read-only chat.
        (beeper-test-wait (lambda () (string-suffix-p "You are no longer in this chat.\n"
                                                      (buffer-string))))
        (goto-char (point-max))
        (should-error (insert "x") :type 'text-read-only)
        (should (equal (cadr (should-error (beeper-input-send) :type 'user-error))
                       "You are no longer in this chat"))
        (should (eq (beeper-root--chat-kind (beeper-store-chat id)) 'read-only))
        (beeper-harness-add-self id)
        (beeper-test-wait (lambda () (string-suffix-p beeper-input-prompt
                                                      (buffer-string))))
        (should-not (beeper-chat-exited-p (beeper-store-chat id)))))))

;;;; Order

(ert-deftest beeper-harness-test-sort-key-order ()
  "A chat keeps the server's order where timestamps disagree with it.
A bridge can stamp a message late, as the dummy bridge does."
  (beeper-harness-test--with
    (let* ((id (beeper-chat-test--titled "Eleanor Shaw"))
           (hour 3600)
           (late (beeper-harness-receive id "Stamped late" :time (+ (float-time) (* 2 hour))))
           (early (beeper-harness-receive id "Stamped early" :time (- (float-time) hour))))
      (with-current-buffer (beeper-chat-test--open id)
        (let ((late-id (beeper-harness-test--wait-id late))
              (early-id (beeper-harness-test--wait-id early)))
          (should (beeper-chat-test--ordered-p))
          (should (equal (last (beeper-chat-test--ids) 2) (list late-id early-id)))
          ;; The buffer's order is the server's.
          (let ((served (reverse (mapcar (lambda (m) (alist-get 'id m))
                                         (beeper-harness-messages id)))))
            (should (equal (seq-filter (lambda (i) (member i served))
                                       (beeper-chat-test--ids))
                           (seq-filter (lambda (i) (gethash i beeper-chat--nodes))
                                       served)))))
        ;; A live message, stamped now, still goes after them.
        (let ((now (beeper-harness-test--wait-id
                    (beeper-harness-receive id "After the late ones"))))
          (should (equal (car (last (beeper-chat-test--ids))) now))
          (should (beeper-chat-test--ordered-p)))))))

;;;; What else arrives

(ert-deftest beeper-harness-test-message-changes ()
  "A reply, a reaction, an edit and a deletion arrive in an open chat."
  (beeper-harness-test--with
    (let ((id (beeper-chat-test--titled "Eleanor Shaw")))
      (with-current-buffer (beeper-chat-test--open id)
        (let* ((a-event (beeper-harness-receive id "Coffee at ten?"))
               (a (beeper-harness-test--wait-id a-event))
               (b-event (beeper-harness-receive id "Or at half past ten"
                                                :reply-to a-event))
               (b (beeper-harness-test--wait-id b-event)))
          (beeper-test-wait (lambda () (string-match-p "↳" (beeper-chat-test--node-text b))))
          (beeper-harness-react id a-event "👍")
          (beeper-test-wait (lambda () (beeper-msg-reactions
                                        (ewoc-data (gethash a beeper-chat--nodes)))))
          (beeper-harness-edit id a-event "Coffee at eleven?")
          (beeper-test-wait (lambda () (string-match-p "at eleven"
                                                       (beeper-chat-test--node-text a))))
          (beeper-harness-delete id b-event)
          (beeper-test-wait
           (lambda () (let ((node (gethash b beeper-chat--nodes)))
                        (or (null node) (beeper-msg-deleted-p (ewoc-data node)))))))))))

(ert-deftest beeper-harness-test-typing ()
  "Who is typing shows under the history, and goes."
  (beeper-harness-test--with
    (let* ((id (beeper-chat-test--titled "Eleanor Shaw"))
           (eleanor (beeper-harness-other id)))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-harness-typing id eleanor)
        (beeper-test-wait (lambda () (string-match-p "Eleanor Shaw is typing…"
                                                     (buffer-string))))
        (beeper-harness-typing id)
        (beeper-test-wait (lambda () (not (string-match-p "typing…" (buffer-string)))))))))

(ert-deftest beeper-harness-test-message-request ()
  "A message request arrives as a new chat, marked as one."
  (beeper-harness-test--with
    (let ((id (beeper-harness-message-request
               (beeper-chat-account-id (beeper-store-chat
                                        (beeper-chat-test--titled "Eleanor Shaw")))
               :name "Wanderer" :text "Is the bike still for sale?")))
      (beeper-test-wait (lambda () (beeper-store-chat id)))
      (let ((chat (beeper-store-chat id)))
        (should (beeper-chat-request-p chat))
        (should (equal (beeper-chat-title chat) "Wanderer"))
        (should (= (beeper-chat-unread-count chat) 1))))))

(provide 'beeper-harness-test)

;;; beeper-harness-test.el ends here
