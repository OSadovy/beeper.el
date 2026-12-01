;;; beeper-store-test.el --- Tests for beeper-store  -*- lexical-binding: t; -*-

;;; Commentary:

;; Event handling and loading with the API calls stubbed.  The network
;; path itself is exercised against the fake server in
;; beeper-sync-test.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-store)

(defun beeper-store-test--chat (id &rest fields)
  "Return a chat with ID and extra JSON FIELDS (an alist)."
  (beeper-api-chat (append `((id . ,id) (accountID . "acc") (title . ,id)
                             (lastActivity . "2026-01-01T00:00:00Z"))
                           (car fields))))

(defun beeper-store-test--msg (id sort &optional chat-id &rest fields)
  "Return a message ID with sort key SORT in CHAT-ID, by default \"c\".
FIELDS, JSON fields, go over the ones given here."
  (beeper-api-msg (append fields
                          `((id . ,id) (chatID . ,(or chat-id "c")) (sortKey . ,sort)
                            (senderID . "@other:x")
                            (timestamp . "2026-01-01T00:00:00Z")))))

(defun beeper-store-test--ago (seconds)
  "Return the JSON field of a timestamp SECONDS ago."
  `(timestamp . ,(format-time-string "%FT%T.000Z" (- (float-time) seconds) t)))

(defmacro beeper-store-test--with-store (&rest body)
  "Run BODY with an empty store, cleaning up afterwards.
Chats and messages are not fetched unless BODY stubs
`beeper-api-get-chat' or `beeper-api-get-message' itself."
  (declare (indent 0))
  `(let ((beeper-chat-updated-functions nil)
         (beeper-message-received-functions nil)
         (beeper-store-message-functions nil)
         (beeper-connection-state-functions nil))
     (beeper-store-disconnect)
     (unwind-protect
         (cl-letf (((symbol-function 'beeper-api-get-chat) #'ignore)
                   ((symbol-function 'beeper-api-get-message) #'ignore))
           ,@body)
       (beeper-store-disconnect))))

(defmacro beeper-store-test--with-requests (bindings &rest body)
  "Run BODY with each (VAR FUNCTION) of BINDINGS keeping FUNCTION's calls.
VAR is bound to their argument lists, newest first."
  (declare (indent 1))
  `(let ,(mapcar #'car bindings)
     (cl-letf ,(mapcar (lambda (binding)
                         `((symbol-function ',(cadr binding))
                           (lambda (&rest args) (push args ,(car binding)))))
                       bindings)
       ,@body)))

(defun beeper-store-test--answer (call how value)
  "Answer CALL, a request's argument list, by calling its HOW with VALUE.
HOW is :then or :else."
  (funcall (cadr (memq how call)) value))

(defmacro beeper-store-test--with-received (received &rest body)
  "Run BODY with the new messages told in RECEIVED, newest first.
Each is (MSG-ID . CHAT-ID)."
  (declare (indent 1))
  `(let ((,received nil))
     (add-hook 'beeper-message-received-functions
               (lambda (msg chat)
                 (push (cons (beeper-msg-id msg) (and chat (beeper-chat-id chat)))
                       ,received)))
     ,@body))

(ert-deftest beeper-store-test-refresh-after-stale-404 ()
  "A 404 to a fetch crossed by an event for the chat fetches it again.
A merged chat just made is fetched at once; the server may answer 404
before it has the room, while chat.upserted for it is on its way."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((fetches beeper-api-get-chat))
      (let ((not-found (beeper-api-error--make :kind 'http :status 404
                                               :code "NOT_FOUND")))
        ;; The fetch goes out; chat.upserted arrives before its answer.
        (beeper-store-refresh-chat "m")
        (beeper-store-refresh-chat "m")
        (should (= (length fetches) 1))
        (beeper-store-test--answer (pop fetches) :else not-found)
        ;; The 404 is older than the event: the chat is fetched again.
        (should (equal (mapcar #'car fetches) '("m")))
        (beeper-store-test--answer (pop fetches) :then (beeper-store-test--chat "m"))
        (should (beeper-store-chat "m"))
        ;; Nor does a stale 404 remove a chat stored.
        (beeper-store-refresh-chat "m")
        (beeper-store-refresh-chat "m")
        (beeper-store-test--answer (pop fetches) :else not-found)
        (should (beeper-store-chat "m"))
        (should (equal (mapcar #'car fetches) '("m")))
        ;; A 404 with nothing asked for meanwhile removes it.
        (beeper-store-test--answer (pop fetches) :else not-found)
        (should-not (beeper-store-chat "m"))
        (should-not fetches)))))

(ert-deftest beeper-store-test-refresh-after-removal ()
  "A fetch answered after its chat was removed does not bring it back.
A merged chat just unmerged is fetched at once; the server may answer
with it before it leaves the room, while chat.deleted is on its way."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((fetches beeper-api-get-chat))
      (let ((not-found (beeper-api-error--make :kind 'http :status 404
                                               :code "NOT_FOUND")))
        (beeper-store-put-chat (beeper-store-test--chat "m"))
        ;; The fetch goes out; chat.deleted arrives before its answer.
        (beeper-store-refresh-chat "m")
        (beeper-store-remove-chat "m")
        (beeper-store-test--answer (pop fetches) :then (beeper-store-test--chat "m"))
        (should-not (beeper-store-chat "m"))
        ;; Even with another asked for before the removal.
        (beeper-store-refresh-chat "m")
        (beeper-store-refresh-chat "m")
        (beeper-store-remove-chat "m")
        (beeper-store-test--answer (pop fetches) :then (beeper-store-test--chat "m"))
        (should-not (beeper-store-chat "m"))
        (should-not fetches)
        ;; One asked for after the removal goes out at once, and its
        ;; answer counts, not the older one's.
        (beeper-store-refresh-chat "m")
        (beeper-store-remove-chat "m")
        (beeper-store-refresh-chat "m")
        (should (equal (mapcar #'car fetches) '("m" "m")))
        (let ((new (pop fetches)) (old (pop fetches)))
          (beeper-store-test--answer new :then (beeper-store-test--chat "m"))
          (should (beeper-store-chat "m"))
          (beeper-store-test--answer old :else not-found)
          (should (beeper-store-chat "m")))
        (should-not fetches)
        (should (zerop (hash-table-count beeper-store--chat-fetches)))))))

(ert-deftest beeper-store-test-load-leaves-fetched-chat ()
  "A load does not remove a chat it did not list while it is being fetched.
Removing it would drop the fetch; its answer settles whether it is gone."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((pending beeper-api-list-chats)
                                       (fetches beeper-api-get-chat))
      (beeper-store-put-chat (beeper-store-test--chat "a"))
      (beeper-store-put-chat (beeper-store-test--chat "z"))
      (beeper-store--load-chats beeper-store--generation)
      ;; chat.upserted for a comes during the load; its fetch is out.
      (beeper-store-refresh-chat "a")
      (beeper-store-test--answer (pop pending) :then (list :items nil :has-more nil))
      (should-not (beeper-store-chat "z"))
      (should (beeper-store-chat "a"))
      (beeper-store-test--answer (pop fetches) :then
                                 (beeper-store-test--chat "a" '((unreadCount . 2))))
      (should (= (beeper-chat-unread-count (beeper-store-chat "a")) 2)))))

(ert-deftest beeper-store-test-refresh-keeps-preview ()
  "A chat fetched without a preview keeps the one it had."
  (beeper-store-test--with-store
    (beeper-store-put-chat
     (beeper-store-test--chat "c" `((preview . ((id . "m1") (sortKey . "5")
                                                (text . "hi"))))))
    (beeper-store-put-chat (beeper-store-test--chat "c" '((unreadCount . 2))))
    (should (equal (beeper-msg-id (beeper-chat-preview (beeper-store-chat "c")))
                   "m1"))))

(ert-deftest beeper-store-test-new-message-becomes-preview ()
  (beeper-store-test--with-store
    (beeper-store-test--with-received received
      (beeper-store-put-chat
       (beeper-store-test--chat "c" `((preview . ((id . "m1") (sortKey . "5"))))))
      (beeper-store--handle-messages "c" (list (beeper-store-test--msg "m2" "6")))
      (should (equal (beeper-msg-id (beeper-chat-preview (beeper-store-chat "c")))
                     "m2"))
      ;; An update to an older message is not a new message.
      (beeper-store--handle-messages "c" (list (beeper-store-test--msg "m1" "5")))
      (should (equal received '(("m2" . "c")))))))

(defun beeper-store-test--preview-id (chat-id)
  "Return the ID of CHAT-ID's preview."
  (beeper-msg-id (beeper-chat-preview (beeper-store-chat chat-id))))

(ert-deftest beeper-store-test-bare-preview-filled ()
  "A listed preview with no text is fetched in full, a reaction with its
message.  Once: listed again, the full copy stays.  An answer for a
preview no longer shown is dropped."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((pending beeper-api-get-message))
      (cl-flet ((bare (id) (beeper-store-test--chat
                            "c" `((preview . ((id . ,id) (sortKey . "6"))))))
                (answer (msg)
                  (beeper-store-test--answer (pop pending) :then msg)))
        (setq beeper-connection-state 'ready)
        (beeper-store-put-chat (bare "r"))
        (should (equal (mapcar #'cadr pending) '("r")))
        (answer (beeper-store-test--msg "r" "6" nil '(type . "REACTION")
                                        '(isHidden . t) '(linkedMessageID . "m")))
        (should (equal (mapcar #'cadr pending) '("m")))
        (answer (beeper-store-test--msg "m" "5" nil '(text . "hi")
                                        '(reactions ((participantID . "@other:x")
                                                     (reactionKey . "👍")
                                                     (emoji . t)))))
        (let ((preview (beeper-chat-preview (beeper-store-chat "c"))))
          (should (equal (beeper-msg-type preview) "REACTION"))
          (should (equal (beeper-msg-id (beeper-msg-linked preview)) "m")))
        (beeper-store-put-chat (bare "r"))
        (should (beeper-msg-linked (beeper-chat-preview (beeper-store-chat "c"))))
        (should-not pending)
        ;; After a resync it is fetched again, as it may have changed;
        ;; the full copy shows meanwhile.
        (clrhash beeper-store--preview-fills)
        (beeper-store-put-chat (bare "r"))
        (should (beeper-msg-linked (beeper-chat-preview (beeper-store-chat "c"))))
        (should (equal (mapcar #'cadr pending) '("r")))
        (setq pending nil)
        ;; A newer message came before the answer.
        (beeper-store-put-chat (bare "p"))
        (beeper-store--handle-messages
         "c" (list (beeper-store-test--msg "t" "7" nil '(text . "new"))))
        (answer (beeper-store-test--msg "p" "6" nil '(type . "IMAGE")))
        (should (equal (beeper-store-test--preview-id "c") "t"))))))

(ert-deftest beeper-store-test-reaction-preview-follows-its-message ()
  "A reaction preview follows the message it is to.
An edit to that message shows, and so does its deletion; a reaction
taken back, which arrives as a deletion of the message's event ID,
gives way to the newest message shown."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((targets beeper-api-get-message)
                                       (pages beeper-api-list-messages))
      (cl-flet ((target (&rest fields)
                  (apply #'beeper-store-test--msg "m" "5" nil fields)))
        (setq beeper-connection-state 'ready)
        (beeper-store-put-chat (beeper-store-test--chat "c"))
        (let ((r (beeper-store-test--msg "r" "6" nil '(type . "REACTION")
                                         '(isHidden . t) '(senderID . "me")
                                         '(linkedMessageID . "m"))))
          (setf (beeper-msg-linked r) (target '(text . "hi")))
          (beeper-store--set-preview "c" r))
        (setq targets nil)
        (let ((mine '(reactions ((participantID . "me") (reactionKey . "👍")
                                 (emoji . t)))))
          (beeper-store--handle-messages "c" (list (target '(text . "hello") mine))))
        (should (equal (beeper-msg-text (beeper-msg-linked
                                         (beeper-chat-preview (beeper-store-chat "c"))))
                       "hello"))
        ;; A change the preview does not show stores nothing.
        (let ((chat (beeper-store-chat "c")))
          (beeper-store--handle-messages
           "c" (list (target '(text . "hello") '(seen (u2 . "2026-01-01T00:00:00Z"))
                             '(reactions ((participantID . "me") (reactionKey . "👍")
                                          (emoji . t))))))
          (should (eq (beeper-store-chat "c") chat)))
        (beeper-store--handle-event
         beeper-store--generation
         '(:type "message.deleted" :chat-id "c" :ids ("m")))
        (should (beeper-msg-deleted-p (beeper-msg-linked
                                       (beeper-chat-preview (beeper-store-chat "c")))))
        (should-not targets)
        (beeper-store--handle-event
         beeper-store--generation
         '(:type "message.deleted" :chat-id "c" :ids ("$event-of-m")))
        (should (equal (mapcar #'cadr targets) '("m")))
        (beeper-store-test--answer (pop targets) :then (target '(text . "hello")))
        (should (beeper-msg-deleted-p (beeper-chat-preview (beeper-store-chat "c"))))
        (beeper-store-test--answer
         (pop pages) :then
         (list :items (list (beeper-store-test--msg "q" "4" nil '(text . "older")))))
        (should (equal (beeper-store-test--preview-id "c") "q"))))))

(ert-deftest beeper-store-test-edited-preview ()
  "An edit to the preview's message shows in it; one to another does not."
  (beeper-store-test--with-store
    (beeper-store-put-chat
     (beeper-store-test--chat "c" '((preview . ((id . "m2") (sortKey . "6")
                                                (text . "hi"))))))
    (beeper-store--handle-messages
     "c" (list (beeper-store-test--msg "m1" "5" nil '(text . "older"))))
    (should (equal (beeper-msg-text (beeper-chat-preview (beeper-store-chat "c")))
                   "hi"))
    (beeper-store--handle-messages
     "c" (list (beeper-store-test--msg "m2" "6" nil '(text . "hello"))))
    (should (equal (beeper-msg-text (beeper-chat-preview (beeper-store-chat "c")))
                   "hello"))
    ;; A change the chat list does not show, as a read mark's, stores
    ;; nothing: that would end the wait for the mark.
    (let ((chat (beeper-store-chat "c")))
      (beeper-store--handle-messages
       "c" (list (beeper-store-test--msg "m2" "6" nil '(text . "hello")
                                         '(isUnread . :false))))
      (should (eq (beeper-store-chat "c") chat)))))

(ert-deftest beeper-store-test-deleted-preview ()
  "A deleted preview gives way to the newest message still shown.
The server keeps the deleted message, flagged; the chat is fetched
again, as its activity goes back too.  Deleted outright, the preview
goes the same way; an answer after a newer message is dropped."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((fetches beeper-api-get-chat)
                                       (pending beeper-api-list-messages))
      (cl-flet ((answer (&rest items)
                  (beeper-store-test--answer (pop pending) :then (list :items items))))
        (setq beeper-connection-state 'ready)
        (beeper-store-put-chat
         (beeper-store-test--chat "c" '((preview . ((id . "m3") (sortKey . "7")
                                                    (text . "hi"))))))
        (beeper-store--handle-messages
         "c" (list (beeper-store-test--msg "m3" "7" nil '(isDeleted . t))))
        ;; Shown as deleted until the answer.
        (should (beeper-msg-deleted-p
                 (beeper-chat-preview (beeper-store-chat "c"))))
        (should (equal (mapcar #'car pending) '("c")))
        (answer (beeper-store-test--msg "m3" "7" nil '(isDeleted . t))
                (beeper-store-test--msg "m2" "6" nil '(isHidden . t))
                (beeper-store-test--msg "m1" "5"))
        (should (equal (beeper-store-test--preview-id "c") "m1"))
        (should (equal (mapcar #'car fetches) '("c")))
        ;; Deleted outright.
        (beeper-store--handle-event
         beeper-store--generation
         '(:type "message.deleted" :chat-id "c" :ids ("m1")))
        (should (beeper-msg-deleted-p
                 (beeper-chat-preview (beeper-store-chat "c"))))
        ;; A new message comes before the answer, which is dropped.
        (beeper-store--handle-messages "c" (list (beeper-store-test--msg "m4" "8")))
        (answer (beeper-store-test--msg "m0" "4"))
        (should (equal (beeper-store-test--preview-id "c") "m4"))
        (should (equal (mapcar #'car fetches) '("c")))))))

(ert-deftest beeper-store-test-deleted-merged-preview ()
  "A member's deleted message leaves its merged chat's preview too.
Another member's message of the same ID does not."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((pending beeper-api-list-messages))
      (setq beeper-connection-state 'ready)
      (beeper-store-put-chat (beeper-store-test--member "a" "M"))
      (beeper-store-put-chat
       (beeper-store-test--later (beeper-store-test--member "b" "M")))
      ;; As listed: the newest member's message under the merged ID.
      (beeper-store-put-chat
       (beeper-store-test--merged
        "M" '("a" "b") '((preview . ((id . "m9") (chatID . "M") (sortKey . "9"))))))
      (beeper-store--handle-event
       beeper-store--generation
       '(:type "message.deleted" :chat-id "a" :ids ("m9")))
      (should-not pending)
      (beeper-store--handle-event
       beeper-store--generation
       '(:type "message.deleted" :chat-id "b" :ids ("m9")))
      (should (beeper-msg-deleted-p
               (beeper-chat-preview (beeper-store-chat "M"))))
      (should (equal (mapcar #'car pending) '("M")))
      (beeper-store-test--answer (pop pending) :then
                                 (list :items (list (beeper-store-test--msg "a1" "3" "a"))))
      (should (equal (beeper-store-test--preview-id "M") "a1")))))

(ert-deftest beeper-store-test-no-baseline-after-connect ()
  "Without a baseline, a message sent after connecting is new; an older one not."
  (beeper-store-test--with-store
    (beeper-store-test--with-received received
      (setq beeper-store--connected-at (- (float-time) 60))
      (beeper-store-put-chat (beeper-store-test--chat "c"))
      ;; A reaction to a message from before the connection.
      (beeper-store--handle-messages
       "c" (list (beeper-store-test--msg "old" "3" "c" (beeper-store-test--ago 3600))))
      (should-not received)
      (beeper-store-put-chat (beeper-store-test--chat "d"))
      (beeper-store--handle-messages
       "d" (list (beeper-store-test--msg "new" "4" "d" (beeper-store-test--ago 0))))
      (should (equal received '(("new" . "d")))))))

(ert-deftest beeper-store-test-unknown-chat-held-until-fetched ()
  "A new message in a chat not yet stored waits for the chat's fetch."
  (beeper-store-test--with-store
    (beeper-store-test--with-received received
      (beeper-store-test--with-requests ((fetches beeper-api-get-chat))
        (setq beeper-store--connected-at (- (float-time) 60))
        (beeper-store--handle-messages
         "n" (list (beeper-store-test--msg "m1" "7" "n" (beeper-store-test--ago 0))))
        (should-not received)
        (should (equal (mapcar #'car fetches) '("n")))
        (beeper-store-test--answer (car fetches) :then (beeper-store-test--chat "n"))
        (should (equal received '(("m1" . "n"))))
        (should (equal (beeper-msg-id (beeper-chat-preview (beeper-store-chat "n")))
                       "m1"))
        ;; Delivered once only.
        (beeper-store-put-chat (beeper-store-test--chat "n" '((unreadCount . 1))))
        (should (= (length received) 1))))))

(ert-deftest beeper-store-test-unknown-chat-held-with-timeout ()
  "Messages held for a chat that never arrives are dropped."
  (beeper-store-test--with-store
    (beeper-store-test--with-received received
      (setq beeper-store--connected-at (- (float-time) 60))
      (setq beeper-store--hold-seconds 0.05)
      (beeper-store--handle-messages
       "n" (list (beeper-store-test--msg "m1" "7" "n" (beeper-store-test--ago 0))))
      (let ((end (+ (float-time) 2)))
        (while (and (> (hash-table-count beeper-store--held) 0)
                    (< (float-time) end))
          (accept-process-output nil 0.02)))
      (should (= (hash-table-count beeper-store--held) 0))
      (setq beeper-store--hold-seconds 30)
      (beeper-store-put-chat (beeper-store-test--chat "n"))
      (should-not received))))

(ert-deftest beeper-store-test-ready-after-login ()
  (beeper-store-test--with-store
    (cl-letf (((symbol-function 'beeper-store--resync) #'ignore))
      (let ((gen beeper-store--generation))
        (beeper-store--handle-event
         gen '(:type "app.state.updated" :seq 1
                     :app-state ((state . "needs-login"))))
        (should (eq beeper-connection-state 'needs-login))
        (beeper-store--handle-event gen '(:type "subscriptions.updated"))
        (should (eq beeper-connection-state 'needs-login))
        (beeper-store--handle-event
         gen '(:type "app.state.updated" :seq 2 :app-state ((state . "ready"))))
        (should (eq beeper-connection-state 'ready))))))

(ert-deftest beeper-store-test-gap-resyncs-and-applies ()
  (beeper-store-test--with-store
    (let ((resyncs 0) seen)
      (add-hook 'beeper-store-message-functions
                (lambda (_chat kind data) (push (cons kind data) seen)))
      (cl-letf (((symbol-function 'beeper-store--resync)
                 (lambda () (cl-incf resyncs))))
        (let ((gen beeper-store--generation))
          (beeper-store--handle-event gen '(:type "chat.deleted" :seq 1
                                                  :chat-id "x"))
          (beeper-store--handle-event gen '(:type "message.deleted" :seq 3
                                                  :chat-id "c" :ids ("m")))
          (should (= resyncs 1))
          (should (equal seen '((delete "m"))))
          (should (= beeper-store--seq 3)))))))

(ert-deftest beeper-store-test-load-keeps-chats-stored-meanwhile ()
  "A chat stored by an event during a reload is not removed by it."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((pending beeper-api-list-chats))
      (beeper-store-put-chat (beeper-store-test--chat "a"))
      (beeper-store-put-chat (beeper-store-test--chat "b"))
      (beeper-store--load-chats beeper-store--generation)
      ;; A second request while one runs is queued, not started.
      (beeper-store--load-chats beeper-store--generation)
      (should (= (length pending) 1))
      ;; "b" moves to the top while the load runs.
      (beeper-store-put-chat (beeper-store-test--chat "b" '((unreadCount . 1))))
      (beeper-store-test--answer (pop pending) :then
                                 (list :items (list (beeper-store-test--chat "a"))
                                       :has-more nil))
      (should (beeper-store-chat "b"))
      ;; The queued load runs now and removes what is gone.
      (should (= (length pending) 1))
      (beeper-store-test--answer (pop pending) :then
                                 (list :items (list (beeper-store-test--chat "a"))
                                       :has-more nil))
      (should-not (beeper-store-chat "b"))
      (should-not beeper-store-loading))))

(ert-deftest beeper-store-test-ws-open-error-reconnects ()
  (beeper-store-test--with-store
    (let (scheduled)
      (cl-letf (((symbol-function 'beeper-api-ws-open)
                 (lambda (&rest _) (error "Connection refused")))
                ((symbol-function 'beeper-store--schedule-reconnect)
                 (lambda (gen) (push gen scheduled)))
                ((symbol-function 'message) #'ignore))
        (beeper-store--open-ws beeper-store--generation)
        (should (eq beeper-connection-state 'reconnecting))
        (should (equal scheduled (list beeper-store--generation)))))))

(ert-deftest beeper-store-test-typing ()
  (beeper-store-test--with-store
    (let ((gen beeper-store--generation) calls)
      (add-hook 'beeper-typing-functions
                (lambda (chat ids) (push (cons chat ids) calls)))
      (beeper-store--handle-event gen '(:type "chat.typing" :chat-id "c"
                                              :participant-id "@p:x" :typing t
                                              :duration-ms 60000))
      (should (equal (beeper-store-typing "c") '("@p:x")))
      ;; A message from the typist clears it.
      (beeper-store-put-chat
       (beeper-store-test--chat "c" `((preview . ((id . "m1") (sortKey . "1"))))))
      (beeper-store--handle-messages
       "c" (list (beeper-api-msg '((id . "m2") (chatID . "c") (sortKey . "2")
                                   (senderID . "@p:x")))))
      (should-not (beeper-store-typing "c"))
      (should (equal (car calls) '("c"))))))

;;;; Merged chats

(defun beeper-store-test--merged (id members &rest fields)
  "Return a merged chat ID over MEMBERS, with extra JSON FIELDS."
  (beeper-store-test--chat
   id (append `((merge . ((chatIDs . ,(vconcat members))))) (car fields))))

(defun beeper-store-test--member (id merged &rest fields)
  "Return member chat ID of MERGED, with extra JSON FIELDS."
  (beeper-store-test--chat
   id (append `((mergedIntoChatID . ,merged)) (car fields))))

(defun beeper-store-test--run-merged-refreshes ()
  "Run the pending merged chat refetches now; return their count."
  (let (timers)
    (maphash (lambda (_ timer) (push timer timers))
             beeper-store--merged-refreshes)
    (dolist (timer timers)
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))
    (length timers)))

(ert-deftest beeper-store-test-merged-index-from-merged-chat ()
  "The merged chat's member list alone makes its members known."
  (beeper-store-test--with-store
    (beeper-store-put-chat (beeper-store-test--chat "a"))
    (should (beeper-store-listed-p (beeper-store-chat "a")))
    (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
    (should (equal (beeper-chat-id (beeper-store-merged-chat-of "a")) "M"))
    ;; "b" is not on this device, but it is still no listed chat.
    (should (equal (beeper-chat-id (beeper-store-merged-chat-of "b")) "M"))
    (should-not (beeper-store-listed-p (beeper-store-chat "a")))
    (should (beeper-store-listed-p (beeper-store-chat "M")))
    (should-not (beeper-store-merged-chat-of "M"))
    (should (equal (mapcar #'beeper-chat-id
                           (beeper-store-member-chats (beeper-store-chat "M")))
                   '("a")))))

(ert-deftest beeper-store-test-merged-index-from-member ()
  "A member's own `mergedIntoChatID' is enough, before the merged chat."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((fetches beeper-api-get-chat))
      (beeper-store-put-chat (beeper-store-test--member "b" "M"))
      (should-not (beeper-store-listed-p (beeper-store-chat "b")))
      ;; The merged chat is not stored yet.
      (should-not (beeper-store-merged-chat-of "b"))
      ;; A new member brings its merged chat in.
      (should (= (beeper-store-test--run-merged-refreshes) 1))
      (should (equal (mapcar #'car fetches) '("M")))
      (beeper-store-put-chat (beeper-store-test--merged "M" '("a")))
      (should (equal (beeper-chat-id (beeper-store-merged-chat-of "b")) "M"))
      (beeper-store-put-chat (beeper-store-test--member "a" "M"))
      ;; The merged chat's own order first, then the one it does not list.
      (should (equal (mapcar #'beeper-chat-id
                             (beeper-store-member-chats (beeper-store-chat "M")))
                     '("a" "b"))))))

(ert-deftest beeper-store-test-chat-accounts ()
  "A chat appears under its account; a merged chat under its members'."
  (beeper-store-test--with-store
    (let ((chat (lambda (id account &rest fields)
                  (beeper-api-chat (append fields `((id . ,id)
                                                    (accountID . ,account)
                                                    (title . ,id)))))))
      (beeper-store-put-chat (funcall chat "t1" "tg"))
      (should (equal (beeper-store-chat-accounts (beeper-store-chat "t1"))
                     '("tg")))
      (beeper-store-put-chat
       (funcall chat "M" "beeper" '(merge (chatIDs . ["a" "b" "c"]))))
      (dolist (member '(("a" . "wa") ("b" . "tg") ("c" . "wa")))
        (beeper-store-put-chat
         (funcall chat (car member) (cdr member) '(mergedIntoChatID . "M"))))
      (should (equal (beeper-store-chat-accounts (beeper-store-chat "M"))
                     '("wa" "tg"))))))

(ert-deftest beeper-store-test-merged-index-updated ()
  "Put and remove keep the index right, and refetch members that left.
Members are refetched whether stored or not, as the chat list leaves
them out."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((fetches beeper-api-get-chat))
      (cl-flet ((fetched () (sort (mapcar #'car fetches) #'string<)))
        (beeper-store-put-chat (beeper-store-test--chat "a"))
        (beeper-store-put-chat (beeper-store-test--chat "b"))
        (beeper-store-put-chat (beeper-store-test--chat "c"))
        ;; "d" and "e" are not stored.
        (beeper-store-put-chat
         (beeper-store-test--merged "M" '("a" "b" "c" "d" "e")))
        (should-not fetches)
        ;; "c" and "d" leave the merged chat: they are listed again and
        ;; refetched.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b" "e")))
        (should (beeper-store-listed-p (beeper-store-chat "c")))
        (should-not (beeper-store-merged-id-of "d"))
        (should (equal (fetched) '("c" "d")))
        ;; "b" says itself that it is a member; the merged chat going away
        ;; does not change that, until "b" is refetched.
        (beeper-store-put-chat (beeper-store-test--member "b" "M"))
        (beeper-store-test--run-merged-refreshes)
        (setq fetches nil)
        (beeper-store-remove-chat "M")
        (should (beeper-store-listed-p (beeper-store-chat "a")))
        (should-not (beeper-store-listed-p (beeper-store-chat "b")))
        (should-not (beeper-store-merged-chat-of "b"))
        (should (equal (fetched) '("a" "b" "e")))
        (beeper-store-put-chat (beeper-store-test--chat "b"))
        (should (beeper-store-listed-p (beeper-store-chat "b")))
        ;; A removed member that its merged chat still lists stays known.
        (beeper-store-put-chat (beeper-store-test--merged "N" '("a")))
        (beeper-store-put-chat (beeper-store-test--member "a" "N"))
        (beeper-store-remove-chat "a")
        (should (equal (gethash "a" beeper-store--merged-of) "N"))
        (should-not (beeper-store-member-chats (beeper-store-chat "N")))))))

(ert-deftest beeper-store-test-merged-member-removed-refetches ()
  "A member gone refetches its merged chat, whose row sums what is left."
  (beeper-store-test--with-store
    (let (fetched)
      (cl-letf (((symbol-function 'beeper-api-get-chat)
                 (lambda (id &rest args)
                   (push id fetched)
                   (funcall (plist-get args :then)
                            (beeper-store-test--merged "M" '("a" "b"))))))
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (beeper-store-put-chat (beeper-store-test--member "a" "M"))
        (beeper-store-put-chat (beeper-store-test--member "b" "M"))
        (beeper-store-test--run-merged-refreshes)
        (setq fetched nil)
        (beeper-store-remove-chat "b")
        (should (= (beeper-store-test--run-merged-refreshes) 1))
        (should (equal fetched '("M")))
        ;; Still a member as far as the merged chat says: never listed.
        (should (equal (beeper-chat-id (beeper-store-merged-chat-of "b")) "M"))
        (should (equal (mapcar #'beeper-chat-id
                               (beeper-store-member-chats (beeper-store-chat "M")))
                       '("a")))
        ;; A chat that is no member refetches nothing.
        (cl-letf (((symbol-function 'beeper-api-get-chat) #'ignore))
          (beeper-store-put-chat (beeper-store-test--chat "x"))
          (beeper-store-remove-chat "x")
          (should (= (beeper-store-test--run-merged-refreshes) 0)))))))

(ert-deftest beeper-store-test-merged-marked-unread ()
  "A merged chat is marked unread when a stored member is, not by its own flag."
  (beeper-store-test--with-store
    (let (updates)
      (add-hook 'beeper-chat-updated-functions
                (lambda (_old new) (when new (push (beeper-chat-id new) updates))))
      ;; No member on this device: the merged chat's own flag stands.
      (beeper-store-put-chat
       (beeper-store-test--merged "M" '("a" "b") '((isMarkedUnread . t))))
      (should (beeper-chat-marked-unread-p (beeper-store-chat "M")))
      ;; With members stored, only theirs count.
      (beeper-store-put-chat (beeper-store-test--member "a" "M"))
      (beeper-store-put-chat
       (beeper-store-test--merged "M" '("a" "b") '((isMarkedUnread . t))))
      (should-not (beeper-chat-marked-unread-p (beeper-store-chat "M")))
      (beeper-store-put-chat
       (beeper-store-test--member "b" "M" '((isMarkedUnread . t))))
      (setq updates nil)
      ;; The refetched merged chat is the same on the server, but it
      ;; now shows the member's flag, and the change is announced.
      (beeper-store-put-chat
       (beeper-store-test--merged "M" '("a" "b") '((isMarkedUnread . t))))
      (should (beeper-chat-marked-unread-p (beeper-store-chat "M")))
      (should (equal updates '("M"))))))

(ert-deftest beeper-store-test-merged-refetched-once-per-burst ()
  "Live messages and updates in members refetch the merged chat once."
  (beeper-store-test--with-store
    (let (fetched (fetches 0))
      (setq beeper-store--connected-at (- (float-time) 60))
      (cl-letf (((symbol-function 'beeper-api-get-chat)
                 (lambda (id &rest args)
                   (push id fetched)
                   (funcall (plist-get args :then)
                            (beeper-store-test--merged
                             "M" '("a" "b") `((unreadCount . ,(cl-incf fetches))))))))
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (beeper-store-put-chat (beeper-store-test--member "a" "M"))
        (beeper-store-put-chat (beeper-store-test--member "b" "M"))
        (beeper-store-test--run-merged-refreshes)
        (setq fetched nil)
        (beeper-store--handle-messages
         "a" (list (beeper-store-test--msg "m1" "5" "a" (beeper-store-test--ago 20))))
        (beeper-store--handle-messages
         "b" (list (beeper-store-test--msg "m2" "3" "b" (beeper-store-test--ago 10))))
        (beeper-store-put-chat (beeper-store-test--member
                                "a" "M" '((unreadCount . 1))))
        ;; An older message in another member is no new preview.
        (beeper-store--handle-messages
         "b" (list (beeper-store-test--msg "m3" "4" "b" (beeper-store-test--ago 30))))
        (should-not fetched)
        (should (= (beeper-store-test--run-merged-refreshes) 1))
        (should (equal fetched '("M")))
        (should (= (beeper-chat-unread-count (beeper-store-chat "M")) 2))
        ;; The merged chat's preview is its newest member message, kept
        ;; over the refetch, which brings none.
        (should (equal (beeper-msg-id (beeper-chat-preview (beeper-store-chat "M")))
                       "m2"))
        ;; A chat that is no member refetches nothing.
        (beeper-store-put-chat (beeper-store-test--chat "x"))
        (beeper-store--handle-messages
         "x" (list (beeper-store-test--msg "m4" "9" "x" (beeper-store-test--ago 0))))
        (should (= (beeper-store-test--run-merged-refreshes) 0))))))

(ert-deftest beeper-store-test-merged-events-routed ()
  "Member message, deletion and typing events reach the merged chat too."
  (beeper-store-test--with-store
    (let ((beeper-typing-functions nil) seen typing)
      (add-hook 'beeper-store-message-functions
                (lambda (chat kind data)
                  (push (list chat kind (if (eq kind 'upsert)
                                            (mapcar #'beeper-msg-id data)
                                          data))
                        seen)))
      (add-hook 'beeper-typing-functions
                (lambda (chat ids) (push (cons chat (sort ids #'string<)) typing)))
      (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
      (beeper-store-put-chat (beeper-store-test--chat "x"))
      (beeper-store--handle-messages
       "a" (list (beeper-store-test--msg "m1" "5" "a")))
      (beeper-store--handle-event
       beeper-store--generation
       '(:type "message.deleted" :chat-id "b" :ids ("m2")))
      (beeper-store--handle-messages
       "x" (list (beeper-store-test--msg "m3" "5" "x")))
      ;; The messages keep their member's chat ID.
      (should (equal (nreverse seen)
                     '(("a" upsert ("m1")) ("M" upsert ("m1"))
                       ("b" delete ("m2")) ("M" delete ("m2"))
                       ("x" upsert ("m3")))))
      ;; Typing: the merged chat has everyone typing in any member.
      (setq typing nil)
      (beeper-store--set-typing "a" "@p1:x" t 60000)
      (beeper-store--set-typing "b" "@p2:x" t 60000)
      (beeper-store--set-typing "x" "@p3:x" t 60000)
      (should (equal (nreverse typing)
                     '(("a" "@p1:x") ("M" "@p1:x")
                       ("b" "@p2:x") ("M" "@p1:x" "@p2:x")
                       ("x" "@p3:x"))))
      (should (equal (sort (beeper-store-typing "M") #'string<)
                     '("@p1:x" "@p2:x")))
      (should (equal (beeper-store-typing "a") '("@p1:x")))
      (setq typing nil)
      (beeper-store--clear-typing "a" "@p1:x")
      (beeper-store--clear-typing "b" "@p2:x")
      (beeper-store--clear-typing "x" "@p3:x")
      (should (equal (nreverse typing)
                     '(("a") ("M" "@p2:x") ("b") ("M") ("x"))))
      (should-not (beeper-store-typing "M")))))

(ert-deftest beeper-store-test-load-keeps-members ()
  "A reload keeps members of a merged chat it lists, as the list never has them.
It fetches them again, as they may have changed unseen meanwhile, but
not those already fetched during the load."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((pending beeper-api-list-chats)
                                       (fetches beeper-api-get-chat))
      (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
      (beeper-store-put-chat (beeper-store-test--member "a" "M"))
      (beeper-store-put-chat (beeper-store-test--member "b" "M"))
      (beeper-store-put-chat (beeper-store-test--chat "z"))
      (beeper-store--load-chats beeper-store--generation)
      ;; Member b arrives during the load: it is current.
      (beeper-store-put-chat (beeper-store-test--member "b" "M"))
      (beeper-store-test--answer
       (pop pending) :then
       (list :items (list (beeper-store-test--merged "M" '("a" "b"))) :has-more nil))
      (should (beeper-store-chat "a"))
      (should-not (beeper-store-chat "z"))
      (should (equal (mapcar #'car fetches) '("a")))
      ;; Its new state, missed while disconnected, replaces the old.
      (beeper-store-test--answer (pop fetches) :then
                                 (beeper-store-test--member "a" "M" '((unreadCount . 3))))
      (should (= (beeper-chat-unread-count (beeper-store-chat "a")) 3))
      ;; Once the merged chat is gone, so is its member.
      (beeper-store--load-chats beeper-store--generation)
      (beeper-store-test--answer (pop pending) :then (list :items nil :has-more nil))
      (should-not (beeper-store-chat "M"))
      (should-not (beeper-store-chat "a")))))

(ert-deftest beeper-store-test-merged-fetches-members ()
  "A merged chat stored fetches its members not stored, once a connection."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((fetches beeper-api-get-chat))
      (cl-flet ((fetched () (mapcar #'car fetches)))
        ;; Not connected: nothing is fetched.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (should-not fetches)
        (setq beeper-connection-state 'ready)
        (beeper-store-put-chat (beeper-store-test--chat "a"))
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        ;; Only the member not stored.
        (should (equal (fetched) '("b")))
        ;; Its fetch still out, or answered with nothing: not again.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (remhash "b" beeper-store--chat-fetches)
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (should (equal (fetched) '("b")))
        ;; A member joining is fetched; so is one asked before, AGAIN.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b" "c")))
        (should (equal (fetched) '("c" "b")))
        (remhash "c" beeper-store--chat-fetches)
        (beeper-store-fetch-members (beeper-store-chat "M") t)
        (should (equal (fetched) '("c" "b" "c" "b")))
        ;; A fetch still out is not asked for again.
        (beeper-store-fetch-members (beeper-store-chat "M") t)
        (should (equal (fetched) '("c" "b" "c" "b")))
        ;; While connecting, as the chat list loads, too.
        (clrhash beeper-store--chat-fetches)
        (clrhash beeper-store--members-asked)
        (setq beeper-connection-state 'connecting)
        (beeper-store-put-chat (beeper-store-test--merged "N" '("d")))
        (should (equal (car (fetched)) "d"))
        ;; Reconnecting asks again.
        (setq fetches nil)
        (beeper-store-disconnect)
        (setq beeper-connection-state 'ready)
        (beeper-store-put-chat (beeper-store-test--merged "M" '("b")))
        (should (equal (fetched) '("b")))))))

(ert-deftest beeper-store-test-merged-member-own-record-wins ()
  "A member's own `mergedIntoChatID' wins over another merged chat's list."
  (beeper-store-test--with-store
    (beeper-store-put-chat (beeper-store-test--member "a" "M2"))
    (beeper-store-put-chat (beeper-store-test--merged "M1" '("a")))
    (should (equal (beeper-store-merged-id-of "a") "M2"))
    ;; Its own record changing moves it.
    (beeper-store-put-chat (beeper-store-test--member "a" "M1"))
    (should (equal (beeper-store-merged-id-of "a") "M1"))))

(defun beeper-store-test--later (chat)
  "Return CHAT with its last activity a day later."
  (setf (beeper-chat-last-activity chat) (+ (beeper-chat-last-activity chat) 86400))
  chat)

(ert-deftest beeper-store-test-merged-preview-member ()
  "The merged chat's preview is told as its member's message.
The chat list names no member in it: it gives the merged chat's ID."
  (beeper-store-test--with-store
    (let ((listed `((preview . ((id . "m9") (chatID . "M") (accountID . "matrix")
                                (sortKey . "9")
                                (timestamp . "2026-01-02T00:00:00Z"))))))
      (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b") listed))
      ;; No member here: none can be told.
      (should-not (beeper-store-merged-preview (beeper-store-chat "M")))
      ;; The member with the latest activity, first of equals.
      (beeper-store-put-chat (beeper-store-test--member "a" "M"))
      (beeper-store-put-chat (beeper-store-test--member "b" "M"))
      (let ((msg (beeper-store-merged-preview (beeper-store-chat "M"))))
        (should (equal (beeper-msg-chat-id msg) "a"))
        (should (equal (beeper-msg-account-id msg) "acc"))
        (should (equal (beeper-msg-id msg) "m9"))
        ;; The stored preview is left as it is.
        (should (equal (beeper-msg-chat-id
                        (beeper-chat-preview (beeper-store-chat "M")))
                       "M")))
      (beeper-store-put-chat
       (beeper-store-test--later (beeper-store-test--member "b" "M")))
      (should (equal (beeper-msg-chat-id
                      (beeper-store-merged-preview (beeper-store-chat "M")))
                     "b"))
      ;; A member whose own preview is that message, whatever its activity.
      (beeper-store-put-chat
       (beeper-store-test--member
        "a" "M" '((preview . ((id . "m9") (chatID . "a") (sortKey . "9"))))))
      (should (equal (beeper-msg-chat-id
                      (beeper-store-merged-preview (beeper-store-chat "M")))
                     "a"))
      ;; A new member message names its member itself.
      (beeper-store--set-merged-preview
       "b" (beeper-api-msg '((id . "n1") (chatID . "b") (sortKey . "10")
                             (timestamp . "2026-01-03T00:00:00Z"))))
      (let ((chat (beeper-store-chat "M")))
        (should (eq (beeper-store-merged-preview chat) (beeper-chat-preview chat))))
      ;; Unless that member is not here.
      (beeper-store-remove-chat "b")
      (should-not (beeper-store-merged-preview (beeper-store-chat "M"))))))

(ert-deftest beeper-store-test-merged-preview-of-removed-member ()
  "A member that leaves takes its message from the merged chat's preview.
The merged chat's refetch brings no preview to replace it."
  (beeper-store-test--with-store
    (beeper-store-put-chat (beeper-store-test--member "a" "M"))
    (beeper-store-put-chat
     (beeper-store-test--later (beeper-store-test--member "b" "M")))
    ;; As listed: the newest member's message under the merged chat's ID.
    (beeper-store-put-chat
     (beeper-store-test--merged
      "M" '("a" "b")
      '((preview . ((id . "m9") (chatID . "M") (sortKey . "9")
                    (timestamp . "2026-01-02T00:00:00Z"))))))
    ;; A refetch with the same members keeps it.
    (beeper-store-put-chat (beeper-store-test--merged "M" '("b" "a")))
    (should (beeper-chat-preview (beeper-store-chat "M")))
    ;; "a" leaves: the preview was "b"'s, and stays.
    (beeper-store-put-chat (beeper-store-test--merged "M" '("b")))
    (should (equal (beeper-msg-id (beeper-chat-preview (beeper-store-chat "M")))
                   "m9"))
    ;; "b" leaves: its message is no longer the merged chat's.
    (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "c")))
    (should-not (beeper-chat-preview (beeper-store-chat "M")))
    ;; So with a new member message naming its member.
    (beeper-store--set-merged-preview "a" (beeper-store-test--msg "n1" "10" "a"))
    (beeper-store-put-chat (beeper-store-test--merged "M" '("c")))
    (should-not (beeper-chat-preview (beeper-store-chat "M")))))

(ert-deftest beeper-store-test-merged-preview-fetched ()
  "A merged chat stored with no preview fetches its newest message.
One fetch per chat runs at a time, and one asked for meanwhile follows
it; an answer with no message is not asked again until the members
change; an answer from an older connection is dropped."
  (beeper-store-test--with-store
    (beeper-store-test--with-requests ((pending beeper-api-list-messages))
      (cl-flet ((answer (how value)
                  (beeper-store-test--answer (pop pending) how value)))
        ;; Not connected: nothing is fetched.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (should-not pending)
        (setq beeper-connection-state 'ready)
        (beeper-store-put-chat (beeper-store-test--member "a" "M"))
        (beeper-store-put-chat (beeper-store-test--member "b" "M"))
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a" "b")))
        (should (equal (mapcar #'car pending) '("M")))
        ;; Stored again while it runs, with fewer members: the answer
        ;; may be stale, so one more fetch follows it.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a")))
        (should (= (length pending) 1))
        (answer :then (list :items (list (beeper-store-test--msg "b1" "5" "b"))))
        (should-not (beeper-chat-preview (beeper-store-chat "M")))
        (should (equal (mapcar #'car pending) '("M")))
        ;; The newest message, naming its member, is the preview.
        (answer :then (list :items (list (beeper-store-test--msg "a2" "4" "a")
                                         (beeper-store-test--msg "a1" "3" "a"))))
        (let ((chat (beeper-store-chat "M")))
          (should (equal (beeper-msg-id (beeper-chat-preview chat)) "a2"))
          (should (equal (beeper-msg-chat-id (beeper-store-merged-preview chat)) "a")))
        ;; Kept by a copy with no preview: nothing is fetched.
        (beeper-store-put-chat (beeper-store-test--merged "M" '("a")))
        (should-not pending)
        ;; No messages: not asked again until the members change.
        (beeper-store-put-chat (beeper-store-test--merged "N" '("c")))
        (answer :then (list :items nil))
        (should-not (beeper-chat-preview (beeper-store-chat "N")))
        (beeper-store-put-chat (beeper-store-test--merged "N" '("c")))
        (should-not pending)
        (beeper-store-put-chat (beeper-store-test--merged "N" '("c" "d")))
        (should (equal (mapcar #'car pending) '("N")))
        ;; An answer for an older connection is dropped.
        (let ((late (pop pending)))
          (beeper-store-disconnect)
          (setq beeper-connection-state 'ready)
          (beeper-store-put-chat (beeper-store-test--merged "N" '("c" "d")))
          (should (equal (mapcar #'car pending) '("N")))
          (beeper-store-test--answer late :then
                                     (list :items (list (beeper-store-test--msg "c1" "1" "c"))))
          (should-not (beeper-chat-preview (beeper-store-chat "N"))))
        ;; A failed fetch is asked again the next time.
        (answer :else 'error)
        (beeper-store-put-chat (beeper-store-test--merged "N" '("c" "d")))
        (should (equal (mapcar #'car pending) '("N")))))))

(ert-deftest beeper-store-test-members-changed ()
  "Members changed when the merged chat lists another set, in any order."
  (let ((m1 (beeper-store-test--merged "M" '("a" "b")))
        (m2 (beeper-store-test--merged "M" '("b" "a")))
        (m3 (beeper-store-test--merged "M" '("a" "c")))
        (plain (beeper-store-test--chat "a")))
    (should-not (beeper-store-members-changed-p m1 m2))
    (should (beeper-store-members-changed-p m1 m3))
    (should (beeper-store-members-changed-p nil m1))
    (should (beeper-store-members-changed-p m1 nil))
    (should (beeper-store-members-changed-p m1 plain))
    (should-not (beeper-store-members-changed-p nil plain))
    (should-not (beeper-store-members-changed-p plain plain))))

(ert-deftest beeper-store-test-other-person ()
  "The other person is the first participant not the user and not gone."
  (beeper-store-test--with-store
    (setq beeper-store--accounts
          (list (beeper-api--account
                 '((accountID . "acc") (network . "WhatsApp")
                   (user (id . "@own:x"))))))
    (let ((chat (lambda (&rest people)
                  (beeper-store-test--chat
                   "d" `((type . "single")
                         (participants (items . ,(vconcat people))))))))
      (should (equal (beeper-user-id
                      (beeper-store-other-person
                       (funcall chat '((id . "@me") (isSelf . t))
                                '((id . "@own:x"))
                                '((id . "@gone") (hasExited . t))
                                '((id . "@ann")) '((id . "@bob")))))
                     "@ann"))
      (should-not (beeper-store-other-person
                   (funcall chat '((id . "@me") (isSelf . t))
                            '((id . "@gone") (hasExited . t))))))))

;;;; Marks the user just made

(ert-deftest beeper-store-test-expect-unread-mark ()
  "A stale copy does not undo an unread mark until the server has it."
  (beeper-store-test--with-store
    (let ((stale (beeper-store-test--chat "c" '((isMarkedUnread . :json-false))))
          changes)
      (add-hook 'beeper-chat-updated-functions
                (lambda (_old new)
                  (when new (push (beeper-chat-marked-unread-p new) changes))))
      (beeper-store-put-chat stale)
      ;; The answer of a stock server: the chat as it was.
      (beeper-store--expect-mark stale t)
      (beeper-store-put-chat stale)
      (should (beeper-chat-marked-unread-p (beeper-store-chat "c")))
      (should (equal changes '(t nil)))
      ;; The copy fetched on the event before the save: still stale.
      (beeper-store-put-chat (beeper-store-test--chat "c" '((isMarkedUnread . :json-false))))
      (should (beeper-chat-marked-unread-p (beeper-store-chat "c")))
      (should (= (length changes) 2))
      ;; The server has it now; a later change elsewhere shows.
      (beeper-store-put-chat (beeper-store-test--chat "c" '((isMarkedUnread . t))))
      (should-not (gethash "c" beeper-store--expected))
      (beeper-store-put-chat (beeper-store-test--chat "c" '((isMarkedUnread . :json-false))))
      (should-not (beeper-chat-marked-unread-p (beeper-store-chat "c"))))))

(ert-deftest beeper-store-test-expect-mark-past-new-preview ()
  "A new preview meanwhile does not count as the server having the mark.
The store's own copy shows the mark only because the store gave it."
  (beeper-store-test--with-store
    (let ((stale (beeper-store-test--chat "c" '((isMarkedUnread . :json-false)))))
      (beeper-store-put-chat stale)
      (beeper-store--expect-mark stale t)
      (beeper-store-put-chat stale)
      (beeper-store--set-preview "c" (beeper-store-test--msg "m1" "5"))
      (beeper-store-put-chat stale)
      (should (beeper-chat-marked-unread-p (beeper-store-chat "c"))))))

(ert-deftest beeper-store-test-expect-read ()
  "After a read through the latest message, stale copies show it read
until their read position moves."
  (beeper-store-test--with-store
    (let ((stale (beeper-store-test--chat
                  "c" '((isMarkedUnread . t) (unreadCount . 4)
                        (unreadMentionsCount . 1) (lastReadMessageSortKey . "10")))))
      (beeper-store-put-chat stale)
      (beeper-store--expect-mark stale nil t)
      (beeper-store-put-chat stale)
      (let ((chat (beeper-store-chat "c")))
        (should-not (beeper-chat-marked-unread-p chat))
        (should (= (beeper-chat-unread-count chat) 0))
        (should (= (beeper-chat-unread-mentions chat) 0))
        ;; The raw JSON stays the server's.
        (should (= (alist-get 'unreadCount (beeper-chat-raw chat)) 4)))
      ;; The receipt is saved: the server's counts count, here a new
      ;; message; the mark is still the stale one.
      (beeper-store-put-chat (beeper-store-test--chat
                              "c" '((isMarkedUnread . t) (unreadCount . 1)
                                    (lastReadMessageSortKey . "14"))))
      (should (= (beeper-chat-unread-count (beeper-store-chat "c")) 1))
      (should-not (beeper-chat-marked-unread-p (beeper-store-chat "c")))
      (should (equal (gethash "c" beeper-store--expected)
                     (list :marked-unread nil
                           :until (plist-get (gethash "c" beeper-store--expected) :until))))
      ;; Read through an older message: the counts are the server's.
      (beeper-store-put-chat stale)
      (beeper-store--expect-mark stale nil)
      (beeper-store-put-chat stale)
      (should (= (beeper-chat-unread-count (beeper-store-chat "c")) 4)))))

(ert-deftest beeper-store-test-expect-expires ()
  "A mark stops outweighing copies after `beeper-store-expect-seconds'."
  (beeper-store-test--with-store
    (let ((beeper-store-expect-seconds 0.05)
          (stale (beeper-store-test--chat "c")))
      (beeper-store--expect-mark stale t)
      (beeper-store-put-chat stale)
      (should (beeper-chat-marked-unread-p (beeper-store-chat "c")))
      (sleep-for 0.1)
      (beeper-store-put-chat stale)
      (should-not (beeper-chat-marked-unread-p (beeper-store-chat "c")))
      (should-not (gethash "c" beeper-store--expected)))))

(ert-deftest beeper-store-test-expect-not-when-patched ()
  "A patched server has its answers stored as they are."
  (beeper-store-test--with-store
    (let ((chat (beeper-store-test--chat "c")))
      (setq beeper-store--capabilities (list :patched t))
      (beeper-store--expect-mark chat t)
      (beeper-store-put-chat chat)
      (should-not (beeper-chat-marked-unread-p (beeper-store-chat "c")))
      (should-not (gethash "c" beeper-store--expected)))))

(defmacro beeper-store-test--with-answers (answers &rest body)
  "Run BODY with a connection open, keeping each request's answer.
ANSWERS, a symbol, is bound to a list of (PATH . THEN), newest first;
THEN takes the response body, a string.  The connection, and any
opened in BODY, is gone afterwards."
  (declare (indent 1))
  `(let ((beeper-profiles '(("t" :url "http://127.0.0.1:9" :token "x")))
         (beeper-profile "t")
         (beeper-api--connection nil)
         (,answers nil))
     (cl-letf (((symbol-function 'plz)
                (lambda (_method url &rest keys)
                  (push (cons (url-filename (url-generic-parse-url url))
                              (plist-get keys :then))
                        ,answers)
                  nil)))
       (beeper-api-open-connection)
       ,@body)))

(ert-deftest beeper-store-test-mark-read ()
  "Marking read through the latest message stores a read chat at once."
  (beeper-store-test--with-store
    (beeper-store-test--with-answers answers
      (let ((json '((id . "c") (accountID . "acc") (unreadCount . 3)
                    (lastReadMessageSortKey . "1")))
            stored)
        (beeper-store-put-chat
         (beeper-store-test--chat
          "c" `((unreadCount . 3) (lastReadMessageSortKey . "1")
                (preview . ((id . "m1") (sortKey . "5"))))))
        (beeper-store-mark-read "c" :message-id "m1"
                                :then (lambda (chat) (setq stored chat)))
        (should (equal (caar answers) "/v1/chats/c/read"))
        ;; A stock server's answer: the chat as it was.
        (funcall (cdar answers) (json-serialize json))
        (should (eq stored (beeper-store-chat "c")))
        (should (= (beeper-chat-unread-count stored) 0))))))

(ert-deftest beeper-store-test-mark-from-closed-connection ()
  "An answer to a mark made on a closed connection does not enter the store.
Its ELSE learns that the connection closed, even once a new one is ready."
  (beeper-store-test--with-store
    (beeper-store-test--with-answers answers
      (let (failure)
        (beeper-store-mark-unread "c"
                                  :then (lambda (_) (ert-fail "Answered"))
                                  :else (lambda (err) (setq failure err)))
        (beeper-store-disconnect)
        (beeper-api-open-connection)
        (beeper-store--set-state 'ready)
        (funcall (cdar answers)
                 (json-serialize '((id . "c") (accountID . "acc")
                                   (isMarkedUnread . t))))
        (should-not (beeper-store-chat "c"))
        (should-not (gethash "c" beeper-store--expected))
        (should (beeper-api-error-closed-p failure))))))

(ert-deftest beeper-store-test-wait-reads-target ()
  "While the server starts, each probe reads its target file again.
The connection keeps its profile; the port comes once the server
writes it."
  (beeper-store-test--with-store
    (let* ((file (make-temp-file "beeper-target" nil ".json"))
           (beeper-profiles `(("t" :target-file ,file)))
           (beeper-profile "t")
           (beeper-api--connection nil)
           (beeper-api--target-cache nil)
           (probed nil))
      (delete-file file)
      (unwind-protect
          (cl-letf (((symbol-function 'beeper-api-info)
                     (lambda (&rest keys)
                       (push (beeper-api-base-url) probed)
                       (funcall (plist-get keys :else) nil)))
                    ((symbol-function 'beeper-api-server-running-p)
                     (lambda () t))
                    ((symbol-function 'run-at-time) #'ignore))
            (beeper-api-open-connection)
            (beeper-store--wait-for-server beeper-store--generation 2 nil)
            (with-temp-file file (insert (json-serialize '((port . 1111)))))
            (setq beeper-profile "other")
            (beeper-store--wait-for-server beeper-store--generation 1 nil)
            (should (equal probed '("http://127.0.0.1:1111"
                                    "http://127.0.0.1:23373")))
            (should (equal (beeper-api-profile-name) "t")))
        (ignore-errors (delete-file file))))))

;;;; Accounts

(defun beeper-store-test--account (id status)
  "Return an account ID with STATUS."
  (beeper-api--account `((accountID . ,id) (network . ,(upcase id))
                         (status . ,status))))

(ert-deftest beeper-store-test-account-notes ()
  "Only an account that is not working has a note; disabled is no trouble."
  (pcase-dolist (`(,status ,note ,trouble)
                 '(("connected" nil nil) ("connecting" nil nil)
                   ("backfilling" nil nil) (nil nil nil)
                   ("disconnected" "disconnected" t)
                   ("reconnect_required" "reconnect required" t)
                   ("connection_required" "not logged in" t)
                   ("attention_required" "needs attention" t)
                   ("disabled" "disabled" nil)
                   ("new_kind_of_state" "new kind of state" t)))
    (let ((account (beeper-store-test--account "a" status)))
      (should (equal (beeper-store-account-note account) note))
      (should (eq (and (beeper-store-account-trouble-p account) t) trouble))))
  (should-not (beeper-store-account-note nil)))

(ert-deftest beeper-store-test-refresh-schedules-next-poll ()
  "A check of the accounts that fails still sets the next."
  (beeper-store-test--with-store
    (let ((beeper-store-accounts-hook nil)
          (ran nil))
      (cl-letf (((symbol-function 'beeper-api-accounts)
                 (cl-function (lambda (&key else &allow-other-keys)
                                (funcall else 'failed))))
                ((symbol-function 'beeper-api-labels) #'ignore))
        (add-hook 'beeper-store-accounts-hook (lambda () (setq ran t)))
        (beeper-store-refresh-accounts)
        (should (timerp beeper-store--account-timer))
        (should-not ran)))))

(provide 'beeper-store-test)

;;; beeper-store-test.el ends here
