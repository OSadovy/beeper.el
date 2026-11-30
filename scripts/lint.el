;;; lint.el --- Run package-lint with beeper.el as the main file  -*- lexical-binding: t; -*-

;;; Commentary:

;; Usage: emacs --batch -l scripts/init.el -l scripts/lint.el FILE...

;;; Code:

(require 'package-lint)
(setq package-lint-main-file "beeper.el")
(package-lint-batch-and-exit)

;;; lint.el ends here
