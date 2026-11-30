;;; beeper-chat-test.el --- Chat buffers against the fake server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Opens chat buffers on the store connected to test/beeper-fake.el.
;; Batch Emacs runs no idle timers, so they are run as ordinary timers;
;; window visibility and frame focus are stubbed where marking read
;; depends on them.

;;; Code:

(require 'ert)
(require 'beeper-chat)
(require 'beeper-root)
(require 'beeper-input)
(require 'beeper-search)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defmacro beeper-chat-test--with-fake (patched &rest body)
  "Run BODY connected to a fake server, PATCHED or not."
  (declare (indent 1) (debug t))
  `(let ((beeper-chat--read-delay 0.1))
     (beeper-test-with-fake (:patched ,patched)
       ,@body)))

(defun beeper-chat-test--big-chat ()
  "Return the ID of the chat with the long history."
  (beeper-chat-id
   (seq-find (lambda (c) (> (length (beeper-fake-messages (beeper-chat-id c))) 100))
             (beeper-store-listed-chats))))

(defun beeper-chat-test--ids ()
  "Return the message IDs of the current chat buffer, in buffer order."
  (let (ids)
    (ewoc-map (lambda (msg) (push (beeper-msg-id msg) ids) nil)
              beeper-chat--ewoc)
    (nreverse ids)))

(defun beeper-chat-test--msgs ()
  "Return the messages of the current chat buffer, in buffer order."
  (ewoc-collect beeper-chat--ewoc #'identity))

(defun beeper-chat-test--fake-ids (chat-id)
  "Return the IDs of CHAT-ID's listed messages on the fake, oldest first."
  (mapcar (lambda (m) (alist-get 'id m)) (beeper-fake-messages chat-id)))

(defun beeper-chat-test--ordered-p ()
  "Return non-nil if the buffer's messages are in order, without duplicates."
  (let ((msgs (beeper-chat-test--msgs)))
    (and (= (length msgs)
            (length (delete-dups (mapcar #'beeper-msg-id msgs))))
         (cl-loop for (a b) on msgs while b
                  always (beeper-chat--order< a b)))))

(defun beeper-chat-test--settled-p ()
  "Return non-nil when the current chat buffer is loaded and idle."
  (and (null beeper-chat--loading)
       (> (hash-table-count beeper-chat--nodes) 0)
       (not (eq beeper-chat--gen 0))))

(defun beeper-chat-test--wait-loaded ()
  "Wait until the current chat buffer is loading no page."
  (beeper-test-wait (lambda () (null beeper-chat--loading))))

(defun beeper-chat-test--open (chat-id &optional message-id)
  "Open CHAT-ID, at MESSAGE-ID if given, wait for it to settle, return it."
  (let ((buffer (beeper-chat-open chat-id message-id)))
    (with-current-buffer buffer
      (beeper-test-wait
       (lambda () (and (beeper-chat-test--settled-p)
                       (or (null message-id)
                           (gethash message-id beeper-chat--nodes)))))
      ;; Let a forward page that follows a jump finish too.
      (beeper-chat-test--wait-loaded))
    buffer))

(cl-defmacro beeper-chat-test--in-big-chat ((id &key patched at) &rest body)
  "Run BODY in the chat with the long history, on a fake PATCHED or not.
ID is bound to the chat's ID.  AT, a form that may use ID, is the
message to open it at."
  (declare (indent 1) (debug ((symbolp &rest form) body)))
  `(beeper-chat-test--with-fake ,patched
     (let ((,id (beeper-chat-test--big-chat)))
       (with-current-buffer (beeper-chat-test--open ,id ,at)
         ,@body))))

(cl-defmacro beeper-chat-test--with-merged
    ((merged id wa signal &key (title "Sophie Morgan") patched) &rest body)
  "Run BODY on a fake PATCHED or not, MERGED bound to the merged chat TITLE.
ID is bound to its ID, WA and SIGNAL to its first and second
member's.  Those three may go unused."
  (declare (indent 1) (debug ((symbolp symbolp symbolp symbolp &rest form)
                              body)))
  `(beeper-chat-test--with-fake ,patched
     (let* ((,merged (beeper-test-merged-chat ,title))
            (,id (beeper-chat-id ,merged))
            (,wa (car (beeper-chat-merged-ids ,merged)))
            (,signal (cadr (beeper-chat-merged-ids ,merged))))
       (ignore ,id ,wa ,signal)
       ,@body)))

(defun beeper-chat-test--node-text (id)
  "Return the text of message ID's node in the current chat buffer.
ID may also be the node itself."
  (let ((node (if (stringp id) (gethash id beeper-chat--nodes) id)))
    (buffer-substring-no-properties (ewoc-location node)
                                    (beeper-chat--node-end node))))

(defun beeper-chat-test--id-at-point ()
  "Return the ID of the message at point."
  (let ((msg (beeper-msg-at-point)))
    (and msg (beeper-msg-id msg))))

;;;; Opening and paging

(ert-deftest beeper-chat-test-open ()
  "Unread messages near the end open at the live end, patched or not."
  (dolist (patched '(nil t))
    (beeper-chat-test--with-fake patched
      (let* ((id (beeper-chat-test--big-chat))
             (opened nil)
             (beeper-chat-opened-hook
              (list (lambda () (setq opened (current-buffer))))))
        (beeper-fake-clear-requests)
        (with-current-buffer (beeper-chat-test--open id)
          (should (eq opened (current-buffer)))
          (should (eq major-mode 'beeper-chat-mode))
          (should (eq (beeper-store-chat-buffer id) (current-buffer)))
          (should (equal (beeper-chat-id (beeper-chat-buffer-chat)) id))
          (should (equal (beeper-chat-id (beeper-chat-at-point)) id))
          ;; The page up to the read position, and the rest after it.
          (should (= (hash-table-count beeper-chat--nodes) 23))
          (should (beeper-chat-test--ordered-p))
          (should (equal (beeper-chat-test--ids)
                         (last (beeper-chat-test--fake-ids id) 23)))
          (should-not (beeper-chat-test--newest-page-requests id))
          (should beeper-chat--live-p)
          (should-not (beeper-chat-history-state))
          ;; Read up to your own last message, 1136.
          (should (= beeper-chat--unread-from 1136))
          ;; Point is on the first unread message from someone else.
          (should (equal (beeper-chat-test--id-at-point) "4436"))
          (should (equal (beeper-chat-test--unread-separator-at) "4436"))
          ;; The history is read-only.
          (should (get-text-property (point) 'read-only))
          (should (string-match-p (regexp-quote (beeper-chat-title
                                                 (beeper-chat-buffer-chat)))
                                  (beeper-chat--header-line)))
          ;; Live messages are appended.
          (let ((msg (beeper-fake-receive id "Live after opening")))
            (beeper-test-wait
             (lambda () (equal (car (last (beeper-chat-test--ids)))
                               (alist-get 'id msg))))))))))

(ert-deftest beeper-chat-test-mode-hook-sees-chat ()
  "The mode's hook finds the chat and its input area; landing comes later.
A key the hook binds stays bound once the chat is open."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (beeper-chat-mode-map (copy-keymap beeper-chat-mode-map))
           (seen nil)
           (landed nil)
           (beeper-chat-landed-hook (list (lambda () (setq landed t))))
           (beeper-chat-mode-hook
            (list (lambda ()
                    (keymap-set beeper-chat-mode-map "RET" #'newline)
                    (setq seen
                          (list :id (beeper-chat-id (beeper-chat-buffer-chat))
                                :input (beeper-input--area-p)
                                :messages (hash-table-count beeper-chat--nodes)
                                :landed landed)))))
           (buffer (beeper-chat-open id)))
      (should (equal seen (list :id id :input t :messages 0 :landed nil)))
      ;; Loading asks the server: the buffer lands after the open returns.
      (should-not landed)
      (with-current-buffer buffer
        (beeper-test-wait (lambda () landed))
        (should (eq (key-binding (kbd "RET")) #'newline))))))

(defun beeper-chat-test--read-to (chat-id sort-key)
  "Set CHAT-ID's read position on the fake to SORT-KEY, and refetch the chat."
  (beeper-fake--set (gethash chat-id beeper-fake--chats)
                    'lastReadMessageSortKey sort-key)
  (beeper-store-refresh-chat chat-id)
  (beeper-test-wait
   (lambda () (equal (beeper-chat-last-read-sort-key (beeper-store-chat chat-id))
                     sort-key))))

(defun beeper-chat-test--newest-page-requests (chat-id)
  "Return the requests for CHAT-ID's newest page, which has no cursor."
  (cl-remove-if #'beeper-chat-test--cursor
                (beeper-chat-test--page-requests chat-id)))

(ert-deftest beeper-chat-test-open-until-unread ()
  "Loaded from the newest, older pages load until the first unread one.
That is when the page at the read position fails."
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-test--big-chat)))
      ;; Everything after the 20th message is unread: more pages load.
      (beeper-chat-test--read-to id "-93")
      (beeper-fake-fail "GET" "/messages\\'" 500 "TOOL_EXECUTION_ERROR")
      (with-current-buffer (beeper-chat-test--open id)
        (should (= beeper-chat--unread-from -93))
        (should (<= beeper-chat--oldest -93))
        (should (= (hash-table-count beeper-chat--nodes) 140))
        (should (equal (beeper-chat-test--id-at-point)
                       (alist-get 'id (seq-find
                                       (lambda (m)
                                         (and (> (string-to-number
                                                  (alist-get 'sortKey m))
                                                 -93)
                                              (not (eq (alist-get 'isSender m)
                                                       t))))
                                       (beeper-fake-messages id)))))))))

(ert-deftest beeper-chat-test-open-at-far-read-position ()
  "A chat opens at its first unread message however far back.
The history is loaded around the read position, as a jump to a message
is, not paged back from the newest; reading on pages newer history in."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (old (beeper-fake-add-older-messages id 400))
           (all (beeper-chat-test--fake-ids id))
           (read (nth 9 old))
           (key (alist-get 'sortKey (beeper-fake--find-message id read))))
      ;; Over 500 messages after the read position, beyond what is
      ;; loaded while paging back from the newest.
      (should (> (- (length all) 10) beeper-chat--initial-cap))
      (beeper-chat-test--read-to id key)
      (beeper-fake-clear-requests)
      (with-current-buffer (beeper-chat-test--open id)
        (should (= beeper-chat--unread-from (string-to-number key)))
        (should (equal (beeper-chat-test--id-at-point) (nth 10 old)))
        (should (equal (beeper-chat-test--unread-separator-at) (nth 10 old)))
        ;; Up to the read position and the page after it, the newest
        ;; page never asked for.
        (should (equal (beeper-chat-test--ids) (seq-take all 30)))
        (should-not (beeper-chat-test--newest-page-requests id))
        (should beeper-chat--start-p)
        (should-not beeper-chat--live-p)
        ;; Reading on to the end.
        (while (not beeper-chat--live-p)
          (beeper-chat--goto-node (ewoc-nth beeper-chat--ewoc -1))
          (beeper-chat--post-command)
          (beeper-chat-test--wait-loaded))
        (should (equal (beeper-chat-test--ids) all))
        (should (beeper-chat-test--ordered-p))))))

(defun beeper-chat-test--fully-paginated (chat-id value)
  "Set whether the fake's CHAT-ID is fully paginated to VALUE.
A chat that is not says there is more before its oldest message."
  (beeper-fake--set (gethash chat-id beeper-fake--chats) '_fullyPaginated value))

(ert-deftest beeper-chat-test-pending-empty-chat ()
  "An empty chat the network may still send history for is not at its start.
The server answers `has_more' with no messages while the network has
not sent them; one request is made each way, and `<' asks again."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (msgs (gethash id beeper-fake--messages)))
      (puthash id nil beeper-fake--messages)
      (beeper-chat-test--fully-paginated id nil)
      (with-current-buffer (beeper-chat-open id)
        (beeper-test-wait (lambda () (eq (beeper-chat-history-state) 'pending)))
        (beeper-test-wait-idle)
        (should (= (length (beeper-chat-test--page-requests id)) 2))
        (should (string-match-p "Older messages not received yet" (buffer-string)))
        (should-not (string-match-p "Start of history" (buffer-string)))
        ;; The network sends it; `<' asks again.
        (puthash id msgs beeper-fake--messages)
        (beeper-chat-test--fully-paginated id t)
        (beeper-chat-load-older)
        (beeper-test-wait #'beeper-chat-test--settled-p)
        (should (> (hash-table-count beeper-chat--nodes) 0))
        (should-not beeper-chat--backfill-p)
        (should (beeper-chat-test--ordered-p))))))

(ert-deftest beeper-chat-test-closed-by-new-connection ()
  "Connecting anew closes the chat buffers; the chat list stays."
  (beeper-chat-test--with-fake nil
    (let ((chat (beeper-chat-test--open (beeper-chat-test--big-chat)))
          (root (beeper-root-buffer)))
      (beeper-store-connect)
      (should-not (buffer-live-p chat))
      (should (buffer-live-p root))
      (beeper-test-wait #'beeper-test-ready-p))))

(ert-deftest beeper-chat-test-pending-older ()
  "At the oldest stored message, the network may still send older ones.
Nothing asks again on its own; `<' does, and so does `M-g <'.  What
the network sends live meanwhile is shown."
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-test--big-chat)))
      (beeper-chat-test--fully-paginated id nil)
      (with-current-buffer (beeper-chat-test--open id)
        (goto-char (point-min))
        (while (not beeper-chat--backfill-p)
          (should-not beeper-chat--start-p)
          (beeper-chat-load-older)
          (beeper-chat-test--wait-loaded))
        (beeper-test-wait-message
         "Older messages not received yet; ask again later")
        (should (eq (beeper-chat-history-state) 'pending))
        (should (string-match-p "Older messages not received yet" (buffer-string)))
        (should (equal (beeper-chat-test--ids) (beeper-chat-test--fake-ids id)))
        ;; At the top, nothing is fetched by moving or scrolling.
        (goto-char (point-min))
        (set-window-start (selected-window) (point-min))
        (beeper-fake-clear-requests)
        (beeper-chat--post-command)
        (beeper-chat--check-edges (selected-window))
        (beeper-test-wait-idle)
        (should-not (beeper-chat-test--page-requests id))
        ;; An older message the network sends live is taken.
        (let ((older (copy-sequence (ewoc-data (ewoc-nth beeper-chat--ewoc 0)))))
          (setf (beeper-msg-id older) "pending-live"
                (beeper-msg-sort-num older) (1- beeper-chat--oldest))
          (should (beeper-chat--accepts-p older)))
        ;; The network sends more; `<' brings it.
        (let ((grown (beeper-fake-add-older-messages id 5)))
          (beeper-chat-load-older)
          (beeper-chat-test--wait-loaded)
          (should (gethash (car grown) beeper-chat--nodes))
          (should (equal (beeper-chat-test--ids) (beeper-chat-test--fake-ids id)))
          (beeper-chat-load-older)
          (beeper-chat-test--wait-loaded)
          (should beeper-chat--backfill-p))
        ;; Then it has no more; `M-g <' on the first message asks once.
        (beeper-chat-test--fully-paginated id t)
        (beeper-chat--goto-node (ewoc-nth beeper-chat--ewoc 0))
        (beeper-fake-clear-requests)
        (beeper-chat-goto-first-message)
        (beeper-chat-test--wait-loaded)
        (should (= (length (beeper-chat-test--page-requests id)) 1))
        (should (eq (beeper-chat-history-state) 'start))))))

(ert-deftest beeper-chat-test-redraw-keeps-mark ()
  "Redrawing a message keeps the mark in it where it was, as point."
  (beeper-chat-test--in-big-chat (id)
    (let* ((node (ewoc-nth beeper-chat--ewoc 5))
           (mark-at (+ (ewoc-location node) 3))
           (point-at (+ (ewoc-location (ewoc-nth beeper-chat--ewoc 7)) 2)))
      (push-mark mark-at t)
      (goto-char point-at)
      (beeper-chat--edit-above-input
        (beeper-chat--redraw-node node)
        (beeper-chat--redraw-node (ewoc-nth beeper-chat--ewoc 7)))
      (should (= (mark t) mark-at))
      (should (= (point) point-at)))))

(ert-deftest beeper-chat-test-page-older-to-start ()
  (beeper-chat-test--in-big-chat (id)
    ;; Point stays on its message while pages are inserted above.
    (let* ((node (ewoc-nth beeper-chat--ewoc 5))
           (here (beeper-msg-id (ewoc-data node))))
      (goto-char (1+ (ewoc-location node)))
      (set-window-start (selected-window) (ewoc-location node))
      (beeper-fake-delay 0.1)
      (beeper-chat-load-older)
      (should (eq (beeper-chat-history-state) 'loading))
      (should (string-match-p "Loading older messages" (buffer-string)))
      (beeper-chat-test--wait-loaded)
      (beeper-fake-delay 0)
      (should (= (hash-table-count beeper-chat--nodes) 43))
      (should (equal (beeper-chat-test--id-at-point) here))
      (should (equal (beeper-msg-id (beeper-msg-at-point
                                     (window-start (selected-window))))
                     here))
      (while (not beeper-chat--start-p)
        (beeper-chat-load-older)
        (beeper-chat-test--wait-loaded))
      (should (equal (beeper-chat-test--id-at-point) here)))
    (should (eq (beeper-chat-history-state) 'start))
    (should (string-match-p "Start of history" (buffer-string)))
    (should (beeper-chat-test--ordered-p))
    (should (equal (beeper-chat-test--ids) (beeper-chat-test--fake-ids id)))))

(ert-deftest beeper-chat-test-near-top-loads-older ()
  "Older history loads once point is within the margin of the first message."
  (beeper-chat-test--in-big-chat (id)
    (beeper-chat--goto-node
     (ewoc-nth beeper-chat--ewoc beeper-chat--prefetch-margin))
    (beeper-chat--post-command)
    (should-not beeper-chat--loading)
    (beeper-chat-previous-message)
    (beeper-chat--post-command)
    (should (eq beeper-chat--loading 'older))
    (beeper-chat-test--wait-loaded)
    (should (= (hash-table-count beeper-chat--nodes) 43))))

(ert-deftest beeper-chat-test-near-bottom-loads-newer ()
  "Newer history loads once point, or the window's end, is within the
margin of the last message; never with point in the input."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (all (beeper-chat-test--fake-ids id)))
      (with-current-buffer (beeper-chat-test--open id (nth 40 all))
        (should-not beeper-chat--live-p)
        (beeper-chat--goto-node
         (ewoc-nth beeper-chat--ewoc (- -1 beeper-chat--prefetch-margin)))
        (beeper-chat--post-command)
        (should-not beeper-chat--loading)
        (beeper-chat-next-message)
        (beeper-chat--post-command)
        (should (eq beeper-chat--loading 'newer))
        (beeper-chat-test--wait-loaded)
        (should (= (hash-table-count beeper-chat--nodes) 60))
        ;; In the input, nothing more is fetched, typing or scrolling.
        (goto-char (point-max))
        (set-window-point (selected-window) (point))
        (beeper-chat--post-command)
        (beeper-chat--check-window-edges (selected-window) (current-buffer))
        (should-not beeper-chat--loading)
        ;; Point far from the end, the window showing it: scrolled there.
        (let ((window (selected-window)))
          (beeper-chat--goto-node (ewoc-nth beeper-chat--ewoc 30))
          (set-window-start window (ewoc-location (ewoc-nth beeper-chat--ewoc -1)))
          (beeper-chat--check-window-edges window (current-buffer))
          (should (eq beeper-chat--loading 'newer))
          (beeper-chat-test--wait-loaded)
          (should (= (hash-table-count beeper-chat--nodes) 80)))))))

(ert-deftest beeper-chat-test-open-at-message ()
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (all (beeper-chat-test--fake-ids id))
           (target (nth 40 all)))
      (with-current-buffer (beeper-chat-test--open id target)
        (should (equal (beeper-chat-test--id-at-point) target))
        ;; The page before the target, the target, the page after it.
        (should (equal (beeper-chat-test--ids)
                       (seq-subseq all 21 61)))
        (should-not beeper-chat--live-p)
        ;; Away from the live end, the newest loaded is not the newest.
        (should-not (beeper-chat-live-newest-message))
        ;; A live message is ignored away from the live end.
        (beeper-fake-receive id "Too new for this run")
        (beeper-test-wait-idle)
        (should (= (hash-table-count beeper-chat--nodes) 40))
        ;; Page forward to the live end.
        (while (not beeper-chat--live-p)
          (beeper-chat-load-newer)
          (beeper-chat-test--wait-loaded))
        (should (equal (beeper-chat-test--ids)
                       (seq-subseq (beeper-chat-test--fake-ids id) 21)))
        (should (beeper-chat-test--ordered-p))
        (should (equal (beeper-chat-test--id-at-point) target))
        (should (equal (beeper-msg-id (beeper-chat-live-newest-message))
                       (car (last (beeper-chat-test--ids)))))
        ;; At the live end, live messages are appended.
        (let ((msg (beeper-fake-receive id "Now it is shown")))
          (beeper-test-wait
           (lambda () (equal (car (last (beeper-chat-test--ids)))
                             (alist-get 'id msg))))
          (should (equal (beeper-msg-id (beeper-chat-live-newest-message))
                         (alist-get 'id msg))))))))

(ert-deftest beeper-chat-test-next-message-pages-forward ()
  "Past the last message loaded away from the live end, n loads the next
page, and the n after that moves onto its first message."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (all (beeper-chat-test--fake-ids id)))
      (with-current-buffer (beeper-chat-test--open id (nth 40 all))
        (should-not beeper-chat--live-p)
        (goto-char (point-max))
        (beeper-chat-previous-message)
        (let* ((last (beeper-chat-test--id-at-point))
               (loaded (beeper-chat-test--ids)))
          (should last)
          (beeper-chat-next-message)
          (should beeper-chat--loading)
          (should (equal (beeper-chat-test--id-at-point) last))
          (beeper-chat-test--wait-loaded)
          (beeper-chat-next-message)
          (let ((next (beeper-chat-test--id-at-point)))
            (should next)
            (should-not (member next loaded))
            (should (> (seq-position all next) (seq-position all last)))))))))

(ert-deftest beeper-chat-test-empty-last-page ()
  "With exactly a page left, the page after it is empty and ends paging.
The server's hasMore says only that a full page came."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (all (beeper-chat-test--fake-ids id)))
      ;; The page after the target leaves exactly 20.
      (with-current-buffer (beeper-chat-test--open id (nth (- (length all) 41) all))
        (beeper-chat-load-newer)
        (beeper-chat-test--wait-loaded)
        (should (equal (car (last (beeper-chat-test--ids))) (car (last all))))
        (should-not beeper-chat--live-p)
        (let ((ids (beeper-chat-test--ids)))
          (beeper-chat-load-newer)
          (beeper-chat-test--wait-loaded)
          (should beeper-chat--live-p)
          (should (equal (beeper-chat-test--ids) ids)))
        (should (equal (beeper-msg-id (beeper-chat-live-newest-message))
                       (car (last all))))
        (let ((msg (beeper-fake-receive id "After the empty page")))
          (beeper-test-wait
           (lambda () (equal (car (last (beeper-chat-test--ids)))
                             (alist-get 'id msg)))))))))

(ert-deftest beeper-chat-test-change-time ()
  "A change taken in tells when its event came."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (times nil)
           (beeper-chat-message-functions
            (list (lambda (_old new)
                    (push (cons (beeper-msg-id new) beeper-chat-change-time)
                          times)))))
      (with-current-buffer (beeper-chat-test--open id)
        (let* ((before (float-time))
               (msg-id (alist-get 'id (beeper-fake-receive id "Hello"))))
          (beeper-test-wait (lambda () (assoc msg-id times)))
          (let ((time (cdr (assoc msg-id times))))
            (should (numberp time))
            (should (<= before time (float-time)))))
        (should-not beeper-chat-change-time)))))

(ert-deftest beeper-chat-test-goto-message ()
  (beeper-chat-test--in-big-chat (id)
    (let ((all (beeper-chat-test--fake-ids id))
          (start (beeper-chat-test--id-at-point)))
      ;; Loaded: point moves and the mark records where it was.
      (beeper-chat-goto-message (nth 120 all))
      (should (equal (beeper-chat-test--id-at-point) (nth 120 all)))
      (should (equal (beeper-msg-id (beeper-msg-at-point (mark t))) start))
      (beeper-chat-jump-back)
      (should (equal (beeper-chat-test--id-at-point) start))
      ;; Not loaded: the buffer is reloaded around it.
      (beeper-chat-goto-message (nth 3 all))
      (beeper-test-wait
       (lambda () (equal (beeper-chat-test--id-at-point) (nth 3 all))))
      (should-not beeper-chat--live-p)
      (should beeper-chat--start-p)
      ;; Back loads the run around where the jump started.
      (beeper-chat-jump-back)
      (beeper-test-wait
       (lambda () (equal (beeper-chat-test--id-at-point) start))))))

;;;; Insertion and live events

(ert-deftest beeper-chat-test-overlap-and-middle ()
  (beeper-chat-test--in-big-chat (id)
    (let ((before (beeper-chat-test--ids))
          (requests (length (beeper-fake-requests))))
      ;; The newest page overlaps what is loaded: nothing doubles.
      (beeper-chat--merge-newest)
      (beeper-test-wait
       (lambda () (> (length (beeper-fake-requests)) requests)))
      (beeper-test-wait-idle)
      (should (equal (beeper-chat-test--ids) before))
      ;; A message missing from the middle goes back to its place.
      (let* ((node (ewoc-nth beeper-chat--ewoc 15))
             (msg (ewoc-data node)))
        (beeper-chat--delete (beeper-msg-id msg))
        (should-not (member (beeper-msg-id msg) (beeper-chat-test--ids)))
        (beeper-chat--apply-upsert msg)
        (should (equal (beeper-chat-test--ids) before))
        ;; And again, near the start.
        (setq msg (ewoc-data (ewoc-nth beeper-chat--ewoc 1)))
        (beeper-chat--delete (beeper-msg-id msg))
        (beeper-chat--apply-upsert msg)
        (should (equal (beeper-chat-test--ids) before)))
      ;; A message older than the run is not let in.
      (let ((old (beeper-api-msg
                  (car (beeper-fake-messages beeper-chat--id)))))
        (beeper-chat--apply-upsert old)
        (should (equal (beeper-chat-test--ids) before))))))

(ert-deftest beeper-chat-test-live-delete ()
  (beeper-chat-test--in-big-chat (id)
    (let ((last-id (car (last (beeper-chat-test--ids)))))
      (beeper-fake-emit `((type . "message.deleted") (chatID . ,id)
                          (ids . [,last-id])))
      (beeper-test-wait
       (lambda () (not (gethash last-id beeper-chat--nodes))))
      (should (= (hash-table-count beeper-chat--nodes) 22)))))

(ert-deftest beeper-chat-test-reaction-removed ()
  (beeper-chat-test--in-big-chat (id)
    (let ((has-reaction
           (lambda (msg-id)
             (let ((node (gethash msg-id beeper-chat--nodes)))
               (and node (beeper-msg-reactions (ewoc-data node))))))
          (target (car (last (beeper-chat-test--ids)))))
      (beeper-api-react id target "👍")
      (beeper-test-wait (lambda () (funcall has-reaction target)))
      (beeper-fake-clear-requests)
      ;; The removal arrives as message.deleted of the event ID.
      (beeper-api-unreact id target "👍")
      (beeper-test-wait
       (lambda () (not (funcall has-reaction target))))
      (should (gethash target beeper-chat--nodes))
      (should (cl-some (lambda (r)
                         (string-match-p "/messages/\\$"
                                         (plist-get r :path)))
                       (beeper-fake-requests))))))

(ert-deftest beeper-chat-test-reply-target ()
  (beeper-chat-test--in-big-chat (id)
    ;; 4422 replies to 4219, far older than what is loaded.
    (should (gethash "4422" beeper-chat--nodes))
    (should-not (gethash "4219" beeper-chat--nodes))
    (beeper-test-wait
     (lambda () (beeper-msg-p (gethash "4219" beeper-chat--targets))))
    (should (= (hash-table-count beeper-chat--waiting) 0))
    (let ((text (beeper-chat-test--node-text "4422")))
      (should (string-match-p "↳" text))
      (should-not (string-match-p "Reply to an earlier message" text)))
    ;; A loaded target is used without a request; M-g r jumps there.
    (beeper-chat--goto-node (gethash "4427" beeper-chat--nodes))
    (beeper-chat-goto-reply-target)
    (should (equal (beeper-chat-test--id-at-point) "4416"))))

(ert-deftest beeper-chat-test-typing ()
  (beeper-chat-test--in-big-chat (id :patched t)
    (let* ((others (seq-remove #'beeper-user-self-p
                               (beeper-chat-participants (beeper-store-chat id))))
           (a (nth 0 others))
           (b (nth 1 others)))
      (beeper-fake-typing id (beeper-user-id a) t)
      (beeper-test-wait
       (lambda () (string-match-p (concat (regexp-quote (beeper-user-name a))
                                          " is typing…")
                                  (buffer-string))))
      (beeper-fake-typing id (beeper-user-id b) t)
      (beeper-test-wait
       (lambda () (string-match-p " and .* are typing…" (buffer-string))))
      (beeper-fake-typing id (beeper-user-id a) nil)
      (beeper-fake-typing id (beeper-user-id b) nil)
      (beeper-test-wait
       (lambda () (not (string-match-p "typing…" (buffer-string)))))
      (should (= beeper-chat--input-start
                 (- (point-max) (length beeper-input-prompt)))))))

(ert-deftest beeper-chat-test-hidden-buffer-takes-in ()
  "A buffer shown in no window takes a live message in on its idle timer."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (buffer (beeper-chat-test--open id)))
      (switch-to-buffer (get-buffer-create "*other*"))
      (let ((msg-id (alist-get 'id (beeper-fake-receive id "While hidden"))))
        (with-current-buffer buffer
          (beeper-test-wait (lambda () (gethash msg-id beeper-chat--nodes)))
          (should-not (beeper-chat--pending-p))
          (should (string-search "While hidden" (buffer-string))))
        (should-not (get-buffer-window buffer t))
        (switch-to-buffer buffer)
        (run-hook-with-args 'window-buffer-change-functions (selected-window))
        (with-current-buffer buffer
          (should (equal (car (last (beeper-chat-test--ids))) msg-id)))))))

(ert-deftest beeper-chat-test-redraw-keeps-point-in-text ()
  "A reaction drawn below a message's text leaves point where it was in it."
  (beeper-chat-test--in-big-chat (id)
    (let* ((target (car (last (beeper-chat-test--ids))))
           (node (gethash target beeper-chat--nodes))
           (text (beeper-msg-text (ewoc-data node))))
      (goto-char (ewoc-location node))
      (search-forward text)
      (goto-char (- (point) (/ (length text) 2)))
      (let ((around (buffer-substring (point) (+ (point) 3))))
        (beeper-api-react id target "👍")
        (beeper-test-wait
         (lambda () (beeper-msg-reactions
                     (ewoc-data (gethash target beeper-chat--nodes)))))
        (should (equal (buffer-substring (point) (+ (point) 3)) around))
        (should (equal (buffer-substring (window-point) (+ (window-point) 3))
                       around))))))

(ert-deftest beeper-chat-test-hidden-buffer-keeps-window-point ()
  "Showing again a buffer changed while hidden puts point where it was.
That is the point the window kept, in a message redrawn meanwhile or
in the input below messages added."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (buffer (beeper-chat-test--open id))
           (window (selected-window))
           (target nil)
           (around nil))
      (with-current-buffer buffer
        (setq target (car (last (beeper-chat-test--ids))))
        (let* ((node (gethash target beeper-chat--nodes))
               (text (beeper-msg-text (ewoc-data node))))
          (goto-char (ewoc-location node))
          (search-forward text)
          (goto-char (- (point) (/ (length text) 2)))
          (set-window-point window (point))
          (setq around (buffer-substring (point) (+ (point) 3)))))
      (switch-to-buffer (get-buffer-create "*other*"))
      ;; Only the window's marker keeps the place.
      (with-current-buffer buffer (goto-char (point-max)))
      (beeper-api-react id target "👍")
      (with-current-buffer buffer
        (beeper-test-wait
         (lambda () (beeper-msg-reactions
                     (ewoc-data (gethash target beeper-chat--nodes))))))
      (switch-to-buffer buffer)
      (should (equal (buffer-substring (window-point) (+ (window-point) 3))
                     around))
      ;; In the input, past messages that came while hidden.
      (goto-char (point-max))
      (insert "draft text")
      (backward-char 4)
      (let ((offset (- (point) beeper-chat--input-start)))
        (switch-to-buffer (get-buffer-create "*other*"))
        (with-current-buffer buffer (goto-char (point-min)))
        (let ((msg-id (alist-get 'id (beeper-fake-receive id "While hidden"))))
          (with-current-buffer buffer
            (beeper-test-wait (lambda () (gethash msg-id beeper-chat--nodes)))))
        (switch-to-buffer buffer)
        (should (= (- (window-point) beeper-chat--input-start) offset))))))

;;;; Shown messages

(ert-deftest beeper-chat-test-shows-message ()
  "A loaded message is shown where it is; a new one at the history's end."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (asked nil)
           (visible t))
      (cl-letf (((symbol-function 'beeper-chat--visible-p)
                 (lambda (pos _window) (push pos asked) visible)))
        (with-current-buffer (beeper-chat-test--open id)
          (set-window-buffer (selected-window) (current-buffer))
          (should beeper-chat--live-p)
          (let* ((window (selected-window))
                 (node (ewoc-nth beeper-chat--ewoc 0))
                 (loaded (beeper-msg-id (ewoc-data node))))
            (should (beeper-chat-shows-message-p loaded window))
            (should (= (car asked) (beeper-chat--message-start node)))
            (should (beeper-chat-shows-message-p "not-yet-here" window))
            (should (= (car asked) (beeper-chat--history-end)))
            (setq visible nil)
            (should-not (beeper-chat-shows-message-p "not-yet-here" window))))
        ;; Away from the live end a new message does not go in the buffer.
        (setq asked nil visible t)
        (let ((target (nth 40 (beeper-chat-test--fake-ids id))))
          (with-current-buffer (beeper-chat-test--open id target)
            (set-window-buffer (selected-window) (current-buffer))
            (should-not beeper-chat--live-p)
            (should-not (beeper-chat-shows-message-p "not-yet-here"
                                                     (selected-window)))
            (should-not asked)))
        ;; Not a chat buffer.
        (with-temp-buffer
          (set-window-buffer (selected-window) (current-buffer))
          (should-not (beeper-chat-shows-message-p "m1" (selected-window))))))))

;;;; Marking read

(defun beeper-chat-test--unread-from-others ()
  "Return the loaded unread messages from someone else, oldest first."
  (let ((read (beeper-chat--last-read-num (beeper-chat-buffer-chat))))
    (seq-filter (lambda (m) (and (not (beeper-msg-sender-p m))
                                 (not (beeper-msg-hidden-p m))
                                 (> (beeper-msg-sort-num m) read)))
                (beeper-chat-test--msgs))))

(defun beeper-chat-test--read-ids ()
  "Return the message IDs the fake was asked to mark read through, in order."
  (mapcar (lambda (r) (alist-get 'messageID (plist-get r :body)))
          (seq-filter (lambda (r) (string-suffix-p "/read" (plist-get r :path)))
                      (beeper-test-writes))))

(ert-deftest beeper-chat-test-auto-mark-read-as-far-as-point ()
  "A chat is marked read through the message point reached, then further.
What is in view below point is not read."
  (beeper-chat-test--with-fake t
    (let* ((beeper-chat-auto-mark-read t)
           (beeper-chat--read-delay 3600)
           (id (beeper-chat-test--big-chat)))
      (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
                ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
        (beeper-fake-clear-requests)
        (with-current-buffer (beeper-chat-test--open id)
          (let* ((unread (beeper-chat-test--unread-from-others))
                 (first (nth 0 unread))
                 (second (nth 1 unread))
                 (before (beeper-chat-unread-count (beeper-store-chat id)))
                 (node-of (lambda (msg) (gethash (beeper-msg-id msg)
                                                 beeper-chat--nodes)))
                 (goto (lambda (msg)
                         (goto-char (beeper-chat--message-start
                                     (funcall node-of msg)))
                         (beeper-chat--post-command))))
            (should (> (length unread) 2))
            ;; Opened at the first unread message: it alone is read,
            ;; though every message is in view.
            (should (equal (beeper-chat-test--id-at-point) (beeper-msg-id first)))
            (should beeper-chat--read-timer)
            (beeper-test-no-writes)
            (beeper-test-run-timer beeper-chat--read-timer)
            (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
            (should (equal (beeper-chat-test--read-ids)
                           (list (beeper-msg-id first))))
            (beeper-test-wait
             (lambda () (< (beeper-chat-unread-count (beeper-store-chat id))
                           before)))
            ;; On to the second: read through it.
            (funcall goto second)
            (beeper-test-run-timer beeper-chat--read-timer)
            (beeper-test-wait
             (lambda () (= (length (beeper-chat-test--read-ids)) 2)))
            (should (equal (cadr (beeper-chat-test--read-ids))
                           (beeper-msg-id second)))
            ;; Back to the first marks nothing again.
            (funcall goto first)
            (when beeper-chat--read-timer
              (beeper-test-run-timer beeper-chat--read-timer))
            (beeper-test-wait-idle)
            (should (= (length (beeper-chat-test--read-ids)) 2))
            ;; On the separators above a message, it is not reached yet.
            (let ((node (funcall node-of first)))
              (goto-char (ewoc-location node))
              (should (< (point) (beeper-chat--message-start node)))
              (should (equal (beeper-chat--point-candidate)
                             (beeper-chat--readable-before
                              (ewoc-prev beeper-chat--ewoc node)))))
            ;; The input reads the rest.
            (goto-char (point-max))
            (beeper-chat--post-command)
            (beeper-test-run-timer beeper-chat--read-timer)
            (beeper-test-wait
             (lambda () (= 0 (beeper-chat-unread-count (beeper-store-chat id)))))
            (should (equal (car (last (beeper-chat-test--read-ids)))
                           (beeper-msg-id (car (last unread)))))
            ;; Nothing left unread: no timer again.
            (beeper-chat--post-command)
            (should-not beeper-chat--read-timer)))))))

(ert-deftest beeper-chat-test-auto-mark-read-arrived-in-view ()
  "A message arriving in view is read, wherever point is; out of view it is not."
  (beeper-chat-test--with-fake nil
    (let* ((beeper-chat-auto-mark-read t)
           (beeper-chat--read-delay 3600)
           (visible nil)
           (id (beeper-chat-test--big-chat)))
      (cl-letf (((symbol-function 'beeper-chat--visible-p)
                 (lambda (&rest _) visible))
                ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
        (with-current-buffer (beeper-chat-test--open id)
          (let ((first (beeper-chat-test--id-at-point)))
            (beeper-test-run-timer beeper-chat--read-timer)
            (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
            (beeper-fake-clear-requests)
            ;; Out of view: not read.
            (let ((hidden (alist-get 'id (beeper-fake-receive id "Unseen"))))
              (beeper-test-wait (lambda () (gethash hidden beeper-chat--nodes)))
              (should (equal (beeper-chat-test--id-at-point) first))
              (when beeper-chat--read-timer
                (beeper-test-run-timer beeper-chat--read-timer))
              (beeper-test-wait-idle)
              (should-not (beeper-chat-test--read-ids))
              (should-not beeper-chat--read-arrived))
            ;; In view: read through it, point still on the first.
            (setq visible t)
            (let ((seen (alist-get 'id (beeper-fake-receive id "Seen"))))
              (beeper-test-wait (lambda () (gethash seen beeper-chat--nodes)))
              (should (equal (beeper-chat-test--id-at-point) first))
              (beeper-test-run-timer beeper-chat--read-timer)
              (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
              (should (equal (beeper-chat-test--read-ids) (list seen))))))))))

(ert-deftest beeper-chat-test-no-auto-mark-read-when-off ()
  (beeper-chat-test--with-fake nil
    (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
              ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
      (let ((beeper-chat-auto-mark-read nil)
            (id (beeper-chat-test--big-chat)))
        (beeper-fake-clear-requests)
        (with-current-buffer (beeper-chat-test--open id)
          (beeper-chat--post-command)
          (beeper-chat--on-selection (selected-window))
          (beeper-chat--on-focus-change)
          (beeper-fake-receive id "Another one")
          (beeper-test-wait-idle beeper-chat--read-delay)
          (should-not beeper-chat--read-timer)
          (should (null (beeper-test-writes))))))))

;; The Discord bridge turns a receipt on an event Discord has no message
;; for, as someone joining, into marking the whole channel read.
(defun beeper-chat-test--receive-join (chat-id)
  "Have the fake deliver someone joining CHAT-ID; return the event's ID."
  (let* ((chat (gethash chat-id beeper-fake--chats))
         (msg (beeper-fake--new-message chat :sender "@joiner:beeper.local"
                                        :text "Joiner joined the chat"
                                        :type "MEMBERSHIP")))
    (beeper-fake--append-message chat msg)
    (beeper-fake--emit-message msg)
    (alist-get 'id msg)))

(defun beeper-chat-test--receive-then-join (chat-id)
  "Deliver a message then someone joining CHAT-ID, wait for both.
Return the message's ID."
  (let ((text (alist-get 'id (beeper-fake-receive chat-id "Hello")))
        (join (beeper-chat-test--receive-join chat-id)))
    (beeper-test-wait (lambda () (and (gethash text beeper-chat--nodes)
                                      (gethash join beeper-chat--nodes))))
    text))

(ert-deftest beeper-chat-test-auto-mark-read-skips-join ()
  "A chat is marked read through the message before someone joining.
A stock server gives the join no type, a patched one MEMBERSHIP."
  (dolist (patched '(nil t))
    (beeper-chat-test--with-fake patched
      (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
                ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
        (let ((beeper-chat-auto-mark-read t)
              (beeper-chat--read-delay 3600)
              (id (beeper-chat-test--big-chat)))
          (with-current-buffer (beeper-chat-test--open id)
            (let ((text (beeper-chat-test--receive-then-join id)))
              (goto-char (point-max))
              (beeper-fake-clear-requests)
              (beeper-chat--post-command)
              (beeper-test-run-timer beeper-chat--read-timer)
              (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
              (should (equal (beeper-chat-test--read-ids) (list text))))))))))

(ert-deftest beeper-chat-test-explicit-mark-read-skips-join ()
  "The command marks read through the message before someone joining."
  (dolist (patched '(nil t))
    (beeper-chat-test--with-fake patched
      (let ((beeper-chat-auto-mark-read nil)
            (id (beeper-chat-test--big-chat)))
        (with-current-buffer (beeper-chat-test--open id)
          (let ((text (beeper-chat-test--receive-then-join id)))
            (beeper-fake-clear-requests)
            (beeper-chat-mark-read)
            (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
            (should (equal (beeper-chat-test--read-ids) (list text)))))))))

(defun beeper-chat-test--shows-join-p ()
  "Return non-nil if the buffer shows the join of `beeper-chat-test--receive-join'."
  (save-excursion
    (goto-char (point-min))
    (search-forward "Joiner joined the chat" nil t)))

(ert-deftest beeper-chat-test-hide-membership ()
  "Joins are drawn or not as `beeper-chat-show-membership' says, at once.
Moving by message passes over a join not drawn.  A stock server gives
a join no type, so it is drawn either way."
  (dolist (patched '(t nil))
    (beeper-chat-test--in-big-chat (id :patched patched)
      (let ((text (beeper-chat-test--receive-then-join id)))
        (should (beeper-chat-test--shows-join-p))
        (unwind-protect
            (progn
              (customize-set-variable 'beeper-chat-show-membership nil)
              (if (not patched)
                  (progn (beeper-test-wait-idle)
                         (should (beeper-chat-test--shows-join-p)))
                (beeper-test-wait
                 (lambda () (not (beeper-chat-test--shows-join-p))))
                (goto-char (beeper-chat--message-start
                            (gethash text beeper-chat--nodes)))
                (beeper-chat-next-message)
                (should (equal (beeper-chat-test--id-at-point) text))
                (goto-char (point-max))
                (beeper-chat-previous-message)
                (should (equal (beeper-chat-test--id-at-point) text))))
          (customize-set-variable 'beeper-chat-show-membership t))
        (beeper-test-wait #'beeper-chat-test--shows-join-p)))))

;;;; Read receipts

(defun beeper-chat-test--titled (title)
  "Return the ID of the listed chat called TITLE."
  (beeper-chat-id (seq-find (lambda (c) (equal (beeper-chat-title c) title))
                            (beeper-store-listed-chats))))

(defun beeper-chat-test--shown-status (id)
  "Return the send status drawn on message ID, or nil if none is."
  (let* ((node (gethash id beeper-chat--nodes))
         (next (ewoc-next beeper-chat--ewoc node))
         (start (ewoc-location node))
         (end (if next (ewoc-location next) beeper-chat--input-start))
         (pos (text-property-not-all start end 'beeper-msg-status nil)))
    (and pos (get-text-property pos 'beeper-msg-status))))

(defun beeper-chat-test--status-words (id)
  "Return the description of the send status of message ID."
  (beeper-msg-describe-status (ewoc-data (gethash id beeper-chat--nodes))
                              (beeper-chat--ctx)))

(defun beeper-chat-test--send-own (chat-id text)
  "Have the fake deliver the user's own message TEXT in CHAT-ID; return its ID.
It is sent from elsewhere, as from another device."
  (let* ((chat (gethash chat-id beeper-fake--chats))
         (msg (beeper-fake--new-message chat :sender (beeper-fake--self-id chat)
                                        :text text :type "TEXT" :own t)))
    (beeper-fake--append-message chat msg)
    (beeper-fake--emit-message msg)
    (alist-get 'id msg)))

(ert-deftest beeper-chat-test-read-through-receipt ()
  "An own message is read once a receipt is on it or on a later message.
The server gives another person's `seen' only to the newest message
they read."
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-test--titled "Eleanor Shaw"))
          (eleanor "@whatsapp_15550100201:local-whatsapp.localhost"))
      (with-current-buffer (beeper-chat-test--open id)
        ;; Her receipt is on 4105; 4103, before it, names only the user.
        (should-not (beeper-chat--readers-of (ewoc-data (gethash "4103" beeper-chat--nodes))))
        (should (eq (beeper-chat-test--shown-status "4103") 'read))
        (should (eq (beeper-chat-test--shown-status "4105") 'read))
        (should (equal (beeper-chat-test--status-words "4103")
                       "Read by Eleanor Shaw"))
        ;; Two more from the user, unread until her receipt reaches the
        ;; second: the first is then read too, though nothing says so of
        ;; it, and the receipt that left 4105 still reads 4103 and 4105.
        (let ((a (beeper-chat-test--send-own id "First"))
              (b (beeper-chat-test--send-own id "Second")))
          (beeper-test-wait (lambda () (gethash b beeper-chat--nodes)))
          (beeper-test-wait-idle)
          (should (eq (beeper-chat-test--shown-status a) 'sent))
          (should (eq (beeper-chat-test--shown-status b) 'sent))
          (beeper-fake-read-by id eleanor b)
          (beeper-test-wait (lambda () (eq (beeper-chat-test--shown-status a) 'read)))
          (should-not (beeper-chat--readers-of (ewoc-data (gethash a beeper-chat--nodes))))
          (should (eq (beeper-chat-test--shown-status b) 'read))
          (should (eq (beeper-chat-test--shown-status "4103") 'read))
          (should (equal (beeper-chat-test--status-words a)
                         "Read by Eleanor Shaw")))))))

(ert-deftest beeper-chat-test-read-receipts-in-group ()
  "In a group, each own message is read by those whose receipt reached it."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           ;; The newest 60 messages, not just those around the unread.
           (beeper-chat-open-position 'end)
           (chat (beeper-store-chat id))
           (name (lambda (pid) (beeper-user-name
                                (seq-find (lambda (u) (equal (beeper-user-id u) pid))
                                          (beeper-chat-participants chat)))))
           (r1 "@whatsapp_15550100213:local-whatsapp.localhost")
           (r2 "@whatsapp_15550100215:local-whatsapp.localhost"))
      (with-current-buffer (beeper-chat-test--open id)
        ;; Both receipts are on 4433, the newest own message: every own
        ;; message loaded is read by both.
        (let ((own (seq-filter (lambda (m) (and (beeper-msg-sender-p m)
                                                (not (beeper-msg-hidden-p m))))
                               (beeper-chat-test--msgs))))
          (should (> (length own) 5))
          (dolist (msg own)
            (should (eq (beeper-chat-test--shown-status (beeper-msg-id msg)) 'read))))
        (should (equal (beeper-chat-test--status-words "4393")
                       (concat "Read by " (funcall name r2) ", " (funcall name r1))))
        ;; One receipt moves on to a new message: that one is read by
        ;; that reader alone, and drawing it again redraws only the own
        ;; messages it newly reached, not the whole history.
        (let ((a (beeper-chat-test--send-own id "New mockup")))
          (beeper-test-wait (lambda () (gethash a beeper-chat--nodes)))
          (beeper-test-wait-idle)
          (should (eq (beeper-chat-test--shown-status a) 'sent))
          (let ((printed 0))
            (cl-letf* ((print (symbol-function 'beeper-chat--print))
                       ((symbol-function 'beeper-chat--print)
                        (lambda (msg) (cl-incf printed) (funcall print msg))))
              (beeper-fake-read-by id r1 a)
              (beeper-test-wait (lambda () (eq (beeper-chat-test--shown-status a) 'read))))
            (should (<= printed 3)))
          (should (equal (beeper-chat-test--status-words a)
                         (concat "Read by " (funcall name r1))))
          (should (equal (beeper-chat-test--status-words "4433")
                         (concat "Read by " (funcall name r1) ", " (funcall name r2)))))))))

;;;; Chats never read

(defun beeper-chat-test--unread-count-to (chat-id n)
  "Make the stored chat CHAT-ID count N unread messages."
  (let ((chat (copy-sequence (beeper-store-chat chat-id))))
    (setf (beeper-chat-unread-count chat) n)
    (puthash chat-id chat beeper-store--chats)))

(defun beeper-chat-test--forget-read-position (chat-id)
  "Take CHAT-ID's read position away on the fake, and refetch the chat."
  (beeper-fake--set (gethash chat-id beeper-fake--chats) 'lastReadMessageSortKey "0")
  (beeper-store-refresh-chat chat-id)
  (beeper-test-wait
   (lambda () (null (beeper-chat-last-read-sort-key (beeper-store-chat chat-id))))))

(defun beeper-chat-test--from-others (chat-id)
  "Return the IDs of the buffer's shown messages from others in CHAT-ID."
  (mapcar #'beeper-msg-id
          (seq-filter (lambda (m) (and (equal (beeper-msg-chat-id m) chat-id)
                                       (not (beeper-msg-sender-p m))
                                       (not (beeper-msg-hidden-p m))))
                      (beeper-chat-test--msgs))))

(defun beeper-chat-test--unread-ids ()
  "Return the IDs of the buffer's messages shown unread."
  (mapcar #'beeper-msg-id
          (seq-filter #'beeper-chat--unread-p (beeper-chat-test--msgs))))

(ert-deftest beeper-chat-test-never-read-request ()
  "A chat with unread messages but no read position has them shown unread.
The message request from +1 555-0134 was never read: the server gives
no read position and no isUnread, only its unread count."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--titled "+1 555-0134"))
           (chat (beeper-store-chat id)))
      (should (= (beeper-chat-unread-count chat) 2))
      (should-not (beeper-chat-last-read-sort-key chat))
      (with-current-buffer (beeper-chat-test--open id)
        (should (equal (beeper-chat-test--ids) '("4153" "4154")))
        (should (equal (beeper-chat-test--unread-ids) '("4153" "4154")))
        (should (= (how-many "New messages" (point-min) (point-max)) 1))
        (should (equal (beeper-chat-test--unread-separator-at) "4153"))
        ;; Opened at the first unread message, and M-g u goes back there.
        (should (equal (beeper-chat-test--id-at-point) "4153"))
        (goto-char (point-max))
        (beeper-chat-goto-first-unread)
        (should (equal (beeper-chat-test--id-at-point) "4153"))))))

(ert-deftest beeper-chat-test-never-read-opens-at-start ()
  "A long chat with no read position loads from its start, all unread.
Every message from others is unread, whatever the unread count."
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-test--big-chat)))
      (beeper-chat-test--forget-read-position id)
      (beeper-chat-test--unread-count-to id 1)
      (beeper-fake-clear-requests)
      (with-current-buffer (beeper-chat-test--open id)
        (let ((others (beeper-chat-test--from-others id)))
          (should beeper-chat--start-p)
          (should-not beeper-chat--live-p)
          (should (equal (beeper-chat-test--ids)
                         (seq-take (beeper-chat-test--fake-ids id) 20)))
          (should-not (beeper-chat-test--newest-page-requests id))
          (should (equal (beeper-chat-test--unread-ids) others))
          (should (equal (beeper-chat-test--unread-separator-at) (car others)))
          (should (equal (beeper-chat-test--id-at-point) (car others))))))))

(ert-deftest beeper-chat-test-never-read-member ()
  "A merged chat's member with no read position has all of it unread."
  (beeper-chat-test--with-merged (merged id wa signal)
    (beeper-chat-test--forget-read-position wa)
    (beeper-chat-test--unread-count-to wa 1)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (let ((others (beeper-chat-test--from-others wa)))
        (should others)
        (should (cl-subsetp others (beeper-chat-test--unread-ids)
                            :test #'equal))
        (should (= (how-many "New messages" (point-min) (point-max)) 1))))))

;;;; Jumps

(defun beeper-chat-test--first-shown-id ()
  "Return the ID of the oldest message shown in the buffer."
  (beeper-msg-id (ewoc-data (beeper-chat--shown-node
                             (ewoc-nth beeper-chat--ewoc 0) #'ewoc-next))))

(defun beeper-chat-test--last-shown-id ()
  "Return the ID of the newest message shown in the buffer."
  (beeper-msg-id (ewoc-data (beeper-chat--shown-node
                             (ewoc-nth beeper-chat--ewoc -1) #'ewoc-prev))))

(defun beeper-chat-test--first-on (chat-id day)
  "Return the ID of CHAT-ID's first shown message on DAY or after it."
  (let ((bound (car (beeper-chat--day-bounds day))))
    (beeper-msg-id
     (seq-find (lambda (m) (and (not (beeper-msg-hidden-p m))
                                (>= (* 1000 (beeper-msg-time m)) bound)))
               (mapcar #'beeper-api-msg (beeper-fake-messages chat-id))))))

(ert-deftest beeper-chat-test-goto-date ()
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (msgs (mapcar #'beeper-api-msg (beeper-fake-messages id)))
           (day (format-time-string "%F" (beeper-msg-time (nth 50 msgs))))
           (first-day (format-time-string "%F" (beeper-msg-time (car msgs))))
           (before (format-time-string
                    "%F" (time-subtract (beeper-msg-time (car msgs)) (* 9 86400))))
           (after (format-time-string
                   "%F" (time-add (beeper-msg-time (car (last msgs))) (* 3 86400)))))
      (with-current-buffer (beeper-chat-test--open id)
        ;; The first message of the day.
        (beeper-chat-goto-date day)
        (beeper-test-wait
         (lambda () (and (null beeper-chat--loading)
                         (equal (beeper-chat-test--id-at-point)
                                (beeper-chat-test--first-on id day)))))
        ;; A day with nothing: the first message after it, reported as
        ;; progress with the day gone to.
        (let* ((progress nil)
               (beeper-report-functions
                (list (lambda (action status _text props)
                        (when (and (eq action 'jump) (eq status 'progress))
                          (push (plist-get props :date) progress))
                        nil))))
          (beeper-chat-goto-date before)
          (beeper-test-wait
           (lambda () (and (null beeper-chat--loading)
                           (equal (beeper-chat-test--id-at-point)
                                  (beeper-chat-test--first-on id first-day)))))
          (should (equal progress (list first-day))))
        (should (member (format "No messages on %s; going to %s" before first-day)
                        beeper-test-messages))
        ;; Nothing after the day either.
        (let ((here (point)))
          (beeper-chat-goto-date after)
          (beeper-test-wait
           (lambda () (member (format "No messages on or after %s" after)
                              beeper-test-messages)))
          (should (= (point) here)))))))

(ert-deftest beeper-chat-test-read-date ()
  "A date without a year is in the current year, even when past."
  (defvar org-read-date-popup-calendar)
  (require 'org)
  (let ((org-read-date-popup-calendar nil))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "jan 1")))
      (should (equal (beeper-chat--read-date)
                     (format-time-string "%Y-01-01"))))))

(ert-deftest beeper-chat-test-goto-first-and-last ()
  "M-g < loads the oldest messages at once, M-g > the newest again."
  (beeper-chat-test--in-big-chat (id)
    (should-not beeper-chat--start-p)
    (beeper-fake-clear-requests)
    (beeper-chat-goto-first-message)
    (beeper-test-wait (lambda () (and (null beeper-chat--loading)
                                      beeper-chat--start-p)))
    (should (cl-some (lambda (r)
                       (and (beeper-chat-test--after-request-p r)
                            (equal (beeper-chat-test--cursor r)
                                   beeper-chat--before-all)))
                     (beeper-fake-requests)))
    (should (equal (beeper-chat-test--ids)
                   (seq-take (beeper-chat-test--fake-ids id) 20)))
    (should (equal (beeper-chat-test--id-at-point)
                   (beeper-chat-test--first-shown-id)))
    ;; The start of history line, drawn after point was placed, is
    ;; in view.
    (should (eq (window-buffer (selected-window)) (current-buffer)))
    (should (= (window-start (selected-window)) (point-min)))
    (should-not beeper-chat--live-p)
    ;; At the start, on the oldest, the server is asked again.
    (beeper-fake-clear-requests)
    (beeper-chat-goto-first-message)
    (beeper-chat-test--wait-loaded)
    (should (beeper-chat-test--page-requests id))
    (should beeper-chat--start-p)
    ;; The newest is loaded again.
    (beeper-chat-goto-last-message)
    (beeper-test-wait (lambda () (and (null beeper-chat--loading)
                                      beeper-chat--live-p)))
    (should (equal (beeper-chat-test--id-at-point)
                   (beeper-chat-test--last-shown-id)))
    (should (equal (beeper-chat-test--last-shown-id)
                   (car (last (beeper-chat-test--fake-ids id)))))))

(ert-deftest beeper-chat-test-goto-first-survives-paging ()
  "Paging forward before the oldest messages arrive does not reload the
newest in their place."
  (dolist (command '(beeper-chat-next-message beeper-chat-load-newer))
    (beeper-chat-test--in-big-chat (id)
      (beeper-chat-goto-first-message)
      (should (eq beeper-chat--loading 'newer))
      (should-not (ewoc-nth beeper-chat--ewoc 0))
      (funcall command)
      (beeper-test-wait-idle)
      (should beeper-chat--start-p)
      (should (equal (beeper-chat-test--ids)
                     (seq-take (beeper-chat-test--fake-ids id) 20)))
      (should (equal (beeper-chat-test--id-at-point)
                     (beeper-chat-test--first-shown-id))))))

(ert-deftest beeper-chat-test-goto-first-merged ()
  (beeper-chat-test--with-fake t
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (beeper-fake-clear-requests)
      (beeper-chat-goto-first-message)
      (beeper-test-wait (lambda () (and (null beeper-chat--loading)
                                        beeper-chat--start-p)))
      (should-not (cl-some (lambda (r) (equal (beeper-chat-test--cursor r)
                                              beeper-chat--before-all))
                           (beeper-fake-requests)))
      (should (equal (beeper-chat-test--id-at-point)
                     (beeper-chat-test--first-shown-id))))))

(ert-deftest beeper-chat-test-goto-mention-and-unread ()
  (beeper-chat-test--in-big-chat (id)
    (goto-char (point-min))
    (beeper-chat-goto-next-mention)
    (should (equal (beeper-chat-test--id-at-point) "4436"))
    (goto-char (point-min))
    ;; Your own message before it read the chat up to there.
    (beeper-chat-goto-first-unread)
    (should (equal (beeper-chat-test--id-at-point) "4436"))
    ;; n and p move by message.
    (beeper-chat-next-message)
    (should (equal (beeper-chat-test--id-at-point) "4438"))
    (beeper-chat-previous-message 2)
    (should (equal (beeper-chat-test--id-at-point) "4433"))))

(ert-deftest beeper-chat-test-reopened-hook ()
  "Showing an open chat again runs the hook, unless it goes to a message."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (runs nil)
           (beeper-chat-reopened-hook
            (list (lambda () (push (current-buffer) runs))))
           (buffer (beeper-chat-test--open id)))
      (should-not runs)
      (switch-to-buffer "*scratch*")
      (should (eq (beeper-chat-open id) buffer))
      (should (equal runs (list buffer)))
      (with-current-buffer buffer
        (beeper-chat-open id (car (beeper-chat-test--ids))))
      (should (equal runs (list buffer))))))

(ert-deftest beeper-chat-test-kill-unregisters ()
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (buffer (beeper-chat-test--open id)))
      (should (eq (beeper-chat-open id) buffer))
      (kill-buffer buffer)
      (should-not (beeper-store-chat-buffer id))
      (should-not (memq id (beeper-store-open-chat-ids))))))

(ert-deftest beeper-chat-test-mode-change-unregisters ()
  "A chat buffer put in another mode is no longer the chat's buffer."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (old (beeper-chat-test--open id)))
      (with-current-buffer old (fundamental-mode))
      (should-not (beeper-store-chat-buffer id))
      (let ((new (beeper-chat-test--open id)))
        (should-not (eq new old))
        (should (eq (buffer-local-value 'major-mode new) 'beeper-chat-mode))
        ;; Killing the old buffer now leaves the new one be.
        (kill-buffer old)
        (should (eq (beeper-store-chat-buffer id) new))))))

(defun beeper-chat-test--following-p ()
  "Return t if chat buffers' global hooks are in place, nil if none are.
Signal an error if only some are."
  (let ((in (list (memq #'beeper-chat--on-message-event
                        beeper-store-message-functions)
                  (advice-function-member-p #'beeper-chat--on-focus-change
                                            after-focus-change-function)
                  (memq #'beeper-input--on-window-change
                        (default-value 'window-buffer-change-functions))
                  (memq #'beeper-input--on-state
                        beeper-connection-state-functions))))
    (cond ((cl-every #'identity in) t)
          ((cl-notany #'identity in) nil)
          (t (error "Only some hooks are in place: %S" in)))))

(ert-deftest beeper-chat-test-hooks-follow-last-buffer ()
  "The global hooks of chat buffers go with the last of them."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (other (beeper-chat-id
                   (seq-find (lambda (c) (not (or (equal (beeper-chat-id c) id)
                                                  (beeper-chat-merged-p c))))
                             (beeper-store-listed-chats))))
           (a (beeper-chat-test--open id))
           (b (beeper-chat-open other)))
      (should (beeper-chat-test--following-p))
      (kill-buffer a)
      (should (beeper-chat-test--following-p))
      (with-current-buffer b (fundamental-mode))
      (should-not (beeper-chat-test--following-p))
      (beeper-chat-test--open id)
      (should (beeper-chat-test--following-p))
      ;; The buffer that left the mode, killed, takes nothing away.
      (kill-buffer b)
      (should (beeper-chat-test--following-p)))))

;;;; Regressions

(defun beeper-chat-test--msg (id sort minutes &rest fields)
  "Return a message ID with SORT key, MINUTES after the epoch hour, FIELDS."
  (beeper-api-msg
   (append fields
           `((id . ,id) (chatID . ,beeper-chat--id) (senderID . "@other:x")
             (timestamp . ,(format-time-string
                            "%FT%T.000Z" (+ 1700000000 (* 60 minutes)) t))
             (sortKey . ,(number-to-string sort)) (type . "TEXT")
             (text . ,(concat "Text " id))))))

(ert-deftest beeper-chat-test-point-stays-on-first-message ()
  (beeper-chat-test--in-big-chat (id)
    ;; The first message loses its day separator once older messages
    ;; of the same day are above it.
    (let* ((first (ewoc-nth beeper-chat--ewoc 0))
           (id (beeper-msg-id (ewoc-data first)))
           (end (ewoc-location (ewoc-next beeper-chat--ewoc first))))
      (goto-char (1- end))
      (set-window-start (selected-window) (beeper-chat--message-start first))
      (beeper-chat-load-older)
      (beeper-chat-test--wait-loaded)
      (should (equal (beeper-chat-test--id-at-point) id))
      (should (= (point) (1- (ewoc-location
                              (ewoc-next beeper-chat--ewoc
                                         (gethash id beeper-chat--nodes))))))
      (should (= (window-start (selected-window))
                 (beeper-chat--message-start (gethash id beeper-chat--nodes)))))))

(ert-deftest beeper-chat-test-page-duplicates-by-id ()
  (beeper-chat-test--in-big-chat (id)
    (beeper-chat--reset)
    (let* ((a (beeper-chat-test--msg "x1" 5 1))
           (b (beeper-chat-test--msg "x1" 5 1 '(isUnread . t))))
      (beeper-chat--insert-page (list a b) 'older)
      (should (equal (beeper-chat-test--ids) '("x1")))
      (should (eq (ewoc-data (ewoc-nth beeper-chat--ewoc 0)) b)))))

(ert-deftest beeper-chat-test-one-unread-separator ()
  (beeper-chat-test--in-big-chat (id)
    (beeper-chat--reset)
    (setq beeper-chat--unread-from 5)
    (let ((inhibit-read-only t))
      (beeper-chat--insert-page
       (list (beeper-chat-test--msg "a" 10 2 '(isSender . t)
                                    '(senderID . "@me:x"))
             (beeper-chat-test--msg "b" 11 3))
       'newer)
      (beeper-chat--insert-page (list (beeper-chat-test--msg "c" 8 1)) 'older))
    (should (equal (beeper-chat-test--ids) '("c" "a" "b")))
    (let ((count 0) (start 0) (text (buffer-string)))
      (while (string-match "New messages" text start)
        (cl-incf count)
        (setq start (match-end 0)))
      (should (= count 1)))))

(ert-deftest beeper-chat-test-read-after-redisplay ()
  "A chat opened at its first unread message is read through it.
No command runs: being shown is enough."
  (beeper-chat-test--with-fake nil
    (let ((beeper-chat-auto-mark-read t)
          (id (beeper-chat-test--big-chat)))
      (cl-letf (((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
        (with-current-buffer (beeper-chat-test--open id)
          (beeper-test-wait #'beeper-chat-test--read-ids 2)
          (should (equal (beeper-chat-test--read-ids)
                         (list (beeper-chat-test--id-at-point)))))))))

(ert-deftest beeper-chat-test-read-after-scroll ()
  "A scroll reads as far as it drags point, and no further."
  (beeper-chat-test--with-fake nil
    (let* ((beeper-chat-auto-mark-read t)
           (beeper-chat--read-delay 3600)
           (id (beeper-chat-test--big-chat)))
      (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
                ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
        (with-current-buffer (beeper-chat-test--open id)
          (beeper-test-run-timer beeper-chat--read-timer)
          (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
          (beeper-fake-clear-requests)
          ;; Scrolled, with point left where it was: nothing more.
          (beeper-chat--on-scroll (selected-window) (window-start))
          (when beeper-chat--read-timer
            (beeper-test-run-timer beeper-chat--read-timer))
          (beeper-test-wait-idle)
          (should-not (beeper-chat-test--read-ids))
          ;; Scrolled, dragging point two messages on, with no command.
          (let ((target (nth 1 (beeper-chat-test--unread-from-others))))
            (goto-char (beeper-chat--message-start
                        (gethash (beeper-msg-id target) beeper-chat--nodes)))
            (beeper-chat--on-scroll (selected-window) (window-start))
            (beeper-test-run-timer beeper-chat--read-timer)
            (beeper-test-wait (lambda () (beeper-chat-test--read-ids)))
            (should (equal (beeper-chat-test--read-ids)
                           (list (beeper-msg-id target))))))))))

(ert-deftest beeper-chat-test-short-history-in-view ()
  "A chat opening at its end shows the history above the input.
The window of a new, empty buffer starts where the input then starts,
which must not keep it below the history once that is drawn."
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-id
               (seq-find (lambda (c) (and (zerop (beeper-chat-unread-count c))
                                          (beeper-fake-messages (beeper-chat-id c))))
                         (beeper-store-listed-chats)))))
      (with-current-buffer (beeper-chat-test--open id)
        (should (> (hash-table-count beeper-chat--nodes) 0))
        (should (< (window-start (get-buffer-window)) beeper-chat--input-start))))))

(ert-deftest beeper-chat-test-scroll-loads-after-redisplay ()
  "Scrolling to the top loads older history only once redisplay is over.
Redisplay runs `window-scroll-functions', and text inserted above point
while it runs, such as the loading line, leaves point behind."
  (beeper-chat-test--in-big-chat (id)
    (let ((size (buffer-size)))
      (set-window-start (selected-window) (point-min))
      (beeper-chat--on-scroll (selected-window) (point-min))
      (should-not beeper-chat--loading)
      (should (= (buffer-size) size))
      (beeper-test-wait (lambda () (and (null beeper-chat--loading)
                                        (> (buffer-size) size)))
                        5))))

(ert-deftest beeper-chat-test-failed-page-not-retried ()
  "A failed page says what failed, with the network's reason, and is
asked again only on request."
  (beeper-chat-test--in-big-chat (id)
    (beeper-fake-fail "GET" "/messages\\'" 500 "TOOL_EXECUTION_ERROR" nil nil
                      (beeper-fake-sdk-error "hitEndOfRoomWithState"
                                             "bridge event not found in room"))
    (goto-char (point-min))
    (beeper-chat-load-older)
    (beeper-chat-test--wait-loaded)
    (beeper-test-wait-message
     "Beeper: loading messages failed: bridge event not found in room")
    (beeper-fake-clear-requests)
    (beeper-chat--post-command)
    (beeper-chat--post-command)
    (beeper-test-wait-idle)
    (should-not (beeper-fake-requests))
    ;; An explicit request tries again.
    (beeper-chat-load-older)
    (beeper-chat-test--wait-loaded)
    (should (= (hash-table-count beeper-chat--nodes) 43))))

(ert-deftest beeper-chat-test-open-retried-once-after-server-error ()
  "A server error on opening is asked again once; a second one is reported."
  (beeper-chat-test--with-fake nil
    (let ((id (beeper-chat-test--big-chat))
          ;; Loaded from the newest messages, not at the read position.
          (beeper-chat-open-position 'end)
          (beeper-chat--load-retry-delay 0.1))
      ;; A chat the server has only just made.
      (beeper-fake-fail "GET" "/messages\\'" 500 "TOOL_EXECUTION_ERROR" nil nil
                        (beeper-fake-sdk-error "hitEndOfRoomWithState"
                                               "bridge event not found in room"))
      (with-current-buffer (beeper-chat-open id)
        (beeper-test-wait (lambda () (> (hash-table-count beeper-chat--nodes) 0)))
        (should (>= (length (beeper-chat-test--page-requests id)) 2))
        (should-not (cl-some (lambda (m) (string-search "failed" m))
                             beeper-test-messages))
        ;; Its further pages, so that none takes a failure meant below.
        (beeper-test-wait-idle))
      (kill-buffer (beeper-store-chat-buffer id))
      (beeper-fake-clear-requests)
      (beeper-fake-fail "GET" "/messages\\'" 500 nil nil 2)
      (with-current-buffer (beeper-chat-open id)
        (beeper-test-wait (lambda () (cl-some (lambda (m) (string-prefix-p "Beeper: loading messages failed: " m))
                                              beeper-test-messages)))
        (should (= (length (beeper-chat-test--page-requests id)) 2))
        (should (= (hash-table-count beeper-chat--nodes) 0))
        (should-not beeper-chat--loading)))))

(ert-deftest beeper-chat-test-failed-open-not-filled ()
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (target (nth 40 (beeper-chat-test--fake-ids id))))
      ;; Two failures: one for the page around the target, one for a
      ;; stray fetch of the newest page, should anything make one.
      (beeper-fake-fail "GET" "/messages\\'" 500 nil nil 2)
      (with-current-buffer (beeper-chat-open id target)
        (beeper-test-wait
         (lambda () (and (null beeper-chat--loading)
                         (cl-some (lambda (r) (string-suffix-p
                                               "/messages" (plist-get r :path)))
                                  (beeper-fake-requests)))))
        (beeper-test-settle)
        (beeper-chat--post-command)
        (beeper-test-wait-idle)
        (should-not (beeper-fake-requests))))))

(ert-deftest beeper-chat-test-anchor-below-last-message ()
  "A position on the typing line comes back to the last message's end."
  (beeper-chat-test--in-big-chat (id :patched t)
    (let ((other (seq-find (lambda (u) (not (beeper-user-self-p u)))
                           (beeper-chat-participants (beeper-store-chat id)))))
      (beeper-fake-typing id (beeper-user-id other) t)
      (beeper-test-wait
       (lambda () (string-match-p "is typing…" (buffer-string))))
      (let* ((node (ewoc-nth beeper-chat--ewoc -1))
             (end (beeper-chat--node-end node)))
        (should (< end beeper-chat--input-start))
        (should (= (beeper-chat--anchor-position (beeper-chat--anchor end))
                   (1- end)))))))

(ert-deftest beeper-chat-test-typing-on-open ()
  (beeper-chat-test--with-fake t
    (let* ((id (beeper-chat-test--big-chat))
           (other (seq-find (lambda (u) (not (beeper-user-self-p u)))
                            (beeper-chat-participants (beeper-store-chat id)))))
      (beeper-fake-typing id (beeper-user-id other) t)
      (beeper-test-wait (lambda () (beeper-store-typing id)))
      (with-current-buffer (beeper-chat-test--open id)
        (should (string-match-p "is typing…" (buffer-string)))))))

(ert-deftest beeper-chat-test-jump-back-to-live-end ()
  (beeper-chat-test--in-big-chat (id)
    (goto-char beeper-chat--input-start)
    (beeper-chat-goto-message (nth 3 (beeper-chat-test--fake-ids id)))
    (beeper-test-wait
     (lambda () (and (null beeper-chat--loading)
                     (gethash (nth 3 (beeper-chat-test--fake-ids id))
                              beeper-chat--nodes))))
    (should-not beeper-chat--live-p)
    (beeper-chat-jump-back)
    (beeper-test-wait (lambda () (and beeper-chat--live-p
                                      (beeper-chat-test--settled-p))))
    (should (gethash (car (last (beeper-chat-test--fake-ids id)))
                     beeper-chat--nodes))))

(ert-deftest beeper-chat-test-open-at-newest-stock-is-live ()
  (beeper-chat-test--in-big-chat
      (id :at (car (last (beeper-chat-test--fake-ids id))))
    (should beeper-chat--live-p)
    (let ((msg (beeper-fake-receive id "Shown at once")))
      (beeper-test-wait
       (lambda () (gethash (alist-get 'id msg) beeper-chat--nodes))))))

(ert-deftest beeper-chat-test-sort-key-order ()
  "A chat keeps the server's order where timestamps disagree with it.
A bridge can stamp a message late, as the dummy bridge does."
  (beeper-chat-test--with-fake nil
    (let* ((id (beeper-chat-test--big-chat))
           (msgs (beeper-fake--chat-messages id))
           (hour (* 3600 1000)))
      ;; Within the first page, one message is stamped two hours late
      ;; and the newest one hour late.
      (beeper-fake--set (nth (- (length msgs) 10) msgs) 'timestamp
                        (beeper-fake--iso (+ (beeper-fake--now-ms) (* 2 hour))))
      (beeper-fake--set (car (last msgs)) 'timestamp
                        (beeper-fake--iso (+ (beeper-fake--now-ms) hour)))
      (with-current-buffer (beeper-chat-test--open id)
        (should (equal (beeper-chat-test--ids)
                       (last (beeper-chat-test--fake-ids id) 23)))
        (should (beeper-chat-test--ordered-p))
        ;; A live message, stamped now, still goes after them.
        (let ((msg (beeper-fake-receive id "After the late ones")))
          (beeper-test-wait
           (lambda () (gethash (alist-get 'id msg) beeper-chat--nodes)))
          (should (equal (car (last (beeper-chat-test--ids)))
                         (alist-get 'id msg))))
        (should (beeper-chat-test--ordered-p))))))

;;;; Merged chats

(defun beeper-chat-test--member-msgs (merged)
  "Return the messages of MERGED's members on the fake, oldest first."
  (sort (cl-loop for id in (beeper-chat-merged-ids merged)
                 append (mapcar #'beeper-api-msg (beeper-fake-messages id)))
        #'beeper-msg-merged-order<))

(defun beeper-chat-test--contiguous-p (merged)
  "Return non-nil if the buffer holds, in order, every message of MERGED's
members from the time of its first message on."
  (let* ((first (ewoc-data (ewoc-nth beeper-chat--ewoc 0)))
         (expected (cl-remove-if (lambda (m) (< (beeper-msg-time m)
                                                (beeper-msg-time first)))
                                 (beeper-chat-test--member-msgs merged))))
    (and (beeper-chat-test--ordered-p)
         (equal (sort (beeper-chat-test--ids) #'string<)
                (sort (mapcar #'beeper-msg-id expected) #'string<)))))

(defun beeper-chat-test--page-requests (chat-id)
  "Return the requests the fake received for pages of CHAT-ID's messages."
  (cl-remove-if-not
   (lambda (r) (and (equal (plist-get r :method) "GET")
                    (equal (plist-get r :path)
                           (format "/v1/chats/%s/messages" chat-id))))
   (beeper-fake-requests)))

(defun beeper-chat-test--cursor (request)
  "Return the cursor REQUEST asked for, or nil."
  (cdr (assoc "cursor" (plist-get request :query))))

(defun beeper-chat-test--after-request-p (request)
  "Return non-nil if REQUEST asks for a page of newer messages."
  (and (string-suffix-p "/messages" (plist-get request :path))
       (equal (cdr (assoc "direction" (plist-get request :query))) "after")))

(defun beeper-chat-test--missed (fn)
  "Call FN, which makes the fake send events, with no buffer hearing them.
Wait until the store has had them; return what FN returns."
  (let ((beeper-store-message-functions nil))
    (prog1 (funcall fn)
      (beeper-test-wait-idle))))

(ert-deftest beeper-chat-test-merged-open ()
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open id)
      (should beeper-chat--merged)
      ;; Both members' messages, by time, to the start of history.
      (should (equal (beeper-chat-test--ids)
                     (mapcar #'beeper-msg-id (beeper-chat-test--member-msgs merged))))
      (should (= (hash-table-count beeper-chat--nodes) 40))
      (should beeper-chat--start-p)
      (should beeper-chat--live-p)
      ;; Point is on the first message unread in its member.
      (should (equal (beeper-chat-test--id-at-point) "4629"))
      ;; Paged with the server's cursor, never with a sort key.
      (let ((pages (beeper-chat-test--page-requests id)))
        (should (= (length pages) 2))
        (should-not (beeper-chat-test--cursor (car pages)))
        (let ((cursor (beeper-chat-test--cursor (cadr pages))))
          (should cursor)
          (should-not (string-match-p "\\`-?[0-9]+\\'" cursor))))
      (should-not beeper-chat--oldest)
      (should-not beeper-chat--newest)
      ;; A loaded range per member, in its own sort keys.
      (dolist (member (beeper-chat-merged-ids merged))
        (let ((keys (mapcar (lambda (m) (string-to-number (alist-get 'sortKey m)))
                            (beeper-fake-messages member))))
          (should (equal (gethash member beeper-chat--ranges)
                         (cons (apply #'min keys) (apply #'max keys)))))))))

(ert-deftest beeper-chat-test-merged-page-older-to-start ()
  (beeper-chat-test--with-merged (merged id wa signal)
    (beeper-fake-add-older-messages signal 100)
    (with-current-buffer (beeper-chat-test--open id)
      (should-not beeper-chat--start-p)
      (should (beeper-chat-test--contiguous-p merged))
      (beeper-chat--goto-end)
      (let ((here (car (last (beeper-chat-test--ids)))))
        (beeper-chat-previous-message)
        (should (equal (beeper-chat-test--id-at-point) here))
        (while (not beeper-chat--start-p)
          (beeper-chat-load-older)
          (beeper-chat-test--wait-loaded)
          (should (beeper-chat-test--contiguous-p merged)))
        (should (equal (beeper-chat-test--id-at-point) here)))
      (should (equal (beeper-chat-test--ids)
                     (mapcar #'beeper-msg-id (beeper-chat-test--member-msgs merged))))
      (should (eq (beeper-chat-history-state) 'start))
      (dolist (request (cdr (beeper-chat-test--page-requests id)))
        (should-not (string-match-p "\\`-?[0-9]+\\'"
                                    (beeper-chat-test--cursor request)))))))

(ert-deftest beeper-chat-test-merged-accepts-per-member ()
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((old (car (beeper-fake-add-older-messages signal 100))))
      (with-current-buffer (beeper-chat-test--open id)
        (let ((before (beeper-chat-test--ids)))
          ;; A member's message older than its loaded range stays out.
          (beeper-chat--apply-upsert
           (beeper-api-msg (cl-find old (beeper-fake-messages signal)
                                    :key (lambda (m) (alist-get 'id m))
                                    :test #'equal)))
          (should (equal (beeper-chat-test--ids) before))
          ;; A new one in either member goes to the end.
          (dolist (member (list wa signal))
            (let ((new (beeper-api-msg (beeper-fake-receive member "New here"))))
              (beeper-chat--apply-upsert new)
              (should (equal (car (last (beeper-chat-test--ids)))
                             (beeper-msg-id new)))))
          (should (beeper-chat-test--ordered-p)))))))

(ert-deftest beeper-chat-test-merged-resync ()
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open id)
      ;; The newest page reaches what is loaded: merged in.
      (let ((gen beeper-chat--gen)
            (new (beeper-chat-test--missed
                  (lambda () (alist-get 'id (beeper-fake-receive wa "After the gap"))))))
        (beeper-chat--on-resync id)
        (beeper-test-wait (lambda () (gethash new beeper-chat--nodes)))
        (beeper-test-wait-idle)
        (should (= beeper-chat--gen gen))
        (should (equal (car (last (beeper-chat-test--ids))) new))
        (should (beeper-chat-test--contiguous-p merged)))
      ;; It does not: the buffer is loaded again from the newest.
      (let ((gen beeper-chat--gen)
            (newest nil))
        (beeper-chat-test--missed
         (lambda ()
           (dotimes (i 45)
             (setq newest (alist-get 'id (beeper-fake-receive
                                          signal (format "Missed %d" i)))))))
        (beeper-chat--on-resync id)
        (beeper-test-wait (lambda () (and (> beeper-chat--gen gen)
                                          (beeper-chat-test--settled-p))))
        (should (equal (car (last (beeper-chat-test--ids))) newest))
        (should (beeper-chat-test--contiguous-p merged))
        (should beeper-chat--live-p)))))

(ert-deftest beeper-chat-test-merged-page-newer ()
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open id)
      ;; Away from the live end, a merged chat pages forward with the
      ;; server's cursor, with no patch.
      (setq beeper-chat--live-p nil)
      (let ((new (alist-get 'id (beeper-fake-receive wa "Paged in"))))
        (beeper-fake-clear-requests)
        (beeper-chat-load-newer)
        (beeper-chat-test--wait-loaded)
        (should (gethash new beeper-chat--nodes))
        (should beeper-chat--live-p)
        (let ((request (car (beeper-chat-test--page-requests id))))
          (should (equal (cdr (assoc "direction" (plist-get request :query)))
                         "after"))
          (should-not (string-match-p "\\`-?[0-9]+\\'"
                                      (beeper-chat-test--cursor request))))
        (should (beeper-chat-test--contiguous-p merged))))))

(ert-deftest beeper-chat-test-merged-jump ()
  (beeper-chat-test--with-merged (merged id wa signal)
    (let* ((grown (beeper-fake-add-older-messages signal 200))
           (target (nth 100 grown))
           (older (nth 20 grown)))
      ;; Opened at a message not in the newest pages: paged back to it.
      (with-current-buffer (beeper-chat-test--open id target)
        (should (equal (beeper-chat-test--id-at-point) target))
        (should beeper-chat--live-p)
        (should (beeper-chat-test--contiguous-p merged))
        ;; Already loaded: point moves, and back returns.
        (goto-char (point-max))
        (beeper-chat-previous-message)
        (let ((start (beeper-chat-test--id-at-point)))
          (beeper-chat-goto-message (nth 150 grown))
          (should (equal (beeper-chat-test--id-at-point) (nth 150 grown)))
          (beeper-chat-jump-back)
          (should (equal (beeper-chat-test--id-at-point) start))
          ;; Further back, by its Matrix event ID.
          (beeper-chat-goto-message (format "$grown%d" (- 200 20)))
          (beeper-test-wait
           (lambda () (equal (beeper-chat-test--id-at-point) older)))
          (should (beeper-chat-test--contiguous-p merged))
          (should beeper-chat--live-p)
          (beeper-chat-jump-back)
          (should (equal (beeper-chat-test--id-at-point) start)))))))

(ert-deftest beeper-chat-test-merged-jump-limit ()
  "A jump pages back at most `beeper-chat-jump-max-pages', point staying put."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((grown (beeper-fake-add-older-messages signal 400)))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-chat-previous-message)
        (let ((here (beeper-chat-test--id-at-point)))
          ;; A smaller limit gives up sooner.
          (let ((beeper-chat-jump-max-pages 2))
            (beeper-fake-clear-requests)
            (beeper-chat-goto-message (nth 300 grown))
            (beeper-test-wait-message
             "Beeper: that message is more than 2 pages back; not reached")
            (beeper-test-wait-idle)
            (should (= (length (beeper-chat-test--page-requests id)) 2))
            (should-not (gethash (nth 300 grown) beeper-chat--nodes)))
          ;; The default, ten pages more.
          (let ((count (hash-table-count beeper-chat--nodes)))
            (beeper-fake-clear-requests)
            (beeper-chat-goto-message (car grown))
            (beeper-test-wait-message
             "Beeper: that message is more than 10 pages back; not reached")
            (beeper-test-wait-idle)
            (should (= (length (beeper-chat-test--page-requests id)) 10))
            (should (> (hash-table-count beeper-chat--nodes) (+ count 100)))
            (should-not (gethash (car grown) beeper-chat--nodes))
            (should (equal (beeper-chat-test--id-at-point) here))
            (should-not beeper-chat--loading)
            (should-not (beeper-chat-history-state))
            (should (beeper-chat-test--contiguous-p merged))))
        ;; No limit: paged back as far as needed, here to the start.
        (let ((beeper-chat-jump-max-pages nil))
          (beeper-chat-goto-message (car grown))
          (beeper-test-wait
           (lambda () (equal (beeper-chat-test--id-at-point) (car grown))) 30)
          (should beeper-chat--start-p)
          (should (equal (beeper-chat-test--ids)
                         (mapcar #'beeper-msg-id
                                 (beeper-chat-test--member-msgs merged)))))))))

(ert-deftest beeper-chat-test-merged-live-messages ()
  "A live message in either member reaches the merged buffer, in order."
  (beeper-chat-test--with-merged (merged id wa signal)
    ;; A member's own buffer, open from before it was merged.
    ;; Opening a member now opens its merged chat.
    (let ((member-buffer (cl-letf (((symbol-function 'beeper-store-merged-id-of)
                                    #'ignore))
                           (beeper-chat-open wa))))
      (with-current-buffer (beeper-chat-test--open id)
        (let* ((before (beeper-chat-test--ids))
               ;; Each shown before the next comes, all likely within
               ;; one second: the milliseconds order them.
               (new (mapcar (lambda (pair)
                              (let ((msg-id (alist-get 'id (beeper-fake-receive
                                                            (car pair) (cdr pair)))))
                                (beeper-test-wait
                                 (lambda () (gethash msg-id beeper-chat--nodes)))
                                msg-id))
                            `((,wa . "One") (,signal . "Two") (,wa . "Three")))))
          (should (equal (beeper-chat-test--ids) (append before new)))
          (should (equal (mapcar #'beeper-msg-chat-id (last (beeper-chat-test--msgs) 3))
                         (list wa signal wa)))
          (should (beeper-chat-test--contiguous-p merged))
          (should beeper-chat--live-p)
          ;; The member's buffer gave way to the merged chat's.
          (should-not (buffer-live-p member-buffer))
          (should-not (beeper-store-chat-buffer wa)))))))

(ert-deftest beeper-chat-test-merged-live-delete ()
  "A deletion in a member removes the message from the merged buffer."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((gone (mapcar (lambda (member)
                          (cons member (alist-get 'id (car (last (beeper-fake-messages member))))))
                        (list wa signal))))
      (with-current-buffer (beeper-chat-test--open id)
        (should (= (hash-table-count beeper-chat--nodes) 40))
        (pcase-dolist (`(,member . ,msg-id) gone)
          (should (gethash msg-id beeper-chat--nodes))
          (beeper-fake-emit `((type . "message.deleted") (chatID . ,member)
                              (ids . [,msg-id]))))
        (beeper-test-wait
         (lambda () (cl-notany (lambda (pair) (gethash (cdr pair) beeper-chat--nodes))
                               gone)))
        (should (= (hash-table-count beeper-chat--nodes) 38))
        (should (beeper-chat-test--ordered-p))))))

(ert-deftest beeper-chat-test-merged-typing ()
  "Typing in any member shows in the merged buffer's footer, once per name."
  (beeper-chat-test--with-merged (merged id wa signal :patched t)
    (let* ((other (lambda (member)
                    (alist-get 'id (cl-find-if-not
                                    (lambda (p) (beeper-fake--true (alist-get 'isSelf p)))
                                    (beeper-fake--own-participants
                                     (gethash member beeper-fake--chats))))))
           (wa-user (funcall other wa))
           (signal-user (funcall other signal))
           (shown (lambda () (string-match-p "Sophie Morgan is typing…"
                                             (buffer-string)))))
      (with-current-buffer (beeper-chat-test--open id)
        (beeper-fake-typing wa wa-user t)
        (beeper-test-wait shown)
        (beeper-fake-typing signal signal-user t)
        (beeper-test-wait (lambda () (= (length beeper-chat--typing) 2)))
        ;; The same person on two networks is named once.
        (should (funcall shown))
        (should-not (string-match-p " and .* are typing…" (buffer-string)))
        (beeper-fake-typing wa wa-user nil)
        (beeper-test-wait (lambda () (equal beeper-chat--typing (list signal-user))))
        (should (funcall shown))
        (beeper-fake-typing signal signal-user nil)
        (beeper-test-wait
         (lambda () (not (string-match-p "typing…" (buffer-string)))))
        (should (= beeper-chat--input-start
                   ;; Below, the line naming the send target, and the prompt.
                   (- (point-max) (length (beeper-input--prompt-string nil)))))))))

;;;; Source notes

(defun beeper-chat-test--note-of (node)
  "Return the text of the source note drawn with NODE's message, or nil."
  (let ((pos (ewoc-location node))
        (end (beeper-chat--node-end node))
        (note nil))
    (while (and (< pos end) (not note))
      (when (equal (get-text-property pos 'beeper-msg-part) '(separator . source))
        (setq note (buffer-substring-no-properties
                    pos (save-excursion (goto-char pos) (line-end-position)))))
      (setq pos (next-single-property-change pos 'beeper-msg-part nil end)))
    note))

(defun beeper-chat-test--wrong-notes (notes)
  "Return the IDs of messages whose source note is not as it should be.
NOTES is an alist of member chat ID to its note.  The first message
and each whose member differs from the one before have that note; no
other message has one."
  (let ((node (ewoc-nth beeper-chat--ewoc 0))
        (prev nil)
        (wrong nil))
    (while node
      (let ((msg (ewoc-data node)))
        (unless (beeper-msg-hidden-p msg)
          (unless (equal (beeper-chat-test--note-of node)
                         (and (not (and prev (equal (beeper-msg-chat-id prev)
                                                    (beeper-msg-chat-id msg))))
                              (cdr (assoc (beeper-msg-chat-id msg) notes))))
            (push (beeper-msg-id msg) wrong))
          (setq prev msg)))
      (setq node (ewoc-next beeper-chat--ewoc node)))
    (nreverse wrong)))

(defun beeper-chat-test--open-merged (title)
  "Open the merged chat TITLE; return its buffer once its notes are drawn.
That is, once the member chats it fetches are in the store."
  (let* ((merged (beeper-test-merged-chat title))
         (buffer (beeper-chat-test--open (beeper-chat-id merged))))
    (with-current-buffer buffer
      (beeper-test-wait
       (lambda () (= (length (beeper-store-member-chats merged))
                     (length (beeper-chat-merged-ids merged)))))
      (beeper-test-wait-idle)
      (beeper-chat--flush))
    buffer))

(ert-deftest beeper-chat-test-merged-source-notes ()
  "Notes name the member where it changes; the members are fetched for it."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((notes `((,wa . "── WhatsApp ──") (,signal . "── Signal ──"))))
      ;; The chat list does not bring the members; were they not
      ;; fetched yet, the buffer fetches them.
      (beeper-test-forget-members (beeper-chat-id merged))
      (should-not (beeper-store-member-chats merged))
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        (dolist (member (list wa signal))
          (should (cl-find-if (lambda (r) (equal (plist-get r :path)
                                                 (concat "/v1/chats/" member)))
                              (beeper-fake-requests))))
        (should-not (beeper-chat-test--wrong-notes notes))
        ;; Only at the changes: the first message and three more.
        (should (= (how-many "^── \\(WhatsApp\\|Signal\\) ──$"
                             (point-min) (point-max))
                   4))
        (should (beeper-chat-test--ordered-p)))
      ;; A member is never opened on its own: its merged chat is.
      (should (eq (beeper-chat-test--open wa)
                  (beeper-store-chat-buffer (beeper-chat-id merged))))
      (should-not (beeper-store-chat-buffer wa)))))

(ert-deftest beeper-chat-test-merged-source-identifiers ()
  "Members on one network are told apart by your account on each."
  (beeper-chat-test--with-merged (merged id wa signal :title "Evelyn Turner")
    (with-current-buffer (beeper-chat-test--open-merged "Evelyn Turner")
      (let ((notes (mapcar (lambda (member)
                             (cons (beeper-chat-id member)
                                   (format "── WhatsApp • %s ──"
                                           (beeper-network-user-text
                                            (beeper-account-user
                                             (beeper-store-account
                                              (beeper-chat-account-id member)))))))
                           (beeper-store-member-chats merged))))
        (should (equal (sort (mapcar #'cdr notes) #'string<)
                       '("── WhatsApp • +1 555-010-0100 ──"
                         "── WhatsApp • +1 555-010-0177 ──")))
        (should-not (beeper-chat-test--wrong-notes notes))
        (should (> (how-many "^── WhatsApp • " (point-min) (point-max)) 2))))))

(ert-deftest beeper-chat-test-merged-source-notes-late-members ()
  "Notes appear once member chats not stored when drawn arrive."
  (beeper-chat-test--with-merged (merged id wa signal)
    (beeper-test-forget-members (beeper-chat-id merged))
    (with-current-buffer (cl-letf (((symbol-function 'beeper-store-fetch-members)
                                    #'ignore))
                           (beeper-chat-test--open (beeper-chat-id merged)))
      (beeper-test-wait-idle)
      (beeper-chat--flush)
      (should (= (how-many "^── \\(WhatsApp\\|Signal\\) ──$" (point-min) (point-max))
                 0))
      (beeper-store-refresh-chat wa)
      (beeper-test-wait (lambda () (beeper-store-chat wa)))
      (beeper-chat--flush)
      (should-not (beeper-chat-test--wrong-notes `((,wa . "── WhatsApp ──"))))
      (should (= (how-many "^── Signal ──$" (point-min) (point-max)) 0))
      (beeper-store-refresh-chat signal)
      (beeper-test-wait (lambda () (beeper-store-chat signal)))
      (beeper-chat--flush)
      (should-not (beeper-chat-test--wrong-notes
                   `((,wa . "── WhatsApp ──") (,signal . "── Signal ──")))))))

(ert-deftest beeper-chat-test-merged-source-notes-insert ()
  "Notes stay right when a message is inserted in the middle, or deleted."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((notes `((,wa . "── WhatsApp ──") (,signal . "── Signal ──"))))
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        (let* ((msgs (beeper-chat-test--msgs))
               ;; Between the second and third messages, both WhatsApp.
               (before (nth 1 msgs))
               (after (nth 2 msgs))
               (json (copy-tree (beeper-msg-raw (cl-find signal msgs
                                                         :key #'beeper-msg-chat-id
                                                         :test #'equal))))
               (count (lambda () (how-many "^── \\(WhatsApp\\|Signal\\) ──$"
                                           (point-min) (point-max)))))
          (should (equal (beeper-msg-chat-id before) wa))
          (should (equal (beeper-msg-chat-id after) wa))
          (setf (alist-get 'id json) "inserted"
                (alist-get 'timestamp json)
                (format-time-string "%FT%T.000Z"
                                    (/ (+ (beeper-msg-time before)
                                          (beeper-msg-time after))
                                       2)
                                    t))
          (let ((notes-before (funcall count)))
            (beeper-chat--edit-above-input
              (beeper-chat--apply-upsert (beeper-api-msg json)))
            (should (equal (beeper-msg-id (nth 2 (beeper-chat-test--msgs))) "inserted"))
            ;; A Signal note before it and a WhatsApp note after it.
            (should-not (beeper-chat-test--wrong-notes notes))
            (should (= (funcall count) (+ notes-before 2)))
            (beeper-chat--edit-above-input (beeper-chat--delete "inserted"))
            (should-not (beeper-chat-test--wrong-notes notes))
            (should (= (funcall count) notes-before))
            ;; Deleting the first message of a run moves its note on.
            (let ((first-signal (cl-find signal (beeper-chat-test--msgs)
                                         :key #'beeper-msg-chat-id :test #'equal)))
              (beeper-chat--edit-above-input
                (beeper-chat--delete (beeper-msg-id first-signal)))
              (should-not (beeper-chat-test--wrong-notes notes))
              (should (= (funcall count) notes-before)))))))))

(ert-deftest beeper-chat-test-merged-source-notes-paging ()
  "Paging back keeps the notes right: the old first message loses its own."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((notes `((,wa . "── WhatsApp ──") (,signal . "── Signal ──"))))
      (beeper-fake-add-older-messages wa 100)
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        (should-not beeper-chat--start-p)
        (should-not (beeper-chat-test--wrong-notes notes))
        (let ((first (ewoc-nth beeper-chat--ewoc 0)))
          (should (beeper-chat-test--note-of first))
          (while (not beeper-chat--start-p)
            (beeper-chat-load-older)
            (beeper-chat-test--wait-loaded)
            (should-not (beeper-chat-test--wrong-notes notes)))
          (should-not (beeper-chat-test--note-of first)))))))

(ert-deftest beeper-chat-test-merged-source-notes-navigation ()
  "Moving between messages and jumping to one skip the notes."
  (beeper-chat-test--with-fake nil
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (let ((ids (beeper-chat-test--ids))
            (seen nil))
        (goto-char (point-min))
        (dotimes (_ (length ids))
          (beeper-chat-next-message)
          (should-not (eq (car (beeper-msg-part-at-point)) 'separator))
          (push (beeper-chat-test--id-at-point) seen))
        (should (equal (nreverse seen) ids))
        (setq seen nil)
        (goto-char (point-max))
        (dotimes (_ (length ids))
          (beeper-chat-previous-message)
          (should-not (eq (car (beeper-msg-part-at-point)) 'separator))
          (push (beeper-chat-test--id-at-point) seen))
        (should (equal seen ids))
        ;; A jump to a message under a note lands on the message.
        (let ((node (ewoc-nth beeper-chat--ewoc 1)))
          (while (not (beeper-chat-test--note-of node))
            (setq node (ewoc-next beeper-chat--ewoc node)))
          (goto-char (point-max))
          (beeper-chat-goto-message (beeper-msg-id (ewoc-data node)))
          (should (eq (car (beeper-msg-part-at-point)) 'header))
          (should (equal (beeper-chat-test--id-at-point)
                         (beeper-msg-id (ewoc-data node)))))))))

;;;; Merged chats: read state

(defun beeper-chat-test--unread-separator-at ()
  "Return the ID of the message under the unread separator, or nil."
  (save-excursion
    (goto-char (point-min))
    (and (search-forward "New messages" nil t)
         (beeper-chat-test--id-at-point))))

(defun beeper-chat-test--read-posts ()
  "Return the read requests sent, as (CHAT-ID . MESSAGE-ID), sorted.
MESSAGE-ID is nil for a request without one."
  (sort (mapcar (lambda (r)
                  (cons (string-remove-prefix
                         "/v1/chats/" (string-remove-suffix "/read" (plist-get r :path)))
                        (alist-get 'messageID (plist-get r :body))))
                (seq-filter (lambda (r) (string-suffix-p "/read" (plist-get r :path)))
                            (beeper-test-writes)))
        (lambda (a b) (string< (car a) (car b)))))

(ert-deftest beeper-chat-test-merged-unread ()
  "Unread is judged per member, with one separator at the first unread."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (should (eql (gethash wa beeper-chat--member-unread-from) 1024))
      (should (eql (gethash signal beeper-chat--member-unread-from) 5013))
      ;; Signal's 4630-4637 come after WhatsApp's unread 4629 and are
      ;; read all the same.
      (should (equal (mapcar #'beeper-msg-id
                             (seq-filter #'beeper-chat--unread-p
                                         (beeper-chat-test--msgs)))
                     '("4629" "4638" "4639")))
      (should (= (how-many "New messages" (point-min) (point-max)) 1))
      (should (equal (beeper-chat-test--unread-separator-at) "4629"))
      (goto-char (point-max))
      (beeper-chat-goto-first-unread)
      (should (equal (beeper-chat-test--id-at-point) "4629")))))

(ert-deftest beeper-chat-test-merged-unread-separator-moves ()
  "An earlier unread message in one member takes the separator."
  (beeper-chat-test--with-fake nil
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (beeper-chat--reset)
      (should beeper-chat--merged)
      (clrhash beeper-chat--member-unread-from)
      (puthash "A" 5 beeper-chat--member-unread-from)
      (puthash "B" 100 beeper-chat--member-unread-from)
      (let ((inhibit-read-only t))
        (beeper-chat--insert-page
         (list (beeper-chat-test--msg "b1" 99 10 '(chatID . "B"))
               (beeper-chat-test--msg "a2" 7 11 '(chatID . "A")))
         'newer)
        (should (equal (beeper-chat-test--unread-separator-at) "a2"))
        ;; Older than B's read message, and unread in A.
        (beeper-chat--insert-page
         (list (beeper-chat-test--msg "a1" 6 5 '(chatID . "A")))
         'older)
        (should (equal (beeper-chat-test--ids) '("a1" "b1" "a2")))
        (should (= (how-many "New messages" (point-min) (point-max)) 1))
        (should (equal (beeper-chat-test--unread-separator-at) "a1"))
        ;; Deleting it gives the separator back.
        (beeper-chat--delete "a1")
        (should (= (how-many "New messages" (point-min) (point-max)) 1))
        (should (equal (beeper-chat-test--unread-separator-at) "a2"))))))

(ert-deftest beeper-chat-test-merged-auto-mark-read ()
  "Each member is marked read through its own message, never the merged chat."
  (beeper-chat-test--with-merged (merged id wa signal)
    (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
              ((symbol-function 'beeper-chat--focused-p) (lambda (_) t)))
      (let ((beeper-chat-auto-mark-read t)
            ;; Never due by itself: the test runs it.
            (beeper-chat--read-delay 3600))
        (beeper-fake-clear-requests)
        (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
          (should-not (beeper-test-writes))
          (goto-char (point-max))
          (beeper-chat--maybe-schedule-read)
          (should beeper-chat--read-timer)
          (beeper-test-run-timer beeper-chat--read-timer)
          (beeper-test-wait
           (lambda () (= 0 (beeper-chat-unread-count (beeper-store-chat id)))))
          ;; WhatsApp through its newest message before Signal's 4639.
          (should (equal (beeper-chat-test--read-posts)
                         `((,wa . "4629") (,signal . "4639"))))
          ;; Nothing left unread: no second request.
          (beeper-chat--post-command)
          (should-not beeper-chat--read-timer)
          (beeper-test-wait-idle)
          (should (= (length (beeper-test-writes)) 2)))))))

(ert-deftest beeper-chat-test-merged-mark-read-through ()
  "A member is read through its newest message no newer than the one read."
  (beeper-chat-test--with-merged (merged id personal work :title "Evelyn Turner")
    (let ((beeper-chat-auto-mark-read nil))
      (with-current-buffer (beeper-chat-test--open-merged "Evelyn Turner")
        ;; Due on its own: only the member with unread messages.
        (should (equal (mapcar (lambda (target)
                                 (cons (car target) (beeper-msg-id (cdr target))))
                               (beeper-chat--read-targets
                                (ewoc-data (ewoc-nth beeper-chat--ewoc -1))))
                       `((,work . "4645"))))
        (beeper-fake-clear-requests)
        ;; Through 4643 at 11:00: the work chat through its 08:00
        ;; message, as its 10:00 one is the user's own.
        (beeper-chat--mark-read-through (ewoc-data (gethash "4643" beeper-chat--nodes)) t)
        (beeper-test-wait (lambda () (= (length (beeper-chat-test--read-posts)) 2)))
        (should (equal (beeper-chat-test--read-posts)
                       `((,personal . "4643") (,work . "4640"))))
        ;; M-g > marks through the newest message shown, the user's own.
        (beeper-fake-clear-requests)
        (beeper-chat-mark-read)
        (beeper-test-wait
         (lambda () (= 0 (beeper-chat-unread-count (beeper-store-chat id)))))
        (should (equal (beeper-chat-test--read-posts)
                       `((,personal . "4643") (,work . "4645"))))))))

;;;; Merged chats: edge cases

(defun beeper-chat-test--merged-msgs-of (member-id)
  "Return the IDs of the current buffer's messages held by MEMBER-ID."
  (cl-loop for msg in (beeper-chat-test--msgs)
           when (equal (beeper-msg-chat-id msg) member-id)
           collect (beeper-msg-id msg)))

(defun beeper-chat-test--fetched-p (chat-id)
  "Return non-nil if the fake was asked for CHAT-ID's record."
  (cl-find-if (lambda (r) (and (equal (plist-get r :method) "GET")
                               (equal (plist-get r :path) (concat "/v1/chats/" chat-id))))
              (beeper-fake-requests)))

(ert-deftest beeper-chat-test-merged-one-member-left ()
  "A merged chat left with one member shows that member's timeline alone."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (should (beeper-chat-test--merged-msgs-of signal))
      (beeper-fake-update-chat id `((merge . ((chatIDs . [,wa])))))
      ;; The run starts again from the server's new timeline.
      (beeper-test-wait (lambda () (and (beeper-chat-test--settled-p)
                                        (= (hash-table-count beeper-chat--nodes) 25))))
      (beeper-test-wait-idle)
      (beeper-chat--flush)
      (should-not (beeper-chat-test--merged-msgs-of signal))
      (should (beeper-chat-test--ordered-p))
      (should (equal (beeper-chat-test--ids) (beeper-chat-test--fake-ids wa)))
      ;; One note, before the first message; the target is that member.
      (should (= (how-many "^── WhatsApp ──$" (point-min) (point-max)) 1))
      (should-not (beeper-chat-test--wrong-notes `((,wa . "── WhatsApp ──"))))
      ;; The member that left is listed on its own again.
      (beeper-test-wait (lambda () (let ((chat (beeper-store-chat signal)))
                                     (and chat (beeper-store-listed-p chat)))))
      (should (equal (beeper-store-member-chats (beeper-store-chat id))
                     (list (beeper-store-chat wa))))
      (should (equal beeper-input--target wa))
      (should (string-search "→ WhatsApp\n" (buffer-string)))
      (should (equal (cadr (should-error
                            (call-interactively #'beeper-input-pick-target)
                            :type 'user-error))
                     "Only one member of this merged chat is on this device")))))

(ert-deftest beeper-chat-test-merged-member-deleted ()
  "A member gone takes its messages and the send target with it."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (beeper-input-pick-target signal)
      (should (string-search "→ Signal\n" (buffer-string)))
      (beeper-fake-clear-requests)
      (beeper-fake-delete-chat signal)
      (beeper-test-wait (lambda () (null (beeper-store-chat signal))))
      (beeper-test-wait (lambda () (null (beeper-chat-test--merged-msgs-of signal))))
      (beeper-test-wait-idle beeper-store--merged-refresh-delay)
      (beeper-chat--flush)
      (should (equal (beeper-chat-test--ids) (beeper-chat-test--fake-ids wa)))
      (should (beeper-chat-test--ordered-p))
      (should (= (how-many "^── \\(WhatsApp\\|Signal\\) ──$" (point-min) (point-max))
                 1))
      ;; The merged chat's row is fetched again; it still names the
      ;; member, as the server keeps the merged room's state.
      (should (beeper-chat-test--fetched-p id))
      (should (member signal (beeper-chat-merged-ids (beeper-store-chat id))))
      ;; A pick of the member gone does not hold.
      (should (equal beeper-input--target wa))
      (should (string-search "→ WhatsApp\n" (buffer-string))))))

(ert-deftest beeper-chat-test-merged-no-members-here ()
  "A merged chat with no member on this device: empty, listed, no target."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (mapc #'beeper-fake-delete-chat (list wa signal))
      (beeper-test-wait (lambda () (= (hash-table-count beeper-chat--nodes) 0)))
      (beeper-test-wait-idle beeper-store--merged-refresh-delay)
      (let ((chat (beeper-store-chat id)))
        (should chat)
        (should (beeper-store-listed-p chat))
        (should-not (beeper-store-member-chats chat)))
      (should-not beeper-input--target)
      (should-not (string-search "→ " (buffer-string)))
      (should (equal (cadr (should-error
                            (call-interactively #'beeper-input-pick-target)
                            :type 'user-error))
                     "No member of this merged chat is on this device"))
      ;; Nothing is sent: the server would route it to a member gone.
      (beeper-fake-clear-requests)
      (goto-char (point-max))
      (insert "Are you around?")
      (should-error (beeper-input-send) :type 'user-error)
      (beeper-test-wait-idle)
      (should-not (cl-find-if (lambda (r) (equal (plist-get r :method) "POST"))
                              (beeper-fake-requests))))))

(ert-deftest beeper-chat-test-merged-unmerged-elsewhere ()
  "A merged chat unmerged on another device takes its buffer with it.
Its unsent text goes to the kill ring."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((buffer (beeper-chat-test--open-merged "Sophie Morgan"))
          (kill-ring nil))
      (with-current-buffer buffer
        (goto-char (point-max))
        (insert "Unsent words"))
      (beeper-fake-clear-requests)
      (beeper-fake-delete-chat id)
      (beeper-test-wait (lambda () (not (buffer-live-p buffer))))
      (beeper-test-wait-message
       "Beeper: Sophie Morgan was unmerged; its chats are listed on their own.  \
Your unsent text is on the kill ring")
      (should (equal (car kill-ring) "Unsent words"))
      (should-not (beeper-store-chat-buffer id))
      (beeper-test-wait
       (lambda () (cl-every (lambda (member)
                              (let ((chat (beeper-store-chat member)))
                                (and chat (beeper-store-listed-p chat))))
                            (list wa signal))))
      ;; No draft is written to the chat gone.
      (beeper-test-wait-idle)
      (should-not (cl-find-if (lambda (r)
                                (and (equal (plist-get r :method) "PATCH")
                                     (equal (plist-get r :path)
                                            (concat "/v1/chats/" id))))
                              (beeper-fake-requests))))))

(ert-deftest beeper-chat-test-merged-kept-on-disconnect ()
  "Disconnecting empties the store but neither kills nor empties a merged buffer."
  (beeper-chat-test--with-fake nil
    (let ((buffer (beeper-chat-test--open-merged "Sophie Morgan")))
      (with-current-buffer buffer
        (let ((count (hash-table-count beeper-chat--nodes)))
          (beeper-store-disconnect)
          (beeper-test-wait-idle 0.1)
          (should (buffer-live-p buffer))
          (beeper-chat--flush)
          (should (= (hash-table-count beeper-chat--nodes) count)))))))

(ert-deftest beeper-chat-test-merged-arrives-after-open ()
  "A merged chat not stored when its buffer opened is loaded again once it is.
Until then the buffer pages as a plain chat; then with the server's
cursors."
  (beeper-chat-test--with-merged (merged id wa signal)
    (beeper-fake-add-older-messages signal 100)
    ;; As when an Org link or a notification opens it at startup.
    (remhash id beeper-store--chats)
    (with-current-buffer (cl-letf (((symbol-function 'beeper-store-refresh-chat)
                                    #'ignore))
                           (beeper-chat-test--open id))
      (should-not beeper-chat--merged)
      (let ((gen beeper-chat--gen))
        (beeper-store-refresh-chat id)
        (beeper-test-wait (lambda () (and (> beeper-chat--gen gen)
                                          (beeper-chat-test--settled-p))))
        (beeper-test-wait-idle)
        (should beeper-chat--merged)
        (should beeper-chat--live-p)
        (should (beeper-chat-test--contiguous-p merged))
        ;; Paging older now asks with the server's opaque cursor.
        (beeper-fake-clear-requests)
        (beeper-chat-load-older)
        (beeper-chat-test--wait-loaded)
        (let ((pages (beeper-chat-test--page-requests id)))
          (should (= (length pages) 1))
          (should-not (string-match-p "\\`-?[0-9]+\\'"
                                      (beeper-chat-test--cursor (car pages)))))
        (should (beeper-chat-test--contiguous-p merged))))))

(ert-deftest beeper-chat-test-merged-late-member-unread ()
  "A member whose unread messages are known only after opening is reached."
  (beeper-chat-test--with-merged (merged id wa signal)
    (beeper-test-forget-members id)
    (with-current-buffer (cl-letf (((symbol-function 'beeper-store-fetch-members)
                                    #'ignore))
                           (beeper-chat-test--open id))
      (beeper-test-wait-idle)
      ;; No member known: nothing is unread, the buffer opened at its end.
      (should-not (beeper-store-member-chats (beeper-store-chat id)))
      (should (>= (point) beeper-chat--input-start))
      (beeper-store-refresh-chat wa)
      (beeper-test-wait (lambda () (equal (beeper-chat-test--id-at-point) "4629")))
      (should (eql (gethash wa beeper-chat--member-unread-from) 1024)))))

(ert-deftest beeper-chat-test-merged-member-known-late ()
  "A member's buffer opened before it was known as one gives way.
Its merged chat takes its window, and its unsent text goes to the kill
ring."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((kill-ring nil))
      ;; Not known yet: neither stored nor indexed.
      (beeper-test-forget-members id)
      (remhash wa beeper-store--merged-of)
      (let ((buffer (beeper-chat-open wa)))
        (should (eq (window-buffer (selected-window)) buffer))
        (with-current-buffer buffer
          (goto-char (point-max))
          (insert "Unsent words"))
        ;; Its own fetch says it is a member.
        (beeper-test-wait (lambda () (not (buffer-live-p buffer))))
        (should-not (beeper-store-chat-buffer wa))
        (let ((shown (beeper-store-chat-buffer id)))
          (should shown)
          (should (eq (window-buffer (selected-window)) shown)))
        (should (equal (car kill-ring) "Unsent words"))
        (beeper-test-wait-message
         (format "Beeper: %s is in a merged chat, shown instead.  \
Your unsent text is on the kill ring"
                 (beeper-chat-title (beeper-store-chat wa))))))))

(ert-deftest beeper-chat-test-merged-auto-mark-read-once ()
  "A member marked read is not marked again while its answer is on its way."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((calls nil))
      (cl-letf (((symbol-function 'beeper-chat--visible-p) (lambda (&rest _) t))
                ((symbol-function 'beeper-chat--focused-p) (lambda (_) t))
                ;; The answers never come.
                ((symbol-function 'beeper-api-mark-read)
                 (lambda (chat-id &rest keys)
                   (push (cons chat-id (plist-get keys :message-id)) calls))))
        (let ((beeper-chat-auto-mark-read t)
              (beeper-chat--read-delay 3600)
              (by-chat (lambda (a b) (string< (car a) (car b)))))
          (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
            (goto-char (point-max))
            (beeper-chat--maybe-schedule-read)
            (should beeper-chat--read-timer)
            (beeper-test-run-timer beeper-chat--read-timer)
            (should (equal (sort (copy-sequence calls) by-chat)
                           (sort (list (cons wa "4629") (cons signal "4639"))
                                 by-chat)))
            ;; Still unread in the store, but marked by this buffer.
            (should (> (beeper-chat-unread-count (beeper-store-chat wa)) 0))
            (beeper-chat--post-command)
            (should-not beeper-chat--read-timer)
            (beeper-chat--on-read-timer (current-buffer))
            (should (= (length calls) 2))))))))

(ert-deftest beeper-chat-test-merged-missing-message ()
  "A message that is not there: opened at, a merged chat loads its newest.
Jumped to, nothing is paged or reloaded."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((said (lambda ()
                  (seq-count (lambda (m) (string-prefix-p
                                          "Beeper: cannot load that message" m))
                             beeper-test-messages))))
      (with-current-buffer (beeper-chat-open id "no-such-message")
        (beeper-test-wait (lambda () (= (funcall said) 1)))
        (beeper-test-wait #'beeper-chat-test--settled-p)
        (beeper-test-wait-idle)
        (should beeper-chat--merged)
        (should beeper-chat--live-p)
        (let ((before (beeper-chat-test--ids)))
          (should (equal before (mapcar #'beeper-msg-id
                                        (beeper-chat-test--member-msgs merged))))
          (beeper-fake-clear-requests)
          (beeper-chat-goto-message "no-such-message")
          (beeper-test-wait (lambda () (= (funcall said) 2)))
          (beeper-test-wait-idle)
          (should-not (beeper-chat-test--page-requests id))
          (should (equal (beeper-chat-test--ids) before))
          (should-not beeper-chat--loading))))))

(ert-deftest beeper-chat-test-merged-jump-while-loading ()
  "A jump while a page is on its way starts again from the newest."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let ((target (nth 120 (beeper-fake-add-older-messages signal 200))))
      (with-current-buffer (beeper-chat-test--open id)
        (let ((gen beeper-chat--gen))
          (beeper-chat-load-older)
          (should beeper-chat--loading)
          (beeper-chat-goto-message target)
          (beeper-test-wait
           (lambda () (equal (beeper-chat-test--id-at-point) target)))
          (beeper-test-wait-idle)
          (should (> beeper-chat--gen gen))
          (should beeper-chat--live-p)
          (should (beeper-chat-test--contiguous-p merged)))))))

(ert-deftest beeper-chat-test-merged-jump-unlisted ()
  "A message within the run but not in the buffer is shown when jumped to."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open id)
      (let* ((ids (beeper-chat-test--ids))
             (gone (nth 10 ids)))
        (beeper-chat--delete gone)
        (should-not (gethash gone beeper-chat--nodes))
        (beeper-fake-clear-requests)
        (beeper-chat-goto-message gone)
        (beeper-test-wait
         (lambda () (equal (beeper-chat-test--id-at-point) gone)))
        (beeper-test-wait-idle)
        ;; Put back in its place, with no page loaded.
        (should (equal (beeper-chat-test--ids) ids))
        (should-not (beeper-chat-test--page-requests id))))))

(ert-deftest beeper-chat-test-merged-mark-read-empty ()
  "M-g > in an empty merged buffer marks each member here, not the merged chat.
The merged chat reports it once, when every member has answered."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let* ((members (list wa signal))
           (reports nil)
           (beeper-report-functions
            (list (lambda (action status _text props)
                    (when (eq action 'mark-read)
                      (push (cons status (plist-get props :chat)) reports))))))
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        ;; As when the first page has not come.
        (beeper-chat--reset)
        (should beeper-chat--merged)
        (should-not (ewoc-nth beeper-chat--ewoc 0))
        (beeper-fake-clear-requests)
        (beeper-chat-mark-read)
        (beeper-test-wait
         (lambda () (= (length (beeper-chat-test--read-posts)) 2)))
        (beeper-test-wait-idle)
        (should (equal (beeper-chat-test--read-posts)
                       (sort (mapcar #'list members)
                             (lambda (a b) (string< (car a) (car b))))))
        (should-not (assoc id (beeper-chat-test--read-posts)))
        (should (= 1 (length reports)))
        (should (eq 'done (caar reports)))
        (should (equal id (beeper-chat-id (cdar reports))))))))

(ert-deftest beeper-chat-test-merged-mark-read-own-only ()
  "M-g > in a merged chat showing only the user's messages says so."
  (beeper-chat-test--with-fake nil
    (let* ((beeper-chat-auto-mark-read nil)
           (reports nil)
           (beeper-report-functions
            (list (lambda (action status text _props)
                    (when (eq action 'mark-read)
                      (push (list status text) reports))))))
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        (beeper-chat--reset)
        (let ((inhibit-read-only t))
          (beeper-chat--insert-page
           (list (beeper-chat-test--msg "own" 99 10 '(isSender . t)))
           'newer))
        (beeper-fake-clear-requests)
        (beeper-chat-mark-read)
        (should (equal reports '((none "Nothing to mark read"))))
        (beeper-test-wait-idle)
        (should-not (beeper-chat-test--read-posts))))))

(ert-deftest beeper-chat-test-merged-accepts-member-not-loaded ()
  "A member with nothing loaded is judged by the first message's time."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (remhash signal beeper-chat--ranges)
      (setq beeper-chat--start-p nil)
      (let* ((first (ewoc-data (ewoc-nth beeper-chat--ewoc 0)))
             (minutes (floor (- (beeper-msg-time first) 1700000000) 60)))
        (should-not (beeper-chat--accepts-p
                     (beeper-chat-test--msg "older" 1 (1- minutes)
                                            `(chatID . ,signal))))
        (should (beeper-chat--accepts-p
                 (beeper-chat-test--msg "newer" 1 (+ minutes 2)
                                        `(chatID . ,signal))))))))

(ert-deftest beeper-chat-test-merged-page-gap-equal-time ()
  "A newest page whose oldest message is as old as the newest loaded is a gap."
  (beeper-chat-test--with-merged (merged id wa signal)
    (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
      (let* ((last (ewoc-data (ewoc-nth beeper-chat--ewoc -1)))
             (time (beeper-msg-time last))
             (unseen (lambda (offset)
                       (let ((msg (beeper-chat-test--msg "unseen" 1 0
                                                         `(chatID . ,wa))))
                         (setf (beeper-msg-time msg) (+ time offset))
                         msg)))
             (page (lambda (&rest msgs) (list :items msgs :has-more t))))
        (should (beeper-chat--page-gap-p (funcall page (funcall unseen 0))))
        (should (beeper-chat--page-gap-p (funcall page (funcall unseen 1))))
        (should-not (beeper-chat--page-gap-p (funcall page (funcall unseen -1))))
        ;; A page holding a loaded message reaches what is loaded.
        (should-not (beeper-chat--page-gap-p
                     (funcall page (funcall unseen 1) last)))))))

(ert-deftest beeper-chat-test-merged-search-messages ()
  "A message search from a merged chat covers its members and opens in it."
  (beeper-chat-test--with-merged (merged id wa signal)
    (let* ((members (list wa signal))
           (grown (beeper-fake-add-older-messages signal 100))
           (old (nth 9 grown))
           (merged-buffer (beeper-chat-test--open id))
           (criteria (with-current-buffer merged-buffer
                       (beeper-search--initial-criteria))))
      (with-current-buffer merged-buffer
        (should-not (gethash old beeper-chat--nodes)))
      (should (equal (plist-get criteria :chat) id))
      ;; The search names the merged chat; its hits are both members'.
      (beeper-fake-clear-requests)
      (with-current-buffer (beeper-search--messages-show criteria)
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (let ((request (cl-find "/v1/messages/search" (beeper-fake-requests)
                                :key (lambda (r) (plist-get r :path))
                                :test #'equal)))
          (should (equal (cdr (assoc "chatIDs" (plist-get request :query))) id)))
        (let ((chats (delete-dups
                      (mapcar (lambda (item) (beeper-msg-chat-id (car item)))
                              (ewoc-collect beeper-search--ewoc #'always)))))
          (should (equal (sort chats #'string<)
                         (sort (copy-sequence members) #'string<)))))
      ;; An old hit, not loaded, opens in the merged buffer.
      (with-current-buffer (beeper-search--messages-show
                            (append (list :text (format "Old message %d"
                                                        (- 100 9)))
                                    criteria))
        (beeper-test-wait (lambda () (not beeper-search--loading)))
        (goto-char (point-min))
        (let ((match (text-property-search-forward
                      'beeper-msg old
                      (lambda (want msg) (and msg (equal (beeper-msg-id msg) want))))))
          (should match)
          (goto-char (prop-match-beginning match)))
        (beeper-search-open-result))
      (should (eq (current-buffer) merged-buffer))
      (beeper-test-wait (lambda () (equal (beeper-chat-test--id-at-point) old)))
      (should-not (cl-some #'beeper-store-chat-buffer members))
      (should (beeper-chat-test--contiguous-p merged)))))

;;;; Account state

(ert-deftest beeper-chat-test-header-line-badge-face ()
  "The header line's badge is sized for the header line's font."
  (beeper-chat-test--in-big-chat (id)
    (let ((faces nil))
      (cl-letf* ((badge (symbol-function 'beeper-network-badge-image))
                 ((symbol-function 'beeper-network-badge-image)
                  (lambda (&rest args)
                    (push beeper-image-font-face faces)
                    (apply badge args))))
        (beeper-chat--header-line))
      (should faces)
      (should (equal (delete-dups faces) '(header-line))))))

(ert-deftest beeper-chat-test-header-line-account-state ()
  "The header line shows the chat's account when it is not working."
  (beeper-chat-test--with-fake t
    (let ((signal "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1")
          (whatsapp "local-whatsapp_ba_Kq3vT9mZpW2xLr8NfYc4HdJ7sBe"))
      ;; Signal needs a reconnect in the fake's world.
      (with-current-buffer (beeper-chat-test--open
                            "!Jpw77NyRLXqUAYj8rsWD:beeper.local")
        (let ((header (beeper-chat--header-line)))
          (should (string-match-p " · reconnect required\\'" header))
          (should (eq (get-text-property (1- (length header)) 'face header)
                      'beeper-chat-account-trouble))))
      ;; A merged chat names the member's network.
      (with-current-buffer (beeper-chat-test--open-merged "Sophie Morgan")
        (should (string-match-p " · Signal reconnect required\\'"
                                (beeper-chat--header-line)))
        (beeper-fake-set-account-status signal "connected")
        (beeper-fake-set-account-status whatsapp "disconnected")
        (beeper-test-wait
         (lambda () (string-match-p " · WhatsApp disconnected\\'"
                                    (beeper-chat--header-line)))
         3)
        (beeper-fake-set-account-status whatsapp "connected")
        (beeper-test-wait
         (lambda () (not (string-match-p "disconnected\\|reconnect"
                                         (beeper-chat--header-line))))
         3)))))

(ert-deftest beeper-chat-test-header-line-connection-state ()
  "The header line shows the connection's state while it is not ready."
  (beeper-chat-test--in-big-chat (id)
    (should-not (string-search " · " (beeper-chat--header-line)))
    (beeper-fake-drop-websockets)
    (beeper-test-wait (lambda () (eq beeper-connection-state 'reconnecting)))
    (let ((header (beeper-chat--header-line)))
      (should (string-match-p " · reconnecting\\'" header))
      (should (eq (get-text-property (1- (length header)) 'face header)
                  'beeper-chat-account-trouble)))
    (beeper-test-reconnect-now)
    (beeper-test-wait (lambda () (beeper-store-ready-p)))
    (should-not (string-search " · " (beeper-chat--header-line)))))

;;;; Reconciling a forward page

(defun beeper-chat-test--page-msg (id &optional text)
  "Return message ID with TEXT, as the server would send it."
  (beeper-api-msg `((id . ,id) (text . ,(or text id)))))

(defun beeper-chat-test--reconcile (items held &optional gone keep)
  "Reconcile ITEMS with HELD, oldest first, and GONE; return IDs and changes.
KEEP non-nil keeps a held message the page does not bring.  The
result is (PAGE-IDS . CHANGES), each change (OLD-TEXT . NEW-TEXT)."
  (pcase-let ((`(,page . ,changes)
               (beeper-chat--reconcile-page
                items (mapcar (lambda (msg) (cons msg 0.0)) (reverse held))
                gone (lambda (_) keep))))
    (cons (mapcar #'beeper-msg-id page)
          (mapcar (lambda (change)
                    (cons (and (car change) (beeper-msg-text (car change)))
                          (beeper-msg-text (cdr change))))
                  changes))))

(ert-deftest beeper-chat-test-reconcile-page ()
  "A forward page is reconciled with what came and went while it loaded.
Each case is ITEMS, HELD, GONE, KEEP and the result, as
`beeper-chat-test--reconcile' takes and returns them."
  (cl-flet ((msgs (&rest specs)
              (mapcar (lambda (spec)
                        (if (consp spec)
                            (beeper-chat-test--page-msg (car spec) (cdr spec))
                          (beeper-chat-test--page-msg spec)))
                      specs)))
    (pcase-dolist (`(,items ,held ,gone ,keep ,result)
                   `(;; A message deleted meanwhile is left out.
                     (,(msgs "1" "2" "3") nil ("2") nil (("1" "3")))
                     ;; A held message the page brings is new, though drawn.
                     (,(msgs "1" "2") ,(msgs "2") nil nil (("1" "2") (nil . "2")))
                     ;; One it does not bring is kept only if KEEP says so.
                     (,(msgs "1") ,(msgs "9") nil nil (("1")))
                     (,(msgs "1") ,(msgs "9") nil t (("1") (nil . "9")))
                     ;; In the order they came, each new once; a later copy
                     ;; is a change from the one before, if it differs.
                     (,(msgs "1") ,(msgs '("1" . "a") '("9" . "x") '("1" . "a")
                                         '("1" . "b"))
                      nil t (("1") (nil . "a") (nil . "x") ("a" . "b")))
                     ;; Deleted, then held again: out of the page, but kept.
                     (,(msgs "1" "2") ,(msgs '("2" . "again")) ("2") t
                      (("1") (nil . "again")))))
      (should (equal (beeper-chat-test--reconcile items held gone keep)
                     result)))))

(provide 'beeper-chat-test)

;;; beeper-chat-test.el ends here
