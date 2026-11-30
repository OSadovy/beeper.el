;;; beeper-image.el --- Avatars and inline images for Beeper  -*- lexical-binding: t; -*-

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

;; Builds the images the buffers show: round avatars and scaled
;; pictures.  Nothing here inserts into a buffer; callers get an image
;; object, or a string that displays one, and place it themselves.
;;
;; An image object is returned at once.  While its file is on the way
;; it shows a placeholder of the final size: the initials for an
;; avatar, an empty frame for a picture.  When the file arrives the
;; same object is changed in place, so every buffer showing it updates
;; without being redrawn.  Objects are kept by source and size, so
;; asking again is cheap.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'image)
(require 'svg)
(require 'url-util)
(require 'beeper-api)
(require 'beeper-store)

(defgroup beeper-image nil
  "Avatars and inline images."
  :group 'beeper)

(defcustom beeper-image-auto-download-limit (* 5 1024 1024)
  "Largest picture, in bytes, fetched without being asked for.
Larger pictures keep their text label; opening them fetches them.
Zero means fetch no pictures unasked."
  :type 'natnum
  :group 'beeper-image)

(defcustom beeper-image-max-size '(55 . 12)
  "Largest size of a picture shown in a chat, as (COLUMNS . LINES)."
  :type '(cons (natnum :tag "Columns") (natnum :tag "Lines"))
  :group 'beeper-image)

(defcustom beeper-image-sticker-size '(16 . 6)
  "Largest size of a sticker shown in a chat, as (COLUMNS . LINES)."
  :type '(cons (natnum :tag "Columns") (natnum :tag "Lines"))
  :group 'beeper-image)

(defface beeper-image-placeholder '((t :inherit shadow))
  "Face whose foreground frames a picture that has not arrived."
  :group 'beeper-image)

(defvar beeper-image-available-function #'display-images-p
  "Function of no arguments saying whether images can be shown.")

(defun beeper-image-available-p ()
  "Return non-nil if the display can show images."
  (funcall beeper-image-available-function))

;;;; Geometry

(defvar beeper-image-font-face nil
  "Face whose font images are sized for, or nil for the buffer's text.
Pictures, avatars and badges are as many columns wide and lines high
as asked of that font.  Bind it around what is drawn outside the
buffer's text, such as a header line: text scaling remaps the
buffer's `default' face, but not the header line's.")

(declare-function font-info "font.c" (name &optional frame))

(defun beeper-image--face-metric (index fallback)
  "Return entry INDEX of the font info of `beeper-image-font-face'.
That is a size in pixels; call FALLBACK, a function, where the face
has no font of its own, as on a text terminal."
  (let* ((font (and (display-multi-font-p)
                    (face-font beeper-image-font-face)))
         (value (and font (aref (font-info font) index))))
    (if (and value (> value 0)) value (funcall fallback))))

(defun beeper-image--char-width ()
  "Return the pixel width of a column.
That is a column of the buffer's text, scaled with it, or of
`beeper-image-font-face' when that is set."
  (max 1 (if beeper-image-font-face
             ;; The average width, as `default-font-width' takes.
             (beeper-image--face-metric 11 #'frame-char-width)
           (default-font-width))))

(defun beeper-image--char-height ()
  "Return the pixel height of a line.
That is a line of the buffer's text, scaled with it, or of
`beeper-image-font-face' when that is set."
  (max 1 (if beeper-image-font-face
             (beeper-image--face-metric 3 #'frame-char-height)
           (default-font-height))))

(defun beeper-image-fit (width height limit)
  "Return (W . H), WIDTH by HEIGHT pixels scaled down into LIMIT.
LIMIT is (COLUMNS . LINES).  H is a whole number of text lines, so
the picture can be shown in line-high strips.  A picture of unknown
size takes the height of LIMIT and a width to match a 4:3 picture."
  (let* ((max-w (* (car limit) (beeper-image--char-width)))
         (max-h (* (cdr limit) (beeper-image--char-height)))
         (known (and (numberp width) (numberp height)
                     (> width 0) (> height 0)))
         (width (if known width (* 4.0 (/ max-h 3.0))))
         (height (if known height max-h))
         (scale (min 1.0 (/ (float max-w) width) (/ (float max-h) height)))
         (line (beeper-image--char-height))
         (lines (max 1 (round (* height scale) line)))
         (scale (/ (* lines line) (float height))))
    (cons (max 1 (min max-w (round (* width scale))))
          (* lines line))))

;;;; Fetching

(defvar beeper-image--files (make-hash-table :test #'equal)
  "Local file by source URL; the symbol `failed' for one that failed.")

(defvar beeper-image--waiting (make-hash-table :test #'equal)
  "Functions waiting for a source URL being fetched, by URL.")

(defvar beeper-image--data-dir nil
  "Temporary directory for pictures that arrive as data URLs.
It goes when Emacs exits, see `beeper-image--remove-data-dir'.")

(defun beeper-image--remove-data-dir ()
  "Delete the directory of pictures from data URLs, and forget it."
  (when (and beeper-image--data-dir (file-directory-p beeper-image--data-dir))
    (delete-directory beeper-image--data-dir t))
  (setq beeper-image--data-dir nil))

(defun beeper-image-cached-file (url)
  "Return the local file already fetched for source URL, or nil."
  (let ((file (and (stringp url) (gethash url beeper-image--files))))
    (and (stringp file) (file-exists-p file) file)))

(defun beeper-image--data-file (url)
  "Write the picture in data URL to a file and return its name, or nil."
  (when (string-match "\\`data:[^,]*?\\(;base64\\)?," url)
    (let ((base64 (match-beginning 1))
          (payload (substring url (match-end 0))))
      (unless (and beeper-image--data-dir
                   (file-directory-p beeper-image--data-dir))
        (setq beeper-image--data-dir (make-temp-file "beeper-images" t))
        (add-hook 'kill-emacs-hook #'beeper-image--remove-data-dir))
      (let ((file (expand-file-name (md5 url) beeper-image--data-dir))
            (coding-system-for-write 'binary))
        (condition-case nil
            (progn
              (with-temp-file file
                (set-buffer-multibyte nil)
                (insert (if base64
                            (base64-decode-string payload)
                          (url-unhex-string payload))))
              file)
          (error nil))))))

(defun beeper-image--settle (url file &optional unknown)
  "Record FILE, or nil for failure, for URL and tell those waiting.
UNKNOWN means nothing is recorded, FILE being nil: the fetch ended
without an outcome, and the next one asks again."
  (unless unknown
    (puthash url (or file 'failed) beeper-image--files))
  (let ((waiting (gethash url beeper-image--waiting)))
    (remhash url beeper-image--waiting)
    (dolist (fn (nreverse waiting))
      (funcall fn file))))

(defun beeper-image-fetch (url then)
  "Fetch the picture at source URL and call THEN with its local file.
THEN receives nil when the picture cannot be had.  URL is an mxc://
or localmxc:// media URL, a file:// URL or file name on the server's
machine, a data URL or a web address.  A URL is fetched once, and a
failure is remembered for the session; a fetch cut off by its
connection closing is not a failure, and is asked again."
  (let ((known (and (stringp url) (gethash url beeper-image--files))))
    (cond
     ((not (stringp url)) (funcall then nil))
     ((eq known 'failed) (funcall then nil))
     ((and known (file-exists-p known)) (funcall then known))
     ((gethash url beeper-image--waiting)
      (push then (gethash url beeper-image--waiting)))
     (t
      (puthash url (list then) beeper-image--waiting)
      (let ((path (cond ((string-prefix-p "file://" url)
                         (url-unhex-string (substring url 7)))
                        ((file-name-absolute-p url) url))))
        (cond
         ((string-prefix-p "data:" url)
          (beeper-image--settle url (beeper-image--data-file url)))
         ((and path (beeper-api-local-p))
          (beeper-image--settle url (and (file-readable-p path) path)))
         (t
          (beeper-api-resolve-asset
           (if path (concat "file://" path) url)
           :then (lambda (file) (beeper-image--settle url file))
           :else (lambda (err)
                   (beeper-image--settle url nil
                                         (beeper-api-error-closed-p err)))))))))))

(defun beeper-image-known-p (url)
  "Return non-nil if fetching source URL had an outcome, a file or a failure.
A fetch that ended without one, as when the connection closed first,
leaves THEN with nil and nothing known: drawing it again should ask
again."
  (and (stringp url) (gethash url beeper-image--files) t))

;;;; Image objects

(defvar beeper-image--objects (make-hash-table :test #'equal)
  "Image objects by what they show and at which size.")

(defun beeper-image--update (image new)
  "Change image object IMAGE in place to what image NEW is, everywhere."
  (unless (equal (cdr image) (cdr new))
    (setcdr image (cdr new))
    (force-window-update)))

(defun beeper-image--type (file)
  "Return the image type of FILE that Emacs can show, or nil."
  (let ((type (ignore-errors (image-type-from-file-header file))))
    (and type (image-type-available-p type) type)))

(defun beeper-image--mime (type)
  "Return the MIME type of image TYPE."
  (format "image/%s" (if (eq type 'svg) "svg+xml" type)))

(defun beeper-image--foreground (face)
  "Return the foreground color of FACE as a string."
  (let ((color (face-foreground face nil t)))
    (if (and (stringp color) (color-defined-p color)) color "gray50")))

;;;; Avatars

(defconst beeper-image--palette
  ["#d9534f" "#e08e36" "#c9a227" "#5a9e4b" "#3a9d8f" "#3b8bc4" "#6f6bd1"
   "#a35fc2" "#c75a94" "#7a8793"]
  "Background colors of avatars drawn from initials.")

(defun beeper-image-initials (name)
  "Return up to two initials of NAME, in upper case."
  (let* ((words (split-string (or name "") "[^[:alnum:]]+" t))
         (letters (mapcar (lambda (word) (substring word 0 1))
                          (if (cddr words)
                              (list (car words) (car (last words)))
                            words))))
    (if letters (upcase (string-join letters)) "?")))

(defun beeper-image--color (key)
  "Return the avatar color for KEY, a string; the same for the same KEY."
  (aref beeper-image--palette
        (mod (string-to-number (substring (md5 (or key "")) 0 6) 16)
             (length beeper-image--palette))))

(defun beeper-image-avatar-columns (lines)
  "Return the width in columns of an avatar LINES tall."
  (ceiling (* lines (beeper-image--char-height))
           (float (beeper-image--char-width))))

(defun beeper-image--avatar-svg (size width key name file)
  "Return the avatar image SIZE pixels tall on a canvas WIDTH wide.
With FILE, a picture Emacs can show, the avatar is that picture cut
round; otherwise it is the initials of NAME on a disc colored by KEY.
Where SVG images cannot be shown, the picture is square and there
are no initials."
  (let* ((svg (and (image-type-available-p 'svg) (svg-create width size)))
         (r (/ size 2.0))
         (type (and file (beeper-image--type file))))
    (cond
     ;; Without SVG there is no disc and no initials: the picture is
     ;; shown square, and a blank of the same size stands in for it.
     ((and (not svg) type)
      (create-image file type nil :max-width size :max-height size
                    :scale 1.0 :ascent 'center))
     ((not svg)
      (create-image (make-bool-vector (* width size) nil) 'xbm t
                    :width width :height size :scale 1.0 :ascent 'center))
     ((not type)
        (progn
          (svg-circle svg r r r :fill (beeper-image--color key))
          (svg-text svg (beeper-image-initials name)
                    :x r :y (+ r (* size 0.14))
                    :font-size (* size (if (> (length (beeper-image-initials name)) 1) 0.36 0.44))
                    :font-weight "bold"
                    :font-family "sans-serif"
                    :fill "white" :text-anchor "middle")
          (svg-image svg :scale 1.0 :ascent 'center)))
     (t
      (let ((clip (svg-clip-path svg :id "clip")))
        (svg-circle clip r r r))
      (svg-embed-base-uri-image
       svg (url-hexify-string (file-name-nondirectory file))
       :x 0 :y 0 :width size :height size
       :preserveAspectRatio "xMidYMid slice" :clip-path "url(#clip)")
      (svg-image svg :scale 1.0 :ascent 'center :base-uri file)))))

(defvar beeper-image--avatar-sources (make-hash-table :test #'equal)
  "What each avatar image object shows now, as (NAME . URL), by its ID.")

(defun beeper-image-avatar (key name url lines)
  "Return the avatar image object for KEY, LINES text lines tall.
KEY is the ID of the chat or person, NAME gives the initials and URL
is the picture's source or nil.  The picture is fetched when needed
and replaces the initials when it arrives.

There is one object for each KEY and size.  Asking again with another
NAME or URL changes that object in place, so a new picture or name
shows wherever the avatar already is."
  (progn
    (let* ((size (* lines (beeper-image--char-height)))
           (width (* (beeper-image-avatar-columns lines)
                     (beeper-image--char-width)))
           (id (list 'avatar key size width))
           (source (cons name url))
           (image (gethash id beeper-image--objects)))
      (unless (and image
                   (equal (gethash id beeper-image--avatar-sources) source))
        (let* ((ready (beeper-image-cached-file url))
               (had-picture (cdr (gethash id beeper-image--avatar-sources)))
               (new (beeper-image--avatar-svg size width key name ready)))
          (puthash id source beeper-image--avatar-sources)
          (cond ((not image)
                 (setq image (puthash id new beeper-image--objects)))
                ;; An old picture stays until the new one arrives.
                ((or ready (not url) (not had-picture))
                 (beeper-image--update image new)))
          (when (and url (not ready))
            (beeper-image-fetch
             url
             (lambda (file)
               ;; The avatar may have been given another picture since.
               (when (equal (gethash id beeper-image--avatar-sources) source)
                 (cond
                  (file
                   (beeper-image--update
                    image (beeper-image--avatar-svg size width key name file)))
                  ((not (beeper-image-known-p url))
                   (remhash id beeper-image--avatar-sources)))))))))
      image)))

(defun beeper-image-avatar-string (image lines line)
  "Return a string showing text line LINE of avatar IMAGE, LINES tall.
LINE counts from zero.  The string is as many spaces as the avatar is
wide, so it reads as blank where images are not shown."
  (let* ((height (beeper-image--char-height))
         (columns (beeper-image-avatar-columns lines))
         (width (* columns (beeper-image--char-width))))
    (propertize (make-string columns ?\s)
                'display (if (= lines 1)
                             image
                           (list (list 'slice 0 (* line height) width height)
                                 image)))))

;;;; Chats and people

(defun beeper-image-chat-url (chat)
  "Return the source of CHAT's picture, or nil.
A direct chat with no picture of its own uses the other person's."
  (or (beeper-api-nonempty (beeper-chat-img-url chat))
      (and (eq (beeper-chat-type chat) 'single)
           (let ((other (beeper-store-other-person chat)))
             (and other (beeper-api-nonempty (beeper-user-img-url other)))))))

(defun beeper-image-chat-avatar (chat lines)
  "Return the avatar image object of CHAT, LINES text lines tall."
  (beeper-image-avatar (beeper-chat-id chat) (beeper-chat-title chat)
                       (beeper-image-chat-url chat) lines))

(defun beeper-image-user-avatar (user lines &optional name)
  "Return the avatar image object of USER, LINES text lines tall.
NAME replaces the user's own name for the initials."
  (beeper-image-avatar (beeper-user-id user)
                       (or name (beeper-user-name user))
                       (beeper-api-nonempty (beeper-user-img-url user))
                       lines))

;;;; Pictures

(defun beeper-image--frame (width height)
  "Return the placeholder for a picture WIDTH by HEIGHT pixels.
It is an empty frame, or a blank where SVG images cannot be shown."
  (if (not (image-type-available-p 'svg))
      (create-image (make-bool-vector (* width height) nil) 'xbm t
                    :width width :height height :scale 1.0 :ascent 'center)
    (beeper-image--frame-svg width height)))

(defun beeper-image--frame-svg (width height)
  "Return an empty frame WIDTH by HEIGHT pixels as an SVG image."
  (let ((svg (svg-create width height)))
    (svg-rectangle svg 0.5 0.5 (- width 1) (- height 1)
                   :fill "none" :stroke-width 1
                   :stroke (beeper-image--foreground 'beeper-image-placeholder))
    ;; Centred on the text line, a line-high strip adds no height to it.
    (svg-image svg :scale 1.0 :ascent 'center)))

(defun beeper-image-picture (url width height limit)
  "Return the image object for the picture at source URL.
WIDTH and HEIGHT are its pixel size, or nil when unknown; LIMIT is
the (COLUMNS . LINES) it must fit.  The object is an empty frame of
the final size until the picture arrives.  Return nil without a URL."
  (when (stringp url)
    (let* ((size (beeper-image-fit width height limit))
           (id (list 'picture url size)))
      (or (gethash id beeper-image--objects)
          (let* ((make (lambda (file)
                         (let ((type (beeper-image--type file)))
                           (and type
                                (create-image file type nil
                                              :width (car size)
                                              :height (cdr size)
                                              :scale 1.0 :ascent 'center)))))
                 (ready (beeper-image-cached-file url))
                 (image (or (and ready (funcall make ready))
                            (beeper-image--frame (car size) (cdr size)))))
            (puthash id image beeper-image--objects)
            (unless ready
              (beeper-image-fetch
               url
               (lambda (file)
                 (let ((new (and file (funcall make file))))
                   (cond (new (beeper-image--update image new))
                         ((not (beeper-image-known-p url))
                          (remhash id beeper-image--objects)))))))
            image)))))

(defun beeper-image-picture-lines (url width height limit)
  "Return strings that together show the picture at source URL.
Each string is a space showing one line-high strip of the picture, so
every line of the picture is as tall as a line of text.  WIDTH,
HEIGHT and LIMIT are as for `beeper-image-picture'.  Return nil
without a URL."
  (when-let* ((image (beeper-image-picture url width height limit)))
    (let* ((size (beeper-image-fit width height limit))
           (line (beeper-image--char-height)))
      (cl-loop for y from 0 below (cdr size) by line
               collect (propertize
                        " " 'display
                        (list (list 'slice 0 y (car size) line) image))))))

(defun beeper-image-inline (url &optional then)
  "Return the image object for URL as tall as one line of text, or nil.
Used for custom emoji, which stay text until their picture is here.
While the picture has not arrived the value is nil and the picture is
fetched; THEN, if given, is called with no arguments once it is here,
so the caller can draw again."
  (when (stringp url)
    (let* ((height (beeper-image--char-height))
           (id (list 'inline url height))
           (file (beeper-image-cached-file url)))
      (or (gethash id beeper-image--objects)
          (if (not file)
              (progn
                (beeper-image-fetch
                 url (lambda (file)
                       (when (and file then (beeper-image--type file))
                         (funcall then))))
                nil)
            (let ((type (beeper-image--type file)))
              (and type
                   (puthash id (create-image file type nil :height height
                                             :scale 1.0 :ascent 'center)
                            beeper-image--objects))))))))

(provide 'beeper-image)
;;; beeper-image.el ends here
