;;; beeper-search-test.el --- Searches against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; The search of chats and messages and the message search, both in
;; the results buffer, connected to test/beeper-fake.el.  Requests are
;; checked as the fake received them.  The transient menu itself is
;; not driven; its readers and the criteria it starts from are.

;;; Code:

(require 'ert)
(require 'beeper-search)
(require 'beeper-chat)
(require 'beeper-root)
(require 'beeper-input)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defmacro beeper-search-test--with-fake (&rest body)
  "Run BODY connected to a fake server, in a fresh root buffer."
  (declare (indent 0) (debug t))
  `(let ((beeper-root-account-names nil))
     (beeper-test-with-fake ()
       ,@body)))

(defun beeper-search-test--chat-id (title)
  "Return the ID of the stored chat whose title starts with TITLE."
  (beeper-chat-id (seq-find (lambda (c) (string-prefix-p title (beeper-chat-title c)))
                            (beeper-store-listed-chats))))

(defun beeper-search-test--account (title)
  "Return the account ID of the chat whose title starts with TITLE."
  (beeper-chat-account-id (beeper-store-chat (beeper-search-test--chat-id title))))

(defun beeper-search-test--seed ()
  "Add two messages saying Harbor, in a WhatsApp chat and a Discord chat.
Return them as served, in that order."
  (prog1 (list (beeper-fake-receive (beeper-search-test--chat-id "Book club")
                                    "Harbor trip tomorrow")
               (beeper-fake-receive (beeper-search-test--chat-id "nightowl")
                                    "harbor meetup at 7"))
    (beeper-test-wait
     (lambda () (equal (beeper-msg-text
                        (beeper-chat-preview
                         (beeper-store-chat (beeper-search-test--chat-id "nightowl"))))
                       "harbor meetup at 7")))))

(defun beeper-search-test--requests (path)
  "Return the requests the fake received for PATH."
  (cl-remove-if-not (lambda (r) (equal (plist-get r :path) path))
                    (beeper-fake-requests)))

(defun beeper-search-test--only-gets ()
  "Assert that every request the fake received was a GET."
  (should (cl-every (lambda (r) (equal (plist-get r :method) "GET"))
                    (beeper-fake-requests))))

(defconst beeper-search-test--fixed-params
  '(("limit" . "20") ("excludeLowPriority" . "false") ("includeMuted" . "true"))
  "Query parameters every message search sends.")

(defun beeper-search-test--sorted (alist)
  "Return ALIST sorted by key, then value."
  (sort (copy-sequence alist)
        (lambda (a b) (if (equal (car a) (car b))
                          (string< (cdr a) (cdr b))
                        (string< (car a) (car b))))))

(defun beeper-search-test--search (text)
  "Run the search of chats and messages for TEXT from the chat list.
Wait for it, and leave the results buffer current."
  (switch-to-buffer (beeper-root-buffer))
  (beeper-search text)
  (set-buffer beeper-search--buffer-name)
  (beeper-test-wait
   (lambda () (memq (beeper-search--answer-status beeper-search--unified)
                    '(done error)))))

(defmacro beeper-search-test--with-results (&rest body)
  "Run BODY in the search for harbor, after `beeper-search-test--seed'.
The fake's request log is cleared before the search."
  (declare (indent 0) (debug t))
  `(beeper-search-test--with-fake
     (beeper-search-test--seed)
     (beeper-fake-clear-requests)
     (beeper-search-test--search "harbor")
     ,@body))

(defun beeper-search-test--lines ()
  "Return the lines of the current buffer."
  (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n"))

(defun beeper-search-test--line-matching (regexp)
  "Return the first line of the current buffer matching REGEXP."
  (seq-find (lambda (l) (string-match-p regexp l)) (beeper-search-test--lines)))

(defun beeper-search-test--section-ids (heading)
  "Return the IDs of the chats listed under the results' HEADING."
  (let ((in nil) (ids nil))
    (dolist (data (ewoc-collect beeper-search--ewoc #'always))
      (pcase data
        (`(heading ,_ ,text . ,_) (setq in (equal text heading)))
        (`(chat ,chat . ,_) (when in (push (beeper-chat-id chat) ids)))))
    (nreverse ids)))

(defun beeper-search-test--first-line ()
  "Return the first line of the current buffer."
  (car (beeper-search-test--lines)))

(defun beeper-search-test--goto-line (regexp)
  "Move to the first line matching REGEXP."
  (goto-char (point-min))
  (should (re-search-forward regexp nil t))
  (beginning-of-line))

(defun beeper-search-test--account-name (title)
  "Return the name of the account of the chat whose title starts with TITLE."
  (cdr (assoc (beeper-search-test--account title)
              (beeper-root-account-name-alist))))

(defmacro beeper-search-test--answering (names &rest body)
  "Run BODY with the accounts reader answering NAMES, a list of strings."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'completing-read-multiple)
              (lambda (&rest _) ,names)))
     ,@body))

;;;; Search of chats and messages

(ert-deftest beeper-search-test-unified-sections ()
  (beeper-search-test--with-results
    (should (equal (buffer-name) "*Beeper search*"))
    (should (derived-mode-p 'beeper-search-mode))
    (should (eq (window-buffer) (current-buffer)))
    (should (equal (beeper-search-test--requests "/v1/search")
                   '((:method "GET" :path "/v1/search"
                              :query (("query" . "harbor")) :body nil))))
    ;; The first line names the text, the accounts and the counts.
    (should (equal (beeper-search-test--first-line)
                   "Search: harbor · All accounts (3 chats, 2 groups, 2 messages)"))
    (should (equal header-line-format
                   "Beeper search: harbor · All accounts · 3 chats, 2 groups, 2 messages"))
    (let ((lines (beeper-search-test--lines)))
      (should (member "Chats (3)" lines))
      (should (member "Groups with a matching member (2)" lines))
      (should (member "Messages (2)" lines))
      (should (< (cl-position "Chats (3)" lines :test #'equal)
                 (cl-position "Groups with a matching member (2)" lines
                              :test #'equal)
                 (cl-position "Messages (2)" lines :test #'equal))))
    ;; Point starts at the first section.
    (should (equal (buffer-substring-no-properties (point) (line-end-position))
                   "Chats (3)"))
    ;; A chat hit is the chat list's line for that chat.
    (beeper-search-test--goto-line "harbor\\.dev")
    (let ((chat (beeper-chat-at-point)))
      (should (equal (beeper-chat-title chat) "harbor.dev"))
      (should (equal (buffer-substring-no-properties (line-beginning-position)
                                                     (1+ (line-end-position)))
                     (substring-no-properties
                      (car (beeper-root-chat-lines (list chat)
                                                   beeper-view-width))))))
    ;; A message hit reads CHAT · SENDER: preview · time.
    (beeper-search-test--goto-line "^nightowl · ")
    (should (string-match-p
             "\\`nightowl · nightowl: harbor meetup at 7 · [0-9][0-9]:[0-9][0-9]\\'"
             (buffer-substring-no-properties (line-beginning-position)
                                             (line-end-position))))
    (should (equal (beeper-msg-text (get-text-property (point) 'beeper-msg))
                   "harbor meetup at 7"))
    (should (string-match-p "\\`Book club 📚 · [^:]+: Harbor trip tomorrow · "
                            (beeper-search-test--line-matching "\\`Book club")))
    ;; The chat list is left as it was.
    (with-current-buffer (beeper-root-buffer)
      (should-not (member "Chats (3)" (beeper-search-test--lines)))
      (should (equal header-line-format "All · Inbox")))
    (beeper-search-test--only-gets)))

(ert-deftest beeper-search-test-unified-starts-narrowed ()
  "The search starts from the account active in the chat list."
  (beeper-search-test--with-fake
    (beeper-search-test--seed)
    (let ((account (beeper-search-test--account "nightowl")))
      (with-current-buffer (beeper-root-buffer)
        (beeper-root-choose-account account))
      (beeper-search-test--search "harbor")
      (should (equal (plist-get beeper-search--buffer-criteria :accounts)
                     (list account)))
      (should (equal (beeper-search-test--first-line)
                     (format "Search: harbor · %s (3 chats, 2 groups, 1 message)"
                             (beeper-search-test--account-name "nightowl"))))
      (should-not (beeper-search-test--line-matching "\\`Book club"))
      ;; The chat list choosing another account afterwards changes
      ;; nothing here.
      (with-current-buffer (beeper-root-buffer)
        (beeper-root-choose-account nil))
      (beeper-search--unified-draw)
      (should (equal (plist-get beeper-search--buffer-criteria :accounts)
                     (list account)))
      (should (string-suffix-p "(3 chats, 2 groups, 1 message)"
                               (beeper-search-test--first-line))))))

(ert-deftest beeper-search-test-unified-choose-accounts ()
  "a narrows the results on the client, without asking the server."
  (beeper-search-test--with-results
    (let ((discord (beeper-search-test--account-name "nightowl"))
          (whatsapp (beeper-search-test--account-name "Book club")))
      (beeper-search-test--answering (list discord)
        (call-interactively (key-binding (kbd "a"))))
      (should (equal (beeper-search-test--first-line)
                     (format "Search: harbor · %s (3 chats, 2 groups, 1 message)"
                             discord)))
      (should (member "Messages (1)" (beeper-search-test--lines)))
      (should-not (beeper-search-test--line-matching "\\`Book club"))
      (beeper-search-test--answering (list whatsapp)
        (call-interactively (key-binding (kbd "a"))))
      (should (string-suffix-p "(0 chats, 0 groups, 1 message)"
                               (beeper-search-test--first-line)))
      (should (member "Chats (0)" (beeper-search-test--lines)))
      (should (beeper-search-test--line-matching "\\`Book club"))
      ;; Several accounts.
      (beeper-search-test--answering (list discord whatsapp)
        (call-interactively (key-binding (kbd "a"))))
      (should (equal (beeper-search-test--first-line)
                     (format "Search: harbor · %s, %s (3 chats, 2 groups, 2 messages)"
                             discord whatsapp)))
      ;; None means all.
      (beeper-search-test--answering nil
        (call-interactively (key-binding (kbd "a"))))
      (should (equal (beeper-search-test--first-line)
                     "Search: harbor · All accounts (3 chats, 2 groups, 2 messages)"))
      ;; Only one request: narrowing is done here.
      (should (= 1 (length (beeper-search-test--requests "/v1/search")))))))

(ert-deftest beeper-search-test-unified-accounts-button ()
  "RET on the accounts' names in the first line chooses accounts."
  (beeper-search-test--with-results
    (goto-char (point-min))
    (search-forward "All accounts")
    (backward-char)
    (should (button-at (point)))
    (beeper-search-test--answering (list (beeper-search-test--account-name
                                          "nightowl"))
      (call-interactively (key-binding (kbd "RET"))))
    (should (string-suffix-p "(3 chats, 2 groups, 1 message)"
                             (beeper-search-test--first-line)))
    ;; TAB reaches it from the end.
    (goto-char (point-max))
    (forward-button 1 t)
    (should (= (line-number-at-pos) 1))))

(ert-deftest beeper-search-test-unified-moves ()
  "n and p move by chat and message, past headings."
  (beeper-search-test--with-results
    (let ((chats (beeper-search-test--section-ids "Chats (3)"))
          (groups (beeper-search-test--section-ids
                   "Groups with a matching member (2)")))
      (goto-char (point-min))
      (beeper-search-next-result)
      (should (equal (beeper-chat-id (beeper-chat-at-point)) (car chats)))
      (beeper-search-next-result 3)
      (should (equal (beeper-chat-id (beeper-chat-at-point)) (car groups)))
      (beeper-search-next-result 2)
      (should (get-text-property (point) 'beeper-search-hit))
      (beeper-search-previous-result)
      (should (equal (beeper-chat-id (beeper-chat-at-point)) (cadr groups)))
      (beeper-search-next-result 2)
      (let ((pos (point)))
        (beeper-search-next-result)
        (should (= pos (point)))))))

(ert-deftest beeper-search-test-unified-merged-members ()
  "Members of a merged chat never show as chat results of their own."
  (beeper-search-test--with-fake
    (pcase-let ((`(,merged . ,member) (beeper-test-live-member "Sophie Morgan")))
      (beeper-search-test--search "Sophie")
      (let ((ids (mapcar (lambda (node) (beeper-chat-id (nth 1 node)))
                         (cl-remove-if-not
                          (lambda (data) (eq (car-safe data) 'chat))
                          (ewoc-collect beeper-search--ewoc #'always)))))
        (should (member merged ids))
        (should-not (member member ids)))
      ;; Under the member's account, its merged chat stands for it.
      (beeper-search-choose-accounts
       (list (beeper-chat-account-id (beeper-store-chat member))))
      (should (member "Chats (1)" (beeper-search-test--lines)))
      (should (equal (beeper-search-test--section-ids "Chats (1)")
                     (list merged))))))

(ert-deftest beeper-search-test-unified-open ()
  (beeper-search-test--with-fake
    (let* ((seeded (beeper-search-test--seed))
           (msg-id (alist-get 'id (car seeded)))
           (book (beeper-search-test--chat-id "Book club")))
      (beeper-search-test--search "harbor")
      ;; RET on a chat opens it.
      (beeper-search-test--goto-line "harbor\\.dev")
      (let ((buffer (progn (call-interactively (key-binding (kbd "RET")))
                           (current-buffer))))
        (should (eq (buffer-local-value 'major-mode buffer) 'beeper-chat-mode))
        (should (equal (buffer-local-value 'beeper-chat--id buffer)
                       (beeper-search-test--chat-id "harbor.dev"))))
      (with-current-buffer beeper-search--buffer-name
        ;; RET on a message opens its chat at it.
        (beeper-search-test--goto-line "^Book club")
        (call-interactively (key-binding (kbd "RET")))
        (should (derived-mode-p 'beeper-chat-mode))
        (should (equal beeper-chat--id book))
        (beeper-test-wait
         (lambda () (and (null beeper-chat--loading)
                         (gethash msg-id beeper-chat--nodes)
                         (beeper-msg-at-point)
                         (equal (beeper-msg-id (beeper-msg-at-point)) msg-id))))))))

(ert-deftest beeper-search-test-chat-keys ()
  "The chat list's keys for the chat at point act on results too."
  (beeper-search-test--with-results
    ;; On a chat, the key acts on that chat.
    (let ((id (beeper-search-test--chat-id "harbor.dev")))
      (should-not (beeper-chat-pinned-p (beeper-store-chat id)))
      (beeper-search-test--goto-line "harbor\\.dev")
      (call-interactively (keymap-lookup nil "P"))
      (beeper-test-wait-message "Pinned")
      (beeper-test-wait (lambda () (beeper-chat-pinned-p (beeper-store-chat id)))))
    ;; On a message, it acts on the message's chat.
    (with-current-buffer beeper-search--buffer-name
      (beeper-search-test--goto-line "^Book club")
      (let ((buffer (call-interactively (keymap-lookup nil "i"))))
        (should (equal (buffer-local-value 'beeper-info--id buffer)
                       (beeper-search-test--chat-id "Book club")))))))

(ert-deftest beeper-search-test-open-member-hit ()
  "A hit in a member chat opens its merged chat at the message."
  (beeper-search-test--with-fake
    (let* ((merged (beeper-test-merged-chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (signal (cadr (beeper-chat-merged-ids merged)))
           ;; An old message, a few pages back in the merged timeline.
           (json (nth 2 (beeper-fake-messages signal)))
           (msg-id (alist-get 'id json))
           (text (alist-get 'text json)))
      (should (stringp text))
      (with-current-buffer (beeper-search-test--messages
                            (list :text text :chat id :chat-only t))
        (goto-char (point-min))
        (let ((found nil))
          (while (and (not found) (not (eobp)))
            (let ((msg (get-text-property (point) 'beeper-msg)))
              (if (and msg (get-text-property (point) 'beeper-search-hit)
                       (equal (beeper-msg-id msg) msg-id))
                  (setq found msg)
                (forward-line 1))))
          (should found)
          ;; The hit is filed under its member, as the server does.
          (should (equal (beeper-msg-chat-id found) signal)))
        (call-interactively (key-binding (kbd "RET"))))
      (should-not (beeper-store-chat-buffer signal))
      (should (beeper-store-chat-buffer id))
      (should (eq (window-buffer (selected-window)) (beeper-store-chat-buffer id)))
      (with-current-buffer (beeper-store-chat-buffer id)
        (should (derived-mode-p 'beeper-chat-mode))
        (should (equal beeper-chat--id id))
        (beeper-test-wait
         (lambda () (and (null beeper-chat--loading)
                         (beeper-msg-at-point)
                         (equal (beeper-msg-id (beeper-msg-at-point)) msg-id)))
         20)))))

(ert-deftest beeper-search-test-unified-more-messages ()
  "The messages beyond the first ones are a message search."
  (beeper-search-test--with-results
    (should-not (member "[All matching messages]" (beeper-search-test--lines)))
    (beeper-search-choose-accounts
     (list (beeper-search-test--account "nightowl")))
    (setf (beeper-search--answer-more-p beeper-search--unified) t)
    (beeper-search--unified-draw)
    (should (member "[All matching messages]" (beeper-search-test--lines)))
    (beeper-fake-clear-requests)
    (goto-char (point-min))
    (search-forward "[All matching messages]")
    (push-button (match-beginning 0))
    (beeper-test-wait (lambda () (not beeper-search--loading)))
    (should (equal (buffer-name) "*Beeper search*"))
    (should-not beeper-search--unified)
    (should (equal beeper-search--buffer-criteria
                   (list :text "harbor"
                         :accounts (list (beeper-search-test--account "nightowl")))))
    (should (equal (beeper-search-test--sorted
                    (plist-get (car (beeper-search-test--requests
                                     "/v1/messages/search"))
                               :query))
                   (beeper-search-test--sorted
                    (append `(("query" . "harbor")
                              ("accountIDs" . ,(beeper-search-test--account
                                                "nightowl")))
                            beeper-search-test--fixed-params))))))

(ert-deftest beeper-search-test-unified-return ()
  (beeper-search-test--with-fake
    (let* ((root (beeper-root-buffer))
           (chats (hash-table-count (buffer-local-value 'beeper-root--nodes root))))
      (should (> chats 0))
      (beeper-search-test--search "harbor")
      ;; q returns to the chat list, as it was.
      (call-interactively (key-binding (kbd "q")))
      (should (eq (window-buffer) root))
      (with-current-buffer root
        (should (= chats (hash-table-count beeper-root--nodes)))
        (should (equal header-line-format "All · Inbox"))
        (should (string-prefix-p "[All" (nth 1 (beeper-search-test--lines))))
        (should-not (string-match-p "Search" (car (beeper-search-test--lines)))))
      ;; An empty search is refused, and leaves the results alone.
      (beeper-test-recording-reports
        (beeper-search "  ")
        (should (equal (mapcar (lambda (r) (take 2 r)) beeper-test-reports)
                       '((search refused)))))
      (should (eq (window-buffer) root))
      (with-current-buffer beeper-search--buffer-name
        (should (equal (plist-get beeper-search--buffer-criteria :text)
                       "harbor"))))))

(ert-deftest beeper-search-test-unified-error ()
  (beeper-search-test--with-fake
    (beeper-fake-fail "GET" "\\`/v1/search\\'" 500)
    (beeper-search-test--search "harbor")
    (should (equal (beeper-search-test--first-line)
                   "Search: harbor · All accounts (failed)"))
    (should (member "Search failed: Failed to execute tool (500).  \
Press g to try again.  Press q to leave."
                    (beeper-search-test--lines)))
    ;; g tries again.
    (call-interactively (key-binding (kbd "g")))
    (beeper-test-wait
     (lambda () (eq (beeper-search--answer-status beeper-search--unified) 'done)))
    (should (string-match-p "Search: harbor · All accounts (3 chats"
                            (beeper-search-test--first-line)))))

(ert-deftest beeper-search-test-unified-stale-answer ()
  "An answer to a search shown no more is dropped: run again, or replaced."
  (beeper-search-test--with-fake
    (beeper-search-test--seed)
    (let* ((orig (symbol-function 'beeper-api-search))
           (full (let (json)
                   (funcall orig "harbor" :then (lambda (j) (setq json j)))
                   (beeper-test-wait (lambda () json))
                   json))
           (empty '((results (chats) (in_groups) (messages (items)))))
           (answers nil))
      (cl-letf (((symbol-function 'beeper-api-search)
                 (lambda (_text &rest keys)
                   (setq answers (append answers (list (plist-get keys :then)))))))
        (beeper-test-recording-reports
          (switch-to-buffer (beeper-root-buffer))
          (beeper-search "harbor")
          (set-buffer beeper-search--buffer-name)
          (beeper-search-rerun)
          (should (= 2 (length answers)))
          ;; The second search is answered first; the first one's
          ;; answer, with results, comes after it and is not drawn.
          (funcall (nth 1 answers) empty)
          (let ((text (buffer-string))
                (pos (point)))
            (funcall (nth 0 answers) full)
            (should (equal (buffer-string) text))
            (should (= (point) pos)))
          (should (equal (beeper-search-test--first-line)
                         "Search: harbor · All accounts (0 chats, 0 groups, 0 messages)"))
          (should (= (cl-count 'search beeper-test-reports :key #'car) 1))
          ;; Nor is one that comes after a message search took the buffer.
          (beeper-search-rerun)
          (beeper-search--messages-show '(:text "harbor"))
          (beeper-test-wait (lambda () (not beeper-search--loading)))
          (let ((text (buffer-string)))
            (funcall (nth 2 answers) full)
            (should-not beeper-search--unified)
            (should (equal (buffer-string) text)))
          (should (= (cl-count 'search beeper-test-reports :key #'car) 1)))))))

(defmacro beeper-search-test--counting-draws (var &rest body)
  "Run BODY with VAR counting the redraws of a search of chats and messages."
  (declare (indent 1) (debug t))
  (let ((count (make-symbol "count")))
    `(let ((,count (lambda (&rest _) (cl-incf ,var))))
       (advice-add 'beeper-search--unified-draw :before ,count)
       (unwind-protect (progn ,@body)
         (advice-remove 'beeper-search--unified-draw ,count)))))

(defun beeper-search-test--rename (id title &optional fields)
  "Give chat ID the TITLE and FIELDS, an alist, on the fake server.
First let the one before, such as `beeper-search-test--seed' sends,
go out, then the 250 ms in which the server drops a repeated
chat.upserted: that one would swallow this one, as a stock server
does."
  (beeper-test-wait-idle)
  (beeper-test-wait-idle beeper-fake--dedupe-seconds)
  (beeper-fake-update-chat id (cons (cons 'title title) fields)))

(ert-deftest beeper-search-test-unified-rebuild-keeps-positions ()
  "Choosing accounts keeps point on its result, the mark and the window start."
  (beeper-search-test--with-results
    ;; harbor.dev also appears under the groups heading, and the
    ;; WhatsApp message above it goes away when narrowing.
    (beeper-search-test--goto-line "^nightowl · ")
    (forward-char 4)
    (let ((msg (beeper-msg-id (get-text-property (point) 'beeper-msg)))
          (column (current-column)))
      (beeper-search-choose-accounts (list (beeper-search-test--account "nightowl")))
      (should (equal (beeper-msg-id (get-text-property (point) 'beeper-msg)) msg))
      (should (= column (current-column))))
    ;; A chat in the second section stays in that section.
    (goto-char (point-min))
    (search-forward "Groups with a matching member")
    (should (re-search-forward "harbor\\.dev" nil t))
    (beeper-search-choose-accounts nil)
    (should (equal (beeper-chat-title (beeper-chat-at-point)) "harbor.dev"))
    (should (> (line-number-at-pos)
               (save-excursion
                 (goto-char (point-min))
                 (search-forward "Groups with a matching member")
                 (line-number-at-pos))))
    ;; Point on a heading; the chats and groups above go, so every
    ;; line moves up.
    (beeper-search-test--goto-line "^Book club")
    (forward-char 3)
    (set-mark (point))
    (beeper-search-test--goto-line "^Messages (2)")
    (set-window-start (selected-window) (point))
    (set-window-point (selected-window) (point))
    (beeper-search-choose-accounts (list (beeper-search-test--account "Book club")))
    (should (member "Chats (0)" (beeper-search-test--lines)))
    (should (equal (buffer-substring-no-properties (point) (line-end-position))
                   "Messages (1)"))
    (should (= (window-start) (line-beginning-position)))
    (should (equal (buffer-substring-no-properties
                    (save-excursion (goto-char (mark)) (line-beginning-position))
                    (mark))
                   "Boo"))))

(ert-deftest beeper-search-test-unified-hidden-result-followed ()
  "A chat the accounts leave out is still followed, as a change may bring it in."
  (beeper-search-test--with-results
    (let ((id (beeper-search-test--chat-id "harbor.dev"))
          (wa (beeper-search-test--account "Book club")))
      (beeper-search-choose-accounts (list wa))
      (should (string-suffix-p "(0 chats, 0 groups, 1 message)"
                               (beeper-search-test--first-line)))
      ;; The chat moves to the account chosen, as a bridge might say.
      (beeper-search-test--rename id "harbor.dev" `((accountID . ,wa)))
      (beeper-test-wait
       (lambda () (string-suffix-p "(1 chat, 1 group, 1 message)"
                                   (beeper-search-test--first-line)))))))

(ert-deftest beeper-search-test-unified-message-chat-follows-store ()
  "A message result names its chat as the store has it now."
  (beeper-search-test--with-results
    (let ((id (beeper-search-test--chat-id "Book club")))
      ;; Book club is no chat result, only a message's chat.
      (should-not (member id (beeper-search-test--section-ids "Chats (3)")))
      (should (beeper-search-test--line-matching "\\`Book club 📚 · "))
      (beeper-search-test--rename id "Club renamed")
      (beeper-test-wait
       (lambda () (beeper-search-test--line-matching "\\`Club renamed · ")))
      (beeper-search-test--goto-line "^Club renamed · ")
      (should (equal (beeper-chat-title (get-text-property (point) 'beeper-chat))
                     "Club renamed")))))

(ert-deftest beeper-search-test-unified-new-day ()
  "Results drawn on another day are drawn again at the next change, as the list is."
  (beeper-search-test--with-fake
    (beeper-search-test--search "harbor")
    (setq beeper-search--day-end 0.0)
    ;; A chat that is not in the results.
    (beeper-search-test--rename (beeper-search-test--chat-id "Design team")
                                "Design team renamed")
    (beeper-test-wait (lambda () (> beeper-search--day-end (float-time))))))

(ert-deftest beeper-search-test-unified-narrowest-window ()
  "With the results in two windows, lines are cut to the narrower."
  (beeper-search-test--with-fake
    (beeper-search-test--search "harbor")
    (delete-other-windows)
    (let* ((narrow (selected-window))
           (wide (split-window-right 30)))
      (set-window-buffer wide (current-buffer))
      ;; The wide one selected, so that the selected window's width
      ;; would not do.
      (select-window wide)
      (should (< (window-max-chars-per-line narrow)
                 (window-max-chars-per-line wide)))
      (beeper-search--on-windows)
      (should (= beeper-view-width (window-max-chars-per-line narrow)))
      (beeper-search-test--goto-line "harbor\\.dev")
      (should (<= (string-width (buffer-substring (point) (line-end-position)))
                  (window-max-chars-per-line narrow))))))

(ert-deftest beeper-search-test-unified-renamed-results ()
  "A renamed results buffer follows the store and searches messages in itself.
Killing it leaves the other results following."
  (beeper-search-test--with-fake
    (let ((id (beeper-search-test--chat-id "harbor.dev")))
      (beeper-search-test--search "harbor")
      (rename-buffer "*beeper-search-test-kept*")
      (let ((kept (current-buffer)))
        (beeper-search-test--search "harbor")
        (should-not (eq kept (current-buffer)))
        (should-not (get-buffer-window kept t))
        ;; Both follow the store, the renamed one, in no window, too.
        (beeper-search-test--rename id "harbor.dev renamed")
        (dolist (buffer (list kept (current-buffer)))
          (with-current-buffer buffer
            (beeper-test-wait
             (lambda () (beeper-search-test--line-matching "renamed")))))
        ;; The renamed one's messages alone are searched there.
        (with-current-buffer kept
          (call-interactively #'beeper-search-all-messages)
          (beeper-test-wait (lambda () (not beeper-search--loading)))
          (should-not beeper-search--unified)
          (should (equal (plist-get beeper-search--buffer-criteria :text) "harbor")))
        (should beeper-search--unified)
        ;; A buffer that left the mode before it was killed counts no
        ;; more either.
        (with-current-buffer kept (fundamental-mode))
        (should-not (memq kept beeper-search--live))
        (kill-buffer kept))
      (beeper-search-test--rename id "harbor.dev again")
      (beeper-test-wait
       (lambda () (beeper-search-test--line-matching "harbor\\.dev again"))))))

(ert-deftest beeper-search-test-closed-not-failed ()
  "A search whose connection closed before the answer is not shown as failed."
  (beeper-search-test--with-fake
    (beeper-test-recording-reports
      (cl-letf (((symbol-function 'beeper-api-search)
                 (lambda (_text &rest keys)
                   (funcall (plist-get keys :else) (beeper-api--closed-error))))
                ((symbol-function 'beeper-api-search-messages)
                 (lambda (&rest keys)
                   (funcall (plist-get keys :else) (beeper-api--closed-error)))))
        (beeper-search-test--search "harbor")
        (should (equal (beeper-search-test--first-line)
                       "Search: harbor · All accounts (not answered)"))
        (should (member "Not answered: the connection to the server closed first.  \
Press g to search again.  Press q to leave."
                        (beeper-search-test--lines)))
        (should-not (beeper-search-test--line-matching "failed"))
        (beeper-search--messages-show '(:text "harbor"))
        (should (member "Not answered: the connection to the server closed first.  \
Press g to search again."
                        (beeper-search-test--lines)))
        (should (string-suffix-p ", not answered" header-line-format))
        ;; Neither is reported, as beeper-report says nothing of them.
        (should-not beeper-test-reports)))))

(ert-deftest beeper-search-test-unified-refresh-in-place-no-idle-timer ()
  "A change to a chat shown redraws its lines only, and keeps the mark.
It is drawn on an ordinary timer, never an idle one."
  (beeper-search-test--with-results
    (let ((id (beeper-search-test--chat-id "harbor.dev"))
          (draws 0))
      ;; The mark on the last message, point on harbor.dev in the groups.
      (beeper-search-test--goto-line "^nightowl · ")
      (forward-char 3)
      (set-mark (point))
      (goto-char (point-min))
      (search-forward "Groups with a matching member")
      (re-search-forward "harbor\\.dev")
      (let ((column (current-column))
            (window-start (window-start)))
        (beeper-search-test--counting-draws draws
          ;; The test macro makes idle timers ordinary ones; undo that here.
          (cl-letf (((symbol-function 'run-with-idle-timer)
                     (lambda (&rest _) (error "An idle timer"))))
            (beeper-search-test--rename id "harbor.dev renamed")
            (beeper-test-wait
             (lambda () (= 2 (cl-count-if
                              (lambda (l) (string-match-p "harbor\\.dev renamed" l))
                              (beeper-search-test--lines)))))))
        (should (= draws 0))
        (should (equal (beeper-chat-title (beeper-chat-at-point)) "harbor.dev renamed"))
        (should (= (current-column) column))
        (should (> (line-number-at-pos)
                   (save-excursion (goto-char (point-min))
                                   (search-forward "Groups with a matching member")
                                   (line-number-at-pos))))
        (should (= (window-start) window-start))
        (should (equal (buffer-substring-no-properties
                        (save-excursion (goto-char (mark)) (line-beginning-position))
                        (mark))
                       "nig"))))))

(ert-deftest beeper-search-test-unified-start-after-rerun ()
  "A new answer puts point at the start of the results, wherever it was."
  (beeper-search-test--with-results
    (goto-char (point-max))
    (beeper-search-rerun)
    (beeper-test-wait
     (lambda () (eq (beeper-search--answer-status beeper-search--unified) 'done)))
    (should (equal (buffer-substring-no-properties (point) (line-end-position))
                   "Chats (3)"))))

;;;; Message search

(defmacro beeper-search-test--in-utc (&rest body)
  "Run BODY with the local time zone set to UTC."
  (declare (indent 0) (debug t))
  `(unwind-protect
       (progn (set-time-zone-rule "UTC0") ,@body)
     (set-time-zone-rule nil)))

(defun beeper-search-test--messages (criteria)
  "Search messages for CRITERIA, wait, and return the results buffer."
  (let ((buffer (beeper-search--messages-show criteria)))
    (with-current-buffer buffer
      (beeper-test-wait (lambda () (not beeper-search--loading))))
    buffer))

(ert-deftest beeper-search-test-criteria-params ()
  (beeper-search-test--with-fake
    (beeper-search-test--in-utc
      (let* ((book (beeper-search-test--chat-id "Book club"))
             (wa (beeper-search-test--account "Book club"))
             (dc (beeper-search-test--account "nightowl"))
             (cases
              `((() . ())
                ((:text "harbor") . (("query" . "harbor")))
                ((:sender "me") . (("sender" . "me")))
                ((:after "2026-11-01") . (("dateAfter" . "2026-11-01T00:00:00+00:00")))
                ((:before "2026-11-08") . (("dateBefore" . "2026-11-08T00:00:00+00:00")))
                ((:media "image") . (("mediaTypes" . "image")))
                ((:chat ,book) . ())
                ((:chat ,book :chat-only t :accounts (,dc)) . (("chatIDs" . ,book)))
                ((:accounts (,wa)) . (("accountIDs" . ,wa)))
                ((:accounts (,wa ,dc)) . (("accountIDs" . ,wa) ("accountIDs" . ,dc)))
                ((:text "trip" :sender "others" :after "2026-11-01"
                        :before "2026-11-08" :media "link" :accounts (,wa))
                 . (("query" . "trip") ("sender" . "others")
                    ("dateAfter" . "2026-11-01T00:00:00+00:00")
                    ("dateBefore" . "2026-11-08T00:00:00+00:00")
                    ("mediaTypes" . "link") ("accountIDs" . ,wa))))))
        (pcase-dolist (`(,criteria . ,params) cases)
          (beeper-fake-clear-requests)
          (with-current-buffer (beeper-search-test--messages criteria)
            (should-not beeper-search--failure)
            (let ((requests (beeper-search-test--requests "/v1/messages/search")))
              (should (= 1 (length requests)))
              (should (equal (beeper-search-test--sorted
                              (plist-get (car requests) :query))
                             (beeper-search-test--sorted
                              (append params beeper-search-test--fixed-params)))))))
        (beeper-search-test--only-gets)))))

(ert-deftest beeper-search-test-results ()
  (beeper-search-test--with-fake
    (let* ((seeded (beeper-search-test--seed))
           (msg-id (alist-get 'id (car seeded)))
           (book (beeper-search-test--chat-id "Book club")))
      (with-current-buffer (beeper-search-test--messages '(:text "harbor"))
        (should (derived-mode-p 'beeper-search-mode))
        (should (equal (buffer-name) "*Beeper search*"))
        (let ((lines (beeper-search-test--lines)))
          (should (equal (seq-take lines 3)
                         '("Messages matching “harbor”" "No other criteria" "2 results")))
          (should (seq-find
                   (lambda (l)
                     (string-match-p
                      "\\`[0-9-]\\{10\\} [0-9:]\\{5\\} · nightowl · nightowl: harbor meetup at 7\\'"
                      l))
                   lines))
          (should (member "End of results." lines)))
        (should (string-match-p "\\`Beeper search: harbor · 2 results" header-line-format))
        ;; Point starts on the first result; n and p move by result.
        (should (get-text-property (point) 'beeper-search-hit))
        (beeper-search-test--goto-line "· Book club")
        (call-interactively (key-binding (kbd "RET")))
        (should (equal beeper-chat--id book))
        (beeper-test-wait
         (lambda () (and (null beeper-chat--loading)
                         (beeper-msg-at-point)
                         (equal (beeper-msg-id (beeper-msg-at-point)) msg-id))))))))

(ert-deftest beeper-search-test-results-criteria-header ()
  (beeper-search-test--with-fake
    (let ((book (beeper-search-test--chat-id "Book club")))
      (with-current-buffer (beeper-search-test--messages
                            `(:sender "me" :after "2020-01-01" :media "link"
                                      :chat ,book :chat-only t))
        (should (equal (nth 1 (beeper-search-test--lines))
                       "Sender: me · After: 2020-01-01 · Media: links · Chat: Book club 📚"))
        (should (member "No messages found." (beeper-search-test--lines)))))))

(ert-deftest beeper-search-test-paging ()
  (beeper-search-test--with-fake
    (let ((design (beeper-search-test--chat-id "Design team")))
      (with-current-buffer (beeper-search-test--messages
                            `(:chat ,design :chat-only t))
        (should (= 20 (beeper-search--count)))
        (should beeper-search--more-p)
        (should (member "[Load more]  (the next 20)"
                        (beeper-search-test--lines)))
        (let ((cursor beeper-search--cursor))
          (should cursor)
          (beeper-fake-clear-requests)
          (goto-char (point-max))
          (push-button (save-excursion (search-backward "[Load more]")))
          (beeper-test-wait (lambda () (not beeper-search--loading)))
          (let ((query (plist-get (car (beeper-search-test--requests
                                        "/v1/messages/search"))
                                  :query)))
            (should (equal (cdr (assoc "cursor" query)) cursor))
            (should (equal (cdr (assoc "direction" query)) "before"))
            (should (equal (cdr (assoc "chatIDs" query)) design))))
        (should (= 40 (beeper-search--count)))
        ;; Point that waited at the end moved to the first new result.
        (should (eq (ewoc-locate beeper-search--ewoc) (ewoc-nth beeper-search--ewoc 20)))
        (let ((ids (mapcar (lambda (item) (beeper-msg-id (car item)))
                           (ewoc-collect beeper-search--ewoc #'always))))
          (should (= 40 (length (delete-dups (copy-sequence ids))))))
        ;; Results come newest first across pages.
        (let ((times (mapcar (lambda (item) (beeper-msg-time (car item)))
                             (ewoc-collect beeper-search--ewoc #'always))))
          (should (equal times (sort (copy-sequence times) #'>))))
        ;; g starts again from the first page.
        (beeper-fake-clear-requests)
        (call-interactively (key-binding (kbd "g")))
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (should (= 20 (beeper-search--count)))
        (should-not (assoc "cursor" (plist-get (car (beeper-search-test--requests
                                                     "/v1/messages/search"))
                                               :query)))
        (beeper-search-test--only-gets)))))

(ert-deftest beeper-search-test-results-error ()
  (beeper-search-test--with-fake
    (beeper-fake-fail "GET" "\\`/v1/messages/search\\'" 400 "VALIDATION_ERROR"
                      "Invalid datetime")
    (with-current-buffer (beeper-search-test--messages '(:text "harbor"))
      (should (member "Search failed: Invalid datetime (400).  Press g to try again."
                      (beeper-search-test--lines)))
      (should (string-match-p "failed\\'" header-line-format))
      (call-interactively (key-binding (kbd "g")))
      (beeper-test-wait (lambda () (not beeper-search--loading)))
      (should-not beeper-search--failure)
      (should (member "No messages found." (beeper-search-test--lines))))))

(ert-deftest beeper-search-test-results-page-error ()
  (beeper-search-test--with-fake
    (let ((design (beeper-search-test--chat-id "Design team")))
      (with-current-buffer (beeper-search-test--messages `(:chat ,design :chat-only t))
        (beeper-fake-fail "GET" "\\`/v1/messages/search\\'" 500)
        (beeper-search-load-more)
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (should (= 20 (beeper-search--count)))
        (should (member "Search failed: Failed to execute tool (500).  [Try again]"
                        (beeper-search-test--lines)))
        (beeper-search-load-more)
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (should (= 40 (beeper-search--count)))))))

(ert-deftest beeper-search-test-results-choose-accounts ()
  "a in a message search runs it again for the accounts chosen."
  (beeper-search-test--with-fake
    (let ((wa (beeper-search-test--account "Book club"))
          (book (beeper-search-test--chat-id "Book club")))
      (with-current-buffer (beeper-search-test--messages '(:text "harbor"))
        (beeper-fake-clear-requests)
        (beeper-search-test--answering (list (cdr (assoc wa (beeper-root-account-name-alist))))
          (call-interactively (key-binding (kbd "a"))))
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (should (equal beeper-search--buffer-criteria
                       `(:text "harbor" :accounts (,wa))))
        (should (equal (cdr (assoc "accountIDs"
                                   (plist-get (car (beeper-search-test--requests
                                                    "/v1/messages/search"))
                                              :query)))
                       wa)))
      ;; A search of one chat is refused, without asking.
      (with-current-buffer (beeper-search-test--messages
                            `(:chat ,book :chat-only t))
        (beeper-fake-clear-requests)
        (beeper-test-recording-reports
          (cl-letf (((symbol-function 'completing-read-multiple)
                     (lambda (&rest _) (error "Asked"))))
            (call-interactively (key-binding (kbd "a"))))
          (should (equal (mapcar (lambda (r) (take 2 r)) beeper-test-reports)
                         '((search-accounts refused)))))
        (should-not (beeper-search-test--requests "/v1/messages/search"))))))

(ert-deftest beeper-search-test-disconnected ()
  "Results are dropped when the store empties, and an answer still to come too."
  (beeper-search-test--with-results
    (let* ((design (beeper-search-test--chat-id "Design team"))
           (answer nil)
           (unified (current-buffer))
           (messages (with-current-buffer
                         (generate-new-buffer "*beeper-search-test-messages*")
                       (beeper-search-mode)
                       (current-buffer))))
      (beeper-search--messages-show `(:chat ,design :chat-only t) messages)
      (with-current-buffer messages
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (should (= 20 (beeper-search--count))))
      ;; A third search waits for its answer.
      (let ((waiting (generate-new-buffer "*beeper-search-test-waiting*")))
        (with-current-buffer waiting
          (beeper-search-mode)
          (setq beeper-search--buffer-criteria '(:text "harbor"))
          (cl-letf (((symbol-function 'beeper-api-search)
                     (lambda (_text &rest keys)
                       (setq answer (plist-get keys :then)))))
            (beeper-search--unified-run)))
        (beeper-store-disconnect)
        (with-current-buffer unified
          (should (equal (beeper-search-test--first-line)
                         "Search: harbor · All accounts (not connected)"))
          (should (member "Not connected: the results came from a connection \
since closed.  Press g to search again once connected.  Press q to leave."
                          (beeper-search-test--lines)))
          (should-not (beeper-search-test--line-matching "harbor\\.dev")))
        (with-current-buffer messages
          (should (= 0 (beeper-search--count)))
          (should (member "Not connected: the results came from a connection \
since closed.  Press g to search again once connected."
                          (beeper-search-test--lines)))
          (should (string-suffix-p ", not connected" header-line-format)))
        (with-current-buffer waiting
          (let ((text (buffer-string)))
            (funcall answer '((results (chats) (in_groups) (messages (items)))))
            (should (equal (buffer-string) text))
            (should (string-suffix-p "(not connected)"
                                     (beeper-search-test--first-line)))))))))

(ert-deftest beeper-search-test-results-moves ()
  "n and p in a message search move by result, from the header and the footer."
  (beeper-search-test--with-fake
    (let ((design (beeper-search-test--chat-id "Design team")))
      (with-current-buffer (beeper-search-test--messages
                            `(:chat ,design :chat-only t))
        (let ((nth-start (lambda (n) (ewoc-location (ewoc-nth beeper-search--ewoc n)))))
          (goto-char (point-min))
          (beeper-search-next-result)
          (should (= (point) (funcall nth-start 0)))
          (beeper-search-next-result 3)
          (should (= (point) (funcall nth-start 3)))
          (beeper-search-previous-result 2)
          (should (= (point) (funcall nth-start 1)))
          (goto-char (point-max))
          (beeper-search-previous-result)
          (should (= (point) (funcall nth-start -1)))
          ;; Past the last, point stays.
          (beeper-search-next-result)
          (should (= (point) (funcall nth-start -1)))
          (goto-char (funcall nth-start 1))
          (beeper-search-previous-result 5)
          (should (= (point) (funcall nth-start 1))))))))

(ert-deftest beeper-search-test-initial-criteria ()
  (beeper-search-test--with-fake
    (let ((book (beeper-search-test--chat-id "Book club"))
          (wa (beeper-search-test--account "Book club")))
      ;; From a chat buffer: that chat only.
      (with-current-buffer (beeper-chat-open book)
        (should (equal (beeper-search--initial-criteria)
                       `(:chat ,book :chat-only t))))
      (with-current-buffer (beeper-root-buffer)
        ;; From the chat list: its account, and the chat at point
        ;; available but off.
        (should (equal (beeper-search--initial-criteria)
                       '(:chat nil :accounts nil)))
        (beeper-root-choose-account wa)
        (beeper-search-test--goto-line "Design team")
        (should (equal (beeper-search--initial-criteria)
                       `(:chat ,(beeper-search-test--chat-id "Design team")
                               :accounts (,wa)))))
      ;; From a search of chats and messages: its text and accounts.
      (beeper-search-test--search "harbor")
      (should (equal (beeper-search--initial-criteria)
                     `(:text "harbor" :accounts (,wa))))
      ;; From results: their criteria.
      (with-current-buffer (beeper-search-test--messages `(:text "trip" :accounts (,wa)))
        (should (equal (beeper-search--initial-criteria)
                       `(:text "trip" :accounts (,wa))))))))

;;;; Result order

(defun beeper-search-test--msg (id chat-id day sort-key)
  "Return message ID in CHAT-ID sent at noon UTC on November DAY 2026."
  (beeper-api-msg `((id . ,id) (chatID . ,chat-id) (accountID . "wa")
                    (senderName . "Sender") (text . ,(concat "text " id))
                    (timestamp . ,(format "2026-11-%02dT12:00:00.000Z" day))
                    (sortKey . ,sort-key))))

(defun beeper-search-test--days ()
  "Return the day of month of each result shown, in buffer order."
  (mapcar (lambda (item)
            (string-to-number (format-time-string
                               "%d" (beeper-msg-time (car item)) t)))
          (ewoc-collect beeper-search--ewoc #'always)))

(defmacro beeper-search-test--with-pages (spec &rest body)
  "Run BODY in a message search for x answered by pages, in turn.
SPEC is (PAGES [CURSORS]): PAGES evaluates to the answers, and
CURSORS, a symbol, is bound to the cursors asked for, latest first."
  (declare (indent 1) (debug ((form &optional symbolp) body)))
  (let ((pages (make-symbol "pages"))
        (cursors (or (cadr spec) (make-symbol "cursors"))))
    `(let ((,pages ,(car spec))
           (,cursors nil))
       (cl-letf (((symbol-function 'beeper-api-search-messages)
                  (lambda (&rest args)
                    (push (plist-get args :cursor) ,cursors)
                    (funcall (plist-get args :then) (pop ,pages)))))
         (unwind-protect
             (with-current-buffer (beeper-search--messages-show '(:text "x"))
               ,@body)
           (kill-buffer "*Beeper search*"))))))

(ert-deftest beeper-search-test-results-time-order ()
  ;; The server orders by sort key across chats, so pages come out of
  ;; time order; the buffer keeps every result so far newest first.
  (let ((chats (list (cons "a" (beeper-api-chat '((id . "a") (title . "Chat A"))))
                     (cons "b" (beeper-api-chat '((id . "b") (title . "Chat B")))))))
    (beeper-search-test--with-pages
        ((list (list :items (list (beeper-search-test--msg "1" "a" 20 "900")
                                  (beeper-search-test--msg "2" "b" 7 "800")
                                  (beeper-search-test--msg "3" "a" 9 "700")
                                  (beeper-search-test--msg "4" "b" 13 "600"))
                     :chats chats :has-more t :oldest-cursor "c1")
               (list :items (list (beeper-search-test--msg "5" "a" 15 "500")
                                  (beeper-search-test--msg "6" "b" 1 "400"))
                     :chats chats :has-more nil :oldest-cursor "c2"))
         cursors)
      (should (equal (beeper-search-test--days) '(20 13 9 7)))
      ;; Point starts on the newest result.
      (should (equal (beeper-msg-id (beeper-msg-at-point)) "1"))
      ;; Point on a result stays on it when the next page is sorted in.
      (beeper-search-test--goto-line "text 3")
      (forward-char 3)
      (let ((column (current-column)))
        (beeper-search-load-more)
        (should (equal (beeper-search-test--days) '(20 15 13 9 7 1)))
        (should (equal (beeper-msg-id (beeper-msg-at-point)) "3"))
        (should (= column (current-column))))
      ;; Paging still follows the server's cursor.
      (should (equal (reverse cursors) '(nil "c1")))
      (should (member "End of results." (beeper-search-test--lines))))))

(ert-deftest beeper-search-test-results-time-order-at-end ()
  ;; Point waiting at "Load more" goes to the first new result in
  ;; buffer order, wherever the sort put it.
  (beeper-search-test--with-pages
      ((list (list :items (list (beeper-search-test--msg "1" "a" 20 "9")
                                (beeper-search-test--msg "2" "a" 10 "8"))
                   :has-more t :oldest-cursor "c1")
             (list :items (list (beeper-search-test--msg "3" "b" 15 "7")
                                (beeper-search-test--msg "4" "b" 5 "6"))
                   :has-more nil :oldest-cursor "c2")))
    (goto-char (point-max))
    (beeper-search-load-more)
    (should (equal (beeper-search-test--days) '(20 15 10 5)))
    (should (equal (beeper-msg-id (beeper-msg-at-point)) "3"))))

;;;; Criteria readers

(ert-deftest beeper-search-test-dates ()
  (beeper-search-test--in-utc
    (should (equal (beeper-search--date-iso "2026-11-01") "2026-11-01T00:00:00+00:00"))
    (should-not (beeper-search--date-iso "2026-02-31"))
    (should-not (beeper-search--date-iso "1/11/2026"))
    (should-not (beeper-search--date-iso nil)))
  (let ((answers '("yesterday" "2026-13-01" " 2026-11-02 ")))
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _) (pop answers))))
      (should (equal (beeper-search--read-after nil) "2026-11-02"))))
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
    (should-not (beeper-search--read-before "2026-11-02")))
  (should-error (beeper-search--check '(:after "2026-11-08" :before "2026-11-01"))
                :type 'user-error)
  (should-not (beeper-search--check '(:after "2026-11-01" :before "2026-11-08"))))

(ert-deftest beeper-search-test-readers ()
  (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "images")))
    (should (equal (beeper-search--read-media nil) "image")))
  (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "all messages")))
    (should-not (beeper-search--read-media "image")))
  (let ((beeper-search--criteria '(:chat "c1")))
    (should (beeper-search--toggle-chat-only nil))
    (should-not (beeper-search--toggle-chat-only t)))
  (let ((beeper-search--criteria nil))
    (should-not (beeper-search--toggle-chat-only nil))))

(provide 'beeper-search-test)

;;; beeper-search-test.el ends here
