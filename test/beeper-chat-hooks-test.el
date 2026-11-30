;;; beeper-chat-hooks-test.el --- Chat buffer hooks against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; `beeper-chat-message-functions' and `beeper-chat-landed-hook', on
;; chat buffers opened against test/beeper-fake.el.  Each run of a hook
;; records what the buffer showed at that moment, so the tests check
;; that it ran after the change, not only that it ran.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-chat)
(require 'beeper-chat-test)
(require 'beeper-test-helpers)

(defvar beeper-chat-hooks-test--changes nil
  "Runs of `beeper-chat-message-functions', oldest first.
Each is (OLD NEW SHOWN TIME), SHOWN non-nil when NEW, or OLD if NEW is
nil, was in the buffer when the hook ran, TIME `beeper-chat-change-time'.")

(defvar beeper-chat-hooks-test--landings nil
  "Runs of `beeper-chat-landed-hook', oldest first.
Each is (BUFFER ID), ID that of the message at point then.")

(defun beeper-chat-hooks-test--on-change (old new)
  "Record the change from OLD to NEW."
  (let ((msg (or new old)))
    (setq beeper-chat-hooks-test--changes
          (append beeper-chat-hooks-test--changes
                  (list (list old new
                              (and (gethash (beeper-msg-id msg)
                                            beeper-chat--nodes)
                                   t)
                              beeper-chat-change-time))))))

(defun beeper-chat-hooks-test--on-landed ()
  "Record a landing."
  (setq beeper-chat-hooks-test--landings
        (append beeper-chat-hooks-test--landings
                (list (list (current-buffer)
                            (beeper-chat-test--id-at-point))))))

(defmacro beeper-chat-hooks-test--recording (&rest body)
  "Run BODY recording the hooks."
  (declare (indent 0) (debug t))
  `(let ((beeper-chat-message-functions
          (list #'beeper-chat-hooks-test--on-change))
         (beeper-chat-landed-hook (list #'beeper-chat-hooks-test--on-landed))
         (beeper-chat-hooks-test--changes nil)
         (beeper-chat-hooks-test--landings nil))
     ,@body))

(defmacro beeper-chat-hooks-test--in-big-chat (args &rest body)
  "Run BODY as `beeper-chat-test--in-big-chat' with ARGS does, recording the hooks."
  (declare (indent 1) (debug ((symbolp &rest form) body)))
  `(beeper-chat-hooks-test--recording
     (beeper-chat-test--in-big-chat ,args ,@body)))

(defmacro beeper-chat-hooks-test--with-merged (args &rest body)
  "Run BODY as `beeper-chat-test--with-merged' with ARGS does, recording the hooks."
  (declare (indent 1) (debug ((symbolp symbolp symbolp symbolp &rest form)
                              body)))
  `(beeper-chat-hooks-test--recording
     (beeper-chat-test--with-merged ,args ,@body)))

(defun beeper-chat-hooks-test--changes-of (id)
  "Return the recorded changes of message ID."
  (cl-remove-if-not (lambda (c)
                      (equal (beeper-msg-id (or (nth 1 c) (nth 0 c))) id))
                    beeper-chat-hooks-test--changes))

(defun beeper-chat-hooks-test--wait-change (pred)
  "Wait for a recorded change satisfying PRED; return it."
  (beeper-test-wait
   (lambda () (cl-find-if pred beeper-chat-hooks-test--changes)))
  (cl-find-if pred beeper-chat-hooks-test--changes))

(defun beeper-chat-hooks-test--land (thunk)
  "Call THUNK, a jump, and wait for it to land; return the landings.
Further loading it starts is waited for too, so that a second landing
would be seen."
  (setq beeper-chat-hooks-test--landings nil)
  (funcall thunk)
  (beeper-test-wait (lambda () beeper-chat-hooks-test--landings))
  (beeper-chat-test--wait-loaded)
  (beeper-test-wait-idle)
  beeper-chat-hooks-test--landings)

(defun beeper-chat-hooks-test--lands-on (thunk id)
  "Return non-nil if THUNK lands once, in the current buffer, on ID."
  (equal (beeper-chat-hooks-test--land thunk)
         (list (list (current-buffer) id))))

(defun beeper-chat-hooks-test--near-end (id)
  "Return the message of chat ID a forward page short of the live end."
  (let ((all (beeper-chat-test--fake-ids id)))
    (nth (- (length all) 25) all)))

(defun beeper-chat-hooks-test--paging-forward ()
  "Ask for the page after, made once the fake has read the request.
Its answer waits for `beeper-chat-hooks-test--release-page'."
  (beeper-fake-delay 3600)
  (beeper-fake-clear-requests)
  (beeper-chat-load-newer)
  (beeper-test-wait
   (lambda () (cl-some #'beeper-chat-test--after-request-p
                       (beeper-fake-requests)))))

(defun beeper-chat-hooks-test--release-page ()
  "Let the page asked for come, and wait until it is in."
  (beeper-fake-delay 0)
  (beeper-test-run-fake-timers)
  (beeper-chat-test--wait-loaded)
  (beeper-test-wait-idle))

(defun beeper-chat-hooks-test--held-p (id)
  "Return non-nil if a live event of message ID is held back."
  (cl-find id beeper-chat--held
           :key (lambda (held) (beeper-msg-id (car held))) :test #'equal))

;;;; Message changes

(ert-deftest beeper-chat-hooks-test-new-edited-deleted ()
  (beeper-chat-hooks-test--in-big-chat (id)
    (should (get-buffer-window nil t))
    ;; Opening loads pages of history: no change runs the hook.
    (should (> (hash-table-count beeper-chat--nodes) 0))
    (should-not beeper-chat-hooks-test--changes)
    ;; A message received: OLD nil, NEW shown.
    (let* ((json (beeper-fake-receive id "Hello there"))
           (msg-id (alist-get 'id json))
           (change (beeper-chat-hooks-test--wait-change
                    (lambda (c) (and (null (nth 0 c))
                                     (equal (beeper-msg-id (nth 1 c))
                                            msg-id))))))
      (should (equal (beeper-msg-text (nth 1 change)) "Hello there"))
      (should (nth 2 change))
      (should (numberp (nth 3 change)))
      (should (= 1 (length (beeper-chat-hooks-test--changes-of msg-id)))))
    ;; A message sent and then edited: both set, same message.
    (setq beeper-chat-hooks-test--changes nil)
    (beeper-api-send id "Before the edit")
    (let* ((sent (beeper-chat-hooks-test--wait-change
                  (lambda (c) (and (null (nth 0 c))
                                   (beeper-msg-sender-p (nth 1 c))))))
           (msg-id (beeper-msg-id (nth 1 sent))))
      (should (equal (beeper-msg-text (nth 1 sent)) "Before the edit"))
      (beeper-api-edit id msg-id "After the edit")
      (let ((edit (beeper-chat-hooks-test--wait-change
                   (lambda (c)
                     (and (nth 0 c) (nth 1 c)
                          (equal (beeper-msg-id (nth 1 c)) msg-id)
                          (equal (beeper-msg-text (nth 1 c))
                                 "After the edit"))))))
        (should (equal (beeper-msg-id (nth 0 edit)) msg-id))
        (should-not (beeper-msg-edited-time (nth 0 edit)))
        (should (beeper-msg-edited-time (nth 1 edit)))
        (should (nth 2 edit))
        (should (numberp (nth 3 edit)))
        (should (string-search "After the edit" (buffer-string))))
      ;; Deleted: NEW nil, gone from the buffer by then.
      (setq beeper-chat-hooks-test--changes nil)
      (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                          (ids . [,msg-id])))
      (let ((deleted (beeper-chat-hooks-test--wait-change
                      (lambda (c) (null (nth 1 c))))))
        (should (equal (beeper-msg-id (nth 0 deleted)) msg-id))
        (should-not (nth 2 deleted))
        (should (numberp (nth 3 deleted)))
        (should (equal beeper-chat-hooks-test--changes (list deleted)))))))

(ert-deftest beeper-chat-hooks-test-reaction ()
  (beeper-chat-hooks-test--in-big-chat (id)
    (let ((target (car (last (beeper-chat-test--ids)))))
      (beeper-api-react id target "👍")
      (let ((added (beeper-chat-hooks-test--wait-change
                    (lambda (c) (and (nth 0 c) (nth 1 c)
                                     (beeper-msg-reactions (nth 1 c)))))))
        (should (equal (beeper-msg-id (nth 1 added)) target))
        (should-not (beeper-msg-reactions (nth 0 added)))
        (should (nth 2 added)))
      ;; The removal arrives as the deletion of the reaction's event,
      ;; and the message is fetched again: a change, not a deletion.
      (setq beeper-chat-hooks-test--changes nil)
      (beeper-api-unreact id target "👍")
      (let ((removed (beeper-chat-hooks-test--wait-change
                      (lambda (c) (and (nth 0 c) (nth 1 c)
                                       (beeper-msg-reactions (nth 0 c)))))))
        (should (equal (beeper-msg-id (nth 1 removed)) target))
        (should-not (beeper-msg-reactions (nth 1 removed))))
      (should-not (cl-find-if (lambda (c) (null (nth 1 c)))
                              beeper-chat-hooks-test--changes)))))

(ert-deftest beeper-chat-hooks-test-hidden-redraw-all-deferred ()
  "A hidden buffer takes in a message at once, but redraws all when shown.
Shown, it runs the hook for nothing again."
  (beeper-chat-hooks-test--in-big-chat (id)
    (let* ((buffer (current-buffer))
           (drawn 0)
           (beeper-chat-message-inserted-functions
            (list (lambda (&rest _) (cl-incf drawn)))))
      ;; A reply whose quoted message was off the page is drawn again
      ;; once that is fetched, which may finish only now.
      (beeper-test-wait-idle)
      (setq drawn 0)
      (switch-to-buffer (get-buffer-create "*other*"))
      (should-not (get-buffer-window buffer t))
      ;; A participant renamed: every message may name them.
      (let* ((chat (copy-sequence (beeper-store-chat id)))
             (users (mapcar #'copy-sequence (beeper-chat-participants chat))))
        (setf (beeper-user-name (car users)) "Someone Renamed"
              (beeper-chat-participants chat) users)
        (beeper-store-put-chat chat))
      (beeper-fake-receive id "While hidden")
      (beeper-chat-hooks-test--wait-change
       (lambda (c) (and (null (nth 0 c))
                        (equal (beeper-msg-text (nth 1 c)) "While hidden"))))
      (beeper-test-wait-idle 0.2)
      (with-current-buffer buffer
        ;; The new message only; the rest waits for display.
        (should (= drawn 1))
        (should beeper-chat--redraw-all)
        (should-not (beeper-chat--pending-p))
        (let ((seen beeper-chat-hooks-test--changes))
          (switch-to-buffer buffer)
          (run-hook-with-args 'window-buffer-change-functions (selected-window))
          (should-not beeper-chat--redraw-all)
          (should (> drawn (/ (hash-table-count beeper-chat--nodes) 2)))
          (beeper-test-wait-idle)
          (should (equal beeper-chat-hooks-test--changes seen)))))))

(defconst beeper-chat-hooks-test--run-with-idle-timer
  (symbol-function 'run-with-idle-timer)
  "The real `run-with-idle-timer'; the fake server's tests replace it.")

(ert-deftest beeper-chat-hooks-test-flushed-on-an-ordinary-timer ()
  "Pending changes wait on an ordinary timer, never an idle one.
After a prompt read from a timer, Emacs runs no idle timer until the
next command, so buffers waiting on one froze."
  (beeper-chat-hooks-test--in-big-chat (id)
    (beeper-test-wait-idle)
    (cl-letf (((symbol-function 'run-with-idle-timer)
               beeper-chat-hooks-test--run-with-idle-timer))
      (beeper-fake-receive id "On a timer")
      (beeper-test-wait (lambda () beeper-chat--timer)))
    (should (memq beeper-chat--timer timer-list))
    (should-not (memq beeper-chat--timer timer-idle-list))))

(ert-deftest beeper-chat-hooks-test-history-and-redraw-silent ()
  (beeper-chat-hooks-test--in-big-chat (id)
    (let ((count (hash-table-count beeper-chat--nodes)))
      (beeper-chat-load-older)
      (beeper-chat-test--wait-loaded)
      (should (> (hash-table-count beeper-chat--nodes) count)))
    ;; The newest page again, overlapping what is loaded.
    (let ((requests (length (beeper-fake-requests))))
      (beeper-chat--merge-newest)
      (beeper-test-wait
       (lambda () (> (length (beeper-fake-requests)) requests))))
    (beeper-test-wait-idle)
    (beeper-chat-redraw-message (car (last (beeper-chat-test--ids))))
    (should-not beeper-chat-hooks-test--changes)
    ;; The recorder works: a live message is seen.
    (beeper-fake-receive id "After the pages")
    (should (beeper-chat-hooks-test--wait-change
             (lambda (c) (null (nth 0 c)))))))

(ert-deftest beeper-chat-hooks-test-held-while-paging-forward ()
  "A live message held back while the page reaching the live end comes runs the hook.
It does so once the page is in, with the message then in the buffer,
and keeps when its event came."
  (beeper-chat-hooks-test--in-big-chat
      (id :patched t :at (beeper-chat-hooks-test--near-end id))
    (should-not beeper-chat--live-p)
    (beeper-chat-hooks-test--paging-forward)
    (should (eq beeper-chat--loading 'newer))
    ;; The page is made when the fake reads the request, so the
    ;; message arrives after that.
    (let ((msg-id (alist-get 'id (beeper-fake-receive id "Held back"))))
      (beeper-test-wait (lambda () (beeper-chat-hooks-test--held-p msg-id)))
      (should-not beeper-chat-hooks-test--changes)
      (beeper-chat-hooks-test--release-page)
      (let ((changes (beeper-chat-hooks-test--changes-of msg-id)))
        (should (= 1 (length changes)))
        (should-not (nth 0 (car changes)))
        (should (nth 2 (car changes)))
        (should (numberp (nth 3 (car changes)))))
      (should beeper-chat--live-p)
      (should (equal (car (last (beeper-chat-test--ids))) msg-id)))))

(ert-deftest beeper-chat-hooks-test-held-in-the-page ()
  "A live message held back runs the hook when the page itself brings it."
  (beeper-chat-hooks-test--in-big-chat
      (id :patched t :at (beeper-chat-hooks-test--near-end id))
    (should-not beeper-chat--live-p)
    (beeper-chat-load-newer)
    (should (eq beeper-chat--loading 'newer))
    ;; The fake has not read the request yet, so the page it makes
    ;; has the message.
    (let ((msg-id (alist-get 'id (beeper-fake-receive id "In the page"))))
      (beeper-chat-test--wait-loaded)
      (beeper-test-wait-idle)
      (should beeper-chat--live-p)
      (should (equal (car (last (beeper-chat-test--ids))) msg-id))
      (let ((changes (beeper-chat-hooks-test--changes-of msg-id)))
        (should (= 1 (length changes)))
        (should-not (nth 0 (car changes)))))))

(ert-deftest beeper-chat-hooks-test-deleted-while-paging-forward ()
  "A message deleted after the forward page was made stays deleted.
The deletion finds nothing to remove, the message not being loaded
yet, whether it is taken in before the page comes or as it comes."
  (dolist (pending '(nil t))
    (beeper-chat-hooks-test--in-big-chat
        (id :patched t :at (beeper-chat-hooks-test--near-end id))
      (let* ((all (beeper-chat-test--fake-ids id))
             (gone (car (last all))))
        (should-not (gethash gone beeper-chat--nodes))
        (beeper-chat-hooks-test--paging-forward)
        (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                            (ids . [,gone])))
        (beeper-test-wait #'beeper-chat--pending-p)
        (if pending
            ;; Left for the page's arrival to take in.
            (progn (cancel-timer beeper-chat--timer)
                   (setq beeper-chat--timer nil))
          (beeper-test-wait (lambda () (not (beeper-chat--pending-p)))))
        (beeper-chat-hooks-test--release-page)
        (should beeper-chat--live-p)
        (should (gethash (nth (- (length all) 2) all) beeper-chat--nodes))
        (should-not (gethash gone beeper-chat--nodes))
        (should-not (beeper-chat-hooks-test--changes-of gone))))))

(ert-deftest beeper-chat-hooks-test-old-edit-while-paging-forward ()
  "An edit of a message older than the run stays out of it.
Held as it came while a forward page was on its way, it is not put in
when the page reaches the live end."
  (beeper-chat-hooks-test--in-big-chat
      (id :patched t :at (beeper-chat-hooks-test--near-end id))
    (let* ((old (copy-tree (car (beeper-fake-messages id))))
           (old-id (alist-get 'id old)))
      (should-not (gethash old-id beeper-chat--nodes))
      (beeper-chat-hooks-test--paging-forward)
      (setf (alist-get 'text old) "Edited")
      (beeper-fake-emit `((type . "message.upserted") (chatID . ,id)
                          (ids . [,old-id]) (entries . [,old])))
      (beeper-test-wait (lambda () (beeper-chat-hooks-test--held-p old-id)))
      (beeper-chat-hooks-test--release-page)
      (should beeper-chat--live-p)
      (should-not (gethash old-id beeper-chat--nodes))
      (should-not (beeper-chat-hooks-test--changes-of old-id)))))

(ert-deftest beeper-chat-hooks-test-outgoing-dropped ()
  "An own message no longer shown as being sent is not told as removed."
  (beeper-chat-hooks-test--in-big-chat (id :patched t)
    (let ((msg (copy-sequence (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))))
      (setf (beeper-msg-id msg) "pending-dropped"
            (beeper-msg-outgoing msg) (list :unsent t))
      (beeper-store--put-outgoing msg)
      (beeper-chat--flush)
      (should (gethash "pending-dropped" beeper-chat--nodes))
      (setq beeper-chat-hooks-test--changes nil)
      (beeper-store-drop-outgoing msg)
      (beeper-chat--flush)
      (should-not (gethash "pending-dropped" beeper-chat--nodes))
      (should-not beeper-chat-hooks-test--changes))))

(ert-deftest beeper-chat-hooks-test-merged-member-gone ()
  "A member leaving takes its messages out without reporting deletions."
  (beeper-chat-hooks-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (should (beeper-chat-test--merged-msgs-of signal))
      (beeper-fake-delete-chat signal)
      (beeper-test-wait (lambda () (null (beeper-store-chat signal))))
      (beeper-test-wait-idle beeper-store--merged-refresh-delay)
      (beeper-chat--flush)
      (should-not (beeper-chat-test--merged-msgs-of signal))
      (should-not (cl-find-if (lambda (c) (null (nth 1 c)))
                              beeper-chat-hooks-test--changes))
      ;; A message of the member that stays is still reported.
      (beeper-fake-receive wa "Still here")
      (should (beeper-chat-hooks-test--wait-change
               (lambda (c) (and (null (nth 0 c))
                                (equal (beeper-msg-text (nth 1 c))
                                       "Still here"))))))))

;;;; Landing

(ert-deftest beeper-chat-hooks-test-landed-on-open ()
  (beeper-chat-hooks-test--in-big-chat (id)
    (beeper-test-wait-idle)
    ;; Once, on the first unread message, where opening puts point.
    (should (equal beeper-chat-hooks-test--landings
                   (list (list (current-buffer) "4436"))))
    ;; Opened again, the buffer is only shown: no landing.
    (setq beeper-chat-hooks-test--landings nil)
    (beeper-chat-open id)
    (beeper-test-wait-idle)
    (should-not beeper-chat-hooks-test--landings)))

(ert-deftest beeper-chat-hooks-test-open-position-end ()
  "With `beeper-chat-open-position' `end', opening lands at the end.
The unread separator is still drawn, and `M-g u' still reaches it."
  (let ((beeper-chat-open-position 'end))
    (beeper-chat-hooks-test--in-big-chat (id)
      (beeper-test-wait-idle)
      (should (>= (point) beeper-chat--input-start))
      (should (equal beeper-chat-hooks-test--landings
                     (list (list (current-buffer) nil))))
      (should (string-match-p "New messages" (buffer-string)))
      (beeper-chat-goto-first-unread)
      (should (equal (beeper-chat-test--id-at-point) "4436")))))

(ert-deftest beeper-chat-hooks-test-merged-late-member ()
  "A member's unread messages known late page back to them, and land there.
With `beeper-chat-open-position' `end', they do not move point."
  (dolist (position '(first-unread end))
    (let ((beeper-chat-open-position position))
      (beeper-chat-hooks-test--with-merged (merged id wa signal)
        (beeper-test-forget-members id)
        (with-current-buffer (cl-letf (((symbol-function
                                         'beeper-store-fetch-members)
                                        #'ignore))
                               (beeper-chat-test--open id))
          (beeper-test-wait-idle)
          (should (>= (point) beeper-chat--input-start))
          (setq beeper-chat-hooks-test--landings nil)
          (beeper-store-refresh-chat wa)
          (beeper-test-wait
           (lambda () (gethash wa beeper-chat--member-unread-from)))
          (if (eq position 'end)
              (progn (beeper-test-wait-idle)
                     (should (>= (point) beeper-chat--input-start))
                     (should-not beeper-chat-hooks-test--landings))
            (beeper-test-wait (lambda () beeper-chat-hooks-test--landings))
            (beeper-test-wait-idle)
            (should (< (point) beeper-chat--input-start))
            (should (equal beeper-chat-hooks-test--landings
                           (list (list (current-buffer)
                                       (beeper-msg-id
                                        (ewoc-data
                                         (beeper-chat--first-unread-node)))))))))))))

(ert-deftest beeper-chat-hooks-test-landed-refresh ()
  "Refreshing away from the live end reloads, and lands where it was asked."
  (beeper-chat-hooks-test--in-big-chat
      (id :at (nth 40 (beeper-chat-test--fake-ids id)))
    (beeper-test-wait-idle)
    (should-not beeper-chat--live-p)
    ;; On a message: loaded again around it.
    (should (beeper-chat-hooks-test--lands-on
             #'beeper-chat-refresh (nth 40 (beeper-chat-test--fake-ids id))))
    ;; At the prompt: the newest messages, at the first unread.
    (goto-char (point-max))
    (should (beeper-chat-hooks-test--lands-on #'beeper-chat-refresh "4436"))
    (should beeper-chat--live-p)
    ;; At the live end, merged in where it is: no landing.
    (setq beeper-chat-hooks-test--landings nil)
    (beeper-chat-refresh)
    (beeper-test-wait-idle)
    (should-not beeper-chat-hooks-test--landings)))

(ert-deftest beeper-chat-hooks-test-landed-resync-gap ()
  "After a resync, a newest page that does not reach what is loaded reloads it.
The reload lands once; a page that reaches it merges in, with no landing."
  (beeper-chat-hooks-test--in-big-chat (id)
    (beeper-test-wait-idle)
    (setq beeper-chat-hooks-test--landings nil)
    (let ((new (beeper-chat-test--missed
                (lambda () (alist-get 'id (beeper-fake-receive id "Missed one"))))))
      (beeper-chat--on-resync id)
      (beeper-test-wait (lambda () (gethash new beeper-chat--nodes)))
      (beeper-test-wait-idle)
      (should-not beeper-chat-hooks-test--landings))
    (let ((gen beeper-chat--gen)
          (newest nil))
      (beeper-chat-test--missed
       (lambda ()
         (dotimes (i 45)
           (setq newest (alist-get 'id (beeper-fake-receive
                                        id (format "Missed %d" i)))))))
      (beeper-chat--on-resync id)
      (beeper-test-wait (lambda () beeper-chat-hooks-test--landings))
      (beeper-chat-test--wait-loaded)
      (beeper-test-wait-idle)
      (should (> beeper-chat--gen gen))
      (should (gethash newest beeper-chat--nodes))
      (should (equal beeper-chat-hooks-test--landings
                     (list (list (current-buffer)
                                 (beeper-chat-test--id-at-point))))))))

(ert-deftest beeper-chat-hooks-test-landed-goto-message ()
  (beeper-chat-hooks-test--in-big-chat (id)
    (let ((all (beeper-chat-test--fake-ids id)))
      (beeper-test-wait-idle)
      ;; Loaded: point moves at once, and nothing lands.
      (setq beeper-chat-hooks-test--landings nil)
      (beeper-chat-goto-message (nth 120 all))
      (should (equal (beeper-chat-test--id-at-point) (nth 120 all)))
      (beeper-test-wait-idle)
      (should-not beeper-chat-hooks-test--landings)
      ;; Not loaded: lands once, on it.
      (should (beeper-chat-hooks-test--lands-on
               (lambda () (beeper-chat-goto-message (nth 3 all))) (nth 3 all)))
      ;; Back to a run not loaded: lands on where the jump started.
      (should (beeper-chat-hooks-test--lands-on #'beeper-chat-jump-back
                                                (nth 120 all))))))

(ert-deftest beeper-chat-hooks-test-landed-first-and-last ()
  (beeper-chat-hooks-test--in-big-chat (id)
    ;; M-g < loads the oldest messages and lands on the first.
    (should (beeper-chat-hooks-test--lands-on
             #'beeper-chat-goto-first-message
             (car (beeper-chat-test--fake-ids id))))
    ;; M-g > from there reloads the newest and lands on the last.
    (should (beeper-chat-hooks-test--lands-on
             #'beeper-chat-goto-last-message
             (car (last (beeper-chat-test--fake-ids id)))))))

(ert-deftest beeper-chat-hooks-test-landed-merged-jump ()
  (beeper-chat-hooks-test--with-merged (merged id wa signal)
    (let ((grown (beeper-fake-add-older-messages signal 200)))
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        (beeper-test-wait-idle)
        ;; Paged back to a message not loaded, by its Matrix event ID.
        (should (beeper-chat-hooks-test--lands-on
                 (lambda ()
                   (beeper-chat-goto-message (format "$grown%d" (- 200 20))))
                 (nth 20 grown)))))))

(provide 'beeper-chat-hooks-test)

;;; beeper-chat-hooks-test.el ends here
