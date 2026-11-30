;;; beeper-harness.el --- Tests against the real server, offline  -*- lexical-binding: t; -*-

;;; Commentary:

;; Runs the real Beeper Server on made-up data for beeper.el's tests,
;; through scripts/harness (see its README.md): a test starts a harness
;; of its own on a world file, and makes things happen in it by
;; posting sync payloads to /beeper-el/harness/sync, as the Go SDK would
;; deliver them.  The events are shaped as scripts/harness/world.mjs
;; makes the world's, so the server reads them by its own rules.
;;
;; A harness server is reachable only from inside its namespaces, so a
;; test runs in an Emacs that `scripts/harness/run --bare' starts, as
;; `make harness-test' does: each harness it starts then shares that
;; Emacs's loopback.  Anywhere else, and when the installed server
;; cannot run a harness, `beeper-test-with-harness' skips.
;;
;; Writes beeper.el sends still fail there (the server would send them to
;; Matrix): only reads and what is injected work.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'beeper-test-helpers)

(defconst beeper-harness-root
  (expand-file-name ".." (file-name-directory
                          (or load-file-name buffer-file-name)))
  "The checkout, where scripts/harness is.")

(defvar beeper-harness-url nil "The running harness server's URL.")
(defvar beeper-harness-token nil "The running harness server's token.")
(defvar beeper-harness-data nil
  "The running harness server's data directory, with its logs.")

(defvar beeper-harness--process nil
  "The process of scripts/harness/run that holds the harness, or nil.")

(defvar beeper-harness--unavailable 'unknown
  "Why no harness can run here, a string; nil if one can.
`unknown' until `beeper-harness-unavailable' has looked.")

(defvar beeper-harness--orders (make-hash-table :test #'equal)
  "The newest event order used in each room, by room ID.")

(defvar beeper-harness--events (make-hash-table :test #'equal)
  "Injected events, by event ID, as (ORDER . SENDER).")

(defvar beeper-harness--serial 0
  "Counter making injected event and room IDs unique within a harness.")

(defvar beeper-harness--self nil "The user's Matrix ID on the harness, once known.")

;;;; Starting and stopping

(defconst beeper-harness--hold
  "printf 'beeper-harness-ready %s %s %s\\n' \"$BEEPER_HARNESS_URL\" \
\"$BEEPER_HARNESS_TOKEN\" \"$BEEPER_HARNESS_DATA\"; exec cat >/dev/null"
  "What runs in the harness while a test uses it: it says where the
server is, then waits until its input ends.")

(defun beeper-harness--script ()
  "Return the file name of scripts/harness/run."
  (expand-file-name "scripts/harness/run" beeper-harness-root))

(defun beeper-harness-unavailable ()
  "Return why no harness can run in this Emacs, or nil if one can.
One can only inside `scripts/harness/run --bare', with the installed
server patched and of a version the patch knows."
  (when (eq beeper-harness--unavailable 'unknown)
    (setq beeper-harness--unavailable
          (if (not (getenv "BEEPER_HARNESS_BARE"))
              "not inside scripts/harness/run --bare (make harness-test)"
            (with-temp-buffer
              (if (eq 0 (call-process (beeper-harness--script) nil t nil "--check"))
                  nil
                (string-trim (buffer-string)))))))
  beeper-harness--unavailable)

(cl-defun beeper-harness-start (&key world history)
  "Start a harness server on WORLD, a world file, and wait until it serves it.
WORLD defaults to test/fixtures/world.json; HISTORY, a number, adds
the chat \"Long history\" of that many messages.  Set
`beeper-harness-url', `beeper-harness-token' and `beeper-harness-data'."
  (when beeper-harness--process (beeper-harness-stop))
  (clrhash beeper-harness--orders)
  (clrhash beeper-harness--events)
  (setq beeper-harness--serial 0
        beeper-harness--self nil)
  (let* ((buffer (generate-new-buffer " *beeper-harness*"))
         (process-connection-type nil)
         (process (apply #'start-process "beeper-harness" buffer
                         (beeper-harness--script)
                         (append (and world (list "--world" (expand-file-name world)))
                                 (and history (list "--history"
                                                    (number-to-string history)))
                                 (list "--" "sh" "-c" beeper-harness--hold))))
         (end (+ (float-time) 180))
         ready)
    (set-process-query-on-exit-flag process nil)
    (setq beeper-harness--process process)
    (while (and (not ready) (process-live-p process) (< (float-time) end))
      (accept-process-output process 0.1)
      (with-current-buffer buffer
        (goto-char (point-min))
        (when (re-search-forward
               "^beeper-harness-ready \\(\\S-+\\) \\(\\S-+\\) \\(.+\\)$" nil t)
          (setq ready t
                beeper-harness-url (match-string 1)
                beeper-harness-token (match-string 2)
                beeper-harness-data (match-string 3)))))
    (unless ready
      (let ((output (with-current-buffer buffer (buffer-string))))
        (beeper-harness-stop)
        (error "The harness did not start: %s" output)))))

(defun beeper-harness-stop ()
  "Stop the harness server, which removes its data directory."
  (when-let* ((process beeper-harness--process))
    (setq beeper-harness--process nil)
    (when (process-live-p process)
      (ignore-errors (process-send-eof process))
      (let ((end (+ (float-time) 20)))
        (while (and (process-live-p process) (< (float-time) end))
          (accept-process-output process 0.1))))
    ;; The whole process group, should it still be there.
    (when (process-live-p process) (delete-process process))
    (kill-buffer (process-buffer process)))
  (setq beeper-harness-url nil beeper-harness-token nil beeper-harness-data nil))

;;;; Talking to it

(defun beeper-harness--curl (method path &optional body)
  "Send METHOD to PATH on the harness with BODY as JSON; return the answer.
The answer is parsed with alists, and arrays as lists.  This goes
round beeper.el's API layer, so the test sees none of it."
  (unless beeper-harness-url (error "No harness is running"))
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (when body (insert (json-serialize body)))
    (let* ((coding-system-for-read 'binary)
           (status (apply #'call-process-region (point-min) (point-max) "curl"
                          t t nil "-sS" "--fail-with-body" "-X" method
                          "-H" (concat "Authorization: Bearer " beeper-harness-token)
                          (append (and body (list "-H" "Content-Type: application/json"
                                                  "--data-binary" "@-"))
                                  (list (concat beeper-harness-url path))))))
      (let ((text (decode-coding-string (buffer-string) 'utf-8)))
        (unless (eq status 0)
          (error "Harness %s %s failed (%s): %s" method path status text))
        (json-parse-string text :object-type 'alist :array-type 'list
                           :null-object nil :false-object nil)))))

(defun beeper-harness-get (path)
  "GET PATH from the harness server, parsed with alists and lists."
  (beeper-harness--curl "GET" path))

(defun beeper-harness-sync (&rest rooms)
  "Feed the harness server one sync payload of ROOMS.
Each room is as `beeper-harness-room' makes it.  Return when the
server has handled it."
  (beeper-harness--curl
   "POST" "/beeper-el/harness/sync"
   `((total_room_count . ,(length rooms))
     (data . ((rooms . ,(vconcat rooms))
              (account_data . ((events . []))))))))

(defun beeper-harness--path (chat-id &optional rest)
  "Return the API path of CHAT-ID, followed by REST."
  (concat "/v1/chats/" (url-hexify-string chat-id) rest))

(defun beeper-harness-chat (chat-id)
  "Return CHAT-ID as the harness server serves it."
  (beeper-harness-get (beeper-harness--path chat-id)))

(defun beeper-harness-messages (chat-id)
  "Return the newest page of CHAT-ID's messages, newest first."
  (alist-get 'items (beeper-harness-get (beeper-harness--path chat-id "/messages"))))

(defun beeper-harness-self ()
  "Return the user's Matrix ID."
  (or beeper-harness--self
      (setq beeper-harness--self
            (alist-get 'id (alist-get 'user (cl-find "matrix"
                                                     (beeper-harness-get "/v1/accounts")
                                                     :key (lambda (a) (alist-get 'accountID a))
                                                     :test #'equal))))))

(defun beeper-harness-other (chat-id)
  "Return the ID of the first participant of CHAT-ID who is not the user.
Someone who has left does not count."
  (or (alist-get 'id (cl-find-if (lambda (p) (not (or (alist-get 'isSelf p)
                                                      (alist-get 'hasExited p))))
                                 (alist-get 'items (alist-get 'participants
                                                              (beeper-harness-chat chat-id)))))
      (error "%s has no one but the user" chat-id)))

(defun beeper-harness-event-id (msg)
  "Return the Matrix event ID of MSG, a `beeper-msg'."
  (alist-get 'eventID (beeper-msg-raw msg)))

;;;; Events

(defun beeper-harness--next-order (room-id)
  "Return the order for the next event in ROOM-ID, after all others.
The first time, after the newest message the server serves."
  (puthash room-id
           (1+ (or (gethash room-id beeper-harness--orders)
                   (apply #'max 0 (mapcar (lambda (m) (string-to-number
                                                       (alist-get 'sortKey m)))
                                          (beeper-harness-messages room-id)))))
           beeper-harness--orders))

(defun beeper-harness--new-event-id ()
  "Return an event ID no event of the world or the harness has."
  (format "$beeper-el-harness-%d" (cl-incf beeper-harness--serial)))

(cl-defun beeper-harness-event (room-id type sender content
                                        &key state-key order unsigned event-id time)
  "Return a ROOM-ID event of TYPE from SENDER with CONTENT, an alist.
It is stamped TIME, seconds since the epoch, by default now, and comes
after every other event of the room unless ORDER, its
`com.beeper.hs.order', says otherwise.  STATE-KEY
makes it a state event; UNSIGNED adds to its unsigned part.  EVENT-ID
defaults to a new one.  The event is remembered, so that a receipt,
reaction or edit can find its order and sender."
  (let ((order (or order (beeper-harness--next-order room-id)))
        (event-id (or event-id (beeper-harness--new-event-id))))
    (puthash event-id (cons order sender) beeper-harness--events)
    `((type . ,type)
      (sender . ,sender)
      (origin_server_ts . ,(truncate (* 1000 (or time (float-time)))))
      (event_id . ,event-id)
      (room_id . ,room-id)
      (content . ,content)
      ,@(and state-key `((state_key . ,state-key)))
      (unsigned . ((com.beeper.hs.order . ,order) ,@unsigned)))))

(cl-defun beeper-harness-room (room-id &key state timeline ephemeral
                                       account-data (type 0))
  "Return the sync data of ROOM-ID with these lists of events.
TYPE is 0 for a joined room, 1 for an invite, 2 for one deleted."
  `((type . ,type)
    (room_id . ,room-id)
    (state . ,(vconcat state))
    (timeline . ,(vconcat timeline))
    (ephemeral . ,(vconcat ephemeral))
    (account_data . ,(vconcat account-data))))

(defun beeper-harness--inject (room-id &rest events)
  "Feed EVENTS to ROOM-ID's timeline; return the first one's ID."
  (beeper-harness-sync (beeper-harness-room room-id :timeline events))
  (alist-get 'event_id (car events)))

(defun beeper-harness--known (chat-id event-id)
  "Return (ORDER . SENDER) of EVENT-ID in CHAT-ID.
It is an injected event, or a message on the newest page."
  (or (gethash event-id beeper-harness--events)
      (when-let* ((msg (cl-find event-id (beeper-harness-messages chat-id)
                                :key (lambda (m) (alist-get 'eventID m))
                                :test #'equal)))
        (cons (string-to-number (alist-get 'sortKey msg))
              (alist-get 'senderID msg)))
      (error "No event %s on the newest page of %s" event-id chat-id)))

;;;; Messages

(defun beeper-harness--text (text html)
  "Return the content fields of a message TEXT, or of HTML with TEXT plain."
  `((body . ,text)
    ,@(and html `((format . "org.matrix.custom.html")
                  (formatted_body . ,html)))))

(cl-defun beeper-harness-receive (chat-id text &key sender reply-to html notice time)
  "Make the message TEXT arrive in CHAT-ID; return its event ID.
SENDER defaults to the chat's other person (`beeper-harness-other').
REPLY-TO is the event ID it replies to, HTML its formatted body, and
NOTICE non-nil makes it a notice.  TIME stamps it, as a bridge may
stamp a message late; it still comes after every other."
  (let ((sender (or sender (beeper-harness-other chat-id))))
    (beeper-harness--inject
     chat-id
     (beeper-harness-event
      chat-id "m.room.message" sender
      `((msgtype . ,(if notice "m.notice" "m.text"))
        ,@(beeper-harness--text text html)
        ,@(and reply-to `((m.relates_to . ((m.in_reply_to . ((event_id . ,reply-to)))))))
        (m.mentions . ,(make-hash-table)))
      :time time))))

(defconst beeper-harness--msgtypes
  '((image . "m.image") (gif . "m.image") (video . "m.video") (audio . "m.audio")
    (voice . "m.audio") (file . "m.file") (sticker . nil))
  "Attachment kinds and their msgtype; a sticker is an event of its own.")

(cl-defun beeper-harness-receive-attachment
    (chat-id &key sender (kind 'image) (name "photo.jpg") (mimetype "image/jpeg")
             (size 48213) (width 640) (height 480) duration caption
             (url "mxc://beeper.local/harness-attachment"))
  "Make a message with an attachment arrive in CHAT-ID; return its event ID.
KIND is one of `image', `gif', `video', `audio', `voice', `file' and
`sticker'.  NAME, MIMETYPE, SIZE in bytes, WIDTH, HEIGHT and DURATION
in seconds describe the file, at URL; CAPTION is the message's text.
The file itself is nowhere: the harness has no homeserver to serve it.
SENDER defaults to the chat's other person."
  (let* ((sender (or sender (beeper-harness-other chat-id)))
         (msgtype (or (assq kind beeper-harness--msgtypes)
                      (error "Unknown attachment kind %s" kind)))
         (visual (memq kind '(image gif video sticker))))
    (beeper-harness--inject
     chat-id
     (beeper-harness-event
      chat-id (if (eq kind 'sticker) "m.sticker" "m.room.message") sender
      `(,@(and (cdr msgtype) `((msgtype . ,(cdr msgtype))))
        (body . ,(or caption name))
        (filename . ,name)
        (url . ,url)
        (info . ((mimetype . ,mimetype)
                 (size . ,size)
                 ,@(and visual `((w . ,width) (h . ,height)))
                 ,@(and duration `((duration . ,(round (* 1000 duration)))))
                 ,@(and (eq kind 'gif) '((fi.mau.gif . t)))))
        ,@(and (eq kind 'voice) `((org.matrix.msc3245.voice . ,(make-hash-table))))
        (m.mentions . ,(make-hash-table)))))))

(cl-defun beeper-harness-edit (chat-id event-id text &key sender html)
  "Make the message EVENT-ID in CHAT-ID read TEXT now; return the edit's ID.
SENDER, by default the message's own, makes the edit.  HTML is its
formatted body."
  (let ((sender (or sender (cdr (beeper-harness--known chat-id event-id))))
        (new (beeper-harness--text text html)))
    (beeper-harness--inject
     chat-id
     (beeper-harness-event
      chat-id "m.room.message" sender
      `((msgtype . "m.text")
        ,@(beeper-harness--text (concat "* " text) (and html (concat "* " html)))
        (m.new_content . ((msgtype . "m.text") ,@new (m.mentions . ,(make-hash-table))))
        (m.relates_to . ((rel_type . "m.replace") (event_id . ,event-id))))))))

(cl-defun beeper-harness-delete (chat-id event-id &key sender hidden)
  "Delete the event EVENT-ID in CHAT-ID for everyone; return the redaction's ID.
SENDER, by default the message's own, deletes it.  HIDDEN leaves no
placeholder where it was, as some networks do."
  (let ((sender (or sender (cdr (beeper-harness--known chat-id event-id)))))
    (beeper-harness--inject
     chat-id
     `((redacts . ,event-id)
       ,@(beeper-harness-event
          chat-id "m.room.redaction" sender
          `((redacts . ,event-id)
            ,@(and hidden '((com.beeper.dont_render_redacted_placeholder . t)))))))))

(cl-defun beeper-harness-react (chat-id event-id key &key sender)
  "React to EVENT-ID in CHAT-ID with KEY, an emoji; return the reaction's ID.
SENDER defaults to the chat's other person.  Take a reaction back by
deleting it with `beeper-harness-delete'."
  (let ((sender (or sender (beeper-harness-other chat-id))))
    (beeper-harness--inject
     chat-id
     (beeper-harness-event
      chat-id "m.reaction" sender
      `((m.relates_to . ((rel_type . "m.annotation")
                         (event_id . ,event-id)
                         (key . ,key))))))))

;;;; What is not in the timeline

(defun beeper-harness-typing (chat-id &rest user-ids)
  "Say that USER-IDS are typing in CHAT-ID, and no one else.
With none, no one is typing."
  (beeper-harness-sync
   (beeper-harness-room
    chat-id :ephemeral `(((type . "m.typing")
                          (content . ((user_ids . ,(vconcat user-ids)))))))))

(defun beeper-harness-read-by (chat-id user-id event-id)
  "Make USER-ID's read receipt in CHAT-ID move to EVENT-ID.
For the user's own ID, that is where the user has read to."
  (let* ((order (car (beeper-harness--known chat-id event-id)))
         (receipt `((ts . ,(truncate (* 1000 (float-time))))
                    (com.beeper.hs.order . ,order)))
         (content `((,(intern event-id)
                     . ((m.read . ((,(intern user-id) . ,receipt))))))))
    (beeper-harness-sync
     (beeper-harness-room chat-id :ephemeral `(((type . "m.receipt")
                                                (content . ,content)))))))

;;;; Membership

(defun beeper-harness--member (chat-id user-id membership by &optional before)
  "Return USER-ID's membership event in CHAT-ID, sent by BY.
MEMBERSHIP is \"join\" or \"leave\"; BEFORE is the one it replaces."
  (let ((name (alist-get 'fullName
                         (cl-find user-id (alist-get 'items (alist-get 'participants
                                                                      (beeper-harness-chat chat-id)))
                                  :key (lambda (p) (alist-get 'id p)) :test #'equal))))
    (beeper-harness-event
     chat-id "m.room.member" by
     `((membership . ,membership) ,@(and name `((displayname . ,name))))
     :state-key user-id
     :unsigned `((prev_content . ((membership . ,(or before "join"))
                                  ,@(and name `((displayname . ,name)))))))))

(defun beeper-harness--remover (chat-id)
  "Return who removes and adds people in CHAT-ID: the bridge bot, else someone."
  (let* ((chat (beeper-harness-chat chat-id))
         (account (alist-get 'accountID chat)))
    (if (equal account "matrix")
        (beeper-harness-other chat-id)
      (beeper-harness--bot (beeper-harness--account account)))))

(cl-defun beeper-harness-remove-self (chat-id &key by)
  "Remove the user from CHAT-ID, as BY, by default its bridge's bot."
  (beeper-harness--inject
   chat-id (beeper-harness--member chat-id (beeper-harness-self) "leave"
                                   (or by (beeper-harness--remover chat-id)))))

(cl-defun beeper-harness-add-self (chat-id &key by)
  "Add the user back to CHAT-ID, as BY, by default its bridge's bot."
  (beeper-harness--inject
   chat-id (beeper-harness--member chat-id (beeper-harness-self) "join"
                                   (or by (beeper-harness--remover chat-id))
                                   "leave")))

;;;; New chats

(defun beeper-harness--account (account-id)
  "Return the account ACCOUNT-ID as the harness server serves it."
  (or (cl-find account-id (beeper-harness-get "/v1/accounts")
               :key (lambda (a) (alist-get 'accountID a)) :test #'equal)
      (error "No account %s" account-id)))

(defun beeper-harness--bot (account)
  "Return the bridge bot of ACCOUNT, as scripts/harness/world.mjs names it."
  (let-alist account
    (if (equal .bridge.provider "local")
        (format "@_bridgebot:%s.localhost" .bridge.id)
      (format "@%sbot:beeper.local" .bridge.id))))

(defun beeper-harness--bridged-id (account local)
  "Return a Matrix ID on ACCOUNT's bridge: a room's with LOCAL a room ID's
local part (it starts with !), else a user's."
  (let-alist account
    (concat local ":" (if (equal .bridge.provider "local")
                          (format "%s.%s.localhost"
                                  (if (string-prefix-p "!" local) .loginID .bridge.id)
                                  .bridge.id)
                        "beeper.local"))))

(cl-defun beeper-harness-message-request (account-id &key (name "Stranger")
                                                     sender (text "Hello, is this you?"))
  "Make a message request arrive on ACCOUNT-ID, a bridged account.
It is a new single chat with NAME, whose first message is TEXT from
SENDER, a new user by default.  Return the chat's ID."
  (let* ((account (beeper-harness--account account-id))
         (bridge (alist-get 'bridge account))
         (bot (beeper-harness--bot account))
         (n (cl-incf beeper-harness--serial))
         (room (beeper-harness--bridged-id account (format "!harnessrequest%d" n)))
         (sender (or sender (beeper-harness--bridged-id
                             account (format "@%s_harness%d" (alist-get 'type bridge) n))))
         (self (beeper-harness-self))
         (order -100)
         (state (lambda (type sender content &optional key)
                  (beeper-harness-event room type sender content
                                        :state-key (or key "") :order (cl-incf order)))))
    (puthash room 0 beeper-harness--orders)
    (beeper-harness-sync
     (beeper-harness-room
      room
      :state
      (list (funcall state "m.room.create" bot `((creator . ,bot) (room_version . "10")))
            (funcall state "m.bridge" bot
                     `((bridgebot . ,bot) (creator . ,bot)
                       (protocol . ((id . ,(alist-get 'type bridge))
                                    (displayname . ,(alist-get 'network account))))
                       (channel . ((id . ,(substring (car (split-string room ":")) 1))
                                   (displayname . ,name)
                                   (fi.mau.receiver . ,(alist-get 'loginID account))
                                   (com.beeper.message_request . t)))
                       (com.beeper.bridge_name . ,(alist-get 'id bridge))
                       (com.beeper.room_type . "dm")
                       (com.beeper.room_type.v2 . "dm"))
                     (format "%s/%s" (alist-get 'id bridge) room))
            (funcall state "m.room.power_levels" bot
                     `((users . ((,(intern bot) . 100)))
                       (users_default . 0) (events_default . 0) (state_default . 50)))
            (funcall state "m.room.name" bot `((name . ,name)))
            (funcall state "m.room.member" sender
                     `((membership . "join") (displayname . ,name)) sender)
            (funcall state "m.room.member" self '((membership . "join")) self))
      :timeline
      (list (beeper-harness-event room "m.room.message" sender
                                  `((msgtype . "m.text") (body . ,text)
                                    (m.mentions . ,(make-hash-table)))))
      :account-data `(((type . "m.tag") (content . ((tags . ,(make-hash-table))))))))
    room))

;;;; Running a test on a harness

(cl-defmacro beeper-test-with-harness ((&key world history (connect t) ready)
                                       &rest body)
  "Run BODY against a fresh harness server on WORLD, a world file.
HISTORY adds a chat of that many messages, as for
`beeper-harness-start'.  CONNECT and READY are as for
`beeper-test-with-fake', and so is what BODY runs with: the store is
connected and loaded, has seen the patch, and the fetches that set
off are answered.  Afterwards the harness is stopped.  The test is
skipped where no harness can run (`beeper-harness-unavailable')."
  (declare (indent 1) (debug (sexp body)))
  `(progn
     (when-let* ((why (beeper-harness-unavailable)))
       (ert-skip (concat "No harness: " why)))
     (beeper-test--with-server
         (:profile "harness"
          :start (beeper-harness-start :world ,world :history ,history)
          :stop (beeper-harness-stop)
          :url beeper-harness-url :token beeper-harness-token
          :patched t :connect ,connect :ready ,ready)
       ,@body)))

(provide 'beeper-harness)

;;; beeper-harness.el ends here
