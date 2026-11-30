;;; beeper-setup.el --- Signing in to Beeper and trusting this device  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Oleksii Sadovyi

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `beeper-setup' signs a Beeper server in to a Beeper account and
;; sets up encrypted messaging, as a series of minibuffer prompts: the
;; email address, the code Beeper emails, a username when the address
;; has no account yet, then the recovery key, or verification with
;; another of the user's devices: comparing emoji, or letting the other
;; device scan a QR code.  Each answer from the server decides the next
;; step; a step that fails can be tried again.
;;
;; This device cannot scan the other device's QR code, having no camera.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-accounts)

(defgroup beeper-setup nil
  "Signing in to Beeper."
  :group 'beeper
  :prefix "beeper-setup-")

(defvar beeper-setup-poll-interval 2
  "Seconds between checks while the server or another device is busy.")

(defvar beeper-setup-poll-limit 300
  "Checks after which waiting gives up and says so.")

(defface beeper-setup-emoji '((t :height 1.5))
  "Face for the emoji compared during device verification."
  :group 'beeper-setup)

(defconst beeper-setup--sas-names
  '((#x1F436 . "Dog") (#x1F431 . "Cat") (#x1F981 . "Lion") (#x1F40E . "Horse")
    (#x1F984 . "Unicorn") (#x1F437 . "Pig") (#x1F418 . "Elephant")
    (#x1F430 . "Rabbit") (#x1F43C . "Panda") (#x1F413 . "Rooster")
    (#x1F427 . "Penguin") (#x1F422 . "Turtle") (#x1F41F . "Fish")
    (#x1F419 . "Octopus") (#x1F98B . "Butterfly") (#x1F337 . "Flower")
    (#x1F333 . "Tree") (#x1F335 . "Cactus") (#x1F344 . "Mushroom")
    (#x1F30F . "Globe") (#x1F319 . "Moon") (#x2601 . "Cloud") (#x1F525 . "Fire")
    (#x1F34C . "Banana") (#x1F34E . "Apple") (#x1F353 . "Strawberry")
    (#x1F33D . "Corn") (#x1F355 . "Pizza") (#x1F382 . "Cake") (#x2764 . "Heart")
    (#x1F600 . "Smiley") (#x1F916 . "Robot") (#x1F3A9 . "Hat")
    (#x1F453 . "Glasses") (#x1F527 . "Spanner") (#x1F385 . "Santa")
    (#x1F44D . "Thumbs Up") (#x2602 . "Umbrella") (#x231B . "Hourglass")
    (#x23F0 . "Clock") (#x1F381 . "Gift") (#x1F4A1 . "Light Bulb")
    (#x1F4D5 . "Book") (#x270F . "Pencil") (#x1F4CE . "Paperclip")
    (#x2702 . "Scissors") (#x1F512 . "Lock") (#x1F511 . "Key")
    (#x1F528 . "Hammer") (#x260E . "Telephone") (#x1F3C1 . "Flag")
    (#x1F682 . "Train") (#x1F6B2 . "Bicycle") (#x2708 . "Aeroplane")
    (#x1F680 . "Rocket") (#x1F3C6 . "Trophy") (#x26BD . "Ball")
    (#x1F3B8 . "Guitar") (#x1F3BA . "Trumpet") (#x1F514 . "Bell")
    (#x2693 . "Anchor") (#x1F3A7 . "Headphones") (#x1F4C1 . "Folder")
    (#x1F4CC . "Pin"))
  "The 64 emoji of Matrix emoji verification, with their names.
Other Beeper and Matrix apps show the same names beside them.")

(defconst beeper-setup--verification-buffer "*Beeper verification*")
(defconst beeper-setup--recovery-key-buffer "*Beeper recovery key*")
(defconst beeper-setup--token-buffer "*Beeper access token*")

(defvar beeper-setup--run 0
  "Counts runs of `beeper-setup'; callbacks of an older run do nothing.")

;;;; Helpers

(defvar beeper-setup--active nil
  "Non-nil while a run of `beeper-setup' is going on.")

(defvar beeper-setup--pending nil
  "A function asking the setup's next question, waiting for the user.")

(defvar beeper-setup--asking nil
  "Non-nil while the setup is asking a question.")

(defvar beeper-setup--log nil
  "What the setup said so far, newest first.")

(defconst beeper-setup--buffer-name "*Beeper setup*")

(defvar beeper-setup--secret-buffer nil
  "The buffer showing a secret the setup waits for the user to save.")

(defvar-local beeper-setup--secret nil
  "The secret this buffer shows.")
(defvar-local beeper-setup--secret-what nil
  "What the secret is, in words.")
(defvar-local beeper-setup--secret-saved nil
  "Function to call once the user says the secret is saved.")
(defvar-local beeper-setup--secret-dropped nil
  "Function to call if the buffer goes before the secret is saved.")

(defconst beeper-setup--secrets-polls 15
  "Checks to wait for keys from other devices before asking for them.")

(defun beeper-setup--render ()
  "Redraw the setup buffer, if there is one."
  (when-let* ((buffer (get-buffer beeper-setup--buffer-name)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize "Beeper setup" 'face 'bold) "\n\n")
        (dolist (line (reverse beeper-setup--log))
          (insert line "\n"))
        (insert "\n"
                (substitute-command-keys
                 (cond ((buffer-live-p beeper-setup--secret-buffer)
                        (format "\\<beeper-setup-mode-map>Save what %s shows, \
then press \\<beeper-setup-secret-mode-map>\\[beeper-setup-secret-saved] there; \
\\<beeper-setup-mode-map>\\[beeper-setup-continue] shows it."
                                (buffer-name beeper-setup--secret-buffer)))
                       (beeper-setup--asking "Answer in the minibuffer.")
                       (beeper-setup--pending
                        "\\<beeper-setup-mode-map>\\[beeper-setup-continue] \
continues, \\[beeper-setup-stop] stops.")
                       (beeper-setup--active "Working.  \\<beeper-setup-mode-map>\
\\[beeper-setup-stop] stops.")
                       (t "\\[beeper-setup] starts the setup again.")))
                "\n")
        (goto-char (point-max))))))

(defun beeper-setup--say (status format-string &rest args)
  "Show FORMAT-STRING with ARGS in the setup buffer, and report it.
STATUS is the report's, as for `beeper-report'."
  (let ((text (apply #'format-message format-string args)))
    (push text beeper-setup--log)
    (beeper-setup--render)
    (beeper-report 'setup status text)))

(defun beeper-setup--close-secret ()
  "Kill the buffer showing a secret, if any, without stopping the setup."
  (when-let* ((buffer beeper-setup--secret-buffer))
    (setq beeper-setup--secret-buffer nil)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq beeper-setup--secret-dropped nil))
      (kill-buffer buffer))))

(defun beeper-setup--stopped ()
  "End the run and say so."
  (beeper-setup--close-secret)
  (setq beeper-setup--active nil
        beeper-setup--pending nil)
  (beeper-setup--say 'cancelled
                     (substitute-command-keys
                      "Beeper setup stopped; \\[beeper-setup] starts it again")))

(defun beeper-setup--resume-hint ()
  "Say how to answer the setup's question later."
  (beeper-report 'setup 'progress
                 (substitute-command-keys
                  "\\<beeper-setup-mode-map>Beeper: \\[beeper-setup-continue] in \
*Beeper setup*, or \\[beeper-setup], continues the setup")))

(defun beeper-setup--failed (err)
  "Report ERR, a Lisp error, as the setup's failure."
  (beeper-report 'setup 'failed (format "Beeper: %s" (error-message-string err))))

(defun beeper-setup--may-prompt-p ()
  "Return non-nil if a setup question may open now.
A prompt opened from a timer would take the keys the user is typing
elsewhere, so it opens only while the setup buffer is in the selected
window and no minibuffer is active."
  (let ((buffer (get-buffer beeper-setup--buffer-name)))
    (and buffer
         (not (active-minibuffer-window))
         (eq (window-buffer (selected-window)) buffer))))

(defun beeper-setup--run-pending ()
  "Ask the setup's pending question.
Quitting it, or an error, leaves it pending."
  (let ((fn beeper-setup--pending)
        (done nil))
    (when (and fn (not beeper-setup--asking))
      (setq beeper-setup--pending nil
            beeper-setup--asking t)
      (beeper-setup--render)
      (unwind-protect
          (condition-case err
              (progn (funcall fn) (setq done t))
            (quit (beeper-setup--resume-hint))
            (error (beeper-setup--failed err)))
        (setq beeper-setup--asking nil)
        (unless (or done beeper-setup--pending (not beeper-setup--active))
          (setq beeper-setup--pending fn))
        (beeper-setup--render)))))

(defun beeper-setup--ask (run fn)
  "In RUN, ask the user a question with FN.
FN runs from a timer if the user is in the setup buffer, and otherwise
waits for them to continue."
  (when (= run beeper-setup--run)
    (setq beeper-setup--pending fn)
    (beeper-setup--render)
    (run-at-time 0 nil
                 (lambda ()
                   (when (and (= run beeper-setup--run)
                              (eq beeper-setup--pending fn))
                     (if (beeper-setup--may-prompt-p)
                         (beeper-setup--run-pending)
                       (beeper-setup--resume-hint)))))))

(defun beeper-setup--later (run fn &rest args)
  "Call FN with ARGS from a timer if RUN is still the current run."
  (run-at-time 0 nil
               (lambda ()
                 (when (= run beeper-setup--run)
                   (condition-case err
                       (apply fn args)
                     (error (beeper-setup--failed err)))))))

(defun beeper-setup--then (run fn)
  "Return a callback calling FN with its argument later, in RUN."
  (lambda (arg) (beeper-setup--later run fn arg)))

(defun beeper-setup--retry (run what step)
  "Return an error callback for RUN offering to run STEP again.
WHAT names what was being done."
  (lambda (err)
    (beeper-setup--ask
     run
     (lambda ()
       (if (y-or-n-p (format "Could not %s: %s.  Try again? "
                             what (beeper-api-error-string err)))
           (funcall step)
         (beeper-setup--stopped))))))

(defun beeper-setup--read-nonempty (prompt &optional initial history)
  "Read a string with PROMPT, INITIAL input and HISTORY; quit when empty."
  (let ((value (string-trim (read-string prompt initial history))))
    (when (string-empty-p value)
      (signal 'quit nil))
    value))

(defun beeper-setup--wait (run what fetch done &optional limit give-up)
  "Check FETCH every `beeper-setup-poll-interval' seconds for RUN.
FETCH takes THEN and ELSE callbacks.  DONE is called with each answer
and returns non-nil once waiting is over.  WHAT is said meanwhile.
After LIMIT checks, default `beeper-setup-poll-limit', GIVE-UP is
called, or the user is told to check again later."
  (let ((count 0))
    (cl-labels
        ((check ()
           (when (= run beeper-setup--run)
             (funcall fetch
                      (lambda (answer)
                        (when (= run beeper-setup--run)
                          (unless (funcall done answer)
                            (cond
                             ((< (cl-incf count) (or limit beeper-setup-poll-limit))
                              (run-at-time beeper-setup-poll-interval nil #'check))
                             (give-up (funcall give-up))
                             (t
                              (setq beeper-setup--active nil)
                              (beeper-setup--say
                               'failed
                               (substitute-command-keys
                                "Beeper: still %s; \\[beeper-setup] checks again later")
                               what))))))
                      (beeper-setup--retry run "check the progress" #'check)))))
      (beeper-setup--say 'progress "Beeper: %s" what)
      (check))))

;;;; Secrets shown once

(defun beeper-setup-secret-copy ()
  "Copy the secret to the kill ring."
  (interactive)
  (kill-new beeper-setup--secret)
  (message "Copied the %s" beeper-setup--secret-what))

(defun beeper-setup-secret-saved ()
  "Say the secret is saved, and go on with the setup."
  (interactive)
  (let ((saved beeper-setup--secret-saved))
    (setq beeper-setup--secret-dropped nil)
    (quit-window t)
    (funcall saved)))

(defun beeper-setup-secret-drop ()
  "Close the buffer without saving the secret, which stops the setup."
  (interactive)
  (when (yes-or-no-p (format "The %s is not shown again, and the setup \
stops.  Drop it unsaved? " beeper-setup--secret-what))
    (quit-window t)))

(defvar-keymap beeper-setup-secret-mode-map
  :doc "Keymap for `beeper-setup-secret-mode'."
  :parent special-mode-map
  "w" #'beeper-setup-secret-copy
  "C-c C-c" #'beeper-setup-secret-saved
  "C-c C-k" #'beeper-setup-secret-drop
  "q" #'beeper-setup-secret-drop)

(defun beeper-setup--secret-gone ()
  "Run when a secret's buffer is killed."
  (when (eq (current-buffer) beeper-setup--secret-buffer)
    (setq beeper-setup--secret-buffer nil))
  (when beeper-setup--secret-dropped
    (funcall beeper-setup--secret-dropped))
  (beeper-setup--render))

(define-derived-mode beeper-setup-secret-mode special-mode "Beeper Secret"
  "Major mode for a secret the setup shows only once.
The setup waits until the secret is saved.

\\{beeper-setup-secret-mode-map}"
  (visual-line-mode)
  (setq buffer-undo-list t
        header-line-format
        (substitute-command-keys
         "\\<beeper-setup-secret-mode-map>\\[beeper-setup-secret-copy] copies, \
\\[beeper-setup-secret-saved] once saved, \\[beeper-setup-secret-drop] drops it"))
  (add-hook 'kill-buffer-hook #'beeper-setup--secret-gone nil t))

(defun beeper-setup--show-secret (run name what intro secret outro saved)
  "For RUN, show SECRET, a WHAT, in buffer NAME and wait for it to be saved.
INTRO and OUTRO are the text before and after it.  SAVED is called
once the user says it is saved; dropping it stops the setup."
  (let ((buffer (get-buffer-create name))
        start)
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (beeper-setup-secret-mode)
        (erase-buffer)
        (insert intro "\n\n")
        (setq start (point))
        (insert secret "\n\n" outro "\n"))
      (setq beeper-setup--secret secret
            beeper-setup--secret-what what
            beeper-setup--secret-saved
            (lambda () (when (= run beeper-setup--run) (funcall saved)))
            beeper-setup--secret-dropped
            (lambda () (when (= run beeper-setup--run) (beeper-setup--stopped)))))
    (setq beeper-setup--secret-buffer buffer)
    (beeper-setup--say 'progress "Beeper: save the %s that %s shows" what name)
    (pop-to-buffer buffer)
    (goto-char start)))

;;;; Steps

(defun beeper-setup--continue (run state)
  "Take the next step for RUN from the setup STATE alist."
  (pcase (alist-get 'state state)
    ("needs-login" (beeper-setup--start run))
    ("initializing"
     (beeper-setup--wait-for-state run "setting up encryption" "initializing"))
    ("needs-first-sync"
     (beeper-setup--wait-for-state run "waiting for the first sync"
                                   "needs-first-sync"))
    ("needs-cross-signing-setup" (beeper-setup--new-recovery-key run))
    ("needs-verification" (beeper-setup--choose-verification run))
    ("needs-secrets"
     ;; After a verification the other device sends the keys, which
     ;; takes a moment; without a key backup they may never come.
     (beeper-setup--wait-for-state
      run "waiting for the encryption keys from your other device" "needs-secrets"
      beeper-setup--secrets-polls
      (lambda () (beeper-setup--choose-verification run t))))
    ("ready"
     (setq beeper-setup--active nil)
     (beeper-setup--say 'done
                        (if (not (memq beeper-connection-state
                                       '(nil unauthorized server-not-running)))
                            "Beeper is set up"
                          (substitute-command-keys
                           "Beeper is set up; \\[beeper] connects"))))
    (other
     (setq beeper-setup--active nil)
     (beeper-setup--say 'failed "Beeper: the server is in an unknown setup state: %s"
                        other))))

(defun beeper-setup--wait-for-state (run what state &optional limit give-up)
  "For RUN, check the setup state until it is no longer STATE.
WHAT says what is happening.  LIMIT and GIVE-UP are as for
`beeper-setup--wait'."
  (beeper-setup--wait
   run what
   (lambda (then else) (beeper-api-setup-state :then then :else else))
   (lambda (answer)
     (unless (equal (alist-get 'state answer) state)
       (beeper-setup--later run #'beeper-setup--continue run answer)
       t))
   limit give-up))

(defun beeper-setup--session (run answer)
  "For RUN, continue from the session in ANSWER, or ask the server."
  (if-let* ((session (alist-get 'session answer)))
      (beeper-setup--continue run session)
    (beeper-setup--fetch-state run)))

(defun beeper-setup--fetch-state (run)
  "For RUN, read the setup state and continue from it."
  (beeper-api-setup-state
   :then (beeper-setup--then run (lambda (state) (beeper-setup--continue run state)))
   :else (beeper-setup--retry run "read the setup state"
                              (lambda () (beeper-setup--fetch-state run)))))

(defun beeper-setup--start (run)
  "For RUN, start signing in."
  (beeper-api-setup-start
   :then (beeper-setup--then
          run
          (lambda (answer)
            (if (member "email" (alist-get 'signInMethods answer))
                (beeper-setup--email run (alist-get 'setupRequestID answer))
              (setq beeper-setup--active nil)
              (beeper-setup--say 'refused
                                 "Beeper: this server offers no sign-in by email code"))))
   :else (beeper-setup--retry run "start signing in"
                              (lambda () (beeper-setup--start run)))))

(defun beeper-setup--email (run request-id &optional initial)
  "For RUN, ask for the email address for REQUEST-ID and send the code.
INITIAL is the address typed before."
  (beeper-setup--ask
   run
   (lambda ()
     (let ((email (beeper-setup--read-nonempty
                   "Email address of your Beeper account: " initial)))
       (beeper-api-setup-email
        request-id email
        :then (beeper-setup--then run (lambda (_) (beeper-setup--code run request-id email)))
        :else (beeper-setup--retry run "send the code"
                                   (lambda () (beeper-setup--email run request-id email))))))))

(defun beeper-setup--code (run request-id email &optional again)
  "For RUN, ask for the code sent to EMAIL for REQUEST-ID and sign in.
AGAIN non-nil says that the last code was wrong."
  (beeper-setup--ask
   run
   (lambda ()
     ;; The code is good for one sign-in: it stays out of the history.
     (let ((code (beeper-setup--read-nonempty
                  (format "%sCode that Beeper emailed to %s: "
                          (if again "That code was not accepted.  " "")
                          email)
                  nil t)))
       (beeper-api-setup-response
        request-id code
        :then (beeper-setup--then
               run
               (lambda (answer)
                 (if (eq (alist-get 'registrationRequired answer) t)
                     (beeper-setup--register run answer)
                   (beeper-setup--say 'progress "Beeper: signed in")
                   (beeper-setup--keep-token
                    run answer (lambda () (beeper-setup--session run answer))))))
        :else (lambda (err)
                (if (eql (beeper-api-error-status err) 401)
                    (beeper-setup--code run request-id email t)
                  (funcall (beeper-setup--retry
                            run "sign in"
                            (lambda () (beeper-setup--code run request-id email)))
                           err))))))))

(defun beeper-setup--keep-token (run answer then)
  "For RUN, store the API token sign-in ANSWER carries, then call THEN.
The server takes its sign-in's token as the API token, so the one held
before stops working.  One that cannot be stored is shown instead."
  (if-let* ((token (alist-get 'accessToken (alist-get 'matrix answer))))
      (beeper-setup--ask
       run
       (lambda ()
         (let ((stored (beeper-api-store-token token))
               (go-on (lambda ()
                        (beeper-api-reread-profile)
                        (beeper-store-resume)
                        (beeper-setup--later run then))))
           (if (eq stored t)
               (funcall go-on)
             (beeper-setup--show-secret
              run beeper-setup--token-buffer "access token"
              "Signing in gave the server a new access token, and the old \
one no longer works.  beeper.el could not store it:"
              token stored go-on)))))
    (funcall then)))

(defun beeper-setup--register (run answer)
  "For RUN, create a Beeper account as ANSWER, the server's offer, asks."
  (beeper-setup--ask
   run
   (lambda ()
     (let* ((copy (alist-get 'copy answer))
            (username (completing-read
                       (format "No Beeper account uses this address.  %s: "
                               (or (alist-get 'title copy) "Choose your username"))
                       (alist-get 'usernameSuggestions answer))))
       (when (string-empty-p (string-trim username))
         (signal 'quit nil))
       (if (not (yes-or-no-p
                 (format "%s (Terms of Use: https://www.beeper.com/terms-onboarding, \
Privacy Policy: https://www.beeper.com/privacy)  Create the account %s? "
                         (or (alist-get 'terms copy)
                             "By continuing, you agree to the Terms of Use and \
acknowledge the Privacy Policy.")
                         username)))
           (beeper-setup--stopped)
         (beeper-api-setup-register
          (alist-get 'setupRequestID answer) (alist-get 'leadToken answer) username
          :then (beeper-setup--then
                 run (lambda (answer)
                       (beeper-setup--say 'progress "Beeper: account created and signed in")
                       (beeper-setup--keep-token
                        run answer (lambda () (beeper-setup--session run answer)))))
          :else (beeper-setup--retry run "create the account"
                                     (lambda () (beeper-setup--register run answer)))))))))

(defun beeper-setup--recovery-key (run)
  "For RUN, ask for the recovery key and unlock encrypted messages."
  (beeper-setup--ask
   run
   (lambda ()
     (let ((key (read-passwd "Recovery key: ")))
       (when (string-empty-p (string-trim key))
         (signal 'quit nil))
       (beeper-api-setup-recovery-key
        key
        :then (beeper-setup--then
               run (lambda (answer)
                     (beeper-setup--say 'progress "Beeper: recovery key accepted")
                     (beeper-setup--session run answer)))
        :else (beeper-setup--retry run "use the recovery key"
                                   (lambda () (beeper-setup--recovery-key run))))))))

(defun beeper-setup--confirm-recovery-key (run key existing)
  "For RUN, show the new recovery KEY and confirm it once it is saved.
EXISTING is the key it replaces, if given."
  (beeper-setup--ask
   run
   (lambda ()
     (beeper-setup--show-secret
      run beeper-setup--recovery-key-buffer "recovery key"
      "Your new Beeper recovery key:" key
      "Keep it somewhere safe, such as a password manager.  It is the only \
way to read your encrypted messages on a new device when no other device \
is at hand."
      (lambda ()
        (beeper-api-setup-recovery-key-confirm
         key
         :then (beeper-setup--then
                run (lambda (answer)
                      (beeper-setup--say 'progress "Beeper: recovery key saved")
                      (beeper-setup--session run answer)))
         :else (beeper-setup--retry
                run "confirm the recovery key"
                (lambda () (beeper-setup--new-recovery-key run existing)))))))))

(defun beeper-setup--new-recovery-key (run &optional existing)
  "For RUN, create a recovery key, replacing EXISTING if given."
  (beeper-setup--ask
   run
   (lambda ()
     (if (not (yes-or-no-p (if existing
                               "Replace the recovery key with a new one? "
                             "This account has no recovery key yet.  Create one now? ")))
         (beeper-setup--stopped)
       (beeper-api-setup-recovery-key-reset
        :existing-key existing
        :then (beeper-setup--then
               run (lambda (answer)
                     (beeper-setup--confirm-recovery-key
                      run (alist-get 'recoveryKey answer) existing)))
        :else (beeper-setup--retry run "create a recovery key"
                                   (lambda () (beeper-setup--new-recovery-key
                                               run existing))))))))

(defun beeper-setup--new-recovery-key-anyway (run)
  "For RUN, warn about a new recovery key, then create one."
  (if (yes-or-no-p "A new recovery key makes your other devices verify again, \
and older encrypted messages may become unreadable.  Go on? ")
      (beeper-api-setup-recovery-key-reset
       :then (beeper-setup--then
              run (lambda (answer)
                    (beeper-setup--confirm-recovery-key
                     run (alist-get 'recoveryKey answer) nil)))
       :else (beeper-setup--retry run "create a recovery key"
                                  (lambda () (beeper-setup--new-recovery-key run))))
    (beeper-setup--stopped)))

(defun beeper-setup--choose-verification (run &optional keys)
  "For RUN, ask how to prove that this device is the user's.
KEYS non-nil says that the keys from other devices did not arrive."
  (beeper-setup--ask
   run
   (lambda ()
     (let ((choice (completing-read
                    (if keys
                        "The encryption keys have not arrived.  Get them with: "
                      "Verify this device with: ")
                    '("recovery key" "another device"
                      "a new recovery key (I lost mine)")
                    nil t)))
       (pcase choice
         ("recovery key" (beeper-setup--recovery-key run))
         ("another device" (beeper-setup--verify run))
         ("a new recovery key (I lost mine)" (beeper-setup--new-recovery-key-anyway run))
         (_ (signal 'quit nil)))))))

;;;; Device verification

(defun beeper-setup--sas-emoji (string)
  "Return the emoji of the emoji verification STRING with their names.
The value is a list of (EMOJI . NAME), or nil when STRING is not a
plain sequence of emoji."
  (unless (string-match-p "[[:alpha:]]" (replace-regexp-in-string
                                         "[^[:ascii:]]" "" string))
    (let (out)
      (dolist (char (string-to-list string))
        (cond ((memq char '(?\s ?\t ?\n ?, ?\[ ?\] ?\" ?')))
              ((memq char '(#xFE0F #x200D))
               (when out (setcar out (cons (concat (caar out) (string char))
                                           (cdar out)))))
              (t (push (cons (string char)
                             (or (cdr (assq char beeper-setup--sas-names))
                                 (let ((name (get-char-code-property char 'name)))
                                   (and name (capitalize name)))
                                 "?"))
                       out))))
      (nreverse out))))

(defun beeper-setup--show-sas (sas)
  "Show the emoji verification SAS in a buffer and return the buffer."
  (let* ((emojis (or (alist-get 'emojis sas) ""))
         (pairs (beeper-setup--sas-emoji emojis))
         (decimals (alist-get 'decimals sas))
         (buffer (get-buffer-create beeper-setup--verification-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert "Check that your other device shows these emoji, in this order:\n\n")
        (if pairs
            (pcase-dolist (`(,emoji . ,name) pairs)
              (insert (propertize emoji 'face 'beeper-setup-emoji) "  " name "\n"))
          (insert emojis "\n"))
        (when (and decimals (not (string-empty-p decimals)))
          (insert "\nOr these numbers: " decimals "\n"))
        (goto-char (point-min))))
    (display-buffer buffer)
    buffer))

(defun beeper-setup--qr-bytes (verification)
  "Return the bytes of VERIFICATION's QR code, or nil.
The server gives them in base64: the SDK hands mautrix's binary
payload to Go's JSON encoder, which encodes bytes so."
  (let ((data (alist-get 'data (alist-get 'qr verification))))
    (and (stringp data)
         (not (string-empty-p data))
         (ignore-errors (base64-decode-string data)))))

(defun beeper-setup--show-qr (bytes)
  "Show the QR code holding BYTES for the other device to scan."
  (let ((buffer (get-buffer-create beeper-setup--verification-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (special-mode)
        (erase-buffer)
        (insert "On your other device, choose to scan a code, and scan this one:\n\n")
        (beeper-accounts--qr-insert bytes)
        (insert "\nIf it cannot scan, choose to compare emoji there instead.\n")
        (goto-char (point-min))))
    (display-buffer buffer)))

(defun beeper-setup--close-verification-buffer ()
  "Kill the buffer showing the emoji or QR code, if any."
  (when-let* ((buffer (get-buffer beeper-setup--verification-buffer)))
    (kill-buffer buffer)))

(defun beeper-setup--verify (run)
  "For RUN, verify this device with another one.
A verification already under way, such as one started from the other
device, is taken up."
  (beeper-api-setup-verifications
   :then (beeper-setup--then
          run
          (lambda (items)
            (if-let* ((active (cl-find-if-not
                               (lambda (v)
                                 (member (alist-get 'state v)
                                         '("done" "cancelled" "error")))
                               items)))
                (beeper-setup--follow run (alist-get 'id active))
              (beeper-api-setup-verify
               :then (beeper-setup--then
                      run (lambda (answer)
                            (beeper-setup--follow
                             run (alist-get 'id (alist-get 'verification answer)))))
               :else (beeper-setup--retry run "start the verification"
                                          (lambda () (beeper-setup--verify run)))))))
   :else (beeper-setup--retry run "look for a verification"
                              (lambda () (beeper-setup--verify run)))))

(defun beeper-setup--follow (run id &optional stage)
  "For RUN, follow verification ID until it ends, doing this device's part.
STAGE is how far this device got: `sas' when it started comparing
emoji, `confirmed' when the emoji were confirmed here, `qr' when it
shows a QR code, `scanned' when the scan was confirmed here."
  (beeper-setup--wait
   run (pcase stage
         ('sas "waiting for your other device to show the emoji")
         ('confirmed "waiting for your other device to confirm the emoji")
         ('qr "waiting for your other device to scan the QR code")
         ('scanned "waiting for your other device to finish")
         (_ "waiting for your other device: accept the verification there"))
   (lambda (then else) (beeper-api-setup-verification id :then then :else else))
   (let ((accepted nil))
     (lambda (answer)
       (let* ((v (alist-get 'verification answer))
              (state (alist-get 'state v))
              (actions (alist-get 'availableActions v)))
         (pcase state
           ("done"
            (beeper-setup--close-verification-buffer)
            (beeper-setup--say 'progress "Beeper: this device is verified")
            (beeper-setup--later run #'beeper-setup--session run answer)
            t)
           ((or "cancelled" "error")
            (beeper-setup--close-verification-buffer)
            (let ((reason (alist-get 'reason (alist-get 'error v))))
              (beeper-setup--ask
               run (lambda ()
                     (if (y-or-n-p (format "The verification stopped%s.  Try again? "
                                           (if reason (concat ": " reason) "")))
                         (beeper-setup--fetch-state run)
                       (beeper-setup--stopped)))))
            t)
           ("requested"
            (when (and (member "accept" actions) (not accepted))
              (setq accepted t)
              (beeper-api-setup-verification-accept id :else #'ignore))
            nil)
           ("ready"
            (unless stage
              (beeper-setup--choose-method run id v)
              t))
           ("sas_ready"
            (unless (eq stage 'confirmed)
              (beeper-setup--compare run id v)
              t))
           ("qr_scanned"
            (unless (eq stage 'scanned)
              (beeper-setup--confirm-scan run id)
              t))
           (_ nil)))))))

(defun beeper-setup--choose-method (run id verification)
  "For RUN, choose how to do VERIFICATION, with ID, and start it.
Emoji are compared when the other device offers only that, a QR code
is shown when it offers only that, and otherwise the user chooses."
  (let ((sas (member "sas.start" (alist-get 'availableActions verification)))
        (qr (beeper-setup--qr-bytes verification)))
    (cond
     ((and sas qr)
      (beeper-setup--ask
       run
       (lambda ()
         (pcase (completing-read "Verify with your other device by: "
                                 '("comparing emoji" "letting it scan a QR code")
                                 nil t)
           ("comparing emoji" (beeper-setup--start-sas run id))
           ("letting it scan a QR code" (beeper-setup--offer-qr run id qr))
           (_ (signal 'quit nil))))))
     (sas (beeper-setup--start-sas run id))
     (qr (beeper-setup--offer-qr run id qr))
     (t
      (setq beeper-setup--active nil)
      (beeper-api-setup-verification-cancel
       id :reason "No verification method this device can do"
       :else #'ignore)
      (beeper-setup--say 'refused "Beeper: the other device offers no verification \
beeper.el can do; use the recovery key")))))

(defun beeper-setup--start-sas (run id)
  "For RUN, start comparing emoji in verification ID."
  (beeper-api-setup-sas-start
   id
   :then (lambda (_)
           (when (= run beeper-setup--run)
             (beeper-setup--follow run id 'sas)))
   :else (beeper-setup--retry run "start comparing emoji"
                              (lambda () (beeper-setup--start-sas run id)))))

(defun beeper-setup--offer-qr (run id bytes)
  "For RUN, show the QR code holding BYTES of verification ID; await a scan."
  (beeper-setup--show-qr bytes)
  (beeper-setup--follow run id 'qr))

(defun beeper-setup--confirm-scan (run id)
  "For RUN, ask whether the other device accepted the scan in verification ID.
The other device's word that it scanned this device's code is all this
device has, so the user confirms it."
  (beeper-setup--ask
   run
   (lambda ()
     (if (yes-or-no-p "Does your other device say it scanned the code \
and verified this device? ")
         (beeper-api-setup-qr-confirm-scanned
          id
          :then (lambda (_)
                  (when (= run beeper-setup--run)
                    (beeper-setup--close-verification-buffer)
                    (beeper-setup--follow run id 'scanned)))
          :else (beeper-setup--retry run "confirm the scan"
                                     (lambda () (beeper-setup--confirm-scan run id))))
       (setq beeper-setup--active nil)
       (beeper-setup--close-verification-buffer)
       (beeper-api-setup-verification-cancel
        id :code "m.user" :reason "The other device did not confirm the scan"
        :then (lambda (_)
                (beeper-setup--say 'cancelled
                                   "Beeper: verification cancelled; nothing was trusted"))
        :else (lambda (err)
                (beeper-setup--say 'failed "Beeper: could not cancel the verification: %s"
                                   (beeper-api-error-string err))))))))

(defun beeper-setup--sas-question (sas)
  "Return the question whether the emoji verification SAS matches.
It names the emoji, or failing them the numbers, so that the answer
does not depend on seeing the buffer that shows them."
  (let ((pairs (beeper-setup--sas-emoji (or (alist-get 'emojis sas) "")))
        (decimals (alist-get 'decimals sas)))
    (cond (pairs (format "Do the emoji match the other device's: %s? "
                         (mapconcat #'cdr pairs ", ")))
          ((and decimals (not (string-empty-p decimals)))
           (format "Do the numbers match the other device's: %s? " decimals))
          (t "Do the emoji match the other device's? "))))

(defun beeper-setup--compare (run id verification)
  "For RUN, ask whether the emoji of VERIFICATION, with ID, match."
  (beeper-setup--ask
   run
   (lambda ()
     (let ((buffer (beeper-setup--show-sas (alist-get 'sas verification))))
       (unwind-protect
           (if (yes-or-no-p (beeper-setup--sas-question (alist-get 'sas verification)))
               (beeper-api-setup-sas-confirm
                id
                :then (lambda (_)
                        (when (= run beeper-setup--run)
                          (beeper-setup--follow run id 'confirmed)))
                :else (beeper-setup--retry run "confirm the emoji"
                                           (lambda () (beeper-setup--compare
                                                       run id verification))))
             (setq beeper-setup--active nil)
             (beeper-api-setup-verification-cancel
              id :code "m.mismatched_sas" :reason "The emoji did not match"
              :then (lambda (_)
                      (beeper-setup--say 'cancelled "Beeper: verification cancelled because \
the emoji did not match; nothing was trusted"))
              :else (lambda (err)
                      (beeper-setup--say 'failed "Beeper: could not cancel the verification: %s"
                                         (beeper-api-error-string err)))))
         (kill-buffer buffer))))))

;;;; Command

(defun beeper-setup-continue ()
  "Answer the setup's waiting question."
  (interactive)
  (cond ((buffer-live-p beeper-setup--secret-buffer)
         (pop-to-buffer beeper-setup--secret-buffer))
        (beeper-setup--asking (user-error "Already asking"))
        ((null beeper-setup--pending) (user-error "Nothing to answer now"))
        (t (beeper-setup--run-pending))))

(defun beeper-setup-stop ()
  "Stop the setup."
  (interactive)
  (cl-incf beeper-setup--run)
  (beeper-setup--stopped))

(defvar-keymap beeper-setup-mode-map
  :doc "Keymap for `beeper-setup-mode'."
  :parent special-mode-map
  "RET" #'beeper-setup-continue
  "C-c C-k" #'beeper-setup-stop)

(defun beeper-setup--teardown ()
  "End the setup with its buffer, and close its other buffers.
That is on a kill or a change of mode.
A setup belongs to the server it began on: one left behind would go on
with that server's requests on whichever server comes next."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-setup--teardown t)
  (when beeper-setup--active
    (cl-incf beeper-setup--run)
    (setq beeper-setup--active nil
          beeper-setup--pending nil
          beeper-setup--asking nil))
  (dolist (name (list beeper-setup--verification-buffer
                      beeper-setup--recovery-key-buffer
                      beeper-setup--token-buffer))
    (when-let* ((buffer (get-buffer name)))
      (kill-buffer buffer))))

(define-derived-mode beeper-setup-mode special-mode "Beeper Setup"
  "Major mode for the progress of `beeper-setup'.
Killing its buffer stops the setup.

\\{beeper-setup-mode-map}"
  (setq buffer-undo-list t)
  (add-hook 'kill-buffer-hook #'beeper-setup--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-setup--teardown nil t))

;;;###autoload
(defun beeper-setup (&optional restart)
  "Sign the Beeper server in to your Beeper account and trust this device.
Asks in the minibuffer for what each step needs: the email address,
the code Beeper emails, a username for a new account, and the
recovery key or a comparison of emoji with another device.  Progress
is shown in the buffer *Beeper setup*, and killing it stops the
setup.  While a setup goes on, this continues it; with a prefix
argument RESTART, it starts over."
  (interactive "P")
  (let ((buffer (get-buffer-create beeper-setup--buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'beeper-setup-mode)
        (beeper-setup-mode)))
    (pop-to-buffer buffer)
    (if (and beeper-setup--active (not restart))
        (if beeper-setup--pending
            (beeper-setup--run-pending)
          (beeper-report 'setup 'refused "Beeper: the setup is working; see *Beeper setup*"))
      (let ((run (cl-incf beeper-setup--run)))
        (beeper-setup--close-secret)
        (setq beeper-setup--active t
              beeper-setup--pending nil
              beeper-setup--asking nil
              beeper-setup--log nil)
        (beeper-setup--say 'progress "Beeper: reading the setup state")
        (beeper-setup--fetch-state run)))))

(provide 'beeper-setup)

;;; beeper-setup.el ends here
