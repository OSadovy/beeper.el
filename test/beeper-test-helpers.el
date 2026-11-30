;;; beeper-test-helpers.el --- Helpers shared by beeper.el's tests  -*- lexical-binding: t; -*-

;;; Commentary:

;; Waiting, a connection to the fake server in test/beeper-fake.el,
;; and recording what the user is shown and asked.
;;
;; The fake server runs inside the test's Emacs, so waiting means
;; polling with `accept-process-output', which runs both sides.  A
;; request is sent through curl, and its answer runs when curl exits:
;; after the fake has logged the request, and possibly after the
;; WebSocket event the fake sends about it.  So wait for what the
;; client does with an answer, such as a message it shows, rather than
;; for what the fake saw; and to check that something did not happen,
;; wait until nothing is left in flight with `beeper-test-wait-idle'
;; rather than for a while.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'crm)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-chat)
(require 'beeper-input)
(require 'beeper-fake)

;;;; Waiting

(defconst beeper-test--slice 0.001
  "Seconds each wait gives `accept-process-output' at a time.
A request's answer runs when its curl process exits, and an exit is
not output: `accept-process-output' sees it only when its slice ends.
So a long slice delays every answer by up to a slice.")

(defun beeper-test--poll ()
  "Run processes and timers for a slice; return non-nil if there was output."
  (accept-process-output nil beeper-test--slice))

(defun beeper-test-wait (pred &optional seconds)
  "Wait up to SECONDS (default 10) for PRED, failing the test otherwise.
Return the value of PRED."
  (let ((end (+ (float-time) (or seconds 10))))
    (while (and (not (funcall pred)) (< (float-time) end))
      (beeper-test--poll))
    (should (funcall pred))))

(defvar beeper-test--pending nil
  "Requests whose answer has not run yet, newest first.
Each is (METHOD PATH PROCESS), PROCESS being what sends it, if any.")

(defun beeper-test--track-request (request method path &rest keys)
  "Call REQUEST with METHOD, PATH and KEYS, keeping it pending until answered.
Advice around `beeper-api-request'.  The request stays in
`beeper-test--pending' until its THEN or ELSE has returned, so a
request that the answer sends in turn is pending before this one is
not."
  (let* ((entry (list method path nil))
         (answered (lambda (fn)
                     (lambda (&rest args)
                       (unwind-protect (when fn (apply fn args))
                         (setq beeper-test--pending
                               (delq entry beeper-test--pending)))))))
    (push entry beeper-test--pending)
    (condition-case err
        (let ((sender (apply request method path
                             :then (funcall answered (plist-get keys :then))
                             :else (funcall answered (plist-get keys :else))
                             keys)))
          ;; curl's process, or the buffer `url-retrieve' sends from.
          (setf (nth 2 entry) (if (bufferp sender) (get-buffer-process sender)
                                sender))
          sender)
      (error (setq beeper-test--pending (delq entry beeper-test--pending))
             (signal (car err) (cdr err))))))

(defun beeper-test--abort-pending ()
  "Stop the requests still waiting for their answer.
Their answers would otherwise arrive in the next test."
  (dolist (entry beeper-test--pending)
    (let ((process (nth 2 entry)))
      (when (and (processp process) (process-live-p process))
        (delete-process process))))
  (setq beeper-test--pending nil))

(defun beeper-test-idle-p ()
  "Return non-nil when no request awaits its answer and the fake has nothing due."
  (and (null beeper-test--pending) (null beeper-fake--timers)))

(defun beeper-test-wait-idle (&optional after seconds)
  "Wait until nothing is in flight between the client and the fake server.
That is, every request has been answered, the fake has nothing
scheduled, and no process has output left to read.  With AFTER, let
that many seconds pass first, such as a delay of the client's that
should, or should not, have sent something by then.  Fail the test
if that takes more than SECONDS (default 10) more.

The client's own timers are not waited for: they are what AFTER is
for."
  (when after
    (let ((end (+ (float-time) after)))
      (while (< (float-time) end)
        (beeper-test--poll))))
  (let ((end (+ (float-time) (or seconds 10)))
        (quiet 0))
    ;; Two slices in a row with no output, such as a WebSocket event
    ;; or an answer not yet read, and nothing pending.  Timers that
    ;; are due run in each slice.
    (while (and (< quiet 2) (< (float-time) end))
      (setq quiet (if (and (not (beeper-test--poll)) (beeper-test-idle-p))
                      (1+ quiet)
                    0)))
    (unless (= quiet 2)
      (ert-fail (list "Still busy" :pending beeper-test--pending
                      :fake-timers (length beeper-fake--timers))))))

(defun beeper-test-run-timer (timer)
  "Run TIMER now instead of when it is due.
A test that sets a client delay too long to pass on its own can then
check what happens before and after it without depending on how
fast the machine is."
  (cancel-timer timer)
  (apply (timer--function timer) (timer--args timer)))

(defun beeper-test-run-fake-timers ()
  "Do now what the fake server has scheduled.
That releases answers it holds back, with `beeper-fake-delay' or
`beeper-fake-login-wait', so a test can hold an answer for as long
as it looks at the state in between, then let it go."
  (mapc #'beeper-test-run-timer (copy-sequence beeper-fake--timers)))

(defun beeper-test-reconnect-now ()
  "Once the store has scheduled a reconnect, reconnect without the delay."
  (beeper-test-wait (lambda () (memq beeper-store--reconnect-timer timer-list)))
  (beeper-test-run-timer beeper-store--reconnect-timer))

(defun beeper-test-reconnect ()
  "Drop the fake's WebSockets and reconnect without the delay."
  (beeper-fake-drop-websockets)
  (beeper-test-wait (lambda () (eq beeper-connection-state 'reconnecting)))
  (beeper-test-reconnect-now))

;;;; What the user is shown

(defvar beeper-test-messages nil
  "Messages shown during the current test, newest first.")

(defun beeper-test--message (format-string &rest args)
  "Record the message of FORMAT-STRING and ARGS, as `message' would show it."
  (when format-string
    (car (push (apply #'format-message format-string args)
               beeper-test-messages))))

(defun beeper-test-wait-message (text &optional seconds)
  "Wait up to SECONDS (default 10) until TEXT has been shown."
  (beeper-test-wait (lambda () (member text beeper-test-messages)) seconds))

;;;; Reports

(defvar beeper-test-reports nil
  "Reports received, newest first, each (ACTION STATUS TEXT . PROPS).")

(defun beeper-test--record-report (action status text props)
  "Record the report of ACTION, STATUS, TEXT and PROPS, and handle it."
  (push (cl-list* action status text props) beeper-test-reports)
  t)

(defmacro beeper-test-recording-reports (&rest body)
  "Run BODY with reports recorded in `beeper-test-reports' and handled."
  (declare (indent 0) (debug t))
  `(let ((beeper-report-functions (list #'beeper-test--record-report))
         (beeper-test-reports nil))
     ,@body))

;;;; What the user is asked

(defvar beeper-test-answers nil
  "Alist of a regexp matching a prompt to its answer.
A function is called with the initial input or default offered and
returns the answer.  A list of answers is used up one per prompt.")

(defvar beeper-test-prompts nil
  "Prompts shown, newest first, as (FUNCTION PROMPT INITIAL).")

(defvar beeper-test-histories nil
  "The HIST arguments `read-string' got, newest first, as (PROMPT . HIST).")

(defun beeper-test--answer (fn prompt &optional initial)
  "Answer PROMPT shown by FN from `beeper-test-answers'.
INITIAL is the initial input or default offered."
  (push (list fn prompt initial) beeper-test-prompts)
  (let ((cell (cl-find-if (lambda (cell) (string-match-p (car cell) prompt))
                          beeper-test-answers)))
    (cond ((null cell) (error "Unexpected prompt: %s" prompt))
          ((functionp (cdr cell)) (funcall (cdr cell) initial))
          ((consp (cdr cell)) (pop (cdr cell)))
          (t (cdr cell)))))

(defmacro beeper-test-with-prompts (&rest body)
  "Run BODY with prompts answered from `beeper-test-answers'.
Each starts empty, as do `beeper-test-prompts' and
`beeper-test-histories'.  The answer to `completing-read-multiple'
is the whole text typed, initial input included, split as it splits
it, at `crm-separator'."
  (declare (indent 0) (debug t))
  `(let ((beeper-test-answers nil)
         (beeper-test-prompts nil)
         (beeper-test-histories nil))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt &rest _)
                  (beeper-test--answer 'completing-read prompt)))
               ((symbol-function 'completing-read-multiple)
                (lambda (prompt _table &optional _pred _match initial &rest _)
                  (split-string (beeper-test--answer 'completing-read-multiple
                                                     prompt initial)
                                crm-separator t)))
               ((symbol-function 'read-string)
                (lambda (prompt &optional initial hist &rest _)
                  (push (cons prompt hist) beeper-test-histories)
                  (beeper-test--answer 'read-string prompt initial)))
               ((symbol-function 'read-passwd)
                (lambda (prompt &optional _confirm default)
                  (beeper-test--answer 'read-passwd prompt default)))
               ((symbol-function 'yes-or-no-p)
                (lambda (prompt) (beeper-test--answer 'yes-or-no-p prompt)))
               ((symbol-function 'y-or-n-p)
                (lambda (prompt) (beeper-test--answer 'y-or-n-p prompt))))
       ,@body)))

;;;; Connecting to the fake server

(defun beeper-test-ready-p (&optional patched)
  "Return non-nil when the store is ready and has loaded its chats.
With PATCHED, also when it has seen the server patch."
  (and (eq beeper-connection-state 'ready)
       (null beeper-store-loading)
       (beeper-store-chats)
       (or (not patched) (beeper-store-patched-p))))

(defun beeper-test-forget-members (merged-id)
  "Take the members of the merged chat MERGED-ID out of the store.
The store fetches them on its own once it has the merged chat; this
puts it back where it was before, members not fetched yet, which it
will not fetch again by itself.  Nothing is told of their going."
  (dolist (id (beeper-chat-merged-ids (beeper-store-chat merged-id)))
    (remhash id beeper-store--chats)))

(defun beeper-test-merged-chat (title)
  "Return the merged chat titled TITLE, from the store, or nil."
  (cl-find-if (lambda (chat) (and (beeper-chat-merged-p chat)
                                  (equal (beeper-chat-title chat) title)))
              (beeper-store-chats)))

(defun beeper-test-live-member (title)
  "Bring a member of the merged chat TITLE into the store by a live update.
The members are first taken out, see `beeper-test-forget-members';
the store learns of one again from an event: a message from the other
person here, unread.  Return \(MERGED . MEMBER), the merged chat's
and the member's IDs, once the member is stored and its merged chat
refetched."
  (let* ((merged (beeper-test-merged-chat title))
         (member (car (beeper-chat-merged-ids merged))))
    (beeper-test-forget-members (beeper-chat-id merged))
    (beeper-fake-receive member "Are you there?")
    (beeper-test-wait (lambda () (beeper-store-chat member)))
    (beeper-test-wait-idle (+ beeper-store--merged-refresh-delay 0.1))
    (cons (beeper-chat-id merged) member)))

(defun beeper-test--idle-timer (secs repeat fn &rest args)
  "Run FN with ARGS after SECS, REPEAT as for `run-at-time'.
Stands in for `run-with-idle-timer', which batch Emacs never fires."
  (apply #'run-at-time secs repeat fn args))

(defun beeper-test--cancel-timers (before)
  "Cancel the timers of beeper.el and plz not in BEFORE, a list of timers.
They belong to the test that is ending, and would otherwise run in
the next one, such as the answer to a request plz delivers on a
timer.  Emacs's own timers, such as undo's, are left alone."
  (dolist (timer (copy-sequence timer-list))
    (unless (memq timer before)
      (let ((fn (timer--function timer)))
        (when (or (not (symbolp fn))
                  (string-match-p "\\`\\(beeper\\|plz\\)-" (symbol-name fn)))
          (cancel-timer timer))))))

(defun beeper-test--kill-buffers ()
  "Kill every buffer in a beeper.el mode, writing no drafts."
  (let ((beeper-input-save-draft nil))
    (dolist (buffer (buffer-list))
      (when (string-prefix-p "beeper-" (symbol-name (buffer-local-value
                                                     'major-mode buffer)))
        (kill-buffer buffer)))))

(cl-defmacro beeper-test--with-server ((&key profile start stop url token
                                             patched (connect t) ready
                                             after-connect)
                                       &rest body)
  "Run BODY as a client of the server START starts and STOP stops.
URL and TOKEN, forms, say where it is once started, and PROFILE names
the profile made of them; PATCHED says whether it carries the server
patch.  See `beeper-test-with-fake' for CONNECT,
READY and what BODY runs with.  AFTER-CONNECT runs once connected,
before BODY."
  (declare (indent 1) (debug (sexp body)))
  (let ((patched-value (make-symbol "patched"))
        (timers (make-symbol "timers")))
    `(let ((,patched-value ,patched)
           (,timers (copy-sequence timer-list)))
       ,start
       (let ((beeper-profiles (list (list ,profile :url ,url :token ,token
                                          :server-command nil)))
             (beeper-profile ,profile)
             (beeper-chat-auto-mark-read nil)
             (beeper-test-messages nil)
             (beeper-test--pending nil))
         (advice-add 'beeper-api-request :around #'beeper-test--track-request)
         (unwind-protect
             (cl-letf (((symbol-function 'message) #'beeper-test--message)
                       ((symbol-function 'run-with-idle-timer)
                        #'beeper-test--idle-timer))
               (when ,connect
                 (beeper-store-connect)
                 (beeper-test-wait
                  (lambda () ,(or ready `(beeper-test-ready-p ,patched-value))))
                 (beeper-test-wait-idle)
                 ,after-connect)
               ,@body)
           (beeper-test--abort-pending)
           (beeper-test--kill-buffers)
           (beeper-store-disconnect)
           (advice-remove 'beeper-api-request #'beeper-test--track-request)
           ,stop
           (beeper-test--cancel-timers ,timers))))))

(cl-defmacro beeper-test-with-fake ((&key patched (connect t) ready) &rest body)
  "Run BODY against a fresh fake server, PATCHED or not.
Unless CONNECT is nil, the store connects first, and BODY runs once
READY, a form, is non-nil, by default once `beeper-test-ready-p' is,
and the fetches the load set off, such as of merged chats' members,
are answered, with the fake's request log cleared.

During BODY, `beeper-test-messages' collects what is shown, requests
are followed for `beeper-test-wait-idle', idle timers run as ordinary
timers and chats are not marked read by themselves.  Afterwards every
beeper.el buffer is killed, the store and the fake are stopped, and
requests still in flight and the test's own timers are cancelled, so
that nothing of this test runs in the next one."
  (declare (indent 1) (debug (sexp body)))
  (let ((patched-value (make-symbol "patched")))
    `(let ((,patched-value ,patched))
       (beeper-test--with-server
           (:profile "fake" :start (beeper-fake-start :patched ,patched-value)
            :stop (beeper-fake-stop)
            :url (beeper-fake-url) :token beeper-fake-token
            :patched ,patched-value :connect ,connect :ready ,ready
            :after-connect (beeper-fake-clear-requests))
         ,@body))))

;;;; What the fake has

(defun beeper-test-settle ()
  "Wait until nothing is in flight, then clear the fake's request log."
  (beeper-test-wait-idle)
  (beeper-fake-clear-requests))

(defun beeper-test-writes ()
  "Return the requests the fake received that are not GET."
  (cl-remove-if (lambda (r) (equal (plist-get r :method) "GET"))
                (beeper-fake-requests)))

(defun beeper-test-no-writes ()
  "Wait until nothing is in flight, then check that no write reached the fake."
  (beeper-test-wait-idle)
  (should-not (beeper-test-writes)))

(defun beeper-test-fake-msg (id)
  "Return the message ID as the fake serves it, from any stored chat."
  (cl-loop for chat in (beeper-store-chats)
           for json = (cl-find id (beeper-fake-messages (beeper-chat-id chat))
                               :key (lambda (m) (alist-get 'id m))
                               :test #'equal)
           when json return (beeper-api-msg json)))

(provide 'beeper-test-helpers)

;;; beeper-test-helpers.el ends here
