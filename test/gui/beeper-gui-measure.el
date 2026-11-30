;;; beeper-gui-measure.el --- Measure what the test Emacs draws  -*- lexical-binding: t; -*-

;;; Commentary:

;; Loaded into the test Emacs by beeper-gui-profile.el.  The driver
;; calls these over the server socket, in the buffer of the selected
;; window, to check sizes and positions in pixels.

;;; Code:

(require 'cl-lib)

(declare-function image-size "image.c" (spec &optional pixels frame))

(defun beeper-gui--plain-line-p ()
  "Non-nil when the line at point has only letters of the default font.
An emoji or a symbol from another font can make a line taller by
itself, which says nothing about images."
  (not (string-match-p "[^\0-\x1fff]"
                       (buffer-substring-no-properties (line-beginning-position)
                                                       (line-end-position)))))

(defun beeper-gui--line-height ()
  "Return the pixel height of the line at point, per screen line."
  (let ((bol (line-beginning-position)) (eol (line-end-position)))
    (/ (float (cdr (window-text-pixel-size nil bol eol)))
       (max 1 (count-screen-lines bol eol)))))

(defun beeper-gui-avatar-line-heights ()
  "Return the pixel heights of the lines with an avatar in their margin.
Lines that are not plain are left out."
  (let (heights)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((prefix (get-text-property (point) 'line-prefix)))
          (when (and (stringp prefix) (get-text-property 0 'display prefix)
                     (beeper-gui--plain-line-p))
            (push (beeper-gui--line-height) heights)))
        (forward-line 1)))
    (nreverse heights)))

(defun beeper-gui-pictures ()
  "Return (TYPE HEIGHT STRIP-HEIGHTS) for each picture in the buffer.
TYPE is the image's type, HEIGHT its pixel height and STRIP-HEIGHTS
the pixel heights of the lines that show it, top to bottom."
  (let (pictures)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((pos (text-property-not-all (point) (line-end-position) 'display nil))
               (display (and pos (get-text-property pos 'display)))
               (image (and (eq (car-safe (car-safe display)) 'slice) (cadr display))))
          (if (not image)
              (forward-line 1)
            (let (strips)
              (while (let* ((p (text-property-not-all (point) (line-end-position) 'display nil))
                            (d (and p (get-text-property p 'display))))
                       (and (eq (car-safe (car-safe d)) 'slice) (eq (cadr d) image)))
                (push (beeper-gui--line-height) strips)
                (forward-line 1))
              (push (list (image-property image :type) (cdr (image-size image t))
                          (nreverse strips))
                    pictures))))))
    (nreverse pictures)))

(defun beeper-gui-avatar-centre (title-regexp)
  "Return the screen position (X Y) of the middle of a chat's avatar.
The chat is the one in the chat list whose line matches TITLE-REGEXP,
and its avatar must be on screen."
  (save-excursion
    (goto-char (point-min))
    (re-search-forward title-regexp)
    (let* ((pos (text-property-not-all (line-beginning-position) (line-end-position)
                                       'display nil))
           (image (get-text-property pos 'display))
           ;; `window-absolute-pixel-position' counts the header line
           ;; twice here.  The frame is at the screen's corner and has
           ;; no bars, so a position in it is a position on the screen;
           ;; X is from the text area and Y from the window's top.
           (corner (pos-visible-in-window-p pos nil t))
           (size (image-size image t)))
      (list (+ (car (window-body-pixel-edges)) (car corner) (/ (car size) 2))
            (+ (nth 1 (window-pixel-edges)) (cadr corner) (/ (cdr size) 2))))))

(defun beeper-gui-column-xs (column)
  "Return the pixel X of the start of field COLUMN on each visible chat line.
COLUMN counts the fields after the first, from 1.  Each such field
follows a space displayed as (space :align-to N)."
  (let (xs)
    (save-excursion
      (goto-char (window-start))
      (while (< (point) (window-end nil t))
        (when (get-text-property (point) 'beeper-chat)
          (let ((pos (point)) (seen 0) found)
            (while (and (not found) (< pos (line-end-position)))
              (let ((display (get-text-property pos 'display)))
                (when (and (eq (car-safe display) 'space)
                           (plist-get (cdr display) :align-to)
                           (= (cl-incf seen) column))
                  (setq found (1+ pos))))
              (setq pos (1+ pos)))
            (when found
              (let ((xy (pos-visible-in-window-p found nil t)))
                (when xy (push (car xy) xs))))))
        (forward-line 1)))
    (nreverse xs)))

(defun beeper-gui-source-notes ()
  "Return the messages of the chat buffer with the source notes drawn.
Each is (CHAT-ID NOTE BADGE-P), in buffer order: the chat holding the
message, the text of the source note above it or nil, and whether the
note shows an image, the network's badge.  Hidden messages are left
out."
  (let (result)
    (let ((node (ewoc-nth beeper-chat--ewoc 0)))
      (while node
        (let ((msg (ewoc-data node)))
          (unless (beeper-msg-hidden-p msg)
            (let* ((pos (ewoc-location node))
                   (next (ewoc-next beeper-chat--ewoc node))
                   (end (if next (ewoc-location next) beeper-chat--input-start))
                   (note nil))
              (while (and (< pos end) (not note))
                (if (equal (get-text-property pos 'beeper-msg-part)
                           '(separator . source))
                    (setq note pos)
                  (setq pos (next-single-property-change
                             pos 'beeper-msg-part nil end))))
              (push (list (beeper-msg-chat-id msg)
                          (and note (save-excursion
                                      (goto-char note)
                                      (buffer-substring-no-properties
                                       note (line-end-position))))
                          (and note (save-excursion
                                      (goto-char note)
                                      (text-property-not-all
                                       note (line-end-position) 'display nil))
                               t))
                    result))))
        (setq node (ewoc-next beeper-chat--ewoc node))))
    (nreverse result)))

(provide 'beeper-gui-measure)

;;; beeper-gui-measure.el ends here
