;;; beeper-api-test.el --- Tests for beeper-api  -*- lexical-binding: t; -*-

;;; Commentary:

;; JSON to structs, query encoding, ordering and the write guard.  The
;; requests themselves are exercised against the fake server in
;; beeper-sync-test.el.

;;; Code:

(require 'ert)
(require 'beeper-api)

(defun beeper-api-test--json (string)
  "Parse STRING as the API layer does."
  (json-parse-string string :object-type 'alist :array-type 'list
                     :null-object nil :false-object nil))

(ert-deftest beeper-api-test-query-string ()
  (should (equal (beeper-api--query-string
                  '((a . "x y") (b . nil) (c . t) (d . :false) (e . ("1" "2"))))
                 "a=x%20y&c=true&d=false&e=1&e=2")))

(ert-deftest beeper-api-test-user-name ()
  ;; The first name the server gives; the user's own entry with none is
  ;; "You" (the Matrix account in a bridged chat), anyone else's its ID.
  (cl-flet ((name (json) (beeper-user-name (beeper-api--user json))))
    (should (equal (name '((id . "u") (fullName . "Ann") (username . "ann")))
                   "Ann"))
    (should (equal (name '((id . "u") (displayText . "+1 555") (username . "ann")))
                   "+1 555"))
    (should (equal (name '((id . "u") (username . "ann"))) "ann"))
    (should (equal (name '((id . "@me:beeper.com") (isSelf . t))) "You"))
    (should (equal (name '((id . "@me:beeper.com") (isSelf . t) (fullName . "Lex")))
                   "Lex"))
    (should (equal (name '((id . "@x:beeper.com"))) "@x:beeper.com"))))

(ert-deftest beeper-api-test-time ()
  (should (= (beeper-api--time "2026-01-02T03:04:05.000Z")
             (float-time (encode-time '(5 4 3 2 1 2026 nil nil t)))))
  ;; Milliseconds are kept.
  (should (< (abs (- (beeper-api--time "2026-01-02T03:04:05.250Z")
                     (beeper-api--time "2026-01-02T03:04:05Z")
                     0.25))
             1e-6))
  (should-not (beeper-api--time nil))
  (should-not (beeper-api--time "")))

(ert-deftest beeper-api-test-chat ()
  (let ((chat (beeper-api-chat
               (beeper-api-test--json
                "{\"id\":\"!a:x\",\"accountID\":\"wa\",\"network\":\"WhatsApp\",
                  \"title\":\"T\",\"type\":\"group\",\"isPinned\":true,
                  \"isMuted\":false,\"unreadCount\":3,
                  \"lastActivity\":\"2026-01-02T03:04:05.000Z\",
                  \"participants\":{\"items\":[{\"id\":\"@u:x\",\"fullName\":\"U\",
                                    \"isSelf\":true}],\"hasMore\":false,\"total\":1},
                  \"draft\":{\"text\":\"hi\"},
                  \"preview\":{\"id\":\"m1\",\"chatID\":\"!a:x\",\"accountID\":\"wa\",
                               \"senderID\":\"@u:x\",\"timestamp\":\"2026-01-02T03:04:05.000Z\",
                               \"sortKey\":\"42\",\"text\":\"x\",\"isSender\":true}}"))))
    (should (eq (beeper-chat-type chat) 'group))
    (should (beeper-chat-pinned-p chat))
    (should-not (beeper-chat-muted-p chat))
    (should (= (beeper-chat-unread-count chat) 3))
    (should (equal (beeper-chat-draft chat) "hi"))
    (should (beeper-user-self-p (car (beeper-chat-participants chat))))
    (should (= (beeper-msg-sort-num (beeper-chat-preview chat)) 42))
    (should (beeper-msg-sender-p (beeper-chat-preview chat)))
    (should-not (beeper-chat-request-p chat))))

(ert-deftest beeper-api-test-chat-order ()
  (let ((mk (lambda (id pinned time)
              (beeper-api-chat `((id . ,id) (isPinned . ,pinned)
                                 (lastActivity . ,time))))))
    (let ((old-pinned (funcall mk "a" t "2020-01-01T00:00:00Z"))
          (new (funcall mk "b" nil "2026-01-01T00:00:00Z"))
          (new-tie (funcall mk "c" nil "2026-01-01T00:00:00Z")))
      (should (beeper-chat-order< old-pinned new))
      (should (beeper-chat-order< new new-tie))
      (should-not (beeper-chat-order< new-tie new)))))

(ert-deftest beeper-api-test-msg ()
  (let ((msg (beeper-api-msg
              (beeper-api-test--json
               "{\"id\":\"m\",\"chatID\":\"c\",\"accountID\":\"a\",\"senderID\":\"@s:x\",
                 \"timestamp\":\"2026-01-02T03:04:05.000Z\",\"sortKey\":\"7\",
                 \"type\":\"POLL\",
                 \"attachments\":[{\"type\":\"img\",\"id\":\"mxc://e/1\",
                                   \"size\":{\"width\":3,\"height\":4}}],
                 \"reactions\":[{\"id\":\"r\",\"reactionKey\":\"👍\",
                                 \"participantID\":\"@p:x\",\"emoji\":true}],
                 \"poll\":{\"question\":\"Q?\",\"isFinal\":false,
                           \"answers\":[{\"id\":\"1\",\"text\":\"Yes\"}],
                           \"responses\":{\"1\":[\"@p:x\"]}}}"))))
    (should (equal (beeper-msg-sender-name msg) "@s:x"))
    (should (= (beeper-attachment-width (car (beeper-msg-attachments msg))) 3))
    (should (beeper-reaction-emoji-p (car (beeper-msg-reactions msg))))
    (should (equal (beeper-poll-answers (beeper-msg-poll msg)) '(("1" . "Yes"))))
    (should (equal (beeper-poll-responses (beeper-msg-poll msg))
                   '(("1" "@p:x"))))))

(defun beeper-api-test--msg (id chat time key)
  "Return a message ID in CHAT with timestamp TIME and sort key KEY."
  (beeper-api-msg `((id . ,id) (chatID . ,chat) (timestamp . ,time)
                    (sortKey . ,key))))

(ert-deftest beeper-api-test-msg-order ()
  ;; In one chat, the sort key decides, even against the timestamp.
  (let ((late (beeper-api-test--msg "a" "c" "2026-01-02T00:00:00Z" "9"))
        (early (beeper-api-test--msg "b" "c" "2026-01-01T00:00:00Z" "10"))
        (no-key (beeper-api-test--msg "$e" "c" "2026-01-01T12:00:00Z" "$e")))
    (should (beeper-msg-order< late early))
    (should-not (beeper-msg-order< early late))
    ;; A sort key that is no number leaves it to time.
    (should (beeper-msg-order< early no-key))
    (should (beeper-msg-order< no-key late))))

(ert-deftest beeper-api-test-msg-merged-order ()
  ;; Across chats, time decides, then the chat ID, then the sort key.
  (let ((a (beeper-api-test--msg "a" "x" "2026-01-02T00:00:00Z" "1"))
        (b (beeper-api-test--msg "b" "y" "2026-01-01T00:00:00Z" "99"))
        (c (beeper-api-test--msg "c" "x" "2026-01-01T00:00:00Z" "100"))
        (d (beeper-api-test--msg "d" "x" "2026-01-01T00:00:00Z" "50")))
    (should (beeper-msg-merged-order< b a))
    (should (beeper-msg-merged-order< c b))
    (should (beeper-msg-merged-order< d c))
    (should-not (beeper-msg-merged-order< a d))))

(ert-deftest beeper-api-test-write-guard ()
  (let ((beeper-api--inhibit-writes t)
        (beeper-profiles '(("t" :url "http://127.0.0.1:9" :token "x")))
        (beeper-profile "t")
        result)
    (should-not (beeper-api-request 'post "/v1/chats/x/read"
                                    :else (lambda (e) (setq result e))))
    (with-timeout (2 (ert-fail "no callback"))
      (while (not result) (accept-process-output nil 0.01)))
    (should (eq (beeper-api-error-kind result) 'refused))))

(ert-deftest beeper-api-test-connection-keeps-profile ()
  "An open connection keeps to the server its profile named when it opened.
Requests and the WebSocket both go there, each with the token as it is
then; once the connection is closed, the profile is read again."
  (let* ((tokens 0)
         (beeper-profiles `(("a" :url "http://127.0.0.1:1111/"
                             :token ,(lambda () (format "t%d" (cl-incf tokens))))
                            ("b" :url "http://127.0.0.1:2222" :token "tb")))
         (beeper-profile "a")
         (beeper-api--connection nil)
         (beeper-api--ws nil)
         (auth (lambda (headers)
                 (alist-get "Authorization" headers nil nil #'equal)))
         sent)
    (cl-letf (((symbol-function 'plz)
               (lambda (_method url &rest keys)
                 (push (list url (funcall auth (plist-get keys :headers))) sent)
                 nil))
              ((symbol-function 'websocket-open)
               (lambda (url &rest keys)
                 (push (list url (funcall auth (plist-get keys
                                                          :custom-header-alist)))
                       sent)
                 nil)))
      (unwind-protect
          (progn
            (beeper-api-open-connection)
            (setq beeper-profile "b")
            (beeper-api-request 'get "/v1/info")
            (beeper-api-ws-open)
            (should (equal (nreverse sent)
                           '(("http://127.0.0.1:1111/v1/info" "Bearer t1")
                             ("ws://127.0.0.1:1111/v1/ws" "Bearer t2"))))
            (should (equal (beeper-api-profile-name) "a"))
            (beeper-api-close-connection)
            (should (equal (beeper-api-base-url) "http://127.0.0.1:2222"))
            (should (equal (beeper-api-profile-name) "b")))
        (beeper-api-close-connection)))))

(defmacro beeper-api-test--with-target (file profiles &rest body)
  "Run BODY with FILE, a symbol, bound to the name of a new target file.
PROFILES, a form that may use FILE, is `beeper-profiles', the first one
in use.  No connection is open before or after, and the file is gone
afterwards."
  (declare (indent 2))
  `(let* ((,file (make-temp-file "beeper-target" nil ".json"))
          (beeper-profiles ,profiles)
          (beeper-profile (caar beeper-profiles))
          (beeper-api--connection nil)
          (beeper-api--ws nil)
          (beeper-api--target-cache nil))
     (unwind-protect (progn ,@body)
       (beeper-api-close-connection)
       (delete-file ,file))))

(ert-deftest beeper-api-test-connection-rereads-target ()
  "Opening a connection reads the target file again.
The server rewrites it with a new port when it restarts."
  (beeper-api-test--with-target file `(("t" :target-file ,file))
    (cl-flet ((write (port)
                (with-temp-file file
                  (insert (json-serialize `((port . ,port)))))))
      (write 1111)
      (beeper-api-open-connection)
      (should (equal (beeper-api-base-url) "http://127.0.0.1:1111"))
      (write 2222)
      (beeper-api-open-connection)
      (should (equal (beeper-api-base-url) "http://127.0.0.1:2222")))))

(ert-deftest beeper-api-test-server-command ()
  "The server starts from the executable the Beeper CLI recorded.
A profile whose :server-command is nil never starts one."
  (let* ((dir (make-temp-file "beeper-cli" t))
         (binary (expand-file-name "beeper-server" dir))
         (target (expand-file-name "server.json" dir))
         (beeper-api--installations-file
          (expand-file-name "installations.json" dir))
         (beeper-profiles `(("t" :target-file ,target)
                            ("n" :target-file ,target :server-command nil)))
         (beeper-profile "t")
         (beeper-api--connection nil)
         (beeper-api--target-cache nil))
    (unwind-protect
        (progn
          (write-region "" nil binary)
          (set-file-modes binary #o755)
          (with-temp-file beeper-api--installations-file
            (insert (json-serialize `((server (path . ,binary))))))
          (with-temp-file target
            (insert (json-serialize '((port . 23374) (dataDir . "/data")
                                      (serverEnv . "production")))))
          (should (equal (beeper-api-server-command)
                         (list binary "--host=127.0.0.1" "--port=23374"
                               "--data-dir=/data" "--server-env=production")))
          (let ((beeper-profile "n"))
            (should-not (beeper-api-server-command))))
      (delete-directory dir t))))

(ert-deftest beeper-api-test-store-token ()
  "A new token goes where the profile reads it, the rest of the file kept.
A profile whose :token is a string gets told where to put it."
  (beeper-api-test--with-target file `(("t" :target-file ,file)
                                      ("s" :target-file ,file :token "old"))
    (with-temp-file file
      (insert "{\"url\": null, \"port\": 1111, \"auth\": \
{\"accessToken\": \"old\", \"tokenType\": \"Bearer\"}}"))
    (should (equal (beeper-api--token) "old"))
    (should (eq (beeper-api-store-token "new") t))
    (should (equal (beeper-api--token) "new"))
    (should (equal (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'alist))
                   '((url . :null) (port . 1111)
                     (auth (accessToken . "new") (tokenType . "Bearer")))))
    (let ((beeper-profile "s"))
      (should (equal (beeper-api-store-token "newer")
                     "Set the :token of profile s in `beeper-profiles' to it.")))
    (should (equal (beeper-api--token) "new"))))

(ert-deftest beeper-api-test-tool-error-reason ()
  "A failure inside a tool is told in the network's words, as Desktop does."
  (let ((tool-error (lambda (details)
                      (beeper-api--http-error
                       500 `((message . "Failed to execute tool: submitLoginStep")
                             (code . "TOOL_EXECUTION_ERROR")
                             ,@(and details `((details . ,details))))))))
    (should (equal (beeper-api-error-string
                    (funcall tool-error '((internalError . "incorrect password")
                                          (displayError . "") (canRetry)
                                          (name . "SDKError"))))
                   "incorrect password"))
    (should (equal (beeper-api-error-string
                    (funcall tool-error '((internalError . "M_FORBIDDEN")
                                          (displayError . "Wrong code"))))
                   "Wrong code"))
    ;; An error that is no SDK error comes as {} or not at all.
    (dolist (details '(nil ((cause))))
      (should (equal (beeper-api-error-string (funcall tool-error details))
                     "Failed to execute tool: submitLoginStep (500)"))))
  (let ((err (beeper-api--http-error
              400 '((message . "Invalid input") (code . "VALIDATION_ERROR")
                    (details (issues . [((message . "Required"))]))))))
    (should (equal (beeper-api-error-string err) "Invalid input (400)"))
    (should (equal (beeper-api-error-code err) "VALIDATION_ERROR")))
  (should (equal (beeper-api-error-code
                  (beeper-api--http-error 403 '((errcode . "M_FORBIDDEN")
                                                (error . "Not allowed"))))
                 "M_FORBIDDEN"))
  (should (equal (beeper-api-error-message (beeper-api--http-error 502 nil))
                 "HTTP 502")))

(provide 'beeper-api-test)

;;; beeper-api-test.el ends here
