;;; beeper-html.el --- Render Beeper message HTML  -*- lexical-binding: t; -*-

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

;; Message text from the Beeper Client API is HTML restricted to the
;; allow-list of the server's sanitizer (the Matrix formatted-body tag
;; set).  This file turns it into propertized buffer text, plain text,
;; a one-line preview, or Markdown for editing.  It parses with the
;; built-in libxml binding and walks the tree itself.

;;; Code:

(require 'button)
(require 'seq)

(defgroup beeper-html nil
  "Rendering of Beeper message text."
  :group 'beeper
  :prefix "beeper-html-")

(defcustom beeper-html-quote-prefix "> "
  "String put at the start of every line of a block quote."
  :type 'string
  :group 'beeper-html)

(defcustom beeper-html-use-colors t
  "Non-nil means show the text and background colors senders set."
  :type 'boolean
  :group 'beeper-html)

(defface beeper-html-quote '((t :inherit shadow))
  "Face for quoted text and its prefix."
  :group 'beeper-html)

(defface beeper-html-code '((t :inherit fixed-pitch))
  "Face for inline code and code blocks."
  :group 'beeper-html)

(defface beeper-html-heading '((t :inherit bold))
  "Face for headings and table header cells."
  :group 'beeper-html)

(defface beeper-html-bold '((t :inherit bold))
  "Face for strong text."
  :group 'beeper-html)

(defface beeper-html-italic '((t :inherit italic))
  "Face for emphasised text."
  :group 'beeper-html)

(defface beeper-html-underline '((t :inherit underline))
  "Face for underlined text."
  :group 'beeper-html)

(defface beeper-html-strike '((t :inherit default :strike-through t))
  "Face for struck-through text."
  :group 'beeper-html)

(defface beeper-html-spoiler '((t :inherit button))
  "Face for the button that reveals a spoiler."
  :group 'beeper-html)

(defun beeper-html--follow-link (button)
  "Browse the URL of the link BUTTON."
  (browse-url (button-get button 'beeper-url)))

(defun beeper-html--spoiler-action (button)
  "Reveal the spoiler of BUTTON."
  (beeper-html-reveal-spoiler (if (markerp button) (marker-position button) button)))

(define-button-type 'beeper-html-link
  'action #'beeper-html--follow-link
  'follow-link t
  'face 'link)

(define-button-type 'beeper-html-spoiler
  'action #'beeper-html--spoiler-action
  'follow-link t
  'face 'beeper-html-spoiler
  'help-echo "Show the spoiler")

;;;; Parsing

(defconst beeper-html--block-tags
  '(p div h1 h2 h3 h4 h5 h6 blockquote pre ul ol li table thead tbody
      tfoot tr caption hr details summary mx-reply)
  "Elements that start and end a line.")

(defvar beeper-html--work-buffers nil
  "Alist of a use to the buffer kept for it; see `beeper-html--in'.")

(defmacro beeper-html--in (use &rest body)
  "Run BODY in the empty buffer kept for USE, a symbol, and empty it after.
Like `with-temp-buffer', without making a buffer each time: the chat
list renders the HTML of every preview it draws.  Parsing and
rendering each have one, as rendering parses."
  (declare (indent 1) (debug t))
  `(with-current-buffer (beeper-html--work-buffer ',use)
     (unwind-protect
         (progn (beeper-html--empty) ,@body)
       (beeper-html--empty))))

(defun beeper-html--empty ()
  "Empty the current buffer, read-only text included."
  (let ((inhibit-read-only t))
    (widen)
    (erase-buffer)))

(defun beeper-html--work-buffer (use)
  "Return the buffer kept for USE, making it if needed."
  (let ((buffer (alist-get use beeper-html--work-buffers)))
    (unless (buffer-live-p buffer)
      (setq buffer (generate-new-buffer (format " *beeper-html-%s*" use) t))
      (with-current-buffer buffer (buffer-disable-undo))
      (setf (alist-get use beeper-html--work-buffers) buffer))
    buffer))

(defun beeper-html--parse (html)
  "Parse HTML and return the list of top-level nodes."
  (beeper-html--in parse
    ;; Emacs's libxml binding drops attributes that have no value, and
    ;; Markdown-converted bodies may carry a bare `data-mx-spoiler'.
    (when (string-search "data-mx-" html)
      (setq html (replace-regexp-in-string
                  "\\(<[^>]*?\\_<data-mx-\\(?:spoiler\\|emoticon\\)\\)\\([ \t\n/>]\\)"
                  "\\1=\"\"\\2" html t)))
    ;; libxml drops whitespace-only text after an `img', which would
    ;; join custom emoji to what follows; in a span it survives.
    ;; libxml2 2.15 drops a bare entity there too.
    (when (string-search "<img" html)
      (setq html (replace-regexp-in-string
                  "\\(<img\\_>[^>]*>\\)\\([ \t\n\r\f]+\\)<"
                  (lambda (m)
                    (concat (match-string 1 m)
                            (if (string-search "\n" (match-string 2 m))
                                "<span>&#10;</span>" "<span>&#32;</span>")
                            "<"))
                  html t t)))
    ;; The wrapper stops libxml from putting leading text into an
    ;; implied paragraph and from trimming its whitespace.
    (insert "<div>" html "</div>")
    (let ((dom (libxml-parse-html-region (point-min) (point-max))))
      (cddr (assq 'body (cddr dom))))))

(defun beeper-html--blank-p (string)
  "Return non-nil if STRING has only whitespace."
  (string-match-p "\\`[ \t\n\r\f]*\\'" string))

(defun beeper-html--block-p (node)
  "Return non-nil if NODE is a block element."
  (and (consp node) (memq (car node) beeper-html--block-tags)))

(defun beeper-html--int (string)
  "Return STRING as an integer, or nil if it is not one."
  (and string (string-match-p "\\`[ \t]*-?[0-9]+[ \t]*\\'" string)
       (string-to-number string)))

(defun beeper-html--attr (node name)
  "Return the attribute NAME of NODE."
  (cdr (assq name (cadr node))))

(defun beeper-html--text-content (node)
  "Return all the text inside NODE."
  (if (stringp node)
      node
    (mapconcat #'beeper-html--text-content (cddr node) "")))

(defun beeper-html--nonempty (string)
  "Return STRING unless it is nil or empty."
  (and string (not (string-empty-p string)) string))

;;;; Rendering

;; The renderer writes into the current buffer.  A line's prefix (quote
;; markers, list indentation) is inserted lazily, when the first
;; content of the line arrives, so that blocks never leave empty lines.

(defvar beeper-html--faces nil
  "Faces for text inserted now, innermost first.")

(defvar beeper-html--prefix ""
  "Prefix of each new line.")

(defvar beeper-html--first-prefix nil
  "Prefix for the next line only, if it differs from the usual one.")

(defvar beeper-html--li-pad nil
  "Indentation the innermost list item added to the prefix, or nil.")

(defvar beeper-html--bol t
  "Non-nil when nothing has been inserted on the current line.")

(defvar beeper-html--absorb nil
  "Which literal newlines in text to ignore.
1 means the next one, after a `br'; `all' means all of them until
some content, after a block boundary.")

(defvar beeper-html--space nil
  "A collapsed space waiting for the next content on the line.")

(defvar beeper-html--pre nil
  "Non-nil inside `pre'; `start' before its first text.")

(defun beeper-html--propertize (string &optional props)
  "Return STRING with the current faces and the properties PROPS."
  (cond (beeper-html--faces
         (apply #'propertize string 'face beeper-html--faces props))
        (props (apply #'propertize string props))
        (t string)))

(defun beeper-html--start-line ()
  "Insert the prefix of the current line if it is still empty."
  (when beeper-html--bol
    (insert (or beeper-html--first-prefix beeper-html--prefix))
    (setq beeper-html--first-prefix nil
          beeper-html--bol nil)))

(defun beeper-html--flush ()
  "Insert any pending line prefix and space."
  (beeper-html--start-line)
  (when beeper-html--space
    (insert beeper-html--space)
    (setq beeper-html--space nil)))

(defun beeper-html--content (string &optional props)
  "Insert STRING as content, with the properties PROPS."
  (beeper-html--flush)
  (insert (beeper-html--propertize string props))
  (setq beeper-html--absorb nil))

(defun beeper-html--newline ()
  "End the current line, keeping it even if it is empty."
  (when beeper-html--bol
    (insert (string-trim-right
             (or beeper-html--first-prefix beeper-html--prefix)))
    (setq beeper-html--first-prefix nil))
  (insert "\n")
  (setq beeper-html--bol t
        beeper-html--space nil))

(defun beeper-html--break ()
  "End the current line unless it is empty."
  (unless beeper-html--bol
    (insert "\n")
    (setq beeper-html--bol t))
  (setq beeper-html--space nil
        beeper-html--absorb 'all))

(defun beeper-html--text (string)
  "Insert the text node STRING, collapsing spaces."
  (let ((pos 0)
        (len (length string)))
    (while (and (< pos len)
                (string-match "\\([ \t\r\f]+\\)\\|\n\\|[^ \t\r\f\n]+"
                              string pos))
      (cond ((match-beginning 1)
             (unless beeper-html--bol
               (setq beeper-html--space (beeper-html--propertize " "))))
            ((eq (aref string pos) ?\n)
             (cond ((eq beeper-html--absorb 'all))
                   (beeper-html--absorb (setq beeper-html--absorb nil))
                   (t (beeper-html--newline))))
            (t (beeper-html--content (substring string pos (match-end 0)))))
      (setq pos (match-end 0)))))

(defun beeper-html--pre-text (string)
  "Insert the text node STRING inside `pre', keeping its whitespace."
  (when (eq beeper-html--pre 'start)
    (setq beeper-html--pre t)
    (when (string-prefix-p "\n" string)
      (setq string (substring string 1))))
  (let ((pos 0) nl)
    (while (setq nl (string-search "\n" string pos))
      (when (> nl pos)
        (beeper-html--content (substring string pos nl)))
      (beeper-html--newline)
      (setq pos (1+ nl)))
    (when (< pos (length string))
      (beeper-html--content (substring string pos)))))

(defun beeper-html--walk-children (nodes &optional block)
  "Render NODES, the children of an element.
BLOCK non-nil means the element is a block, so whitespace-only text
at its edges is dropped too, as is whitespace next to a block child."
  (let ((prev-block block))
    (while nodes
      (let ((node (car nodes)))
        (unless (and (stringp node)
                     (not beeper-html--pre)
                     (beeper-html--blank-p node)
                     (or prev-block
                         (if (cdr nodes)
                             (beeper-html--block-p (cadr nodes))
                           block)))
          (beeper-html--walk node))
        (setq prev-block (beeper-html--block-p node)
              nodes (cdr nodes))))))

(defun beeper-html--styled (nodes face)
  "Render NODES with FACE added."
  (let ((beeper-html--faces (if (memq face beeper-html--faces)
                                beeper-html--faces
                              (cons face beeper-html--faces))))
    (beeper-html--walk-children nodes)))

(defun beeper-html--block (nodes &optional face)
  "Render NODES as a block, with FACE added if non-nil."
  (beeper-html--break)
  (let ((beeper-html--faces (if face
                                (cons face beeper-html--faces)
                              beeper-html--faces)))
    (beeper-html--walk-children nodes t))
  (beeper-html--break))

(defun beeper-html--quote (nodes)
  "Render NODES as a block quote."
  (beeper-html--break)
  (let ((q (propertize beeper-html-quote-prefix 'face '(beeper-html-quote)))
        (old-first beeper-html--first-prefix))
    (when old-first
      (setq beeper-html--first-prefix (concat old-first q)))
    (let ((beeper-html--prefix (concat beeper-html--prefix q))
          (beeper-html--li-pad nil)
          (beeper-html--faces (cons 'beeper-html-quote beeper-html--faces)))
      (beeper-html--walk-children nodes t)
      (beeper-html--break))
    (when beeper-html--first-prefix
      (setq beeper-html--first-prefix old-first))))

(defun beeper-html--pre-block (nodes)
  "Render NODES as preformatted text.
The text carries the block's code in the `beeper-html-code-block'
property."
  (beeper-html--break)
  (let ((start (point))
        (code (string-trim (beeper-html--text-content `(pre nil ,@nodes))
                           "\n" "\n")))
    (let ((beeper-html--pre 'start)
          (beeper-html--faces (cons 'beeper-html-code beeper-html--faces)))
      (beeper-html--walk-children nodes))
    (put-text-property start (point) 'beeper-html-code-block code))
  (beeper-html--break))

(defun beeper-html--list (node)
  "Render the list element NODE."
  (beeper-html--break)
  (let* ((ordered (eq (car node) 'ol))
         (base (if beeper-html--li-pad
                   (concat (substring beeper-html--prefix 0
                                      (- (length beeper-html--prefix)
                                         (length beeper-html--li-pad)))
                           "  ")
                 beeper-html--prefix))
         (n (or (beeper-html--int (beeper-html--attr node 'start)) 1)))
    (dolist (child (cddr node))
      (cond ((stringp child)
             (unless (beeper-html--blank-p child)
               (beeper-html--walk child)))
            ((eq (car child) 'li)
             (when-let* ((value (beeper-html--int
                                 (beeper-html--attr child 'value))))
               (setq n value))
             (let* ((marker (if ordered (format "%d. " n) "• "))
                    (pad (make-string (length marker) ?\s)))
               (beeper-html--break)
               (let ((beeper-html--prefix (concat base pad))
                     (beeper-html--li-pad pad))
                 (setq beeper-html--first-prefix (concat base marker))
                 (beeper-html--walk-children (cddr child) t)
                 (beeper-html--break))
               (setq beeper-html--first-prefix nil
                     n (1+ n))))
            (t (beeper-html--walk child)))))
  (beeper-html--break))

(defun beeper-html--row (nodes)
  "Render the table cells NODES as one line."
  (beeper-html--break)
  (let ((first t))
    (dolist (cell nodes)
      (cond ((stringp cell)
             (unless (beeper-html--blank-p cell)
               (beeper-html--walk cell)))
            ((memq (car cell) '(td th))
             (unless first
               (setq beeper-html--space nil)
               (beeper-html--content " |")
               (setq beeper-html--space " "))
             (setq first nil)
             (if (eq (car cell) 'th)
                 (beeper-html--styled (cddr cell) 'beeper-html-heading)
               (beeper-html--walk-children (cddr cell))))
            (t (beeper-html--walk cell)))))
  (beeper-html--break))

(defun beeper-html--link (node)
  "Render the link element NODE as a button."
  (let ((href (beeper-html--attr node 'href)))
    (if (not href)
        (beeper-html--walk-children (cddr node))
      (beeper-html--flush)
      (let ((beg (point)))
        (beeper-html--styled (cddr node) 'link)
        (when (> (point) beg)
          (make-text-button beg (point)
                            'type 'beeper-html-link
                            'beeper-url href
                            'help-echo href))))))

(defun beeper-html--image (node)
  "Render the image element NODE as its text."
  (let ((src (beeper-html--attr node 'src)))
    (beeper-html--content
     (or (beeper-html--nonempty (beeper-html--attr node 'alt))
         (beeper-html--nonempty (beeper-html--attr node 'title))
         "[image]")
     (and src (list 'beeper-emoji-src src)))))

(defun beeper-html--color (string)
  "Return STRING if it is a color of the form #RRGGBB, else nil."
  (and string (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" string) string))

(defun beeper-html--spoiler (reason nodes)
  "Render NODES as a spoiler with the optional REASON."
  (let ((label (if (beeper-html--nonempty reason)
                   (format "[spoiler: %s]" reason)
                 "[spoiler]")))
    (let ((beeper-html--faces (cons 'beeper-html-spoiler beeper-html--faces)))
      (beeper-html--content label))
    (make-text-button (- (point) (length label)) (point)
                      'type 'beeper-html-spoiler
                      'beeper-spoiler-button (list 'spoiler))
    (let ((beg (point)))
      (beeper-html--walk-children nodes)
      (when (> (point) beg)
        (add-text-properties beg (point)
                             '(invisible beeper-spoiler beeper-spoiler t))))))

(defun beeper-html--span (node)
  "Render the span element NODE."
  (if-let* ((spoiler (assq 'data-mx-spoiler (cadr node))))
      (beeper-html--spoiler (cdr spoiler) (cddr node))
    (let ((beeper-html--faces beeper-html--faces))
      (when beeper-html-use-colors
        (let ((fg (beeper-html--color (beeper-html--attr node 'data-mx-color)))
              (bg (beeper-html--color
                   (beeper-html--attr node 'data-mx-bg-color))))
          (when bg (push (list :background bg) beeper-html--faces))
          (when fg (push (list :foreground fg) beeper-html--faces))))
      (beeper-html--walk-children (cddr node)))))

(defun beeper-html--walk (node)
  "Render NODE, a string or a libxml element."
  (if (stringp node)
      (if beeper-html--pre
          (beeper-html--pre-text node)
        (beeper-html--text node))
    (let ((kids (cddr node)))
      (pcase (car node)
        ((or 'mx-reply 'comment) nil)
        ('br (cond (beeper-html--pre (beeper-html--newline))
                   ;; A `br' right after a block ends that block's line,
                   ;; as bridges write "list</ol><br>text".
                   ((and beeper-html--bol (eq beeper-html--absorb 'all))
                    (setq beeper-html--absorb 1))
                   (t (beeper-html--newline)
                      (setq beeper-html--absorb 1))))
        ((or 'h1 'h2 'h3 'h4 'h5 'h6)
         (beeper-html--block kids 'beeper-html-heading))
        ('blockquote (beeper-html--quote kids))
        ('pre (beeper-html--pre-block kids))
        ((or 'ul 'ol) (beeper-html--list node))
        ('tr (beeper-html--row kids))
        ('hr (beeper-html--break)
             (beeper-html--content (make-string 10 ?─))
             (beeper-html--break))
        ((or 'strong 'b) (beeper-html--styled kids 'beeper-html-bold))
        ((or 'em 'i) (beeper-html--styled kids 'beeper-html-italic))
        ('u (beeper-html--styled kids 'beeper-html-underline))
        ((or 'del 's 'strike) (beeper-html--styled kids 'beeper-html-strike))
        ('code (beeper-html--styled kids 'beeper-html-code))
        ('a (beeper-html--link node))
        ('img (beeper-html--image node))
        ('span (beeper-html--span node))
        ((pred (lambda (tag) (memq tag beeper-html--block-tags)))
         (beeper-html--block kids))
        (_ (beeper-html--walk-children kids))))))

(defun beeper-html--render-here (html)
  "Render HTML into the current buffer, which must be empty."
  (let ((beeper-html--faces nil)
        (beeper-html--prefix "")
        (beeper-html--first-prefix nil)
        (beeper-html--li-pad nil)
        (beeper-html--bol t)
        (beeper-html--absorb 'all)
        (beeper-html--space nil)
        (beeper-html--pre nil))
    (if (string-match-p "[<&]" html)
        (beeper-html--walk-children (beeper-html--parse html) t)
      (beeper-html--text html)))
  ;; Trim blank lines at both ends.
  (goto-char (point-max))
  (skip-chars-backward " \t\n")
  (delete-region (point) (point-max))
  (goto-char (point-min))
  (skip-chars-forward " \t\n")
  (delete-region (point-min) (line-beginning-position)))

(defun beeper-html--delete-property (prop)
  "Delete all text in the current buffer whose property PROP is non-nil."
  (let ((pos (point-min)))
    (while (setq pos (text-property-not-all pos (point-max) prop nil))
      (delete-region pos (or (next-single-property-change pos prop)
                             (point-max))))))

(defun beeper-html-render (html)
  "Return message HTML as propertized text for a chat buffer.
Links are buttons carrying their URL in the `beeper-url' property;
spoilers are hidden behind a button.  The result has no trailing
newline, and is empty if HTML is nil or empty."
  (if (or (null html) (string-empty-p html))
      ""
    (beeper-html--in render
      (beeper-html--render-here html)
      (buffer-string))))

(defun beeper-html-to-plain (html)
  "Return message HTML as plain text, with the line structure of a render.
Spoiler text is included without its button."
  (if (or (null html) (string-empty-p html))
      ""
    (beeper-html--in render
      (beeper-html--render-here html)
      (beeper-html--delete-property 'beeper-spoiler-button)
      (buffer-substring-no-properties (point-min) (point-max)))))

(defun beeper-html-one-line (text)
  "Return TEXT on one line, each run of whitespace made one space.
TEXT already so is returned itself, not a copy: the chat list does
this for every title and preview it draws."
  (if (string-match-p "[\t\n\r\f\u00a0]\\|  \\|\\` \\| \\'" text)
      (string-trim (replace-regexp-in-string "[ \t\n\r\f\u00a0]+" " " text t t))
    text))

(defun beeper-html-preview (html)
  "Return message HTML as one line of plain text.
Spoilers show only their label."
  (if (or (null html) (string-empty-p html))
      ""
    (beeper-html--in render
      (beeper-html--render-here html)
      (beeper-html--delete-property 'beeper-spoiler)
      (beeper-html-one-line
       (buffer-substring-no-properties (point-min) (point-max))))))

(defun beeper-html--property-run (pos prop)
  "Return the bounds (BEG . END) of the run of PROP around POS."
  (let ((value (get-text-property pos prop)))
    (cons (if (and (> pos (point-min))
                   (eq (get-text-property (1- pos) prop) value))
              (or (previous-single-property-change pos prop) (point-min))
            pos)
          (or (next-single-property-change pos prop) (point-max)))))

(defun beeper-html-reveal-spoiler (pos)
  "Reveal the spoiler whose button, or hidden text, is at POS.
The hidden text is made visible and the button is removed."
  (interactive "d")
  (let ((button
         (cond ((get-text-property pos 'beeper-spoiler-button) pos)
               ((get-text-property pos 'beeper-spoiler)
                (let ((beg (car (beeper-html--property-run pos 'beeper-spoiler))))
                  (and (> beg (point-min)) (1- beg)))))))
    (unless (and button (get-text-property button 'beeper-spoiler-button))
      (user-error "No spoiler here"))
    (let* ((bounds (beeper-html--property-run button 'beeper-spoiler-button))
           (end (cdr bounds))
           (hidden-end (if (and (< end (point-max))
                                (get-text-property end 'beeper-spoiler))
                           (or (next-single-property-change end 'beeper-spoiler)
                               (point-max))
                         end))
           (inhibit-read-only t))
      (remove-text-properties end hidden-end '(invisible nil))
      (delete-region (car bounds) end))))

;;;; Markdown

;; Markdown is built as strings: a container yields a list of block
;; strings, joined by blank lines; inline content yields one string in
;; which "\n" is a line break (the server converts with `breaks: true').

(defvar beeper-html--md-after-br nil
  "Non-nil right after a `br', so that one following newline is dropped.")

(defconst beeper-html--md-line-start-re
  (concat "\\` ?\\(?:\\(#\\)#\\{0,5\\}\\(?:[ \t]\\|\\'\\)"
          "\\|\\(>\\)"
          "\\|\\([-+]\\)\\(?:[ \t]\\|\\'\\)"
          "\\|[0-9]\\{1,9\\}\\([.)]\\)\\(?:[ \t]\\|\\'\\)"
          "\\|\\([-=]\\)[-= ]*\\'\\)")
  "What makes a line start a heading, quote, list or rule.
Group N for N from 1 to 5 is the character to escape.")

(defun beeper-html--md-escape-line (line)
  "Escape a character that would make LINE a block construct."
  (if (string-match beeper-html--md-line-start-re line)
      (let ((pos (or (match-beginning 1) (match-beginning 2)
                     (match-beginning 3) (match-beginning 4)
                     (match-beginning 5))))
        (concat (substring line 0 pos) "\\" (substring line pos)))
    line))

(defun beeper-html--md-escape (string)
  "Escape the Markdown syntax in the text STRING.
Every line start is treated as a possible start of a Markdown line,
which may escape more than needed but never less."
  (let ((len (length string))
        (i 0)
        (out nil))
    (while (< i len)
      (let* ((c (aref string i))
             (prev (and (> i 0) (aref string (1- i))))
             (next (and (< (1+ i) len) (aref string (1+ i))))
             (spaced (and (memq prev '(?\s ?\n)) (memq next '(?\s ?\n)))))
        (when (pcase c
                (?\\ (or (null next)
                         (and (< next 128)
                              (string-match-p "[[:punct:]]" (string next)))))
                ((or ?` ?\[) t)
                ((or ?* ?~) (not spaced))
                (?_ (not (and prev next
                              (string-match-p "[[:alnum:]]" (string prev))
                              (string-match-p "[[:alnum:]]" (string next)))))
                (?| (or (eq prev ?|) (eq next ?|)))
                (?& (eq (string-match "&#?[[:alnum:]]+;" string i) i)))
          (push ?\\ out))
        (push c out)
        (setq i (1+ i))))
    (mapconcat #'beeper-html--md-escape-line
               (split-string (concat (nreverse out)) "\n")
               "\n")))

(defun beeper-html--md-text (string)
  "Return the text node STRING as Markdown."
  (setq string (replace-regexp-in-string "[ \t\r\f]+" " " string t t))
  (when beeper-html--md-after-br
    (cond ((string-match "\\` ?\n" string)
           (setq string (substring string (match-end 0))
                 beeper-html--md-after-br nil))
          ((string-match-p "[^ ]" string)
           (setq beeper-html--md-after-br nil))))
  (beeper-html--md-escape string))

(defun beeper-html--md-wrap (inner delim)
  "Wrap INNER in DELIM, keeping its edge whitespace outside."
  (let ((beg 0)
        (end (length inner)))
    (while (and (< beg end) (memq (aref inner beg) '(?\s ?\n)))
      (setq beg (1+ beg)))
    (while (and (> end beg) (memq (aref inner (1- end)) '(?\s ?\n)))
      (setq end (1- end)))
    (if (= beg end)
        inner
      (concat (substring inner 0 beg) delim (substring inner beg end)
              delim (substring inner end)))))

(defun beeper-html--md-code (node)
  "Return the inline code element NODE as Markdown."
  (let* ((text (replace-regexp-in-string
                "[ \t\n\r\f]+" " " (beeper-html--text-content node) t t))
         (longest 0)
         (pos 0))
    (while (string-match "`+" text pos)
      (setq longest (max longest (- (match-end 0) (match-beginning 0)))
            pos (match-end 0)))
    (if (string-empty-p text)
        ""
      (let ((fence (make-string (1+ longest) ?`))
            (pad (if (or (string-prefix-p "`" text) (string-suffix-p "`" text))
                     " " "")))
        (concat fence pad text pad fence)))))

(defun beeper-html--md-link (node)
  "Return the link element NODE as Markdown."
  (let ((href (beeper-html--attr node 'href))
        (text (beeper-html--md-inline (cddr node))))
    (if (not href)
        text
      (let ((plain (string-trim (beeper-html--text-content node))))
        (cond
         ;; The server turns bare URLs and addresses back into links.
         ((or (string-empty-p plain)
              (member href (list plain (concat "http://" plain)
                                 (concat "https://" plain)
                                 (concat "mailto:" plain))))
          (if (string-empty-p plain) href plain))
         (t (format "[%s](%s)" text
                    (if (string-match-p "[ ()<>]" href)
                        (concat "<" (string-replace ">" "%3E" href) ">")
                      href))))))))

(defun beeper-html--md-inline-node (node)
  "Return NODE, in inline context, as Markdown."
  (if (stringp node)
      (beeper-html--md-text node)
    (let ((kids (cddr node)))
      (pcase (car node)
        ((or 'mx-reply 'comment) "")
        ('br (setq beeper-html--md-after-br t) "\n")
        ((or 'strong 'b) (beeper-html--md-wrap (beeper-html--md-inline kids) "**"))
        ((or 'del 's 'strike)
         (beeper-html--md-wrap (beeper-html--md-inline kids) "~~"))
        ('code (beeper-html--md-code node))
        ('a (beeper-html--md-link node))
        ('img (or (beeper-html--attr node 'alt)
                  (beeper-html--attr node 'title)
                  ""))
        ('span
         (let ((inner (beeper-html--md-inline kids)))
           (if (and (assq 'data-mx-spoiler (cadr node))
                    (not (beeper-html--blank-p inner)))
               (concat "||" (string-trim
                             (replace-regexp-in-string "\n" " " inner))
                       "||")
             inner)))
        ((pred (lambda (tag) (memq tag beeper-html--block-tags)))
         (string-join (beeper-html--md-block node) "\n"))
        (_ (beeper-html--md-inline kids))))))

(defun beeper-html--md-inline (nodes)
  "Return the inline NODES as Markdown."
  (let ((pieces (mapcar (lambda (node)
                          (if (and (consp node) (memq (car node) '(em i)))
                              (cons 'em (beeper-html--md-inline (cddr node)))
                            (beeper-html--md-inline-node node)))
                        nodes))
        (prev "")
        (out nil))
    (while pieces
      (let ((piece (pop pieces)))
        (when (consp piece)
          ;; `_' does not emphasise inside a word; `*' does.
          (let ((next (car pieces)))
            (setq piece (beeper-html--md-wrap
                         (cdr piece)
                         (if (or (string-match-p "[[:alnum:]]\\'" prev)
                                 (and (stringp next)
                                      (string-match-p "\\`[[:alnum:]]" next)))
                             "*" "_")))))
        (push piece out)
        (setq prev piece)))
    (apply #'concat (nreverse out))))

(defun beeper-html--md-oneline (nodes)
  "Return the inline NODES as one line of Markdown."
  (string-trim (replace-regexp-in-string
                " *\n *" " " (beeper-html--md-inline nodes))))

(defun beeper-html--md-paragraph (nodes)
  "Return the inline NODES as a Markdown paragraph, or nil if empty."
  (let* ((lines (mapcar (lambda (line)
                          (string-trim
                           (replace-regexp-in-string "  +" " " line t t)))
                        (split-string (beeper-html--md-inline nodes) "\n")))
         (text (string-trim
                (replace-regexp-in-string
                 "\n\n+" "\n\n" (string-join lines "\n"))
                "\n+" "\n+")))
    (setq beeper-html--md-after-br nil)
    (and (not (string-empty-p text)) text)))

(defun beeper-html--md-prefix (text first rest)
  "Prefix the first line of TEXT with FIRST and the others with REST."
  (let ((lines (split-string text "\n"))
        (blank (string-trim-right rest)))
    (string-join (cons (concat first (car lines))
                       (mapcar (lambda (line)
                                 (if (string-empty-p line)
                                     blank
                                   (concat rest line)))
                               (cdr lines)))
                 "\n")))

(defun beeper-html--md-pre (node)
  "Return the preformatted element NODE as a fenced code block."
  (let* ((text (beeper-html--text-content node))
         (code (seq-find (lambda (n) (and (consp n) (eq (car n) 'code)))
                         (cddr node)))
         (class (and code (beeper-html--attr code 'class)))
         (lang (if (and class (string-match "language-\\([^ ]+\\)" class))
                   (match-string 1 class)
                 ""))
         (longest 2)
         (pos 0))
    (when (string-prefix-p "\n" text) (setq text (substring text 1)))
    (when (string-suffix-p "\n" text) (setq text (substring text 0 -1)))
    (while (string-match "`+" text pos)
      (setq longest (max longest (- (match-end 0) (match-beginning 0)))
            pos (match-end 0)))
    (let ((fence (make-string (1+ longest) ?`)))
      (concat fence lang "\n" text (if (string-empty-p text) "" "\n") fence))))

(defun beeper-html--md-list (node)
  "Return the list element NODE as Markdown."
  (let ((ordered (eq (car node) 'ol))
        (n (or (beeper-html--int (beeper-html--attr node 'start)) 1))
        (items nil))
    (dolist (child (cddr node))
      (unless (and (stringp child) (beeper-html--blank-p child))
        (when-let* ((value (and (consp child)
                                (beeper-html--int
                                 (beeper-html--attr child 'value)))))
          (setq n value))
        (let* ((marker (if ordered (format "%d. " n) "- "))
               (body (string-join
                      (beeper-html--md-blocks
                       (if (and (consp child) (eq (car child) 'li))
                           (cddr child)
                         (list child)))
                      "\n")))
          (push (string-trim-right
                 (beeper-html--md-prefix body marker
                                         (make-string (length marker) ?\s)))
                items)
          (setq n (1+ n)))))
    (and items (string-join (nreverse items) "\n"))))

(defun beeper-html--md-rows (nodes)
  "Return (ROWS . CAPTION) for NODES, the children of a table.
ROWS is a list of rows, each a list of cells as Markdown."
  (let (rows caption)
    (dolist (child nodes)
      (when (consp child)
        (pcase (car child)
          ('tr (push (mapcar
                      (lambda (cell)
                        (replace-regexp-in-string
                         "\\\\?|" "\\\\|"
                         (beeper-html--md-oneline (cddr cell))))
                      (seq-filter (lambda (c) (and (consp c)
                                                   (memq (car c) '(td th))))
                                  (cddr child)))
                     rows))
          ('caption (setq caption (beeper-html--md-oneline (cddr child))))
          ((or 'thead 'tbody 'tfoot)
           (let ((inner (beeper-html--md-rows (cddr child))))
             (setq rows (append (reverse (car inner)) rows)))))))
    (cons (nreverse rows) caption)))

(defun beeper-html--md-table (node)
  "Return the table element NODE as Markdown blocks."
  (let* ((found (beeper-html--md-rows (cddr node)))
         (rows (car found))
         (caption (cdr found)))
    (let* ((width (apply #'max 1 (mapcar #'length rows)))
           (line (lambda (cells)
                   (concat "| "
                           (string-join
                            (append cells (make-list (- width (length cells)) ""))
                            " | ")
                           " |"))))
      (delq nil
            (list (and caption (not (string-empty-p caption)) caption)
                  (and rows
                       (string-join
                        (append (list (funcall line (car rows))
                                      (funcall line (make-list width "---")))
                                (mapcar line (cdr rows)))
                        "\n")))))))

(defun beeper-html--md-block (node)
  "Return the block element NODE as a list of Markdown blocks."
  (let ((kids (cddr node)))
    (pcase (car node)
      ('mx-reply nil)
      ((and (or 'h1 'h2 'h3 'h4 'h5 'h6) tag)
       (let ((text (beeper-html--md-oneline kids)))
         (unless (string-empty-p text)
           (list (concat (make-string (- (aref (symbol-name tag) 1) ?0) ?#)
                         " " text)))))
      ('blockquote
       (let ((inner (beeper-html--md-blocks kids)))
         (and inner
              (list (beeper-html--md-prefix (string-join inner "\n\n")
                                            "> " "> ")))))
      ('pre (list (beeper-html--md-pre node)))
      ((or 'ul 'ol) (let ((list (beeper-html--md-list node)))
                      (and list (list list))))
      ('table (beeper-html--md-table node))
      ('hr (list "---"))
      ('tr (list (beeper-html--md-oneline kids)))
      (_ (beeper-html--md-blocks kids)))))

(defun beeper-html--md-blocks (nodes)
  "Return NODES as a list of Markdown blocks."
  (let ((blocks nil)
        (run nil))
    (dolist (node nodes)
      (if (beeper-html--block-p node)
          (progn
            (when run
              (when-let* ((para (beeper-html--md-paragraph (nreverse run))))
                (push para blocks))
              (setq run nil))
            (setq blocks (nconc (reverse (beeper-html--md-block node)) blocks)))
        (push node run)))
    (when run
      (when-let* ((para (beeper-html--md-paragraph (nreverse run))))
        (push para blocks)))
    (nreverse blocks)))

(defun beeper-html-to-markdown (html)
  "Return message HTML as Markdown that sends the same formatting.
The result is equivalent to what the sender typed, not identical."
  (if (or (null html) (string-empty-p html))
      ""
    (let ((beeper-html--md-after-br nil))
      (string-join (beeper-html--md-blocks
                    (if (string-match-p "[<&]" html)
                        (beeper-html--parse html)
                      (list html)))
                   "\n\n"))))

(provide 'beeper-html)

;;; beeper-html.el ends here
