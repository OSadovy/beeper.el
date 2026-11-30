;;; beeper-notify-test.el --- Tests for beeper-notify  -*- lexical-binding: t; -*-

;;; Commentary:

;; The notification predicate, the hook, the mode line text and
;; desktop notifications with `notifications-notify' stubbed, over
;; chats put into the store directly; then one run against the fake
;; server.  The mode line's idle timer is not exercised: updates are
;; run synchronously.  A real D-Bus notification server is not used.

;;; Code:

(require 'ert)
(require 'beeper-notify)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defconst beeper-notify-test--self "@me:beeper.local")

(defun beeper-notify-test--chat (id &rest fields)
  "Return a chat with ID built from JSON FIELDS, an alist, over defaults."
  (beeper-api-chat
   (append fields
           `((id . ,id) (accountID . "wa") (network . "WhatsApp")
             (title . ,(concat "Chat " id)) (type . "single")
             (participants
              . ((items . (((id . "@other:beeper.local") (fullName . "Other"))))))
             (unreadCount . 0)))))

(defun beeper-notify-test--msg (&rest fields)
  "Return a message from someone else built from JSON FIELDS over defaults."
  (beeper-api-msg
   (append fields
           '((id . "m1") (chatID . "c1") (senderID . "@other:beeper.local")
             (senderName . "Other") (type . "TEXT") (text . "Hello")
             (sortKey . "100")))))

(defmacro beeper-notify-test--with (&rest body)
  "Run BODY over an empty store with one account whose user is the self ID."
  (declare (indent 0) (debug t))
  `(let ((beeper-notify-predicate #'beeper-notify-default-predicate)
         (beeper-notify-important-function #'beeper-notify-default-important-p)
         (beeper-notify-archived nil)
         (beeper-notify-requests nil)
         (beeper-root-requests-in-inbox nil)
         (beeper-notify-functions nil))
     (beeper-store-disconnect)
     (unwind-protect
         (progn
           (setq beeper-store--accounts
                 (list (beeper-api--account
                        `((accountID . "wa") (network . "WhatsApp")
                          (user . ((id . ,beeper-notify-test--self)))))))
           ,@body)
       (beeper-store-disconnect))))

(defun beeper-notify-test--p (msg chat)
  "Return the default predicate's verdict on MSG in CHAT."
  (beeper-notify-default-predicate msg chat))

;;;; Predicate

(ert-deftest beeper-notify-test-predicate-plain ()
  (beeper-notify-test--with
    (should (beeper-notify-test--p (beeper-notify-test--msg)
                                   (beeper-notify-test--chat "c1")))
    (should-not (beeper-notify-test--p (beeper-notify-test--msg) nil))))

(ert-deftest beeper-notify-test-predicate-muted-and-low-priority ()
  (beeper-notify-test--with
    (let ((muted (beeper-notify-test--chat "c1" '(isMuted . t)))
          (low (beeper-notify-test--chat "c1" '(isLowPriority . t)))
          (mention (beeper-notify-test--msg
                    `(mentions . (,beeper-notify-test--self))))
          (room (beeper-notify-test--msg '(mentions . ("@room"))))
          (other (beeper-notify-test--msg '(mentions . ("@else:beeper.local")))))
      (should-not (beeper-notify-test--p (beeper-notify-test--msg) muted))
      (should-not (beeper-notify-test--p (beeper-notify-test--msg) low))
      (should-not (beeper-notify-test--p other muted))
      (should (beeper-notify-test--p mention muted))
      (should (beeper-notify-test--p mention low))
      (should (beeper-notify-test--p room muted)))))

(ert-deftest beeper-notify-test-predicate-mention-by-participant ()
  "A self participant of the chat counts even without a matching account."
  (beeper-notify-test--with
    (setq beeper-store--accounts nil)
    (let ((chat (beeper-notify-test--chat
                 "c1" '(isMuted . t)
                 '(participants
                   . ((items . (((id . "@self:wa.local") (isSelf . t)))))))))
      (should (beeper-notify-test--p
               (beeper-notify-test--msg '(mentions . ("@self:wa.local")))
               chat))
      (should-not (beeper-notify-test--p
                   (beeper-notify-test--msg `(mentions . (,beeper-notify-test--self)))
                   chat)))))

(ert-deftest beeper-notify-test-predicate-archived-and-requests ()
  (beeper-notify-test--with
    (let ((archived (beeper-notify-test--chat "c1" '(isArchived . t)))
          (request (beeper-notify-test--chat "c1" '(isMessageRequest . t)))
          (mention (beeper-notify-test--msg '(mentions . ("@room")))))
      (should-not (beeper-notify-test--p (beeper-notify-test--msg) archived))
      (should-not (beeper-notify-test--p mention archived))
      (should-not (beeper-notify-test--p (beeper-notify-test--msg) request))
      (should-not (beeper-notify-test--p mention request))
      (let ((beeper-notify-archived t))
        (should (beeper-notify-test--p (beeper-notify-test--msg) archived)))
      (let ((beeper-notify-requests t))
        (should (beeper-notify-test--p (beeper-notify-test--msg) request))))))

(defmacro beeper-notify-test--with-buffer (spec &rest body)
  "Run BODY with a buffer of a chat, not yet shown, in a focused frame.
SPEC is (VAR CHAT-ID SHOWS): VAR is bound to the buffer, registered for
CHAT-ID, and SHOWS stands in for `beeper-chat-shows-message-p'."
  (declare (indent 1) (debug t))
  (pcase-let ((`(,var ,chat-id ,shows) spec))
    `(let ((,var (generate-new-buffer " *beeper-notify-test*")))
       (save-window-excursion
         (unwind-protect
             (cl-letf (((symbol-function 'beeper-chat-shows-message-p) ,shows)
                       ((symbol-function 'frame-focus-state) (lambda (&rest _) t)))
               (beeper-store-register-buffer ,chat-id ,var)
               ,@body)
           (kill-buffer ,var))))))

(ert-deftest beeper-notify-test-predicate-seen ()
  "A message on screen in a focused frame is not notified, even a mention.
Whether the chat buffer shows it is `beeper-chat-shows-message-p''s
call, stubbed here."
  (beeper-notify-test--with
    (let ((chat (beeper-notify-test--chat "c1"))
          (mention (beeper-notify-test--msg '(mentions . ("@room"))))
          (shown t)
          (asked nil))
      (beeper-notify-test--with-buffer
          (buffer "c1" (lambda (id window) (push (cons id window) asked) shown))
        ;; Open but not shown.
        (should (beeper-notify-test--p (beeper-notify-test--msg) chat))
        (should-not asked)
        (set-window-buffer nil buffer)
        (should-not (beeper-notify-test--p (beeper-notify-test--msg) chat))
        (should (equal (car asked) (cons "m1" (selected-window))))
        (should-not (beeper-notify-test--p mention chat))
        ;; Scrolled back, away from where the message goes.
        (setq shown nil)
        (should (beeper-notify-test--p (beeper-notify-test--msg) chat))
        (should (beeper-notify-test--p mention chat))
        (setq shown t)
        (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) nil)))
          (should (beeper-notify-test--p (beeper-notify-test--msg) chat)))))))

(ert-deftest beeper-notify-test-predicate-seen-other-window ()
  "A message shown in a window that is not selected counts as seen."
  (beeper-notify-test--with
    (let ((chat (beeper-notify-test--chat "c1")))
      (beeper-notify-test--with-buffer
          (buffer "c1" (lambda (_id window) (not (eq window (selected-window)))))
        (set-window-buffer (split-window) buffer)
        (should-not (beeper-notify-test--p (beeper-notify-test--msg) chat))
        (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) nil)))
          (should (beeper-notify-test--p (beeper-notify-test--msg) chat)))))))

(ert-deftest beeper-notify-test-important-p ()
  "Being on screen plays no part in importance."
  (beeper-notify-test--with
    (let ((chat (beeper-notify-test--chat "c1"))
          (msg (beeper-notify-test--msg)))
      (beeper-notify-test--with-buffer (buffer "c1" (lambda (&rest _) t))
        (set-window-buffer nil buffer)
        (should-not (beeper-notify-default-predicate msg chat))
        (should (beeper-notify-important-p msg chat))))))

;;;; Rules of one's own

(ert-deftest beeper-notify-test-important-function-decides ()
  "A custom importance function decides both importance and notification."
  (beeper-notify-test--with
    (let* ((seen nil)
           (beeper-notify-important-function
            (lambda (msg chat)
              (or (equal (beeper-chat-id chat) "loud")
                  (beeper-notify-mentions-me-p msg chat))))
           (quiet (beeper-notify-test--chat "quiet"))
           (loud (beeper-notify-test--chat "loud" '(isMuted . t))))
      (add-hook 'beeper-notify-functions
                (lambda (msg _chat) (push (beeper-msg-id msg) seen)))
      (should-not (beeper-notify-important-p (beeper-notify-test--msg) quiet))
      (should (beeper-notify-important-p
               (beeper-notify-test--msg '(mentions . ("@room"))) quiet))
      (beeper-notify--on-message (beeper-notify-test--msg '(id . "a")) quiet)
      (beeper-notify--on-message
       (beeper-notify-test--msg '(id . "b") '(mentions . ("@room"))) quiet)
      (beeper-notify--on-message (beeper-notify-test--msg '(id . "c")) loud)
      (should (equal (nreverse seen) '("b" "c"))))))

(ert-deftest beeper-notify-test-hidden-and-room-changes-never-important ()
  "Hidden messages, reactions and room changes never count, whatever decides.
Someone joining, a new name or other state is not notified, as in
Matrix; a notice is."
  (beeper-notify-test--with
    (should (beeper-notify-test--p (beeper-notify-test--msg '(type . "NOTICE"))
                                   (beeper-notify-test--chat "c1")))
    (let* ((calls 0)
           (beeper-notify-important-function
            (lambda (&rest _) (cl-incf calls) t))
           (chat (beeper-notify-test--chat "c1")))
      (dolist (field '((isHidden . t) (type . "REACTION") (type . "MEMBERSHIP")
                       (type . "NAME") (type . "STATE")))
        (should-not (beeper-notify-important-p (beeper-notify-test--msg field)
                                               chat)))
      (should (= calls 0)))))

;;;; Hook

(ert-deftest beeper-notify-test-hook-runs-for-passing-messages ()
  (beeper-notify-test--with
    (let ((seen nil)
          (chat (beeper-notify-test--chat "c1"))
          (muted (beeper-notify-test--chat "c2" '(isMuted . t))))
      (add-hook 'beeper-notify-functions
                (lambda (msg chat) (push (cons (beeper-msg-id msg)
                                               (beeper-chat-id chat))
                                         seen)))
      (run-hook-with-args 'beeper-message-received-functions
                          (beeper-notify-test--msg '(id . "a")) chat)
      (run-hook-with-args 'beeper-message-received-functions
                          (beeper-notify-test--msg '(id . "b")) muted)
      (run-hook-with-args 'beeper-message-received-functions
                          (beeper-notify-test--msg '(id . "c") '(mentions . ("@room")))
                          muted)
      (should (equal (nreverse seen) '(("a" . "c1") ("c" . "c2")))))))

(ert-deftest beeper-notify-test-hook-custom-predicate ()
  (beeper-notify-test--with
    (let ((seen 0)
          (beeper-notify-predicate (lambda (msg _chat)
                                     (equal (beeper-msg-id msg) "yes"))))
      (add-hook 'beeper-notify-functions (lambda (&rest _) (cl-incf seen)))
      (beeper-notify--on-message (beeper-notify-test--msg '(id . "no"))
                                 (beeper-notify-test--chat "c1"))
      (beeper-notify--on-message (beeper-notify-test--msg '(id . "yes"))
                                 (beeper-notify-test--chat "c1"))
      (should (= seen 1)))))

;;;; Mode line

(defmacro beeper-notify-test--with-mode-line (&rest body)
  "Run BODY with `beeper-mode-line-mode' on and a scratch `global-mode-string'."
  (declare (indent 0) (debug t))
  `(let ((global-mode-string nil)
         (beeper-mode-line-function #'beeper-mode-line-default-text))
     (unwind-protect
         (progn (beeper-mode-line-mode 1) ,@body)
       (beeper-mode-line-mode -1))))

(ert-deftest beeper-notify-test-mode-line-ordinary-timer ()
  "The mode line waits on an ordinary timer, not an idle one."
  (beeper-notify-test--with
    (beeper-notify-test--with-mode-line
      (beeper-store-put-chat (beeper-notify-test--chat "a" '(unreadCount . 2)))
      (should beeper-mode-line--timer)
      (should (memq beeper-mode-line--timer timer-list))
      (should-not (memq beeper-mode-line--timer timer-idle-list)))))

(ert-deftest beeper-notify-test-mode-line-counts ()
  (beeper-notify-test--with
    (beeper-notify-test--with-mode-line
      (should (memq 'beeper-mode-line--string global-mode-string))
      (beeper-store--set-state 'ready)
      (beeper-mode-line--update)
      (should (equal beeper-mode-line--string "[B]"))
      (beeper-store-put-chat (beeper-notify-test--chat "a" '(unreadCount . 2)))
      (beeper-store-put-chat (beeper-notify-test--chat "b" '(isMarkedUnread . t)))
      (beeper-store-put-chat (beeper-notify-test--chat
                              "c" '(unreadCount . 1) '(unreadMentionsCount . 1)
                              '(isMuted . t)))
      ;; Not in the Inbox: not counted as unread chats.
      (beeper-store-put-chat (beeper-notify-test--chat
                              "d" '(unreadCount . 4) '(unreadMentionsCount . 2)
                              '(isLowPriority . t)))
      (beeper-store-put-chat (beeper-notify-test--chat
                              "e" '(unreadCount . 1) '(unreadMentionsCount . 5)
                              '(isArchived . t)))
      (beeper-store-put-chat (beeper-notify-test--chat
                              "f" '(unreadCount . 1) '(unreadMentionsCount . 7)
                              '(isMessageRequest . t)))
      (should beeper-mode-line--timer)
      (beeper-mode-line--update)
      (should-not beeper-mode-line--timer)
      (should (equal beeper-mode-line--string "[B 3 @3]"))
      (should (string-match-p "3 unread chats in the Inbox"
                              (get-text-property 0 'help-echo
                                                 beeper-mode-line--string)))
      (should (eq (lookup-key (get-text-property 0 'local-map
                                                 beeper-mode-line--string)
                              [mode-line mouse-1])
                  'beeper))
      (let ((beeper-root-requests-in-inbox t))
        (beeper-mode-line--update)
        (should (equal beeper-mode-line--string "[B 4 @10]")))
      (beeper-store-put-chat (beeper-notify-test--chat "c" '(isMuted . t)))
      (beeper-mode-line--update)
      (should (equal beeper-mode-line--string "[B 2 @2]")))))

(ert-deftest beeper-notify-test-mode-line-merged-members ()
  "Members of a merged chat count only through their merged chat."
  (beeper-notify-test--with
    (beeper-notify-test--with-mode-line
      (cl-letf (((symbol-function 'beeper-api-get-chat) #'ignore))
        (beeper-store--set-state 'ready)
        (beeper-store-put-chat (beeper-notify-test--chat
                                "M" '(unreadCount . 3) '(unreadMentionsCount . 1)
                                '(merge (chatIDs . ["a" "b"]))))
        ;; Live updates of members, unread, with a mention.
        (beeper-store-put-chat (beeper-notify-test--chat
                                "a" '(unreadCount . 2) '(unreadMentionsCount . 1)
                                '(mergedIntoChatID . "M")))
        (beeper-store-put-chat (beeper-notify-test--chat "b" '(unreadCount . 1)))
        (beeper-mode-line--update)
        (should (equal beeper-mode-line--string "[B 1 @1]"))))))

(ert-deftest beeper-notify-test-mode-line-states ()
  (beeper-notify-test--with
    (beeper-notify-test--with-mode-line
      (beeper-store-put-chat (beeper-notify-test--chat "a" '(unreadCount . 2)))
      (pcase-dolist (`(,state . ,text)
                     '((connecting . "[B: connecting]")
                       (reconnecting . "[B: reconnecting]")
                       (server-not-running . "[B: server not running]")
                       (needs-login . "[B: server needs login]")
                       (ready . "[B 1]")
                       (nil . "[B: not connected]")))
        (beeper-store--set-state state)
        (should beeper-mode-line--timer)
        (beeper-mode-line--update)
        (should (equal beeper-mode-line--string text))))))

(ert-deftest beeper-notify-test-mode-line-account-trouble ()
  "Accounts in trouble are counted after \"!\" and named in the help."
  (beeper-notify-test--with
    (beeper-notify-test--with-mode-line
      (beeper-store--set-state 'ready)
      (beeper-mode-line--update)
      (should (equal beeper-mode-line--string "[B]"))
      (setq beeper-store--accounts
            (mapcar #'beeper-api--account
                    '(((accountID . "wa") (network . "WhatsApp") (status . "connected"))
                      ((accountID . "sg") (network . "Signal")
                       (status . "reconnect_required"))
                      ((accountID . "tg") (network . "Telegram") (status . "disabled")))))
      (run-hooks 'beeper-store-accounts-hook)
      (should beeper-mode-line--timer)
      (beeper-mode-line--update)
      (should (equal beeper-mode-line--string "[B !1]"))
      (should (eq (get-text-property 3 'face beeper-mode-line--string)
                  'beeper-mode-line-trouble))
      (let ((help (get-text-property 0 'help-echo beeper-mode-line--string)))
        (should (string-match-p "^Signal: reconnect required$" help))
        (should-not (string-match-p "Telegram\\|WhatsApp" help)))
      (beeper-store-put-chat (beeper-notify-test--chat
                              "a" '(unreadCount . 2) '(unreadMentionsCount . 1)))
      (beeper-mode-line--update)
      (should (equal beeper-mode-line--string "[B 1 @1 !1]"))
      ;; While the server is away, its state is all that shows.
      (beeper-store--set-state 'reconnecting)
      (beeper-mode-line--update)
      (should (equal beeper-mode-line--string "[B: reconnecting]"))
      (should-not (string-match-p "Signal" (get-text-property
                                            0 'help-echo
                                            beeper-mode-line--string))))))

(ert-deftest beeper-notify-test-mode-line-function-and-off ()
  (beeper-notify-test--with
    (beeper-notify-test--with-mode-line
      (let ((beeper-mode-line-function
             (lambda (unread mentions state)
               (format "%s/%s/%s" unread mentions state))))
        (beeper-mode-line--update)
        (should (equal beeper-mode-line--string "0/0/nil")))
      (beeper-mode-line-mode -1)
      (should-not (memq 'beeper-mode-line--string global-mode-string))
      (should-not (memq #'beeper-mode-line--schedule
                        beeper-chat-updated-functions)))))

;;;; Desktop notifications

(defvar notifications-on-action-map)
(defvar notifications-on-close-map)

(defmacro beeper-notify-test--with-desktop (spec &rest body)
  "Run BODY with `beeper-notifications-mode' on and a stubbed server.
SPEC is CALLS or (CALLS SERVER).  CALLS is a variable collecting the
argument plists of `notifications-notify', newest first.  SERVER, a
function, answers each call; by default it returns the next ID from 1,
or the ID it replaces, as a server does."
  (declare (indent 1) (debug t))
  (pcase-let ((`(,calls ,server) (ensure-list spec)))
    `(let ((,calls nil)
           (beeper-notify--coalesce-seconds 2)
           (notifications-on-action-map nil)
           (notifications-on-close-map nil))
       (cl-letf (((symbol-function 'notifications-notify)
                  (lambda (&rest params)
                    (push params ,calls)
                    ,(if server
                         `(apply ,server params)
                       `(or (plist-get params :replaces-id) (length ,calls))))))
         (unwind-protect
             (progn (beeper-notifications-mode 1) ,@body)
           (beeper-notifications-mode -1))))))

(defun beeper-notify-test--store (&rest chats)
  "Put CHATS into the store and return the first."
  (mapc #'beeper-store-put-chat chats)
  (car chats))

(ert-deftest beeper-notify-test-desktop-arguments ()
  (beeper-notify-test--with
    (beeper-notify-test--with-desktop calls
      (let ((opened nil))
        (run-hook-with-args 'beeper-message-received-functions
                            (beeper-notify-test--msg '(id . "m1") '(chatID . "c1"))
                            (beeper-notify-test--store
                             (beeper-notify-test--chat "c1" '(title . "Ann"))))
        (run-hook-with-args
         'beeper-message-received-functions
         (beeper-notify-test--msg '(id . "m2") '(chatID . "g1") '(text . "")
                                  '(attachments . (((type . "img")))))
         (beeper-notify-test--store
          (beeper-notify-test--chat "g1" '(type . "group") '(title . "Team"))))
        ;; Nothing is sent from inside the event handler.
        (should-not calls)
        (beeper-test-wait (lambda () (= (length calls) 2)))
        (let ((single (cl-find "Ann" calls :key (lambda (c) (plist-get c :title))
                               :test #'equal))
              (group (cl-find "Other in Team" calls
                              :key (lambda (c) (plist-get c :title))
                              :test #'equal)))
          (should (equal (plist-get single :body) "Hello"))
          (should (equal (plist-get single :app-name) "Emacs Beeper"))
          (should (equal (plist-get single :actions) '("default" "Open")))
          (should-not (plist-get single :replaces-id))
          (should (functionp (plist-get single :on-close)))
          (should (equal (plist-get group :body) "[Photo]"))
          (cl-letf (((symbol-function 'beeper-chat-open)
                     (lambda (chat-id msg-id) (setq opened (list chat-id msg-id))))
                    ((symbol-function 'select-frame-set-input-focus) #'ignore))
            (funcall (plist-get single :on-action) 1 "default")
            (should (equal opened '("c1" "m1")))))))))

(ert-deftest beeper-notify-test-desktop-coalesce ()
  (beeper-notify-test--with
    (beeper-notify-test--with-desktop calls
      (let ((beeper-notify--coalesce-seconds 0.2)
            (chat (beeper-notify-test--store (beeper-notify-test--chat "c1")
                                             (beeper-notify-test--chat "c2"))))
        (beeper-notify--notify (beeper-notify-test--msg '(text . "one")) chat)
        (beeper-test-wait (lambda () calls))
        (dolist (text '("two" "three"))
          (beeper-notify--notify (beeper-notify-test--msg `(text . ,text)) chat))
        ;; Another chat is not held back.
        (beeper-notify--notify (beeper-notify-test--msg '(text . "else"))
                               (beeper-store-chat "c2"))
        (beeper-test-wait (lambda () (= (length calls) 2)))
        (should (equal (mapcar (lambda (c) (plist-get c :body)) calls)
                       '("else" "one")))
        (beeper-test-wait (lambda () (= (length calls) 3)))
        (should (equal (plist-get (car calls) :body) "three"))
        (should (equal (plist-get (car calls) :replaces-id) 1))
        ;; After the interval, the next message gets a notification of its own.
        (sleep-for 0.25)
        (beeper-notify--notify (beeper-notify-test--msg '(text . "four")) chat)
        (beeper-test-wait (lambda () (= (length calls) 4)))
        (should-not (plist-get (car calls) :replaces-id))))))

(ert-deftest beeper-notify-test-desktop-pending-dropped-on-disconnect ()
  "A notification held back is not shown after the connection ends."
  (beeper-notify-test--with
    (beeper-notify-test--with-desktop calls
      (let ((beeper-notify--coalesce-seconds 0.1)
            (beeper-connection-state-functions beeper-connection-state-functions)
            (chat (beeper-notify-test--store (beeper-notify-test--chat "c1"))))
        (beeper-store--set-state 'ready)
        (beeper-notify--notify (beeper-notify-test--msg '(text . "one")) chat)
        (beeper-test-wait (lambda () calls))
        (beeper-notify--notify (beeper-notify-test--msg '(text . "two")) chat)
        (beeper-store-disconnect)
        (beeper-test-wait-idle 0.3)
        (should (equal (mapcar (lambda (c) (plist-get c :body)) calls) '("one")))
        ;; A new connection without a state change in between.
        (beeper-notify-test--store chat)
        (beeper-notify--notify (beeper-notify-test--msg '(text . "three")) chat)
        (cl-incf beeper-store--generation)
        (beeper-test-wait-idle 0.3)
        (should (equal (mapcar (lambda (c) (plist-get c :body)) calls) '("one")))))))

(ert-deftest beeper-notify-test-desktop-flush-rechecks-predicate ()
  "A held message is dropped if its chat no longer passes the predicate."
  (beeper-notify-test--with
    (beeper-notify-test--with-desktop calls
      (let ((beeper-notify--coalesce-seconds 0.1)
            (chat (beeper-notify-test--store (beeper-notify-test--chat "c1"))))
        (beeper-notify--notify (beeper-notify-test--msg '(text . "one")) chat)
        (beeper-test-wait (lambda () calls))
        (beeper-notify--notify (beeper-notify-test--msg '(text . "two")) chat)
        (beeper-store-put-chat (beeper-notify-test--chat "c1" '(isMuted . t)))
        (beeper-test-wait-idle 0.3)
        (should (= (length calls) 1))))))

(ert-deftest beeper-notify-test-desktop-fallback ()
  (dolist (stub (list (lambda (&rest _) (error "No D-Bus"))
                      (lambda (&rest _) nil)))
    (beeper-notify-test--with
      (beeper-notify-test--with-desktop (calls stub)
        (let ((messages nil)
              (beeper-notify--retry-seconds 0.3))
          (cl-letf (((symbol-function 'message)
                     (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
            (beeper-notify-test--store (beeper-notify-test--chat "c1")
                                       (beeper-notify-test--chat "c2" '(title . "Bo"))
                                       (beeper-notify-test--chat "c3"))
            (beeper-notify--notify (beeper-notify-test--msg '(text . "one"))
                                   (beeper-store-chat "c1"))
            (beeper-notify--notify (beeper-notify-test--msg '(text . "two"))
                                   (beeper-store-chat "c2"))
            (beeper-test-wait (lambda () (= (length messages) 3)))
            (should (= (length calls) 1))
            (should (equal (cl-remove-if-not
                            (lambda (m) (string-search "unavailable" m))
                            messages)
                           (list "Beeper: desktop notifications are unavailable; \
showing them in the echo area")))
            (should (member "Chat c1: one" messages))
            (should (member "Bo: two" messages))
            ;; Tried again once the back-off has passed.
            (sleep-for 0.35)
            (beeper-notify--notify (beeper-notify-test--msg '(text . "three"))
                                   (beeper-store-chat "c3"))
            (beeper-test-wait (lambda () (= (length calls) 2)))
            (should (member "Chat c3: three" messages))
            (should (= (length messages) 4))))))))

;;;; Merged chats

(defmacro beeper-notify-test--with-merged (&rest body)
  "Run BODY with merged chat \"M\" over members \"a\" and \"b\" stored.
No chat is fetched from a server.  Put chats again to change them."
  (declare (indent 0) (debug t))
  `(beeper-notify-test--with
     (cl-letf (((symbol-function 'beeper-api-get-chat) #'ignore))
       (beeper-notify-test--store
        (beeper-notify-test--chat "M" '(title . "Sophie")
                                  '(merge (chatIDs . ["a" "b"])))
        (beeper-notify-test--chat "a" '(title . "Sophie WA")
                                  '(mergedIntoChatID . "M"))
        (beeper-notify-test--chat "b" '(title . "Sophie Signal")
                                  '(mergedIntoChatID . "M")))
       ,@body)))

(defun beeper-notify-test--receive (chat-id &rest fields)
  "Run the received hook for a message in CHAT-ID from JSON FIELDS.
Return the (MESSAGE-ID . CHAT-ID) pairs `beeper-notify-functions' saw."
  (let ((seen nil)
        (beeper-notify-functions nil))
    (add-hook 'beeper-notify-functions
              (lambda (msg chat)
                (push (cons (beeper-msg-id msg) (beeper-chat-id chat)) seen)))
    (run-hook-with-args 'beeper-message-received-functions
                        (apply #'beeper-notify-test--msg
                               `(chatID . ,chat-id) fields)
                        (beeper-store-chat chat-id))
    seen))

(ert-deftest beeper-notify-test-merged-judged-by-merged-chat ()
  "A member's message is judged and passed on as the merged chat's."
  (beeper-notify-test--with-merged
    (should (equal (beeper-notify-test--receive "a") '(("m1" . "M"))))
    ;; A muted member in an unmuted merged chat: its mute does not count.
    (beeper-notify-test--store
     (beeper-notify-test--chat "a" '(isMuted . t) '(isLowPriority . t)
                               '(isArchived . t) '(mergedIntoChatID . "M")))
    (should (equal (beeper-notify-test--receive "a") '(("m1" . "M"))))
    ;; The merged chat's own state counts.
    (dolist (field '((isMuted . t) (isLowPriority . t) (isArchived . t)
                     (isMessageRequest . t)))
      (beeper-notify-test--store
       (beeper-notify-test--chat "M" field '(merge (chatIDs . ["a" "b"]))))
      (should-not (beeper-notify-test--receive "b")))
    ;; A mention still gets through the merged chat's mute.
    (beeper-notify-test--store
     (beeper-notify-test--chat "M" '(isMuted . t) '(merge (chatIDs . ["a" "b"]))))
    (should (equal (beeper-notify-test--receive "b" '(mentions . ("@room")))
                   '(("m1" . "M"))))))

(ert-deftest beeper-notify-test-merged-important-p-given-member ()
  "Given a member, `beeper-notify-important-p' judges by its merged chat."
  (beeper-notify-test--with-merged
    (beeper-notify-test--store
     (beeper-notify-test--chat "a" '(isMuted . t) '(mergedIntoChatID . "M")))
    (should (beeper-notify-important-p
             (beeper-notify-test--msg '(chatID . "a")) (beeper-store-chat "a")))
    (beeper-notify-test--store
     (beeper-notify-test--chat "M" '(isMuted . t) '(merge (chatIDs . ["a" "b"])))
     (beeper-notify-test--chat "b" '(mergedIntoChatID . "M")))
    (should-not (beeper-notify-important-p
                 (beeper-notify-test--msg '(chatID . "b"))
                 (beeper-store-chat "b")))))

(ert-deftest beeper-notify-test-merged-mention-by-member-participant ()
  "The user's participant in the member counts as a mention of the user."
  (beeper-notify-test--with-merged
    (setq beeper-store--accounts nil)
    (beeper-notify-test--store
     (beeper-notify-test--chat "M" '(isMuted . t) '(merge (chatIDs . ["a" "b"])))
     (beeper-notify-test--chat
      "a" '(mergedIntoChatID . "M")
      '(participants . ((items . (((id . "@self:wa.local") (isSelf . t))))))))
    (should (equal (beeper-notify-test--receive
                    "a" '(mentions . ("@self:wa.local")))
                   '(("m1" . "M"))))
    (should-not (beeper-notify-test--receive
                 "b" '(mentions . ("@self:signal.local"))))))

(ert-deftest beeper-notify-test-merged-seen-in-merged-buffer ()
  "A member's message shown in the merged chat's buffer is not notified."
  (beeper-notify-test--with-merged
    (let ((asked nil))
      (beeper-notify-test--with-buffer
          (buffer "M" (lambda (id window) (push (cons id window) asked) t))
        (set-window-buffer nil buffer)
        (should-not (beeper-notify-test--receive "a"))
        (should (equal (car asked) (cons "m1" (selected-window))))))))

(ert-deftest beeper-notify-test-merged-member-without-merged-chat ()
  "A member whose merged chat is not stored is judged as itself."
  (beeper-notify-test--with
    (cl-letf (((symbol-function 'beeper-api-get-chat) #'ignore))
      (beeper-notify-test--store
       (beeper-notify-test--chat "a" '(mergedIntoChatID . "M")))
      (should (equal (beeper-notify-test--receive "a") '(("m1" . "a")))))))

(ert-deftest beeper-notify-test-merged-desktop ()
  "The notification has the merged chat's title, opens the merged chat at
the message, and messages of both members replace one another."
  (beeper-notify-test--with-merged
    (beeper-notify-test--with-desktop calls
      (let ((beeper-notify--coalesce-seconds 0.2)
            (opened nil))
        (run-hook-with-args 'beeper-message-received-functions
                            (beeper-notify-test--msg '(id . "m1") '(chatID . "a")
                                                     '(text . "one"))
                            (beeper-store-chat "a"))
        (beeper-test-wait (lambda () calls))
        (should (= (length calls) 1))
        (should (equal (plist-get (car calls) :title) "Sophie"))
        (cl-letf (((symbol-function 'beeper-chat-open)
                   (lambda (chat-id msg-id) (setq opened (list chat-id msg-id))))
                  ((symbol-function 'select-frame-set-input-focus) #'ignore))
          (funcall (plist-get (car calls) :on-action) 1 "default")
          (should (equal opened '("M" "m1"))))
        (run-hook-with-args 'beeper-message-received-functions
                            (beeper-notify-test--msg '(id . "m2") '(chatID . "b")
                                                     '(text . "two"))
                            (beeper-store-chat "b"))
        (beeper-test-wait (lambda () (= (length calls) 2)))
        (should (equal (plist-get (car calls) :title) "Sophie"))
        (should (equal (plist-get (car calls) :body) "two"))
        (should (equal (plist-get (car calls) :replaces-id) 1))))))

;;;; Against the fake server

(ert-deftest beeper-notify-test-fake-server ()
  (let ((beeper-notify-predicate #'beeper-notify-default-predicate)
        (beeper-notify-functions nil)
        (seen nil))
    (beeper-test-with-fake
        (:ready (and (beeper-test-ready-p) (beeper-store-accounts)))
      (add-hook 'beeper-notify-functions
                (lambda (msg _chat) (push (beeper-msg-text msg) seen)))
      (let* ((ok (lambda (c) (and (beeper-chat-preview c)
                                  (null (beeper-chat-merged-ids c))
                                  (not (beeper-chat-archived-p c))
                                  (not (beeper-chat-low-priority-p c))
                                  (not (beeper-chat-request-p c)))))
             (plain (seq-find (lambda (c) (and (funcall ok c)
                                               (not (beeper-chat-muted-p c))))
                              (beeper-store-listed-chats)))
             (muted (seq-find (lambda (c) (and (funcall ok c)
                                               (beeper-chat-muted-p c)))
                              (beeper-store-listed-chats))))
        (should plain)
        (should muted)
        (beeper-fake-receive (beeper-chat-id plain) "Plain hello")
        (beeper-test-wait (lambda () seen))
        (should (equal seen '("Plain hello")))
        (beeper-fake-receive (beeper-chat-id muted) "Muted hello")
        (beeper-fake-receive (beeper-chat-id muted) "Muted mention"
                             :mentions-self t)
        (beeper-test-wait (lambda () (= (length seen) 2)))
        ;; Let anything else in flight arrive.
        (beeper-test-wait-idle)
        (should (equal seen '("Muted mention" "Plain hello")))
        ;; A chat the client does not know yet, as for a new chat.
        (remhash (beeper-chat-id plain) beeper-store--chats)
        (remhash (beeper-chat-id plain) beeper-store--newest-sort)
        (beeper-fake-receive (beeper-chat-id plain) "First in a new chat")
        (beeper-test-wait (lambda () (= (length seen) 3)))
        (should (equal (car seen) "First in a new chat"))))))

(provide 'beeper-notify-test)

;;; beeper-notify-test.el ends here
