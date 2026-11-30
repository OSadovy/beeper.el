;;; init.el --- Load path for building and testing  -*- lexical-binding: t; -*-

;;; Commentary:

;; Makes the packages in .deps/elpa available without touching the
;; user's own package directory.

;;; Code:

(require 'package)
(setq package-user-dir
      (expand-file-name ".deps/elpa"
                        (file-name-directory
                         (directory-file-name
                          (file-name-directory (or load-file-name buffer-file-name))))))
(setq load-prefer-newer t)
(package-initialize)

;;; init.el ends here
