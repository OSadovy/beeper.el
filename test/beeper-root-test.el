;;; beeper-root-test.el --- Tests for beeper-root  -*- lexical-binding: t; -*-

;;; Commentary:

;; The chat list against chats put into the store directly.  Flushes
;; are mostly run synchronously with `beeper-root--flush'; the tests of
;; a hidden list let the timer run them.

;;; Code:

(require 'ert)
(require 'beeper-root)
(require 'beeper-test-helpers)
(require 'face-remap)

(defun beeper-root-test--iso (minutes-ago)
  "Return an ISO 8601 timestamp MINUTES-AGO minutes before now."
  (format-time-string "%FT%T.000Z" (- (float-time) (* 60 minutes-ago)) t))

(defun beeper-root-test--chat (id &rest fields)
  "Return a chat with ID built from JSON FIELDS, an alist, over defaults."
  (beeper-api-chat
   (append fields
           `((id . ,id) (accountID . "wa") (network . "WhatsApp")
             (title . ,(concat "Chat " id)) (type . "single")
             (lastActivity . ,(beeper-root-test--iso 60))
             (unreadCount . 0)))))

(defun beeper-root-test--put (id &rest fields)
  "Store a chat with ID and FIELDS, as `beeper-root-test--chat'."
  (beeper-store-put-chat (apply #'beeper-root-test--chat id fields)))

(defun beeper-root-test--accounts ()
  "Put two accounts into the store."
  (setq beeper-store--accounts
        (mapcar #'beeper-api--account
                '(((accountID . "wa") (network . "WhatsApp")
                   (bridge (type . "whatsapp")))
                  ((accountID . "tg") (network . "Telegram")
                   (bridge (type . "telegram"))))))
  (run-hooks 'beeper-store-accounts-hook))

(defmacro beeper-root-test--with (&rest body)
  "Run BODY in a fresh root buffer over an empty store with two accounts."
  (declare (indent 0) (debug t))
  `(let ((beeper-root-views (eval (car (get 'beeper-root-views 'standard-value))))
         (beeper-root-line-format
          (eval (car (get 'beeper-root-line-format 'standard-value))))
         (beeper-root-account-names nil)
         (beeper-root-requests-in-inbox nil)
         (beeper-store-loading nil))
     (beeper-store-disconnect)
     (unwind-protect
         (progn
           (beeper-root-test--accounts)
           (with-current-buffer (beeper-root-buffer)
             ,@body))
       (let ((buffer (get-buffer "*Beeper*")))
         (when buffer (kill-buffer buffer)))
       (beeper-store-disconnect))))

(defun beeper-root-test--ids ()
  "Return the IDs of the chats listed, in buffer order."
  (let (ids)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((chat (beeper-chat-at-point)))
          (when chat (push (beeper-chat-id chat) ids)))
        (forward-line 1)))
    (nreverse ids)))

(defun beeper-root-test--line (id)
  "Return the text of the line for chat ID, or nil."
  (let ((node (gethash id beeper-root--nodes)))
    (and node
         (save-excursion
           (goto-char (ewoc-location node))
           (buffer-substring (line-beginning-position) (line-end-position))))))

(defun beeper-root-test--button-match (select)
  "Return the `prop-match' of the button that selects SELECT, or nil."
  (save-excursion
    (goto-char (point-min))
    (text-property-search-forward 'beeper-root-select select #'equal)))

(defun beeper-root-test--button (select)
  "Return the label of the button that selects SELECT."
  (let ((match (beeper-root-test--button-match select)))
    (and match (buffer-substring-no-properties
                (prop-match-beginning match) (prop-match-end match)))))

(defun beeper-root-test--active (select)
  "Return the `beeper-active' property of the button selecting SELECT."
  (get-text-property (prop-match-beginning (beeper-root-test--button-match select))
                     'beeper-active))

(defmacro beeper-root-test--in-window (&rest body)
  "Run BODY with the current buffer alone in the selected window."
  (declare (indent 0) (debug t))
  `(save-window-excursion
     (delete-other-windows)
     (switch-to-buffer (current-buffer))
     ,@body))

(defmacro beeper-root-test--fixed-width (width &rest body)
  "Run BODY with auto fill off and `beeper-root-fill-column' WIDTH.
Both are put back afterwards."
  (declare (indent 1) (debug t))
  (let ((old (make-symbol "old")))
    `(let ((,old beeper-root-fill-column))
       (unwind-protect
           (progn
             (setq beeper-root-fill-column ,width)
             (beeper-root-auto-fill-mode -1)
             ,@body)
         (beeper-root-auto-fill-mode 1)
         (set-default 'beeper-root-fill-column ,old)))))

(ert-deftest beeper-root-test-flushed-on-an-ordinary-timer ()
  "Changes wait on an ordinary timer, not an idle one; see beeper-chat.el."
  (beeper-root-test--with
    (beeper-root-test--put "a")
    (should beeper-root--timer)
    (should (memq beeper-root--timer timer-list))
    (should-not (memq beeper-root--timer timer-idle-list))))

(ert-deftest beeper-root-test-views ()
  (beeper-root-test--with
    (beeper-root-test--put "inbox")
    (beeper-root-test--put "arch" '(isArchived . t))
    (beeper-root-test--put "low" '(isLowPriority . t))
    (beeper-root-test--put "req" '(isMessageRequest . t))
    (beeper-root-test--put "unread" '(unreadCount . 2))
    (beeper-root-test--put "marked" '(isMarkedUnread . t) '(isArchived . t))
    (beeper-root--flush)
    (should (equal (sort (beeper-root-test--ids) #'string<)
                   '("inbox" "unread")))
    (beeper-root-choose-view "Archive")
    (should (equal (sort (beeper-root-test--ids) #'string<) '("arch" "marked")))
    (beeper-root-choose-view "Low priority")
    (should (equal (beeper-root-test--ids) '("low")))
    (beeper-root-choose-view "Unread")
    (should (equal (beeper-root-test--ids) '("unread")))
    (beeper-root-choose-view "Requests")
    (should (equal (beeper-root-test--ids) '("req")))
    (let ((beeper-root-requests-in-inbox t))
      (beeper-root-choose-view "Inbox")
      (should (equal (sort (beeper-root-test--ids) #'string<)
                     '("inbox" "req" "unread"))))))

(ert-deftest beeper-root-test-labels ()
  (beeper-root-test--with
    (setq beeper-store--labels '(((id . "l1") (name . "Work"))))
    (run-hooks 'beeper-store-accounts-hook)
    (beeper-root-test--put "a" '(labels ((id . "l1") (name . "Work"))))
    (beeper-root-test--put "b")
    (beeper-root--flush)
    (should (equal (beeper-root-test--button '(view . "Work")) "[Work]"))
    (beeper-root-choose-view "Work")
    (should (equal (beeper-root-test--ids) '("a")))
    (should (equal header-line-format "All · Work"))))

(ert-deftest beeper-root-test-accounts ()
  (beeper-root-test--with
    (beeper-root-test--put "w1")
    (beeper-root-test--put "t1" '(accountID . "tg") '(network . "Telegram"))
    (beeper-root--flush)
    (should (equal (sort (beeper-root-test--ids) #'string<) '("t1" "w1")))
    (should (string-match-p "Telegram" (beeper-root-test--line "t1")))
    (should (equal header-line-format "All · Inbox"))
    (should (beeper-root-test--active '(account)))
    (should-not (beeper-root-test--active '(account . "tg")))
    (beeper-root-choose-account "tg")
    (should (equal (beeper-root-test--ids) '("t1")))
    (should-not (string-match-p "Telegram" (beeper-root-test--line "t1")))
    (should (equal header-line-format "Telegram · Inbox"))
    (should (beeper-root-test--active '(account . "tg")))
    (should (beeper-root-test--active '(view . "Inbox")))
    (beeper-root-choose-account nil)
    (should (= 2 (length (beeper-root-test--ids))))))

(ert-deftest beeper-root-test-account-names ()
  (beeper-root-test--with
    (let ((beeper-root-account-names '(("wa" . "WA") ("tg"))))
      (beeper-root-test--put "w1")
      (beeper-root--flush)
      (should (equal (beeper-root-test--button '(account . "wa")) "[WA]"))
      (should-not (beeper-root-test--button '(account . "tg")))
      (should (string-match-p "WA" (beeper-root-test--line "w1"))))))

;; What other parts of beeper.el draw chats with: the lines, names and
;; account the chat list itself has, wherever they are asked for.
(ert-deftest beeper-root-test-public-api ()
  (beeper-root-test--with
    (let ((beeper-root-account-names '(("wa" . "WA") ("tg"))))
      (beeper-root-test--put "w1")
      (beeper-root-test--put "t1" '(accountID . "tg") '(network . "Telegram"))
      (beeper-root--flush)
      (should (equal (beeper-root-account-name-alist)
                     '(("wa" . "WA") ("tg" . "Telegram"))))
      (should-not (beeper-root-active-account))
      (let ((width beeper-view-width)
            (shown (save-excursion
                     (goto-char (ewoc-location (gethash "w1" beeper-root--nodes)))
                     (buffer-substring (point) (1+ (line-end-position)))))
            (chats (list (beeper-store-chat "w1") (beeper-store-chat "t1"))))
        (with-temp-buffer
          (let ((lines (beeper-root-chat-lines chats width)))
            ;; The line the list shows, chat and all.
            (should (equal-including-properties (car lines) shown))
            (should (eq (get-text-property 0 'beeper-chat (cadr lines))
                        (cadr chats)))
            (insert (car lines))
            (should (eq (beeper-chat-at-point (point-min)) (car chats)))
          ;; An account leaves out the network, as in the list.
          (should (string-match-p "WA" (car lines)))
          (should-not (string-match-p
                       "WA" (car (beeper-root-chat-lines chats width "wa")))))))
      (beeper-root-choose-account "wa")
      (should (equal (beeper-root-active-account) "wa"))
      (with-temp-buffer
        (should (equal (beeper-root-active-account) "wa")))
      (let ((noon (+ (beeper-root--day-start 0) (* 12 3600)))
            (old (beeper-root--day-start -30)))
        (should (equal (funcall (beeper-root-time-formatter) noon) "12:00"))
        (should (equal (funcall (beeper-root-time-formatter) old)
                       (format-time-string "%Y-%m-%d" old)))))))

(ert-deftest beeper-root-test-order ()
  (beeper-root-test--with
    (beeper-root-test--put "old" `(lastActivity . ,(beeper-root-test--iso 500)))
    (beeper-root-test--put "new" `(lastActivity . ,(beeper-root-test--iso 1)))
    (beeper-root-test--put "pin" '(isPinned . t)
                           `(lastActivity . ,(beeper-root-test--iso 9000)))
    (beeper-root-test--put "mid" `(lastActivity . ,(beeper-root-test--iso 50)))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("pin" "new" "mid" "old")))))

(ert-deftest beeper-root-test-line-fields ()
  (beeper-root-test--with
    (let* ((now (float-time))
           (old (- now (* 30 86400)))
           (beeper-root-markers '(:pinned "P" :muted "M" :mention "@"
                                  :draft "D" :typing "T")))
      (beeper-root-test--put
       "g" '(type . "group") '(title . "Group") '(unreadCount . 3)
       '(isPinned . t) '(isMuted . t) '(unreadMentionsCount . 1)
       '(draft (text . "x"))
       `(lastActivity . ,(format-time-string "%FT%T.000Z" now t))
       '(preview (id . "m1") (senderID . "u1") (senderName . "Ann")
                 (text . "hello  <b>there</b>") (sortKey . "1")))
      (beeper-root-test--put
       "s" '(title . "Single")
       `(lastActivity . ,(format-time-string "%FT%T.000Z" old t))
       '(preview (id . "m2") (senderID . "me") (isSender . t)
                 (text . "mine") (sortKey . "1")))
      (beeper-root-test--put
       "p" '(title . "Photo")
       '(preview (id . "m3") (senderID . "u2") (sortKey . "1")
                 (attachments ((type . "img")))))
      (beeper-root-test--put
       "f" '(title . "File")
       '(preview (id . "m4") (senderID . "u2") (sortKey . "1")
                 (attachments ((type . "unknown") (fileName . "a.pdf")))))
      (beeper-root-test--put
       "v" '(title . "Voice")
       '(preview (id . "m5") (senderID . "u2") (sortKey . "1")
                 (attachments ((type . "audio") (isVoiceNote . t)))))
      (beeper-root--flush)
      (let ((line (beeper-root-test--line "g")))
        (should (string-match-p "\\`\\[Group] \\{21\\}3 WhatsApp " line))
        (should (string-match-p (regexp-quote
                                 (concat " WhatsApp   PM@D "
                                         (format-time-string "%H:%M" now)
                                         " Ann: hello there"))
                                line))
        (should (eq (get-text-property 0 'face line) 'beeper-root-title-unread))
        (should (eq (get-text-property 28 'face line) 'beeper-root-unread)))
      (let ((line (beeper-root-test--line "s")))
        (should (string-prefix-p "{Single} " line))
        (should (eq (get-text-property 0 'face line) 'beeper-root-title))
        (should (string-match-p
                 (regexp-quote (concat (format-time-string "%Y-%m-%d" old)
                                       " You: mine"))
                 line)))
      (should (string-suffix-p " [Photo]" (beeper-root-test--line "p")))
      (should (string-suffix-p " [File: a.pdf]" (beeper-root-test--line "f")))
      (should (string-suffix-p " [Voice message]" (beeper-root-test--line "v")))
      (should (string-suffix-p (format-time-string " %a" (- now (* 3 86400)))
                              (progn
                                (beeper-root-test--put
                                 "w" `(lastActivity
                                       . ,(format-time-string
                                           "%FT%T.000Z" (- now (* 3 86400)) t)))
                                (beeper-root--flush)
                                (beeper-root-test--line "w"))))
      (beeper-store--set-typing "s" "u9" t 60000)
      (beeper-root--flush)
      (should (string-match-p " T [0-9-]+ typing…\\'" (beeper-root-test--line "s"))))))

(ert-deftest beeper-root-test-preview-sender ()
  "Groups name the sender by first name; direct chats only a network bot."
  (beeper-root-test--with
    (beeper-root-test--put
     "g" '(type . "group")
     '(participants (items ((id . "u1") (fullName . "Ann Lee")))
                    (hasMore . :json-false) (total . 1))
     '(preview (id . "m1") (senderID . "u1") (senderName . "Ann Lee")
               (text . "hi") (sortKey . "1")))
    (beeper-root-test--put
     "n" '(type . "group")
     '(preview (id . "m2") (senderID . "u2") (senderName . "+1 555 0100")
               (text . "hi") (sortKey . "1")))
    (beeper-root-test--put
     "s" '(participants (items ((id . "u3") (fullName . "Bob Ray")))
                        (hasMore . :json-false) (total . 1))
     '(preview (id . "m3") (senderID . "u3") (senderName . "Bob Ray")
               (text . "hi") (sortKey . "1")))
    (beeper-root-test--put
     "b" '(participants (items ((id . "bot") (fullName . "WhatsApp Bot")
                                (isNetworkBot . t)))
                        (hasMore . :json-false) (total . 1))
     '(preview (id . "m4") (senderID . "bot") (text . "hi") (sortKey . "1")))
    (beeper-root--flush)
    (should (string-suffix-p " Ann: hi" (beeper-root-test--line "g")))
    (should (string-suffix-p " +1 555 0100: hi" (beeper-root-test--line "n")))
    ;; A direct chat's preview names no one, whatever the time shows.
    (let ((line (beeper-root-test--line "s")))
      (should (string-suffix-p " hi" line))
      (should-not (string-search "Bob" line)))
    (should (string-suffix-p " WhatsApp: hi" (beeper-root-test--line "b")))))

;;;; Networks

(defun beeper-root-test--face-has (face wanted)
  "Return non-nil if FACE, a face or list of faces, includes WANTED."
  (if (listp face) (member wanted face) (eq face wanted)))


(ert-deftest beeper-root-test-reaction-preview ()
  "A reaction's preview is a sentence, with no name put before it."
  (beeper-root-test--with
    (beeper-root-test--put "s")
    (let ((msg (beeper-api-msg '((id . "r") (chatID . "s") (type . "REACTION")
                                 (senderID . "me") (isSender . t) (isHidden . t)
                                 (linkedMessageID . "m") (sortKey . "2")))))
      (setf (beeper-msg-linked msg)
            (beeper-api-msg '((id . "m") (chatID . "s") (text . "hi")
                              (reactions ((participantID . "me")
                                          (reactionKey . "👍") (emoji . t))))))
      (beeper-store--set-preview "s" msg))
    (beeper-root--flush)
    (should (equal (beeper-root-preview-parts (beeper-store-chat "s"))
                   '(:sender "You" :text "liked \"hi\"" :sentence t)))
    (should (string-suffix-p " You liked \"hi\"" (beeper-root-test--line "s")))))
(ert-deftest beeper-root-test-network-color ()
  "Without images the network field is the account's name in its color."
  (beeper-root-test--with
    (let ((beeper-image-available-function (lambda () nil)))
      (beeper-root-test--put "a")
      (beeper-root--flush)
      (let* ((line (beeper-root-test--line "a"))
             (start (string-search "WhatsApp" line))
             (face (get-text-property start 'face line)))
        (should (string-match-p "WhatsApp   " line))
        (should (beeper-root-test--face-has face 'beeper-root-network))
        (should (plist-get (car face) :foreground))))))

(ert-deftest beeper-root-test-network-badges ()
  "With images the network field is the badge over the network's name."
  (skip-unless (image-type-available-p 'svg))
  (beeper-root-test--with
    (let ((beeper-image-available-function (lambda () t))
          (beeper-root-show-avatars nil)
          (columns (beeper-network-badge-columns)))
      (beeper-root-test--put "a" '(preview (id . "m1") (senderID . "u1")
                                           (text . "hello") (sortKey . "1")))
      (beeper-root--flush)
      (let* ((line (beeper-root-test--line "a"))
             (start (string-search "WhatsApp" line)))
        (should (eq (car (get-text-property start 'display line)) 'image))
        ;; The name stays in the text, for search and copying.
        (should (equal (get-text-property start 'beeper-root-width line)
                       columns)))
      ;; The line is cut by the columns shown, not by the text under
      ;; the badge.
      (let ((beeper-root-line-format '(network preview)))
        (setq beeper-root--shown nil)
        (beeper-root--flush)
        (setf (beeper-root--lines-width beeper-root--lines)
              (+ columns 1 (length "hello")))
        (beeper-root-test--put "a" '(preview (id . "m1") (senderID . "u1")
                                             (text . "hello") (sortKey . "1")))
        (beeper-root--apply-dirty (beeper-root--active-view (beeper-root--views)))
        (should (string-suffix-p " hello" (beeper-root-test--line "a"))))
      ;; The account's button has the badge before it.
      (should (equal (beeper-root-test--button '(account . "wa")) "[WhatsApp]"))
      (should (eq (car (get-text-property
                        (- (prop-match-beginning
                            (beeper-root-test--button-match '(account . "wa")))
                           2)
                        'display))
                  'image)))))

(ert-deftest beeper-root-test-network-badges-same-network ()
  "Two accounts on one network keep their users' names after the badge."
  (skip-unless (image-type-available-p 'svg))
  (beeper-root-test--with
    (setq beeper-store--accounts
          (mapcar #'beeper-api--account
                  '(((accountID . "wa") (network . "WhatsApp")
                     (bridge (type . "whatsapp")) (user (id . "1") (fullName . "Ann")))
                    ((accountID . "wa2") (network . "WhatsApp")
                     (bridge (type . "whatsapp")) (user (id . "2") (fullName . "Bo"))))))
    (let ((beeper-image-available-function (lambda () t)))
      (beeper-root-test--put "a")
      (beeper-root--flush)
      (let* ((line (beeper-root-test--line "a"))
             (start (string-search "WhatsApp" line)))
        (should (eq (car (get-text-property start 'display line)) 'image))
        (should (equal (get-text-property start 'beeper-root-width line)
                       (+ (beeper-network-badge-columns) (length " (Ann)"))))
        (should (string-match-p "WhatsApp (Ann) " line))))))

(ert-deftest beeper-root-test-columns-align-in-pixels ()
  "Each field starts at its column however wide the field before is drawn.
A graphical frame draws emoji joined into one glyph narrower than
`string-width' counts them, so padding by width alone misaligns."
  (beeper-root-test--with
    (let ((beeper-root-line-format '(unread title network)))
      (beeper-root-test--put "f" '(title . "Household 👨‍👩‍👧"))
      ;; A graphical frame's `string-width' counts the joined emoji as
      ;; one glyph, where the padding counted its parts.
      (cl-letf* ((width (symbol-function 'string-width))
                 ((symbol-function 'string-width)
                  (lambda (string &rest args)
                    (- (apply width string args)
                       (if (string-search "👨‍👩‍👧" string) 4 0)))))
        (beeper-root--flush))
      (let* ((line (beeper-root-test--line "f"))
             (aligns (delq nil (mapcar (lambda (i)
                                         (let ((d (get-text-property i 'display line)))
                                           (and (eq (car-safe d) 'space)
                                                (plist-get (cdr d) :align-to))))
                                       (number-sequence 0 (1- (length line)))))))
        (should (equal aligns (list '(5 . width)
                                    (cons (+ 5 beeper-root-title-width 1) 'width))))))))

(ert-deftest beeper-root-test-avatar ()
  ;; The avatar field shows the chat's picture where images can be
  ;; shown and avatars are wanted, and nothing otherwise.
  (skip-unless (image-type-available-p 'svg))
  (beeper-root-test--with
    (let ((beeper-root-line-format '(avatar title))
          (beeper-root-title-width 0))
      (beeper-root-test--put "a" '(title . "Anna Bell"))
      (beeper-root--flush)
      (should (equal (beeper-root-test--line "a") "{Anna Bell}"))
      (let ((beeper-image-available-function (lambda () t)))
        (beeper-root-test--put "a" '(title . "Anna Bell") '(unreadCount . 1))
        (beeper-root--flush)
        (let* ((columns (beeper-image-avatar-columns 1))
               (line (beeper-root-test--line "a")))
          (should (equal line (concat (make-string columns ?\s) " {Anna Bell}")))
          (goto-char (point-min))
          (search-forward "Anna Bell")
          (goto-char (line-beginning-position))
          (should (eq (car (get-text-property (point) 'display)) 'image))
          (should (equal (beeper-chat-id (get-text-property (point) 'beeper-chat))
                         "a")))
        (let ((beeper-root-show-avatars nil))
          (beeper-root-test--put "a" '(title . "Anna Bell") '(unreadCount . 2))
          (beeper-root--flush)
          (should (equal (beeper-root-test--line "a") "{Anna Bell}")))))))

(ert-deftest beeper-root-test-line-properties ()
  (beeper-root-test--with
    (let ((beeper-root-line-format '(avatar title)))
      (beeper-root-test--put "a" '(title . "A long title that is cut short"))
      (beeper-root--flush)
      (let ((line (beeper-root-test--line "a")))
        (should (equal line "{A long title that is …}"))
        (should (equal (beeper-chat-id (get-text-property 3 'beeper-chat line))
                       "a"))))
    (let ((beeper-root-title-width 0)
          (beeper-root-line-format '(title)))
      (beeper-root-refresh)
      (setf (beeper-root--lines-width beeper-root--lines) 10)
      (beeper-root-test--put "a" '(title . "Another long title"))
      (beeper-root--apply-dirty (beeper-root--active-view (beeper-root--views)))
      (should (equal (beeper-root-test--line "a") "{Another …")))))

;;;; Brackets

(ert-deftest beeper-root-test-brackets-by-kind ()
  "Each kind of chat has its brackets, and padding stays outside them."
  (beeper-root-test--with
    (let ((beeper-root-line-format '(title unread))
          (beeper-root-title-width 12))
      (beeper-root-test--put "s" '(title . "Ann"))
      (beeper-root-test--put "g" '(type . "group") '(title . "Team"))
      (beeper-root-test--put "r" '(type . "group") '(isReadOnly . t)
                             '(title . "News"))
      (beeper-root-test--put "m" '(title . "Bob")
                             '(merge (chatIDs . ("w1" "s1"))))
      (beeper-root--flush)
      (should (equal (string-trim-right (beeper-root-test--line "s")) "{Ann}"))
      (should (equal (string-trim-right (beeper-root-test--line "g")) "[Team]"))
      (should (equal (string-trim-right (beeper-root-test--line "r")) "<News>"))
      (should (equal (string-trim-right (beeper-root-test--line "m")) "«Bob»"))
      ;; The unread field starts after the padded title, so brackets
      ;; do not shift the columns.
      (beeper-root-test--put "s" '(title . "Ann") '(unreadCount . 2))
      (beeper-root--flush)
      (should (string-match-p "\\`{Ann} \\{7\\} +2\\'" (beeper-root-test--line "s")))
      (let ((beeper-root-brackets '((group "(" ")"))))
        (setq beeper-root--shown nil)
        (beeper-root--flush)
        (should (equal (string-trim-right (beeper-root-test--line "g")) "(Team)"))
        (should (string-prefix-p "Ann " (beeper-root-test--line "s")))))))

(ert-deftest beeper-root-test-brackets-open-buffer ()
  "The brackets of a chat with a buffer open are emphasized."
  (beeper-root-test--with
    (let ((beeper-root-line-format '(title))
          (beeper-root-title-width 0)
          (buffer (generate-new-buffer " *beeper-root-test*")))
      (unwind-protect
          (progn
            (beeper-root-test--put "s" '(title . "Ann"))
            (beeper-root--flush)
            (should-not (memq 'beeper-root-brackets-open
                              (ensure-list (get-text-property
                                            0 'face (beeper-root-test--line "s")))))
            (beeper-store-register-buffer "s" buffer)
            (beeper-root--flush)
            (let ((line (beeper-root-test--line "s")))
              (should (memq 'beeper-root-brackets-open
                            (ensure-list (get-text-property 0 'face line))))
              (should (memq 'beeper-root-brackets-open
                            (ensure-list (get-text-property 4 'face line))))
              (should (eq (get-text-property 1 'face line) 'beeper-root-title)))
            (beeper-store-unregister-buffer "s")
            (beeper-root--flush)
            (should-not (memq 'beeper-root-brackets-open
                              (ensure-list (get-text-property
                                            0 'face (beeper-root-test--line "s"))))))
        (kill-buffer buffer)))))

(ert-deftest beeper-root-test-counts ()
  (beeper-root-test--with
    (beeper-root-test--put "w1" '(unreadCount . 1))
    (beeper-root-test--put "w2" '(isMarkedUnread . t))
    (beeper-root-test--put "w3" '(unreadCount . 5) '(isArchived . t))
    (beeper-root-test--put "w4")
    (beeper-root-test--put "t1" '(accountID . "tg") '(unreadCount . 9))
    (beeper-root--flush)
    (should (equal (beeper-root-test--button '(account)) "[All 3]"))
    (should (equal (beeper-root-test--button '(account . "wa")) "[WhatsApp 2]"))
    (should (equal (beeper-root-test--button '(account . "tg")) "[Telegram 1]"))
    (should (equal (beeper-root-test--button '(view . "Inbox")) "[Inbox 3]"))
    (should (equal (beeper-root-test--button '(view . "Archive")) "[Archive 1]"))
    (should (equal (beeper-root-test--button '(view . "Low priority"))
                   "[Low priority]"))
    (beeper-root-choose-account "tg")
    (should (equal (beeper-root-test--button '(view . "Inbox")) "[Inbox 1]"))
    (should (equal (beeper-root-test--button '(view . "Archive")) "[Archive]"))
    (beeper-root-choose-account nil)
    (beeper-root-choose-view "Archive")
    (should (equal (beeper-root-test--button '(account)) "[All 1]"))
    (should (equal (beeper-root-test--button '(account . "tg")) "[Telegram]"))))

(ert-deftest beeper-root-test-status ()
  (beeper-root-test--with
    (let ((beeper-connection-state 'ready)
          (beeper-store-loading 200))
      (beeper-root--flush)
      (goto-char (point-min))
      (should (looking-at-p "Connected · Profile: .* · Loading chats, 200 so far$")))
    (let ((beeper-connection-state 'server-not-running))
      (beeper-root--flush)
      (goto-char (point-min))
      (should (looking-at-p "Server not running · Profile: [^·]*$")))))

(ert-deftest beeper-root-test-requests-note ()
  (beeper-root-test--with
    (let ((beeper-connection-state 'ready)
          (note "Message requests need the beeper.el server patch."))
      (beeper-root-choose-view "Requests")
      (should (string-search note (buffer-string)))
      (beeper-root-choose-view "Inbox")
      (should-not (string-search note (buffer-string)))
      (setq beeper-store--capabilities (list :patched t))
      (beeper-root-choose-view "Requests")
      (should-not (string-search note (buffer-string))))))

(ert-deftest beeper-root-test-mark-and-window-start ()
  "The mark follows its chat; a change of some chats leaves the window start.
A rebuild finds the window's start again by its chat."
  (beeper-root-test--with
    (dotimes (i 6)
      (beeper-root-test--put (format "c%d" i)
                             `(lastActivity . ,(beeper-root-test--iso (* 10 (1+ i))))))
    (switch-to-buffer (current-buffer))
    (beeper-root--flush)
    (let ((at (lambda (id) (ewoc-location (gethash id beeper-root--nodes))))
          (chat-at (lambda (pos) (beeper-chat-id (beeper-chat-at-point pos)))))
      (push-mark (+ (funcall at "c4") 2) t)
      (set-window-start (selected-window) (funcall at "c1"))
      (goto-char (funcall at "c2"))
      (set-window-point (selected-window) (point))
      ;; c1 moves to the top: the window stays where it was, on c2.
      (beeper-root-test--put "c1" `(lastActivity . ,(beeper-root-test--iso 0)))
      (beeper-root--flush)
      (should (equal (beeper-root-test--ids) '("c1" "c0" "c2" "c3" "c4" "c5")))
      (should (equal (funcall chat-at (window-start)) "c2"))
      (should (equal (funcall chat-at (mark t)) "c4"))
      (should (= (mark t) (+ (funcall at "c4") 2)))
      ;; A rebuild keeps them all on their chats.
      (setq beeper-root--shown nil)
      (beeper-root--flush)
      (should (equal (funcall chat-at (window-start)) "c2"))
      (should (equal (funcall chat-at (point)) "c2"))
      (should (= (mark t) (+ (funcall at "c4") 2))))))

(ert-deftest beeper-root-test-incremental ()
  (beeper-root-test--with
    (beeper-root-test--put "pin" '(isPinned . t))
    (dotimes (i 5)
      (beeper-root-test--put (format "c%d" i)
                             `(lastActivity . ,(beeper-root-test--iso (* 10 (1+ i))))))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("pin" "c0" "c1" "c2" "c3" "c4")))
    ;; Point on c2 stays there through every change below.
    (goto-char (ewoc-location (gethash "c2" beeper-root--nodes)))
    (forward-char 3)
    (let ((node (gethash "c3" beeper-root--nodes)))
      ;; Same order key: redrawn in place.
      (beeper-root-test--put "c3" `(lastActivity . ,(beeper-root-test--iso 40))
                             '(title . "Renamed"))
      (beeper-root--flush)
      (should (eq node (gethash "c3" beeper-root--nodes)))
      (should (string-match-p "Renamed" (beeper-root-test--line "c3")))
      (should (equal (beeper-chat-title (ewoc-data node)) "Renamed")))
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "c2"))
    (should (= (current-column) 3))
    ;; New activity: moves below the pinned chat.
    (beeper-root-test--put "c4" `(lastActivity . ,(beeper-root-test--iso 0)))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("pin" "c4" "c0" "c1" "c2" "c3")))
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "c2"))
    ;; Stops matching: removed.
    (beeper-root-test--put "c0" `(lastActivity . ,(beeper-root-test--iso 10))
                           '(isArchived . t))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("pin" "c4" "c1" "c2" "c3")))
    (should-not (gethash "c0" beeper-root--nodes))
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "c2"))
    ;; Starts matching: inserted in order.
    (beeper-root-test--put "c0" `(lastActivity . ,(beeper-root-test--iso 10)))
    (beeper-root-test--put "new" `(lastActivity . ,(beeper-root-test--iso 35)))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids)
                   '("pin" "c4" "c0" "c1" "c2" "new" "c3")))
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "c2"))
    ;; Removed from the store; point on it goes to the line that follows.
    (beeper-store-remove-chat "c2")
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("pin" "c4" "c0" "c1" "new" "c3")))
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "new"))))

(defun beeper-root-test--wait-flushed ()
  "Wait until the timer has flushed the current root buffer."
  (beeper-test-wait (lambda () (null beeper-root--timer))))

(ert-deftest beeper-root-test-hidden-buffer-width ()
  "A list starts at its fixed width; a window of another one redraws it.
Hidden again, it keeps the width it was last shown at."
  (beeper-root-test--with
    (beeper-root-test--put "a")
    (beeper-root--flush)
    ;; Never shown: at its fixed width, as telega's list.
    (should (= beeper-view-width beeper-root-fill-column))
    (let ((buffer (current-buffer))
          (ewoc beeper-root--ewoc))
      ;; Shown in a window of another width: drawn for it.
      (beeper-root-test--in-window
        (should-not (= beeper-root-fill-column (window-max-chars-per-line)))
        (beeper-root--on-window-change (selected-window))
        (should-not (eq ewoc beeper-root--ewoc))
        (should (= beeper-view-width (window-max-chars-per-line)))
        (setq ewoc beeper-root--ewoc)
        ;; The same window again: nothing to redraw.
        (beeper-root--on-window-change (selected-window))
        (should (eq ewoc beeper-root--ewoc))
        ;; In a narrower one: drawn for its width.
        (let ((window (split-window-right)))
          (set-window-buffer window (other-buffer buffer))
          (beeper-root--on-window-change (selected-window))
          (should-not (eq ewoc beeper-root--ewoc))
          (should (= beeper-view-width
                     (window-max-chars-per-line (selected-window))))
          (setq ewoc beeper-root--ewoc)
          ;; Hidden again, it keeps that width through changes.
          (let ((width beeper-view-width))
            (set-window-buffer (selected-window) (other-buffer buffer))
            (should-not (get-buffer-window buffer t))
            (beeper-root-test--put "a" '(title . "Renamed"))
            (beeper-root-test--wait-flushed)
            (should (string-match-p "Renamed" (beeper-root-test--line "a")))
            (should (eq ewoc beeper-root--ewoc))
            (should (= width beeper-view-width))))))))

(ert-deftest beeper-root-test-narrowest-window-leaves ()
  "When the narrowest window showing the list leaves it, it widens.
The window left showing it does not change size, so only a hook on
windows changing buffer sees the change."
  (beeper-root-test--with
    (beeper-root-test--put "a")
    (beeper-root--flush)
    (beeper-root-test--in-window
      (let ((narrow (split-window-right -30))
            (wide (selected-window)))
        (set-window-buffer narrow (current-buffer))
        (beeper-root--on-window-change narrow)
        (should (= beeper-view-width (window-max-chars-per-line narrow)))
        (set-window-buffer narrow (other-buffer (current-buffer)))
        (beeper-view--on-windows (selected-frame))
        (should (= beeper-view-width (window-max-chars-per-line wide)))
        (should (= (beeper-root--lines-width beeper-root--lines)
                   (window-max-chars-per-line wide)))))))

(ert-deftest beeper-root-test-fill-column-without-auto-fill ()
  "Without auto fill the list is `beeper-root-fill-column' wide.
Its window's width counts again once the mode is back on."
  (beeper-root-test--with
    (beeper-root-test--put "a")
    (beeper-root--flush)
    (beeper-root-test--in-window
      (beeper-root-test--fixed-width 40
        (should (= (beeper-root--lines-width beeper-root--lines) 40))
        (beeper-root--on-window-change (selected-window))
        (should (= beeper-view-width 40))
        ;; Set as Customize sets it, the new width is drawn.
        (funcall (get 'beeper-root-fill-column 'custom-set)
                 'beeper-root-fill-column 50)
        (should (= (beeper-root--lines-width beeper-root--lines) 50))
        (beeper-root-auto-fill-mode 1)
        (should (= (beeper-root--lines-width beeper-root--lines)
                   (window-max-chars-per-line (selected-window))))))))

(ert-deftest beeper-root-test-scale-rebuilds-at-fixed-width ()
  "Scaling the text draws the list again, even at a fixed width.
Avatars are drawn in pixels of the buffer's font, which scaling
changes while the width stays."
  (beeper-root-test--with
    (beeper-root-test--put "a")
    (beeper-root--flush)
    (beeper-root-test--in-window
      ;; A batch frame's font does not scale; this one does.
      (cl-letf (((symbol-function 'default-font-height)
                 (lambda () (+ 10 text-scale-mode-amount))))
        (beeper-root-test--fixed-width 40
          (let ((ewoc beeper-root--ewoc))
            (unwind-protect
                (progn
                  (text-scale-set 2)
                  (should (= beeper-view-width 40))
                  (should-not (eq ewoc beeper-root--ewoc))
                  (should (equal (car (last beeper-root--shown))
                                 (list (beeper-image-available-p)
                                       (default-font-width) 12))))
              (text-scale-set 0))))))))

(ert-deftest beeper-root-test-first-drawn-hidden-in-split-frame ()
  "A list first drawn in no window of a split frame is drawn.
It is drawn at its fixed width: no window is measured until one
shows it, so no window that is not live is either."
  (save-window-excursion
    (delete-other-windows)
    (split-window-right)
    (beeper-root-test--with
      (should-not (get-buffer-window nil t))
      (should (= beeper-view-width beeper-root-fill-column))
      (beeper-root-test--put "a" '(title . "Drawn while hidden"))
      (beeper-root-test--wait-flushed)
      (should (string-match-p "Drawn while hidden"
                              (beeper-root-test--line "a"))))))

(ert-deftest beeper-root-test-next-unread ()
  (beeper-root-test--with
    (beeper-root-test--put "a" `(lastActivity . ,(beeper-root-test--iso 1))
                           '(unreadCount . 1))
    (beeper-root-test--put "b" `(lastActivity . ,(beeper-root-test--iso 2))
                           '(unreadCount . 4) '(isMuted . t))
    (beeper-root-test--put "c" `(lastActivity . ,(beeper-root-test--iso 3)))
    (beeper-root-test--put "d" `(lastActivity . ,(beeper-root-test--iso 4))
                           '(isMarkedUnread . t))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("a" "b" "c" "d")))
    (let* ((id (lambda () (beeper-chat-id (beeper-chat-at-point))))
           (said nil)
           (next (lambda ()
                   (setq said nil)
                   (cl-letf (((symbol-function 'message)
                              (lambda (fmt &rest args)
                                (setq said (apply #'format fmt args)))))
                     (beeper-root-next-unread-chat)))))
      ;; From the header, the first unread chat.
      (goto-char (point-min))
      (funcall next)
      (should (equal (funcall id) "a"))
      ;; Muted "b" and read "c" are skipped.
      (funcall next)
      (should (equal (funcall id) "d"))
      ;; After the last, back to the top.
      (funcall next)
      (should (equal (funcall id) "a"))
      (should (equal said "Wrapped"))
      ;; Only one left: stay on it.
      (beeper-root-test--put "d" `(lastActivity . ,(beeper-root-test--iso 4)))
      (beeper-root--flush)
      (beeper-root-last-chat)
      (funcall next)
      (should (equal (funcall id) "a"))
      (funcall next)
      (should (equal (funcall id) "a"))
      (should (equal said "No other unread chats"))
      ;; None left.
      (beeper-root-test--put "a" `(lastActivity . ,(beeper-root-test--iso 1)))
      (beeper-root--flush)
      (should-error (funcall next) :type 'user-error))))

(ert-deftest beeper-root-test-navigation ()
  (beeper-root-test--with
    (beeper-root-test--put "a" `(lastActivity . ,(beeper-root-test--iso 1)))
    (beeper-root-test--put "b" `(lastActivity . ,(beeper-root-test--iso 2)))
    (beeper-root--flush)
    (goto-char (point-min))
    (beeper-root-next-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "a"))
    (beeper-root-next-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "b"))
    (beeper-root-next-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "b"))
    (beeper-root-previous-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "a"))
    (beeper-root-previous-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "a"))
    (beeper-root-last-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "b"))
    (goto-char (point-max))
    (beeper-root-first-chat)
    (should (equal (beeper-chat-id (beeper-chat-at-point)) "a"))
    (goto-char (point-min))
    (forward-button 1)
    (should (equal (button-get (point) 'beeper-root-select) '(account)))
    (forward-button 1)
    (push-button)
    (should (equal header-line-format "WhatsApp · Inbox"))
    ;; Point stays on the button that was pressed.
    (should (equal (button-get (point) 'beeper-root-select) '(account . "wa")))))

;; TAB and S-TAB stop at the list as a whole, between the last header
;; button and the first, and come back to the line they left it from.
(ert-deftest beeper-root-test-button-stops ()
  (beeper-root-test--with
    (beeper-root-test--put "a" `(lastActivity . ,(beeper-root-test--iso 1)))
    (beeper-root-test--put "b" `(lastActivity . ,(beeper-root-test--iso 2)))
    (beeper-root--flush)
    (let ((id (lambda () (beeper-chat-id (beeper-chat-at-point))))
          (select (lambda () (button-get (button-at (point))
                                         'beeper-root-select))))
      (goto-char (point-min))
      (beeper-root-forward-button)
      (should (equal (funcall select) '(account)))
      ;; On a button too, whose own keymap binds TAB and S-TAB.
      (should (eq (key-binding (kbd "TAB") t) #'beeper-root-forward-button))
      (should (eq (key-binding (kbd "<backtab>") t)
                  #'beeper-root-backward-button))
      ;; Before the first button, the list: its first chat at first.
      (beeper-root-backward-button)
      (should (equal (funcall id) "a"))
      (beeper-root-next-chat)
      (should (equal (funcall id) "b"))
      ;; Before the list, the last view button.
      (beeper-root-backward-button)
      (should (eq (car (funcall select)) 'view))
      (should-not (next-button (point)))
      ;; Back to the chat left from.
      (beeper-root-forward-button)
      (should (equal (funcall id) "b"))
      ;; After the list, the first button again.
      (beeper-root-forward-button)
      (should (equal (funcall select) '(account)))
      ;; A count passes over the list once.
      (beeper-root-backward-button 2)
      (should (eq (car (funcall select)) 'view))
      ;; The chat left from no longer shown: the list's first chat.
      (beeper-root-test--put "b" '(isArchived . t))
      (beeper-root--flush)
      (beeper-root-forward-button)
      (should (equal (funcall id) "a")))))

;;;; Merged chats

(defun beeper-root-test--sorted-ids ()
  "Return the IDs of the chats listed, sorted."
  (sort (beeper-root-test--ids) #'string<))

(ert-deftest beeper-root-test-merged-members-not-listed ()
  "Members leave every view and count; their merged chat stands for them."
  (beeper-root-test--with
    (cl-letf (((symbol-function 'beeper-api-get-chat) #'ignore))
      (beeper-root-test--put "w1" '(unreadCount . 1))
      (beeper-root-test--put "t1" '(accountID . "tg") '(network . "Telegram")
                             '(unreadCount . 2))
      (beeper-root-test--put "other")
      (beeper-root--flush)
      (should (equal (beeper-root-test--sorted-ids) '("other" "t1" "w1")))
      ;; The merged chat arrives: its members leave the list drawn.
      (beeper-root-test--put "M" '(accountID . "matrix") '(network . "Beeper")
                             '(unreadCount . 3) '(merge (chatIDs . ["w1" "t1"])))
      (beeper-root--flush)
      (should (equal (beeper-root-test--sorted-ids) '("M" "other")))
      (should (equal (beeper-root-test--button '(account)) "[All 1]"))
      (should (equal (beeper-root-test--button '(view . "Inbox")) "[Inbox 1]"))
      ;; The merged chat counts under each of its members' accounts.
      (should (equal (beeper-root-test--button '(account . "wa")) "[WhatsApp 1]"))
      (should (equal (beeper-root-test--button '(account . "tg")) "[Telegram 1]"))
      (beeper-root-choose-account "tg")
      (should (equal (beeper-root-test--ids) '("M")))
      (should (equal (beeper-root-test--button '(view . "Inbox")) "[Inbox 1]"))
      (beeper-root-choose-account "wa")
      (should (equal (beeper-root-test--sorted-ids) '("M" "other")))
      (beeper-root-choose-account nil)
      ;; A member changed by a live update stays out, in every view.
      (beeper-root-test--put "t1" '(accountID . "tg") '(network . "Telegram")
                             '(unreadCount . 5) '(isArchived . t)
                             '(mergedIntoChatID . "M"))
      (beeper-root--flush)
      (should (equal (beeper-root-test--sorted-ids) '("M" "other")))
      (should (equal (beeper-root-test--button '(view . "Archive")) "[Archive]"))
      (dolist (view '("Archive" "Unread" "Low priority" "Requests"))
        (beeper-root-choose-view view)
        (should-not (cl-intersection (beeper-root-test--ids) '("t1" "w1")
                                     :test #'equal)))
      (beeper-root-choose-view "Inbox")
      ;; Unmerged: the members come back, once they no longer say they
      ;; are members.
      (beeper-store-remove-chat "M")
      (beeper-root-test--put "t1" '(accountID . "tg") '(network . "Telegram"))
      (beeper-root--flush)
      (should (equal (beeper-root-test--sorted-ids) '("other" "t1" "w1"))))))

(ert-deftest beeper-root-test-merged-without-members-here ()
  "A merged chat whose members are not on this device is listed bare."
  (beeper-root-test--with
    (beeper-root-test--put "M" '(accountID . "matrix") '(network . "Beeper")
                           '(title . "Sophie") '(merge (chatIDs . ["x" "y"])))
    (beeper-root--flush)
    (should (equal (beeper-root-test--ids) '("M")))
    (should-not (beeper-store-member-chats (beeper-store-chat "M")))
    (should-not (beeper-root--preview (beeper-store-chat "M") nil))
    (should (string-match-p "«Sophie»" (beeper-root-test--line "M")))))

;;;; Accounts in trouble

(defun beeper-root-test--status-line ()
  "Return the first line of the buffer, the status line."
  (save-excursion
    (goto-char (point-min))
    (buffer-substring (point) (line-end-position))))

(defun beeper-root-test--set-statuses (&rest statuses)
  "Set the status of the test accounts: STATUSES alternates ID and status.
A status may be (STATUS . TEXT), TEXT being the status text."
  (setq beeper-store--accounts
        (cl-loop for (id network type) in '(("wa" "WhatsApp" "whatsapp")
                                            ("tg" "Telegram" "telegram"))
                 for status = (plist-get statuses id #'equal)
                 collect (beeper-api--account
                          `((accountID . ,id) (network . ,network)
                            (bridge (type . ,type))
                            (status . ,(if (consp status) (car status) status))
                            ,@(and (consp status)
                                   `((statusText . ,(cdr status))))))))
  (run-hooks 'beeper-store-accounts-hook)
  (beeper-root--flush))

(ert-deftest beeper-root-test-mode-change ()
  "A root buffer put in another mode stops following the store."
  (beeper-root-test--with
    (should (memq #'beeper-root--on-chat-updated beeper-chat-updated-functions))
    (fundamental-mode)
    (should-not (memq #'beeper-root--on-chat-updated
                      beeper-chat-updated-functions))
    (rename-buffer "*beeper-root-test-old*")
    (let ((old (current-buffer)))
      (unwind-protect
          (progn
            (beeper-root-buffer)
            (should (memq #'beeper-root--on-chat-updated
                          beeper-chat-updated-functions))
            ;; Killing the old buffer leaves the new one following.
            (kill-buffer old)
            (should (memq #'beeper-root--on-chat-updated
                          beeper-chat-updated-functions)))
        (when (buffer-live-p old) (kill-buffer old))))))

(ert-deftest beeper-root-test-account-trouble ()
  "An account that is not working says so on its button and in the status line."
  (require 'beeper-accounts)
  (beeper-root-test--with
    (setq beeper-connection-state 'ready)
    (beeper-root-test--set-statuses "wa" "connected" "tg" "connecting")
    (should (equal (beeper-root-test--button '(account . "tg")) "[Telegram]"))
    (should (string-prefix-p "Connected · Profile: "
                             (beeper-root-test--status-line)))
    (beeper-root-test--set-statuses "wa" "connected"
                                    "tg" '("disconnected" . "Phone offline"))
    (let ((label (beeper-root-test--button '(account . "tg"))))
      (should (equal label "[Telegram · disconnected]")))
    (let ((end (prop-match-end (beeper-root-test--button-match '(account . "tg")))))
      (should (memq 'beeper-root-account-trouble
                    (ensure-list (get-text-property (- end 2) 'face))))
      (should (equal (get-text-property (- end 2) 'help-echo)
                     "Show Telegram (disconnected)")))
    (should (string-prefix-p "Connected · Telegram disconnected · Profile: "
                             (beeper-root-test--status-line)))
    ;; The note in the status line is a button to the accounts.
    (goto-char (point-min))
    (search-forward "Telegram disconnected")
    (let ((button (button-at (1- (point))))
          (shown nil))
      (should button)
      (should (eq (get-text-property (1- (point)) 'face)
                  'beeper-root-account-trouble))
      (should (eq (get-text-property (point-min) 'face) 'beeper-root-status))
      (should (eq (get-text-property (1+ (point)) 'face) 'beeper-root-status))
      (should (string-match-p "Telegram: disconnected. Phone offline"
                              (button-get button 'help-echo)))
      (cl-letf (((symbol-function 'beeper-accounts) (lambda () (setq shown t))))
        (push-button (1- (point))))
      (should shown))
    ;; Two are counted.
    (beeper-root-test--set-statuses "wa" "reconnect_required" "tg" "disconnected")
    (should (equal (beeper-root-test--button '(account . "wa"))
                   "[WhatsApp · reconnect required]"))
    (should (string-prefix-p "Connected · 2 accounts need attention · Profile: "
                             (beeper-root-test--status-line)))
    ;; A disabled account is marked on its button only.
    (beeper-root-test--set-statuses "wa" "disabled" "tg" "connected")
    (should (equal (beeper-root-test--button '(account . "wa"))
                   "[WhatsApp · disabled]"))
    (should (string-prefix-p "Connected · Profile: "
                             (beeper-root-test--status-line)))
    ;; Unread counts come before the note.
    (beeper-root-test--set-statuses "wa" "disconnected" "tg" "connected")
    (beeper-root-test--put "c1" '(unreadCount . 2))
    (beeper-root--flush)
    (should (equal (beeper-root-test--button '(account . "wa"))
                   "[WhatsApp 1 · disconnected]"))
    ;; While the server itself is away, that is all the status line says.
    (setq beeper-connection-state 'reconnecting)
    (beeper-root--update-header (beeper-root--views)
                                (beeper-root--active-view (beeper-root--views)))
    (should (string-prefix-p "Reconnecting · Profile: "
                             (beeper-root-test--status-line)))))

(provide 'beeper-root-test)

;;; beeper-root-test.el ends here
