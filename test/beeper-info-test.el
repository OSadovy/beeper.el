;;; beeper-info-test.el --- Chat settings, chat info, switching, starting chats  -*- lexical-binding: t; -*-

;;; Commentary:

;; The chat commands of beeper-info.el against test/beeper-fake.el.
;; The root buffer is flushed by hand where a test reads it, rather
;; than on its timer.  Prompts are answered by stubbing `completing-read' and
;; `read-string'; opening a chat is recorded instead of done, except
;; where the chat buffer itself matters.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-info)
(require 'beeper-root)
(require 'beeper-chat)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defmacro beeper-info-test--with-fake (&rest body)
  "Run BODY connected to a fresh stock fake server, with a root buffer.
The root buffer is drawn hidden, so at its fixed width: wide enough
here for its rows to show their previews."
  (declare (indent 0) (debug t))
  `(let ((beeper-root-fill-column 100))
     (beeper-test-with-fake
         (:ready (and (beeper-test-ready-p) (beeper-store-accounts)))
       (beeper-root-buffer)
       (beeper-test-settle)
       ,@body)))

(defun beeper-info-test--chat (title)
  "Return the listed chat called TITLE: a merged chat, not its members."
  (or (cl-find title (beeper-store-listed-chats) :key #'beeper-chat-title
               :test #'equal)
      (error "No chat %s" title)))

(defun beeper-info-test--line (chat)
  "Return the root buffer's line for CHAT, a title or an ID, after a flush, or nil."
  (with-current-buffer (beeper-root-buffer)
    (beeper-root--flush)
    (let* ((titled (cl-find chat (beeper-store-listed-chats)
                            :key #'beeper-chat-title :test #'equal))
           (node (gethash (if titled (beeper-chat-id titled) chat)
                          beeper-root--nodes)))
      (and node
           (save-excursion
             (goto-char (ewoc-location node))
             (buffer-substring-no-properties (line-beginning-position)
                                             (line-end-position)))))))

(defun beeper-info-test--toggle (title command field accessor done)
  "Run COMMAND on the chat TITLE and check FIELD changes only on the answer.
ACCESSOR reads the field from a chat; DONE is the message expected."
  (let* ((chat (beeper-info-test--chat title))
         (id (beeper-chat-id chat))
         (before (and (funcall accessor chat) t))
         (line (beeper-info-test--line id)))
    (should line)
    (beeper-fake-delay 3600)
    (funcall command chat)
    ;; The request is out, the answer is held: nothing has changed.
    (beeper-test-wait #'beeper-test-writes)
    (should (eq (and (funcall accessor (beeper-store-chat id)) t) before))
    (should (equal (beeper-info-test--line id) line))
    (should-not (member done beeper-test-messages))
    (beeper-fake-delay 0)
    (beeper-test-run-fake-timers)
    (beeper-test-wait-message done)
    (beeper-test-wait
     (lambda () (not (eq (and (funcall accessor (beeper-store-chat id)) t) before))))
    (should-not (equal (beeper-info-test--line id) line))
    (let ((writes (beeper-test-writes)))
      (should (= (length writes) 1))
      (should (equal (plist-get (car writes) :method) "PATCH"))
      (should (equal (plist-get (car writes) :path) (concat "/v1/chats/" id)))
      (should (equal (plist-get (car writes) :body)
                     `((,field . ,(if before :false t))))))))

(ert-deftest beeper-info-test-duration ()
  (should (equal (beeper-info--duration 30) "30 seconds"))
  (should (equal (beeper-info--duration 300) "5 minutes"))
  (should (equal (beeper-info--duration 3600) "1 hour"))
  (should (equal (beeper-info--duration 86400) "1 day"))
  (should (equal (beeper-info--duration 604800) "1 week"))
  (should (equal (beeper-info--duration 7776000) "90 days")))

;;;; Toggles

(ert-deftest beeper-info-test-pin ()
  (beeper-info-test--with-fake
    (beeper-info-test--toggle "Irene Miller" #'beeper-chat-toggle-pin
                              'isPinned #'beeper-chat-pinned-p "Pinned")
    (should (string-search "📌" (beeper-info-test--line "Irene Miller")))
    (beeper-fake-clear-requests)
    (setq beeper-test-messages nil)
    (beeper-info-test--toggle "Irene Miller" #'beeper-chat-toggle-pin
                              'isPinned #'beeper-chat-pinned-p "Unpinned")))

(ert-deftest beeper-info-test-archive ()
  (beeper-info-test--with-fake
    (beeper-info-test--toggle "Irene Miller" #'beeper-chat-toggle-archive
                              'isArchived #'beeper-chat-archived-p "Archived")
    (should-not (beeper-info-test--line "Irene Miller"))
    ;; A pinned chat is refused before any request.
    (beeper-fake-clear-requests)
    (let ((pinned (cl-find-if (lambda (c) (and (beeper-chat-pinned-p c)
                                               (not (beeper-chat-archived-p c))))
                              (beeper-store-listed-chats))))
      (should pinned)
      (should-error (beeper-chat-toggle-archive pinned) :type 'user-error))
    (beeper-test-no-writes)))

(ert-deftest beeper-info-test-read-unread ()
  (beeper-info-test--with-fake
    (let* ((chat (cl-find-if (lambda (c) (and (> (beeper-chat-unread-count c) 0)
                                              (beeper-root-inbox-p c)
                                              (null (beeper-chat-merged-ids c))))
                             (beeper-store-listed-chats)))
           (id (beeper-chat-id chat)))
      (beeper-chat-toggle-read chat)
      (beeper-test-wait-message "Marked read")
      (beeper-test-wait
       (lambda () (zerop (beeper-chat-unread-count (beeper-store-chat id)))))
      (let ((writes (beeper-test-writes)))
        (should (= (length writes) 1))
        (should (equal (plist-get (car writes) :method) "POST"))
        (should (equal (plist-get (car writes) :path)
                       (format "/v1/chats/%s/read" id)))
        (should-not (assq 'messageID (plist-get (car writes) :body))))
      (beeper-fake-clear-requests)
      (beeper-chat-toggle-read (beeper-store-chat id))
      (beeper-test-wait-message "Marked unread")
      (beeper-test-wait
       (lambda () (beeper-chat-marked-unread-p (beeper-store-chat id))))
      (should (equal (mapcar (lambda (r) (plist-get r :path))
                             (beeper-test-writes))
                     (list (format "/v1/chats/%s/unread" id)))))))

(ert-deftest beeper-info-test-merged-read-unread ()
  "Read and unread on a merged chat reach its members, never its own ID."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (members (beeper-chat-merged-ids merged))
           (signal (cadr members))
           (paths (lambda ()
                    (sort (mapcar (lambda (r) (plist-get r :path))
                                  (beeper-test-writes))
                          #'string<)))
           (reads (sort (mapcar (lambda (m) (format "/v1/chats/%s/read" m)) members)
                        #'string<)))
      (should (beeper-chat-merged-ids merged))
      (should (> (beeper-chat-unread-count merged) 0))
      ;; Read: every member, through its own latest message.
      (beeper-chat-toggle-read merged)
      (beeper-test-wait-message "Marked read")
      (beeper-test-wait
       (lambda () (zerop (beeper-chat-unread-count (beeper-store-chat id)))))
      (should (equal (funcall paths) reads))
      (dolist (write (beeper-test-writes))
        (should-not (assq 'messageID (plist-get write :body))))
      ;; Unread: the member holding the latest message, Signal's 4639;
      ;; the merged chat shows it.
      (beeper-fake-clear-requests)
      (beeper-chat-toggle-read (beeper-store-chat id))
      (beeper-test-wait-message "Marked unread")
      (beeper-test-wait
       (lambda () (beeper-chat-marked-unread-p (beeper-store-chat id))))
      (should (equal (funcall paths) (list (format "/v1/chats/%s/unread" signal))))
      ;; Marked unread, so the toggle reads it again, clearing the mark.
      (beeper-fake-clear-requests)
      (beeper-chat-toggle-read (beeper-store-chat id))
      (beeper-test-wait-message "Marked read")
      (beeper-test-wait
       (lambda () (not (beeper-chat-marked-unread-p (beeper-store-chat id)))))
      (should (equal (funcall paths) reads)))))

;; A stock server answers read and unread with the chat as it was and
;; announces the change before saving it, so the copy fetched on the
;; announcement is stale too, and the announcement after the save never
;; comes (test/beeper-fake.el, "Read and unread").
(ert-deftest beeper-info-test-read-unread-stay ()
  "On a stock server, a read or unread mark shows at once and stays."
  (beeper-info-test--with-fake
    (let* ((chat (cl-find-if (lambda (c) (and (> (beeper-chat-unread-count c) 0)
                                              (not (beeper-chat-marked-unread-p c))
                                              (null (beeper-chat-merged-ids c))))
                             (beeper-store-listed-chats)))
           (id (beeper-chat-id chat))
           (gets (lambda ()
                   (cl-count-if (lambda (r) (and (equal (plist-get r :method) "GET")
                                                 (equal (plist-get r :path)
                                                        (concat "/v1/chats/" id))))
                                (beeper-fake-requests)))))
      (beeper-chat-mark-unread chat)
      (beeper-test-wait-message "Marked unread")
      (should (beeper-chat-marked-unread-p (beeper-store-chat id)))
      (beeper-test-wait-idle)
      ;; The chat was fetched on the event, before the fake saved it.
      (should (= (funcall gets) 1))
      (should (eq (alist-get 'isMarkedUnread (beeper-fake-chat id)) t))
      (should (beeper-chat-marked-unread-p (beeper-store-chat id)))
      ;; Read: the mark goes and so do the unread messages.  Past the
      ;; 250 ms in which the server drops a repeated chat.upserted.
      (beeper-test-wait-idle beeper-fake--dedupe-seconds)
      (beeper-fake-clear-requests)
      (beeper-chat-mark-all-read (beeper-store-chat id))
      (beeper-test-wait-message "Marked read")
      (let ((stored (beeper-store-chat id)))
        (should-not (beeper-chat-marked-unread-p stored))
        (should (= (beeper-chat-unread-count stored) 0)))
      (beeper-test-wait-idle)
      (should (= (funcall gets) 1))
      (should (= (alist-get 'unreadCount (beeper-fake-chat id)) 0))
      (let ((stored (beeper-store-chat id)))
        (should-not (beeper-chat-marked-unread-p stored))
        (should (= (beeper-chat-unread-count stored) 0))))))

;;;; Merged chats

(defun beeper-info-test--patches ()
  "Return the PATCH requests sent as (PATH BODY), sorted by path."
  (sort (mapcar (lambda (r) (list (plist-get r :path) (plist-get r :body)))
                (cl-remove-if-not (lambda (r) (equal (plist-get r :method) "PATCH"))
                                  (beeper-fake-requests)))
        (lambda (a b) (string< (car a) (car b)))))

(defun beeper-info-test--member-patches (merged body)
  "Return the PATCH requests sending BODY to each member of MERGED, sorted."
  (sort (mapcar (lambda (id) (list (concat "/v1/chats/" id) body))
                (beeper-chat-merged-ids merged))
        (lambda (a b) (string< (car a) (car b)))))

(ert-deftest beeper-info-test-merged-archive ()
  "Archiving a merged chat archives every member, never its own ID."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged)))
      (should (beeper-info-test--line id))
      (should-not (beeper-chat-archived-p merged))
      (beeper-chat-toggle-archive merged)
      (beeper-test-wait-message "Archived")
      ;; The server reads the merged chat as archived once all its
      ;; members are; the store refetches it when they change.
      (beeper-test-wait (lambda () (beeper-chat-archived-p (beeper-store-chat id))))
      (should-not (beeper-info-test--line id))
      (should (equal (beeper-info-test--patches)
                     (beeper-info-test--member-patches merged '((isArchived . t)))))
      (should-not (cl-find-if (lambda (r) (string-search id (plist-get r :path)))
                              (beeper-test-writes)))
      ;; And back out, again through every member.
      (beeper-fake-clear-requests)
      (beeper-chat-toggle-archive (beeper-store-chat id))
      (beeper-test-wait-message "Unarchived")
      (beeper-test-wait
       (lambda () (not (beeper-chat-archived-p (beeper-store-chat id)))))
      (should (beeper-info-test--line id))
      (should (equal (beeper-info-test--patches)
                     (beeper-info-test--member-patches merged '((isArchived . :false))))))))

(ert-deftest beeper-info-test-merged-archive-fails ()
  "A member that cannot be archived is reported, and nothing claims success."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (signal (cadr (beeper-chat-merged-ids merged))))
      (beeper-fake-fail "PATCH" (regexp-quote signal) 500)
      (beeper-chat-toggle-archive merged)
      (beeper-test-wait
       (lambda () (cl-some (lambda (m) (string-prefix-p "Beeper: could not archive" m))
                           beeper-test-messages)))
      (beeper-test-wait-idle)
      (should (= (length (beeper-info-test--patches)) 2))
      (should-not (member "Archived" beeper-test-messages))
      (should-not (beeper-chat-archived-p (beeper-store-chat (beeper-chat-id merged)))))))

(ert-deftest beeper-info-test-merged-archive-not-done ()
  "A member that answers but stays unarchived is reported, not success."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (signal (cadr (beeper-chat-merged-ids merged)))
           (orig (symbol-function 'beeper-api-patch-chat)))
      (cl-letf (((symbol-function 'beeper-api-patch-chat)
                 (lambda (chat-id body &rest keys)
                   (if (equal chat-id signal)
                       ;; Success, yet the chat is as it was.
                       (funcall (plist-get keys :then) (beeper-store-chat signal))
                     (apply orig chat-id body keys)))))
        (beeper-chat-toggle-archive merged)
        (beeper-test-wait-message "Beeper did not archive the chat"))
      (beeper-test-wait-idle)
      (should-not (member "Archived" beeper-test-messages)))))

(ert-deftest beeper-info-test-merged-unread-member ()
  "The member marked unread is the latest message's, else the default."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (wa (car (beeper-chat-merged-ids merged)))
           (signal (cadr (beeper-chat-merged-ids merged)))
           (with (lambda (preview default)
                   (let ((chat (copy-sequence (beeper-store-chat id))))
                     (setf (beeper-chat-preview chat) preview
                           (beeper-chat-merge-default chat) default)
                     chat)))
           (from-signal (beeper-api-msg `((id . "x") (chatID . ,signal)
                                          (timestamp . "2026-11-20T10:00:00Z")
                                          (sortKey . "1")))))
      ;; The member holding the latest message.
      (should (equal (beeper-info--unread-member (funcall with from-signal wa))
                     signal))
      ;; No preview: the default member, else the first here.
      (should (equal (beeper-info--unread-member (funcall with nil signal)) signal))
      (should (equal (beeper-info--unread-member (funcall with nil nil)) wa))
      ;; Only members here count: not the preview's, nor the default.
      (remhash signal beeper-store--chats)
      (should (equal (beeper-info--unread-member (funcall with from-signal signal))
                     wa))
      ;; None here: none, and nothing is marked.
      (beeper-test-forget-members id)
      (should-not (beeper-info--unread-member (funcall with from-signal signal)))
      (beeper-fake-clear-requests)
      (should (equal (cadr (should-error (beeper-chat-mark-unread (beeper-store-chat id))
                                         :type 'user-error))
                     "No chat of Sophie Morgan is on this device; not marked unread"))
      (beeper-test-no-writes))))

(ert-deftest beeper-info-test-merged-member-gone ()
  "A member the server no longer has is left out of archive and read."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (wa (car (beeper-chat-merged-ids merged)))
           (signal (cadr (beeper-chat-merged-ids merged))))
      ;; Gone from this device; the merged chat still names it.
      (beeper-fake-delete-chat signal)
      (beeper-test-wait-idle)
      (beeper-chat-toggle-archive merged)
      (beeper-test-wait-message "Archived")
      (beeper-test-wait-idle)
      (should (equal (beeper-info-test--patches)
                     (beeper-info-test--member-patches merged '((isArchived . t)))))
      (should-not (cl-find-if (lambda (m) (string-prefix-p "Beeper" m))
                              beeper-test-messages))
      (beeper-test-wait (lambda () (beeper-chat-archived-p (beeper-store-chat id))))
      (beeper-chat-mark-all-read (beeper-store-chat id))
      (beeper-test-wait-message "Marked read")
      (beeper-test-wait-idle)
      (should-not (cl-find-if (lambda (m) (string-prefix-p "Beeper" m))
                              beeper-test-messages))
      ;; With no member left, nothing is claimed.
      (beeper-fake-delete-chat wa)
      (beeper-test-wait-idle)
      (setq beeper-test-messages nil)
      (beeper-chat-toggle-archive (beeper-store-chat id))
      (beeper-test-wait-message "Beeper did not unarchive the chat: none of its \
chats is on this device")
      (beeper-test-wait-idle)
      (should-not (member "Unarchived" beeper-test-messages)))))

(ert-deftest beeper-info-test-merged-own-settings ()
  "Mute, pin and low priority of a merged chat go to its own ID."
  (beeper-info-test--with-fake
    (beeper-info-test--toggle "Sophie Morgan" #'beeper-chat-toggle-mute
                              'isMuted #'beeper-chat-muted-p "Muted")
    (beeper-fake-clear-requests)
    (beeper-info-test--toggle "Sophie Morgan" #'beeper-chat-toggle-pin
                              'isPinned #'beeper-chat-pinned-p "Pinned")
    (beeper-fake-clear-requests)
    (beeper-info-test--toggle "Sophie Morgan" #'beeper-chat-toggle-low-priority
                              'isLowPriority #'beeper-chat-low-priority-p
                              "Marked low priority")
    ;; Low-priority chats leave the Inbox.
    (should-not (beeper-info-test--line "Sophie Morgan"))
    ;; No disappearing timer: that is each member's network's.
    (should (eq (beeper-info--timers (beeper-info-test--chat "Sophie Morgan"))
                'unsupported))))

(ert-deftest beeper-info-test-merged-chat-buffer-toggles ()
  "A merged chat buffer's toggles act as the info's do."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (id (beeper-chat-id merged))
           (buffer (beeper-chat-open id)))
      (with-current-buffer buffer
        (beeper-test-wait (lambda () (not (beeper-chat--pending-p))))
        (beeper-test-settle)
        (call-interactively (keymap-lookup beeper-chat-mode-map "C-c C-t a"))
        (beeper-test-wait-message "Archived")
        (should (equal (beeper-info-test--patches)
                       (beeper-info-test--member-patches merged '((isArchived . t)))))
        (beeper-test-wait (lambda () (beeper-chat-archived-p (beeper-store-chat id))))
        (beeper-fake-clear-requests)
        (call-interactively (keymap-lookup beeper-chat-mode-map "C-c C-t m"))
        (beeper-test-wait-message "Muted")
        (should (equal (beeper-info-test--patches)
                       `((,(concat "/v1/chats/" id) ((isMuted . t))))))
        (beeper-fake-clear-requests)
        (should-error (call-interactively
                       (keymap-lookup beeper-chat-mode-map "C-c C-t t"))
                      :type 'user-error)
        (beeper-test-wait-idle)
        (should-not (beeper-info-test--patches))))))

(defun beeper-info-test--merged-info (title)
  "Open the info of the merged chat TITLE; return it once its members show."
  (let* ((merged (beeper-info-test--chat title))
         (buffer (beeper-chat-info merged)))
    (with-current-buffer buffer
      (beeper-test-wait
       (lambda () (string-search (format "Members (%d):\n"
                                         (length (beeper-chat-merged-ids merged)))
                                 (buffer-string)))))
    buffer))

(ert-deftest beeper-info-test-merged-info ()
  "A merged chat's info lists its members and its own settings."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (members (beeper-chat-merged-ids merged)))
      ;; The chat list never brings the members; the store fetched
      ;; them.  Were they not here yet, the info fetches them.
      (should (cl-every #'beeper-store-chat members))
      (beeper-test-forget-members (beeper-chat-id merged))
      (should-not (cl-some #'beeper-store-chat members))
      (with-current-buffer (beeper-info-test--merged-info "Sophie Morgan")
        (let ((text (buffer-string)))
          (should (string-prefix-p "Sophie Morgan\nType: merged chat\nMembers (2):\n\
  Sophie Morgan, WhatsApp (default)\n  Sophie Morgan, Signal\n\n" text))
          (should (string-search "Muted: no [Mute]\n" text))
          (should (string-search "Pinned: no [Pin]\n" text))
          (should (string-search "Archived: no [Archive]\n" text))
          (should (string-search "Low priority: no [Make low priority]\n" text))
          (dolist (gone '("Network:" "Account:" "Disappearing" "Participants"))
            (should-not (string-search gone text))))
        ;; No participant list is fetched for it.
        (should-not (cl-find-if (lambda (r) (equal (cdr (assoc "maxParticipantCount"
                                                               (plist-get r :query)))
                                                   "-1"))
                                (beeper-fake-requests)))
        ;; A member's change shows.
        (beeper-fake-update-chat (cadr members) '((title . "Sophie M.")))
        (beeper-test-wait
         (lambda () (string-search "  Sophie M., Signal\n" (buffer-string))))
        ;; RET on a member shows that member's own info, not a chat.
        (goto-char (point-min))
        (search-forward "Sophie M., Signal")
        (backward-char)
        (should (eq (keymap-lookup (get-char-property (point) 'keymap) "RET")
                    #'push-button))
        (push-button)
        (let ((member-info (beeper-info--buffer (cadr members))))
          (should (buffer-live-p member-info))
          (should (eq (window-buffer (selected-window)) member-info))
          (with-current-buffer member-info
            (beeper-test-wait (lambda () (not beeper-info--loading)))
            (should (string-prefix-p "Sophie M.\nType: direct chat\nNetwork: Signal\n"
                                     (buffer-string)))))
        (should-not (beeper-store-chat-buffer (cadr members)))
        (should-not (beeper-store-chat-buffer (beeper-chat-id merged)))))))

(ert-deftest beeper-info-test-merged-info-same-network ()
  "Members on one network are told apart; the default member is marked."
  (beeper-info-test--with-fake
    (with-current-buffer (beeper-info-test--merged-info "Evelyn Turner")
      (should (string-search "Members (2):\n\
  Evelyn Turner, WhatsApp • +1 555-010-0100\n\
  Evelyn Turner, WhatsApp • +1 555-010-0177 (default)\n"
                             (buffer-string))))))

(ert-deftest beeper-info-test-merged-info-no-members ()
  "A merged chat with no member on this device says so."
  (beeper-info-test--with-fake
    (let* ((merged (beeper-info-test--chat "Sophie Morgan"))
           (members (beeper-chat-merged-ids merged)))
      (beeper-test-forget-members (beeper-chat-id merged))
      ;; Asked for again, neither member is here.
      (beeper-fake-fail "GET" (concat "\\`/v1/chats/" (regexp-opt members) "\\'")
                        404 nil nil (length members))
      (with-current-buffer (beeper-chat-info merged)
        (beeper-test-wait-idle)
        (should (string-search "Members (0):\n  none on this device\n"
                               (buffer-string)))))))

(ert-deftest beeper-info-test-refused-when-disconnected ()
  (beeper-info-test--with-fake
    (let ((chat (beeper-info-test--chat "Irene Miller"))
          (beeper-connection-state 'reconnecting))
      (dolist (command '(beeper-chat-toggle-pin beeper-chat-toggle-mute
                         beeper-chat-toggle-archive beeper-chat-toggle-low-priority
                         beeper-chat-mark-all-read beeper-chat-mark-unread
                         beeper-chat-toggle-read))
        (should-error (funcall command chat) :type 'user-error))
      (should-error (beeper-chat-set-disappearing-timer chat 86400)
                    :type 'user-error)
      (should-error (beeper-start-chat "matrix" "someone") :type 'user-error))
    (beeper-test-wait-idle)
    (should-not (beeper-fake-requests))))

(ert-deftest beeper-info-test-failure ()
  (beeper-info-test--with-fake
    (let* ((chat (beeper-info-test--chat "Irene Miller"))
           (id (beeper-chat-id chat)))
      (beeper-fake-fail "PATCH" "\\`/v1/chats/" 500)
      (beeper-chat-toggle-pin chat)
      (beeper-test-wait
       (lambda () (cl-some (lambda (m) (string-prefix-p "Beeper: could not pin" m))
                           beeper-test-messages)))
      (should-not (beeper-chat-pinned-p (beeper-store-chat id))))))

(ert-deftest beeper-info-test-at-point ()
  (beeper-info-test--with-fake
    (let ((id (beeper-chat-id (beeper-info-test--chat "Irene Miller"))))
      (with-current-buffer (beeper-root-buffer)
        (beeper-root--flush)
        (goto-char (ewoc-location (gethash id beeper-root--nodes)))
        (call-interactively #'beeper-chat-toggle-mute))
      (beeper-test-wait
       (lambda () (beeper-chat-muted-p (beeper-store-chat id))))
      (with-temp-buffer
        (should-error (call-interactively #'beeper-chat-toggle-mute)
                      :type 'user-error)))))

;;;; Chat info buffer

(defun beeper-info-test--info (title)
  "Open the info buffer of the chat TITLE, wait for its participants."
  (let ((buffer (beeper-chat-info (beeper-info-test--chat title))))
    (with-current-buffer buffer
      (beeper-test-wait (lambda () (not beeper-info--loading))))
    buffer))

(ert-deftest beeper-info-test-info-buffer ()
  (beeper-info-test--with-fake
    (let* ((beeper-fake--dedupe-seconds 0.05)
           (chat (beeper-info-test--chat "Design team 🎨"))
           (id (beeper-chat-id chat))
           (buffer (beeper-info-test--info "Design team 🎨")))
      (should (equal (buffer-name buffer) "*Beeper info: Design team 🎨*"))
      (should (cl-some (lambda (r)
                         (and (equal (plist-get r :path) (concat "/v1/chats/" id))
                              (equal (cdr (assoc "maxParticipantCount"
                                                 (plist-get r :query)))
                                     "-1")))
                       (beeper-fake-requests)))
      (with-current-buffer buffer
        (let ((text (buffer-string)))
          (should (string-prefix-p "Design team 🎨\n" text))
          (should (string-search "Network: WhatsApp\n" text))
          (should (string-match-p "^Account: WhatsApp (.+)$" text))
          (should (string-search "Type: group\n" text))
          (should (string-search "Muted: no [Mute]\n" text))
          (should (string-search "Pinned: no [Pin]\n" text))
          (should (string-search "Archived: no [Archive]\n" text))
          (should (string-search "Low priority: no [Make low priority]\n" text))
          (should (string-search "Disappearing messages: off [Change]\n" text))
          (should (string-search "Participants (6):\n" text))
          (should (string-search "Jules Draper (admin)\n" text))
          (should (string-match-p "^  .+ (you)$" text))
          (should (= 6 (with-temp-buffer
                         (insert text)
                         (goto-char (point-min))
                         (search-forward "Participants (6):\n")
                         (- (count-lines (point) (point-max))
                            (if (bolp) 0 1))))))
        ;; The Pin button sends the toggle; the buffer follows the store.
        (beeper-fake-clear-requests)
        (goto-char (point-min))
        (search-forward "[Pin]")
        (push-button (1- (point)))
        (beeper-test-wait-message "Pinned")
        (beeper-test-wait
         (lambda () (string-search "Pinned: yes [Unpin]\n" (buffer-string))))
        (should (equal (plist-get (car (beeper-test-writes)) :body)
                       '((isPinned . t))))
        ;; The timer button offers the chat's own timers.  The server
        ;; drops a chat event identical to one sent in the last 250 ms,
        ;; and the new timer only arrives with that event.  The window
        ;; counts from when the Pin's event went out, so that goes first.
        (beeper-test-wait-idle)
        (beeper-test-wait-idle beeper-fake--dedupe-seconds)
        (beeper-fake-clear-requests)
        (let (offered)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt table &rest _)
                       (setq offered (all-completions "" table))
                       "1 week")))
            (goto-char (point-min))
            (search-forward "[Change]")
            (push-button (1- (point))))
          (should (equal offered '("Off" "1 day" "1 week" "90 days"))))
        (beeper-test-wait
         (lambda () (string-search "Disappearing messages: 1 week [Change]\n"
                                   (buffer-string))))
        (should (equal (plist-get (car (beeper-test-writes)) :body)
                       '((messageExpirySeconds . 604800))))
        ;; Turning it off sends null.
        (beeper-test-wait-idle)
        (beeper-test-wait-idle beeper-fake--dedupe-seconds)
        (beeper-fake-clear-requests)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) "Off")))
          (call-interactively #'beeper-chat-set-disappearing-timer))
        (beeper-test-wait-message "Disappearing messages off")
        (beeper-test-wait
         (lambda () (string-search "Disappearing messages: off [Change]\n"
                                   (buffer-string))))
        (should (equal (plist-get (car (beeper-test-writes)) :body)
                       '((messageExpirySeconds . :null))))
        ;; `q' leaves.
        (should (eq (keymap-lookup beeper-info-mode-map "q") 'quit-window))))))

(ert-deftest beeper-info-test-info-description-and-unsupported-timer ()
  (beeper-info-test--with-fake
    (with-current-buffer (beeper-info-test--info "Emacs Guild")
      (should (string-search "Description:\n  A friendly Emacs community\n"
                             (buffer-string)))
      ;; Named as the account names it, not as the server names the chat's.
      (should (string-search "Network: Beeper\n" (buffer-string)))
      (goto-char (point-min))
      (search-forward "[Change]")
      (beeper-fake-clear-requests)
      (should-error (push-button (1- (point))) :type 'user-error)
      (beeper-test-no-writes))))

(ert-deftest beeper-info-test-info-redraws-and-goes ()
  (beeper-info-test--with-fake
    (let ((id (beeper-chat-id (beeper-info-test--chat "Irene Miller"))))
      (with-current-buffer (beeper-info-test--info "Irene Miller")
        (should (string-search "Type: direct chat\n" (buffer-string)))
        ;; A change from elsewhere arrives through the store.
        (beeper-fake-update-chat id '((title . "Irene M.") (isMuted . t)))
        (beeper-test-wait
         (lambda () (string-search "Muted: yes [Unmute]\n" (buffer-string))))
        (should (string-prefix-p "Irene M.\n" (buffer-string)))
        (should (equal (buffer-name) "*Beeper info: Irene M.*"))
        ;; Keys in the info buffer act on its chat.
        (call-interactively #'beeper-chat-toggle-mute)
        (beeper-test-wait
         (lambda () (string-search "Muted: no [Mute]\n" (buffer-string))))
        (beeper-store-remove-chat id)
        (should (string-search "no longer available" (buffer-string)))))))

;; The full participant list stays in the info buffer: a slow answer
;; must not overwrite a newer copy of the chat in the store.
(ert-deftest beeper-info-test-info-fetch-not-stored ()
  (beeper-info-test--with-fake
    (let* ((chat (beeper-info-test--chat "Irene Miller"))
           (id (beeper-chat-id chat))
           (before (beeper-chat-unread-count chat))
           buffer)
      (beeper-fake-delay 3600)
      (setq buffer (beeper-chat-info chat))
      ;; The fetch is out, its answer held back.
      (beeper-test-wait #'beeper-fake-requests)
      (beeper-fake-delay 0)
      (beeper-fake-receive id "A newer message")
      (beeper-test-wait
       (lambda () (> (beeper-chat-unread-count (beeper-store-chat id)) before)))
      ;; Now the older answer arrives.
      (beeper-test-run-fake-timers)
      (with-current-buffer buffer
        (beeper-test-wait (lambda () (not beeper-info--loading))))
      (beeper-test-wait-idle)
      (should (> (beeper-chat-unread-count (beeper-store-chat id)) before))
      (with-current-buffer buffer
        (should (= (length beeper-info--participants) 2))))))

;;;; Switching

(ert-deftest beeper-info-test-switch ()
  (beeper-info-test--with-fake
    (let* ((choices (beeper-info--switch-candidates))
           (chats (mapcar #'cdr choices))
           (unread (cl-count-if #'beeper-info--unread-p chats)))
      (should (= (length choices) (length (beeper-store-listed-chats))))
      (should (> unread 0))
      (should (cl-every #'beeper-info--unread-p (seq-take chats unread)))
      (should-not (cl-some #'beeper-info--unread-p (nthcdr unread chats)))
      (dolist (group (list (seq-take chats unread) (nthcdr unread chats)))
        (cl-loop for (a b) on group while b
                 do (should (>= (beeper-chat-last-activity a)
                                (beeper-chat-last-activity b)))))
      ;; Prompting and opening.
      (let (opened annotation offered)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (let ((md (completion-metadata "" table nil)))
                       (setq offered (all-completions "" table))
                       (setq annotation
                             (funcall (completion-metadata-get
                                       md 'annotation-function)
                                      (caar choices))))
                     (caar choices)))
                  ((symbol-function 'beeper-chat-open)
                   (lambda (id &rest _) (setq opened id))))
          (call-interactively #'beeper-chat-switch))
        (should (equal opened (beeper-chat-id (car chats))))
        (should (equal offered (mapcar #'car choices)))
        (should (string-search (beeper-network-chat-network (car chats))
                               annotation))
        ;; The date tells apart chats offered under names alike.
        (should (string-search (format-time-string
                                "%Y-%m-%d" (beeper-chat-last-activity (car chats)))
                               annotation))
        (should (string-search "unread" annotation))))))

(ert-deftest beeper-info-test-switch-not-a-member ()
  "A merged chat's member, though stored, is not offered; its merged chat is."
  (beeper-info-test--with-fake
    (pcase-let* ((`(,merged . ,member) (beeper-test-live-member "Sophie Morgan"))
                 (choices (beeper-info--switch-candidates))
                 (ids (mapcar (lambda (cell) (beeper-chat-id (cdr cell))) choices)))
      (should (beeper-store-chat member))
      (should-not (member member ids))
      (should (member merged ids))
      ;; Alone with its title, the merged chat needs no network beside it.
      (should (equal (car (rassoc (beeper-store-chat merged) choices))
                     "Sophie Morgan")))))

(ert-deftest beeper-info-test-switch-duplicate-titles ()
  (beeper-info-test--with-fake
    (beeper-fake-update-chat (beeper-chat-id (beeper-info-test--chat "Benji"))
                             '((title . "Irene Miller")))
    (beeper-test-wait
     (lambda () (= 2 (cl-count "Irene Miller" (beeper-store-chats)
                               :key #'beeper-chat-title :test #'equal))))
    (let ((names (mapcar #'car (beeper-info--switch-candidates))))
      (should (member "Irene Miller (WhatsApp)" names))
      (should (member "Irene Miller (Signal)" names))
      (should-not (member "Irene Miller" names))
      (should (= (length names) (length (delete-dups (copy-sequence names))))))))

;;;; Starting a chat

(defun beeper-info-test--account (network)
  "Return the ID of the account on NETWORK."
  (beeper-account-id (cl-find network (beeper-store-accounts)
                              :key #'beeper-account-network :test #'equal)))

(defmacro beeper-info-test--answering (account contact &rest body)
  "Run BODY answering the account prompt with ACCOUNT and the contact with CONTACT.
`opened' is bound to the chat IDs `beeper-chat-open' was called with,
`queries' to the search texts read."
  (declare (indent 2) (debug t))
  `(let ((opened nil) (queries nil))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt table &rest _)
                  (if (equal prompt "Account: ")
                      (car (rassoc ,account table))
                    ,contact)))
               ((symbol-function 'read-string)
                (lambda (&rest _) (car (push "Olive" queries))))
               ((symbol-function 'beeper-chat-open)
                (lambda (id &rest _) (push id opened))))
       ,@body)))

(ert-deftest beeper-info-test-start-chat ()
  (beeper-info-test--with-fake
    (let ((account (beeper-info-test--account "WhatsApp")))
      (beeper-info-test--answering account "Olive Turner (+15550100250)"
        (call-interactively #'beeper-start-chat)
        (beeper-test-wait (lambda () opened))
        (let* ((id (car opened))
               (requests (mapcar (lambda (r) (list (plist-get r :method)
                                                   (plist-get r :path)))
                                 (beeper-fake-requests)))
               (start (cl-find "/v1/chats/start" (beeper-fake-requests)
                               :key (lambda (r) (plist-get r :path))
                               :test #'equal)))
          (should (equal queries '("Olive")))
          (should (member (list "GET" (format "/v1/accounts/%s/contacts" account))
                          requests))
          (should (equal (alist-get 'accountID (plist-get start :body)) account))
          (should (equal (alist-get 'id (alist-get 'user (plist-get start :body)))
                         "@whatsapp_15550100250:local-whatsapp.localhost"))
          (should (member (list "GET" (concat "/v1/chats/" id)) requests))
          (should (equal (beeper-chat-title (beeper-store-chat id)) "Olive Turner"))
          (should (member "Started a chat with Olive Turner"
                          beeper-test-messages)))))))

(ert-deftest beeper-info-test-start-chat-cannot-message ()
  (beeper-info-test--with-fake
    (let ((account (beeper-info-test--account "WhatsApp")))
      (push '((id . "@whatsapp_15550100299:local-whatsapp.localhost")
              (fullName . "Otto Blocked") (phoneNumber . "+15550100299")
              (cannotMessage . t))
            (cdr (assoc account beeper-fake--contacts)))
      (beeper-info-test--answering account "Otto Blocked (+15550100299)"
        (beeper-start-chat account "Otto")
        (beeper-test-wait-message "Otto Blocked cannot be messaged from this account")
        (beeper-test-wait-idle)
        (should-not opened)
        (should-not (beeper-test-writes))))))

(ert-deftest beeper-info-test-start-chat-no-match ()
  (beeper-info-test--with-fake
    (let ((account (beeper-info-test--account "WhatsApp")))
      (beeper-info-test--answering account nil
        (beeper-start-chat account "zzzz")
        (beeper-test-wait-message "No contacts match \"zzzz\"")
        (should-not opened)))))

(ert-deftest beeper-info-test-start-chat-nothing-chosen ()
  (beeper-info-test--with-fake
    (let ((account (beeper-info-test--account "WhatsApp")))
      ;; An empty answer to the account prompt.
      (beeper-info-test--answering "no-such-account" nil
        (should-error (call-interactively #'beeper-start-chat) :type 'user-error)
        (should-not queries))
      (beeper-test-wait-idle)
      (should-not (beeper-fake-requests))
      ;; An empty answer to the contact prompt.
      (beeper-info-test--answering account ""
        (beeper-info--choose-contact
         account "Olive"
         (list (beeper-api--user '((id . "@x:beeper.local") (fullName . "X")))))
        (should (member "No contact chosen" beeper-test-messages))
        (should-not opened))
      (beeper-test-no-writes))))

(ert-deftest beeper-info-test-start-chat-same-phone ()
  "Contacts found twice under one phone number are offered once, the first kept."
  (let (offered chosen)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (setq offered (all-completions "" table))
                 (car offered)))
              ((symbol-function 'beeper-info--start)
               (lambda (_account user) (setq chosen user))))
      (beeper-info--choose-contact
       "whatsapp" "Mason"
       (mapcar #'beeper-api--user
               '(((id . "lid-1") (fullName . "Mason") (phoneNumber . "+15550100481"))
                 ((id . "@ghost:local-whatsapp.localhost") (fullName . "Mason")
                  (phoneNumber . "+15550100481"))
                 ((id . "@a:beeper.local") (fullName . "Anon"))
                 ((id . "@b:beeper.local") (fullName . "Anon"))))))
    (should (equal offered '("Mason (+15550100481)" "Anon" "Anon <2>")))
    (should (equal (beeper-user-id chosen) "lid-1"))))

;;;; Merging, editing and unmerging

(ert-deftest beeper-info-test-merge-buttons ()
  "A merged chat's info has its managing buttons; a direct chat's offers merging."
  (beeper-info-test--with-fake
    (with-current-buffer (beeper-info-test--merged-info "Sophie Morgan")
      (should (string-search
               "Low priority: no [Make low priority]\n\
Manage: [Rename] [Edit members] [Set default member] [Unmerge]\n"
               (buffer-string)))
      (should-not (string-search "Merged:" (buffer-string)))
      (goto-char (point-min))
      (search-forward "[Unmerge]")
      (beeper-test-with-prompts
        (setq beeper-test-answers (list (cons "\\`Unmerge Sophie Morgan" nil)))
        (push-button (1- (point)))
        (should (member "Not unmerged" beeper-test-messages)))
      ;; A member's own info offers no merging: it is merged already.
      (goto-char (point-min))
      (search-forward "Sophie Morgan, ")
      (backward-char)
      (let ((member (car (beeper-chat-merged-ids (beeper-store-chat beeper-info--id)))))
        (push-button)
        (with-current-buffer (beeper-info--buffer member)
          (beeper-test-wait (lambda () (not beeper-info--loading)))
          (should-not (string-search "Merged:" (buffer-string)))
          (should-not (string-search "Manage:" (buffer-string))))))
    (with-current-buffer (beeper-info-test--info "Household 👨‍👩‍👧")
      (should-not (string-search "Merged:" (buffer-string))))
    (with-current-buffer (beeper-info-test--info "Tobias Barker")
      (should (string-search "Merged: no [Merge with…]\n" (buffer-string)))
      (goto-char (point-min))
      (search-forward "[Merge with…]")
      (beeper-test-with-prompts
        (setq beeper-test-answers (list (cons "\\`Merge" #'identity)))
        (should-error (push-button (1- (point))) :type 'user-error)
        (should (equal (cdr (car beeper-test-prompts))
                       '("Merge chats (separate chats with \";\"): "
                         "Tobias Barker; ")))))
    (beeper-test-no-writes)))

(provide 'beeper-info-test)

;;; beeper-info-test.el ends here
