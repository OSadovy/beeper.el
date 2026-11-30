;;; beeper-gui-profile.el --- The Emacs the graphical tests drive  -*- lexical-binding: t; -*-

;;; Commentary:

;; Loaded by `emacs -Q' on the hidden X display that test/gui/gui.sh
;; starts.  The setup is a typical one where it matters to beeper.el:
;; the default theme, no menu or tool bar, no blinking cursor, a frame
;; that fills the screen, and vertico, orderless and marginalia from
;; .deps.  gui.sh gives it 144 DPI.  Its own `user-emacs-directory' is
;; in the run's directory, so nothing outside it is written.
;;
;; Environment:
;;   BEEPER_GUI_TMP   the run's directory, for the server socket
;;   BEEPER_GUI_MODE  "fake": a patched fake server in this Emacs;
;;                    "live": the default profile's server, with every
;;                    write refused, nothing marked read, and no typing
;;                    or drafts sent;
;;                    "dummy": the default profile's server, with writes
;;                    let through only to Beeper's test network,
;;                    local-dummy (see `beeper-gui-dummy-write-p');
;;                    "harness": the harness server this Emacs runs
;;                    beside (BEEPER_HARNESS_URL and _TOKEN), the real
;;                    server offline on made-up data, with every write
;;                    let through and test/beeper-harness.el's
;;                    injectors pointed at it.

;;; Code:

(defvar native-comp-jit-compilation)
(defvar native-comp-enable-subr-trampolines)
(declare-function clear-image-cache "image.c" (&optional filter animation-cache))

(setq native-comp-jit-compilation nil
      native-comp-enable-subr-trampolines nil
      load-prefer-newer t)

(defvar beeper-gui-tmp (file-name-as-directory (getenv "BEEPER_GUI_TMP")))
(defvar beeper-gui-mode (getenv "BEEPER_GUI_MODE"))
(defvar beeper-gui-root
  (expand-file-name "../../" (file-name-directory (or load-file-name buffer-file-name))))

(setq user-emacs-directory (expand-file-name "emacs.d/" beeper-gui-tmp))
(make-directory user-emacs-directory t)

;;;; Packages

(require 'package)
(setq package-user-dir (expand-file-name ".deps/elpa" beeper-gui-root))
(package-initialize)
(dolist (dir '("" "test" "test/gui"))
  (add-to-list 'load-path (expand-file-name dir beeper-gui-root)))

;;;; A typical setup

(setq inhibit-startup-screen t)
(tool-bar-mode -1)
(menu-bar-mode -1)
;; A blinking cursor is missing from screenshots taken while it is off.
(blink-cursor-mode -1)
(require 'vertico)
(vertico-mode 1)
(require 'marginalia)
(marginalia-mode 1)
(require 'orderless)
(setq completion-styles '(orderless basic)
      completion-category-defaults nil
      completion-category-overrides '((file (styles basic partial-completion))))

;; No window manager runs, so "maximized" means nothing; the frame is
;; sized to the screen instead.
(set-frame-position nil 0 0)
(set-frame-size nil (display-pixel-width) (display-pixel-height) t)

;;;; What the driver asks about

(require 'beeper-gui-measure)

(defvar beeper-gui-errors nil
  "Errors signalled by commands, newest first, as strings.")

(setq command-error-function
      (lambda (data context caller)
        (push (format "%s%s" (if context (concat context " ") "")
                      (error-message-string data))
              beeper-gui-errors)
        (command-error-default-function data context caller)))

(defun beeper-gui-quiet-p (seconds)
  "Return non-nil if Emacs has been idle for SECONDS with no input waiting.
Idle timers due sooner, such as beeper.el's redraws, have run by then."
  (let ((idle (current-idle-time)))
    (and idle (>= (float-time idle) seconds) (not (input-pending-p)))))

;;;; The server under test

;; Beeper as a package manager installs it: its autoloads, generated
;; from its cookies, and nothing loaded until used.  A command a user
;; may call before Beeper is loaded is then tested as one.
(let ((file (expand-file-name "beeper-autoloads.el"
                              (make-temp-file "beeper-gui-autoloads" t))))
  (loaddefs-generate beeper-gui-root file
                     (mapcar (lambda (name) (expand-file-name name beeper-gui-root))
                             '("beeper-autoloads.el" "beeper-pkg.el")))
  (load file nil t))

(defvar beeper-gui-writes nil
  "Writes attempted in a live run, as (METHOD PATH).
The POSTs that only read, in `beeper-api--read-only-posts', are not
writes.")

;;;; Dummy mode

(defvar beeper-gui-dummy-writes nil
  "Writes in a dummy run, newest first, as (VERDICT METHOD PATH).
VERDICT is `allowed' or `refused'.")

(defconst beeper-gui--dummy-rx
  (rx (or "local-dummy.localhost"         ; its rooms
          "/bridges/local-dummy"          ; its sign-in
          "local-dummy_"))                ; its accounts
  "Matches a decoded path that names Beeper's test network.")

(defun beeper-gui-dummy-write-p (method path body)
  "Return non-nil if a dummy run may send METHOD to PATH with BODY.
Reads always may.  Writes may go to the test network's rooms, sign-in
and accounts, to uploads, and to starting a chat on its account;
nothing else, so a real chat is never written to."
  (let ((decoded (url-unhex-string path)))
    (or (eq method 'get)
        (member path beeper-api--read-only-posts)
        (string-match-p beeper-gui--dummy-rx decoded)
        (string-prefix-p "/v1/assets/upload" path)
        (and (equal path "/v1/chats/start")
             (string-prefix-p "local-dummy_"
                              (format "%s" (alist-get 'accountID body)))))))

(defun beeper-gui--dummy-guard (fn method path &rest args)
  "Call FN with METHOD, PATH and ARGS, refusing writes outside local-dummy.
A refused write goes the way every write does under
`beeper-api--inhibit-writes'."
  (let ((ok (beeper-gui-dummy-write-p method path (plist-get args :body))))
    (unless (eq method 'get)
      (push (list (if ok 'allowed 'refused) method path) beeper-gui-dummy-writes)
      (unless ok (push (list method path) beeper-gui-writes)))
    (let ((beeper-api--inhibit-writes (not ok)))
      (apply fn method path args))))

(defun beeper-gui--start-fake ()
  "Start a patched fake server and point the default profile at it."
  (beeper-fake-start :patched t)
  (setq beeper-profiles `(("fake" :url ,(beeper-fake-url)
                           :token ,beeper-fake-token :server-command nil))
        beeper-profile "fake"))

(defun beeper-gui-reset ()
  "Return to a fresh start: no Beeper buffers, themes or extra windows.
In a fake run the fake server starts again from its world file."
  (mapc #'disable-theme custom-enabled-themes)
  ;; Before the first scenario only Beeper's autoloads are loaded.
  (when (and (equal beeper-gui-mode "fake") (featurep 'beeper-store))
    (beeper-store-disconnect))
  (let ((kill-buffer-query-functions nil))
    (dolist (buffer (buffer-list))
      (when (string-prefix-p "*Beeper" (buffer-name buffer))
        (kill-buffer buffer))))
  (when (equal beeper-gui-mode "fake")
    ;; The fake deletes its media when it stops, so pictures it served
    ;; are forgotten and fetched again.
    (beeper-fake-stop)
    (dolist (table '(beeper-image--files beeper-image--objects))
      (when (boundp table) (clrhash (symbol-value table))))
    (clear-image-cache t)
    (beeper-gui--start-fake))
  (delete-other-windows)
  (switch-to-buffer "*scratch*")
  (setq beeper-gui-errors nil)
  t)

(pcase beeper-gui-mode
  ("fake"
   (require 'beeper-fake)
   (beeper-gui--start-fake))
  ("live"
   (setq beeper-api--inhibit-writes t
         beeper-chat-auto-mark-read nil
         beeper-input-send-typing nil
         beeper-input-save-draft nil
         beeper-api-log-function
         (lambda (method path)
           (unless (or (eq method 'get) (member path beeper-api--read-only-posts))
             (push (list method path) beeper-gui-writes)))))
  ("dummy"
   (advice-add 'beeper-api-request :around #'beeper-gui--dummy-guard))
  ("harness"
   (require 'beeper-harness)
   (setq beeper-harness-url (getenv "BEEPER_HARNESS_URL")
         beeper-harness-token (getenv "BEEPER_HARNESS_TOKEN")
         beeper-harness-data (getenv "BEEPER_HARNESS_DATA")
         beeper-profiles `(("harness" :url ,beeper-harness-url
                            :token ,beeper-harness-token :server-command nil))
         beeper-profile "harness"))
  (_ (error "BEEPER_GUI_MODE must be fake, live, dummy or harness")))

;;;; Control

(require 'server)
(setq server-socket-dir (expand-file-name "sock" beeper-gui-tmp)
      server-name "beeper-gui")
(server-start)

(provide 'beeper-gui-profile)

;;; beeper-gui-profile.el ends here
