;;; beeper-view.el --- The width drawn for, and positions kept across a redraw  -*- lexical-binding: t; -*-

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

;; The chat list, chat buffers and search results draw what the store
;; holds, and redraw it as it changes.  Redrawing deletes text and
;; inserts it again, which leaves every position in it at the start
;; of the change: point, each window's point and start, the mark and
;; the mark ring, and the markers windows keep of the buffer while
;; showing another, which `switch-to-buffer' and `quit-window' go back
;; to.
;;
;; `beeper-view-save-positions' describes each of them, and
;; `beeper-view-restore-positions' puts each back after the redraw.
;; What a position is, so that it can be found again, is the buffer's
;; to say: a chat line, a message's part, a search result.
;;
;; Lines are cut to `beeper-view-width', the width the buffer is drawn
;; for.  Drawing reads only that: it never measures a window, so a
;; buffer in no window, or one drawn from a timer, draws the same way.
;; As in telega, a buffer starts at a user option's fixed width.
;; While auto fill is on, the width is that of the narrowest window
;; showing the buffer, taken when a window comes to show it or changes
;; size, or its text is scaled, and kept while it is in none; while it
;; is off, it is the option's.  The
;; chat list and search results follow `beeper-root-auto-fill-mode'
;; and `beeper-root-fill-column', each chat its own
;; `beeper-chat-auto-fill-mode' and `beeper-chat-fill-column'.  Whatever
;; depends on the width redraws on `beeper-view-width-change-hook'.

;;; Code:

;;;; Width

(defvar-local beeper-view-width nil
  "The width in columns the current buffer is drawn for.
See `beeper-view-refit'.")

(defvar-local beeper-view--fill-column nil
  "The user option of the width drawn for without auto fill.")

(defvar-local beeper-view--auto-fill nil
  "The mode that turns auto fill on for the current buffer.")

(defvar beeper-view-width-change-hook nil
  "Hook run in a buffer after its `beeper-view-width' changed.
It runs too when the buffer's text is scaled, at the same width:
pictures, avatars and badges are sized in pixels of its font.  Each
buffer adds, buffer-locally, the redrawing of what depends on these.")

(defun beeper-view-set-fill-column (symbol value)
  "Set the width option SYMBOL to VALUE and redraw for it.
The `:set' function of `beeper-root-fill-column' and
`beeper-chat-fill-column'."
  (set-default symbol value)
  (beeper-view-refit-all))

(defvar visual-fill-column-mode)

(defun beeper-view--window-columns (window)
  "Return how many columns of its buffer's text WINDOW has room for.
In a buffer with `visual-fill-column-mode', the window's margins are
that mode's, narrowing the text to the width it was given, so they
count too: else, once narrowed, the width could never grow again."
  (let ((columns (window-max-chars-per-line window)))
    (if (not (and (boundp 'visual-fill-column-mode)
                  (buffer-local-value 'visual-fill-column-mode
                                      (window-buffer window))))
        columns
      (let ((margins (window-margins window)))
        ;; Margins are in the frame's columns, the text in the buffer's.
        (+ columns
           (floor (* (+ (or (car margins) 0) (or (cdr margins) 0))
                     (frame-char-width (window-frame window)))
                  (with-selected-window window (window-font-width))))))))

(defun beeper-view--wanted-width ()
  "Return the width the current buffer is to be drawn for now.
With auto fill on, that is the width of its narrowest window, or with
the buffer in none the width it has."
  (let ((windows (get-buffer-window-list nil nil t)))
    (cond ((not (symbol-value beeper-view--auto-fill))
           (symbol-value beeper-view--fill-column))
          (windows (apply #'min (mapcar #'beeper-view--window-columns windows)))
          (t beeper-view-width))))

(defun beeper-view-setup-width (option mode)
  "Make the current buffer keep `beeper-view-width'.
OPTION is the user option of its width while auto fill is off, and
MODE the mode that turns auto fill on.  The buffer is refitted when a
window comes to show it or changes size, or its text is scaled; MODE
must refit it when toggled, see `beeper-view-refit'."
  (setq beeper-view--fill-column option
        beeper-view--auto-fill mode
        beeper-view-width (symbol-value option))
  (add-hook 'window-size-change-functions #'beeper-view--on-window nil t)
  ;; A window that stops showing it runs none of its own hooks.
  (add-hook 'window-buffer-change-functions #'beeper-view--on-windows)
  (add-hook 'text-scale-mode-hook #'beeper-view--on-scale nil t))

(defun beeper-view--on-windows (_frame)
  "Refit each buffer keeping a width, as windows changed buffer.
A window that stopped showing one may have been its narrowest.  With
no such buffer left, stop following windows."
  (if (seq-some (lambda (buffer)
                  (buffer-local-value 'beeper-view--fill-column buffer))
                (buffer-list))
      (beeper-view-refit-all)
    (remove-hook 'window-buffer-change-functions #'beeper-view--on-windows)))

(defun beeper-view--on-scale ()
  "Refit the current buffer, its text scaled; redraw it at any width.
Pictures, avatars and badges are sized in pixels of its font."
  (unless (beeper-view-refit)
    (run-hooks 'beeper-view-width-change-hook)))

(defun beeper-view--on-window (window)
  "Refit the buffer of WINDOW, which came to show it or changed size."
  (with-current-buffer (window-buffer window)
    (beeper-view-refit)))

(defun beeper-view-refit ()
  "Take the width the current buffer is to be drawn for.
Run `beeper-view-width-change-hook' if it changed, and return non-nil
then."
  (when beeper-view--fill-column
    (let ((width (beeper-view--wanted-width)))
      (unless (eql width beeper-view-width)
        (setq beeper-view-width width)
        (run-hooks 'beeper-view-width-change-hook)
        t))))

(defun beeper-view-refit-all ()
  "Refit each buffer keeping `beeper-view-width'."
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'beeper-view--fill-column buffer)
      (with-current-buffer buffer
        (beeper-view-refit)))))

;;;; Positions

(defun beeper-view--markers ()
  "Return the markers of the current buffer a redraw must keep.
That is the mark, the mark ring, and the markers windows keep of the
buffer while showing another."
  (let ((buffer (current-buffer))
        (markers nil))
    (dolist (marker (cons (mark-marker) mark-ring))
      (when (and (markerp marker) (marker-position marker))
        (push marker markers)))
    (dolist (window (window-list-1 nil t t))
      (pcase-dolist (`(,prev ,start ,point) (window-prev-buffers window))
        (when (eq prev buffer)
          (dolist (marker (list start point))
            (when (and (markerp marker) (eq (marker-buffer marker) buffer))
              (push marker markers))))))
    markers))

(defun beeper-view-save-positions (anchor)
  "Return where the positions of the current buffer are, for a redraw.
ANCHOR is called with a position and returns what is there, in a form
of the buffer's own; see `beeper-view-restore-positions'.  The
positions are point, each window's point and start, the mark and the
mark ring, and the markers windows keep of the buffer."
  (list (funcall anchor (point))
        (mapcar (lambda (window)
                  (list window
                        (funcall anchor (window-point window))
                        (funcall anchor (window-start window))))
                (get-buffer-window-list nil nil t))
        (mapcar (lambda (marker)
                  (cons marker (funcall anchor (marker-position marker))))
                (beeper-view--markers))))

(defun beeper-view-restore-positions (saved position &optional keep-starts)
  "Put the positions SAVED by `beeper-view-save-positions' back.
POSITION is called with each anchor and returns where it is now, or
nil to leave that position where the redraw left it.  A window
closed meanwhile is passed over, and its start is kept only while
point stays in view.

KEEP-STARTS non-nil leaves the windows' starts where the redraw left
them.  A redraw of some lines only leaves them in place, while
finding a line again may move the window with it: a chat moved to
the top of a list would take the window to the top."
  (pcase-let ((`(,here ,windows ,markers) saved))
    (pcase-dolist (`(,window ,point ,start) windows)
      (when (window-live-p window)
        (let ((s (and (not keep-starts) (funcall position start)))
              (p (funcall position point)))
          (when s (set-window-start window s t))
          (when p (set-window-point window p)))))
    (pcase-dolist (`(,marker . ,anchor) markers)
      (let ((p (funcall position anchor)))
        (when (and p (eq (marker-buffer marker) (current-buffer)))
          (set-marker marker p))))
    (when-let* ((p (funcall position here)))
      (goto-char p))))

(provide 'beeper-view)

;;; beeper-view.el ends here
