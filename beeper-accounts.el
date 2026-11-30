;;; beeper-accounts.el --- Network accounts: list, add, log in again, remove  -*- lexical-binding: t; -*-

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

;; `beeper-accounts' lists the network accounts with their state, from
;; the store, which a patched server tells when an account changes and
;; which otherwise checks now and then.  From there accounts are added,
;; logged in again and removed.
;;
;; Logging in is a login session on the server, driven by the steps
;; the bridge sends, in the buffer *Beeper login*: fields are asked
;; for in the minibuffer; a QR code is drawn, as an image in a
;; graphical frame, and its text can be copied; a pairing code is
;; shown.  The server moves past a step that shows something only
;; when the client submits that step and the bridge answers, so the
;; buffer keeps one such request open until the phone has scanned the
;; code, a fresh code replaces it, or the login ends.  Killing the
;; buffer cancels the session.  Networks that log in with website
;; cookies are left to the Beeper CLI.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'text-property-search)
(require 'transient)
(require 'svg)
(require 'qrencode)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-network)

(defgroup beeper-accounts nil
  "Network accounts and logging in to them."
  :group 'beeper
  :prefix "beeper-accounts-")

(defface beeper-accounts-title '((t :inherit bold))
  "Face for the first line of the accounts and login buffers."
  :group 'beeper-accounts)

(defface beeper-accounts-network '((t :inherit bold))
  "Face for an account's network."
  :group 'beeper-accounts)

(defface beeper-accounts-connected '((t :inherit success))
  "Face for the state of a connected account."
  :group 'beeper-accounts)

(defface beeper-accounts-busy '((t :inherit shadow))
  "Face for the state of an account that is connecting or backfilling."
  :group 'beeper-accounts)

(defface beeper-accounts-attention '((t :inherit warning))
  "Face for the state of an account that needs the user."
  :group 'beeper-accounts)

(defface beeper-accounts-disconnected '((t :inherit error))
  "Face for the state of a disconnected account."
  :group 'beeper-accounts)

(defface beeper-accounts-disabled '((t :inherit shadow))
  "Face for the state of a disabled account."
  :group 'beeper-accounts)

(defface beeper-accounts-note '((t :inherit shadow))
  "Face for status text and hints."
  :group 'beeper-accounts)

(defface beeper-accounts-qr '((t :inherit fixed-pitch))
  "Face for a QR code drawn as text."
  :group 'beeper-accounts)

(defconst beeper-accounts--state-faces
  '(("connected" . beeper-accounts-connected)
    ("connecting" . beeper-accounts-busy)
    ("backfilling" . beeper-accounts-busy)
    ("connection_required" . beeper-accounts-attention)
    ("reconnect_required" . beeper-accounts-attention)
    ("attention_required" . beeper-accounts-attention)
    ("disconnected" . beeper-accounts-disconnected)
    ("disabled" . beeper-accounts-disabled))
  "Account status to its face.")

(defconst beeper-accounts--bridge-states
  '(("connected" . "already added")
    ("limit_reached" . "account limit reached")
    ("temporarily_unavailable" . "temporarily unavailable")
    ("disabled" . "disabled"))
  "Bridge status to words, for bridges that cannot add an account.")

(defconst beeper-accounts--providers
  '(("cloud" . "Beeper Cloud") ("local" . "on this device")
    ("self-hosted" . "self-hosted") ("platform-sdk" . "built in"))
  "Bridge provider to words, to tell apart bridges with one name.")

(defconst beeper-accounts--scopes
  '(("current-device" . "this device only")
    ("all-devices" . "all devices"))
  "Remove scope to words.")

(defconst beeper-accounts--wait-timeout 600
  "Seconds to wait for the bridge to move past a step that shows a code.")

(defconst beeper-accounts--rewait-delay 2
  "Seconds before waiting again when the bridge repeated the same step.")

(defconst beeper-accounts--exit-wait 1
  "Seconds Emacs waits, as it exits, for a login's cancel request.")

(defconst beeper-accounts--buffer-name "*Beeper accounts*")
(defconst beeper-accounts--login-buffer-name "*Beeper login*")

;;;; Helpers

(defun beeper-accounts--status-words (account)
  "Return (WORDS FACE) for ACCOUNT's status."
  (list (beeper-store-account-status-words account)
        (or (cdr (assoc (beeper-account-status account)
                        beeper-accounts--state-faces))
            'beeper-accounts-attention)))

(defun beeper-accounts--user-name (account)
  "Return the name of ACCOUNT's user, or nil."
  (let ((user (beeper-account-user account)))
    (and user (beeper-user-name user))))

(defun beeper-accounts--name (account)
  "Return ACCOUNT as \"Network: user\"."
  (let ((network (or (beeper-account-network account)
                     (beeper-account-bridge-type account)
                     (beeper-account-id account)))
        (user (beeper-accounts--user-name account)))
    (if user (format "%s: %s" network user) network)))

(defun beeper-accounts--beeper-p (account)
  "Return non-nil if ACCOUNT is the Beeper account itself."
  (equal (beeper-account-bridge-id account) "matrix"))

(defun beeper-accounts--require-connection (consequence)
  "Signal a user error saying CONSEQUENCE unless the connection is ready."
  (unless (beeper-store-ready-p)
    (user-error "Not connected; %s" consequence)))

(defun beeper-accounts--may-prompt-p (buffer)
  "Return non-nil if a prompt may open now on behalf of BUFFER.
A prompt opened from a timer would take the keys the user is typing
elsewhere, so it opens only while BUFFER is in the selected window and
no minibuffer is active."
  (and (buffer-live-p buffer)
       (not (active-minibuffer-window))
       (eq (window-buffer (selected-window)) buffer)))

(defun beeper-accounts--later (context action retry fn &rest args)
  "Call FN with ARGS from a timer if the user is still in CONTEXT.
CONTEXT is a buffer.  If the user has gone elsewhere, report ACTION
refused with RETRY, which tells how to try again.  Quitting a prompt
reports it cancelled; errors, failed."
  (run-at-time 0 nil
               (lambda ()
                 (if (not (beeper-accounts--may-prompt-p context))
                     (beeper-report action 'refused (format "Beeper: %s" retry))
                   (condition-case err
                       (apply fn args)
                     (quit (beeper-report action 'cancelled "Beeper: stopped"))
                     (error (beeper-report action 'failed
                                           (format "Beeper: %s"
                                                   (error-message-string err)))))))))

(defun beeper-accounts--unique (names)
  "Return NAMES with repeats made unique by a number."
  (let ((seen (make-hash-table :test #'equal)))
    (mapcar (lambda (name)
              (let ((n (cl-incf (gethash name seen 0))))
                (if (> n 1) (format "%s <%d>" name n) name)))
            names)))

(defun beeper-accounts--complete (prompt alist &optional annotations)
  "Read a key of ALIST with PROMPT and completion; return its value.
ANNOTATIONS is an alist of key to a note shown beside it."
  (let* ((completion-extra-properties
          (and annotations
               (list :annotation-function
                     (lambda (key)
                       (let ((note (cdr (assoc key annotations))))
                         (and note (concat "  " note)))))))
         (key (completing-read prompt alist nil t)))
    (cdr (assoc key alist))))

(defun beeper-accounts--read-account (prompt)
  "Read an account with PROMPT, preferring the one at point."
  (or (get-text-property (point) 'beeper-account)
      (let ((accounts (or (beeper-store-accounts) (user-error "No accounts"))))
        (beeper-accounts--complete
         prompt (cl-mapcar #'cons
                           (beeper-accounts--unique
                            (mapcar #'beeper-accounts--name accounts))
                           accounts)))))

;;;; The accounts buffer

(defun beeper-accounts--connection-words ()
  "Return the connection state in words."
  (pcase beeper-connection-state
    ('connecting "connecting")
    ('ready "connected")
    ('reconnecting "reconnecting")
    ('server-not-running "server not running")
    ('needs-login (substitute-command-keys
                   "server needs login: \\[beeper-setup] signs in"))
    ('unauthorized "access token refused")
    (_ "not connected")))

(defun beeper-accounts--pad (string width)
  "Return STRING padded with spaces to WIDTH columns."
  (truncate-string-to-width string width nil ?\s))

(defun beeper-accounts--insert (accounts)
  "Insert the lines for ACCOUNTS."
  (let* ((networks (mapcar (lambda (a) (or (beeper-account-network a)
                                           (beeper-account-id a)))
                           accounts))
         (names (mapcar (lambda (a) (or (beeper-accounts--user-name a) ""))
                        accounts))
         (states (mapcar #'beeper-accounts--status-words accounts))
         (w1 (apply #'max 0 (mapcar #'string-width networks)))
         (w2 (apply #'max 0 (mapcar #'string-width names)))
         (w3 (apply #'max 0 (mapcar (lambda (s) (string-width (car s))) states))))
    (cl-mapc
     (lambda (account network name state)
       (let* ((text (beeper-account-status-text account))
              (type (beeper-account-bridge-type account))
              (badge (beeper-network-badge type network))
              (line (concat
                     (and badge (concat badge " "))
                     (beeper-network-propertize (beeper-accounts--pad network w1)
                                                type 'beeper-accounts-network)
                     "  " (beeper-accounts--pad name w2)
                     "  " (propertize (beeper-accounts--pad (car state) w3)
                                      'face (cadr state))
                     (if (and text (not (string-empty-p text)))
                         (concat "  " (propertize text 'face 'beeper-accounts-note))
                       ""))))
         (setq line (concat (string-trim-right line) "\n"))
         (put-text-property 0 (length line) 'beeper-account account line)
         (insert line)))
     accounts networks names states)))

(defun beeper-accounts--render ()
  "Redraw the accounts buffer from the store, keeping point on its account."
  (let* ((inhibit-read-only t)
         (here (get-text-property (point) 'beeper-account))
         (id (and here (beeper-account-id here)))
         (line (line-number-at-pos))
         (accounts (beeper-store-accounts)))
    (erase-buffer)
    (insert (propertize "Beeper accounts" 'face 'beeper-accounts-title)
            ", " (beeper-accounts--connection-words) "\n\n")
    (if accounts
        (beeper-accounts--insert accounts)
      (insert (if (beeper-store-ready-p) "No accounts.\n" "No accounts known.\n")))
    (insert "\n" (propertize
                  (substitute-command-keys
                   "\\<beeper-accounts-mode-map>\\[beeper-accounts-add] adds an \
account, \\[beeper-accounts-reconnect] logs in again, \\[beeper-accounts-remove] \
removes, \\[beeper-accounts-refresh] refreshes, \\[beeper-accounts-menu] shows all keys.")
                  'face 'beeper-accounts-note)
            "\n")
    (goto-char (point-min))
    (if-let* ((match (and id (text-property-search-forward
                              'beeper-account id
                              (lambda (id account)
                                (and account (equal (beeper-account-id account) id)))))))
        (goto-char (prop-match-beginning match))
      (forward-line (1- line)))))

(defun beeper-accounts--redraw (&rest _)
  "Redraw the accounts buffer if there is one."
  (let ((buffer (get-buffer beeper-accounts--buffer-name)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (derived-mode-p 'beeper-accounts-mode)
          (let ((windows (get-buffer-window-list buffer nil t)))
            (beeper-accounts--render)
            (dolist (window windows)
              (set-window-point window (point)))))))))

(defun beeper-accounts--teardown ()
  "Stop listening to the store, on a kill or a change of mode."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-accounts--teardown t)
  (remove-hook 'beeper-store-accounts-hook #'beeper-accounts--redraw)
  (remove-hook 'beeper-connection-state-functions #'beeper-accounts--redraw))

(defun beeper-accounts-refresh ()
  "Fetch the accounts from the server now."
  (interactive)
  (beeper-accounts--require-connection "accounts not fetched")
  (beeper-store-refresh-accounts)
  (beeper-report 'refresh-accounts 'progress "Beeper: fetching accounts"))

(defun beeper-accounts-next (n)
  "Move to the next account line, or the Nth next."
  (interactive "p" beeper-accounts-mode)
  (dotimes (_ (abs n))
    (if-let* ((match (if (< n 0)
                         (progn (beginning-of-line)
                                (text-property-search-backward 'beeper-account))
                       (when (get-text-property (point) 'beeper-account)
                         (forward-line 1))
                       (text-property-search-forward 'beeper-account))))
        (goto-char (prop-match-beginning match))
      (user-error "No more accounts"))))

(defun beeper-accounts-previous (n)
  "Move to the previous account line, or the Nth previous."
  (interactive "p" beeper-accounts-mode)
  (beeper-accounts-next (- n)))

(transient-define-prefix beeper-accounts-menu ()
  "Commands of the Beeper accounts buffer."
  [["Account"
    ("a" "Add an account" beeper-accounts-add)
    ("l" "Log in again" beeper-accounts-reconnect)
    ("D" "Remove" beeper-accounts-remove)]
   ["Buffer"
    ("g" "Refresh" beeper-accounts-refresh)
    ("q" "Quit" quit-window)]])

(defvar-keymap beeper-accounts-mode-map
  :doc "Keymap for `beeper-accounts-mode'."
  :parent special-mode-map
  "+" #'beeper-accounts-add
  "a" #'beeper-accounts-add
  "l" #'beeper-accounts-reconnect
  "D" #'beeper-accounts-remove
  "g" #'beeper-accounts-refresh
  "n" #'beeper-accounts-next
  "p" #'beeper-accounts-previous
  "?" #'beeper-accounts-menu)

(define-derived-mode beeper-accounts-mode special-mode "Beeper Accounts"
  "Major mode for the list of Beeper network accounts.

\\{beeper-accounts-mode-map}"
  (setq buffer-undo-list t)
  (setq-local revert-buffer-function
              (lambda (&rest _) (beeper-accounts-refresh)))
  (add-hook 'beeper-store-accounts-hook #'beeper-accounts--redraw)
  (add-hook 'beeper-connection-state-functions #'beeper-accounts--redraw)
  (add-hook 'kill-buffer-hook #'beeper-accounts--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-accounts--teardown nil t))

;;;###autoload
(defun beeper-accounts ()
  "Show the network accounts and their state."
  (interactive)
  (let ((buffer (get-buffer-create beeper-accounts--buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'beeper-accounts-mode)
        (beeper-accounts-mode))
      (beeper-accounts--render))
    (when (beeper-store-ready-p)
      (beeper-store-refresh-accounts))
    (pop-to-buffer buffer)
    buffer))

;;;; Login state

(defvar-local beeper-accounts--title nil "What the login buffer is doing, in words.")
(defvar-local beeper-accounts--bridge-id nil "The bridge being logged in to.")
(defvar-local beeper-accounts--session nil "The login session alist.")
(defvar-local beeper-accounts--state nil
  "The login's state: `starting', `active', `complete', `failed' or `cancelled'.")
(defvar-local beeper-accounts--error nil "What went wrong, in words.")
(defvar-local beeper-accounts--note nil "A note to show instead of the step.")
(defvar-local beeper-accounts--asking nil "Non-nil while a question is being asked.")
(defvar-local beeper-accounts--pending nil
  "A function asking the next question, waiting for the user's RET.")
(defvar-local beeper-accounts--submitting nil
  "Non-nil while answers are on their way to the server.")

;;;; Adding, logging in again and removing

(defun beeper-accounts--bridge-names (bridges)
  "Return an alist of a unique name to each of BRIDGES.
Bridges sharing a display name are told apart by where they run."
  (let* ((display (lambda (b) (or (alist-get 'displayName b) (alist-get 'id b))))
         (counts (make-hash-table :test #'equal)))
    (dolist (b bridges) (cl-incf (gethash (funcall display b) counts 0)))
    (cl-mapcar
     #'cons
     (beeper-accounts--unique
      (mapcar (lambda (b)
                (let ((name (funcall display b))
                      (provider (alist-get 'provider b)))
                  (if (> (gethash name counts) 1)
                      (format "%s (%s)" name
                              (or (cdr (assoc provider beeper-accounts--providers))
                                  provider))
                    name)))
              bridges))
     bridges)))

(defun beeper-accounts--bridge-refusal (bridge)
  "Return why BRIDGE cannot add an account, or nil if it can."
  (let ((status (alist-get 'status bridge)))
    (unless (member status '(nil "available"))
      (or (alist-get 'statusText bridge)
          (cdr (assoc status beeper-accounts--bridge-states))
          status))))

(defun beeper-accounts--choose-flow (buffer bridge login-id)
  "In login BUFFER, choose a login flow of BRIDGE and start the session.
LOGIN-ID names the login to reconnect, if any.  With one flow, no
question is asked."
  (beeper-api-login-flows
   (alist-get 'id bridge)
   :then
   (beeper-accounts--for
    buffer nil
    (lambda (flows)
      (cond
       ((null flows)
        (beeper-accounts--login-finish
         'failed (format "%s offers no way to log in" (alist-get 'displayName bridge))
         'refused))
       ((null (cdr flows))
        (beeper-accounts--start-session buffer bridge (car flows) login-id))
       (t
        (beeper-accounts--prompt
         buffer
         (lambda ()
           (let* ((names (beeper-accounts--unique
                          (mapcar (lambda (f) (or (alist-get 'name f) (alist-get 'id f)))
                                  flows)))
                  (flow (beeper-accounts--complete
                         (format "Log in to %s with: " (alist-get 'displayName bridge))
                         (cl-mapcar #'cons names flows)
                         (cl-mapcar (lambda (name f) (cons name (alist-get 'description f)))
                                    names flows))))
             (beeper-accounts--start-session buffer bridge flow login-id))))))))
   :else (beeper-accounts--for buffer nil
                               (beeper-accounts--failed-start "fetch the ways to log in"))))

(defun beeper-accounts--choose-bridge (buffer bridges)
  "In login BUFFER, choose one of BRIDGES to add an account on."
  (let* ((names (beeper-accounts--bridge-names bridges))
         (bridge (beeper-accounts--complete
                  "Add an account on: " names
                  (delq nil (mapcar (lambda (cell)
                                      (let ((why (beeper-accounts--bridge-refusal
                                                  (cdr cell))))
                                        (and why (cons (car cell) why))))
                                    names))))
         (why (beeper-accounts--bridge-refusal bridge)))
    (with-current-buffer buffer
      (if why
          (progn
            (beeper-report 'add-account 'refused
                           (format "Beeper: cannot add an account on %s: %s"
                                   (alist-get 'displayName bridge) why))
            (beeper-accounts--login-finish-quietly
             'failed (format "cannot add an account on %s: %s"
                             (alist-get 'displayName bridge) why)))
        (setq beeper-accounts--title
              (format "Add a %s account" (alist-get 'displayName bridge)))
        (beeper-accounts--login-render)
        (beeper-accounts--choose-flow buffer bridge nil)))))

;;;###autoload
(defun beeper-accounts-add ()
  "Add a network account: choose the network, then log in to it."
  (interactive)
  (beeper-accounts--require-connection "no account added")
  (let ((buffer (beeper-accounts--login-buffer "Add an account")))
    (beeper-api-bridges
     :then (beeper-accounts--for
            buffer nil
            (lambda (bridges)
              (beeper-accounts--prompt
               buffer (lambda () (beeper-accounts--choose-bridge buffer bridges)))))
     :else (beeper-accounts--for buffer nil
                                 (beeper-accounts--failed-start "fetch the networks")))))

(defun beeper-accounts-reconnect (account)
  "Log in again to ACCOUNT, the account at point or one chosen."
  (interactive (list (beeper-accounts--read-account "Log in again to: ")))
  (beeper-accounts--require-connection "not logged in")
  (when (beeper-accounts--beeper-p account)
    (user-error "The Beeper account is signed in with M-x beeper-setup"))
  (unless (beeper-account-login-id account)
    (user-error "%s cannot log in again from here"
                (beeper-accounts--name account)))
  (beeper-accounts--choose-flow
   (beeper-accounts--login-buffer (format "Log in again to %s"
                                          (beeper-accounts--name account)))
   `((id . ,(beeper-account-bridge-id account))
     (displayName . ,(or (beeper-account-network account)
                         (beeper-account-bridge-id account))))
   (beeper-account-login-id account)))

(defun beeper-accounts--do-remove (account scope)
  "Remove ACCOUNT's login with SCOPE after asking."
  (let ((name (beeper-accounts--name account)))
    (if (not (yes-or-no-p (format "Remove %s from %s? " name
                                  (cdr (assoc scope beeper-accounts--scopes)))))
        (beeper-report 'remove-account 'cancelled
                       (format "Beeper: %s not removed" name)
                       :account account)
      (beeper-api-remove-bridge-login
       (beeper-account-bridge-id account) (beeper-account-login-id account) scope
       :then (lambda (_)
               (beeper-report 'remove-account 'done
                              (format "Beeper: removed %s" name)
                              :account account)
               (when (beeper-store-ready-p)
                 (beeper-store-refresh-accounts)))
       :else (beeper-report-on-error 'remove-account (format "remove %s" name)
                                     :account account)))))

(defun beeper-accounts-remove (account)
  "Remove ACCOUNT, the account at point or one chosen, after asking.
Where the server allows it, choose between removing it from this
device only and from all devices."
  (interactive (list (beeper-accounts--read-account "Remove account: ")))
  (beeper-accounts--require-connection "nothing removed")
  (when (beeper-accounts--beeper-p account)
    (user-error "The Beeper account itself cannot be removed here"))
  (unless (beeper-account-login-id account)
    (user-error "%s cannot be removed from here" (beeper-accounts--name account)))
  (let ((context (current-buffer))
        (key (substitute-command-keys "\\[beeper-accounts-remove]")))
    (beeper-api-bridge-login
     (beeper-account-bridge-id account) (beeper-account-login-id account)
     :then
     (lambda (login)
       (beeper-accounts--later
        context 'remove-account
        (format "not asking while you are elsewhere; %s removes %s"
                key (beeper-accounts--name account))
        (lambda ()
          (let ((scopes (cl-remove-if-not (lambda (s) (assoc s beeper-accounts--scopes))
                                          (alist-get 'removeScopes login))))
            (pcase scopes
              ('nil (beeper-report 'remove-account 'refused
                                   (format "Beeper: %s cannot be removed here"
                                           (beeper-accounts--name account))
                                   :account account))
              (`(,scope) (beeper-accounts--do-remove account scope))
              (_ (beeper-accounts--do-remove
                  account
                  (beeper-accounts--complete
                   (format "Remove %s from: " (beeper-accounts--name account))
                   (mapcar (lambda (s) (cons (cdr (assoc s beeper-accounts--scopes)) s))
                           scopes)))))))))
     :else (beeper-report-on-error 'remove-account "look up the account"
                                   :account account))))

  ;;;; The login session

(defun beeper-accounts--step ()
  "Return the login session's current step."
  (alist-get 'currentStep beeper-accounts--session))

(defun beeper-accounts--session-id ()
  "Return the login session's ID."
  (alist-get 'loginSessionID beeper-accounts--session))

(defconst beeper-accounts--qr-module-pixels 5
  "Width in pixels of a QR code module drawn as an image.")

(defun beeper-accounts--qr-insert (data)
  "Insert a QR code holding DATA, then a newline.
A unibyte DATA is taken as bytes; other strings are encoded as UTF-8.
A graphical frame shows an image, which scans more reliably than text."
  (let ((qr (qrencode data nil nil t)))
    (if (and (display-images-p) (image-type-available-p 'svg))
        (insert-image (svg-image (qrencode-as-svg qr beeper-accounts--qr-module-pixels))
                      "[QR code]")
      (insert (propertize (qrencode-format qr) 'face 'beeper-accounts-qr)))
    (unless (bolp) (insert "\n"))))

(defun beeper-accounts--copy-text ()
  "Return the text `w' copies in the login buffer, or nil."
  (let* ((step (beeper-accounts--step))
         (display (alist-get 'display step)))
    (and (equal (alist-get 'type step) "display_and_wait")
         (memq beeper-accounts--state '(active starting))
         (pcase (alist-get 'type display)
           ((or "qr" "code") (alist-get 'data display))
           ("emoji" (alist-get 'imageURL display))))))

(defun beeper-accounts--field-label (field)
  "Return FIELD's label."
  (or (alist-get 'label field) (alist-get 'placeholder field) (alist-get 'id field)))

(defun beeper-accounts--insert-step (step)
  "Insert what the current STEP asks of the user."
  (let ((display (alist-get 'display step))
        (keys (lambda (s) (substitute-command-keys
                           (concat "\\<beeper-accounts-login-mode-map>" s)))))
    (pcase (alist-get 'type step)
      ("user_input"
       (insert "Asked for: "
               (mapconcat (lambda (f)
                            (concat (beeper-accounts--field-label f)
                                    (if (eq (alist-get 'optional f) t) " (optional)" "")))
                          (alist-get 'fields step) ", ")
               ".\n"
               (mapconcat (lambda (f)
                            (let ((help (alist-get 'description f)))
                              (if (and (stringp help) (not (string-blank-p help)))
                                  (format "%s: %s\n"
                                          (beeper-accounts--field-label f)
                                          (string-trim help))
                                "")))
                          (alist-get 'fields step))
               (cond (beeper-accounts--submitting "Sending…")
                     (beeper-accounts--asking "Answer in the minibuffer.")
                     (t (funcall keys "\\[beeper-accounts-login-answer] answers, \
\\[beeper-accounts-login-cancel] cancels.")))
               "\n"))
      ("display_and_wait"
       (pcase (alist-get 'type display)
         ("qr"
          (beeper-accounts--qr-insert (alist-get 'data display))
          (insert "\nThe code's text: " (alist-get 'data display) "\n"))
         ("code" (insert "Code: " (alist-get 'data display) "\n"))
         ("emoji" (insert "Compare the emoji in this picture: "
                          (alist-get 'imageURL display) "\n")))
       (insert (funcall keys (if (beeper-accounts--copy-text)
                                 "\\[beeper-accounts-login-copy] copies it.  "
                               ""))
               "Waiting for the network.  "
               (funcall keys "\\[beeper-accounts-login-cancel] cancels.")
               "\n")))))

(defun beeper-accounts--login-render ()
  "Redraw the login buffer."
  (let ((inhibit-read-only t)
        (step (beeper-accounts--step)))
    (erase-buffer)
    (insert (propertize beeper-accounts--title 'face 'beeper-accounts-title) "\n\n")
    (let ((instructions (alist-get 'instructions step)))
      (when (and instructions (not (string-empty-p instructions)))
        (insert instructions "\n\n")))
    (pcase beeper-accounts--state
      ('starting
       (insert (if beeper-accounts--pending
                   (substitute-command-keys
                    "\\<beeper-accounts-login-mode-map>\
\\[beeper-accounts-login-answer] chooses, \\[beeper-accounts-login-cancel] cancels.")
                 "Starting.")
               "\n"))
      ('complete
       (let* ((json (or (alist-get 'account beeper-accounts--session)
                        (alist-get 'account step)))
              (account (and json (beeper-api--account json))))
         (insert (if account
                     (format "Logged in: %s.\n" (beeper-accounts--name account))
                   "Logged in.\n"))))
      ('failed (insert "The login failed: " (or beeper-accounts--error "no reason given")
                       ".\n"))
      ('cancelled (insert (or beeper-accounts--note "The login was cancelled.") "\n"))
      (_ (when beeper-accounts--error
           (insert beeper-accounts--error "\n\n"))
         (beeper-accounts--insert-step step)))
    (goto-char (point-min))))

(defun beeper-accounts--login-active-p ()
  "Return non-nil if the login buffer's session may still go on."
  (memq beeper-accounts--state '(starting active)))

(defun beeper-accounts--for (buffer session-id fn)
  "Return a callback running FN in BUFFER if it still drives SESSION-ID.
A nil SESSION-ID matches the session being created."
  (lambda (arg)
    (when (and (buffer-live-p buffer)
               (with-current-buffer buffer
                 (and (beeper-accounts--login-active-p)
                      (equal session-id (beeper-accounts--session-id)))))
      (with-current-buffer buffer
        (funcall fn arg)))))

(defun beeper-accounts--cancel-session (bridge-id session-id)
  "Ask the server to cancel SESSION-ID on BRIDGE-ID."
  (beeper-api-cancel-login-session bridge-id session-id
                                   :else #'ignore))

(defun beeper-accounts--login-finish-quietly (state &optional error)
  "End the login in STATE, a symbol, with ERROR in words, reporting nothing."
  (setq beeper-accounts--state state
        beeper-accounts--error error
        beeper-accounts--pending nil
        beeper-accounts--submitting nil)
  (beeper-accounts--login-render))

(defun beeper-accounts--login-finish (state &optional error status)
  "End the login in STATE, a symbol, with ERROR in words, and report it.
STATUS is the report's, as for `beeper-report': by default `done' when
STATE is `complete', else STATE itself."
  (beeper-accounts--login-finish-quietly state error)
  (beeper-report 'login (or status (if (eq state 'complete) 'done state))
                 (pcase state
                   ('complete "Beeper: logged in")
                   ('failed (format "Beeper: the login failed: %s"
                                    (or error "no reason given")))
                   (_ (concat "Beeper: " (or beeper-accounts--note
                                             "the login was cancelled"))))))

(defun beeper-accounts--failed (what)
  "Return an error callback that ends the login saying WHAT failed.
The session is cancelled on the server."
  (lambda (err)
    (beeper-accounts--cancel-session beeper-accounts--bridge-id
                                     (beeper-accounts--session-id))
    (beeper-accounts--login-finish
     'failed (format "%s: %s" what (beeper-api-error-string err)))))

(defun beeper-accounts--report-step (step old-step)
  "Report STEP as the login's progress, unless it is OLD-STEP again."
  (unless (equal step old-step)
    (beeper-report 'login 'progress nil :step step)))

(defun beeper-accounts--arrived (session)
  "Show SESSION, the server's latest word, and take the next step."
  (let ((old-step (beeper-accounts--step)))
    (setq beeper-accounts--session session
          beeper-accounts--state 'active
          beeper-accounts--error nil)
    (let* ((step (beeper-accounts--step))
           (type (alist-get 'type step))
           (status (alist-get 'status session)))
      (cond
       ((or (equal status "complete") (equal type "complete"))
        (beeper-accounts--login-finish 'complete)
        (when (beeper-store-ready-p)
          (beeper-store-refresh-accounts)))
       ((equal status "cancelled")
        (beeper-accounts--login-finish 'cancelled))
       ((or (equal status "failed") (null step))
        (beeper-accounts--login-finish
         'failed (alist-get 'message (alist-get 'error session))))
       ((equal type "cookies")
        (beeper-accounts--cancel-session beeper-accounts--bridge-id
                                         (beeper-accounts--session-id))
        (setq beeper-accounts--note
              "This network signs in with website cookies, which beeper.el cannot do yet: \
add it with the Beeper CLI: beeper accounts add")
        (beeper-accounts--login-finish 'cancelled nil 'refused))
       ((equal type "user_input")
        (beeper-accounts--login-render)
        (beeper-accounts--report-step step old-step)
        (beeper-accounts--prompt (current-buffer) #'beeper-accounts--ask))
       ((equal type "display_and_wait")
        (beeper-accounts--login-render)
        (beeper-accounts--report-step step old-step)
        ;; A bridge that answers at once with the same step would make
        ;; this a busy loop; such answers are spaced out.
        (if (equal step old-step)
            (run-at-time beeper-accounts--rewait-delay nil
                         (beeper-accounts--for (current-buffer) (beeper-accounts--session-id)
                                               (lambda (_) (beeper-accounts--wait)))
                         nil)
          (beeper-accounts--wait)))
       (t
        (beeper-accounts--cancel-session beeper-accounts--bridge-id
                                         (beeper-accounts--session-id))
        (beeper-accounts--login-finish
         'failed (format "the network asked for something unknown (%s)" type)))))))

(defun beeper-accounts--wait ()
  "Submit the current display step, to be answered with the next one."
  (let ((step (beeper-accounts--step))
        (buffer (current-buffer))
        (id (beeper-accounts--session-id)))
    (beeper-api-submit-login-step
     beeper-accounts--bridge-id id (alist-get 'stepID step) "display_and_wait"
     :timeout beeper-accounts--wait-timeout
     :then (beeper-accounts--for buffer id #'beeper-accounts--arrived)
     :else (beeper-accounts--for buffer id
                                 (beeper-accounts--failed "waiting failed")))))

(defun beeper-accounts--length-problem (field value)
  "Return what is wrong with the length of VALUE for FIELD, or nil."
  (let ((min (alist-get 'minLength field))
        (max (alist-get 'maxLength field))
        (n (length value)))
    (unless (natnump min) (setq min nil))
    (unless (natnump max) (setq max nil))
    (when (or (and min (< n min)) (and max (> n max)))
      (cond ((and min max (= min max)) (format "Must be %d characters" min))
            ((and min max) (format "Must be %d to %d characters" min max))
            (min (format "Must be at least %d characters" min))
            (t (format "Must be at most %d characters" max))))))

(defun beeper-accounts--read-field (field)
  "Read FIELD's value in the minibuffer; return nil if left empty.
Fields of type password and token are read without echoing them, and
one with options by completion among them.  A value is asked for again
while a required one is empty or its length is not allowed; its format
is left to the network to check."
  (let* ((label (beeper-accounts--field-label field))
         (initial (alist-get 'initialValue field))
         (placeholder (alist-get 'placeholder field))
         (optional (eq (alist-get 'optional field) t))
         (options (cl-remove-if-not #'stringp (alist-get 'options field)))
         (secret (member (alist-get 'type field) '("password" "token")))
         ;; Codes are short-lived: nothing is gained by keeping them.
         (history (and (string-match-p "code" (or (alist-get 'type field) "")) t))
         (prompt (format "%s%s: " label
                         (cond (optional " (optional)")
                               ((and placeholder (not (equal placeholder label))
                                     (not secret))
                                (format " (e.g. %s)" placeholder))
                               (t ""))))
         (again "")
         value)
    (while (progn
             (setq value (cond (options
                                (completing-read (concat again prompt) options
                                                 nil t nil nil initial))
                               (secret
                                (read-passwd (concat again prompt) nil initial))
                               (t (read-string (concat again prompt) initial
                                               history))))
             (setq again
                   (if (string-empty-p value)
                       (and (not optional) (format "%s is required.  " label))
                     (let ((problem (beeper-accounts--length-problem
                                     field value)))
                       (and problem (concat problem ".  ")))))))
    (unless (string-empty-p value) value)))

(defun beeper-accounts--resume-hint ()
  "Return how to answer the login's question later."
  (substitute-command-keys
   "\\<beeper-accounts-login-mode-map>Beeper: \
\\[beeper-accounts-login-answer] in *Beeper login* answers, \
\\[beeper-accounts-login-cancel] cancels"))

(defun beeper-accounts--waiting ()
  "Report that the login's question waits, and how to answer it."
  (beeper-report 'login 'progress (beeper-accounts--resume-hint)))

(defun beeper-accounts--prompt (buffer fn)
  "Have login BUFFER ask the user a question with FN.
FN runs in BUFFER from a timer if the user is looking at BUFFER, and
otherwise waits for RET there."
  (with-current-buffer buffer
    (setq beeper-accounts--pending fn)
    (beeper-accounts--login-render))
  (run-at-time 0 nil
               (lambda ()
                 (when (and (buffer-live-p buffer)
                            (eq (buffer-local-value 'beeper-accounts--pending buffer) fn))
                   (if (beeper-accounts--may-prompt-p buffer)
                       (beeper-accounts--run-pending buffer)
                     (beeper-accounts--waiting))))))

(defun beeper-accounts--run-pending (buffer)
  "Ask login BUFFER's pending question.
Quitting it, or an error, leaves it pending for RET."
  (with-current-buffer buffer
    (let ((fn beeper-accounts--pending)
          (done nil))
      (when (and fn (beeper-accounts--login-active-p)
                 (not beeper-accounts--asking)
                 (not beeper-accounts--submitting))
        (setq beeper-accounts--pending nil
              beeper-accounts--asking t)
        (beeper-accounts--login-render)
        (unwind-protect
            (condition-case err
                (progn (funcall fn) (setq done t))
              (quit (beeper-accounts--waiting))
              (error (beeper-report 'login 'failed
                                    (format "Beeper: %s" (error-message-string err)))))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (setq beeper-accounts--asking nil)
              (unless (or done beeper-accounts--pending
                          (not (beeper-accounts--login-active-p)))
                (setq beeper-accounts--pending fn))
              (beeper-accounts--login-render))))))))

(defun beeper-accounts--ask ()
  "Ask for the fields of the current step and submit them."
  (let* ((buffer (current-buffer))
         (step (beeper-accounts--step))
         (fields (delq nil (mapcar (lambda (f)
                                     (let ((value (beeper-accounts--read-field f)))
                                       (and value (cons (alist-get 'id f) value))))
                                   (alist-get 'fields step)))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (beeper-accounts--submit step fields)))))

(defun beeper-accounts--submit (step fields)
  "Send FIELDS as the answer to STEP of the current login."
  (let ((buffer (current-buffer))
        (id (beeper-accounts--session-id)))
    (setq beeper-accounts--submitting t)
    (beeper-accounts--login-render)
    (beeper-api-submit-login-step
     beeper-accounts--bridge-id id (alist-get 'stepID step) "user_input"
     :fields fields
     :then (beeper-accounts--for buffer id
                                 (lambda (session)
                                   (setq beeper-accounts--submitting nil)
                                   (beeper-accounts--arrived session)))
     :else (beeper-accounts--for
            buffer id
            (lambda (err)
              (setq beeper-accounts--submitting nil
                    beeper-accounts--error
                    (format "The network did not accept that: %s"
                            (beeper-api-error-string err)))
              (beeper-accounts--prompt buffer #'beeper-accounts--retry))))))

(defun beeper-accounts--retry ()
  "Ask whether to answer the current step again; cancel the login if not."
  (if (y-or-n-p (format "%s  Try again? " beeper-accounts--error))
      (beeper-accounts--ask)
    (kill-buffer (current-buffer))
    (beeper-report 'login 'cancelled "Beeper: login cancelled")))

(defun beeper-accounts--login-cleanup ()
  "Cancel a login session still going on, and delete the QR code image.
Return the process of the cancel request, or nil."
  (prog1 (and (beeper-accounts--login-active-p) (beeper-accounts--session-id)
              (beeper-accounts--cancel-session beeper-accounts--bridge-id
                                               (beeper-accounts--session-id)))
    (setq beeper-accounts--state 'cancelled
          beeper-accounts--pending nil)))

(defun beeper-accounts--login-teardown ()
  "Cancel the login and delete its image, on a kill or a change of mode."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-accounts--login-teardown t)
  (beeper-accounts--login-cleanup))

(defun beeper-accounts--on-kill-emacs ()
  "Clean up the login buffer as Emacs exits.
The cancel request gets at most `beeper-accounts--exit-wait' seconds,
so that exiting stays quick."
  (let ((buffer (get-buffer beeper-accounts--login-buffer-name)))
    (when (and buffer (eq (buffer-local-value 'major-mode buffer)
                          'beeper-accounts-login-mode))
      (let ((proc (with-current-buffer buffer (beeper-accounts--login-cleanup)))
            (end (+ (float-time) beeper-accounts--exit-wait)))
        (while (and (processp proc) (process-live-p proc) (< (float-time) end))
          (accept-process-output proc 0.05 nil t))))))

(add-hook 'kill-emacs-hook #'beeper-accounts--on-kill-emacs)

(defun beeper-accounts-login-answer ()
  "Answer the login's current question."
  (interactive nil beeper-accounts-login-mode)
  (cond (beeper-accounts--submitting
         (user-error "Sending the answers; wait for the network"))
        (beeper-accounts--asking (user-error "Already asking"))
        ((not (and beeper-accounts--pending (beeper-accounts--login-active-p)))
         (user-error "Nothing to answer now"))
        (t (beeper-accounts--run-pending (current-buffer)))))

(defun beeper-accounts-login-copy ()
  "Copy the text of the QR code or the code shown."
  (interactive nil beeper-accounts-login-mode)
  (let ((text (or (beeper-accounts--copy-text) (user-error "Nothing to copy"))))
    (kill-new text)
    (beeper-report 'copy 'done "Copied" :what 'login-code)))

(defun beeper-accounts-login-cancel ()
  "Cancel the login and kill its buffer."
  (interactive nil beeper-accounts-login-mode)
  (let ((active (beeper-accounts--login-active-p)))
    (kill-buffer (current-buffer))
    (when active (beeper-report 'login 'cancelled "Beeper: login cancelled"))))

(defvar-keymap beeper-accounts-login-mode-map
  :doc "Keymap for `beeper-accounts-login-mode'."
  :parent special-mode-map
  "RET" #'beeper-accounts-login-answer
  "w" #'beeper-accounts-login-copy
  "C-c C-k" #'beeper-accounts-login-cancel)

(define-derived-mode beeper-accounts-login-mode special-mode "Beeper Login"
  "Major mode for logging in to a network account.
Killing the buffer cancels a login still going on.

\\{beeper-accounts-login-mode-map}"
  (setq buffer-undo-list t)
  (setq-local line-spacing nil)
  (add-hook 'kill-buffer-hook #'beeper-accounts--login-teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-accounts--login-teardown nil t))

(defun beeper-accounts--login-buffer (title)
  "Return a new login buffer saying TITLE, shown.
An earlier login still going on is cancelled after asking."
  (when-let* ((old (get-buffer beeper-accounts--login-buffer-name)))
    (when (and (eq (buffer-local-value 'major-mode old) 'beeper-accounts-login-mode)
               (with-current-buffer old (beeper-accounts--login-active-p))
               (not (yes-or-no-p "Cancel the login in progress? ")))
      (user-error "The login in progress goes on"))
    (kill-buffer old))
  (let ((buffer (get-buffer-create beeper-accounts--login-buffer-name)))
    (with-current-buffer buffer
      (beeper-accounts-login-mode)
      (setq beeper-accounts--title title
            beeper-accounts--state 'starting)
      (beeper-accounts--login-render))
    (pop-to-buffer buffer)
    buffer))

(defun beeper-accounts--failed-start (what)
  "Return an error callback ending a login that could not WHAT."
  (lambda (err)
    (beeper-accounts--login-finish
     'failed (format "could not %s: %s" what (beeper-api-error-string err)))))

(defun beeper-accounts--start-session (buffer bridge flow login-id)
  "Start the login session of BUFFER on BRIDGE with FLOW.
LOGIN-ID names the login to reconnect, if any."
  (let ((bridge-id (alist-get 'id bridge)))
    (with-current-buffer buffer
      (when (alist-get 'name flow)
        (setq beeper-accounts--title (format "%s (%s)" beeper-accounts--title
                                             (alist-get 'name flow))))
      (setq beeper-accounts--bridge-id bridge-id)
      (beeper-accounts--login-render))
    (beeper-api-create-login-session
     bridge-id :flow-id (alist-get 'id flow) :login-id login-id
     :then (lambda (session)
             (if (and (buffer-live-p buffer)
                      (eq (buffer-local-value 'beeper-accounts--state buffer)
                          'starting))
                 (with-current-buffer buffer
                   (beeper-accounts--arrived session))
               ;; The buffer went away while the session was created.
               (beeper-accounts--cancel-session
                bridge-id (alist-get 'loginSessionID session))))
     :else (beeper-accounts--for buffer nil
                                 (beeper-accounts--failed-start "start")))))

(provide 'beeper-accounts)

;;; beeper-accounts.el ends here
