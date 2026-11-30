;;; beeper-merge-test.el --- Merging, editing and unmerging merged chats  -*- lexical-binding: t; -*-

;;; Commentary:

;; The commands of beeper-merge.el against test/beeper-fake.el, with
;; the helpers of test/beeper-info-test.el.  Prompts are answered by
;; stubbing `completing-read', `completing-read-multiple', `read-string'
;; and `yes-or-no-p', or, where the prompt itself is under test, by
;; typing into it with `execute-kbd-macro'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-merge)
(require 'beeper-info-test)

(defmacro beeper-merge-test--with-patched (&rest body)
  "Run BODY connected to a fresh patched fake server.
A chat list is drawn hidden, so at its fixed width: wide enough here
for its rows to show their previews."
  (declare (indent 0) (debug t))
  `(let ((beeper-root-fill-column 100))
     (beeper-test-with-fake
         (:patched t :ready (and (beeper-test-ready-p t) (beeper-store-accounts)))
       ,@body)))

(defun beeper-merge-test--direct (id &rest people)
  "Return the direct chat ID with the user and PEOPLE, participant alists."
  (beeper-api-chat
   `((id . ,id) (type . "single") (title . ,id)
     (participants
      (items . ,(vconcat (cons '((id . "@me") (fullName . "Me Myself") (isSelf . t))
                               people)))))))

(defun beeper-merge-test--add (name)
  "Return an answer adding NAME to the chats already in the prompt."
  (lambda (initial) (concat initial name)))

(defun beeper-merge-test--type (keys fn)
  "Call FN as a command, type KEYS, a `kbd' string, and return its value.
KEYS answer the prompts FN shows: they go through the real minibuffer."
  (let* ((value nil)
         (overriding-terminal-local-map
          (define-keymap "C-c z" (lambda () (interactive) (setq value (funcall fn))))))
    (execute-kbd-macro (kbd (concat "C-c z " keys)))
    value))

(defmacro beeper-merge-test--capturing-offered (offered &rest body)
  "Run BODY with what a prompt for chats offers set in OFFERED, a symbol.
That is a list of (NAME . ANNOTATION)."
  (declare (indent 1) (debug t))
  (let ((read (make-symbol "read")))
    `(cl-letf* ((,read (symbol-function 'completing-read-multiple))
                ((symbol-function 'completing-read-multiple)
                 (lambda (prompt table &rest args)
                   (let ((annotate (completion-metadata-get
                                    (completion-metadata "" table nil)
                                    'annotation-function)))
                     (setq ,offered
                           (mapcar (lambda (name) (cons name (funcall annotate name)))
                                   (all-completions "" table))))
                   (apply ,read prompt table args))))
       ,@body)))

(defun beeper-merge-test--merge (chat with)
  "Merge CHAT with the chat titled WITH, under the name offered."
  (beeper-test-with-prompts
    (setq beeper-test-answers
          (list (cons "\\`Merge" (beeper-merge-test--add with))
                (cons "\\`Name" #'identity)))
    (beeper-chat-merge chat)))

(ert-deftest beeper-merge-test-merge-keys ()
  "Merge suggestion keys and suggestions, as Beeper Desktop makes them."
  (should (equal (beeper-merge--keys
                  (beeper-merge-test--direct
                   "a" '((id . "@o") (fullName . "  Sophie   MOROZ ")
                         (phoneNumber . "+1 (555) 010-0261")
                         (email . " Sophie@Example.COM "))))
                 '("tel:+15550100261" "mailto:sophie@example.com"
                   "name:sophie moroz")))
  ;; A name of one word is no key; nor is an empty phone number.
  (should-not (beeper-merge--keys
               (beeper-merge-test--direct
                "a" '((id . "@o") (fullName . "Benji") (phoneNumber . "")))))
  ;; The user and those who left are not the other person.
  (should (equal (beeper-merge--keys
                  (beeper-merge-test--direct
                   "a" '((id . "@gone") (fullName . "Gone Person") (hasExited . t))
                   '((id . "@o") (fullName . "Ann Lee"))))
                 '("name:ann lee")))
  (should-not (beeper-merge--keys (beeper-merge-test--direct "a")))
  ;; Chats sharing any key with those chosen are suggested.
  (let* ((a (beeper-merge-test--direct "a" '((id . "@1") (fullName . "Ann Lee")
                                             (phoneNumber . "+1 555 0101"))))
         (b (beeper-merge-test--direct "b" '((id . "@2") (fullName . "Ann")
                                             (phoneNumber . "+15550101"))))
         (c (beeper-merge-test--direct "c" '((id . "@3") (fullName . "ann  lee"))))
         (d (beeper-merge-test--direct "d" '((id . "@4") (fullName . "Bob Ross")
                                             (email . "ann@example.com"))))
         (e (beeper-merge-test--direct "e" '((id . "@5") (fullName . "Eve")
                                             (email . "ANN@example.com ")))))
    (should (equal (mapcar #'beeper-chat-id
                           (beeper-merge--suggested (list a) (list a b c d e)))
                   '("b" "c")))
    (should (equal (mapcar #'beeper-chat-id
                           (beeper-merge--suggested (list a d) (list a b c d e)))
                   '("b" "c" "e")))
    (should-not (beeper-merge--suggested nil (list a b)))
    ;; The name offered: the first other person's full name.
    (should (equal (beeper-merge--name (list (beeper-merge-test--direct "x") b a))
                   "Ann"))
    (should (equal (beeper-merge--name (list (beeper-merge-test--direct "x")))
                   "x"))))

(defun beeper-merge-test--merge-from (chat-id name)
  "Merge CHAT-ID with the chat NAME, from CHAT-ID's line in the chat list.
The merged chat takes the name offered.  Return (OFFERED . PROMPTS):
the chats offered to merge, each name with its annotation, and the
prompts shown, as `beeper-test-prompts' has them."
  (let (offered)
    (with-current-buffer (beeper-root-buffer)
      (beeper-root--flush)
      (goto-char (ewoc-location (gethash chat-id beeper-root--nodes)))
      (beeper-test-with-prompts
        (setq beeper-test-answers
              (list (cons "\\`Merge chats (separate chats with \";\"): "
                          (beeper-merge-test--add name))
                    (cons "\\`Name of the merged chat" #'identity)))
        (beeper-merge-test--capturing-offered offered
          (call-interactively #'beeper-chat-merge))
        (cons offered beeper-test-prompts)))))

(ert-deftest beeper-merge-test-merge ()
  "Merging from the chat list creates a merged chat over the chats chosen."
  (beeper-info-test--with-fake
    (let* ((tobias (beeper-chat-id (beeper-info-test--chat "Tobias Barker")))
           ;; Tobias on Signal too, with the same phone number.
           (other (alist-get
                   'id (beeper-fake--make-chat
                        "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1" "single" "Tobias B."
                        (list '((id . "@signal_tobias:beeper.local")
                                (fullName . "Tobias Barker")
                                (phoneNumber . "+15550100202")
                                (cannotMessage . :false) (isSelf . :false)
                                (isAdmin . :false) (isPending . :false)
                                (isNetworkBot . :false))))))
           offered)
      (beeper-store-refresh-chat other)
      (beeper-test-wait (lambda () (beeper-store-chat other)))
      (beeper-test-settle)
      (pcase-let ((`(,chats . ,prompts) (beeper-merge-test--merge-from tobias "Tobias B.")))
        (setq offered chats)
        ;; The chat at point comes first in the answer, ready for more.
        (should (equal (nth 2 (cadr prompts)) "Tobias Barker; "))
        ;; The name offered is the other person's.
        (should (equal (nth 2 (car prompts)) "Tobias Barker")))
      ;; Tobias's other chat is suggested first, the chat already named
      ;; last; members, merged chats and groups are not offered.
      (let ((names (mapcar #'car offered)))
        (should (equal (car names) "Tobias B."))
        (should (equal (car (last names)) "Tobias Barker"))
        (should (string-suffix-p "  chosen" (cdr (assoc "Tobias Barker" offered))))
        ;; Annotated with its network, the other person's number and the
        ;; date of its last activity.
        (should (equal (substring-no-properties (cdr (assoc "Tobias B." offered)))
                       (format "  Signal • +15550100202  %s  suggested"
                               (format-time-string
                                "%Y-%m-%d"
                                (beeper-chat-last-activity (beeper-store-chat other))))))
        (should-not (cl-intersection names '("Sophie Morgan" "Evelyn Turner"
                                             "Sophie Morgan (WhatsApp)")
                                     :test #'equal))
        (should-not (member "Household 👨‍👩‍👧" names)))
      (beeper-test-wait-message "Merged 2 chats into Tobias Barker")
      (let ((write (car (beeper-test-writes))))
        (should (equal (plist-get write :path) "/_matrix/client/v3/createRoom"))
        (should (equal (plist-get write :body)
                       `((creation_content (type . "com.beeper.union")
                                           (com.beeper.union . t))
                         (initial_state
                          . [((type . "m.room.name") (state_key . "")
                              (content (name . "Tobias Barker")))
                             ((type . "m.space.child") (state_key . ,tobias)
                              (content (via . ["beeper.com"])))
                             ((type . "m.space.child") (state_key . ,other)
                              (content (via . ["beeper.com"])))])
                         (preset . "private_chat") (visibility . "private")))))
      ;; The merged chat comes in; its members leave the list.
      (beeper-test-wait
       (lambda () (cl-find-if (lambda (chat)
                                (equal (beeper-chat-merged-ids chat) (list tobias other)))
                              (beeper-store-chats))))
      (should-not (beeper-store-listed-p (beeper-store-chat tobias)))
      (should-not (beeper-store-listed-p (beeper-store-chat other)))
      (should-not (beeper-info-test--line tobias)))))

(ert-deftest beeper-merge-test-merge-refused ()
  "A merged chat the server refuses shows its error and changes nothing."
  (beeper-info-test--with-fake
    (let ((tobias (beeper-info-test--chat "Tobias Barker"))
          (listed (lambda () (sort (mapcar #'beeper-chat-id (beeper-store-listed-chats))
                                   #'string<)))
          (merged (lambda () (cl-count-if #'beeper-chat-merged-p (beeper-store-chats)))))
      (let ((before (funcall listed))
            (count (funcall merged)))
        (beeper-fake-fail "POST" "createRoom" 403 "M_FORBIDDEN"
                          "You have reached your limit of merged chats")
        (beeper-merge-test--merge tobias "Katherine Lowe")
        (beeper-test-wait-message "Beeper: could not merge the chats: You have \
reached your limit of merged chats (403)")
        (beeper-test-wait-idle)
        (should (equal (funcall listed) before))
        (should (= (funcall merged) count))
        (should (beeper-info-test--line (beeper-chat-id tobias))))
      ;; Fewer than two chats, a name that is no chat or a chat that
      ;; cannot be merged, or no name: nothing is sent.
      (beeper-fake-clear-requests)
      (beeper-test-with-prompts
        (dolist (case '(("" . "Choose at least 2 chats")
                        ("Tobias Barker; ; Tobias Barker" . "Choose at least 2 chats")
                        ("Tobias Barker; Nobody; Katherine Lowe; No One"
                         . "No chats called Nobody; No One")
                        ("Nobody" . "No chat called Nobody")
                        ("Tobias Barker; Household 👨‍👩‍👧"
                         . "Household 👨‍👩‍👧 cannot be merged")
                        ("Sophie Morgan; Tobias Barker"
                         . "Sophie Morgan cannot be merged")))
          (setq beeper-test-answers (list (cons "\\`Merge" (car case))))
          (should (equal (cadr (should-error (beeper-chat-merge tobias)
                                             :type 'user-error))
                         (cdr case))))
        (setq beeper-test-answers
              (list (cons "\\`Merge" (beeper-merge-test--add "Katherine Lowe"))
                    (cons "\\`Name" "  ")))
        (should (equal (cadr (should-error (beeper-chat-merge tobias)
                                           :type 'user-error))
                       "A merged chat needs a name; nothing merged"))
        ;; Groups and merged chats cannot be merged.
        (should (equal (cadr (should-error
                              (beeper-chat-merge (beeper-info-test--chat "Household 👨‍👩‍👧"))
                              :type 'user-error))
                       "Household 👨‍👩‍👧 cannot be merged"))
        (should (equal (cadr (should-error
                              (beeper-chat-merge (beeper-info-test--chat "Sophie Morgan"))
                              :type 'user-error))
                       "Sophie Morgan cannot be merged")))
      (beeper-test-no-writes))))

(ert-deftest beeper-merge-test-read-members-typed ()
  "The real prompt splits at semicolons only, and takes each chat once.
Names may hold commas; stray separators and spaces are nothing.  Two
chats with one title are told apart by the other person's number or
user name and the date of their last activity."
  (let* ((day (lambda (iso) (format-time-string
                             "%Y-%m-%d" (float-time (date-to-time iso)))))
         (chat (lambda (id title activity person)
                 (beeper-api-chat
                  `((id . ,id) (type . "single") (title . ,title)
                    (lastActivity . ,activity)
                    (participants
                     (items . [((id . "@me") (isSelf . t)) ,person]))))))
         (ann (funcall chat "a" "Lee, Ann" "2026-04-11T10:00:00Z"
                       '((id . "@a") (fullName . "Ann Lee"))))
         (bob (funcall chat "b" "Bob Ross" "2026-04-12T10:00:00Z"
                       '((id . "@b") (fullName . "Bob Ross"))))
         (ophelia (funcall chat "o1" "Oksana" "2026-03-01T10:00:00Z"
                          '((id . "@o1") (fullName . "Oksana")
                            (phoneNumber . "+380 67 000 0001"))))
         (ophelia-2 (funcall chat "o2" "Oksana" "2025-12-24T10:00:00Z"
                            '((id . "@o2") (fullName . "Oksana")
                              (username . "ophelia_k"))))
         (candidates (list bob ann ophelia ophelia-2))
         (offered nil))
    (should (equal (beeper-merge-test--type
                    "Lee TAB ; ; C-q SPC Bob TAB C-q SPC ; Lee TAB ; RET"
                    (lambda () (beeper-merge--read-members "Merge chats" nil
                                                           candidates 2)))
                   (list ann bob)))
    ;; The chat named is offered last, and the annotations tell the
    ;; two called Oksana apart.
    (beeper-merge-test--capturing-offered offered
      (should (equal (beeper-merge-test--type
                      "RET" (lambda () (beeper-merge--read-members
                                        "Members" (list ophelia) candidates 1)))
                     (list ophelia))))
    (should (equal offered
                   `(("Bob Ross" . ,(concat "  " (funcall day "2026-04-12T10:00:00Z")))
                     ("Lee, Ann" . ,(concat "  " (funcall day "2026-04-11T10:00:00Z")))
                     ("Oksana (?) <2>" . ,(concat "  @ophelia_k  "
                                                 (funcall day "2025-12-24T10:00:00Z")))
                     ("Oksana (?)" . ,(concat "  +380 67 000 0001  "
                                             (funcall day "2026-03-01T10:00:00Z")
                                             "  chosen")))))))

;;;; The merged row's preview

(defun beeper-merge-test--listed-preview (id)
  "Return the preview the fake's chat list gives the merged chat ID.
A cons of the message ID and text; the list gives it the merged ID."
  (let ((preview (alist-get 'preview (beeper-fake-chat id))))
    (should preview)
    (cons (alist-get 'id preview) (alist-get 'text preview))))

(defun beeper-merge-test--holder (msg-id members)
  "Return the one of MEMBERS, chat IDs, whose messages hold MSG-ID."
  (cl-find-if (lambda (member)
                (cl-find msg-id (beeper-fake-messages member)
                         :key (lambda (m) (alist-get 'id m)) :test #'equal))
              members))

(defun beeper-merge-test--check-preview (id)
  "Check the merged chat ID's row shows the list's preview, its holder known.
Return the member holding it."
  (let* ((listed (beeper-merge-test--listed-preview id))
         (members (beeper-chat-merged-ids (beeper-store-chat id)))
         (holder (beeper-merge-test--holder (car listed) members)))
    (should holder)
    (beeper-test-wait
     (lambda () (let ((preview (beeper-chat-preview (beeper-store-chat id))))
                  (and preview (equal (beeper-msg-id preview) (car listed))))))
    ;; The row may cut the text short.
    (should (string-search (substring (cdr listed) 0 (min 20 (length (cdr listed))))
                           (beeper-info-test--line id)))
    (should (equal (beeper-msg-chat-id
                    (beeper-store-merged-preview (beeper-store-chat id)))
                   holder))
    (should (equal (beeper-info--unread-member (beeper-store-chat id)) holder))
    holder))

(ert-deftest beeper-merge-test-merged-preview-after-merge ()
  "A chat just merged shows its newest message, its member known.
Fetched alone, a merged chat has no preview: only the list gives one."
  (beeper-info-test--with-fake
    (let ((tobias (beeper-chat-id (beeper-info-test--chat "Tobias Barker")))
          (katherine (beeper-chat-id (beeper-info-test--chat "Katherine Lowe")))
          merged)
      (beeper-merge-test--merge (beeper-store-chat tobias) "Katherine Lowe")
      (beeper-test-wait-message "Merged 2 chats into Tobias Barker")
      (beeper-test-wait
       (lambda () (setq merged (cl-find-if
                                (lambda (chat)
                                  (equal (beeper-chat-merged-ids chat)
                                         (list tobias katherine)))
                                (beeper-store-chats)))))
      (let ((id (beeper-chat-id merged)))
        (beeper-merge-test--check-preview id)
        ;; Asked once.
        (beeper-test-wait-idle)
        (should (= (cl-count-if
                    (lambda (r) (equal (plist-get r :path)
                                       (format "/v1/chats/%s/messages" id)))
                    (beeper-fake-requests))
                   1))))))

(ert-deftest beeper-merge-test-merged-preview-holder-removed ()
  "Removing the member holding the preview shows the newest one left."
  (beeper-merge-test--with-patched
    (beeper-root-buffer)
    (let* ((id (beeper-chat-id (beeper-info-test--chat "Sophie Morgan")))
           (holder (beeper-merge-test--check-preview id))
           (other (car (remove holder (beeper-chat-merged-ids (beeper-store-chat id)))))
           (network (beeper-account-network
                     (beeper-store-account
                      (beeper-chat-account-id (beeper-store-chat other))))))
      (beeper-test-with-prompts
        ;; Keep only the other member, named with its network.
        (setq beeper-test-answers
              (list (cons "\\`Members"
                          (lambda (initial)
                            (cl-find-if (lambda (name)
                                          (string-search (format "(%s)" network) name))
                                        (split-string initial "; "))))))
        (beeper-chat-edit-members (beeper-store-chat id)))
      (beeper-test-wait-message (format "Members of %s changed"
                                        (beeper-chat-title (beeper-store-chat id))))
      (beeper-test-wait
       (lambda () (equal (beeper-chat-merged-ids (beeper-store-chat id)) (list other))))
      (should (equal (beeper-merge-test--check-preview id) other)))))

(ert-deftest beeper-merge-test-unmerge ()
  "Unmerging leaves the merged chat: its members are listed again."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (members (beeper-chat-merged-ids merged)))
      (beeper-chat-open id)
      (beeper-test-wait (lambda () (beeper-store-chat-buffer id)))
      (with-current-buffer (beeper-info-test--merged-info "Sophie Morgan")
        (beeper-test-settle)
        (beeper-test-with-prompts
          (setq beeper-test-answers (list (cons "\\`Unmerge Sophie Morgan" (list nil t))))
          (call-interactively #'beeper-chat-unmerge)
          (should (member "Not unmerged" beeper-test-messages))
          (beeper-test-no-writes)
          (call-interactively #'beeper-chat-unmerge))
        (beeper-test-wait-message "Unmerged Sophie Morgan")
        (should (equal (plist-get (car (beeper-test-writes)) :path)
                       (format "/_matrix/client/v3/rooms/%s/leave" id)))
        ;; The merged chat goes, with its buffer; its members come back.
        (beeper-test-wait (lambda () (null (beeper-store-chat id))))
        (beeper-test-wait (lambda () (null (beeper-store-chat-buffer id))))
        (beeper-test-wait
         (lambda () (cl-every (lambda (member)
                                (let ((chat (beeper-store-chat member)))
                                  (and chat (beeper-store-listed-p chat))))
                              members)))
        (should (string-search "no longer available" (buffer-string)))
        ;; The chat list, shown, has them.
        (delete-other-windows)
        (dolist (member members)
          (should (beeper-info-test--line member)))))))

(ert-deftest beeper-merge-test-unmerge-keeps-input ()
  "Unmerging puts the merged buffer's unsent text on the kill ring.
No draft is written to the merged chat gone."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (kill-ring nil)
           buffer)
      (beeper-chat-open id)
      (beeper-test-wait (lambda () (setq buffer (beeper-store-chat-buffer id))))
      (with-current-buffer buffer
        (beeper-test-wait-idle)
        (goto-char (point-max))
        (insert "Unsent words"))
      (beeper-fake-clear-requests)
      (beeper-test-with-prompts
        (setq beeper-test-answers (list (cons "\\`Unmerge Sophie Morgan" (list t))))
        (beeper-chat-unmerge merged))
      (beeper-test-wait (lambda () (not (buffer-live-p buffer))))
      (beeper-test-wait-message
       "Unmerged Sophie Morgan.  Your unsent text is on the kill ring")
      (should (equal (car kill-ring) "Unsent words"))
      (beeper-test-wait-idle)
      (should-not (cl-find-if (lambda (r)
                                (and (equal (plist-get r :method) "PATCH")
                                     (equal (plist-get r :path)
                                            (concat "/v1/chats/" id))))
                              (beeper-fake-requests))))))

(ert-deftest beeper-merge-test-merged-manage ()
  "Members, the default member and the name change through the patch."
  (beeper-merge-test--with-patched
    (let* ((sophie (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id sophie))
           (wa (car (beeper-chat-merged-ids sophie)))
           (signal (cadr (beeper-chat-merged-ids sophie)))
           (tobias (beeper-chat-id (beeper-info-test--chat "Tobias Barker"))))
      (with-current-buffer (beeper-info-test--merged-info "Sophie Morgan")
        (beeper-test-settle)
        (beeper-test-with-prompts
          ;; Edit members: the Signal chat out, Tobias in.
          (setq beeper-test-answers
                (list (cons "\\`Members (separate chats with \";\"): "
                            (lambda (initial)
                              (should (equal initial "Sophie Morgan (WhatsApp); \
Sophie Morgan (Signal)"))
                              "Sophie Morgan (WhatsApp); Tobias Barker"))))
          (call-interactively #'beeper-chat-edit-members))
        (beeper-test-wait-message "Members of Sophie Morgan changed")
        (should (equal (plist-get (car (beeper-test-writes)) :body)
                       `((chatIDs . [,wa ,tobias]))))
        (beeper-test-wait
         (lambda () (equal (beeper-chat-merged-ids (beeper-store-chat id)) (list wa tobias))))
        (beeper-test-wait (lambda () (beeper-store-listed-p (beeper-store-chat signal))))
        (should-not (beeper-store-listed-p (beeper-store-chat tobias)))
        ;; Nothing changed: nothing sent.
        (beeper-test-settle)
        (beeper-test-with-prompts
          (setq beeper-test-answers (list (cons "\\`Members" #'identity)))
          (call-interactively #'beeper-chat-edit-members)
          (should (member "Members not changed" beeper-test-messages))
          ;; None left: unmerging is the way to that.
          (setq beeper-test-answers (list (cons "\\`Members" "")))
          (should (equal (cadr (should-error (call-interactively
                                              #'beeper-chat-edit-members)
                                             :type 'user-error))
                         "Choose at least one chat"))
          ;; The name, trimmed.
          (setq beeper-test-answers (list (cons "\\`Rename the merged chat to: "
                                                (list "Sophie Morgan" "  Soph  " " "))))
          (call-interactively #'beeper-chat-rename)
          (should (member "Name not changed" beeper-test-messages))
          ;; The answer brings the chat with the name saved: no fetch
          ;; on the chat.upserted is needed for it.
          (cl-letf (((symbol-function 'beeper-store-refresh-chat) #'ignore))
            (call-interactively #'beeper-chat-rename)
            (should (equal (nth 2 (car beeper-test-prompts)) "Sophie Morgan"))
            (beeper-test-wait-message "Renamed to Soph")
            (should (equal (beeper-chat-title (beeper-store-chat id)) "Soph")))
          (should (equal (plist-get (car (beeper-test-writes)) :body)
                         '((name . "Soph"))))
          (should (equal (cadr (should-error (call-interactively #'beeper-chat-rename)
                                             :type 'user-error))
                         "A merged chat needs a name; name not changed"))))
      ;; The default member of the merged chat over one network.
      (let ((evelyn (beeper-info-test--chat "Evelyn Turner")))
        (with-current-buffer (beeper-info-test--merged-info "Evelyn Turner")
          (beeper-test-settle)
          (beeper-test-with-prompts
            (setq beeper-test-answers
                  (list (cons "\\`Default member"
                              (list "Evelyn Turner, WhatsApp • +1 555-010-0177"
                                    "Evelyn Turner, WhatsApp • +1 555-010-0100"))))
            (call-interactively #'beeper-chat-set-default-member)
            (should (member "Default member not changed" beeper-test-messages))
            (call-interactively #'beeper-chat-set-default-member))
          (beeper-test-wait-message
           "Default member: Evelyn Turner, WhatsApp • +1 555-010-0100")
          (let ((first (car (beeper-chat-merged-ids evelyn))))
            (should (equal (mapcar (lambda (r) (list (plist-get r :path) (plist-get r :body)))
                                   (beeper-test-writes))
                           (list (list (format "/beeper-el/chats/%s/merge/default"
                                               (beeper-chat-id evelyn))
                                       `((chatID . ,first))))))
            ;; Nothing announces it: the chat is fetched again.
            (beeper-test-wait
             (lambda () (equal (beeper-chat-merge-default
                                (beeper-store-chat (beeper-chat-id evelyn)))
                               first)))
            (beeper-test-wait
             (lambda () (string-search "+1 555-010-0100 (default)\n"
                                       (buffer-string))))))))))

(ert-deftest beeper-merge-test-merged-edit-members-absent ()
  "Members not on this device stay, and every member here may go."
  (beeper-merge-test--with-patched
    (let* ((sophie (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id sophie))
           (signal (cadr (beeper-chat-merged-ids sophie))))
      ;; Gone from this device; the merged chat still names it.
      (beeper-fake-delete-chat signal)
      (beeper-test-wait (lambda () (null (beeper-store-chat signal))))
      (beeper-test-wait-idle (+ beeper-store--merged-refresh-delay 0.1))
      (should (member signal (beeper-chat-merged-ids (beeper-store-chat id))))
      (beeper-fake-clear-requests)
      (beeper-test-with-prompts
        ;; Nothing changed: the absent member is not taken for one gone.
        (setq beeper-test-answers (list (cons "\\`Members" #'identity)))
        (beeper-chat-edit-members (beeper-store-chat id))
        (should (member "Members not changed" beeper-test-messages))
        (should (equal (nth 2 (car beeper-test-prompts)) "Sophie Morgan"))
        ;; The one member here out: allowed, as the absent one stays.
        (setq beeper-test-answers (list (cons "\\`Members" "")))
        (beeper-chat-edit-members (beeper-store-chat id)))
      (beeper-test-wait-message "Members of Sophie Morgan changed")
      (should (equal (mapcar (lambda (r) (plist-get r :body)) (beeper-test-writes))
                     `(((chatIDs . [,signal])))))
      (beeper-test-wait-idle (+ beeper-store--merged-refresh-delay 0.1)))))

(ert-deftest beeper-merge-test-merged-manage-needs-patch ()
  "On a stock server, rename, edit and default say they need the patch."
  (beeper-info-test--with-fake
    (let ((sophie (beeper-info-test--chat "Sophie Morgan"))
          (tobias (beeper-info-test--chat "Tobias Barker")))
      (dolist (command '(beeper-chat-rename beeper-chat-edit-members
                         beeper-chat-set-default-member))
        (should (string-search "needs the beeper.el server patch"
                               (cadr (should-error (funcall command sophie)
                                                   :type 'user-error)))))
      ;; None of them, nor unmerging, is for a chat that is not merged.
      (dolist (command '(beeper-chat-rename beeper-chat-edit-members
                         beeper-chat-set-default-member beeper-chat-unmerge))
        (should (equal (cadr (should-error (funcall command tobias) :type 'user-error))
                       "Tobias Barker is not a merged chat")))
      (beeper-test-wait-idle)
      (should-not (beeper-fake-requests)))))

(ert-deftest beeper-merge-test-merged-manage-errors ()
  "An older patch says to apply it again; a chat not found says so."
  (beeper-merge-test--with-patched
    (let ((sophie (beeper-info-test--chat "Sophie Morgan")))
      (beeper-test-with-prompts
        (setq beeper-test-answers (list (cons "\\`Rename" "Soph")))
        (beeper-fake-fail "POST" "merge/name" 404 "not_found" "Not found")
        (beeper-chat-rename sophie)
        (beeper-test-wait-message "Beeper: could not rename the chat: the server \
patch is older than beeper.el; apply it again")
        ;; A 404 of the route itself is its own error.
        (beeper-fake-fail "POST" "merge/name" 404 "NOT_FOUND" "Chat not found: x")
        (beeper-chat-rename sophie)
        (beeper-test-wait-message "Beeper: could not rename the chat: Chat not \
found: x (404)")))))

(provide 'beeper-merge-test)

;;; beeper-merge-test.el ends here
