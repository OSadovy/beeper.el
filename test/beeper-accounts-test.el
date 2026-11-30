;;; beeper-accounts-test.el --- The accounts buffer and logging in  -*- lexical-binding: t; -*-

;;; Commentary:

;; beeper-accounts.el against test/beeper-fake.el.  Prompts are
;; answered by stubs that record what they were asked.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-accounts)
(require 'beeper-root)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defmacro beeper-accounts-test--with-fake (&rest body)
  "Run BODY connected to a fresh fake server, with prompts stubbed."
  (declare (indent 0) (debug t))
  `(let ((kill-ring nil))
     (beeper-test-with-fake
         (:ready (and (eq beeper-connection-state 'ready)
                      (null beeper-store-loading)
                      (beeper-store-accounts)))
       (beeper-test-with-prompts
         (cl-letf (((symbol-function 'pop-to-buffer)
                    (lambda (buffer &rest _) (switch-to-buffer buffer))))
           ,@body)))))

(defun beeper-accounts-test--login-text ()
  "Return the text of the login buffer, or nil."
  (let ((buffer (get-buffer "*Beeper login*")))
    (and buffer (with-current-buffer buffer
                  (buffer-substring-no-properties (point-min) (point-max))))))

(defun beeper-accounts-test--login-shows (regexp)
  "Wait until the login buffer matches REGEXP."
  (beeper-test-wait
   (lambda () (let ((text (beeper-accounts-test--login-text)))
                (and text (string-match-p regexp text))))))

(defun beeper-accounts-test--requests ()
  "Return the requests the fake received, but GETs of accounts and labels."
  (cl-remove-if (lambda (r) (member (plist-get r :path) '("/v1/accounts" "/v1/labels")))
                (beeper-fake-requests)))

(defun beeper-accounts-test--wait-writes (n)
  "Wait until the fake has received N requests that are not GET."
  (beeper-test-wait (lambda () (= (length (beeper-test-writes)) n))))

(defun beeper-accounts-test--wait-methods (methods)
  "Wait until the methods of the requests that are not GET are METHODS."
  (beeper-test-wait
   (lambda () (equal (mapcar (lambda (r) (plist-get r :method)) (beeper-test-writes))
                     methods))))

(defun beeper-accounts-test--account (network)
  "Return the stored account on NETWORK."
  (or (cl-find network (beeper-store-accounts)
               :key #'beeper-account-network :test #'equal)
      (error "No %s account" network)))

(defun beeper-accounts-test--session-path (bridge)
  "Return the path of the login sessions of BRIDGE."
  (format "/v1/bridges/%s/login-sessions" bridge))

;;;; The list

(ert-deftest beeper-accounts-test-every-status ()
  "Each account status is shown in words, with its status text."
  (let ((beeper-store--accounts
         (cl-loop for status in '("connected" "connecting" "backfilling"
                                  "connection_required" "reconnect_required"
                                  "attention_required" "disconnected" "disabled")
                  for i from 1
                  collect (beeper-api--account
                           `((accountID . ,(format "acc%d" i)) (loginID . ,(format "l%d" i))
                             (bridge (id . "b") (type . "t") (provider . "cloud"))
                             (network . ,(format "Net%d" i))
                             (user (id . "u") (fullName . ,(format "User %d" i)))
                             (status . ,status)
                             ,@(and (equal status "attention_required")
                                    '((statusText . "Open the app on your phone")))))))
        (beeper-connection-state 'ready))
    (with-temp-buffer
      (beeper-accounts-mode)
      (beeper-accounts--render)
      (let ((lines (split-string (buffer-substring-no-properties (point-min) (point-max))
                                 "\n")))
        (should (equal (car lines) "Beeper accounts, connected"))
        (should (equal (cl-subseq lines 2 10)
                       '("Net1  User 1  connected"
                         "Net2  User 2  connecting"
                         "Net3  User 3  backfilling"
                         "Net4  User 4  not logged in"
                         "Net5  User 5  reconnect required"
                         "Net6  User 6  needs attention     Open the app on your phone"
                         "Net7  User 7  disconnected"
                         "Net8  User 8  disabled")))
        (should (equal (nth 11 lines)
                       "a adds an account, l logs in again, D removes, g refreshes, ? shows all keys.")))
      (goto-char (point-min))
      (beeper-accounts-next 1)
      (should (equal (beeper-account-id (get-text-property (point) 'beeper-account)) "acc1"))
      (beeper-accounts-next 2)
      (should (equal (beeper-account-id (get-text-property (point) 'beeper-account)) "acc3"))
      (beeper-accounts-previous 1)
      (should (equal (beeper-account-id (get-text-property (point) 'beeper-account)) "acc2"))
      (should (eq (get-text-property (+ (point) (length "Net2  User 2  ")) 'face)
                  'beeper-accounts-busy))
      (let ((beeper-connection-state 'needs-login))
        (beeper-accounts--render)
        (should (string-match-p "server needs login: M-x beeper-setup signs in"
                                (buffer-string)))
        (should (equal (beeper-account-id (get-text-property (point) 'beeper-account))
                       "acc2"))))))

(ert-deftest beeper-accounts-test-buffer-follows-store ()
  (beeper-accounts-test--with-fake
    (let ((buffer (beeper-accounts)))
      (with-current-buffer buffer
        (should (string-match-p "^Signal +Robin Hale +reconnect required +You were logged out"
                                (buffer-string)))
        (should (= (length (cl-remove-if-not (lambda (l) (string-match-p "  connected$" l))
                                             (split-string (buffer-string) "\n")))
                   5)))
      (beeper-fake--set (beeper-fake--account "signal.7c1e4b2a-93d0-4f6e-8a11-00000000a5e1")
                        'status "connected")
      (with-current-buffer buffer (beeper-accounts-refresh))
      (beeper-test-wait
       (lambda () (with-current-buffer buffer
                    (not (string-match-p "reconnect required" (buffer-string)))))))))

;;;; Adding

(ert-deftest beeper-accounts-test-add-qr ()
  "Add a WhatsApp account by QR code: drawn, copied, refreshed, done."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers
          '(("\\`Add an account on: " . "WhatsApp (on this device)")
            ("\\`Log in to WhatsApp with: " . "QR")))
    (beeper-fake-login-wait 3600)
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows "#CT3IYFkGLMusIYseMwn3RiiD")
    (should (equal (mapcar #'cadr (reverse beeper-test-prompts))
                   '("Add an account on: " "Log in to WhatsApp with: ")))
    (let ((text (beeper-accounts-test--login-text)))
      (should (string-match-p "\\`Add a WhatsApp account (QR)\n\nScan the QR code" text))
      (should (string-search (qrencode "https://example.invalid/link#CT3IYFkGLMusIYseMwn3RiiD")
                             text))
      (should (string-search "The code's text: https://example.invalid/link#CT3IYFkGLMusIYseMwn3RiiD"
                             text)))
    (with-current-buffer "*Beeper login*" (beeper-accounts-login-copy))
    (should (equal (car kill-ring) "https://example.invalid/link#CT3IYFkGLMusIYseMwn3RiiD"))
    ;; The server holds the wait, then a fresh code replaces the old one.
    (beeper-fake-login-wait 0)
    (beeper-test-run-fake-timers)
    (beeper-accounts-test--login-shows "#Rf8mWq2ZtN5bVx7KpL4cHd9J")
    (should (string-search (qrencode "https://example.invalid/link#Rf8mWq2ZtN5bVx7KpL4cHd9J")
                           (beeper-accounts-test--login-text)))
    (beeper-accounts-test--login-shows "Logged in: WhatsApp: Robin (work)\\.")
    (beeper-test-wait
     (lambda () (cl-find "local-whatsapp_ba_Wn4tR8yQx2LpZ6mKc9VbJ3sHd7F" (beeper-store-accounts)
                         :key #'beeper-account-id :test #'equal)))
    (beeper-test-wait-idle)
    (let ((writes (beeper-test-writes)))
      (should (equal (mapcar (lambda (r) (list (plist-get r :method) (plist-get r :body)))
                             writes)
                     '(("POST" ((flowID . "qr")))
                       ("POST" ((type . "display_and_wait")))
                       ("POST" ((type . "display_and_wait"))))))
      (should (string-match-p "\\`/v1/bridges/local-whatsapp/login-sessions/[^/]+/steps/fi\\.mau\\.whatsapp\\.login\\.qr\\'"
                              (plist-get (nth 1 writes) :path))))))

(ert-deftest beeper-accounts-test-qr-image ()
  "A graphical frame shows the QR code as an SVG image."
  (skip-unless (image-type-available-p 'svg))
  (with-temp-buffer
    (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
              ((symbol-function 'image-type-available-p) (lambda (type) (eq type 'svg))))
      (beeper-accounts--qr-insert "https://example.invalid/link#CT3IYFkGLMusIYseMwn3RiiD"))
    (let ((image (get-text-property (point-min) 'display)))
      (should (eq (image-property image :type) 'svg))
      (should (string-search "<path" (image-property image :data))))
    (should (equal (buffer-string) "[QR code]\n"))))

(ert-deftest beeper-accounts-test-kill-cancels ()
  "Killing the login buffer while waiting cancels the session and stops."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers '(("\\`Add an account on: " . "Viber")))
    ;; Held until the test lets it go.
    (beeper-fake-login-wait 3600)
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows "Waiting for the network")
    (beeper-accounts-test--wait-writes 2)
    (let ((session (alist-get 'loginSessionID
                              (with-current-buffer "*Beeper login*" beeper-accounts--session))))
      (kill-buffer "*Beeper login*")
      (beeper-accounts-test--wait-writes 3)
      (let ((cancel (car (last (beeper-test-writes)))))
        (should (equal (plist-get cancel :method) "DELETE"))
        (should (equal (plist-get cancel :path)
                       (concat (beeper-accounts-test--session-path "local-viber") "/" session))))
      ;; The wait's answer, arriving after the cancel, starts nothing.
      (beeper-test-run-fake-timers)
      (beeper-test-wait-idle)
      (should (= (length (beeper-test-writes)) 3))
      (should-not (get-buffer "*Beeper login*")))))

(ert-deftest beeper-accounts-test-same-step-again ()
  "A display step the bridge repeats unchanged is waited on again after a pause."
  (beeper-accounts-test--with-fake
    (let ((beeper-accounts--rewait-delay 0.6))
      (setq beeper-test-answers
            '(("\\`Add an account on: " . "WhatsApp (Beeper Cloud)")))
      (beeper-accounts-add)
      (beeper-accounts-test--wait-writes 2)
      (beeper-test-wait-idle)
      (should (= (length (beeper-test-writes)) 2))
      (beeper-accounts-test--login-shows "Logged in")
      (should (= (length (beeper-test-writes)) 3)))))

(ert-deftest beeper-accounts-test-add-form ()
  "Fields are asked for, the password without echo, and submitted as typed."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers
          '(("\\`Add an account on: " . "Bluesky")
            ("\\`Handle (e\\.g\\. name\\.bsky\\.social): " . "robin.bsky.example.invalid")
            ("\\`App password: " . "app-pass-1234")
            ("\\`Server (optional): " . "")))
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows "Logged in: Bluesky: Robin\\.")
    (should (equal (reverse beeper-test-prompts)
                   '((completing-read "Add an account on: " nil)
                     (read-string "Handle (e.g. name.bsky.social): " nil)
                     (read-passwd "App password: " nil)
                     (read-string "Server (optional): " "https://bsky.example.invalid"))))
    (let ((writes (beeper-test-writes)))
      (should (equal (mapcar (lambda (r) (plist-get r :body)) writes)
                     '(((flowID . "password"))
                       ((type . "user_input")
                        (fields (username . "robin.bsky.example.invalid")
                                (password . "app-pass-1234")))))))
    (beeper-test-wait
     (lambda () (cl-find "bluesky.did-plc-fake0000robin" (beeper-store-accounts)
                         :key #'beeper-account-id :test #'equal)))))

(ert-deftest beeper-accounts-test-add-form-two-steps-and-failure ()
  "A step the network refuses can be answered again."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers
          `(("\\`Add an account on: " . "Telegram")
            ("\\`Phone number: " . "+15550100100")
            ("\\`Code: " . "12345")
            ("Try again\\? \\'" . t)))
    (beeper-fake-fail "POST" "/steps/fi\\.mau\\.telegram\\.login\\.phone\\'" 400
                      "INVALID_INPUT" "Invalid phone number")
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows "Logged in: Telegram")
    (should (equal (mapcar #'cadr (reverse beeper-test-prompts))
                   '("Add an account on: " "Phone number: "
                     "The network did not accept that: Invalid phone number (400)  Try again? "
                     "Phone number: " "Code: ")))
    (should (equal (mapcar (lambda (r) (plist-get r :body)) (beeper-test-writes))
                   '(((flowID . "phone"))
                     ((type . "user_input") (fields (phone_number . "+15550100100")))
                     ((type . "user_input") (fields (phone_number . "+15550100100")))
                     ((type . "user_input") (fields (code . "12345"))))))))

(ert-deftest beeper-accounts-test-field-help-and-length ()
  "A field's help shows with the step; a value of the wrong length is asked again."
  (beeper-accounts-test--with-fake
    (let (shown)
      (setq beeper-test-answers
            `(("\\`Add an account on: " . "Telegram")
              ("\\`Phone number: "
               . ,(lambda (_)
                    (setq shown (beeper-accounts-test--login-text))
                    "+15550100100"))
              ("\\`Code: " . "123")
              ("\\`Must be 5 characters\\.  Code: " . "12345")))
      (beeper-accounts-add)
      (beeper-accounts-test--login-shows "Logged in: Telegram")
      (should (string-search "Phone number: Include your country code\n" shown))
      (should (equal (mapcar #'cadr (reverse beeper-test-prompts))
                     '("Add an account on: " "Phone number: " "Code: "
                       "Must be 5 characters.  Code: ")))
      (should (equal (alist-get 'fields (plist-get (car (last (beeper-test-writes)))
                                                   :body))
                     '((code . "12345"))))
      ;; The short-lived code stays out of the minibuffer history.
      (should (eq (cdr (assoc "Code: " beeper-test-histories)) t))
      (should-not (cdr (assoc "Phone number: " beeper-test-histories))))))

(ert-deftest beeper-accounts-test-field-options ()
  "A field with options is read by completion among them."
  (beeper-test-with-prompts
    (setq beeper-test-answers '(("\\`Region: " . "us")))
    (should (equal (beeper-accounts--read-field
                    '((id . "region") (type . "select") (label . "Region")
                      (options "eu" "us") (initialValue . "eu")))
                   "us"))
    (should (equal (car beeper-test-prompts) '(completing-read "Region: " nil)))))

(ert-deftest beeper-accounts-test-network-reason ()
  "A login the network refuses says why, in the network's words.
Not tried again, it is cancelled."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers
          '(("\\`Add an account on: " . "Bluesky")
            ("\\`Handle (e\\.g\\. name\\.bsky\\.social): " . "robin.bsky.example.invalid")
            ("\\`App password: " . "wrong")
            ("\\`Server (optional): " . "")
            ("Try again\\? \\'" . nil)))
    (beeper-fake-fail "POST" "/steps/" 500 "TOOL_EXECUTION_ERROR"
                      "Failed to execute tool: submitLoginStep" 1
                      (beeper-fake-sdk-error "bridgeLoginProcessSubmitUserInput"
                                             "incorrect password"))
    (beeper-accounts-add)
    (beeper-test-wait (lambda () (not (get-buffer "*Beeper login*"))))
    (beeper-accounts-test--wait-methods '("POST" "POST" "DELETE"))
    (should (equal (cadr (car beeper-test-prompts))
                   "The network did not accept that: incorrect password  Try again? ")))
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers '(("\\`Add an account on: " . "Bluesky")))
    (beeper-fake-fail "POST" "/login-sessions\\'" 500 "TOOL_EXECUTION_ERROR"
                      "Failed to execute tool: createLoginSession" 1
                      (beeper-fake-sdk-error "bridgeLoginStartProcess"
                                             "unsupported login step type webauthn"))
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows
     "The login failed: could not start: unsupported login step type webauthn\\.")))

(ert-deftest beeper-accounts-test-wait-fails ()
  "A display step that fails ends the login in words and cancels it."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers '(("\\`Add an account on: " . "Viber")))
    (beeper-fake-fail "POST" "/steps/" 500 "UNKNOWN_ERROR" "QR code expired")
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows
     "The login failed: waiting failed: QR code expired (500)\\.")
    (beeper-accounts-test--wait-methods '("POST" "POST" "DELETE"))))

(ert-deftest beeper-accounts-test-cookies-and-unavailable ()
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers '(("\\`Add an account on: " . "Instagram")))
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows "add it with the Beeper CLI: beeper accounts add")
    (beeper-accounts-test--wait-methods '("POST" "DELETE")))
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers '(("\\`Add an account on: " . "X")))
    (beeper-accounts-add)
    (beeper-test-wait-message "Beeper: cannot add an account on X: Your plan's account limit for this network has been reached")
    (should-not (beeper-test-writes))
    (beeper-accounts-test--login-shows
     "The login failed: cannot add an account on X: Your plan's account limit")))

;;;; Prompts opened later

(ert-deftest beeper-accounts-test-no-second-submit ()
  "While answers are being sent, RET does not ask or send again."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers
          '(("\\`Add an account on: " . "Bluesky")
            ("\\`Handle" . "robin.bsky.example.invalid")
            ("\\`App password: " . "app-pass-1234")
            ("\\`Server (optional): " . "")))
    (beeper-accounts-add)
    (beeper-accounts-test--wait-writes 1)
    (beeper-fake-delay 3600)
    (beeper-accounts-test--login-shows "Sending…")
    (with-current-buffer "*Beeper login*"
      (should-error (beeper-accounts-login-answer) :type 'user-error))
    (beeper-fake-delay 0)
    (beeper-test-run-fake-timers)
    (beeper-accounts-test--login-shows "Logged in: Bluesky")
    (should (= (length (beeper-test-writes)) 2))
    (should (= (length beeper-test-prompts) 4))))

(ert-deftest beeper-accounts-test-no-prompt-elsewhere ()
  "No prompt opens while the user is in another buffer or the minibuffer."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers
          '(("\\`Add an account on: " . "Telegram")
            ("\\`Phone number: " . "+15550100100")
            ("\\`Code: " . "12345")))
    (let ((other (get-buffer-create " *beeper-test-chat*")))
      (unwind-protect
          (progn
            (beeper-accounts-add)
            (switch-to-buffer other)
            (beeper-test-wait-message "Beeper: RET in *Beeper login* answers, C-c C-k cancels")
            (beeper-test-wait-idle)
            (should-not beeper-test-prompts)
            (switch-to-buffer "*Beeper login*")
            (beeper-accounts-login-answer)
            (should (equal (mapcar #'cadr beeper-test-prompts)
                           '("Add an account on: ")))
            ;; The next step finds the login buffer selected, but the
            ;; minibuffer in use.
            (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () t)))
              (beeper-accounts-test--login-shows
               "Phone number\\.\nPhone number: Include your country code\nRET answers")
              (beeper-test-wait-idle)
              (should (= (length beeper-test-prompts) 1)))
            (beeper-accounts-login-answer)
            (beeper-accounts-test--login-shows "Logged in: Telegram"))
        (kill-buffer other)))))

(ert-deftest beeper-accounts-test-exit-cleans-up ()
  "Exiting Emacs cancels the login."
  (beeper-accounts-test--with-fake
    (setq beeper-test-answers '(("\\`Add an account on: " . "Viber")))
    (beeper-fake-login-wait 5)
    (beeper-accounts-add)
    (beeper-accounts-test--login-shows "The code's text")
    (should (memq #'beeper-accounts--on-kill-emacs kill-emacs-hook))
    ;; The fake runs in this Emacs, so it cannot answer while Emacs
    ;; waits for the request; sending it is what counts.
    (let ((beeper-accounts--exit-wait 0.05))
      (beeper-accounts--on-kill-emacs))
    ;; The cancel can overtake the step request it cancels.
    (beeper-test-wait
     (lambda () (cl-find "DELETE" (beeper-test-writes)
                         :key (lambda (r) (plist-get r :method)) :test #'equal)))))

;;;; Logging in again and removing

(ert-deftest beeper-accounts-test-reconnect ()
  (beeper-accounts-test--with-fake
    (let ((account (beeper-accounts-test--account "Signal")))
      (should (equal (beeper-account-status account) "reconnect_required"))
      (beeper-accounts-reconnect account)
      (beeper-accounts-test--login-shows "\\`Log in again to Signal: Robin Hale (QR)")
      (beeper-accounts-test--login-shows "Logged in: Signal: Robin Hale\\.")
      (should-not beeper-test-prompts)
      (should (equal (plist-get (car (beeper-test-writes)) :body)
                     '((flowID . "qr") (loginID . "7c1e4b2a-93d0-4f6e-8a11-00000000a5e1"))))
      (beeper-test-wait
       (lambda () (equal (beeper-account-status (beeper-accounts-test--account "Signal"))
                         "connected")))
      (should (= (length (beeper-store-accounts)) 6)))))

(ert-deftest beeper-accounts-test-remove ()
  (beeper-accounts-test--with-fake
    (switch-to-buffer (beeper-accounts))
    (let ((viber (beeper-accounts-test--account "Viber")))
      (setq beeper-test-answers
            '(("\\`Remove Viber: Robin from: " . "this device only")
              ("\\`Remove Viber: Robin from this device only\\? " . nil)))
      (beeper-accounts-remove viber)
      (beeper-test-wait-message "Beeper: Viber: Robin not removed")
      (should-not (beeper-test-writes))
      (setq beeper-test-answers
            '(("\\`Remove Viber: Robin from: " . "this device only")
              ("\\`Remove Viber: Robin from this device only\\? " . t)))
      (beeper-accounts-remove viber)
      (beeper-test-wait (lambda () (beeper-test-writes)))
      (let ((write (car (beeper-test-writes))))
        (should (equal (plist-get write :path)
                       "/v1/bridges/local-viber/logins/ba_Vb7pQ2wXk9LmT4rZs1NcY8dHf3G/remove"))
        (should (equal (plist-get write :body) '((scope . "current-device")))))
      (beeper-test-wait-message "Beeper: removed Viber: Robin")
      (beeper-test-wait
       (lambda () (not (cl-find "Viber" (beeper-store-accounts)
                                :key #'beeper-account-network :test #'equal)))))
    ;; A cloud login has one scope: no choice, but still a question.
    (beeper-fake-clear-requests)
    (setq beeper-test-prompts nil
          beeper-test-answers
          '(("\\`Remove Discord: robin from all devices\\? " . t)))
    (beeper-accounts-remove (beeper-accounts-test--account "Discord"))
    (beeper-test-wait (lambda () (beeper-test-writes)))
    (should (equal (mapcar #'car beeper-test-prompts) '(yes-or-no-p)))
    (should (equal (plist-get (car (beeper-test-writes)) :body)
                   '((scope . "all-devices"))))
    (should-error (beeper-accounts-remove (beeper-accounts-test--account "Beeper"))
                  :type 'user-error)))

(ert-deftest beeper-accounts-test-refused-while-disconnected ()
  (beeper-accounts-test--with-fake
    (let ((account (beeper-accounts-test--account "Signal"))
          (beeper-connection-state 'reconnecting))
      (dolist (call (list #'beeper-accounts-add #'beeper-accounts-refresh
                          (lambda () (beeper-accounts-reconnect account))
                          (lambda () (beeper-accounts-remove account))))
        (should (string-prefix-p "Not connected; "
                                 (cadr (should-error (funcall call) :type 'user-error)))))
      (beeper-test-wait-idle)
      (should-not (beeper-accounts-test--requests))
      (should-not beeper-test-prompts))))

(provide 'beeper-accounts-test)
;;; beeper-accounts-test.el ends here
