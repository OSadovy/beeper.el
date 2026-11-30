;;; beeper-fake-test.el --- Tests for the fake Beeper Server  -*- lexical-binding: t; -*-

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

;; Exercises beeper-fake.el through real HTTP (plz, synchronously) and
;; a real WebSocket client (websocket.el), both in this Emacs.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'plz)
(require 'websocket)
(require 'beeper-fake)
(require 'beeper-test-helpers)

;;;; Helpers

(defvar beeper-fake-test--sockets nil "WebSocket clients opened by a test.")

(defmacro beeper-fake-test--with-fake (args &rest body)
  "Run BODY with a fake started with ARGS, stopping it afterwards."
  (declare (indent 1) (debug t))
  `(progn
     (beeper-fake-start ,@args)
     (unwind-protect (progn ,@body)
       (dolist (ws beeper-fake-test--sockets)
         (when (process-live-p (websocket-conn ws)) (delete-process (websocket-conn ws))))
       (setq beeper-fake-test--sockets nil)
       (beeper-fake-stop))))

(defun beeper-fake-test--chat-id (title)
  "The ID of the world chat titled TITLE."
  (cl-loop for chat being the hash-values of beeper-fake--chats
           when (equal (alist-get 'title chat) title) return (alist-get 'id chat)))

(defun beeper-fake-test--path (&rest parts)
  "A path from PARTS, each percent-encoded."
  (mapconcat (lambda (p) (if (string-prefix-p "/" p) p (concat "/" (url-hexify-string p)))) parts ""))

(cl-defun beeper-fake-test--req (method path &key body (token beeper-fake--valid-token) query)
  "Send METHOD to PATH with BODY and QUERY; return (STATUS . JSON).
TOKEN, by default the one the fake takes now, nil sends no
Authorization header."
  (let* ((url (concat (beeper-fake-url) path (if query (concat "?" query) "")))
         (headers (append (when token `(("Authorization" . ,(concat "Bearer " token))))
                          (when body '(("Content-Type" . "application/json")))))
         (response (if (eq method 'patch)
                       (beeper-fake-test--curl-patch url headers body)
                     (condition-case err
                         (plz method url :headers headers :as 'response
                           :body (and body (decode-coding-string (beeper-fake--json body) 'utf-8)))
                       (plz-http-error (plz-error-response (nth 2 err)))))))
    (cons (plz-response-status response)
          (let ((text (plz-response-body response)))
            (and text (not (string-empty-p text)) (beeper-fake--parse text))))))

(defun beeper-fake-test--curl-patch (url headers body)
  "PATCH BODY to URL with HEADERS through curl; return a `plz-response'.
plz 0.9.1 cannot send PATCH, and a synchronous `call-process' would
block the fake, which runs in this Emacs."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let* ((file (make-temp-file "beeper-fake-body-"))
           (proc (progn
                   (let ((coding-system-for-write 'binary))
                     (write-region (beeper-fake--json body) nil file nil 'silent))
                   (make-process :name "beeper-fake-test-curl" :buffer (current-buffer) :noquery t
                                 :coding 'binary :sentinel #'ignore
                                 :command `("curl" "-s" "-X" "PATCH" "-w" "\n%{http_code}"
                                            ,@(cl-loop for (k . v) in headers
                                                       append (list "-H" (format "%s: %s" k v)))
                                            "--data-binary" ,(concat "@" file) ,url)))))
      (unwind-protect
          (progn
            (while (process-live-p proc) (accept-process-output proc 0.01))
            ;; curl can be dead before its last output is read; asked
            ;; of a dead process, this reads the rest.
            (accept-process-output proc 0))
        (delete-file file))
      (goto-char (point-max))
      (forward-line 0)
      (let ((status (string-to-number (buffer-substring (point) (point-max)))))
        (make-plz-response :status status
                           :body (decode-coding-string
                                  (buffer-substring (point-min) (max (point-min) (1- (point)))) 'utf-8))))))

(defun beeper-fake-test--ws (&optional token)
  "Open a WebSocket to the fake with TOKEN; return (WS . STATE).
STATE is a plist cell holding :messages, newest first, :error and :closed."
  (let* ((state (list :messages nil :error nil :closed nil))
         (ws (websocket-open
              (format "ws://127.0.0.1:%d/v1/ws" beeper-fake--port)
              :custom-header-alist `(("Authorization" . ,(concat "Bearer " (or token beeper-fake-token))))
              :on-message (lambda (_ws frame)
                            (plist-put state :messages
                                       (cons (beeper-fake--parse (websocket-frame-payload frame))
                                             (plist-get state :messages))))
              :on-error (lambda (_ws _type err) (plist-put state :error err))
              :on-close (lambda (_ws) (plist-put state :closed t)))))
    (push ws beeper-fake-test--sockets)
    (cons ws state)))

(defun beeper-fake-test--messages (client)
  "Messages CLIENT received, oldest first."
  (reverse (plist-get (cdr client) :messages)))

(defun beeper-fake-test--find (client predicate)
  "Wait for and return the first message to CLIENT matching PREDICATE."
  (beeper-test-wait (lambda () (cl-find-if predicate (beeper-fake-test--messages client)))))

(defun beeper-fake-test--of-type (client type &optional extra)
  "Wait for CLIENT's first message of TYPE that also satisfies EXTRA."
  (beeper-fake-test--find client (lambda (m) (and (equal (alist-get 'type m) type)
                                                  (or (null extra) (funcall extra m))))))

(defun beeper-fake-test--subscribed (&optional token)
  "A WebSocket client with TOKEN subscribed to every chat and app state."
  (let ((client (beeper-fake-test--ws token)))
    (should (beeper-fake-test--of-type client "ready"))
    (websocket-send-text (car client) (beeper-fake--json '((type . "subscriptions.set") (requestID . "r1")
                                                           (chatIDs . ["*"]) (app (state . t)))))
    (should (beeper-fake-test--of-type client "subscriptions.updated"))
    client))

(defun beeper-fake-test--domain (client)
  "Domain events CLIENT received, oldest first."
  (cl-remove-if-not (lambda (m) (string-match-p "\\`\\(message\\|chat\\)\\." (alist-get 'type m)))
                    (beeper-fake-test--messages client)))

;;;; Tests

(ert-deftest beeper-fake-test-auth-and-unknown-routes ()
  (beeper-fake-test--with-fake ()
    (should (equal (beeper-fake-test--req 'get "/v1/chats" :token nil)
                   '(401 (message . "Unauthorized: Invalid or missing token") (code . "unauthorized"))))
    (should (equal (beeper-fake-test--req 'get "/v1/chats" :token "nope")
                   '(401 (message . "Invalid token") (code . "unauthorized"))))
    (should (equal (beeper-fake-test--req 'get "/v1/nothing" :token nil)
                   '(404 (message . "Not found") (code . "not_found"))))
    (should (equal (car (beeper-fake-test--req 'get "/v1/info" :token nil)) 200))
    ;; Outside the API's prefixes the server answers an empty 200.
    (should (equal (beeper-fake-test--req 'get "/beeper-el/info") '(200)))
    (let ((client (beeper-fake-test--ws "nope")))
      (should (beeper-test-wait (lambda () (or (plist-get (cdr client) :error)
                                                     (plist-get (cdr client) :closed)))))
      (should-not (beeper-fake-test--messages client)))))

(ert-deftest beeper-fake-test-chat-list-paging ()
  (beeper-fake-test--with-fake ()
    (let* ((p1 (cdr (beeper-fake-test--req 'get "/v1/chats" :query "limit=5")))
           (p2 (cdr (beeper-fake-test--req 'get "/v1/chats"
                                           :query (concat "limit=5&cursor=" (alist-get 'oldestCursor p1)))))
           (back (cdr (beeper-fake-test--req
                       'get "/v1/chats" :query (concat "limit=5&direction=after&cursor="
                                                       (alist-get 'oldestCursor p2)))))
           (ids (lambda (page) (mapcar (lambda (c) (alist-get 'id c)) (alist-get 'items page))))
           (all (cdr (beeper-fake-test--req 'get "/v1/chats" :query "limit=200"))))
      (should (= (length (alist-get 'items p1)) 5))
      (should (eq (alist-get 'hasMore p1) t))
      (should-not (cl-intersection (funcall ids p1) (funcall ids p2) :test #'equal))
      ;; "after" gives the newest page, not the one adjacent to the cursor.
      (should (equal (funcall ids back) (funcall ids p1)))
      (should (= (length (alist-get 'items all)) 33))
      (should (eq (alist-get 'hasMore all) :false))
      ;; A chat's network is named as its account's.
      (seq-doseq (c (alist-get 'items all))
        (should (equal (alist-get 'network c)
                       (alist-get 'network (beeper-fake--account (alist-get 'accountID c))))))
      (let ((times (mapcar (lambda (c) (or (alist-get 'lastActivity c) "")) (alist-get 'items all))))
        (should (equal times (sort (copy-sequence times) (lambda (a b) (string> a b))))))
      (should (string-match-p "\\`[0-9]+:[0-9]+\\'" (alist-get 'newestCursor p1)))
      (let ((err (beeper-fake-test--req 'get "/v1/chats" :query "limit=0")))
        (should (= (car err) 400))
        (should (equal (alist-get 'code (cdr err)) "VALIDATION_ERROR"))
        (should (equal (alist-get 'path (aref (alist-get 'issues (alist-get 'details (cdr err))) 0))
                       ["limit"]))))))

(ert-deftest beeper-fake-test-message-paging ()
  (beeper-fake-test--with-fake ()
    (let* ((chat (beeper-fake-test--chat-id "Design team 🎨"))
           (path (beeper-fake-test--path "/v1/chats" chat "/messages"))
           (page (cdr (beeper-fake-test--req 'get path)))
           (newest page) (seen nil) (pages 0))
      (should (= (length (alist-get 'items page)) 20))
      (while (progn
               (cl-incf pages)
               (setq seen (append seen (mapcar (lambda (m) (string-to-number (alist-get 'sortKey m)))
                                               (alist-get 'items page))))
               (eq (alist-get 'hasMore page) t))
        (setq page (cdr (beeper-fake-test--req 'get path :query (concat "cursor=" (alist-get 'oldestCursor page))))))
      (should (= (length seen) 140))
      ;; The seventh page is full, so it says hasMore; the eighth is empty.
      (should (= pages 8))
      (should (equal seen (sort (copy-sequence seen) #'>)))
      (should (< (car (last seen)) 0))
      (should (eq (alist-get 'hasMore newest) t))
      ;; Newer pages are the 20 next to the cursor, newest first; 20
      ;; coming is all hasMore says.
      (let* ((keys (mapcar (lambda (m) (alist-get 'sortKey m)) (beeper-fake-messages chat)))
             (after (lambda (cursor)
                      (cdr (beeper-fake-test--req
                            'get path :query (concat "cursor=" cursor "&direction=after")))))
             (page (funcall after "-109")))
        (should (equal (mapcar (lambda (m) (alist-get 'sortKey m)) (alist-get 'items page))
                       (reverse (seq-take (nthcdr 4 keys) 20))))
        (should (eq (alist-get 'hasMore page) t))
        (should (equal (alist-get 'oldestCursor page) (nth 4 keys)))
        (let ((tail (funcall after (nth 125 keys))))
          (should (= (length (alist-get 'items tail)) 14))
          (should (eq (alist-get 'hasMore tail) :false)))
        (let ((last20 (funcall after (nth 119 keys))))
          (should (= (length (alist-get 'items last20)) 20))
          (should (eq (alist-get 'hasMore last20) t))
          (should (equal (funcall after (alist-get 'newestCursor last20))
                         '((items . []) (hasMore . :false)
                           (oldestCursor . :null) (newestCursor . :null)))))))))

(ert-deftest beeper-fake-test-send-confirmed ()
  (beeper-fake-test--with-fake ()
    (let* ((client (beeper-fake-test--subscribed))
           (chat (beeper-fake-test--chat-id "Eleanor Shaw"))
           (res (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/messages")
                                       :body '((text . "**hi** there")))))
      (should (= (car res) 200))
      (should (equal (alist-get 'chatID (cdr res)) chat))
      (should (string-prefix-p "mautrix-go_" (alist-get 'pendingMessageID (cdr res))))
      (should (beeper-fake-test--of-type client "message.upserted"
                                         (lambda (m) (string-prefix-p "$" (aref (alist-get 'ids m) 0)))))
      (let* ((events (beeper-fake-test--domain client))
             (echo (nth 0 events)) (entry (aref (alist-get 'entries echo) 0))
             (confirm (nth 2 events)))
        (should (equal (mapcar (lambda (m) (alist-get 'type m)) events)
                       '("message.upserted" "chat.upserted" "message.upserted")))
        (should (equal (alist-get 'ids echo) (vector (alist-get 'id entry))))
        (should (equal (alist-get 'text entry) "<strong>hi</strong> there"))
        (should (equal (alist-get 'status (alist-get 'sendStatus entry)) "PENDING"))
        (should (equal (alist-get 'reason (alist-get 'sendStatus entry)) "Awaiting send confirmation"))
        (should (equal (alist-get 'ids (nth 1 events)) (vector chat)))
        (should-not (assq 'entries (nth 1 events)))
        (should-not (equal (alist-get 'ids confirm) (alist-get 'ids echo)))
        (should (equal (alist-get 'id (aref (alist-get 'entries confirm) 0)) (alist-get 'id entry)))
        (should (equal (alist-get 'status (alist-get 'sendStatus (aref (alist-get 'entries confirm) 0)))
                       "SUCCESS"))
        (should (equal (mapcar (lambda (m) (alist-get 'seq m))
                               (cl-remove-if-not (lambda (m) (assq 'seq m)) (beeper-fake-test--messages client)))
                       '(1 2 3 4)))
        ;; The pending ID resolves to the confirmed message.
        (should (equal (alist-get 'id (cdr (beeper-fake-test--req
                                            'get (beeper-fake-test--path "/v1/chats" chat "/messages"
                                                                         (alist-get 'pendingMessageID (cdr res))))))
                       (alist-get 'id entry)))))))

(ert-deftest beeper-fake-test-edit-and-delete-rules ()
  (beeper-fake-test--with-fake ()
    (let* ((client (beeper-fake-test--subscribed))
           (chat (beeper-fake-test--chat-id "Eleanor Shaw"))
           (msgs (beeper-fake-messages chat))
           (theirs (alist-get 'id (nth 0 msgs)))
           (old-own (alist-get 'id (nth 1 msgs)))
           (path (lambda (id) (beeper-fake-test--path "/v1/chats" chat "/messages" id))))
      (should (equal (beeper-fake-test--req 'put (funcall path "999999") :body '((text . "x")))
                     '(404 (message . "Message not found") (code . "NOT_FOUND"))))
      (should (equal (cdr (beeper-fake-test--req 'put (funcall path old-own) :body '((text . "x"))))
                     '((message . "This message is too old to edit on this network") (code . "EDIT_NOT_ALLOWED"))))
      (should (= (car (beeper-fake-test--req 'put (funcall path theirs) :body '((text . "x")))) 400))
      (should (= (car (beeper-fake-test--req 'put (funcall path old-own) :body '((text . "")))) 400))
      (should (equal (alist-get 'code (cdr (beeper-fake-test--req 'delete (funcall path old-own))))
                     "DELETE_NOT_ALLOWED"))
      ;; Delete for me changes nothing.
      (should (equal (beeper-fake-test--req 'delete (funcall path theirs) :query "forEveryone=false") '(204)))
      (should (equal (beeper-fake-messages chat) msgs))
      ;; A fresh message can be edited and deleted.
      (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/messages") :body '((text . "draft")))
      (let* ((echo (beeper-fake-test--of-type client "message.upserted"))
             (id (alist-get 'id (aref (alist-get 'entries echo) 0)))
             (edit (beeper-fake-test--req 'put (funcall path id) :body '((text . "final")))))
        (should (= (car edit) 200))
        (should (eq (alist-get 'success (cdr edit)) t))
        (should (equal (alist-get 'text (cdr edit)) "draft"))
        (should (beeper-fake-test--of-type
                 client "message.upserted"
                 (lambda (m) (let ((e (aref (alist-get 'entries m) 0)))
                               (and (equal (alist-get 'text e) "final") (assq 'editedTimestamp e))))))
        (should (equal (beeper-fake-test--req 'delete (funcall path id)) '(204)))
        (should (beeper-fake-test--of-type
                 client "message.upserted"
                 (lambda (m) (let ((e (aref (alist-get 'entries m) 0)))
                               (and (equal (alist-get 'id e) id) (eq (alist-get 'isDeleted e) t)
                                    (eq (alist-get 'mentions e) :null) (not (assq 'text e)))))))))))

(ert-deftest beeper-fake-test-draft-conflict ()
  (beeper-fake-test--with-fake ()
    (let ((path (beeper-fake-test--path "/v1/chats" (beeper-fake-test--chat-id "Irene Miller"))))
      (should (equal (beeper-fake-test--req 'patch path :body '((draft (text . "new"))))
                     '(409 (message . "Cannot overwrite a non-empty draft. Clear the draft first by setting draft to null or draft.text to an empty string.")
                           (code . "DRAFT_NOT_EMPTY"))))
      (should (eq (alist-get 'draft (cdr (beeper-fake-test--req 'patch path :body '((draft . :null))))) :null))
      (let ((res (beeper-fake-test--req 'patch path :body '((draft (text . "**new**")) (isPinned . t)))))
        (should (= (car res) 200))
        (should (eq (alist-get 'isPinned (cdr res)) t))
        (should (string-match-p "<strong>new</strong>" (alist-get 'text (alist-get 'draft (cdr res)))))))))

(ert-deftest beeper-fake-test-reactions ()
  (beeper-fake-test--with-fake ()
    (let* ((client (beeper-fake-test--subscribed))
           (chat (beeper-fake-test--chat-id "Rust Harbor · #general"))
           (msg (car (beeper-fake-messages chat)))
           (event (alist-get '_eventID (car (beeper-fake--chat-messages chat))))
           (path (beeper-fake-test--path "/v1/chats" chat "/messages" (alist-get 'id msg) "/reactions"))
           (res (beeper-fake-test--req 'post path :body '((reactionKey . "👀")))))
      (should (equal (alist-get 'reactionKey (cdr res)) "👀"))
      (should (string-prefix-p "mautrix-go_" (alist-get 'transactionID (cdr res))))
      (let ((up (beeper-fake-test--of-type client "message.upserted")))
        (should (equal (alist-get 'ids up) (vector event)))
        (should (cl-find "👀" (alist-get 'reactions (aref (alist-get 'entries up) 0))
                         :key (lambda (r) (alist-get 'reactionKey r)) :test #'equal)))
      (should (equal (car (beeper-fake-test--req 'delete path :query "reactionKey=%F0%9F%91%80")) 200))
      (let ((del (beeper-fake-test--of-type client "message.deleted")))
        (should (equal (alist-get 'ids del) (vector event)))
        (should-not (assq 'entries del)))
      (should (= (car (beeper-fake-test--req 'delete (concat path "/" (url-hexify-string "👀")))) 500))
      (should (equal (cdr (beeper-fake-test--req 'delete path))
                     '((message . "reactionKey is required") (code . "INVALID_INPUT"))))
      ;; A reaction outside allowedReactions is shown, then dropped.
      (let* ((viber (beeper-fake-test--chat-id "Zelda Vaughn"))
             (target (alist-get 'id (car (beeper-fake-messages viber)))))
        (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" viber "/messages" target "/reactions")
                               :body '((reactionKey . "🦀")))
        (should (beeper-test-wait
                 (lambda () (not (alist-get 'reactions (car (beeper-fake-messages viber)))))))))))

(defun beeper-fake-test--count (client type chat-id)
  "How many events of TYPE for CHAT-ID CLIENT received."
  (cl-count-if (lambda (m) (and (equal (alist-get 'type m) type)
                                (equal (alist-get 'chatID m) chat-id)))
               (beeper-fake-test--messages client)))

(ert-deftest beeper-fake-test-read-unread ()
  "A stock server answers with the chat as it was, announces the change
before saving it, and drops the second announcement."
  (beeper-fake-test--with-fake ()
    (let* ((client (beeper-fake-test--subscribed))
           (chat (beeper-fake-test--chat-id "Design team 🎨"))
           (before (beeper-fake-chat chat))
           (msgs (beeper-fake-messages chat))
           (through (nth 137 msgs))
           (res (cdr (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/read")
                                            :body `((messageID . ,(alist-get 'id through)))))))
      ;; Read up to your own message, the one before.
      (should (= (alist-get 'unreadCount before) 3))
      (should (= (alist-get 'unreadMentionsCount before) 1))
      ;; The answer: nothing read yet.
      (should (= (alist-get 'unreadCount res) 3))
      (should (equal (alist-get 'lastReadMessageSortKey res)
                     (alist-get 'lastReadMessageSortKey before)))
      ;; chat.upserted, and a GET on it still finds the chat unread...
      (should (beeper-fake-test--of-type client "chat.upserted"))
      (should (= (alist-get 'unreadCount
                            (cdr (beeper-fake-test--req 'get (beeper-fake-test--path "/v1/chats" chat))))
                 3))
      ;; ...saved just after that answer, with the read message's event.
      (should (beeper-test-wait (lambda () (= (alist-get 'unreadCount (beeper-fake-chat chat)) 2))))
      (should (= (alist-get 'unreadMentionsCount (beeper-fake-chat chat)) 0))
      (should (equal (alist-get 'lastReadMessageSortKey (beeper-fake-chat chat))
                     (alist-get 'sortKey through)))
      (should-not (assq 'isUnread (nth 136 (beeper-fake-messages chat))))
      (should (eq (alist-get 'isUnread (nth 137 (beeper-fake-messages chat))) :false))
      (should (eq (alist-get 'isUnread (nth 138 (beeper-fake-messages chat))) t))
      (should (equal (alist-get 'ids (beeper-fake-test--of-type client "message.upserted"))
                     (vector (alist-get '_eventID (nth 137 (beeper-fake--chat-messages chat))))))
      ;; The second sync, m.marked_unread false, came within 250 ms of
      ;; the first: its chat.upserted was dropped as a repeat.
      (beeper-test-wait (lambda () (null beeper-fake--timers)))
      (should (= (beeper-fake-test--count client "chat.upserted" chat) 1))
      ;; Unread: the answer as it was, the flag saved later.
      (should (eq (alist-get 'isMarkedUnread (cdr (beeper-fake-test--req
                                                   'post (beeper-fake-test--path "/v1/chats" chat "/unread"))))
                  :false))
      (should (eq (alist-get 'isMarkedUnread (beeper-fake-chat chat)) :false))
      (should (beeper-test-wait (lambda () (eq (alist-get 'isMarkedUnread (beeper-fake-chat chat)) t))))
      ;; Read through the latest clears the mark, again only later.
      (let ((res (cdr (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/read")))))
        (should (eq (alist-get 'isMarkedUnread res) t))
        (should (= (alist-get 'unreadCount res) 2)))
      (should (beeper-test-wait (lambda () (eq (alist-get 'isMarkedUnread (beeper-fake-chat chat)) :false))))
      (should (= (alist-get 'unreadCount (beeper-fake-chat chat)) 0)))))

(ert-deftest beeper-fake-test-read-unread-patched ()
  "With the patch, read and unread answer with the chat as saved, and
each change's chat.upserted comes once it is saved, none dropped."
  (beeper-fake-test--with-fake (:patched t)
    (let* ((client (beeper-fake-test--subscribed))
           (chat (beeper-fake-test--chat-id "Design team 🎨"))
           (through (nth 136 (beeper-fake-messages chat)))
           (res (cdr (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/read")
                                            :body `((messageID . ,(alist-get 'id through)))))))
      (should (= (alist-get 'unreadCount res) 3))
      (should (equal (alist-get 'lastReadMessageSortKey res) (alist-get 'sortKey through)))
      ;; One event per change, none dropped as a repeat.
      (should (beeper-test-wait (lambda () (= (beeper-fake-test--count client "chat.upserted" chat) 1))))
      (should (eq (alist-get 'isMarkedUnread (cdr (beeper-fake-test--req
                                                   'post (beeper-fake-test--path "/v1/chats" chat "/unread"))))
                  t))
      (should (beeper-test-wait (lambda () (= (beeper-fake-test--count client "chat.upserted" chat) 2))))
      (let ((res (cdr (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/read")))))
        (should (eq (alist-get 'isMarkedUnread res) :false))
        (should (= (alist-get 'unreadCount res) 0)))
      (should (beeper-test-wait (lambda () (= (beeper-fake-test--count client "chat.upserted" chat) 3)))))))

(ert-deftest beeper-fake-test-search-with-date ()
  (beeper-fake-test--with-fake ()
    (let* ((chat (beeper-fake-test--chat-id "Design team 🎨"))
           (pivot (nth 100 (beeper-fake-messages chat)))
           (res (cdr (beeper-fake-test--req 'get "/v1/messages/search"
                                            :query (concat "chatIDs=" (url-hexify-string chat)
                                                           "&dateBefore=" (alist-get 'timestamp pivot)))))
           (items (alist-get 'items res)))
      (should (= (length items) 20))
      (should (cl-every (lambda (m) (string< (alist-get 'timestamp m) (alist-get 'timestamp pivot))) items))
      (should (equal (alist-get 'sortKey (aref items 0)) (alist-get 'sortKey (nth 99 (beeper-fake-messages chat)))))
      (should (eq (alist-get 'hasMore res) t))
      (should (assq (intern chat) (alist-get 'chats res)))
      (should (equal (alist-get 'code (cdr (beeper-fake-test--req
                                            'get "/v1/messages/search"
                                            :query "dateAfter=2026-01-02T00:00:00Z&dateBefore=2026-01-01T00:00:00Z")))
                     "VALIDATION_ERROR"))
      (let ((unified (alist-get 'results (cdr (beeper-fake-test--req 'get "/v1/search" :query "query=rust")))))
        (should (> (length (alist-get 'chats unified)) 0))
        (should (assq 'items (alist-get 'messages unified)))))))

(ert-deftest beeper-fake-test-patched-delete-notes-leaves ()
  (beeper-fake-test--with-fake (:patched t)
    (should (equal (beeper-fake-test--req
                    'delete (beeper-fake-test--path "/beeper-el/chats"
                                                    (beeper-fake-test--chat-id "Notes")))
                   '(200 (success . t) (left . t))))))

;; Pictures are served as real PNG files, each URL in its own color and
;; in the shape its record gives; other media is text.
(ert-deftest beeper-fake-test-media-pictures-served ()
  (beeper-fake-test--with-fake ()
    (let ((read (lambda (url)
                  (plz 'get (concat (beeper-fake-url) "/v1/assets/serve?url="
                                    (url-hexify-string url))
                    :headers `(("Authorization" . ,(concat "Bearer " beeper-fake-token)))
                    :as 'binary))))
      ;; A 1280 by 960 photo is stored 16 by 12.
      (let ((png (funcall read "mxc://example.invalid/DesignImgMockupA1")))
        (should (string-prefix-p "\x89PNG\r\n\x1a\n" png))
        (should (equal (substring png 12 16) "IHDR"))
        (should (equal (substring png 16 24) (unibyte-string 0 0 0 16 0 0 0 12)))
        (should (string-suffix-p (concat "IEND" (unibyte-string #xae #x42 #x60 #x82)) png)))
      ;; An avatar, which no message carries, is a square picture.
      (should (equal (substring (funcall read "mxc://example.invalid/AvatarVolleyballG7s4Xe1") 16 24)
                     (unibyte-string 0 0 0 16 0 0 0 16)))
      ;; A picture with no MIME type goes by its file name.
      (should (string-prefix-p "\x89PNG" (funcall read "localmxc://local-viber/VbPicnicPhoto1x9")))
      (should (string-prefix-p "beeper-fake media for"
                               (funcall read "mxc://example.invalid/TobiasDocPdf8Kq2")))
      (should (string-prefix-p "beeper-fake media for"
                               (funcall read "mxc://example.invalid/DesignVoiceD4")))
      (should-not (equal (beeper-fake-media-color "mxc://example.invalid/a")
                         (beeper-fake-media-color "mxc://example.invalid/b"))))))

;;;; Merged chats

(defconst beeper-fake-test--sophie "!Uq3MrgSophieZt8Wy:beeper.com"
  "The merged chat over a WhatsApp and a Signal chat.")

(defconst beeper-fake-test--sophie-wa
  "!Mq7vRz2KpX9tLw4NbYc8HdJ3sFe:ba_Kq3vT9mZpW2xLr8NfYc4HdJ7sBe.local-whatsapp.localhost"
  "The WhatsApp member of `beeper-fake-test--sophie'.")

(defconst beeper-fake-test--sophie-signal "!Tg4pWn8ZcQ2xRv6LkM1b:beeper.local"
  "The Signal member of `beeper-fake-test--sophie'.")

(defconst beeper-fake-test--evelyn "!Uq7EvelynPw2Lx5Tb:beeper.com"
  "The merged chat over two WhatsApp chats from two accounts.")

(defconst beeper-fake-test--evelyn-1
  "!Ok1sXn4RvT8pLm2WbZc6HdJ9qGe:ba_Kq3vT9mZpW2xLr8NfYc4HdJ7sBe.local-whatsapp.localhost"
  "The first member of `beeper-fake-test--evelyn'.")

(defconst beeper-fake-test--evelyn-2
  "!Ok2wPq7YnS3vKr5ZcLm8JdH1tFb:ba_Ht5wN2qLx8RmV3pZc7KyJ4dGs9E.local-whatsapp.localhost"
  "The second member, and the default, of `beeper-fake-test--evelyn'.")

(defun beeper-fake-test--ids (items)
  "The `id' of each record in the vector ITEMS, as a list."
  (mapcar (lambda (x) (alist-get 'id x)) items))

(defun beeper-fake-test--merged-page (chat &optional query)
  "GET the messages of CHAT with QUERY; return the page."
  (cdr (beeper-fake-test--req 'get (beeper-fake-test--path "/v1/chats" chat "/messages")
                              :query query)))

(defun beeper-fake-test--send (chat text &optional reply)
  "Send TEXT to CHAT, replying to REPLY if given; return (STATUS . JSON)."
  (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" chat "/messages")
                         :body `((text . ,text) ,@(when reply `((replyToMessageID . ,reply))))))

(ert-deftest beeper-fake-test-merged-list ()
  (beeper-fake-test--with-fake ()
    (let* ((items (alist-get 'items (cdr (beeper-fake-test--req 'get "/v1/chats"
                                                               :query "limit=200"))))
           (ids (beeper-fake-test--ids items))
           (sophie (cl-find beeper-fake-test--sophie items
                            :key (lambda (c) (alist-get 'id c)) :test #'equal))
           (evelyn (cl-find beeper-fake-test--evelyn items
                            :key (lambda (c) (alist-get 'id c)) :test #'equal))
           (signal-last (car (last (beeper-fake-messages beeper-fake-test--sophie-signal)))))
      ;; Members are never listed; each merged chat is, once.
      (dolist (member (list beeper-fake-test--sophie-wa beeper-fake-test--sophie-signal
                            beeper-fake-test--evelyn-1 beeper-fake-test--evelyn-2))
        (should-not (member member ids)))
      (should (= (cl-count beeper-fake-test--sophie ids :test #'equal) 1))
      (should (= (length ids) 33))
      ;; Activity, preview and counts come from the members.
      (should (equal (alist-get 'lastActivity sophie) (alist-get 'timestamp signal-last)))
      ;; The preview names no member: it comes as the merged chat's own.
      (should (equal (alist-get 'chatID (alist-get 'preview sophie)) beeper-fake-test--sophie))
      (should (equal (alist-get 'accountID (alist-get 'preview sophie)) "matrix"))
      (should (equal (alist-get 'id (alist-get 'preview sophie)) (alist-get 'id signal-last)))
      (should (= (alist-get 'unreadCount sophie) 3))
      (should (= (alist-get 'unreadCount evelyn) 2))
      (should-not (assq 'lastReadMessageSortKey sophie))
      (should (equal (alist-get 'merge sophie)
                     `((chatIDs . [,beeper-fake-test--sophie-wa ,beeper-fake-test--sophie-signal]))))
      (should (equal (alist-get 'defaultChatID (alist-get 'merge evelyn)) beeper-fake-test--evelyn-2))
      (should-not (assq 'mergedIntoChatID sophie))
      (should (equal (sort (beeper-fake-test--ids (alist-get 'items (alist-get 'participants sophie)))
                           #'string<)
                     '("@robin-hale:beeper.com"
                       "@signal_5b8e2d41-0000-4a7c-8e3f-0000000261aa:beeper.local"
                       "@whatsapp_15550100261:local-whatsapp.localhost")))
      (should (equal (alist-get 'total (alist-get 'participants evelyn)) 2))
      ;; The list is still in activity order.
      (let ((times (mapcar (lambda (c) (or (alist-get 'lastActivity c) "")) items)))
        (should (equal times (sort (copy-sequence times) (lambda (a b) (string> a b))))))
      ;; A member read alone names its merged chat.
      (let ((member (cdr (beeper-fake-test--req
                          'get (beeper-fake-test--path "/v1/chats" beeper-fake-test--sophie-wa)))))
        (should (equal (alist-get 'mergedIntoChatID member) beeper-fake-test--sophie))
        (should-not (assq 'merge member)))
      ;; Read alone, a merged chat has no preview; its timeline gives
      ;; each message its member's chat ID.
      (let ((alone (cdr (beeper-fake-test--req
                         'get (beeper-fake-test--path "/v1/chats" beeper-fake-test--sophie))))
            (newest (aref (alist-get 'items
                                     (cdr (beeper-fake-test--req
                                           'get (beeper-fake-test--path
                                                 "/v1/chats" beeper-fake-test--sophie
                                                 "/messages"))))
                          0)))
        (should (equal (alist-get 'merge alone) (alist-get 'merge sophie)))
        (should-not (assq 'preview alone))
        (should (equal (alist-get 'id newest) (alist-get 'id signal-last)))
        (should (equal (alist-get 'chatID newest) beeper-fake-test--sophie-signal)))
      ;; A merged chat is listed through any member's account.
      (let ((signal (beeper-fake-test--ids
                     (alist-get 'items (cdr (beeper-fake-test--req
                                             'get "/v1/chats"
                                             :query "limit=200&accountIDs=signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1"))))))
        (should (member beeper-fake-test--sophie signal))
        (should-not (member beeper-fake-test--evelyn signal))
        (should-not (member beeper-fake-test--sophie-signal signal))))))

(ert-deftest beeper-fake-test-participant-identifiers ()
  "Participants come with their identifiers, as normalizeUser leaves them.
A participant of a chat of the Beeper account itself has its Matrix ID
for user name.  A chat without a title is named after them."
  (dolist (patched '(nil t))
    (beeper-fake-test--with-fake (:patched patched)
      (let* ((chat (lambda (id)
                     (cdr (beeper-fake-test--req 'get (beeper-fake-test--path "/v1/chats" id)))))
             (get (lambda (id) (alist-get 'items (alist-get 'participants (funcall chat id)))))
             (find (lambda (id items)
                     (cl-find id items :key (lambda (p) (alist-get 'id p)) :test #'equal)))
             (identifiers (lambda (p) (cl-loop for k in '(phoneNumber email username)
                                               when (assq k p) collect (assq k p))))
             (person (lambda (id &rest fields)
                       `((id . ,id) ,@fields
                         (cannotMessage . :false) (isSelf . :false) (isAdmin . :false)
                         (isPending . :false) (isNetworkBot . :false))))
             (made (alist-get
                    'id (beeper-fake--make-chat
                         "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1" "single" "Ann"
                         (list (funcall person "@signal_ann:beeper.local" '(fullName . "Ann")
                                        '(phoneNumber . " +1 (555) 010-0299 ")
                                        '(email . " Ann@Example.ORG ") '(username . "@ann"))))))
             (untitled (alist-get
                        'id (beeper-fake--make-chat
                             "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1" "single" ""
                             (list (funcall person "@signal_bo:beeper.local"
                                            '(phoneNumber . "+15550100298"))))))
             (tobias (funcall find "@whatsapp_15550100202:local-whatsapp.localhost"
                             (funcall get (beeper-fake-test--chat-id "Tobias Barker"))))
             (ann (funcall find "@signal_ann:beeper.local" (funcall get made)))
             (sophie (funcall get beeper-fake-test--sophie)))
        (should (equal (alist-get 'fullName tobias) "Tobias Barker"))
        (should (equal (funcall identifiers tobias) '((phoneNumber . "+15550100202"))))
        (should (equal (funcall identifiers ann)
                       '((phoneNumber . "+15550100299") (email . "ann@example.org")
                         (username . "ann"))))
        (should (equal (alist-get 'title (funcall chat untitled)) "+15550100298"))
        ;; A merged chat: you from its own room, on the Beeper account;
        ;; the others from its members, with their phone numbers.
        (should (equal (funcall identifiers
                                (funcall find "@robin-hale:beeper.com" sophie))
                       '((username . "robin-hale:beeper.com"))))
        (should (equal (funcall identifiers
                                (funcall find "@whatsapp_15550100261:local-whatsapp.localhost"
                                         sophie))
                       '((phoneNumber . "+15550100261"))))))))

(ert-deftest beeper-fake-test-participant-search ()
  "Participants are found by user name, and by a phone number's digits."
  (beeper-fake-test--with-fake ()
    (let ((titles (lambda (query)
                    (sort (mapcar (lambda (c) (alist-get 'title c))
                                  (alist-get 'items
                                             (cdr (beeper-fake-test--req
                                                   'get "/v1/chats/search"
                                                   :query (concat "scope=participants&query="
                                                                  (url-hexify-string query))))))
                          #'string<))))
      ;; Made from the Matrix ID on chats of the Beeper account.
      (should (equal (funcall titles "yardley-h") '("Emacs Guild" "Yardley")))
      (should (equal (funcall titles "lispwitch") '("Emacs Guild")))
      (should (equal (funcall titles "+1 555-0100401") '("Zelda Vaughn")))
      (should-not (funcall titles "+1 555-0100499")))))

(ert-deftest beeper-fake-test-merged-search ()
  (beeper-fake-test--with-fake ()
    (let ((search (lambda (query)
                    (beeper-fake-test--ids
                     (alist-get 'items (cdr (beeper-fake-test--req 'get "/v1/chats/search"
                                                                   :query query)))))))
      (should (equal (funcall search "query=Sophie") (list beeper-fake-test--sophie)))
      (should (equal (funcall search "query=Sophie&accountIDs=signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1")
                     (list beeper-fake-test--sophie)))
      (should-not (funcall search "query=Evelyn&accountIDs=signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1"))
      (should (equal (funcall search "query=Evelyn&scope=participants") (list beeper-fake-test--evelyn)))
      (let ((all (funcall search "limit=200")))
        (should (member beeper-fake-test--evelyn all))
        (should-not (member beeper-fake-test--evelyn-1 all)))
      ;; Message search in a merged chat searches its members.
      (let ((chats (mapcar (lambda (m) (alist-get 'chatID m))
                           (alist-get 'items (cdr (beeper-fake-test--req
                                                   'get "/v1/messages/search"
                                                   :query (concat "chatIDs="
                                                                  (url-hexify-string beeper-fake-test--sophie))))))))
        (should (= (length chats) 20))
        (should (member beeper-fake-test--sophie-wa chats))
        (should (member beeper-fake-test--sophie-signal chats))))))

(ert-deftest beeper-fake-test-merged-messages ()
  (beeper-fake-test--with-fake ()
    (let* ((first (beeper-fake-test--merged-page beeper-fake-test--sophie))
           (items (alist-get 'items first))
           (cursor (alist-get 'oldestCursor first))
           (state (beeper-fake--parse (base64-decode-string cursor)))
           (key (lambda (m) (cons (alist-get 'timestamp m) (alist-get 'chatID m)))))
      ;; The members' pages cut where both are loaded: all of Signal's
      ;; fifteen and WhatsApp's newest twenty, newest first.
      (should (= (length items) 35))
      (should (eq (alist-get 'hasMore first) t))
      (should (equal cursor (alist-get 'newestCursor first)))
      (should (equal (alist-get 'sortKey (aref items 0)) "5015"))
      (should (equal (alist-get 'chatID (aref items 0)) beeper-fake-test--sophie-signal))
      (should (equal (alist-get 'accountID (aref items 0)) "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1"))
      (let ((keys (mapcar key items)))
        (should (equal keys (sort (copy-sequence keys) (lambda (a b) (string> (car a) (car b)))))))
      (should (= (cl-count beeper-fake-test--sophie-signal items
                           :key (lambda (m) (alist-get 'chatID m)) :test #'equal)
                 15))
      ;; Each message is as its member serves it.
      (should (eq (alist-get 'isUnread (aref items 0)) t))
      (should (equal (alist-get 'senderName (aref items 0)) "Sophie Morgan"))
      ;; The cursor holds a position per member.
      (should (equal (alist-get (intern beeper-fake-test--sophie-wa) (alist-get 'oldest state)) "1006"))
      (should (equal (alist-get (intern beeper-fake-test--sophie-signal) (alist-get 'oldest state)) "5001"))
      (should (equal (alist-get (intern beeper-fake-test--sophie-wa) (alist-get 'newest state)) "1025"))
      ;; The next older page reaches the start.
      (let ((second (beeper-fake-test--merged-page beeper-fake-test--sophie
                                                   (concat "cursor=" (url-hexify-string cursor)))))
        (should (equal (mapcar (lambda (m) (alist-get 'sortKey m)) (alist-get 'items second))
                       '("1005" "1004" "1003" "1002" "1001")))
        (should (eq (alist-get 'hasMore second) :false))
        (should-not (cl-intersection (beeper-fake-test--ids items)
                                     (beeper-fake-test--ids (alist-get 'items second))
                                     :test #'equal)))
      ;; A sort key is no cursor here: it gives the newest page again.
      (dolist (query '("cursor=1006" "cursor=1006&direction=after"))
        (should (equal (beeper-fake-test--ids
                        (alist-get 'items (beeper-fake-test--merged-page beeper-fake-test--sophie query)))
                       (beeper-fake-test--ids items))))
      ;; Newer than the cursor: nothing, then what arrived since.
      (let ((after (concat "direction=after&cursor=" (url-hexify-string cursor))))
        (should (equal (alist-get 'items (beeper-fake-test--merged-page beeper-fake-test--sophie after))
                       []))
        (let* ((new (beeper-fake-receive beeper-fake-test--sophie-wa "One more"))
               (page (beeper-fake-test--merged-page beeper-fake-test--sophie after)))
          (should (equal (beeper-fake-test--ids (alist-get 'items page)) (list (alist-get 'id new))))
          (should (eq (alist-get 'hasMore page) :false))))
      ;; Two members on one network, from two accounts.
      (let ((evelyn (alist-get 'items (beeper-fake-test--merged-page beeper-fake-test--evelyn))))
        (should (equal (mapcar (lambda (m) (if (equal (alist-get 'chatID m) beeper-fake-test--evelyn-1) 1 2))
                               evelyn)
                       '(1 2 2 1 2 1 2)))
        (should (equal (alist-get 'accountID (aref evelyn 1))
                       "local-whatsapp_ba_Ht5wN2qLx8RmV3pZc7KyJ4dGs9E"))))))

(ert-deftest beeper-fake-test-merged-send-target ()
  (beeper-fake-test--with-fake ()
    ;; The member with the latest message, when it is not your own.
    (should (equal (alist-get 'chatID (cdr (beeper-fake-test--send beeper-fake-test--sophie "Heya")))
                   beeper-fake-test--sophie-signal))
    (should (beeper-test-wait
             (lambda () (equal (alist-get 'text (car (last (beeper-fake-messages beeper-fake-test--sophie-signal))))
                               "Heya"))))
    ;; Your own latest message, 30 minutes old or more: the default member.
    (should (equal (alist-get 'chatID (cdr (beeper-fake-test--send beeper-fake-test--evelyn "Heya")))
                   beeper-fake-test--evelyn-2)))
  (beeper-fake-test--with-fake ()
    ;; No default: the first member.  Then your own fresh message holds.
    (beeper-fake--unset (alist-get 'merge (gethash beeper-fake-test--evelyn beeper-fake--chats))
                        'defaultChatID)
    (should (equal (alist-get 'chatID (cdr (beeper-fake-test--send beeper-fake-test--evelyn "First")))
                   beeper-fake-test--evelyn-1))
    (should (beeper-test-wait
             (lambda () (equal (alist-get 'text (car (last (beeper-fake-messages beeper-fake-test--evelyn-1))))
                               "First"))))
    (beeper-fake--set (alist-get 'merge (gethash beeper-fake-test--evelyn beeper-fake--chats))
                      'defaultChatID beeper-fake-test--evelyn-2)
    (should (equal (alist-get 'chatID (cdr (beeper-fake-test--send beeper-fake-test--evelyn "Second")))
                   beeper-fake-test--evelyn-1))
    ;; A reply goes to the member holding the replied message.
    (let ((wa (alist-get 'id (car (last (beeper-fake-messages beeper-fake-test--sophie-wa))))))
      (should (equal (alist-get 'chatID (cdr (beeper-fake-test--send beeper-fake-test--sophie "Yes" wa)))
                     beeper-fake-test--sophie-wa))
      (should (= (car (beeper-fake-test--send beeper-fake-test--sophie "No" "999999")) 404)))))

(ert-deftest beeper-fake-test-merged-message-writes ()
  (beeper-fake-test--with-fake ()
    (let* ((union beeper-fake-test--sophie)
           (path (lambda (&rest parts) (apply #'beeper-fake-test--path "/v1/chats" union "/messages" parts)))
           (pending (alist-get 'pendingMessageID (cdr (beeper-fake-test--send union "My draft"))))
           (sent nil))
      (setq sent (beeper-test-wait
                  (lambda () (let ((res (beeper-fake-test--req 'get (funcall path pending))))
                               (and (= (car res) 200) (cdr res))))))
      ;; Get, edit and delete through the merged chat reach the member.
      (should (equal (alist-get 'chatID sent) beeper-fake-test--sophie-signal))
      (should (equal (alist-get 'accountID sent) "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1"))
      (should (= (car (beeper-fake-test--req 'put (funcall path (alist-get 'id sent))
                                             :body '((text . "Fixed up"))))
                 200))
      (should (beeper-test-wait
               (lambda () (equal (alist-get 'text (car (last (beeper-fake-messages beeper-fake-test--sophie-signal))))
                                 "Fixed up"))))
      (should (= (car (beeper-fake-test--req 'delete (funcall path (alist-get 'id sent)))) 204))
      (should (beeper-test-wait
               (lambda () (eq (alist-get 'isDeleted (car (last (beeper-fake-messages beeper-fake-test--sophie-signal))))
                              t))))
      ;; Reactions too, answered with the member's ID.
      (let* ((wa (alist-get 'id (car (beeper-fake-messages beeper-fake-test--sophie-wa))))
             (res (beeper-fake-test--req 'post (funcall path wa "/reactions")
                                         :body '((reactionKey . "👍")))))
        (should (equal (alist-get 'chatID (cdr res)) beeper-fake-test--sophie-wa))
        (should (beeper-test-wait
                 (lambda () (alist-get 'reactions (car (beeper-fake-messages beeper-fake-test--sophie-wa))))))
        (should (equal (alist-get 'chatID (cdr (beeper-fake-test--req 'delete (funcall path wa "/reactions")
                                                                      :query "reactionKey=%F0%9F%91%8D")))
                       beeper-fake-test--sophie-wa)))
      ;; A message in no member is a 404.
      (dolist (res (list (beeper-fake-test--req 'get (funcall path "999999"))
                         (beeper-fake-test--req 'put (funcall path "999999") :body '((text . "x")))
                         (beeper-fake-test--req 'delete (funcall path "999999"))
                         (beeper-fake-test--req 'post (funcall path "999999" "/reactions")
                                                :body '((reactionKey . "👍")))))
        (should (equal res '(404 (message . "Message not found in any member of the merged chat")
                                 (code . "NOT_FOUND"))))))))

(ert-deftest beeper-fake-test-merged-gaps ()
  (beeper-fake-test--with-fake ()
    (let* ((client (beeper-fake-test--subscribed))
           (union beeper-fake-test--sophie)
           (signal-last (car (last (beeper-fake-messages beeper-fake-test--sophie-signal))))
           (read (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" union "/read")
                                        :body `((messageID . ,(alist-get 'id signal-last))))))
      ;; Read and unread on the merged ID reach no member.
      (should (= (car read) 200))
      (should (= (alist-get 'unreadCount (cdr read)) 3))
      (should (equal (alist-get 'lastReadMessageSortKey (beeper-fake-chat beeper-fake-test--sophie-signal))
                     "5013"))
      (should (= (car (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" union "/read")))
                 404))
      (beeper-fake-test--req 'post (beeper-fake-test--path "/v1/chats" union "/unread")
                             :body `((messageID . ,(alist-get 'id signal-last))))
      (should (eq (alist-get 'isMarkedUnread (beeper-fake-chat beeper-fake-test--sophie-signal)) :false))
      ;; Member events carry the member's ID, never the merged chat's.
      (beeper-fake-receive beeper-fake-test--sophie-wa "You there?")
      (should (beeper-fake-test--of-type
               client "message.upserted"
               (lambda (m) (equal (alist-get 'chatID m) beeper-fake-test--sophie-wa))))
      (should (beeper-fake-test--of-type
               client "chat.upserted"
               (lambda (m) (equal (alist-get 'chatID m) beeper-fake-test--sophie-wa))))
      (should-not (cl-find-if (lambda (m) (and (equal (alist-get 'chatID m) union)
                                               (equal (alist-get 'type m) "message.upserted")))
                              (beeper-fake-test--domain client)))
      ;; The merged chat's row follows when it is read again.
      (should (= (alist-get 'unreadCount (beeper-fake-chat union)) 4)))))

(ert-deftest beeper-fake-test-merged-member-deleted ()
  "A member gone stays named by its merged chat, which serves only those left."
  (beeper-fake-test--with-fake ()
    (let* ((client (beeper-fake-test--subscribed))
           (listed (lambda ()
                     (beeper-fake-test--ids
                      (alist-get 'items (cdr (beeper-fake-test--req 'get "/v1/chats" :query "limit=200"))))))
           (wa beeper-fake-test--sophie-wa)
           (signal beeper-fake-test--sophie-signal))
      (beeper-fake-delete-chat signal)
      (should (beeper-fake-test--of-type
               client "chat.deleted" (lambda (m) (equal (alist-get 'chatID m) signal))))
      (should (equal (car (beeper-fake-test--req 'get (beeper-fake-test--path "/v1/chats" signal)))
                     404))
      (let ((chat (beeper-fake-chat beeper-fake-test--sophie)))
        (should (equal (alist-get 'chatIDs (alist-get 'merge chat)) (vector wa signal)))
        ;; The preview is now the member left's latest message.
        (should (equal (alist-get 'id (alist-get 'preview chat))
                       (alist-get 'id (car (last (beeper-fake-messages wa)))))))
      (let ((items (alist-get 'items (beeper-fake-test--merged-page beeper-fake-test--sophie))))
        (should (> (length items) 0))
        (should (cl-every (lambda (m) (equal (alist-get 'chatID m) wa)) items)))
      (should (member beeper-fake-test--sophie (funcall listed)))
      ;; With no member on this device, it is no longer listed, but served.
      (beeper-fake-delete-chat wa)
      (should-not (member beeper-fake-test--sophie (funcall listed)))
      (should (beeper-fake-chat beeper-fake-test--sophie))
      (should (= (length (alist-get 'items (beeper-fake-test--merged-page
                                            beeper-fake-test--sophie)))
                 0))
      (should-error (beeper-fake-delete-chat wa)))))

(provide 'beeper-fake-test)
;;; beeper-fake-test.el ends here
