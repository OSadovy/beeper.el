;;; beeper-patch-features-test.el --- Requests, polls and event IDs  -*- lexical-binding: t; -*-

;;; Commentary:

;; The client side of the server patch against test/beeper-fake.el,
;; patched and stock: the action bar of a message request and the same
;; commands in the chat list, deleting a chat, voting in polls, and
;; messages found by their Matrix event IDs.

;;; Code:

(require 'ert)
(require 'beeper-chat)
(require 'beeper-root)
(require 'beeper-input)
(require 'beeper-info)
(require 'beeper-chat-test)
(require 'beeper-input-test)

(defconst beeper-patch-features-test--bar
  "This is a message request.  Accept it to reply.
[Accept] [Decline] [Block] [Report spam and block]
"
  "The action bar of a direct message request on a patched server.")

(defconst beeper-patch-features-test--stock-bar
  "This is a message request.  Accepting or declining it needs the \
beeper.el server patch.
"
  "The action bar of a message request on a server without the patch.")

;;;; Helpers

(defun beeper-patch-features-test--request ()
  "Return the ID of the direct chat that is a message request."
  (beeper-chat-test--titled "+1 555-0134"))

(defun beeper-patch-features-test--requests (method regexp)
  "Return the METHOD requests whose path matches REGEXP."
  (seq-filter (lambda (r) (and (equal (plist-get r :method) method)
                               (string-match-p regexp (plist-get r :path))))
              (beeper-fake-requests)))

(defun beeper-patch-features-test--make-request (id)
  "Make the stored chat ID a message request, as the server would say."
  (let ((chat (copy-sequence (beeper-store-chat id))))
    (setf (beeper-chat-request-p chat) t
          (beeper-chat-raw chat) (cons '(isMessageRequest . t)
                                       (beeper-chat-raw chat)))
    (beeper-store-put-chat chat)))

(defun beeper-patch-features-test--input-area ()
  "Return the text from the end of the history to the end of the buffer."
  (buffer-substring-no-properties beeper-chat--input-start (point-max)))

(defmacro beeper-patch-features-test--answering (answer &rest body)
  "Run BODY with every yes-or-no question answered ANSWER.
Return the list of questions asked."
  (declare (indent 1) (debug t))
  `(let ((asked nil))
     (cl-letf (((symbol-function 'y-or-n-p)
                (lambda (prompt) (push prompt asked) ,answer))
               ((symbol-function 'yes-or-no-p)
                (lambda (prompt) (push prompt asked) ,answer)))
       ,@body)
     (setq asked (nreverse asked))))

(defmacro beeper-patch-features-test--with-root (&rest body)
  "Run BODY in the root buffer, shown in the selected window, in Requests.
Keyboard macros run in the selected window's buffer."
  (declare (indent 0) (debug t))
  `(let ((root (beeper-root-buffer)))
     (unwind-protect
         (progn
           (switch-to-buffer root)
           (beeper-root-choose-view "Requests")
           ,@body)
       (kill-buffer root))))

(defun beeper-patch-features-test--goto-chat-line (chat-id)
  "Move point to CHAT-ID's line in the root buffer."
  (goto-char (ewoc-location (or (gethash chat-id beeper-root--nodes)
                                (error "No line for %s" chat-id)))))

;;;; Message requests: the action bar

(ert-deftest beeper-patch-features-test-bar-patched ()
  (beeper-chat-test--with-fake t
    (with-current-buffer (beeper-chat-test--open (beeper-patch-features-test--request))
      (should (equal (beeper-patch-features-test--input-area) beeper-patch-features-test--bar))
      (should-not (string-search beeper-input-prompt (buffer-string)))
      (goto-char (point-max))
      (should-error (insert "x") :type 'text-read-only)
      (should-error (beeper-input-send) :type 'user-error)
      (should-error (beeper-msg-reply (ewoc-data (ewoc-nth beeper-chat--ewoc 0)))
                    :type 'user-error)
      (search-backward "[Decline]")
      (should (eq (button-get (button-at (point)) 'beeper-input-command)
                  #'beeper-chat-decline-request))
      (should (eq (key-binding (kbd "RET")) #'push-button))
      ;; The history keeps its own keys.
      (beeper-chat--goto-node (ewoc-nth beeper-chat--ewoc 0))
      (should (eq (key-binding "d") #'beeper-msg-delete)))))

(ert-deftest beeper-patch-features-test-bar-stock ()
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-patch-features-test--request)))
      (with-current-buffer (beeper-chat-test--open id)
        ;; A stock server does not say which chats are requests.
        (should-not (beeper-chat-request-p (beeper-chat-buffer-chat)))
        (should (string-suffix-p beeper-input-prompt (buffer-string)))
        ;; A request on a server whose patch is missing or too old.
        (beeper-patch-features-test--make-request id)
        (should (equal (beeper-patch-features-test--input-area)
                       beeper-patch-features-test--stock-bar))
        (should-not (next-button beeper-chat--input-start))
        ;; The history is still readable and the commands say why not.
        (should (> (hash-table-count beeper-chat--nodes) 0))
        (beeper-fake-clear-requests)
        (pcase-dolist (`(,command . ,refusal)
                       '((beeper-chat-accept-request . "Accepting a message request")
                         (beeper-chat-delete . "Deleting a chat")))
          (should (equal (cadr (should-error
                                (beeper-patch-features-test--answering t
                                  (funcall command (beeper-chat-buffer-chat)))
                                :type 'user-error))
                         (concat refusal " needs the beeper.el server patch"))))
        (beeper-test-no-writes)))))

(ert-deftest beeper-patch-features-test-group-request-bar ()
  (beeper-chat-test--with-fake t
    (let ((id (beeper-chat-test--titled "Household 👨‍👩‍👧")))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-patch-features-test--make-request id)
        ;; The server blocks only in direct chats.
        (should (string-suffix-p "\n[Accept] [Decline]\n" (buffer-string)))
        (should-error (beeper-chat-block (beeper-store-chat id))
                      :type 'user-error)))))

;;;; Message requests: accept, decline, block

(ert-deftest beeper-patch-features-test-accept ()
  (beeper-chat-test--with-fake t
    (let ((id (beeper-patch-features-test--request)))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-fake-clear-requests)
        (goto-char (point-max))
        ;; Saying no sends nothing.
        (let ((asked (beeper-patch-features-test--answering nil
                       (execute-kbd-macro "a"))))
          (should (equal asked '("Accept the message request from +1 555-0134 \
and move it to your inbox? "))))
        (should-not (beeper-test-writes))
        (should (equal (beeper-patch-features-test--input-area) beeper-patch-features-test--bar))
        ;; Saying yes accepts; the bar stays until the chat comes back.
        (beeper-patch-features-test--answering t
          (execute-kbd-macro "a"))
        (beeper-test-wait-message "Request accepted")
        (beeper-test-wait
         (lambda () (not (beeper-chat-request-p (beeper-store-chat id)))))
        (should (= (length (beeper-patch-features-test--requests
                            "POST" "/accept\\'"))
                   1))
        (should (= (length (beeper-test-writes)) 1))
        (beeper-test-wait
         (lambda () (string-suffix-p beeper-input-prompt (buffer-string))))
        (should (equal (beeper-input-text) ""))
        (should (= (point) (point-max)))
        (insert "hello")
        (should (equal (beeper-input-text) "hello"))))))

(ert-deftest beeper-patch-features-test-decline ()
  (beeper-chat-test--with-fake t
    (let* ((id (beeper-patch-features-test--request))
           (buffer (beeper-chat-test--open id)))
      (with-current-buffer buffer
        (beeper-fake-clear-requests)
        (goto-char (point-max))
        ;; Saying no keeps the chat and its buffer.
        (beeper-patch-features-test--answering nil
          (execute-kbd-macro "d"))
        (beeper-test-no-writes)
        (should (buffer-live-p buffer))
        (should (equal (beeper-patch-features-test--answering t
                         (execute-kbd-macro "d"))
                       '("On most networks declining deletes the chat.  \
Decline the message request from +1 555-0134? ")))
        (beeper-test-wait-message "Request declined")
        (beeper-test-wait (lambda () (not (buffer-live-p buffer)))))
      (should-not (beeper-store-chat id))
      (should-not (beeper-store-chat-buffer id))
      (should (= (length (beeper-patch-features-test--requests
                          "POST" "/decline\\'"))
                 1))
      (should (= (length (beeper-test-writes)) 1)))))

(ert-deftest beeper-patch-features-test-block-and-report ()
  (beeper-chat-test--with-fake t
    (let ((id (beeper-patch-features-test--request)))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-fake-clear-requests)
        (goto-char (point-max))
        ;; The message comes from the answer, so the request is logged
        ;; by then.
        (should (equal (beeper-patch-features-test--answering t
                         (execute-kbd-macro "b"))
                       '("Block +1 555-0134 on WhatsApp, so that they \
cannot message you? ")))
        (beeper-test-wait-message "Blocked +1 555-0134")
        (should (equal (mapcar (lambda (r) (plist-get r :body))
                               (beeper-patch-features-test--requests
                                "POST" "/block\\'"))
                       '(((reportSpam . :false)))))
        (beeper-fake-clear-requests)
        (should (equal (beeper-patch-features-test--answering t
                         (execute-kbd-macro "r"))
                       '("Report +1 555-0134 as spam to WhatsApp and \
block them? ")))
        (beeper-test-wait-message "Reported +1 555-0134 as spam and blocked them")
        (should (equal (mapcar (lambda (r) (plist-get r :body))
                               (beeper-patch-features-test--requests
                                "POST" "/block\\'"))
                       '(((reportSpam . t)))))
        ;; Saying no says so and sends nothing.
        (beeper-fake-clear-requests)
        (setq beeper-test-messages nil)
        (beeper-patch-features-test--answering nil
          (execute-kbd-macro "b")
          (execute-kbd-macro "r"))
        (should (equal beeper-test-messages '("Not reported" "Not blocked")))
        (beeper-test-no-writes)))))

(ert-deftest beeper-patch-features-test-block-where-network-can ()
  "Block and report are offered only where the network can do them."
  (beeper-chat-test--with-fake t
    ;; Discord blocks, but takes no spam reports.
    (let ((id (beeper-chat-test--titled "nightowl")))
      (with-current-buffer (beeper-chat-test--open id)
        (should (string-suffix-p "\n[Accept] [Decline] [Block]\n"
                                 (buffer-string)))
        (beeper-fake-clear-requests)
        (goto-char (point-max))
        (should (equal (cadr (should-error
                              (beeper-patch-features-test--answering t
                                (execute-kbd-macro "r"))
                              :type 'user-error))
                       "Spam cannot be reported on Discord, only blocked"))
        (beeper-test-no-writes)))
    ;; A network that can do neither.
    (let* ((id (beeper-patch-features-test--request))
           (chat (copy-sequence (beeper-store-chat id))))
      (with-current-buffer (beeper-chat-test--open id)
        ;; After opening's own fetch of the chat.
        (beeper-test-wait-idle)
        (setf (beeper-chat-can-block-p chat) nil
              (beeper-chat-can-report-spam-p chat) nil)
        (beeper-store-put-chat chat)
        (should (string-suffix-p "\n[Accept] [Decline]\n" (buffer-string)))
        (beeper-fake-clear-requests)
        (goto-char (point-max))
        (dolist (key '("b" "r"))
          (should (equal (cadr (should-error
                                (beeper-patch-features-test--answering t
                                  (execute-kbd-macro key))
                                :type 'user-error))
                         "Blocking is not possible on WhatsApp")))
        (beeper-test-no-writes)))))

(ert-deftest beeper-patch-features-test-refused-while-disconnected ()
  (beeper-chat-test--with-fake t
    (let ((id (beeper-patch-features-test--request)))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-fake-clear-requests)
        (let* ((chat (beeper-chat-buffer-chat))
               (beeper-connection-state 'reconnecting)
               (asked (beeper-patch-features-test--answering t
                        (dolist (command '(beeper-chat-accept-request
                                           beeper-chat-decline-request
                                           beeper-chat-block
                                           beeper-chat-report-spam
                                           beeper-chat-delete))
                          (should (string-prefix-p
                                   "Not connected"
                                   (cadr (should-error (funcall command chat)
                                                       :type 'user-error))))))))
          (should-not asked))
        (beeper-test-no-writes)))))

;;;; Message requests: the chat list

(ert-deftest beeper-patch-features-test-root-accept ()
  (beeper-chat-test--with-fake t
    (let ((id (beeper-patch-features-test--request)))
      (beeper-patch-features-test--with-root
        (beeper-fake-clear-requests)
        (beeper-patch-features-test--goto-chat-line id)
        (should (equal (beeper-patch-features-test--answering nil
                         (execute-kbd-macro (kbd "m a")))
                       '("Accept the message request from +1 555-0134 \
and move it to your inbox? ")))
        (should-not (beeper-test-writes))
        (beeper-patch-features-test--answering t
          (execute-kbd-macro (kbd "m a")))
        (beeper-test-wait
         (lambda () (not (beeper-chat-request-p (beeper-store-chat id)))))
        (should (= (length (beeper-patch-features-test--requests
                            "POST" "/accept\\'"))
                   1))
        (should (equal (plist-get (car (beeper-test-writes)) :path)
                       (format "/beeper-el/chats/%s/accept" id)))
        (beeper-root--flush)
        (should-not (gethash id beeper-root--nodes))))))

;;;; Deleting a chat

(defun beeper-patch-features-test--deletes ()
  "Return the query of each request to delete a chat, oldest first."
  (mapcar (lambda (r) (plist-get r :query))
          (seq-filter (lambda (r)
                        (and (equal (plist-get r :method) "DELETE")
                             (string-match-p "\\`/beeper-el/chats/[^/]+\\'"
                                             (plist-get r :path))))
                      (beeper-fake-requests))))

(defun beeper-patch-features-test--allow-delete (id for-me for-everyone)
  "Store a copy of chat ID deletable FOR-ME and FOR-EVERYONE, as said."
  (let ((chat (copy-sequence (beeper-store-chat id))))
    (setf (beeper-chat-capabilities chat)
          `((deleteChat . ,for-me) (deleteChatForEveryone . ,for-everyone)
            ,@(beeper-chat-capabilities chat)))
    (beeper-store-put-chat chat)))

(ert-deftest beeper-patch-features-test-delete ()
  "Deleting for yourself asks once, then the chat and its buffer go."
  (beeper-chat-test--with-fake t
    (let* ((id (beeper-chat-test--titled "Tobias Barker"))
           (buffer (beeper-chat-test--open id))
           (kill-ring nil))
      (with-current-buffer buffer
        (beeper-fake-clear-requests)
        (goto-char (point-max))
        (insert "unsent words")
        ;; Saying no sends nothing.
        (should (equal (beeper-patch-features-test--answering nil
                         (execute-kbd-macro (kbd "C-c C-t k")))
                       '("Permanently delete Tobias Barker on WhatsApp, \
for you only? ")))
        (should (member "Not deleted" beeper-test-messages))
        (beeper-test-wait-idle)
        (should-not (beeper-patch-features-test--deletes))
        (beeper-patch-features-test--answering t
          (execute-kbd-macro (kbd "C-c C-t k"))))
      (beeper-test-wait (lambda () (not (buffer-live-p buffer))))
      (should-not (beeper-store-chat id))
      (should (equal (beeper-patch-features-test--deletes)
                     '((("forEveryone" . "false")))))
      (should (equal kill-ring '("unsent words")))
      (should (member "Deleted Tobias Barker.  Your unsent text is on \
the kill ring" beeper-test-messages)))))

(ert-deftest beeper-patch-features-test-delete-for-everyone ()
  "A chat deletable both ways asks which; one only for everyone does not."
  (beeper-chat-test--with-fake t
    (let ((id (beeper-chat-test--titled "Book club 📚")))
      (beeper-patch-features-test--allow-delete id t t)
      (beeper-fake-clear-requests)
      (should (equal (beeper-patch-features-test--answering nil
                       (beeper-chat-delete (beeper-store-chat id)))
                     '("Delete Book club 📚 for everyone in it, not only for you? "
                       "Permanently delete Book club 📚 on WhatsApp, for you only? ")))
      (beeper-patch-features-test--allow-delete id nil t)
      (should (equal (beeper-patch-features-test--answering nil
                       (beeper-chat-delete (beeper-store-chat id)))
                     '("Permanently delete Book club 📚 on WhatsApp, for everyone \
in it? ")))
      (beeper-test-no-writes)
      (beeper-patch-features-test--allow-delete id t t)
      (beeper-patch-features-test--answering t
        (beeper-chat-delete (beeper-store-chat id)))
      (beeper-test-wait-message "Deleted Book club 📚")
      (should-not (beeper-store-chat id))
      (should (equal (beeper-patch-features-test--deletes)
                     '((("forEveryone" . "true"))))))))

(ert-deftest beeper-patch-features-test-delete-refused ()
  "Merged chats, chats that cannot be deleted and failures delete nothing."
  (beeper-chat-test--with-fake t
    (let ((signal (beeper-store-chat
                   (beeper-chat-test--titled "Katherine Lowe")))
          (merged (beeper-test-merged-chat "Sophie Morgan")))
      (beeper-fake-clear-requests)
      (should (equal
               (beeper-patch-features-test--answering t
                 (should (equal (cadr (should-error (beeper-chat-delete signal)
                                                    :type 'user-error))
                                "Katherine Lowe cannot be deleted on Signal"))
                 (should (equal (cadr (should-error (beeper-chat-delete merged)
                                                    :type 'user-error))
                                "A merged chat cannot be deleted; unmerge it first")))
               nil))
      (beeper-test-no-writes)
      ;; The server's refusal is reported, and the chat stays.
      (let* ((id (beeper-chat-test--titled "Tobias Barker"))
             (buffer (beeper-chat-test--open id)))
        (remhash id beeper-fake--chats)
        (beeper-patch-features-test--answering t
          (beeper-chat-delete (beeper-store-chat id)))
        (beeper-test-wait-message
         (format "Beeper: could not delete the chat: Chat not found: %s (404)"
                 id))
        (should (beeper-store-chat id))
        (should (buffer-live-p buffer))))))

;;;; Polls

(defun beeper-patch-features-test--goto-poll ()
  "Move point to the first poll part in the buffer; return its message."
  (goto-char (point-min))
  (while (and (not (eq (car-safe (get-text-property (point) 'beeper-msg-part))
                       'poll))
              (< (point) (point-max)))
    (goto-char (next-single-property-change (point) 'beeper-msg-part nil
                                            (point-max))))
  (or (cdr (get-text-property (point) 'beeper-msg-part))
      (error "No poll in the buffer")))

(defun beeper-patch-features-test--poll-msg (title)
  "Return the ID of the poll message in the fake chat titled TITLE."
  (alist-get 'id (seq-find (lambda (m) (assq 'poll m))
                           (beeper-fake-messages
                            (beeper-chat-test--titled title)))))

(defun beeper-patch-features-test--open-poll (title)
  "Open the chat titled TITLE at its poll and move point onto the poll."
  (let ((buffer (beeper-chat-test--open (beeper-chat-test--titled title)
                                        (beeper-patch-features-test--poll-msg title))))
    (set-buffer buffer)
    (beeper-patch-features-test--goto-poll)
    buffer))

(defun beeper-patch-features-test--self-voted-p (msg-id answer-id)
  "Return non-nil if the buffer's copy of MSG-ID has the user's vote for ANSWER-ID."
  (let ((node (gethash msg-id beeper-chat--nodes)))
    (and node
         (member "@robin-hale:beeper.com"
                 (cdr (assoc answer-id (beeper-poll-responses
                                        (beeper-msg-poll (ewoc-data node)))))))))

(ert-deftest beeper-patch-features-test-poll-vote-single ()
  (beeper-chat-test--with-fake t
    (with-current-buffer (beeper-patch-features-test--open-poll "Household 👨‍👩‍👧")
      (let ((msg (beeper-msg-at-point))
            prompts collections)
        (beeper-fake-clear-requests)
        (should (eq (key-binding "v") #'beeper-msg-poll-voters))
        (with-current-buffer (save-window-excursion (beeper-msg-details))
          (should (string-search "Poll: What shall we cook for lunch?\n  Soup: 1 (" (buffer-string)))
          (kill-buffer))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt table &rest _)
                     (push prompt prompts)
                     (push (cons (all-completions "" table)
                                 (mapcar (completion-metadata-get
                                          (completion-metadata "" table nil)
                                          'annotation-function)
                                         (all-completions "" table)))
                           collections)
                     (if (cdr prompts) "Withdraw my vote" "Pizza 🍕"))))
          (execute-kbd-macro (kbd "RET"))
          (beeper-test-wait-message "Voted for Pizza 🍕")
          (beeper-test-wait
           (lambda () (beeper-patch-features-test--self-voted-p
                       (beeper-msg-id msg) "opt-pizza")))
          (should (equal (car prompts) "Vote in \"What shall we cook for lunch?\": "))
          (should (equal (car collections)
                         '(("Soup" "Dumplings" "Pizza 🍕")
                           "  1 vote" "  2 votes" "  0 votes")))
          (should (equal (mapcar (lambda (r) (plist-get r :body))
                                 (beeper-patch-features-test--requests
                                  "POST" "/poll-vote\\'"))
                         '(((answerIDs . ["opt-pizza"])))))
          (should (string-match-p (format "/messages/%s/poll-vote\\'"
                                          (beeper-msg-id msg))
                                  (plist-get (car (beeper-test-writes))
                                             :path)))
          ;; Voting again offers to withdraw, marking the current vote.
          (beeper-fake-clear-requests)
          (beeper-patch-features-test--goto-poll)
          (execute-kbd-macro (kbd "RET"))
          (beeper-test-wait-message "Vote withdrawn")
          (beeper-test-wait
           (lambda () (not (beeper-patch-features-test--self-voted-p
                            (beeper-msg-id msg)
                            "opt-pizza"))))
          (should (equal (car prompts)
                         "Vote in \"What shall we cook for lunch?\" (yours: Pizza 🍕): "))
          (should (equal (car collections)
                         '(("Soup" "Dumplings" "Pizza 🍕" "Withdraw my vote")
                           "  1 vote" "  2 votes" "  1 vote, your vote" nil)))
          (should (equal (mapcar (lambda (r) (plist-get r :body))
                                 (beeper-patch-features-test--requests
                                  "POST" "/poll-vote\\'"))
                         '(((answerIDs . []))))))))))

(ert-deftest beeper-patch-features-test-poll-vote-multiple ()
  (beeper-chat-test--with-fake t
    ;; The world's poll with two choices has ended; reopen it.
    (let* ((chat-id (beeper-chat-test--titled "Climbing crew 🧗"))
           (stored (seq-find (lambda (m) (alist-get '_poll m))
                             (beeper-fake--chat-messages chat-id))))
      (beeper-fake--set (alist-get '_poll stored) 'isFinal :false))
    (with-current-buffer (beeper-patch-features-test--open-poll "Climbing crew 🧗")
      (let ((msg (beeper-msg-at-point))
            (answer nil)
            prompts)
        (beeper-fake-clear-requests)
        (cl-letf (((symbol-function 'completing-read-multiple)
                   (lambda (prompt _table &rest _)
                     (push prompt prompts)
                     answer)))
          ;; More than allowed is refused before sending.
          (setq answer '("Tuesday" "Thursday" "Saturday"))
          (should (equal (cadr (should-error (beeper-msg-poll-vote)
                                             :type 'user-error))
                         "Choose at most 2 answers"))
          (should (equal (car prompts)
                         "Vote in \"Which day works for the gym?\", up to 2 \
(yours: Thursday, Saturday): "))
          (setq answer nil)
          (should-error (beeper-msg-poll-vote) :type 'user-error)
          (setq answer '("Withdraw my vote" "Tuesday"))
          (should-error (beeper-msg-poll-vote) :type 'user-error)
          (should-not (beeper-test-writes))
          (setq answer '("Tuesday" "Thursday"))
          (execute-kbd-macro (kbd "RET"))
          (beeper-test-wait-message "Voted for Tuesday, Thursday")
          (beeper-test-wait
           (lambda () (beeper-patch-features-test--self-voted-p
                       (beeper-msg-id msg) "1")))
          (should (equal (mapcar (lambda (r) (plist-get r :body))
                                 (beeper-patch-features-test--requests
                                  "POST" "/poll-vote\\'"))
                         '(((answerIDs . ["1" "2"])))))
          (should-not (beeper-patch-features-test--self-voted-p (beeper-msg-id msg) "3"))
          ;; Withdrawing.
          (beeper-fake-clear-requests)
          (beeper-patch-features-test--goto-poll)
          (setq answer '("Withdraw my vote"))
          (beeper-msg-poll-vote)
          (beeper-test-wait
           (lambda () (beeper-patch-features-test--requests
                       "POST" "/poll-vote\\'")))
          (should (equal (plist-get (car (beeper-patch-features-test--requests
                                          "POST" "/poll-vote\\'"))
                                    :body)
                         '((answerIDs . [])))))))))

(ert-deftest beeper-patch-features-test-poll-closed-or-disconnected ()
  "A closed poll, or no connection, refuses a vote before asking for it."
  (beeper-chat-test--with-fake t
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (error "Asked")))
              ((symbol-function 'completing-read-multiple)
               (lambda (&rest _) (error "Asked"))))
      (with-current-buffer (beeper-patch-features-test--open-poll "Climbing crew 🧗")
        (beeper-fake-clear-requests)
        (should (equal (cadr (should-error (execute-kbd-macro (kbd "RET"))
                                           :type 'user-error))
                       "This poll is closed")))
      (with-current-buffer (beeper-patch-features-test--open-poll "Household 👨‍👩‍👧")
        (let ((beeper-connection-state 'reconnecting))
          (should (equal (cadr (should-error (beeper-msg-poll-vote)
                                             :type 'user-error))
                         "Not connected; not voted")))))
    (beeper-test-no-writes)))

(ert-deftest beeper-patch-features-test-poll-stock ()
  (beeper-chat-test--with-fake nil
    (let* ((chat-id (beeper-chat-test--titled "Household 👨‍👩‍👧"))
           (poll-id (alist-get 'id (seq-find
                                    (lambda (m) (equal (alist-get 'text m)
                                                       "What shall we cook for lunch?"))
                                    (beeper-fake-messages chat-id)))))
      (with-current-buffer (beeper-chat-test--open chat-id poll-id)
        ;; The poll is a plain line of text, with nothing to vote on.
        (should-not (beeper-msg-poll (ewoc-data (gethash poll-id beeper-chat--nodes))))
        (should-error (beeper-patch-features-test--goto-poll))))))

;;;; Event IDs

(defun beeper-patch-features-test--event (msg-id)
  "Return the event ID of loaded message MSG-ID."
  (alist-get 'eventID (beeper-msg-raw (ewoc-data (gethash msg-id
                                                          beeper-chat--nodes)))))

(ert-deftest beeper-patch-features-test-event-id-deletions ()
  (beeper-chat-test--in-big-chat (id :patched t)
    (let* ((target (car (last (beeper-chat-test--ids))))
           (event (beeper-patch-features-test--event target)))
      (beeper-fake-clear-requests)
      ;; Unknown event IDs are not this buffer's messages.
      (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                          (ids . ["$not-loaded-here"])))
      (beeper-test-wait-idle)
      (should-not (beeper-patch-features-test--requests "GET" "/messages/"))
      ;; A loaded message's event ID refetches that message.
      (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                          (ids . [,event])))
      (beeper-test-wait
       (lambda () (beeper-patch-features-test--requests "GET" "/messages/")))
      (beeper-test-wait-idle)
      (should (equal (mapcar (lambda (r) (plist-get r :path))
                             (beeper-patch-features-test--requests "GET" "/messages/"))
                     (list (format "/v1/chats/%s/messages/%s" id target))))
      (should (gethash target beeper-chat--nodes)))))

(ert-deftest beeper-patch-features-test-event-id-reply-target ()
  (beeper-chat-test--in-big-chat (id :patched t)
    (let* ((target (nth 3 (beeper-chat-test--ids)))
           (event (beeper-patch-features-test--event target))
           (target-msg (ewoc-data (gethash target beeper-chat--nodes)))
           (reply nil))
      (beeper-fake-clear-requests)
      (setq reply (alist-get 'id (beeper-fake-receive
                                  id "Answering that" :reply-to event)))
      (beeper-test-wait (lambda () (gethash reply beeper-chat--nodes)))
      (beeper-test-wait-idle)
      ;; Resolved from the loaded message, without a request.
      (should-not (beeper-patch-features-test--requests "GET" "/messages/"))
      (should-not (gethash event beeper-chat--targets))
      (let ((text (beeper-chat-test--node-text reply)))
        (should (string-match-p "↳" text))
        (should (string-search (beeper-html-preview
                                (beeper-msg-text target-msg))
                               text)))
      ;; M-g r jumps to it.
      (beeper-chat--goto-node (gethash reply beeper-chat--nodes))
      (beeper-chat-goto-reply-target)
      (should (equal (beeper-chat-test--id-at-point) target))
      (should-not (beeper-patch-features-test--requests "GET" "/messages/")))))

(ert-deftest beeper-patch-features-test-goto-event-id ()
  (beeper-chat-test--in-big-chat (id :patched t)
    ;; A loaded message: no request.
    (let* ((target (nth 5 (beeper-chat-test--ids)))
           (event (beeper-patch-features-test--event target)))
      (beeper-fake-clear-requests)
      (goto-char (point-max))
      (beeper-chat-goto-message event)
      (should (equal (beeper-chat-test--id-at-point) target))
      (should-not (beeper-fake-requests)))
    ;; One far older: the history is loaded around it.
    (let* ((old (nth 10 (beeper-fake-messages id)))
           (old-id (alist-get 'id old)))
      (should-not (gethash old-id beeper-chat--nodes))
      (beeper-chat-goto-message (alist-get 'eventID old))
      (beeper-test-wait
       (lambda () (and (gethash old-id beeper-chat--nodes)
                       (null beeper-chat--loading))))
      (should (equal (beeper-chat-test--id-at-point) old-id)))))

;;;; Requests are not written to before they are accepted

(ert-deftest beeper-patch-features-test-request-not-auto-marked-read ()
  (beeper-chat-test--with-fake t
    (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
              ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
      (let ((beeper-chat-auto-mark-read t)
            (id (beeper-patch-features-test--request)))
        (should (> (beeper-chat-unread-count (beeper-store-chat id)) 0))
        (beeper-fake-clear-requests)
        (with-current-buffer (beeper-chat-test--open id)
          (beeper-chat--post-command)
          (beeper-test-wait-idle beeper-chat--read-delay)
          (should-not beeper-chat--read-timer)
          (should-not (beeper-test-writes))
          ;; Marking read by hand asks first.
          (should (equal (beeper-patch-features-test--answering nil
                           (beeper-chat-mark-read))
                         '("This is a message request; marking it read \
may tell the sender you saw it.  Mark it read? ")))
          (should (equal (beeper-patch-features-test--answering nil
                           (beeper-chat-mark-all-read (beeper-chat-buffer-chat)))
                         '("This is a message request; marking it read \
may tell the sender you saw it.  Mark it read? ")))
          (beeper-test-no-writes)
          (beeper-patch-features-test--answering t
            (beeper-chat-mark-read))
          (beeper-test-wait
           (lambda () (beeper-patch-features-test--requests "POST" "/read\\'"))))))))

(ert-deftest beeper-patch-features-test-request-not-a-target ()
  (beeper-chat-test--with-fake t
    (let* ((request (beeper-store-chat (beeper-patch-features-test--request)))
           (title (beeper-chat-title request)))
      (should-not (rassq request (beeper-msg--chat-candidates)))
      (should-not (cl-find title (beeper-msg--chat-candidates)
                           :key #'car :test #'string-prefix-p))
      (let ((offered nil))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (setq offered (all-completions "" table))
                     (car offered))))
          (beeper-input--read-chat))
        (should offered)
        (should-not (cl-find title offered :test #'string-prefix-p))))))

(ert-deftest beeper-patch-features-test-request-refuses-react-and-vote ()
  (beeper-chat-test--with-fake t
    (with-current-buffer (beeper-chat-test--open
                          (beeper-patch-features-test--request))
      (beeper-fake-clear-requests)
      (should (equal (cadr (should-error
                            (beeper-msg-react
                             (ewoc-data (ewoc-nth beeper-chat--ewoc 0)) "👍")
                            :type 'user-error))
                     "This is a message request; accept it first")))
    (with-current-buffer (beeper-patch-features-test--open-poll
                          "Household 👨‍👩‍👧")
      (beeper-patch-features-test--make-request beeper-chat--id)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (error "Asked"))))
        (should (equal (cadr (should-error (beeper-msg-poll-vote)
                                           :type 'user-error))
                       "This is a message request; accept it first"))))
    (beeper-test-no-writes)))

;;;; Chats the user is no longer in

(defun beeper-patch-features-test--set-self-exited (chat-id exited)
  "Mark the user's own participant of CHAT-ID on the fake as EXITED."
  (let ((self (beeper-fake--self-id (gethash chat-id beeper-fake--chats))))
    (beeper-fake-update-chat
     chat-id
     `((participants
        . ,(vconcat
            (mapcar (lambda (p)
                      (if (equal (alist-get 'id p) self)
                          (cons (cons 'hasExited (if exited t :false))
                                (assq-delete-all 'hasExited (copy-alist p)))
                        p))
                    (beeper-fake--participants
                     (gethash chat-id beeper-fake--chats)))))))))

(ert-deftest beeper-patch-features-test-exited-chat ()
  (beeper-chat-test--with-fake t
    (let ((id (beeper-chat-test--titled "Book club 📚")))
      (with-current-buffer (beeper-chat-test--open id)
        (should (string-suffix-p beeper-input-prompt (buffer-string)))
        (beeper-patch-features-test--set-self-exited id t)
        (beeper-test-wait (lambda () (beeper-chat-exited-p (beeper-store-chat id))))
        ;; The input gives way to a notice, as for a read-only chat.
        (beeper-test-wait (lambda () (string-suffix-p "You are no longer in this chat.\n"
                                                      (buffer-string))))
        (should-not (string-search beeper-input-prompt
                                   (beeper-patch-features-test--input-area)))
        (goto-char (point-max))
        (should-error (insert "x") :type 'text-read-only)
        (should (equal (cadr (should-error (beeper-input-send) :type 'user-error))
                       "You are no longer in this chat"))
        (beeper-fake-clear-requests)
        (should (equal (cadr (should-error
                              (beeper-msg-react
                               (ewoc-data (ewoc-nth beeper-chat--ewoc 0)) "👍")
                              :type 'user-error))
                       "You are no longer in this chat"))
        ;; Nothing is offered as somewhere to send or forward to.
        (should-not (rassq (beeper-store-chat id) (beeper-msg--chat-candidates)))
        ;; The list shows it in the brackets of a read-only chat.
        (should (eq (beeper-root--chat-kind (beeper-store-chat id)) 'read-only))
        (beeper-test-no-writes)
        ;; Added back, the input returns.  The fake, like the server,
        ;; drops a repeat of the same event within its debounce window.
        (beeper-test-wait-idle beeper-fake--dedupe-seconds)
        (beeper-patch-features-test--set-self-exited id nil)
        (beeper-test-wait (lambda () (string-suffix-p beeper-input-prompt
                                                      (buffer-string))))
        (should-not (beeper-chat-exited-p (beeper-store-chat id)))))))

(ert-deftest beeper-patch-features-test-exited-menu ()
  "The message menu offers nothing that writes into a chat left."
  (beeper-chat-test--with-fake t
    (let ((id (beeper-chat-test--titled "Book club 📚")))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-fake-receive id "mine")
        (beeper-test-wait (lambda () (seq-find (lambda (m) (equal (beeper-msg-text m) "mine"))
                                               (beeper-chat-test--msgs))))
        ;; A message of the user's own, just sent, so that every write
        ;; is offered before.
        (let ((mine (copy-sequence
                     (seq-find (lambda (m) (equal (beeper-msg-text m) "mine"))
                               (beeper-chat-test--msgs))))
              (writes '(reply react edit delete)))
          (setf (beeper-msg-sender-p mine) t)
          (should (seq-every-p (lambda (a) (beeper-msg-can-p a mine)) writes))
          (beeper-patch-features-test--set-self-exited id t)
          (beeper-test-wait (lambda () (beeper-chat-exited-p (beeper-store-chat id))))
          (should-not (seq-some (lambda (a) (beeper-msg-can-p a mine)) writes))
          ;; What only reads the message stays.
          (should (seq-every-p (lambda (a) (beeper-msg-can-p a mine))
                               '(forward copy-text details))))))))

;;;; Poll labels

(ert-deftest beeper-patch-features-test-poll-labels-unique ()
  (let* ((poll (beeper-poll--make
                :answers '(("a" . "A (3)") ("b" . "A") ("c" . "A") ("d" . "")
                           ("e" . "") ("f" . "Withdraw my vote"))))
         (labels (beeper-msg--poll-labels poll)))
    (should (equal (mapcar #'cdr labels) '("a" "b" "c" "d" "e" "f")))
    (should (= (length (delete-dups (mapcar #'car labels))) 6))
    (should-not (assoc "Withdraw my vote" labels))
    (should-not (assoc "" labels))
    (should (equal (cdr (assoc "A" labels)) "b"))))

;;;; Reconnecting to a server that lost the patch

(ert-deftest beeper-patch-features-test-reconnect-refetches-patch ()
  (beeper-chat-test--with-fake t
    (should (beeper-store-patched-p))
    (unwind-protect
        (progn
          ;; The server restarts without the patch.
          (setq beeper-fake--patched nil)
          (beeper-test-reconnect)
          (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))
          (should-not (beeper-store-patched-p))
          ;; And again with it.
          (setq beeper-fake--patched t)
          (beeper-test-reconnect)
          (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))
          (should (beeper-store-patched-p)))
      (setq beeper-fake--patched t))))

(ert-deftest beeper-patch-features-test-unknown-event-refetched-when-unindexed ()
  (beeper-chat-test--with-fake t
    (let* ((id (beeper-chat-test--big-chat))
           (stored (car (last (beeper-fake--chat-messages id))))
           (event (alist-get '_eventID stored)))
      ;; The newest message arrives without its event ID.
      (beeper-fake--unset stored '_eventID)
      (with-current-buffer (beeper-chat-test--open id)
        (should (gethash (alist-get 'id stored) beeper-chat--nodes))
        (beeper-fake-clear-requests)
        (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                            (ids . [,event])))
        (beeper-test-wait
         (lambda () (beeper-patch-features-test--requests
                     "GET" (regexp-quote event))))))))

(ert-deftest beeper-patch-features-test-held-events-refetched ()
  (beeper-chat-test--in-big-chat (id :patched t)
    (let* ((served (car (last (beeper-fake-messages id))))
           (held (beeper-api-msg (copy-tree served)))
           (fetched (lambda () (beeper-patch-features-test--requests
                                "GET" "/messages/"))))
      ;; A forward page is on its way and a live message is held.
      (setf (beeper-msg-id held) "held-1"
            (alist-get 'eventID (beeper-msg-raw held)) "$held-event")
      (setq beeper-chat--loading 'newer
            beeper-chat--held (list (cons held nil)))
      (beeper-fake-clear-requests)
      (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                          (ids . ["$held-event" "$not-yet-seen"])))
      (beeper-test-wait (lambda () (= (length (funcall fetched)) 2)))
      (should (equal (sort (mapcar (lambda (r) (plist-get r :path))
                                   (funcall fetched))
                           #'string<)
                     (list (format "/v1/chats/%s/messages/$not-yet-seen" id)
                           (format "/v1/chats/%s/messages/held-1" id))))
      (setq beeper-chat--loading nil
            beeper-chat--held nil))))

(provide 'beeper-patch-features-test)

;;;; Drafts shared with other devices

(defun beeper-patch-features-test--draft-syncs ()
  "Return the enabled values of the fake's drafts/sync requests, oldest first."
  (mapcar (lambda (r) (alist-get 'enabled (plist-get r :body)))
          (seq-filter
           (lambda (r) (equal (plist-get r :path) "/beeper-el/drafts/sync"))
           (beeper-fake-requests))))

(ert-deftest beeper-patch-features-test-draft-sync-told ()
  "A patched server is told on connecting, and when the option is set."
  (let ((beeper-sync-drafts nil))
    (beeper-test-with-fake (:patched t :connect nil)
      (beeper-store-connect)
      (beeper-test-wait #'beeper-test-ready-p)
      (beeper-test-wait-idle)
      (should (equal (beeper-patch-features-test--draft-syncs) '(:false)))
      (customize-set-variable 'beeper-sync-drafts t)
      (beeper-test-wait-idle)
      (should (equal (beeper-patch-features-test--draft-syncs) '(:false t)))))
  (beeper-test-with-fake (:connect nil)
    (beeper-store-connect)
    (beeper-test-wait #'beeper-test-ready-p)
    (beeper-test-wait-idle)
    (should-not (beeper-patch-features-test--draft-syncs))))

(ert-deftest beeper-patch-features-test-draft-from-elsewhere ()
  "A draft from another device fills an input with nothing typed since."
  (beeper-chat-test--with-fake t
    (let* ((id (beeper-input-test--chat))
           (beeper-input-save-draft t)
           (buffer (beeper-chat-test--open id))
           (elsewhere (lambda (html)
                        (beeper-fake--set (gethash id beeper-fake--chats) 'draft
                                          (and html `((text . ,html))))
                        (beeper-store-refresh-chat id)
                        (beeper-test-wait-idle))))
      (with-current-buffer buffer
        (funcall elsewhere "<p>From the <strong>phone</strong></p>")
        (should (equal (beeper-input-text) "From the **phone**"))
        ;; Cleared there: cleared here.
        (funcall elsewhere nil)
        (should (equal (beeper-input-text) ""))
        ;; Typed here and not yet saved: left alone.
        (beeper-input-test--type "mine")
        (funcall elsewhere "<p>Theirs</p>")
        (should (equal (beeper-input-text) "mine"))
        ;; Saved here: the server's answer does not rewrite the input.
        (beeper-input-test--type "  *x*")
        (switch-to-buffer (get-buffer-create "*elsewhere*"))
        (beeper-input--on-window-change nil)
        (beeper-test-wait-idle)
        (with-current-buffer buffer
          (should (equal beeper-input--draft "mine  *x*"))
          (should (beeper-chat-draft (beeper-store-chat id)))
          (should (equal (beeper-input-text) "mine  *x*")))))))

;;; beeper-patch-features-test.el ends here
