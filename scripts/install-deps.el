;;; install-deps.el --- Install development dependencies  -*- lexical-binding: t; -*-

;;; Commentary:

;; Installs the packages beeper.el needs for building and testing into
;; .deps/elpa inside the project, leaving the user's own package
;; directory alone.

;;; Code:

(require 'package)
(setq package-user-dir (expand-file-name ".deps/elpa" default-directory))
(setq package-archives '(("gnu" . "https://elpa.gnu.org/packages/")
                         ("nongnu" . "https://elpa.nongnu.org/nongnu/")
                         ("melpa" . "https://melpa.org/packages/")))
;; MELPA's date versions would otherwise win over GNU ELPA's release.
(setq package-pinned-packages '((qrencode . "gnu")
                                (transient . "gnu")
                                (visual-fill-column . "nongnu")))
(package-initialize)
(package-refresh-contents)
;; vertico, orderless and marginalia are for the graphical tests.
(dolist (p '(plz websocket qrencode visual-fill-column package-lint
             vertico orderless marginalia))
  (unless (package-installed-p p)
    (package-install p)))
;; Emacs 29's own transient is older than beeper.el needs.
(unless (package-installed-p 'transient '(0 7))
  (let ((package-install-upgrade-built-in t))
    (package-install 'transient)))

;;; install-deps.el ends here
