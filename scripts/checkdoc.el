;;; checkdoc.el --- Run checkdoc over files, failing on warnings  -*- lexical-binding: t; -*-

;;; Commentary:

;; Usage: emacs --batch -l scripts/checkdoc.el FILE...

;;; Code:

(require 'checkdoc)

(let ((failed nil))
  (dolist (file command-line-args-left)
    (with-current-buffer (find-file-noselect file)
      (let ((checkdoc-diagnostic-buffer "*beeper-checkdoc*")
            (checkdoc-arguments-in-order-flag nil))
        (when (get-buffer checkdoc-diagnostic-buffer)
          (kill-buffer checkdoc-diagnostic-buffer))
        (checkdoc-current-buffer t)
        (let ((out (with-current-buffer (get-buffer-create checkdoc-diagnostic-buffer)
                     (buffer-string))))
          (when (string-match-p ":[0-9]+: " out)
            (setq failed t)
            (princ out))))))
  (setq command-line-args-left nil)
  (kill-emacs (if failed 1 0)))

;;; checkdoc.el ends here
