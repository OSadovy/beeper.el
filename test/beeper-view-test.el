;;; beeper-view-test.el --- Tests for beeper-view  -*- lexical-binding: t; -*-

;;; Commentary:

;; Keeping positions across a redraw that erases a buffer and draws
;; its lines again in another order.  Each line is a word, and a
;; position is found again by its word and column.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-view)

(defun beeper-view-test--draw (words)
  "Erase the current buffer and insert WORDS, one per line."
  (erase-buffer)
  (dolist (word words)
    (insert word "\n")))

(defun beeper-view-test--anchor (pos)
  "Return the word of the line at POS and the column of POS."
  (save-excursion
    (goto-char pos)
    (cons (buffer-substring-no-properties (line-beginning-position)
                                          (line-end-position))
          (current-column))))

(defun beeper-view-test--position (anchor)
  "Return where ANCHOR's word is, at its column, or nil if it is gone."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward (concat "^" (regexp-quote (car anchor)) "$") nil t)
      (move-to-column (cdr anchor))
      (point))))

(defmacro beeper-view-test--in-window (&rest body)
  "Run BODY in a fresh buffer shown in the selected window, alone."
  (declare (indent 0) (debug t))
  ;; Not a name starting with a space: windows remember no such buffer.
  `(let ((buffer (generate-new-buffer "*beeper-view-test*")))
     (save-window-excursion
       (unwind-protect
           (progn (delete-other-windows)
                  (switch-to-buffer buffer)
                  ,@body)
         (kill-buffer buffer)))))

(ert-deftest beeper-view-test-keeps-everything ()
  "Point, the window's point and start, the mark and the mark ring follow their lines."
  (beeper-view-test--in-window
    (beeper-view-test--draw '("alpha" "bravo" "charlie" "delta" "echo"))
    (goto-char (point-min))
    (forward-line 1)
    (push-mark (+ (point) 2) t)            ; bravo, column 2: the ring
    (forward-line 2)
    (push-mark (+ (point) 1) t)            ; delta, column 1: the mark
    (forward-line -1)
    (forward-char 3)                       ; charlie, column 3
    (set-window-start (selected-window) (line-beginning-position 0)) ; bravo
    (let ((saved (beeper-view-save-positions #'beeper-view-test--anchor)))
      (beeper-view-test--draw '("echo" "delta" "charlie" "bravo" "alpha"))
      (beeper-view-restore-positions saved #'beeper-view-test--position))
    (should (equal (beeper-view-test--anchor (point)) '("charlie" . 3)))
    (should (equal (beeper-view-test--anchor (window-point)) '("charlie" . 3)))
    (should (equal (beeper-view-test--anchor (window-start)) '("bravo" . 0)))
    (should (equal (beeper-view-test--anchor (mark t)) '("delta" . 1)))
    (should (equal (beeper-view-test--anchor (marker-position (car mark-ring)))
                   '("bravo" . 2)))))

(ert-deftest beeper-view-test-keep-starts ()
  "With KEEP-STARTS, the window's start stays where the redraw left it."
  (beeper-view-test--in-window
    (beeper-view-test--draw '("alpha" "bravo" "charlie"))
    (goto-char (point-min))
    (forward-line 1)
    (set-window-start (selected-window) (point))
    (let ((saved (beeper-view-save-positions #'beeper-view-test--anchor)))
      ;; Only charlie's line is drawn again.
      (goto-char (point-max))
      (forward-line -1)
      (delete-region (point) (point-max))
      (insert "charlie\n")
      (beeper-view-restore-positions saved #'beeper-view-test--position t))
    (should (equal (beeper-view-test--anchor (window-start)) '("bravo" . 0)))
    (should (equal (beeper-view-test--anchor (point)) '("bravo" . 0)))))

(ert-deftest beeper-view-test-gone-and-other-windows ()
  "A position whose line is gone stays where the redraw left it.
The markers a window keeps of the buffer while showing another follow
their lines."
  (beeper-view-test--in-window
    (beeper-view-test--draw '("alpha" "bravo" "charlie"))
    (goto-char (point-min))
    (forward-line 2)
    (forward-char 2)                       ; charlie, column 2
    (let ((buffer (current-buffer))
          (other (get-buffer-create "*beeper-view-test-other*")))
      (unwind-protect
          (progn
            ;; The window remembers this buffer at charlie.
            (switch-to-buffer other)
            (with-current-buffer buffer
              (goto-char (point-min))       ; bravo is gone below
              (forward-line 1)
              (let ((saved (beeper-view-save-positions
                            #'beeper-view-test--anchor)))
                (beeper-view-test--draw '("charlie" "alpha"))
                (beeper-view-restore-positions saved
                                               #'beeper-view-test--position)
                (should (= (point) (point-max)))))
            (switch-to-buffer buffer)
            (should (equal (beeper-view-test--anchor (point)) '("charlie" . 2))))
        (kill-buffer other)))))

(provide 'beeper-view-test)

;;; beeper-view-test.el ends here
