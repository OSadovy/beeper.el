;;; beeper-report-test.el --- How actions report their outcome  -*- lexical-binding: t; -*-

;;; Commentary:

;; `beeper-report' and the commands that report through it, against
;; test/beeper-fake.el.  A function on `beeper-report-functions'
;; records each report and handles it, so its text must not reach the
;; echo area.  Without one, the text is shown as before: the other
;; test files check those texts in `beeper-test-messages'.
;;
;; Left untested: `download' done, which nothing reports, and the
;; failures of most actions, which reach `beeper-report' through the
;; same error callbacks `beeper-report-test-message-failure' checks.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-store)
(require 'beeper-info)
(require 'beeper-merge)
(require 'beeper-accounts)
(require 'beeper-search)
(require 'beeper-chat-test)
(require 'beeper-setup-test)
(require 'beeper-accounts-test)
(require 'beeper-info-test)
(require 'beeper-merge-test)
(require 'beeper-input-test)
(require 'beeper-patch-features-test)
(require 'beeper-test-helpers)

(defun beeper-report-test--find (action status)
  "Return the newest report of ACTION with STATUS, or nil."
  (cl-find-if (lambda (r) (and (eq (car r) action) (eq (cadr r) status)))
              beeper-test-reports))

(defun beeper-report-test--wait (action status)
  "Wait for a report of ACTION with STATUS and return it.
Its text, if any, must not have been shown."
  (beeper-test-wait (lambda () (beeper-report-test--find action status)))
  (let ((report (beeper-report-test--find action status)))
    (when (nth 2 report)
      (should-not (member (nth 2 report) beeper-test-messages)))
    report))

(defun beeper-report-test--prop (report prop)
  "Return PROP of REPORT."
  (plist-get (nthcdr 3 report) prop))

(defun beeper-report-test--chat-of (report)
  "Return the ID of REPORT's chat, or nil."
  (let ((chat (beeper-report-test--prop report :chat)))
    (and chat (beeper-chat-id chat))))

(defun beeper-report-test--titled (title)
  "Return the ID of the listed chat called TITLE."
  (beeper-chat-id (beeper-info-test--chat title)))

(defun beeper-report-test--has (report prop)
  "Return non-nil if REPORT carries PROP, whatever its value."
  (plist-member (nthcdr 3 report) prop))

(defun beeper-report-test--expect (action status text &rest props)
  "Wait for a report of ACTION with STATUS and check it; return it.
TEXT is its text, or :any.  PROPS are properties it carries with these
values: a chat may be given by its ID, and a record must be the one
reported."
  (let ((report (beeper-report-test--wait action status)))
    (unless (eq text :any)
      (should (equal (nth 2 report) text)))
    (cl-loop for (prop value) on props by #'cddr
             for got = (beeper-report-test--prop report prop)
             do (should (beeper-report-test--has report prop))
             (cond ((and (stringp value) (beeper-chat-p got))
                    (should (equal (beeper-chat-id got) value)))
                   ((recordp value) (should (eq got value)))
                   (t (should (equal got value)))))
    report))

(defmacro beeper-report-test--with-fake (args &rest body)
  "Run BODY against a fresh fake server, started with ARGS, recording reports."
  (declare (indent 1) (debug t))
  `(beeper-test-with-fake ,args
     (beeper-test-recording-reports
       ,@body)))

(defmacro beeper-report-test--with-messages (&rest body)
  "Run BODY with the messages shown recorded in `beeper-test-messages'."
  (declare (indent 0) (debug t))
  `(let ((beeper-test-messages nil))
     (cl-letf (((symbol-function 'message) #'beeper-test--message))
       ,@body)))

(defmacro beeper-report-test--login (answers &rest body)
  "Run BODY on a fake server with ANSWERS to its questions, recording reports."
  (declare (indent 1) (debug t))
  `(beeper-accounts-test--with-fake
     (beeper-test-recording-reports
       (setq beeper-test-answers ,answers)
       ,@body)))

;;;; The reporter

(ert-deftest beeper-report-test-echo-area-without-a-handler ()
  (let ((beeper-report-functions nil))
    (beeper-report-test--with-messages
      (beeper-report 'copy 'done "Copied 100% of it")
      (should (equal beeper-test-messages '("Copied 100% of it")))
      ;; No text, nothing shown.
      (should-not (beeper-report 'send 'done nil))
      (should (equal beeper-test-messages '("Copied 100% of it"))))))

(ert-deftest beeper-report-test-closed-connection-silent ()
  "A failure whose connection closed first is not reported at all.
The server may have done what was asked."
  (let* ((seen nil)
         (beeper-report-functions (list (lambda (&rest args) (push args seen)))))
    (beeper-report-test--with-messages
      (beeper-report 'save-draft 'failed "Beeper: draft not saved"
                     :error (beeper-api--closed-error))
      (should-not seen)
      (should-not beeper-test-messages))))

(ert-deftest beeper-report-test-handlers ()
  (let ((seen nil))
    (beeper-report-test--with-messages
      ;; A function that declines leaves the text to the echo area.
      (let ((beeper-report-functions
             (list (lambda (&rest args) (push args seen) nil))))
        (beeper-report 'delete 'failed "Could not delete" :chat 'c :error 'e)
        (should (equal seen '((delete failed "Could not delete"
                                      (:chat c :error e)))))
        (should (equal beeper-test-messages '("Could not delete"))))
      ;; One that handles it stops the rest, and the echo area.
      (setq seen nil beeper-test-messages nil)
      (let ((beeper-report-functions
             (list (lambda (action &rest _) (push action seen) t)
                   (lambda (&rest _) (push 'second seen) t))))
        (should (beeper-report 'pin 'done "Pinned" :value t))
        (should (equal seen '(pin)))
        (should-not beeper-test-messages)))))

;;;; Messages

(ert-deftest beeper-report-test-message-actions ()
  (beeper-report-test--with-fake ()
    ;; Viber: own message 4456, someone else's 4455.
    (let ((own (beeper-test-fake-msg "4456"))
          (other (beeper-test-fake-msg "4455")))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
        (beeper-msg-delete (list own)))
      (beeper-report-test--expect 'delete 'cancelled "Not deleted"
                                  :message (list own))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
        (beeper-msg-delete (list own)))
      (beeper-report-test--expect 'delete 'done "Deleted"
                                  :message own :chat (beeper-msg-chat-id own))
      (beeper-msg-react (list other) "👍")
      (beeper-report-test--expect 'react 'done "Reacted 👍" :reaction "👍")
      (with-temp-buffer
        (beeper-msg-copy-text (list other)))
      (beeper-report-test--expect 'copy 'done "Copied 1 message" :what 'message)
      (beeper-msg-forward (list other) (beeper-msg-chat-id own))
      (should (beeper-report-test--wait 'forward 'done)))))

(ert-deftest beeper-report-test-message-failure ()
  (beeper-report-test--with-fake ()
    (beeper-fake-fail "DELETE" "/messages/4456\\'" 400 "DELETE_NOT_ALLOWED"
                      "Refused by the network")
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
      (beeper-msg-delete (list (beeper-test-fake-msg "4456"))))
    (should (beeper-api-error-p
             (beeper-report-test--prop
              (beeper-report-test--expect
               'delete 'failed "Beeper: could not delete: Refused by the network (400)")
              :error)))))

;; Unreacting is reacting with a key already given: Discord's 4483
;; carries the user's own 🦀.
(ert-deftest beeper-report-test-unreact ()
  (beeper-report-test--with-fake ()
    (let ((msg (beeper-test-fake-msg "4483")))
      (beeper-msg-react (list msg) "🦀")
      (beeper-report-test--expect 'unreact 'done "Removed 🦀"
                                  :reaction "🦀" :message msg
                                  :chat (beeper-msg-chat-id msg)))))

(ert-deftest beeper-report-test-save-and-download ()
  (let* ((dir (make-temp-file "beeper-report-test" t))
         (src (expand-file-name "blob" dir))
         (file (expand-file-name "saved.pdf" dir))
         (att (beeper-attachment--make :type "file" :file-name "plan.pdf"
                                       :src-url (concat "file://" src)))
         (remote (beeper-attachment--make :type "file" :file-name "far.pdf"
                                          :src-url "mxc://beeper.local/far")))
    (unwind-protect
        (beeper-test-recording-reports
          (with-temp-file src (insert "pdf"))
          (beeper-msg-save-attachment att file)
          (let ((report (beeper-report-test--find 'save 'done)))
            (should (equal (nth 2 report) (format "Saved %s" file)))
            (should (eq (beeper-report-test--prop report :attachment) att))
            (should (equal (beeper-report-test--prop report :file) file)))
          (should (file-exists-p file))
          ;; Copying hands the function a file named as the attachment.
          (let ((copied nil))
            (let ((beeper-msg-copy-attachment-function
                   (lambda (f) (setq copied f))))
              (beeper-msg-copy-attachment att))
            (should (equal (file-name-nondirectory copied) "plan.pdf"))
            (beeper-report-test--expect 'copy 'done "Copied plan.pdf"
                                        :what 'attachment :attachment att
                                        :file copied))
          (cl-letf (((symbol-function 'beeper-api-resolve-asset)
                     (cl-function
                      (lambda (_url &key else &allow-other-keys)
                        (funcall else (beeper-api-error--make
                                       :kind 'network :message "offline"))))))
            (beeper-msg-save-attachment remote (expand-file-name "far.pdf" dir)))
          (let ((report (beeper-report-test--find 'download 'failed)))
            (should (string-prefix-p "Could not download " (nth 2 report)))
            (should (eq (beeper-report-test--prop report :attachment) remote))
            (should (beeper-api-error-p (beeper-report-test--prop report :error)))))
      (delete-directory dir t))))

(ert-deftest beeper-report-test-vote ()
  (beeper-chat-test--with-fake t
    (with-current-buffer (beeper-patch-features-test--open-poll "Household 👨‍👩‍👧")
      (beeper-test-recording-reports
        (let ((msg (beeper-msg-at-point)))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (&rest _) "Pizza 🍕")))
            (beeper-msg-poll-vote))
          (beeper-report-test--expect 'vote 'done "Voted for Pizza 🍕"
                                      :answers '("opt-pizza") :message msg
                                      :chat (beeper-msg-chat-id msg)))))))

;;;; The input area

(ert-deftest beeper-report-test-send ()
  (beeper-chat-test--in-big-chat (id)
    (let ((beeper-input-save-draft nil))
      (beeper-test-recording-reports
        (let ((chat (beeper-chat-buffer-chat)))
          (goto-char (point-max))
          (insert "Hello")
          (let ((beeper-connection-state 'reconnecting))
            (beeper-input-send))
          (beeper-report-test--expect 'send 'refused "Not connected; not sent")
          (beeper-input-send)
          (beeper-report-test--expect 'send 'done nil :chat chat)
          ;; A failure.
          (beeper-fake-fail "POST" "/messages\\'" 500)
          (goto-char (point-max))
          (insert "Will fail")
          (beeper-input-send)
          (should (string-prefix-p "Beeper: not sent: "
                                   (nth 2 (beeper-report-test--wait 'send 'failed)))))))))

(ert-deftest beeper-report-test-edit ()
  (beeper-test-with-fake ()
    (let* ((beeper-input-save-draft nil)
           (id (beeper-msg-chat-id (beeper-test-fake-msg "4456"))))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-test-recording-reports
          (let ((msg (ewoc-data (gethash "4456" beeper-chat--nodes))))
            (beeper-input-start-edit msg)
            (beeper-input--set-text "Edited")
            (beeper-input-send)
            (beeper-report-test--expect 'edit 'done nil :message msg :chat id)))))))

(ert-deftest beeper-report-test-send-through ()
  (beeper-input-test--with-merged "Sophie Morgan" nil
    (beeper-test-recording-reports
      (beeper-input-pick-target wa)
      (should (string-prefix-p
               "Sending through "
               (nth 2 (beeper-report-test--expect
                       'send-through 'done :any
                       :member wa :chat (beeper-chat-id merged))))))))

;; A send refused for the account's state, an upload that failed, and
;; a failed message sent again or removed.
(ert-deftest beeper-report-test-send-account-down ()
  (beeper-input-test--with-chat t
    (beeper-test-recording-reports
      (let* ((chat (beeper-chat-buffer-chat))
             (account-id (beeper-chat-account-id chat))
             (network (beeper-account-network
                       (beeper-store-account account-id))))
        (beeper-fake-set-account-status account-id "disconnected")
        (beeper-test-wait
         (lambda () (beeper-store-account-note
                     (beeper-store-account account-id))))
        (beeper-input-test--type "Not now")
        (beeper-input-send)
        (beeper-report-test--expect 'send 'refused
                                    (format "Not sent: %s disconnected" network)
                                    :chat chat)))))

(ert-deftest beeper-report-test-upload-failed-and-retried ()
  (beeper-input-test--with-chat nil
    (beeper-test-recording-reports
      (let ((file (make-temp-file "beeper-report-test-" nil ".png" "png")))
        (unwind-protect
            (progn
              (beeper-fake-fail "POST" "/v1/assets/upload\\'" 500)
              (beeper-input-attach-file file)
              (beeper-input-test--type "Lost upload")
              (beeper-input-send)
              (let ((report (beeper-report-test--expect 'send 'failed :any
                                                        :file file)))
                (should (string-match-p
                         "\\`Beeper: not sent: .*  RET on its .* sends it again\\'"
                         (nth 2 report)))
                (should (beeper-api-error-p
                         (beeper-report-test--prop report :error))))
              (beeper-chat--flush)
              (let ((msg (ewoc-data (beeper-input-test--outgoing-node
                                     "Lost upload"))))
                (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
                  (funcall beeper-msg-retry-function msg))
                (beeper-report-test--expect 'send 'cancelled :any :message msg)
                (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                  (funcall beeper-msg-retry-function msg))
                (beeper-report-test--expect 'send 'done :any
                                            :message msg :chat beeper-chat--id)))
          (delete-file file))))))

(ert-deftest beeper-report-test-unsent-removed ()
  (beeper-input-test--with-chat nil
    (beeper-fake-send-outcome 'lost)
    (beeper-input-test--type "Remove me")
    (beeper-input-send)
    (beeper-test-wait (lambda () (beeper-input-test--outgoing-node "Remove me")))
    (beeper-test-reconnect)
    (beeper-test-wait
     (lambda () (cl-some #'beeper-store-outgoing-failed-p
                         (beeper-store-outgoing beeper-chat--id))))
    (beeper-chat--flush)
    (beeper-test-recording-reports
      (let ((msg (ewoc-data (beeper-input-test--outgoing-node "Remove me"))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
          (beeper-msg-delete msg))
        (beeper-report-test--expect 'delete 'cancelled "Not removed"
                                    :message (list msg))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (beeper-msg-delete msg))
        (beeper-report-test--expect 'delete 'done "Removed"
                                    :chat beeper-chat--id)))))

;;;; The chat buffer

(ert-deftest beeper-report-test-mark-read ()
  (beeper-chat-test--with-fake nil
    (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
              ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
      (let ((beeper-chat-auto-mark-read t)
            (beeper-chat--read-delay 3600)
            (id (beeper-chat-test--big-chat)))
        (with-current-buffer (beeper-chat-test--open id)
          (beeper-test-recording-reports
            (beeper-test-run-timer beeper-chat--read-timer)
            (should (beeper-report-test--prop
                     (beeper-report-test--expect 'mark-read 'done nil :chat id)
                     :automatic))
            (setq beeper-test-reports nil)
            (beeper-chat-mark-read)
            (beeper-report-test--expect 'mark-read 'done nil :automatic nil)))))))

(ert-deftest beeper-report-test-load-and-jump ()
  (beeper-chat-test--in-big-chat (id)
    (beeper-test-recording-reports
      (let ((before (hash-table-count beeper-chat--nodes)))
        (beeper-chat-load-older)
        (let ((report (beeper-report-test--expect 'load-older 'done nil)))
          (should (= (beeper-report-test--prop report :count)
                     (- (hash-table-count beeper-chat--nodes) before)))
          (should (> (beeper-report-test--prop report :count) 0))))
      ;; A jump to a message already loaded moves at once.
      (goto-char (point-min))
      (beeper-chat-goto-first-unread)
      (should (equal (beeper-msg-id (beeper-report-test--prop
                                     (beeper-report-test--expect 'jump 'done nil)
                                     :message))
                     "4436"))
      (setq beeper-test-reports nil)
      (beeper-chat-goto-last-message)
      (should (eq (beeper-report-test--prop
                   (beeper-report-test--wait 'jump 'done) :message)
                  (ewoc-data (ewoc-nth beeper-chat--ewoc -1))))
      ;; At the live end, nothing more, and point stays on the
      ;; last message rather than going into the input.
      (let ((pos (point)))
        (beeper-chat-next-message)
        (beeper-report-test--expect 'move 'none "No more messages")
        (should (= (point) pos))
        (should (< (point) beeper-chat--input-start))))))

(ert-deftest beeper-report-test-load-failures ()
  (beeper-chat-test--in-big-chat (id)
    (beeper-test-recording-reports
      (beeper-fake-fail "GET" "/messages\\'" 500 nil "Offline")
      (beeper-chat-load-older)
      (should (string-prefix-p
               "Beeper: loading messages failed: "
               (nth 2 (beeper-report-test--wait 'load-older 'failed))))
      (beeper-fake-fail "GET" "/messages\\'" 500 nil "Offline")
      (beeper-chat--merge-newest)
      (should (string-prefix-p
               "Beeper: loading new messages failed: "
               (nth 2 (beeper-report-test--wait 'load 'failed))))
      (beeper-fake-fail "GET" "/v1/messages/search\\'" 500 nil "Offline")
      (beeper-chat-goto-date (format-time-string "%F"))
      (should (string-prefix-p
               "Beeper: searching by date failed: "
               (nth 2 (beeper-report-test--wait 'jump 'failed)))))))

;; A live message held while the page came is inserted with it, but is
;; not one the page added.
(ert-deftest beeper-report-test-load-newer-count-without-held ()
  (beeper-chat-test--in-big-chat
      (id :patched t
          :at (let ((all (beeper-chat-test--fake-ids id)))
                (nth (- (length all) 25) all)))
    (beeper-test-recording-reports
      (let ((before (hash-table-count beeper-chat--nodes)))
        (beeper-fake-delay 3600)
        (beeper-fake-clear-requests)
        (beeper-chat-load-newer)
        (beeper-test-wait
         (lambda () (cl-some #'beeper-chat-test--after-request-p
                             (beeper-fake-requests))))
        (let ((msg-id (alist-get 'id (beeper-fake-receive id "Held back"))))
          (beeper-test-wait
           (lambda () (cl-find msg-id beeper-chat--held
                               :key (lambda (held) (beeper-msg-id (car held)))
                               :test #'equal)))
          (beeper-fake-delay 0)
          (beeper-test-run-fake-timers)
          (let ((report (beeper-report-test--wait 'load-newer 'done)))
            (should (gethash msg-id beeper-chat--nodes))
            (should (> (beeper-report-test--prop report :count) 0))
            (should (= (beeper-report-test--prop report :count)
                       (- (hash-table-count beeper-chat--nodes)
                          before 1)))))))))

;; The network has not sent the oldest messages yet: `<' and `M-g <'
;; find none.
(ert-deftest beeper-report-test-older-pending ()
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-test--big-chat)))
      (beeper-chat-test--fully-paginated id nil)
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-test-recording-reports
          (while (not beeper-chat--backfill-p)
            (beeper-chat-load-older)
            (beeper-chat-test--wait-loaded))
          (beeper-report-test--expect
           'load-older 'none "Older messages not received yet; ask again later"
           :chat id)
          ;; The page that found nothing is not also reported done.
          (should (eq (cadr (cl-find 'load-older beeper-test-reports
                                     :key #'car))
                      'none))
          ;; The first press goes to the oldest loaded; the next asks.
          (goto-char (point-max))
          (beeper-chat-goto-first-message)
          (should (beeper-report-test--find 'jump 'done))
          (setq beeper-test-reports nil)
          (beeper-chat-goto-first-message)
          (beeper-report-test--expect
           'jump 'none "Older messages not received yet; ask again later"))))))

;;;; Chat settings and merged chats

(ert-deftest beeper-report-test-chat-settings ()
  "Each switch reports the state asked for, both ways; so does marking unread."
  (beeper-report-test--with-fake ()
    (let ((id (beeper-report-test--titled "Irene Miller")))
      (pcase-dolist (`(,command ,action ,accessor)
                     '((beeper-chat-toggle-pin pin beeper-chat-pinned-p)
                       (beeper-chat-toggle-mute mute beeper-chat-muted-p)
                       (beeper-chat-toggle-archive archive beeper-chat-archived-p)
                       (beeper-chat-toggle-low-priority
                        low-priority beeper-chat-low-priority-p)))
        (dolist (value '(t nil))
          (setq beeper-test-reports nil)
          (funcall command (beeper-store-chat id))
          (beeper-report-test--expect action 'done :any :value value :chat id)
          (beeper-test-wait
           (lambda () (eq (and (funcall accessor (beeper-store-chat id)) t)
                          value)))))
      (beeper-chat-mark-unread (beeper-store-chat id))
      (beeper-report-test--expect 'mark-unread 'done "Marked unread" :chat id))))

(ert-deftest beeper-report-test-merged-rename-unchanged ()
  (beeper-report-test--with-fake (:patched t)
    (let ((chat (cl-find-if #'beeper-chat-merged-p (beeper-store-listed-chats))))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (_prompt initial &rest _) initial)))
        (beeper-chat-rename chat))
      (beeper-report-test--expect 'rename 'none "Name not changed" :chat chat))))

(ert-deftest beeper-report-test-disappearing-timer ()
  (beeper-report-test--with-fake ()
    (let ((id (beeper-report-test--titled "Design team 🎨")))
      (beeper-chat-set-disappearing-timer (beeper-store-chat id) 604800)
      (beeper-report-test--expect 'disappearing-timer 'done
                                  "Disappearing messages: 1 week"
                                  :seconds 604800 :chat id)
      (setq beeper-test-reports nil)
      (beeper-chat-set-disappearing-timer (beeper-store-chat id) nil)
      (beeper-report-test--expect 'disappearing-timer 'done
                                  "Disappearing messages off" :seconds nil))))

(ert-deftest beeper-report-test-requests-and-deleting ()
  (beeper-report-test--with-fake (:patched t)
    (let ((whatsapp (beeper-report-test--titled "+1 555-0134"))
          (discord (beeper-report-test--titled "nightowl"))
          (tobias (beeper-report-test--titled "Tobias Barker")))
      (beeper-patch-features-test--answering t
        (beeper-chat-accept-request (beeper-store-chat whatsapp))
        (beeper-chat-decline-request (beeper-store-chat discord))
        (beeper-chat-delete (beeper-store-chat tobias)))
      (beeper-report-test--expect 'accept-request 'done "Request accepted"
                                  :chat whatsapp)
      (beeper-report-test--expect 'decline-request 'done "Request declined"
                                  :chat discord)
      (beeper-report-test--expect 'delete-chat 'done "Deleted Tobias Barker"
                                  :left nil :chat tobias))))

(ert-deftest beeper-report-test-start-chat ()
  "A new chat is started; one with the contact already is opened."
  (beeper-info-test--with-fake
    (beeper-test-recording-reports
      (let ((account (beeper-info-test--account "WhatsApp"))
            (irene (beeper-report-test--titled "Irene Miller")))
        (beeper-info-test--answering account "Olive Turner (+15550100250)"
          (beeper-start-chat account "Olive")
          (let ((report (beeper-report-test--expect
                         'start-chat 'done "Started a chat with Olive Turner"
                         :existing nil)))
            (should (equal (beeper-report-test--chat-of report) (car opened)))))
        (setq beeper-test-reports nil)
        (beeper-info-test--answering account "Irene Miller (+15550100204)"
          (beeper-start-chat account "Irene")
          (should (beeper-report-test--prop
                   (beeper-report-test--expect
                    'start-chat 'done "Opened your chat with Irene Miller"
                    :chat irene)
                   :existing))
          (should (equal opened (list irene))))))))

(ert-deftest beeper-report-test-merged-chats ()
  "Changing members and the default member, merging and unmerging."
  (beeper-merge-test--with-patched
    (beeper-test-recording-reports
      (let* ((sophie (beeper-report-test--titled "Sophie Morgan"))
             (wa (car (beeper-chat-merged-ids (beeper-store-chat sophie))))
             (evelyn (beeper-report-test--titled "Evelyn Turner"))
             (tobias (beeper-report-test--titled "Tobias Barker"))
             (katherine (beeper-report-test--titled "Katherine Lowe")))
        (beeper-test-with-prompts
          (setq beeper-test-answers
                (list (cons "\\`Members" "Sophie Morgan (WhatsApp)")
                      (cons "\\`Default member"
                            "Evelyn Turner, WhatsApp • +1 555-010-0100")
                      (cons "\\`Merge" (beeper-merge-test--add "Katherine Lowe"))
                      (cons "\\`Name" #'identity)
                      (cons "\\`Unmerge" t)))
          (beeper-chat-edit-members (beeper-store-chat sophie))
          (should (equal (mapcar #'beeper-chat-id
                                 (beeper-report-test--prop
                                  (beeper-report-test--expect
                                   'edit-members 'done
                                   "Members of Sophie Morgan changed" :chat sophie)
                                  :members))
                         (list wa)))
          (let ((first (car (beeper-chat-merged-ids (beeper-store-chat evelyn)))))
            (beeper-chat-set-default-member (beeper-store-chat evelyn))
            (should (string-prefix-p
                     "Default member: "
                     (nth 2 (beeper-report-test--expect 'set-default-member 'done
                                                        :any :member first
                                                        :chat evelyn)))))
          (beeper-chat-merge (beeper-store-chat tobias))
          (should (equal (mapcar #'beeper-chat-id
                                 (beeper-report-test--prop
                                  (beeper-report-test--expect
                                   'merge 'done "Merged 2 chats into Tobias Barker")
                                  :members))
                         (list tobias katherine)))
          (beeper-chat-unmerge (beeper-store-chat sophie))
          (beeper-report-test--expect 'unmerge 'done "Unmerged Sophie Morgan"
                                      :chat sophie))))))

;;;; Accounts and the chat list

(ert-deftest beeper-report-test-account-remove-declined ()
  (beeper-report-test--with-fake
      (:ready (and (beeper-test-ready-p) (beeper-store-accounts)))
    (let ((account (cl-find "Viber" (beeper-store-accounts)
                            :key #'beeper-account-network :test #'equal)))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
        (beeper-accounts--do-remove account "current-device"))
      (should (string-suffix-p
               "not removed"
               (nth 2 (beeper-report-test--expect 'remove-account 'cancelled :any
                                                  :account account)))))))

(ert-deftest beeper-report-test-chat-list-end ()
  (beeper-test-with-fake ()
    (with-current-buffer (beeper-root-buffer)
      (beeper-root--flush)
      (beeper-test-recording-reports
        (beeper-root-last-chat)
        (beeper-root-next-chat)
        (beeper-report-test--expect 'move 'none "No more chats")))))

;; The search is reported once its results are drawn, with the counts
;; their first line shows.
(ert-deftest beeper-report-test-chat-list-search ()
  (beeper-test-with-fake ()
    (with-current-buffer (beeper-root-buffer)
      (beeper-test-recording-reports
        (beeper-search "book")
        (let ((report (beeper-report-test--expect 'search 'done nil
                                                  :text "book" :accounts nil)))
          (with-current-buffer beeper-search--buffer-name
            (should (equal (beeper-report-test--prop report :counts)
                           (beeper-search--answer-counts beeper-search--unified)))
            (should (string-match-p
                     (apply #'format "\\`Search: book · All accounts \
(%d chats?, %d groups?, %d messages?)\\'"
                            (beeper-report-test--prop report :counts))
                     (car (split-string (buffer-string) "\n"))))))
        (beeper-fake-fail "GET" "\\`/v1/search\\'" 500)
        (beeper-search "harbor")
        (should (beeper-api-error-p
                 (beeper-report-test--prop
                  (beeper-report-test--expect 'search 'failed :any
                                              :text "harbor" :counts nil)
                  :error)))))))

(ert-deftest beeper-report-test-message-search ()
  (beeper-test-with-fake ()
    (let ((design (beeper-chat-id
                   (seq-find (lambda (c) (string-prefix-p "Design team"
                                                          (beeper-chat-title c)))
                             (beeper-store-listed-chats)))))
      (with-current-buffer (beeper-search--messages-show
                            `(:chat ,design :chat-only t))
        (beeper-test-recording-reports
          (beeper-search-rerun)
          (let ((report (beeper-report-test--expect 'search-messages 'done nil
                                                    :count 20 :added 20)))
            (should (beeper-report-test--prop report :more))
            ;; The first result, where point is.
            (should (eq (beeper-report-test--prop report :message)
                        (get-text-property (point) 'beeper-msg)))))
        (beeper-test-recording-reports
          ;; Point waiting at the end goes to the page's first result.
          (goto-char (point-max))
          (beeper-search-load-more)
          (should (eq (beeper-report-test--prop
                       (beeper-report-test--expect 'search-messages 'done :any
                                                   :count 40 :added 20)
                       :message)
                      (get-text-property (point) 'beeper-msg))))
        (beeper-test-recording-reports
          (beeper-fake-fail "GET" "\\`/v1/messages/search\\'" 500)
          (beeper-search-rerun)
          (should (beeper-api-error-p
                   (beeper-report-test--prop
                    (beeper-report-test--expect 'search-messages 'failed :any
                                                :count 0 :message nil)
                    :error))))))))

;;;; Signing in and logging in

(defun beeper-report-test--texts (action status)
  "Return the texts of the reports of ACTION with STATUS, oldest first."
  (nreverse (mapcar #'caddr (cl-remove-if-not
                             (lambda (r) (and (eq (car r) action) (eq (cadr r) status)))
                             beeper-test-reports))))

(ert-deftest beeper-report-test-setup ()
  "Each line the setup shows is reported, and kept from the echo area."
  (beeper-setup-test--with-fake "needs-verification"
    (beeper-fake--set beeper-fake--app '_verifyMethods ["sas"])
    (beeper-test-recording-reports
      (setq beeper-test-answers
            '(("\\`Verify this device with: \\'" . "another device")
              ("\\`Do the emoji match" . t)))
      (beeper-setup)
      (should (string-prefix-p "Beeper is set up"
                               (nth 2 (beeper-report-test--wait 'setup 'done))))
      (let ((lines (beeper-report-test--texts 'setup 'progress)))
        (should (equal (car lines) "Beeper: reading the setup state"))
        (should (member "Beeper: this device is verified" lines))
        (should-not (cl-intersection lines beeper-test-messages :test #'equal))
        (with-current-buffer "*Beeper setup*"
          (dolist (line lines)
            (should (string-search line (buffer-string))))))))
  (beeper-setup-test--with-fake "needs-login"
    (let ((other (get-buffer-create " *beeper-test-chat*")))
      (unwind-protect
          (beeper-test-recording-reports
            (beeper-setup)
            (switch-to-buffer other)
            (should (equal (beeper-report-test--texts 'setup 'progress)
                           '("Beeper: reading the setup state")))
            (beeper-test-wait
             (lambda () (member "Beeper: RET in *Beeper setup*, or M-x beeper-setup, \
continues the setup"
                                (beeper-report-test--texts 'setup 'progress))))
            (beeper-setup-stop)
            (should (equal (beeper-report-test--texts 'setup 'cancelled)
                           '("Beeper setup stopped; M-x beeper-setup starts it again")))
            (should-not beeper-test-messages))
        (kill-buffer other)))))

(ert-deftest beeper-report-test-login-steps ()
  "Each new step of a login is reported with the step, an unchanged one not."
  (beeper-report-test--login
      '(("\\`Add an account on: " . "WhatsApp (on this device)")
        ("\\`Log in to WhatsApp with: " . "QR"))
    (beeper-fake-login-wait 3600)
    (beeper-accounts-add)
    (beeper-report-test--wait 'login 'progress)
    (beeper-fake-login-wait 0)
    (beeper-test-run-fake-timers)
    (beeper-report-test--expect 'login 'done "Beeper: logged in")
    (let ((steps (mapcar (lambda (r) (beeper-report-test--prop r :step))
                         (reverse (cl-remove-if-not
                                   (lambda (r) (eq (cadr r) 'progress))
                                   beeper-test-reports)))))
      (should (equal (mapcar (lambda (s) (alist-get 'data (alist-get 'display s))) steps)
                     '("https://example.invalid/link#CT3IYFkGLMusIYseMwn3RiiD"
                       "https://example.invalid/link#Rf8mWq2ZtN5bVx7KpL4cHd9J")))
      (should (equal (alist-get 'instructions (car steps))
                     "Scan the QR code with your phone to link this device"))
      (should-not (delq nil (beeper-report-test--texts 'login 'progress)))))
  (beeper-report-test--login
      '(("\\`Add an account on: " . "Telegram")
        ("\\`Phone number: " . "+15550100100")
        ("\\`Code: " . "12345"))
    (beeper-accounts-add)
    (beeper-report-test--wait 'login 'done)
    (should (equal (mapcar (lambda (r) (alist-get 'stepID (beeper-report-test--prop r :step)))
                           (reverse (cl-remove-if-not
                                     (lambda (r) (eq (cadr r) 'progress))
                                     beeper-test-reports)))
                   '("fi.mau.telegram.login.phone" "fi.mau.telegram.login.code")))))

(ert-deftest beeper-report-test-login-ends ()
  "A login that fails, cannot go on, waits or is dropped says so."
  (beeper-report-test--login '(("\\`Add an account on: " . "Viber"))
    (beeper-fake-fail "POST" "/steps/" 500 "UNKNOWN_ERROR" "QR code expired")
    (beeper-accounts-add)
    (beeper-report-test--expect
     'login 'failed "Beeper: the login failed: waiting failed: QR code expired (500)"))
  (beeper-report-test--login '(("\\`Add an account on: " . "Instagram"))
    (beeper-accounts-add)
    (beeper-report-test--expect 'login 'refused "Beeper: This network signs in \
with website cookies, which beeper.el cannot do yet: add it with the Beeper CLI: \
beeper accounts add"))
  (beeper-report-test--login
      '(("\\`Add an account on: " . "Telegram")
        ("\\`Phone number: " . "+15550100100")
        ("Try again\\? \\'" . nil))
    (beeper-fake-fail "POST" "/steps/" 400 "INVALID_INPUT" "Invalid phone number")
    (beeper-accounts-add)
    (beeper-report-test--expect 'login 'cancelled "Beeper: login cancelled")
    (should-not (get-buffer "*Beeper login*")))
  (beeper-report-test--login '(("\\`Add an account on: " . "Telegram"))
    (let ((other (get-buffer-create " *beeper-test-chat*")))
      (unwind-protect
          (progn
            (beeper-accounts-add)
            (switch-to-buffer other)
            (beeper-report-test--wait 'login 'progress)
            (should (equal (beeper-report-test--texts 'login 'progress)
                           '("Beeper: RET in *Beeper login* answers, C-c C-k cancels")))
            (should-not beeper-test-messages))
        (kill-buffer other)))))

(ert-deftest beeper-report-test-account-remove-elsewhere ()
  "A question left for later, when the user has gone elsewhere, is reported.
Unhandled, its text is shown; handled, it is not."
  (let ((other (get-buffer-create " *beeper-test-accounts*")))
    (beeper-report-test--with-messages
      (unwind-protect
          (progn
            (let ((beeper-report-functions nil))
              (beeper-accounts--later other 'remove-account "D removes Viber" #'ignore)
              (beeper-test-wait-message "Beeper: D removes Viber"))
            (setq beeper-test-messages nil)
            (beeper-test-recording-reports
              (beeper-accounts--later other 'remove-account "D removes Viber" #'ignore)
              (beeper-report-test--expect 'remove-account 'refused
                                          "Beeper: D removes Viber")
              (should-not beeper-test-messages)))
        (kill-buffer other)))))

(provide 'beeper-report-test)

;;; beeper-report-test.el ends here
