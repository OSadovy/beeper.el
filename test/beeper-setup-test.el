;;; beeper-setup-test.el --- Signing in to Beeper  -*- lexical-binding: t; -*-

;;; Commentary:

;; beeper-setup.el against test/beeper-fake.el, whose app setup routes
;; follow the world's flags and whose other device answers on its own.
;; Prompts are answered by stubs that record what they were asked.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-setup)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defmacro beeper-setup-test--with-fake (state &rest body)
  "Run BODY against a fake server in setup STATE, with prompts stubbed.
The store is connected, so it follows the app state.  The profile
reads its token from the target file `beeper-setup-test--target', as
by default; BODY may give `beeper-profiles' another before signing in."
  (declare (indent 1) (debug t))
  `(let ((beeper-setup-poll-interval 0.05)
         (beeper-setup-test--target (make-temp-file "beeper-target" nil ".json")))
     (beeper-test-with-fake (:connect nil)
       (with-temp-file beeper-setup-test--target
         (insert (json-serialize `((auth (accessToken . ,beeper-fake-token))))))
       (setq beeper-profiles `(("fake" :url ,(beeper-fake-url)
                                :target-file ,beeper-setup-test--target
                                :server-command nil)))
       (beeper-fake--set beeper-fake--app 'state ,state)
       (beeper-store-connect)
       (beeper-test-wait
        (lambda () (and (memq beeper-connection-state '(ready needs-login))
                        (null beeper-store-loading))))
       (beeper-fake-clear-requests)
       (unwind-protect
           (beeper-test-with-prompts
             (cl-letf (((symbol-function 'display-buffer) #'ignore)
                       ((symbol-function 'pop-to-buffer)
                        (lambda (buffer &rest _) (switch-to-buffer buffer))))
               ,@body))
         (cl-incf beeper-setup--run)
         (setq beeper-setup--active nil beeper-setup--pending nil
               beeper-setup--asking nil)
         (dolist (name '("*Beeper verification*" "*Beeper recovery key*"
                         "*Beeper access token*" "*Beeper setup*"))
           (when (get-buffer name) (kill-buffer name)))
         (delete-file beeper-setup-test--target)))))

(defvar beeper-setup-test--target nil
  "The target file of the profile `beeper-setup-test--with-fake' makes.")

(defun beeper-setup-test--writes ()
  "Return the requests that are not GET, as (PATH BODY)."
  (mapcar (lambda (r) (list (plist-get r :path) (plist-get r :body)))
          (beeper-test-writes)))

(defun beeper-setup-test--save-secret (name)
  "Wait for the secret buffer NAME, say it is saved, and return its text."
  (beeper-test-wait (lambda () (get-buffer name)))
  (with-current-buffer name
    (prog1 (buffer-string)
      (beeper-setup-secret-saved))))

(defun beeper-setup-test--set-up-p ()
  "Return non-nil once the setup said it is done."
  (member "Beeper is set up" beeper-test-messages))

(ert-deftest beeper-setup-test-sas-emoji-and-question ()
  "Emoji are named, and the question names them, or failing them the numbers."
  (should (equal (beeper-setup--sas-emoji "🐶🐱☂️") '(("🐶" . "Dog") ("🐱" . "Cat") ("☂️" . "Umbrella"))))
  (should (equal (beeper-setup--sas-emoji "🐶 🦄, ✈") '(("🐶" . "Dog") ("🦄" . "Unicorn") ("✈" . "Aeroplane"))))
  (should (equal (beeper-setup--sas-emoji "🍉") '(("🍉" . "Watermelon"))))
  (should-not (beeper-setup--sas-emoji "🐶 Dog 🐱 Cat"))
  (should (equal (beeper-setup--sas-question '((emojis . "🐶🐱") (decimals . "1 2 3")))
                 "Do the emoji match the other device's: Dog, Cat? "))
  (should (equal (beeper-setup--sas-question '((emojis . "Dog Cat") (decimals . "1 2 3")))
                 "Do the numbers match the other device's: 1 2 3? "))
  (should (equal (beeper-setup--sas-question '((emojis . "") (decimals . "")))
                 "Do the emoji match the other device's? ")))

(ert-deftest beeper-setup-test-sign-in-with-recovery-key ()
  "From signed out, through email, a wrong then right code and recovery key."
  (beeper-setup-test--with-fake "needs-login"
    (should (eq beeper-connection-state 'needs-login))
    (let ((key (alist-get '_recoveryKey beeper-fake--app)))
      (setq beeper-test-answers
            `(("\\`Email address of your Beeper account: \\'" . "robin@example.invalid")
              ("Code that Beeper emailed to robin@example.invalid: \\'" "000000" "424242")
              ("\\`Verify this device with: \\'" . "recovery key")
              ("\\`Recovery key: \\'" "wrong key" ,key)
              ("\\`Could not use the recovery key: The recovery key is invalid (400)\\.  Try again\\? \\'"
               . t)))
      (beeper-setup)
      (beeper-test-wait #'beeper-setup-test--set-up-p)
      (should (equal (mapcar #'cadr (reverse beeper-test-prompts))
                     '("Email address of your Beeper account: "
                       "Code that Beeper emailed to robin@example.invalid: "
                       "That code was not accepted.  Code that Beeper emailed to robin@example.invalid: "
                       "Verify this device with: "
                       "Recovery key: "
                       "Could not use the recovery key: The recovery key is invalid (400).  Try again? "
                       "Recovery key: ")))
      (should (eq (car (nth 4 (reverse beeper-test-prompts))) 'read-passwd))
      ;; The emailed code stays out of the minibuffer history.
      (should (eq (cdr (assoc "Code that Beeper emailed to robin@example.invalid: "
                              beeper-test-histories))
                  t))
      (should-not (cdr (assoc "Email address of your Beeper account: "
                              beeper-test-histories)))
      (let* ((writes (beeper-setup-test--writes))
             (rid (alist-get 'setupRequestID (cadr (nth 1 writes)))))
        (should (stringp rid))
        (should (equal writes
                       `(("/v1/app/setup/start" nil)
                         ("/v1/app/setup/email" ((setupRequestID . ,rid)
                                                 (email . "robin@example.invalid")))
                         ("/v1/app/setup/response" ((setupRequestID . ,rid) (response . "000000")))
                         ("/v1/app/setup/response" ((setupRequestID . ,rid) (response . "424242")))
                         ("/v1/app/setup/verification/recovery-key" ((recoveryKey . "wrong key")))
                         ("/v1/app/setup/verification/recovery-key" ((recoveryKey . ,key))))))))
    (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))))

(defun beeper-setup-test--sign-in ()
  "Answer the sign-in prompts and verify with the recovery key."
  (setq beeper-test-answers
        `(("\\`Email address" . "robin@example.invalid")
          ("\\`Code that Beeper emailed" . "424242")
          ("\\`Verify this device with: \\'" . "recovery key")
          ("\\`Recovery key: \\'" . ,(alist-get '_recoveryKey beeper-fake--app)))))

(defun beeper-setup-test--profile (token)
  "Make the only profile take its token from TOKEN."
  (setq beeper-profiles `(("fake" :url ,(beeper-fake-url) :token ,token
                           :server-command nil))))

(defmacro beeper-setup-test--with-auth-source (spec &rest body)
  "Run BODY with the profile's token in a fresh netrc file, sign-in answered.
SPEC is (NETRC PORT &optional ENTRY): NETRC and PORT are bound to the
file and the fake's port.  With ENTRY non-nil, the file holds the old
token already."
  (declare (indent 1) (debug ((symbolp symbolp &optional form) body)))
  (pcase-let ((`(,netrc ,port ,entry) spec))
    `(let* ((,netrc (make-temp-file "beeper-netrc"))
            (auth-sources (list ,netrc))
            (auth-source-save-behavior t)
            (,port (url-port (url-generic-parse-url (beeper-fake-url)))))
       (unwind-protect
           (progn
             ,@(and entry
                    `((with-temp-file ,netrc
                        (insert (format "machine 127.0.0.1 port %s login robin password %s\n"
                                        ,port beeper-fake-token)))))
             (beeper-setup-test--profile 'auth-source)
             (beeper-api-reread-profile)
             (auth-source-forget-all-cached)
             (beeper-setup-test--sign-in)
             ,@body)
         (auth-source-forget-all-cached)
         (delete-file ,netrc)))))

(ert-deftest beeper-setup-test-token-saved-to-target ()
  "The token a sign-in gives replaces the old one in the target file."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-setup-test--sign-in)
    (beeper-setup)
    (beeper-test-wait #'beeper-setup-test--set-up-p)
    (should-not (equal beeper-fake--valid-token beeper-fake-token))
    (should (equal (alist-get 'accessToken
                              (alist-get 'auth (with-temp-buffer
                                                 (insert-file-contents beeper-setup-test--target)
                                                 (json-parse-buffer :object-type 'alist))))
                   beeper-fake--valid-token))
    (should-not (get-buffer "*Beeper access token*"))))

(ert-deftest beeper-setup-test-token-shown-for-string ()
  "A token the profile cannot take is shown, and setup waits for it."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-setup-test--profile beeper-fake-token)
    (beeper-api-reread-profile)
    (beeper-setup-test--sign-in)
    (beeper-setup)
    (beeper-test-wait (lambda () (get-buffer "*Beeper access token*")))
    (beeper-test-wait-idle)
    (should-not (beeper-setup-test--set-up-p))
    (with-current-buffer "*Beeper access token*"
      (should (eq major-mode 'beeper-setup-secret-mode))
      (should (string-search (concat "\n" beeper-fake--valid-token "\n") (buffer-string)))
      (should (string-search "Set the :token of profile fake" (buffer-string)))
      (should (equal (buffer-substring (point) (line-end-position))
                     beeper-fake--valid-token))
      (beeper-setup-secret-copy)
      (should (equal (current-kill 0) beeper-fake--valid-token)))
    (with-current-buffer "*Beeper setup*"
      (should (string-search "Save what *Beeper access token* shows" (buffer-string))))
    (beeper-setup-test--profile beeper-fake--valid-token)
    (beeper-setup-test--save-secret "*Beeper access token*")
    (beeper-test-wait #'beeper-setup-test--set-up-p)))

(ert-deftest beeper-setup-test-token-saved-to-auth-source ()
  "A profile reading auth-source gets the token added there."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-setup-test--with-auth-source (netrc port)
      (beeper-setup)
      (beeper-test-wait #'beeper-setup-test--set-up-p)
      (should-not (get-buffer "*Beeper access token*"))
      (should (string-search (format "port %s" port)
                             (with-temp-buffer (insert-file-contents netrc)
                                               (buffer-string))))
      (should (equal (beeper-api--token) beeper-fake--valid-token)))))

(ert-deftest beeper-setup-test-token-auth-source-entry-kept ()
  "An entry netrc cannot delete is left alone, and the token is shown."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-setup-test--with-auth-source (netrc port t)
      (beeper-setup)
      (beeper-test-wait (lambda () (get-buffer "*Beeper access token*")))
      (with-current-buffer "*Beeper access token*"
        (should (string-search
                 (format "already has an entry for 127.0.0.1 port %s, which beeper.el cannot change" port)
                 (buffer-string))))
      (should (string-search beeper-fake-token
                             (with-temp-buffer (insert-file-contents netrc)
                                               (buffer-string)))))))

(ert-deftest beeper-setup-test-token-auth-source-entry-replaced ()
  "An auth-source entry is replaced when its backend can delete it."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-setup-test--with-auth-source (netrc port t)
      (cl-letf (((symbol-function 'auth-source-delete)
                 ;; A backend that deletes, as plstore does.
                 (lambda (&rest _)
                   (with-temp-file netrc)
                   (auth-source-forget-all-cached))))
        (beeper-setup)
        (beeper-test-wait #'beeper-setup-test--set-up-p)
        (should-not (get-buffer "*Beeper access token*"))
        (should (equal (beeper-api--token) beeper-fake--valid-token))))))

(ert-deftest beeper-setup-test-secret-dropped-stops ()
  "Dropping a secret unsaved asks first, then stops the setup."
  (beeper-setup-test--with-fake "needs-verification"
    (setq beeper-test-answers
          `(("\\`Verify this device with: \\'" . "a new recovery key (I lost mine)")
            ("\\`A new recovery key makes your other devices verify again" . t)
            ("\\`The recovery key is not shown again, and the setup stops\\.  Drop it unsaved\\? \\'"
             nil t)))
    (beeper-setup)
    (beeper-test-wait (lambda () (get-buffer "*Beeper recovery key*")))
    (with-current-buffer "*Beeper recovery key*" (beeper-setup-secret-drop))
    (should (get-buffer "*Beeper recovery key*"))
    (with-current-buffer "*Beeper recovery key*" (beeper-setup-secret-drop))
    (should-not (get-buffer "*Beeper recovery key*"))
    (beeper-test-wait-message "Beeper setup stopped; M-x beeper-setup starts it again")
    (should-not (member "/v1/app/setup/verification/recovery-key/reset/confirm"
                        (mapcar #'car (beeper-setup-test--writes))))))

(ert-deftest beeper-setup-test-register-and-new-recovery-key ()
  "An address without an account creates one, then a recovery key."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-fake--set beeper-fake--app '_register t)
    (let (shown)
      (setq beeper-test-answers
            `(("\\`Email address" . "new@example.invalid")
              ("\\`Code that Beeper emailed" . "424242")
              ("\\`No Beeper account uses this address\\.  Choose your username: \\'" . "robin-new")
              ("\\`By continuing, you agree to the Terms of Use .* Create the account robin-new\\? \\'"
               . t)
              ("\\`This account has no recovery key yet\\.  Create one now\\? \\'" . t)))
      (beeper-setup)
      (setq shown (beeper-setup-test--save-secret "*Beeper recovery key*"))
      (beeper-test-wait #'beeper-setup-test--set-up-p)
      (let* ((writes (beeper-setup-test--writes))
             (register (cadr (nth 3 writes)))
             (key (alist-get 'recoveryKey (cadr (nth 5 writes)))))
        (should (equal (mapcar #'car writes)
                       '("/v1/app/setup/start" "/v1/app/setup/email" "/v1/app/setup/response"
                         "/v1/app/setup/register"
                         "/v1/app/setup/verification/recovery-key/reset"
                         "/v1/app/setup/verification/recovery-key/reset/confirm")))
        (should (equal (mapcar #'car register)
                       '(setupRequestID leadToken username acceptTerms)))
        (should (equal (alist-get 'username register) "robin-new"))
        (should (eq (alist-get 'acceptTerms register) t))
        (should (= (length (alist-get 'leadToken register)) 32))
        (should (null (cadr (nth 4 writes))))
        (should (string-search (concat "\n" key "\n") shown))))))

(ert-deftest beeper-setup-test-sas-match ()
  "Comparing emoji with another device: shown with names, confirmed.
The other device offers only emoji, so nothing is asked about it, and
the keys arriving late are awaited without asking either."
  (beeper-setup-test--with-fake "needs-verification"
    (beeper-fake--set beeper-fake--app '_verifyMethods ["sas"])
    (beeper-fake--set beeper-fake--app '_secretsPolls 3)
    (let (shown)
      (setq beeper-test-answers
            `(("\\`Verify this device with: \\'" . "another device")
              ("\\`Do the emoji match the other device's: Dog, Cat, Lion, Horse, Unicorn, Pig, Elephant\\? \\'"
               . ,(lambda (_initial)
                    (setq shown (with-current-buffer "*Beeper verification*"
                                  (buffer-substring-no-properties (point-min) (point-max))))
                    t))))
      (beeper-setup)
      (beeper-test-wait #'beeper-setup-test--set-up-p)
      (should (equal shown "Check that your other device shows these emoji, in this order:

🐶  Dog
🐱  Cat
🦁  Lion
🐎  Horse
🦄  Unicorn
🐷  Pig
🐘  Elephant

Or these numbers: 1234 5678 9012
"))
      (should (equal (mapcar #'car (beeper-setup-test--writes))
                     '("/v1/app/setup/verifications"
                       "/v1/app/setup/verifications/fake-verification-1/sas/start"
                       "/v1/app/setup/verifications/fake-verification-1/sas/confirm")))
      (should (equal (cadr (car (beeper-setup-test--writes))) '((purpose . "device"))))
      (should (member "Beeper: this device is verified" beeper-test-messages))
      (should (= 2 (length beeper-test-prompts)))
      (should-not (get-buffer "*Beeper verification*")))
    (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))))

(ert-deftest beeper-setup-test-sas-mismatch ()
  "Emoji that do not match cancel the verification and trust nothing."
  (beeper-setup-test--with-fake "needs-verification"
    (setq beeper-test-answers
          '(("\\`Verify this device with: \\'" . "another device")
            ("\\`Verify with your other device by: \\'" . "comparing emoji")
            ("\\`Do the emoji match the other device's: Dog, Cat, Lion, Horse, Unicorn, Pig, Elephant\\? \\'" . nil)))
    (beeper-setup)
    (beeper-test-wait-message "Beeper: verification cancelled because the emoji did not match; nothing was trusted")
    (beeper-test-wait-idle)
    (should (equal (beeper-setup-test--writes)
                   '(("/v1/app/setup/verifications" ((purpose . "device")))
                     ("/v1/app/setup/verifications/fake-verification-1/sas/start" nil)
                     ("/v1/app/setup/verifications/fake-verification-1/cancel"
                      ((code . "m.mismatched_sas") (reason . "The emoji did not match"))))))
    (should (equal (alist-get 'state beeper-fake--app) "needs-verification"))
    (should (equal (alist-get 'state beeper-fake--verification) "cancelled"))
    (should (eq beeper-connection-state 'needs-login))))

;;;; Verification by QR code

(defun beeper-setup-test--expected-qr (txn-id)
  "Return the text drawing of the fake's QR bytes for TXN-ID.
Drawn here straight from the bytes, so the client's base64 decoding
is what is checked."
  (qrencode-format
   (qrencode (base64-decode-string (beeper-fake--verification-qr txn-id)) nil nil t)))

(defun beeper-setup-test--verification-text ()
  "Return the verification buffer's text, or nil."
  (let ((buffer (get-buffer "*Beeper verification*")))
    (and buffer (with-current-buffer buffer
                  (buffer-substring-no-properties (point-min) (point-max))))))

(ert-deftest beeper-setup-test-qr-scanned ()
  "The other device scans this device's QR code, and the user confirms."
  (beeper-setup-test--with-fake "needs-verification"
    (let (shown)
      (setq beeper-test-answers
            `(("\\`Verify this device with: \\'" . "another device")
              ("\\`Verify with your other device by: \\'" . "letting it scan a QR code")
              ("\\`Does your other device say it scanned the code and verified this device\\? \\'"
               . t)))
      (beeper-setup)
      (beeper-test-wait (lambda () (setq shown (beeper-setup-test--verification-text))))
      (should (equal shown
                     (concat "On your other device, choose to scan a code, and scan this one:\n\n"
                             (beeper-setup-test--expected-qr "fake-verification-1")
                             "\nIf it cannot scan, choose to compare emoji there instead.\n")))
      (beeper-fake-scan-qr)
      (beeper-test-wait #'beeper-setup-test--set-up-p)
      (should (equal (beeper-setup-test--writes)
                     '(("/v1/app/setup/verifications" ((purpose . "device")))
                       ("/v1/app/setup/verifications/fake-verification-1/qr/confirm-scanned" nil))))
      (should (member "Beeper: this device is verified" beeper-test-messages))
      (should-not (get-buffer "*Beeper verification*")))
    (beeper-test-wait (lambda () (eq beeper-connection-state 'ready)))))

(ert-deftest beeper-setup-test-qr-not-confirmed ()
  "A scan the other device does not confirm cancels and trusts nothing."
  (beeper-setup-test--with-fake "needs-verification"
    (setq beeper-test-answers
          '(("\\`Verify this device with: \\'" . "another device")
            ("\\`Verify with your other device by: \\'" . "letting it scan a QR code")
            ("\\`Does your other device say" . nil)))
    (beeper-setup)
    (beeper-test-wait #'beeper-setup-test--verification-text)
    (beeper-fake-scan-qr)
    (beeper-test-wait-message "Beeper: verification cancelled; nothing was trusted")
    (should (equal (car (last (beeper-setup-test--writes)))
                   '("/v1/app/setup/verifications/fake-verification-1/cancel"
                     ((code . "m.user") (reason . "The other device did not confirm the scan")))))
    (should (equal (alist-get 'state beeper-fake--app) "needs-verification"))
    (should-not (get-buffer "*Beeper verification*"))))

(ert-deftest beeper-setup-test-qr-only ()
  "A device offering only QR gets the code without a question."
  (beeper-setup-test--with-fake "needs-verification"
    (beeper-fake--set beeper-fake--app '_verifyMethods ["qr"])
    (setq beeper-test-answers
          '(("\\`Verify this device with: \\'" . "another device")
            ("\\`Does your other device say" . t)))
    (beeper-setup)
    (beeper-test-wait #'beeper-setup-test--verification-text)
    (beeper-fake-scan-qr)
    (beeper-test-wait #'beeper-setup-test--set-up-p)
    (should (= 2 (length beeper-test-prompts)))))

(ert-deftest beeper-setup-test-no-usable-method ()
  "A device offering nothing this one can do is turned down, saying so."
  (beeper-setup-test--with-fake "needs-verification"
    (beeper-fake--set beeper-fake--app '_verifyMethods [])
    (setq beeper-test-answers
          '(("\\`Verify this device with: \\'" . "another device")))
    (beeper-setup)
    (beeper-test-wait-message "Beeper: the other device offers no verification beeper.el can do; use the recovery key")
    (beeper-test-wait-idle)
    (should (equal (car (last (beeper-setup-test--writes)))
                   '("/v1/app/setup/verifications/fake-verification-1/cancel"
                     ((reason . "No verification method this device can do")))))
    (should-not beeper-setup--active)))

(ert-deftest beeper-setup-test-other-device-switches-to-emoji ()
  "While the QR code is shown, the other device may compare emoji instead."
  (beeper-setup-test--with-fake "needs-verification"
    (setq beeper-test-answers
          '(("\\`Verify this device with: \\'" . "another device")
            ("\\`Verify with your other device by: \\'" . "letting it scan a QR code")
            ("\\`Do the emoji match the other device's: Dog, Cat, Lion, Horse, Unicorn, Pig, Elephant\\? \\'" . t)))
    (beeper-setup)
    (beeper-test-wait #'beeper-setup-test--verification-text)
    ;; The other device starts SAS; the fake's route does what its
    ;; request would.
    (beeper-fake--verification-update
     '((state . "sas_ready") (sas (emojis . "🐶🐱🦁🐎🦄🐷🐘") (decimals . "1 2 3"))))
    (beeper-test-wait
     (lambda () (assoc "/v1/app/setup/verifications/fake-verification-1/sas/confirm"
                       (beeper-setup-test--writes))))
    (beeper-test-wait #'beeper-setup-test--set-up-p)))

(ert-deftest beeper-setup-test-error-retry-and-stop ()
  "A failed step can be retried, or the setup stopped."
  (beeper-setup-test--with-fake "needs-login"
    (beeper-fake-fail "POST" "/v1/app/setup/start\\'" 502 "invalid_sign_in_response"
                      "Could not start sign-in" 2)
    (setq beeper-test-answers
          '(("\\`Could not start signing in: Could not start sign-in (502)\\.  Try again\\? \\'" t nil)))
    (beeper-setup)
    (beeper-test-wait-message "Beeper setup stopped; M-x beeper-setup starts it again")
    (should (equal (mapcar #'car (beeper-setup-test--writes))
                   '("/v1/app/setup/start" "/v1/app/setup/start")))))

(ert-deftest beeper-setup-test-no-prompt-elsewhere ()
  "Away from the setup buffer no prompt opens; running it again continues."
  (beeper-setup-test--with-fake "needs-login"
    (let ((other (get-buffer-create " *beeper-test-chat*")))
      (unwind-protect
          (progn
            (beeper-setup-test--sign-in)
            (beeper-setup)
            (switch-to-buffer other)
            (beeper-test-wait-message "Beeper: RET in *Beeper setup*, or M-x beeper-setup, continues the setup")
            (beeper-test-wait-idle)
            (should-not beeper-test-prompts)
            ;; The minibuffer is in use: still no prompt.
            (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () t)))
              (switch-to-buffer "*Beeper setup*")
              (setq beeper-test-messages nil)
              (beeper-setup--ask beeper-setup--run beeper-setup--pending)
              (beeper-test-wait (lambda () beeper-test-messages))
              (should-not beeper-test-prompts))
            (switch-to-buffer other)
            (beeper-setup)
            (beeper-test-wait #'beeper-setup-test--set-up-p)
            (should (equal (cl-count "/v1/app/setup/start" (beeper-setup-test--writes)
                                     :key #'car :test #'equal)
                           1)))
        (kill-buffer other)))))

(ert-deftest beeper-setup-test-keys-never-arrive ()
  "Keys that do not arrive lead to the choices again, with a way out."
  (beeper-setup-test--with-fake "needs-verification"
    (beeper-fake--set beeper-fake--app '_secretsPolls 1000)
    (beeper-fake--set beeper-fake--app '_verifyMethods ["sas"])
    (let ((beeper-setup--secrets-polls 3))
      (setq beeper-test-answers
            `(("\\`Verify this device with: \\'" . "another device")
              ("\\`Do the emoji match" . t)
              ("\\`The encryption keys have not arrived\\.  Get them with: \\'"
               . "a new recovery key (I lost mine)")
              ("\\`A new recovery key makes your other devices verify again" . t)))
      (beeper-setup)
      (beeper-setup-test--save-secret "*Beeper recovery key*")
      (beeper-test-wait #'beeper-setup-test--set-up-p)
      (should (equal (mapcar #'cadr (reverse beeper-test-prompts))
                     '("Verify this device with: "
                       "Do the emoji match the other device's: Dog, Cat, Lion, Horse, Unicorn, Pig, Elephant? "
                       "The encryption keys have not arrived.  Get them with: "
                       "A new recovery key makes your other devices verify again, and older encrypted messages may become unreadable.  Go on? "))))))

(ert-deftest beeper-setup-test-already-set-up ()
  (beeper-setup-test--with-fake "ready"
    (beeper-setup)
    (beeper-test-wait #'beeper-setup-test--set-up-p)
    (should-not (beeper-setup-test--writes))
    (should-not beeper-test-prompts)))

(provide 'beeper-setup-test)
;;; beeper-setup-test.el ends here
