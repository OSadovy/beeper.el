;;; beeper-msg-actions-test.el --- Message commands against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; The commands that act on messages, run against test/beeper-fake.el.
;; Messages are built from the fake's own records, so the commands see
;; what a chat buffer would hold.  Prompts are answered by stubbing
;; `completing-read' and `yes-or-no-p'.  The input area is stubbed: its
;; reply and edit functions belong to beeper-input.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-msg)
(require 'beeper-chat)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defun beeper-msg-actions-test--summary ()
  "Return the writes as a list of \"METHOD PATH\" strings."
  (mapcar (lambda (r) (concat (plist-get r :method) " " (plist-get r :path)))
          (beeper-test-writes)))

(defmacro beeper-msg-actions-test--answering (answers &rest body)
  "Run BODY with `completing-read' returning ANSWERS in turn.
`prompts' and `collections' are bound to what each call received, and
`require-matches' to its REQUIRE-MATCH argument, newest first."
  (declare (indent 1) (debug t))
  `(let ((answers ,answers) (prompts nil) (collections nil)
         (require-matches nil))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt collection &optional _pred require-match &rest _)
                  (push prompt prompts)
                  (push (if (functionp collection)
                            (all-completions "" collection)
                          collection)
                        collections)
                  (push require-match require-matches)
                  (pop answers))))
       ,@body)
     (ignore prompts collections require-matches)))

;;;; Reply and edit

(ert-deftest beeper-msg-actions-test-reply-and-edit ()
  (beeper-test-with-fake ()
    (let ((replied nil) (edited nil)
          ;; Viber: own message 4456, someone else's 4455.
          (own (beeper-test-fake-msg "4456"))
          (other (beeper-test-fake-msg "4455")))
      (cl-letf (((symbol-function 'beeper-input-start-reply)
                 (lambda (msg) (setq replied msg)))
                ((symbol-function 'beeper-input-start-edit)
                 (lambda (msg) (setq edited msg))))
        (beeper-msg-reply (list other))
        (should (eq replied other))
        (should-error (beeper-msg-reply (list other own)) :type 'user-error)
        (beeper-msg-edit (list own))
        (should (eq edited own))
        (setq edited nil)
        (should (equal (cadr (should-error (beeper-msg-edit (list other))
                                           :type 'user-error))
                       "Only your own messages can be edited"))
        ;; Capability missing.
        (let ((chat (beeper-store-chat (beeper-msg-chat-id own))))
          (setf (beeper-chat-capabilities chat)
                (cl-remove-if (lambda (c) (memq (car c) '(edit reply)))
                              (beeper-chat-capabilities chat))))
        (should (string-match-p "does not allow editing"
                                (cadr (should-error (beeper-msg-edit (list own))
                                                    :type 'user-error))))
        (should (string-match-p "does not allow replies"
                                (cadr (should-error (beeper-msg-reply (list other))
                                                    :type 'user-error))))
        ;; Too old: WhatsApp allows edits for 15 minutes.
        (let* ((found (cl-find-if
                       (lambda (m) (and (beeper-msg-sender-p m)
                                        (equal (beeper-msg-type m) "TEXT")))
                       (mapcar #'beeper-api-msg
                               (beeper-fake-messages
                                (beeper-msg-chat-id
                                 (beeper-test-fake-msg "4104")))))))
          (setf (beeper-msg-time found) (- (float-time) 3600))
          (should (string-match-p "Too old for editing: WhatsApp"
                                  (cadr (should-error (beeper-msg-edit (list found))
                                                      :type 'user-error)))))
        (should-not edited))
      (beeper-test-no-writes))))

;;;; Delete

(ert-deftest beeper-msg-actions-test-delete-declined-and-confirmed ()
  (beeper-test-with-fake ()
    (let* ((msg (beeper-test-fake-msg "4456"))
           (question nil))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
        (beeper-msg-delete (list msg)))
      (should (member "Not deleted" beeper-test-messages))
      (beeper-test-no-writes)
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (setq question prompt) t)))
        (beeper-msg-delete (list msg)))
      (should (string-match-p "for everyone" question))
      (beeper-test-wait-message "Deleted")
      (let ((writes (beeper-test-writes)))
        (should (= (length writes) 1))
        (should (equal (plist-get (car writes) :method) "DELETE"))
        (should (equal (plist-get (car writes) :path)
                       (format "/v1/chats/%s/messages/4456" (beeper-msg-chat-id msg))))
        (should (equal (cdr (assoc "forEveryone" (plist-get (car writes) :query)))
                       "true")))
      ;; The server's update marks it deleted.
      (beeper-test-wait
       (lambda () (beeper-msg-deleted-p (beeper-test-fake-msg "4456")))))))

(ert-deftest beeper-msg-actions-test-delete-refused ()
  (beeper-test-with-fake ()
    (cl-letf (((symbol-function 'yes-or-no-p)
               (lambda (_) (error "Should not ask"))))
      ;; Someone else's message.
      (should (string-match-p
               "cannot delete messages only for you"
               (cadr (should-error
                      (beeper-msg-delete
                       (list (beeper-test-fake-msg "4455")))
                      :type 'user-error))))
      ;; Not connected.
      (let ((beeper-connection-state 'reconnecting))
        (should (equal (cadr (should-error
                              (beeper-msg-delete
                               (list (beeper-test-fake-msg "4456")))
                              :type 'user-error))
                       "Not connected; not sent")))
      ;; Too old for the network's limit.
      (let ((old (beeper-test-fake-msg "4456")))
        (setf (alist-get 'deleteMaxAge
                         (beeper-chat-capabilities
                          (beeper-store-chat (beeper-msg-chat-id old))))
              60)
        (setf (beeper-msg-time old) (- (float-time) 120))
        (should (string-match-p "Too old for deleting: viber allows it for 1 minute"
                                (cadr (should-error (beeper-msg-delete (list old))
                                                    :type 'user-error)))))
      ;; Capability missing.
      (let* ((own (beeper-test-fake-msg "4456"))
             (chat (beeper-store-chat (beeper-msg-chat-id own))))
        (setf (beeper-chat-capabilities chat)
              (assq-delete-all 'delete (beeper-chat-capabilities chat)))
        (should (string-match-p "does not allow deleting"
                                (cadr (should-error (beeper-msg-delete (list own))
                                                    :type 'user-error))))))
    (beeper-test-no-writes)))

;;;; React

(ert-deftest beeper-msg-actions-test-react-allowed-reactions ()
  (beeper-test-with-fake ()
    (let ((msg (beeper-test-fake-msg "4455")))
      (beeper-msg-actions-test--answering '("😂")
        (beeper-msg-react (list msg))
        (should (equal (car collections) '("👍" "❤️" "😂" "😮" "😢" "😡")))
        (should (car require-matches)))
      (beeper-test-wait-message "Reacted 😂")
      (let ((writes (beeper-test-writes)))
        (should (equal (beeper-msg-actions-test--summary)
                       (list (format "POST /v1/chats/%s/messages/4455/reactions"
                                     (beeper-msg-chat-id msg)))))
        (should (equal (alist-get 'reactionKey (plist-get (car writes) :body))
                       "😂"))))))

(ert-deftest beeper-msg-actions-test-react-favorites-and-remove ()
  (beeper-test-with-fake ()
    ;; Discord: no reaction limit; 4483 carries the user's own 🦀.
    (let* ((msg (beeper-test-fake-msg "4483"))
           (beeper-msg-favorite-reactions '("👍" "🔥")))
      (beeper-msg-actions-test--answering '("🔥")
        (beeper-msg-react (list msg))
        (should (equal (car collections) '("👍" "🔥" "🦀" "Other emoji…")))
        (should-not (car require-matches)))
      (beeper-test-wait-message "Reacted 🔥")
      (beeper-fake-clear-requests)
      (beeper-msg-actions-test--answering '("🦀")
        (beeper-msg-react (list msg)))
      (beeper-test-wait-message "Removed 🦀")
      (should (equal (beeper-msg-actions-test--summary)
                     (list (format "DELETE /v1/chats/%s/messages/4483/reactions/🦀"
                                   (beeper-msg-chat-id msg))))))))

(ert-deftest beeper-msg-actions-test-react-any-emoji ()
  (beeper-test-with-fake ()
    (let ((msg (beeper-test-fake-msg "4483")))
      (beeper-msg-actions-test--answering '("Other emoji…" "grinning face")
        (beeper-msg-react (list msg))
        (should (assoc "grinning face" (car collections))))
      (beeper-test-wait-message "Reacted 😀")
      (should (equal (alist-get 'reactionKey
                                (plist-get (car (beeper-test-writes))
                                           :body))
                     "😀")))))

(ert-deftest beeper-msg-actions-test-react-replaces-single ()
  ;; WhatsApp allows one reaction per person, and the user gave 👍 to
  ;; 4104: a new one is sent as is and the server replaces the old.
  (beeper-test-with-fake ()
    (let ((msg (beeper-test-fake-msg "4104")))
      (beeper-msg-react (list msg) "❤️")
      (should (member "Replacing your 👍 with ❤️" beeper-test-messages))
      (beeper-test-wait
       (lambda ()
         (equal (mapcar #'beeper-reaction-key
                        (beeper-msg-reactions (beeper-test-fake-msg "4104")))
                '("❤️"))))
      (should (equal (beeper-msg-actions-test--summary)
                     (list (format "POST /v1/chats/%s/messages/4104/reactions"
                                   (beeper-msg-chat-id msg))))))))

(ert-deftest beeper-msg-actions-test-react-limit-reached ()
  (beeper-test-with-fake ()
    (let* ((msg (beeper-test-fake-msg "4483"))
           (chat (beeper-store-chat (beeper-msg-chat-id msg))))
      (setf (alist-get 'reactionCount (beeper-chat-capabilities chat)) 2)
      (setf (beeper-msg-reactions msg)
            (list (beeper-reaction--make :key "🦀" :participant-id
                                         "@robin-hale:beeper.com")
                  (beeper-reaction--make :key "👍" :participant-id
                                         "@robin-hale:beeper.com")))
      (beeper-msg-react (list msg) "🔥")
      (should (string-match-p "already gave 2 reactions" (car beeper-test-messages)))
      (beeper-test-no-writes))))

;;;; Copy

(ert-deftest beeper-msg-actions-test-copy-text ()
  (let* ((html (beeper-api-msg
                '((id . "1")
                  (text . "<p>Step one: <strong>loosen</strong> the nut</p><ul><li>15&nbsp;mm spanner</li></ul>"))))
         (plain (beeper-api-msg '((id . "2") (text . "plain &amp; simple"))))
         (empty (beeper-api-msg '((id . "3"))))
         (kill-ring nil))
    (cl-letf (((symbol-function 'message) #'ignore))
      (beeper-msg-copy-text (list html empty plain)))
    (should (equal (car kill-ring)
                   (concat (beeper-html-to-markdown (beeper-msg-text html))
                           "\n\nplain & simple")))
    (should (string-match-p "\\*\\*loosen\\*\\*" (car kill-ring)))
    (should-error (beeper-msg-copy-text (list empty)) :type 'user-error)))

(ert-deftest beeper-msg-actions-test-copy-at-point ()
  ;; A region, a link or a code block at point is copied instead of
  ;; the whole message.
  (let ((msg (beeper-api-msg
              '((id . "1")
                (text . "<p>See <a href=\"https://example.org/a\">the guide</a> now</p><pre><code>one\ntwo\n</code></pre><p>done</p>"))))
        (kill-ring nil))
    (with-temp-buffer
      (beeper-msg-insert msg nil nil)
      (cl-letf (((symbol-function 'message) #'ignore))
        (goto-char (point-min))
        (search-forward "the gui")
        (beeper-msg-copy-text)
        (should (equal (car kill-ring) "https://example.org/a"))
        (search-forward "tw")
        (beeper-msg-copy-text)
        (should (equal (car kill-ring) "one\ntwo"))
        (search-forward "done")
        (beeper-msg-copy-text)
        (should (equal (car kill-ring)
                       (beeper-html-to-markdown (beeper-msg-text msg))))
        ;; An active region wins, even on a link.
        (goto-char (point-min))
        (search-forward "the ")
        (let ((transient-mark-mode t))
          (set-mark (point))
          (search-forward "guide")
          (activate-mark)
          (beeper-msg-copy-text)
          (should (equal (car kill-ring) "guide"))
          (should-not (region-active-p)))
        ;; A message passed from Lisp ignores what is at point.
        (goto-char (point-min))
        (search-forward "the gui")
        (beeper-msg-copy-text msg)
        (should (equal (car kill-ring)
                       (beeper-html-to-markdown (beeper-msg-text msg))))))))

(ert-deftest beeper-msg-actions-test-copy-link ()
  (let ((with (beeper-api-msg '((id . "7") (chatID . "!room:beeper.local")
                                (eventID . "$ev1"))))
        (without (beeper-api-msg '((id . "8") (chatID . "!room:beeper.local"))))
        (kill-ring nil))
    (cl-letf (((symbol-function 'message) #'ignore))
      (beeper-msg-copy-link (list with)))
    (should (equal (car kill-ring) "https://matrix.to/#/!room:beeper.local/$ev1"))
    (setq kill-ring nil)
    (should (string-match-p "newer beeper.el server patch"
                            (cadr (should-error (beeper-msg-copy-link (list without))
                                                :type 'user-error))))
    (should-not kill-ring)))

;;;; Forward

(defun beeper-msg-actions-test--target ()
  "Return a chat to forward to: a Signal chat."
  (cl-find-if (lambda (c) (equal (beeper-chat-network c) "Signal"))
              (beeper-store-listed-chats)))

(defun beeper-msg-actions-test--label (chat)
  "Return the completion label of CHAT."
  (car (rassq chat (beeper-msg--chat-candidates))))

(ert-deftest beeper-msg-actions-test-forward-text ()
  (beeper-test-with-fake ()
    (let* ((msg (beeper-test-fake-msg "4104"))
           (target (beeper-msg-actions-test--target))
           (label (beeper-msg-actions-test--label target)))
      (beeper-msg-actions-test--answering (list label)
        (beeper-msg-forward (list msg))
        (should (string-match-p "not shown as forwarded" (car prompts)))
        ;; Unread chats first, then by activity.
        (let* ((chats (mapcar (lambda (l) (cdr (assoc l (beeper-msg--chat-candidates))))
                              (car collections)))
               (unread (lambda (c) (or (> (beeper-chat-unread-count c) 0)
                                       (beeper-chat-marked-unread-p c)))))
          (should (cl-every unread (seq-take-while unread chats)))
          (should-not (cl-some unread (seq-drop-while unread chats)))))
      (beeper-test-wait-message
       (format "Sent a copy to %s" (beeper-chat-title target)))
      (let ((writes (beeper-test-writes)))
        (should (equal (beeper-msg-actions-test--summary)
                       (list (format "POST /v1/chats/%s/messages"
                                     (beeper-chat-id target)))))
        (should (equal (alist-get 'text (plist-get (car writes) :body))
                       (beeper-html-to-markdown (beeper-msg-text msg))))
        (should-not (alist-get 'attachment (plist-get (car writes) :body)))))))

(ert-deftest beeper-msg-actions-test-forward-target-not-a-member ()
  "A merged chat's member, though stored, is no target; its merged chat is."
  (beeper-test-with-fake ()
    (pcase-let* ((`(,merged . ,member) (beeper-test-live-member "Sophie Morgan"))
                 (ids (mapcar (lambda (cell) (beeper-chat-id (cdr cell)))
                              (beeper-msg--chat-candidates))))
      (should (beeper-store-chat member))
      (should-not (member member ids))
      (should (member merged ids)))))

(ert-deftest beeper-msg-actions-test-merged-member-writes ()
  "In a merged chat, reactions and deletions go to the member holding
the message, never to the merged chat's ID."
  (beeper-test-with-fake ()
    (let* ((merged (cl-find "Evelyn Turner" (beeper-store-listed-chats)
                            :key #'beeper-chat-title :test #'equal))
           (personal (car (beeper-chat-merged-ids merged)))
           (work (cadr (beeper-chat-merged-ids merged)))
           (buffer (beeper-chat-open (beeper-chat-id merged))))
      (with-current-buffer buffer
        (beeper-test-wait (lambda () (and (beeper-chat--node "4643")
                                          (beeper-chat--node "4644"))))
        ;; Sent from elsewhere: a fresh own message in the personal chat.
        (let ((sent nil))
          (beeper-api-send personal "Will delete" :then (lambda (_) (setq sent t)))
          (beeper-test-wait (lambda () sent)))
        (beeper-test-wait
         (lambda () (cl-find-if (lambda (m) (and (beeper-msg-sender-p m)
                                                 (equal (beeper-msg-text m) "Will delete")))
                                (ewoc-collect beeper-chat--ewoc #'always))))
        (beeper-test-settle)
        (let ((personal-msg (ewoc-data (beeper-chat--node "4643")))
              (work-msg (ewoc-data (beeper-chat--node "4644")))
              (own (cl-find-if (lambda (m) (and (beeper-msg-sender-p m)
                                                (equal (beeper-msg-text m) "Will delete")))
                               (ewoc-collect beeper-chat--ewoc #'always))))
          (beeper-msg-actions-test--answering '("👍" "🔥")
            (beeper-msg-react (list work-msg))
            (beeper-msg-react (list personal-msg)))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
            (beeper-msg-delete (list own)))
          (beeper-test-wait (lambda () (= (length (beeper-test-writes)) 3)))
          (should (equal (sort (beeper-msg-actions-test--summary) #'string<)
                         (sort (list (format "POST /v1/chats/%s/messages/4644/reactions" work)
                                     (format "POST /v1/chats/%s/messages/4643/reactions"
                                             personal)
                                     (format "DELETE /v1/chats/%s/messages/%s"
                                             personal (beeper-msg-id own)))
                               #'string<))))))))

;; Each attachment goes as a message of its own; only the first has
;; the text.  The attachment's own type wins over the file name;
;; Viber's empty type falls back to the name.
(ert-deftest beeper-msg-actions-test-forward-attachments ()
  (beeper-test-with-fake ()
    (let* ((msg (beeper-test-fake-msg "4455"))
           (att (car (beeper-msg-attachments msg)))
           (png (copy-sequence att))
           (target (beeper-msg-actions-test--target))
           (send-path (format "POST /v1/chats/%s/messages" (beeper-chat-id target))))
      (setf (beeper-attachment-mime-type png) "image/png")
      (setf (beeper-msg-attachments msg) (list att png))
      (beeper-msg-forward (list msg) (beeper-chat-id target))
      (beeper-test-wait-message
       (format "Sent a copy to %s" (beeper-chat-title target)))
      (should (equal (beeper-msg-actions-test--summary)
                     (list "POST /v1/assets/download" "POST /v1/assets/upload"
                           send-path
                           "POST /v1/assets/download" "POST /v1/assets/upload"
                           send-path)))
      (let* ((bodies (mapcar (lambda (w) (plist-get w :body)) (beeper-test-writes)))
             (uploads (list (nth 1 bodies) (nth 4 bodies)))
             (sends (list (nth 2 bodies) (nth 5 bodies))))
        (should (equal (alist-get 'url (nth 0 bodies))
                       (beeper-attachment-src-url att)))
        (should (equal (mapcar (lambda (u) (alist-get 'fileName u)) uploads)
                       '("IMG_0001.jpg" "IMG_0001.jpg")))
        (should (equal (mapcar (lambda (u) (alist-get 'mimeType u)) uploads)
                       '("image/jpeg" "image/png")))
        (should (equal (alist-get 'text (car sends))
                       (beeper-html-to-markdown (beeper-msg-text msg))))
        (should-not (alist-get 'text (cadr sends)))
        (should (cl-every (lambda (s) (stringp (alist-get 'uploadID
                                                          (alist-get 'attachment s))))
                          sends)))
      ;; The copy arrives as the server's own record, with the image.
      (beeper-test-wait
       (lambda ()
         (let ((last (car (last (beeper-fake-messages (beeper-chat-id target))))))
           (and (equal (alist-get 'type last) "IMAGE")
                (equal (alist-get 'isSender last) t))))))))

(ert-deftest beeper-msg-actions-test-forward-refused ()
  (beeper-test-with-fake ()
    (let ((beeper-connection-state 'reconnecting))
      (beeper-msg-actions-test--answering nil
        (should (equal (cadr (should-error
                              (beeper-msg-forward
                               (list (beeper-test-fake-msg "4455")))
                              :type 'user-error))
                       "Not connected; not sent"))
        (should-not prompts)))
    (beeper-test-no-writes)))

;;;; Details

(defun beeper-msg-actions-test--details (id)
  "Return the text `beeper-msg-details' shows for the fake's message ID."
  (let ((buffer (save-window-excursion
                  (beeper-msg-details (list (beeper-test-fake-msg id))))))
    (unwind-protect
        (with-current-buffer buffer
          (should (derived-mode-p 'special-mode))
          (buffer-string))
      (kill-buffer buffer))))

(ert-deftest beeper-msg-actions-test-details ()
  (beeper-test-with-fake ()
    (let* ((msg (beeper-test-fake-msg "4110"))
           (chat (beeper-store-chat (beeper-msg-chat-id msg)))
           (text (beeper-msg-actions-test--details "4110")))
      (should (string-match-p
               (format "^From: %s <%s>$"
                       (regexp-quote (beeper-msg--name-in
                                      chat (beeper-msg-sender-id msg)))
                       (regexp-quote (beeper-msg-sender-id msg)))
               text))
      (should (string-match-p
               (concat "^Chat: " (regexp-quote (beeper-chat-title chat)) "$")
               text))
      (should (string-match-p
               (format-time-string "^Time: %F %T$" (beeper-msg-time msg))
               text))
      (should (string-match-p "^Reactions:\n  ❤️ .+\n  👍 .+\n" text))
      (should (string-match-p
               (format "^  👍 %s$"
                       (regexp-quote (beeper-msg--name-in
                                      chat "@robin-hale:beeper.com")))
               text))
      (should (string-match-p "^Raw:\n{\n *\"id\": \"4110\"," text)))
    ;; An own message shows its status, one with an attachment its files.
    (should (string-match-p "^Status: \\(sent\\|Sent\\|Read.*\\)$"
                            (beeper-msg-actions-test--details "4456")))
    (should (string-match-p "^Attachments:\n  \\[Image\\] IMG_0001\\.jpg"
                            (beeper-msg-actions-test--details "4455")))
    (beeper-test-no-writes)))

;;;; Review fixes

(ert-deftest beeper-msg-actions-test-reaction-names ()
  "The reaction prompt names each emoji, so it can be read out."
  (let (annotate)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _)
                 (setq annotate (plist-get completion-extra-properties
                                           :annotation-function))
                 "👍")))
      (beeper-msg--read-reaction nil '("❤️")))
    (should (equal (funcall annotate "👍") "  thumbs up"))
    (should (equal (funcall annotate "❤️") "  red heart (yours: removes it)"))
    (should-not (funcall annotate beeper-msg--other-emoji))))

(defun beeper-msg-actions-test--made (&rest fields)
  "Return a message in chat \"c\" sent now, with extra JSON FIELDS."
  (beeper-api-msg (append fields
                          `((id . "m") (chatID . "c") (sortKey . "1")
                            (senderID . "@other:x") (senderName . "Ann")
                            (timestamp . ,(format-time-string "%FT%T.000Z" nil t))))))

(ert-deftest beeper-msg-actions-test-menu-offers ()
  "The message menu offers what the message and its chat allow."
  (let* ((caps '((reply . t) (reaction . t) (edit . t) (delete . t)
                 (editMaxAge . 3600) (deleteMaxAge . 3600)))
         (chat (beeper-api-chat `((id . "c") (accountID . "a") (title . "C")
                                  (capabilities . ,caps))))
         (mine (beeper-msg-actions-test--made '(isSender . t) '(type . "TEXT")
                                              '(text . "hi")))
         (theirs (beeper-msg-actions-test--made '(type . "TEXT") '(text . "hello")))
         (old (beeper-msg-actions-test--made '(isSender . t) '(type . "TEXT")
                                             '(text . "old")
                                             '(timestamp . "2020-01-01T00:00:00.000Z")))
         (deleted (beeper-msg-actions-test--made '(isSender . t) '(isDeleted . t)))
         (poll (beeper-msg-actions-test--made
                '(type . "POLL")
                '(poll (question . "Q") (answers ((id . "a1") (text . "A"))))))
         (file (beeper-msg-actions-test--made
                '(attachments ((type . "unknown") (fileName . "a.pdf")))))
         (patched t))
    (cl-letf (((symbol-function 'beeper-msg--chat) (lambda (_) chat))
              ((symbol-function 'beeper-store-patched-p) (lambda () patched)))
      (dolist (action '(reply react forward edit delete copy-text details))
        (should (beeper-msg-can-p action mine)))
      (should-not (beeper-msg-can-p 'edit theirs))
      (should-not (beeper-msg-can-p 'delete theirs))
      (should (beeper-msg-can-p 'reply theirs))
      ;; Past the chat's time limits.
      (should-not (beeper-msg-can-p 'edit old))
      (should-not (beeper-msg-can-p 'delete old))
      ;; A deleted message can only be looked at.
      (should (equal (seq-filter (lambda (a) (beeper-msg-can-p a deleted))
                                 '(reply react forward edit delete copy-text
                                         vote attachment details))
                     '(details)))
      (should (beeper-msg-can-p 'vote poll))
      (should (beeper-msg-can-p 'voters poll))
      (should-not (beeper-msg-can-p 'vote theirs))
      (setq patched nil)
      (should-not (beeper-msg-can-p 'vote poll))
      (should (beeper-msg-can-p 'attachment file))
      (should-not (beeper-msg-can-p 'attachment theirs))
      (should-not (beeper-msg-can-p 'copy-link theirs))
      ;; A chat that does not allow reactions, and a message request.
      (setf (alist-get 'reaction (beeper-chat-capabilities chat)) 0)
      (should-not (beeper-msg-can-p 'react theirs))
      (setf (beeper-chat-request-p chat) t)
      (should-not (beeper-msg-can-p 'reply theirs)))))

(ert-deftest beeper-msg-actions-test-not-sent-once-disconnected ()
  ;; The connection can drop while a prompt is open, or between the
  ;; messages forwarded.
  (beeper-test-with-fake ()
    (let ((beeper-connection-state beeper-connection-state))
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (_) (setq beeper-connection-state 'reconnecting) t)))
        (should (equal (cadr (should-error
                              (beeper-msg-delete
                               (list (beeper-test-fake-msg "4456")))
                              :type 'user-error))
                       "Not connected; not sent"))))
    (let ((beeper-connection-state beeper-connection-state))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (setq beeper-connection-state 'reconnecting)
                   "👍")))
        (should (equal (cadr (should-error
                              (beeper-msg-react
                               (list (beeper-test-fake-msg "4455")))
                              :type 'user-error))
                       "Not connected; not sent"))))
    (beeper-test-no-writes)
    (let ((target (beeper-chat-id (beeper-msg-actions-test--target)))
          (send (symbol-function 'beeper-api-send))
          (beeper-connection-state beeper-connection-state))
      ;; The connection drops once the first copy is sent.
      (cl-letf (((symbol-function 'beeper-api-send)
                 (lambda (chat-id text &rest keys)
                   (let ((then (plist-get keys :then)))
                     (apply send chat-id text
                            (plist-put (copy-sequence keys) :then
                                       (lambda (response)
                                         (setq beeper-connection-state
                                               'reconnecting)
                                         (funcall then response))))))))
        (beeper-msg-forward (list (beeper-test-fake-msg "4104")
                                  (beeper-test-fake-msg "4110"))
                            target)
        (beeper-test-wait-message "Not connected; 1 of 2 messages not sent"))
      (beeper-test-wait-idle)
      (should (equal (beeper-msg-actions-test--summary)
                     (list (format "POST /v1/chats/%s/messages" target)))))))

(ert-deftest beeper-msg-actions-test-forward-removes-temporary-copy ()
  ;; A download without an extension is linked under a proper name for
  ;; the upload; the link goes once the upload is done or has failed,
  ;; and the downloaded file itself stays.  The server answers an
  ;; upload it refuses with 200 and only `error': that is a failure
  ;; too, not a send without the attachment.
  (beeper-test-with-fake ()
    (let* ((msg (beeper-test-fake-msg "4455"))
           (target (beeper-chat-id (beeper-msg-actions-test--target)))
           (dir (make-temp-file "beeper-msg-actions-test" t))
           (src (expand-file-name "VbPicnicPhoto1x9" dir))
           (upload (symbol-function 'beeper-api-upload))
           (uploaded nil)
           (refuse nil))
      (unwind-protect
          (progn
            (with-temp-file src (insert "jpeg"))
            (cl-letf (((symbol-function 'beeper-api-resolve-asset)
                       (cl-function (lambda (_url &key then &allow-other-keys)
                                      (funcall then src))))
                      ((symbol-function 'beeper-api-upload)
                       (lambda (file &rest keys)
                         (push file uploaded)
                         (should (file-exists-p file))
                         (if refuse
                             (funcall (plist-get keys :then)
                                      '((error . "Invalid filename")))
                           (apply upload file keys)))))
              (beeper-msg-forward (list msg) target)
              (beeper-test-wait
               (lambda () (cl-some (lambda (m) (string-prefix-p "Sent a copy" m))
                                   beeper-test-messages)))
              (should (equal (file-name-nondirectory (car uploaded))
                             "IMG_0001.jpg"))
              (should-not (file-exists-p (file-name-directory (car uploaded))))
              (should (file-exists-p src))
              (beeper-fake-fail "POST" "\\`/v1/assets/upload\\'" 400 "INVALID_BASE64"
                                "Invalid base64 content")
              (pcase-dolist (`(,refused ,shown)
                             '((nil "Beeper: could not forward: Invalid base64 content (400)")
                               (t "Beeper: could not forward: The upload was refused: Invalid filename")))
                (beeper-test-settle)
                (setq refuse refused)
                (beeper-msg-forward (list msg) target)
                (beeper-test-wait-message shown)
                (beeper-test-wait-idle)
                (should-not (file-exists-p (file-name-directory (car uploaded))))
                (should (file-exists-p src))
                (should-not (member (format "POST /v1/chats/%s/messages" target)
                                    (beeper-msg-actions-test--summary))))
              (should (= (length uploaded) 3))))
        (delete-directory dir t)))))

(provide 'beeper-msg-actions-test)

;;; beeper-msg-actions-test.el ends here
