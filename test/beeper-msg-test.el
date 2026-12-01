;;; beeper-msg-test.el --- Tests for beeper-msg  -*- lexical-binding: t; -*-

;;; Commentary:

;; Messages built from the API fixtures are printed into a temporary
;; buffer with a hand-made context, and the text and properties are
;; checked.  Downloads and external viewers are stubbed; nothing here
;; touches the network.  Times are given in local time so that the day
;; and header assertions hold in any time zone.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-msg)

(defconst beeper-msg-test--fixtures
  (expand-file-name "fixtures/api/"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Directory of the API fixtures.")

(defconst beeper-msg-test--self "@alice-example:beeper.com"
  "The user's own ID in the fixtures.")

(defvar beeper-msg-test--names
  '(("@alice-example:beeper.com" . "Alice")
    ("@discordgo_1100000000000000021:beeper.local" . "Wheel Wizard 01")
    ("@discordgo_1100000000000000022:beeper.local" . "Wheel Wizard 02")
    ("@whatsapp_15550000002:beeper.local" . "Neighbour Two")
    ("@whatsapp_15550000003:beeper.local" . "Neighbour Three")
    ("@whatsapp_15550000005:beeper.local" . "Neighbour Five"))
  "Display names the test context resolves.")

(defun beeper-msg-test--json (name)
  "Return the parsed fixture message-NAME.json."
  (with-temp-buffer
    (insert-file-contents
     (expand-file-name (concat "message-" name ".json") beeper-msg-test--fixtures))
    (json-parse-buffer :object-type 'alist :array-type 'list
                       :null-object nil :false-object nil)))

(defun beeper-msg-test--local (string)
  "Return local time STRING (\"YYYY-MM-DD HH:MM:SS\") as an ISO UTC time."
  (format-time-string "%FT%T.000Z" (encode-time (parse-time-string string)) t))

(defun beeper-msg-test--msg (name &rest fields)
  "Return the fixture message NAME with FIELDS, (KEY . VALUE) pairs, set.
A `time' field is a local time string for `timestamp'."
  (let ((json (beeper-msg-test--json name)))
    (pcase-dolist (`(,key . ,value) fields)
      (if (eq key 'time)
          (setf (alist-get 'timestamp json) (beeper-msg-test--local value))
        (setf (alist-get key json) value)))
    (beeper-api-msg json)))

(defun beeper-msg-test--ctx (&rest overrides)
  "Return a printing context, with OVERRIDES taking precedence."
  (append overrides
          (list :unread-from nil
                :sender-name (lambda (id)
                               (cdr (assoc id beeper-msg-test--names)))
                :reply-target (lambda (_id) nil)
                :self-ids (list beeper-msg-test--self))))

(defun beeper-msg-test--insert (msgs &optional ctx)
  "Insert MSGS in order into the current buffer with CTX."
  (let ((prev nil)
        (ctx (or ctx (beeper-msg-test--ctx))))
    (dolist (msg msgs)
      (beeper-msg-insert msg prev ctx)
      (setq prev msg))))

(defun beeper-msg-test--render (msgs &optional ctx)
  "Return the plain text of MSGS printed with CTX."
  (with-temp-buffer
    (beeper-msg-test--insert msgs ctx)
    (buffer-substring-no-properties (point-min) (point-max))))

(defun beeper-msg-test--body (msg &optional ctx)
  "Return the plain text of MSG printed alone with CTX, without separators."
  (let ((text (beeper-msg-test--render (list msg) ctx)))
    (string-join (cl-remove-if (lambda (line) (string-prefix-p "── " line))
                               (split-string text "\n"))
                 "\n")))

(defmacro beeper-msg-test--with-image-cache (&rest body)
  "Run BODY with empty image caches."
  (declare (indent 0) (debug t))
  `(let ((beeper-image--objects (make-hash-table :test #'equal))
         (beeper-image--files (make-hash-table :test #'equal))
         (beeper-image--waiting (make-hash-table :test #'equal)))
     ,@body))

(defun beeper-msg-test--goto (string)
  "Move point to the start of STRING in the current buffer and return point."
  (goto-char (point-min))
  (search-forward string)
  (goto-char (match-beginning 0)))

(defmacro beeper-msg-test--at (spec &rest body)
  "Run BODY in a buffer of messages, at the start of a text in them.
SPEC is (MSGS &optional TEXT CTX): MSGS are printed with CTX, by
default `beeper-msg-test--ctx', and point is at TEXT, if given, else
at the start."
  (declare (indent 1) (debug ((form &optional form form) body)))
  (pcase-let ((`(,msgs ,text ,ctx) spec))
    `(with-temp-buffer
       (beeper-msg-test--insert ,msgs ,ctx)
       ,(if text `(beeper-msg-test--goto ,text) '(goto-char (point-min)))
       ,@body)))

(defmacro beeper-msg-test--capture-messages (&rest body)
  "Run BODY and return the list of strings it passed to `message'."
  `(let ((messages nil))
     (cl-letf (((symbol-function 'message)
                (lambda (fmt &rest args)
                  (push (apply #'format-message fmt args) messages))))
       ,@body)
     (nreverse messages)))

;;;; Margin

(ert-deftest beeper-msg-test-margin ()
  ;; The header and body are drawn after a margin that is not buffer
  ;; text; separators start at the left edge.
  (let ((msg (beeper-msg-test--msg "edited" '(time . "2026-11-18 15:01:12"))))
    (beeper-msg-test--at ((list msg))
      (should-not (get-text-property (point-min) 'line-prefix))
      (beeper-msg-test--goto "Mikko")
      (should (equal (get-text-property (point) 'line-prefix) "  "))
      (beeper-msg-test--goto "Bring")
      (should (equal (get-text-property (point) 'line-prefix) "  "))
      (should (equal (get-text-property (point) 'wrap-prefix) "  "))
      (should (looking-back "^" (1- (point)))))
    (let ((beeper-msg-body-indent 0))
      (beeper-msg-test--at ((list msg) "Bring")
        (should-not (get-text-property (point) 'line-prefix))))))

(ert-deftest beeper-msg-test-mention-mark ()
  ;; An unread message that mentions the user has the mark in the
  ;; margin of its first line only: the header, or the first body
  ;; line of a message grouped under the one before.
  (let* ((mention (lambda (key mentions)
                    (beeper-msg-test--msg
                     "edited" '(time . "2026-11-18 10:00:00")
                     `(sortKey . ,key) `(mentions . ,mentions)
                     '(text . "<p>first</p><p>second</p>"))))
         (prefix (lambda ()
                   (substring-no-properties
                    (get-text-property (point) 'line-prefix))))
         (mine (funcall mention "101" (list beeper-msg-test--self)))
         (room (funcall mention "101" '("@room")))
         (other (funcall mention "101" '("@someone:example.org")))
         (read (funcall mention "100" (list beeper-msg-test--self)))
         (ctx (beeper-msg-test--ctx :unread-from 100)))
    (dolist (msg (list mine room))
      (beeper-msg-test--at ((list msg) "Mikko" ctx)
        (should (equal (funcall prefix) "@ "))
        (should (eq (get-text-property 0 'face
                                       (get-text-property (point) 'line-prefix))
                    'beeper-msg-mention-mark))
        (beeper-msg-test--goto "first")
        (should (equal (funcall prefix) "  "))
        (beeper-msg-test--goto "second")
        (should (equal (funcall prefix) "  "))))
    (let ((grouped (beeper-msg-test--msg
                    "edited" '(time . "2026-11-18 10:00:30") '(id . "grouped")
                    '(sortKey . "102") `(mentions . (,beeper-msg-test--self))
                    '(text . "<p>third</p><p>fourth</p>"))))
      (beeper-msg-test--at ((list other grouped) nil ctx)
        (should (= (how-many "^Mikko" (point-min) (point-max)) 1))
        (beeper-msg-test--goto "third")
        (should (equal (funcall prefix) "@ "))
        (beeper-msg-test--goto "fourth")
        (should (equal (funcall prefix) "  "))))
    (dolist (msg (list other read))
      (beeper-msg-test--at ((list msg) "Mikko" ctx)
        (should (equal (funcall prefix) "  "))))
    ;; Without an unread mark nothing is unread.
    (beeper-msg-test--at ((list mine) "Mikko")
      (should (equal (funcall prefix) "  ")))))

;;;; Avatars and pictures

(ert-deftest beeper-msg-test-avatar-margin ()
  ;; With avatars the margin is an avatar wide: a message with a header
  ;; shows the two halves beside its first two lines, and a grouped
  ;; message under it only the blank margin.
  (skip-unless (image-type-available-p 'svg))
  (cl-letf (((symbol-function 'beeper-image--char-width) (lambda () 10))
            ((symbol-function 'beeper-image--char-height) (lambda () 20)))
    (beeper-msg-test--with-image-cache
      (let* ((asked nil)
             (ctx (beeper-msg-test--ctx
                   :unread-from 100
                   :avatar (lambda (msg)
                             (push msg asked)
                             (beeper-image-avatar (beeper-msg-sender-id msg)
                                                  "Mikko" nil 2))))
             (first (beeper-msg-test--msg
                     "edited" '(time . "2026-11-18 10:00:00") '(sortKey . "101")
                     `(mentions . (,beeper-msg-test--self))
                     '(text . "<p>first</p><p>second</p><p>third</p>")))
             (grouped (beeper-msg-test--msg
                       "edited" '(time . "2026-11-18 10:00:30") '(id . "g")
                       '(sortKey . "102") '(text . "<p>fourth</p>")))
             (prefix (lambda () (get-text-property (point) 'line-prefix))))
        (beeper-msg-test--at ((list first grouped) nil ctx)
          (should (equal asked (list first)))
          (beeper-msg-test--goto "Mikko")
          (let ((top (funcall prefix)))
            ;; Four columns of avatar, then the mention mark in the gap.
            (should (equal (substring-no-properties top) "    @"))
            (should (equal (car (get-text-property 0 'display top))
                           '(slice 0 0 40 20)))
            (should (eq (get-text-property 4 'face top)
                        'beeper-msg-mention-mark)))
          (beeper-msg-test--goto "first")
          (let ((bottom (funcall prefix)))
            (should (equal (substring-no-properties bottom) "     "))
            (should (equal (car (get-text-property 0 'display bottom))
                           '(slice 0 20 40 20))))
          (dolist (text '("second" "third" "fourth"))
            (beeper-msg-test--goto text)
            (should (equal (funcall prefix) "     "))
            (should-not (get-text-property 0 'display (funcall prefix)))
            (should (equal (get-text-property (point) 'wrap-prefix) "     "))))))))

(ert-deftest beeper-msg-test-picture ()
  (skip-unless (image-type-available-p 'svg))
  (beeper-msg-test--with-image-cache
    (let* ((fetched nil)
           (ctx (beeper-msg-test--ctx :images t))
           (image (beeper-msg-test--msg "image"))
           (att (car (beeper-msg-attachments image))))
      (cl-letf (((symbol-function 'beeper-api-resolve-asset)
                 (lambda (url &rest _) (push url fetched))))
        ;; Without images in the context nothing changes.
        (should (string-suffix-p
                 ":31\n[Image] f8a1c3e5-7b9d-4f2a-8c6e-0b1d3f5a7c9e.jpg\n"
                 (beeper-msg-test--body image)))
        (should-not fetched)
        ;; With them a picture line comes before the label.
        (beeper-msg-test--at ((list image) nil ctx)
          (should (equal fetched (list (beeper-attachment-src-url att))))
          (beeper-msg-test--goto "[Image]")
          (should (equal (beeper-msg-part-at-point) (cons 'attachment att)))
          (forward-line -1)
          (should (looking-at-p " $"))
          (should (equal (beeper-msg-part-at-point) (cons 'picture att)))
          (should (eq (car (cadr (get-text-property (point) 'display))) 'image))
          (should (eq (car (car (get-text-property (point) 'display))) 'slice))
          (should (eq (beeper-msg--attachment-at-point) att))
          (should (eq (keymap-lookup (get-text-property (point) 'keymap) "RET")
                      #'beeper-msg--activate)))
        ;; A picture over the limit keeps only its label, and is not fetched.
        (setq fetched nil)
        (let* ((big (beeper-msg-test--msg "image"))
               (beeper-image-auto-download-limit 1000))
          (setf (beeper-attachment-file-size (car (beeper-msg-attachments big)))
                1001)
          (beeper-msg-test--at ((list big) nil ctx)
            (should-not (text-property-any (point-min) (point-max)
                                           'beeper-msg-part
                                           (cons 'picture
                                                 (car (beeper-msg-attachments
                                                       big)))))
            (should-not (text-property-not-all (point-min) (point-max)
                                               'display nil)))
          (should-not fetched))
        (let ((beeper-image-auto-download-limit 0))
          (beeper-msg-test--at ((list image) nil ctx)
            (should-not (text-property-not-all (point-min) (point-max)
                                               'display nil))))
        ;; A video shows its still frame, a file nothing.
        (let* ((video (beeper-msg-test--msg "video"))
               (vatt (car (beeper-msg-attachments video))))
          (setf (beeper-attachment-poster vatt) "mxc://example.invalid/poster")
          (beeper-msg-test--at ((list video) nil ctx)
            (should (member "mxc://example.invalid/poster" fetched))
            (should-not (member (beeper-attachment-src-url vatt) fetched))
            (should (text-property-not-all (point-min) (point-max)
                                           'display nil))))
        (beeper-msg-test--at ((list (beeper-msg-test--msg "file")) nil ctx)
          (should-not (text-property-not-all (point-min) (point-max)
                                             'display nil)))))))

(ert-deftest beeper-msg-test-custom-emoji ()
  ;; A custom emoji is text until its picture is here; the message is
  ;; then drawn again and shows the picture over the text.
  (skip-unless (image-type-available-p 'png))
  (beeper-msg-test--with-image-cache
    (let* ((png (make-temp-file "beeper-emoji" nil ".png"
                                (base64-decode-string
                                 "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")))
           (resolve nil)
           (redrawn nil)
           (ctx (beeper-msg-test--ctx :images t
                                      :redraw (lambda (m) (push m redrawn))))
           (msg (beeper-msg-test--msg
                 "edited"
                 '(text . "<p>go <img data-mx-emoticon src=\"mxc://x/e\" alt=\":party:\"> now</p>")
                 '(reactions . (((id . "r1") (reactionKey . "wave")
                                 (participantID . "@a:x")
                                 (imgURL . "mxc://x/w"))
                                ((id . "r2") (reactionKey . "👍")
                                 (participantID . "@b:x") (emoji . t)))))))
      (unwind-protect
          (cl-letf (((symbol-function 'beeper-api-resolve-asset)
                     (lambda (url &rest keys)
                       (push (cons url (plist-get keys :then)) resolve))))
            (beeper-msg-test--at ((list msg) nil ctx)
              (should (search-forward "go :party: now" nil t))
              (should (search-forward ":wave: 1  👍 1" nil t))
              (should-not (text-property-not-all (point-min) (point-max)
                                                 'display nil))
              (should (equal (sort (mapcar #'car resolve) #'string<)
                             '("mxc://x/e" "mxc://x/w"))))
            (dolist (waiting resolve)
              (funcall (cdr waiting) png))
            (should (equal redrawn (list msg msg)))
            (beeper-msg-test--at ((list msg) nil ctx)
              (search-forward ":party:")
              (should (eq (car (get-text-property (1- (point)) 'display)) 'image))
              (should-not (get-text-property (1+ (point)) 'display))
              (search-forward ":wave:")
              (should (eq (car (get-text-property (1- (point)) 'display)) 'image))
              (search-forward "👍")
              (should-not (get-text-property (1- (point)) 'display)))
            ;; Without images in the context nothing is fetched or shown.
            (setq resolve nil)
            (clrhash beeper-image--files)
            (clrhash beeper-image--objects)
            (beeper-msg-test--at ((list msg))
              (should-not (text-property-not-all (point-min) (point-max)
                                                 'display nil)))
            (should-not resolve))
        (delete-file png)))))

;;;; Header, grouping and separators

(ert-deftest beeper-msg-test-header-and-text ()
  (let ((msg (beeper-msg-test--msg "edited" '(time . "2026-11-18 15:01:12"))))
    (should (equal (beeper-msg-test--render (list msg))
                   (concat "── Wednesday, 18 November 2026 ──\n"
                           "Mikko 🚲  15:01\n"
                           "Bring a 15 mm spanner, not 14 ✏️\n")))
    (beeper-msg-test--at ((list msg))
      (should (eq (get-text-property (point-min) 'beeper-msg) msg))
      (should (eq (text-property-not-all (point-min) (point-max) 'beeper-msg msg)
                  nil))
      (should (equal (beeper-msg-part-at-point) '(separator . day)))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-day-separator))
      (beeper-msg-test--goto "Mikko")
      (should (equal (beeper-msg-part-at-point) (cons 'header msg)))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-sender))
      (beeper-msg-test--goto "15:01")
      (should (eq (get-text-property (point) 'face) 'beeper-msg-header-time))
      (beeper-msg-test--goto "Bring")
      (should (equal (beeper-msg-part-at-point) (cons 'text msg)))
      (should (eq (beeper-msg-at-point) msg))
      (should-not (get-text-property (point) 'keymap))
      (beeper-msg-test--goto "✏️")
      (should (equal (beeper-msg-part-at-point) (cons 'edited msg)))
      (should (equal (get-text-property (point) 'help-echo) "Edited"))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-trailer)))))

(ert-deftest beeper-msg-test-sender-names ()
  ;; The context's name wins; without one the API's sender name is used.
  (let ((self (beeper-msg-test--msg "own-seen-boolean"))
        (raw (beeper-msg-test--msg "sender-raw-id")))
    (beeper-msg-test--at ((list self) "Alice ")
      (should (looking-at-p "Alice  [0-9][0-9]:[0-9][0-9]$"))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-sender-self)))
    (should (string-match-p
             "^@discordgo_1100000000000000099:beeper.local  "
             (beeper-msg-test--body raw)))
    (should (string-match-p
             "^Somebody  "
             (beeper-msg-test--body
              raw (beeper-msg-test--ctx :sender-name (lambda (_) "Somebody")))))
    ;; The user's own message with no name but the raw ID is "You", as
    ;; the server gives it in chats where the sender is the Matrix
    ;; account: the participant has no name and senderName is the ID.
    (let ((own (beeper-msg-test--msg "sender-raw-id" '(isSender . t))))
      (should (string-match-p "^You  " (beeper-msg-test--body own)))
      (should (string-match-p
               "^Somebody  "
               (beeper-msg-test--body
                own (beeper-msg-test--ctx :sender-name (lambda (_) "Somebody"))))))))

(ert-deftest beeper-msg-test-grouping ()
  (let* ((a (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:00:00")
                                  '(editedTimestamp)))
         (b (beeper-msg-test--msg "reactions" '(time . "2026-11-18 10:05:00")
                                  '(reactions)))
         (c (beeper-msg-test--msg "audio" '(time . "2026-11-18 10:10:01"))))
    ;; 300 s apart: one header; 301 s apart: a new header.
    (should (equal (beeper-msg-test--render (list a b c))
                   (concat "── Wednesday, 18 November 2026 ──\n"
                           "Mikko 🚲  10:00\n"
                           "Bring a 15 mm spanner, not 14\n"
                           "Fixed it! Wheel spins true now\n"
                           "Mikko 🚲  10:10\n"
                           "[Audio 0:31] clicking-noise.mp3\n")))))

(ert-deftest beeper-msg-test-grouping-other-sender-and-notice ()
  (let ((a (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:00:00")
                                 '(editedTimestamp)))
        (other (beeper-msg-test--msg "link-preview"
                                     '(time . "2026-11-18 10:01:00")))
        (notice (beeper-msg-test--msg "notice" '(time . "2026-11-18 10:00:30")
                                      '(senderID . "@discordgo_1100000000000000010:beeper.local")))
        (after (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:00:40")
                                     '(editedTimestamp))))
    (should (string-match-p "Wheel Wizard 01  10:01"
                            (beeper-msg-test--render (list a other))))
    ;; A notice always has a header and does not lend it to the next.
    (let ((text (beeper-msg-test--render (list a notice after))))
      (should (= 3 (cl-count-if (lambda (l) (string-match-p "  10:00$" l))
                                (split-string text "\n")))))))

(ert-deftest beeper-msg-test-day-separator ()
  (let* ((a (beeper-msg-test--msg "edited" '(time . "2026-11-18 23:58:00")
                                  '(editedTimestamp)))
         (b (beeper-msg-test--msg "edited" '(time . "2026-11-19 00:01:00")
                                  '(editedTimestamp)))
         (text (beeper-msg-test--render (list a b))))
    ;; Three minutes apart but on another day: separator and header.
    (should (equal text
                   (concat "── Wednesday, 18 November 2026 ──\n"
                           "Mikko 🚲  23:58\n"
                           "Bring a 15 mm spanner, not 14\n"
                           "── Thursday, 19 November 2026 ──\n"
                           "Mikko 🚲  00:01\n"
                           "Bring a 15 mm spanner, not 14\n")))
    (beeper-msg-test--at ((list a b) "── Thursday")
      (should (eq (beeper-msg-at-point) b))
      (should (equal (beeper-msg-part-at-point) '(separator . day))))))

(ert-deftest beeper-msg-test-hidden ()
  (let ((hidden (beeper-msg-test--msg "hidden")))
    (should (equal (beeper-msg-test--render (list hidden)) ""))
    ;; A hidden message between two of one sender does not break the
    ;; run, and one on a new day does not swallow the day separator.
    (let ((a (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:00:00")
                                   '(editedTimestamp)))
          (h (beeper-msg-test--msg "hidden" '(time . "2026-11-18 10:01:00")))
          (b (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:02:00")
                                   '(editedTimestamp)))
          (h2 (beeper-msg-test--msg "hidden" '(time . "2026-11-19 09:00:00")))
          (c (beeper-msg-test--msg "edited" '(time . "2026-11-19 09:01:00")
                                   '(editedTimestamp))))
      (should (equal (beeper-msg-test--render (list a h b h2 c))
                     (concat "── Wednesday, 18 November 2026 ──\n"
                             "Mikko 🚲  10:00\n"
                             "Bring a 15 mm spanner, not 14\n"
                             "Bring a 15 mm spanner, not 14\n"
                             "── Thursday, 19 November 2026 ──\n"
                             "Mikko 🚲  09:01\n"
                             "Bring a 15 mm spanner, not 14\n"))))))

(ert-deftest beeper-msg-test-unread-separator ()
  (let* ((read (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:00:00")
                                     '(sortKey . "100") '(editedTimestamp)))
         (own (beeper-msg-test--msg "own-seen-boolean"
                                    '(time . "2026-11-18 10:01:00")
                                    '(sortKey . "101")))
         (first (beeper-msg-test--msg "notice" '(time . "2026-11-18 10:02:00")
                                      '(sortKey . "102")))
         (second (beeper-msg-test--msg "link-preview"
                                       '(time . "2026-11-18 10:03:00")
                                       '(sortKey . "103")))
         (ctx (beeper-msg-test--ctx :unread-from 100))
         (text (beeper-msg-test--render (list read own first second) ctx)))
    ;; Own messages after the mark do not get the separator, and only
    ;; the first message from someone else does.
    (should (equal (cl-count "── New messages ──" (split-string text "\n")
                             :test #'equal)
                   1))
    (should (string-match-p " ✔\n── New messages ──\nSpoke Counter" text))
    (beeper-msg-test--at ((list read own first second) "── New" ctx)
      (should (eq (beeper-msg-at-point) first))
      (should (equal (beeper-msg-part-at-point) '(separator . unread)))
      (should (eq (get-text-property (point) 'face)
                  'beeper-msg-unread-separator)))
    ;; Printed one at a time, as a redraw would, the result is the same:
    ;; the second message finds the first by looking back past nothing.
    (with-temp-buffer
      (beeper-msg-insert read nil ctx)
      (beeper-msg-insert own read ctx)
      (beeper-msg-insert first own ctx)
      (let ((before (buffer-size)))
        (beeper-msg-insert second first ctx)
        (should-not (string-search "New messages"
                                   (buffer-substring before (point-max))))))
    ;; An unread message right after own ones still gets it.
    (should (string-match-p
             "── New messages ──"
             (beeper-msg-test--render (list read own second) ctx)))
    ;; Nothing is unread when the mark is past every message.
    (should-not (string-search
                 "New messages"
                 (beeper-msg-test--render (list read own first second)
                                          (beeper-msg-test--ctx
                                           :unread-from 103))))
    ;; The separator forces a header even inside a run.
    (let* ((a (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:00:00")
                                    '(sortKey . "100") '(editedTimestamp)))
           (b (beeper-msg-test--msg "edited" '(time . "2026-11-18 10:01:00")
                                    '(sortKey . "101") '(editedTimestamp))))
      (should (string-match-p "── New messages ──\nMikko 🚲  10:01\n"
                              (beeper-msg-test--render (list a b) ctx))))))

(ert-deftest beeper-msg-test-source-note ()
  "A note names the chat a message comes from where it changes."
  (let* ((in (lambda (chat time sort-key)
               (beeper-msg-test--msg "edited" (cons 'time time)
                                     (cons 'id sort-key) (cons 'chatID chat)
                                     (cons 'sortKey sort-key)
                                     '(editedTimestamp))))
         (a (funcall in "wa" "2026-11-18 10:00:00" "100"))
         (b (funcall in "wa" "2026-11-18 10:01:00" "101"))
         (c (funcall in "sg" "2026-11-18 10:02:00" "50"))
         (d (funcall in "sg" "2026-11-19 09:00:00" "51"))
         (e (funcall in "wa" "2026-11-19 09:01:00" "102"))
         (asked nil)
         (ctx (beeper-msg-test--ctx
               :unread-from 101
               :source (lambda (msg)
                         (push (beeper-msg-id msg) asked)
                         (pcase (beeper-msg-chat-id msg)
                           ("wa" (propertize "── WhatsApp ──" 'face 'bold))
                           ("sg" "── Signal ──"))))))
    ;; The first message, then each change of chat; a new day keeps
    ;; the chat, the note comes between the day and the unread
    ;; separators, and it forces a header inside a run.
    (should (equal (beeper-msg-test--render (list a b c d e) ctx)
                   (concat "── Wednesday, 18 November 2026 ──\n"
                           "── WhatsApp ──\n"
                           "Mikko 🚲  10:00\n"
                           "Bring a 15 mm spanner, not 14\n"
                           "Bring a 15 mm spanner, not 14\n"
                           "── Signal ──\n"
                           "Mikko 🚲  10:02\n"
                           "Bring a 15 mm spanner, not 14\n"
                           "── Thursday, 19 November 2026 ──\n"
                           "Mikko 🚲  09:00\n"
                           "Bring a 15 mm spanner, not 14\n"
                           "── WhatsApp ──\n"
                           "── New messages ──\n"
                           "Mikko 🚲  09:01\n"
                           "Bring a 15 mm spanner, not 14\n")))
    ;; It is asked for only where the chat changes.
    (should (equal (sort (delete-dups asked) #'string<)
                   (sort (mapcar #'beeper-msg-id (list a c e)) #'string<)))
    (beeper-msg-test--at ((list a b c) "── Signal" ctx)
      (should (eq (beeper-msg-at-point) c))
      (should (equal (beeper-msg-part-at-point) '(separator . source)))
      ;; The note keeps the faces it was given.
      (beeper-msg-test--goto "── WhatsApp")
      (should (eq (get-text-property (point) 'face) 'bold)))
    ;; No note where the context gives none, or names no chat.
    (should-not (string-search "WhatsApp"
                               (beeper-msg-test--render (list a b c))))
    (should (equal (beeper-msg-test--render
                    (list a c) (beeper-msg-test--ctx :source #'ignore))
                   (beeper-msg-test--render (list a c))))))

;;;; Body kinds

(ert-deftest beeper-msg-test-html-text ()
  (let ((text (beeper-msg-test--body (beeper-msg-test--msg "text-html"))))
    (should (string-match-p "^Step one: loosen the lock nut, then the cone\\.$" text))
    (should (string-match-p "^Guide: hub service :wrench_spin:$" text)))
  (beeper-msg-test--at ((list (beeper-msg-test--msg "text-html")) "hub service")
    (should (equal (get-text-property (point) 'beeper-url)
                   "https://example.org/hub-service"))
    (should (eq (car (beeper-msg-part-at-point)) 'text))))

(ert-deftest beeper-msg-test-deleted ()
  (let ((msg (beeper-msg-test--msg "deleted")))
    (should (string-match-p "  [0-9:]+\nMessage deleted\n\\'"
                            (beeper-msg-test--body msg)))
    (beeper-msg-test--at ((list msg) "Message deleted")
      (should (memq 'beeper-msg-deleted
                    (ensure-list (get-text-property (point) 'face))))
      (should (equal (beeper-msg-part-at-point) (cons 'text msg))))))

(ert-deftest beeper-msg-test-notice-and-untyped ()
  (dolist (name '("notice" "membership" "poll"))
    (let ((msg (beeper-msg-test--msg name)))
      (beeper-msg-test--at ((list msg))
        (forward-line 2)
        (should (equal (beeper-msg-part-at-point) (cons 'text msg)))
        (should (memq 'beeper-msg-notice
                      (ensure-list (get-text-property (point) 'face)))))))
  ;; A stock server's poll is its question alone, with no prefix.
  (should (string-match-p "\nPaint day for the fence\\?\n\\'"
                          (beeper-msg-test--body
                           (beeper-msg-test--msg "poll"))))
  (should (string-match-p "\nOphelia Quill added 🌻 Sunny\n\\'"
                          (beeper-msg-test--body
                           (beeper-msg-test--msg "membership")))))

(ert-deftest beeper-msg-test-hide-membership ()
  "A typed join is drawn only with `beeper-chat-show-membership'.
Not drawn, it passes the unread separator to the message after it."
  (let* ((join (beeper-msg-test--msg "membership" '(type . "MEMBERSHIP")
                                     '(sortKey . "101")))
         (text (beeper-msg-test--msg "edited" '(sortKey . "102") '(id . "after")
                                     '(text . "<p>after the join</p>")))
         (ctx (beeper-msg-test--ctx :unread-from 100))
         (separator-before
          (lambda (needle)
            (let ((out (beeper-msg-test--render (list join text) ctx)))
              (list (string-match-p "added 🌻 Sunny" out)
                    (string-match-p "New messages" out)
                    (string-match-p needle out))))))
    (should (beeper-msg-shown-p join))
    (pcase-let ((`(,joined ,sep ,_) (funcall separator-before "after the join")))
      (should joined)
      (should (< sep joined)))
    (let ((beeper-chat-show-membership nil))
      (should-not (beeper-msg-shown-p join))
      (should (beeper-msg-shown-p text))
      (pcase-let ((`(,joined ,sep ,after)
                   (funcall separator-before "after the join")))
        (should-not joined)
        (should (and sep (< sep after)))))
    ;; Untyped, as a stock server serves it, a join is always drawn.
    (let ((beeper-chat-show-membership nil))
      (should (beeper-msg-shown-p (beeper-msg-test--msg "membership"))))))

(ert-deftest beeper-msg-test-attachment-lines ()
  (pcase-dolist (`(,name . ,line)
                 '(("image" . "[Image] f8a1c3e5-7b9d-4f2a-8c6e-0b1d3f5a7c9e.jpg")
                   ("video" . "[Video 0:12] hub-spin.mp4 3 MB")
                   ("audio" . "[Audio 0:31] clicking-noise.mp3")
                   ("file" . "[File] Café_rota_November.pdf 225 KB")
                   ("sticker" . "[Sticker]")
                   ("gif" . "[GIF]")
                   ("voice" . "[Voice message 0:07]")))
    (let ((msg (beeper-msg-test--msg name)))
      (beeper-msg-test--at ((list msg) line)
        (should (looking-at-p (concat (regexp-quote line) "$")))
        (should (equal (beeper-msg-part-at-point)
                       (cons 'attachment
                             (car (beeper-msg-attachments msg)))))
        (should (keymapp (get-text-property (point) 'keymap)))
        (should (eq (keymap-lookup (get-text-property (point) 'keymap) "RET")
                    #'beeper-msg--activate))
        (should (eq (keymap-lookup (get-text-property (point) 'keymap) "s")
                    #'beeper-msg-save-attachment)))))
  ;; Image sizes, hour-long durations and kilobytes.
  (let ((msg (beeper-msg-test--msg
              "video"
              '(attachments . (((type . "img") (fileName . "p.png")
                                (fileSize . 1258291))
                               ((type . "video") (fileName . "long.mkv")
                                (duration . 3725.4) (fileSize . 348160))
                               ((type . "unknown")))))))
    (should (string-match-p
             (concat "\n\\[Image\\] p\\.png 1\\.2 MB\n"
                     "\\[Video 1:02:05\\] long\\.mkv 340 KB\n"
                     "\\[File\\]\n\\'")
             (beeper-msg-test--body msg)))))

(ert-deftest beeper-msg-test-attachment-name-repeating-text ()
  ;; Without a file name the server gives the message's text as one,
  ;; and a placeholder for media not yet fetched keeps the text: the
  ;; label does not say it again.  A real file name stays.
  (pcase-dolist (`(,text ,file-name ,body)
                 `(("dummybridge\nUnresolved image placeholder\n\
https://www.instagram.com/reel/C0ffee1/"
                    "dummybridge\nUnresolved image placeholder\n\
https://www.instagram.com/reel/C0ffee1/"
                    "\\[Image\\] 55 KB\n\\'")
                   ("<p>Look at <b>this</b></p>" "Look at this"
                    "\nLook at this\n\\[Image\\] 55 KB\n\\'")
                   ("My cat" "cat.jpg"
                    "\nMy cat\n\\[Image\\] cat\\.jpg 55 KB\n\\'")
                   (nil "Caption for file test.txt"
                    "\n\\[Image\\] Caption for file test\\.txt 55 KB\n\\'")))
    (let ((msg (beeper-msg-test--msg
                "image" (cons 'text text)
                `(attachments . (((type . "img") (fileName . ,file-name)
                                  (fileSize . 56320)))))))
      (should (string-match-p body (beeper-msg-test--body msg)))
      ;; The message's details still give the name.
      (should (string-search
               (concat "] " file-name)
               (beeper-msg--attachment-label
                (car (beeper-msg-attachments msg))))))))

(ert-deftest beeper-msg-test-summary ()
  "A message on one line, or its attachment described, or nil."
  (let ((msg (lambda (&rest fields)
               (beeper-api-msg (append fields '((id . "m") (chatID . "c")
                                                (sortKey . "1")))))))
    (should (equal (beeper-msg-summary
                    (funcall msg '(text . "Two\n  lines")))
                   "Two lines"))
    (should (equal (beeper-msg-summary
                    (funcall msg '(text . "<b>Bold</b> &amp; plain")))
                   "Bold & plain"))
    (should (equal (beeper-msg-summary
                    (funcall msg '(attachments ((type . "img")))))
                   "[Photo]"))
    (should (equal (beeper-msg-summary
                    (funcall msg '(poll (question . "Lunch\n at one?"))))
                   "[Poll] Lunch at one?"))
    ;; The server keeps a deleted message's text.
    (should (equal (beeper-msg-summary
                    (funcall msg '(text . "Gone") '(isDeleted . t)))
                   "Message deleted"))
    (should-not (beeper-msg-summary (funcall msg)))))

(ert-deftest beeper-msg-test-reaction-summary ()
  "A reaction is worded as Beeper Desktop words it in the chat list."
  (cl-flet ((reaction (key &rest linked)
              (let ((msg (beeper-api-msg '((id . "r") (chatID . "c") (type . "REACTION")
                                           (senderID . "u1") (isHidden . t)
                                           (linkedMessageID . "m")))))
                (when linked
                  (setf (beeper-msg-linked msg)
                        (beeper-api-msg
                         (append linked
                                 `((id . "m") (chatID . "c")
                                   (reactions ((participantID . "u1")
                                               (reactionKey . ,key)
                                               (emoji . t))))))))
                msg)))
    (should (equal (beeper-msg-reaction-summary
                    (reaction "👍" '(text . "<p>Tak bez problemu</p>")) "You")
                   "You liked \"Tak bez problemu\""))
    (should (equal (beeper-msg-reaction-summary
                    (reaction "😮" '(text . "hi")) nil)
                   "reacted 😮 to \"hi\""))
    (should (equal (beeper-msg-reaction-summary
                    (reaction "❤️" '(isSender . t) '(attachments ((type . "img"))))
                    "Ann")
                   "Ann loved your photo"))
    (should (equal (beeper-msg-reaction-summary
                    (reaction "👍" '(attachments ((type . "audio")))) nil)
                   "liked an audio file"))
    (should (equal (beeper-msg-reaction-summary
                    (reaction "👍" '(attachments ((type . "audio") (isVoiceNote . t))))
                    nil)
                   "liked a voice note"))
    ;; The server keeps a deleted message's text.
    (should (equal (beeper-msg-reaction-summary
                    (reaction "👍" '(text . "gone") '(isDeleted . t)) "You")
                   "You liked a message"))
    ;; Before the message reacted to is fetched.
    (should (equal (beeper-msg-reaction-summary (reaction "👍") "You")
                   "You reacted to a message"))
    ;; Two reactions of the sender: which is this one is not known.
    (let ((msg (reaction "👍" '(text . "hi"))))
      (push (beeper-api--reaction '((participantID . "u1") (reactionKey . "👎")
                                    (emoji . t)))
            (beeper-msg-reactions (beeper-msg-linked msg)))
      (should (equal (beeper-msg-reaction-summary msg nil)
                     "reacted to \"hi\"")))
    ;; Without variation selector, or with a skin tone, the verb holds.
    (should (equal (beeper-msg-reaction-summary (reaction "❤" '(text . "hi")) nil)
                   "loved \"hi\""))
    (should (equal (beeper-msg-reaction-summary (reaction "👍🏽" '(text . "hi")) nil)
                   "liked \"hi\""))
    ;; Your own reaction may be under another of your IDs.
    (let ((msg (beeper-api-msg '((id . "r") (chatID . "c") (type . "REACTION")
                                 (senderID . "@me:beeper.com") (isSender . t)
                                 (isHidden . t) (linkedMessageID . "m"))))
          (chat (beeper-api-chat '((id . "c") (accountID . "a")
                                   (participants (items ((id . "me-on-net")
                                                         (isSelf . t))))))))
      (setf (beeper-msg-linked msg)
            (beeper-api-msg '((id . "m") (chatID . "c") (text . "hi")
                              (reactions ((participantID . "me-on-net")
                                          (reactionKey . "👍") (emoji . t))))))
      (should (equal (beeper-msg-reaction-summary msg "You" chat)
                     "You liked \"hi\"")))))

(ert-deftest beeper-msg-test-voice-transcript ()
  (let ((msg (beeper-msg-test--msg "voice")))
    (should (string-match-p
             "\n\\[Voice message 0:07\\]\nHeya, on my way, there in ten minutes\n\\'"
             (beeper-msg-test--body msg)))
    (beeper-msg-test--at ((list msg) "Heya")
      (should (eq (car (beeper-msg-part-at-point)) 'attachment))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-transcript)))))

(ert-deftest beeper-msg-test-link-preview ()
  (let ((msg (beeper-msg-test--msg "link-preview")))
    (beeper-msg-test--at
        ((list msg)
         "🔗 Tyre pressure calculator — https://example.org/tyre-pressure\n")
      (should (equal (beeper-msg-part-at-point)
                     '(link . "https://example.org/tyre-pressure")))
      (should (button-at (point)))
      (should (equal (get-text-property (point) 'beeper-url)
                     "https://example.org/tyre-pressure")))))

(ert-deftest beeper-msg-test-reply ()
  (let* ((msg (beeper-msg-test--msg "reply"))
         (target (beeper-msg-test--msg "text-plain-newlines")))
    ;; Unknown target.
    (beeper-msg-test--at ((list msg) "↳ Reply to an earlier message\nLovely")
      (should (equal (beeper-msg-part-at-point) '(reply . "9135")))
      (should (eq (keymap-lookup (get-text-property (point) 'keymap) "RET")
                  #'beeper-msg--activate))
      (let ((goto nil))
        (cl-letf (((symbol-function 'beeper-chat-goto-message)
                   (lambda (id) (setq goto id))))
          (beeper-msg--activate))
        (should (equal goto "9135"))))
    ;; Known target: name and a one-line preview, cut to the width.
    (let ((ctx (beeper-msg-test--ctx
                :reply-target (lambda (id) (and (equal id "9135") target)))))
      (beeper-msg-test--at ((list msg) "↳ " ctx)
        (let ((line (buffer-substring-no-properties (point) (pos-eol))))
          (should (string-prefix-p "↳ Éva Øberg: Market list: - milk & cheese"
                                   line))
          (should (string-suffix-p "…" line))
          ;; Beside the margin, in the 80 columns of a buffer that
          ;; keeps no width.
          (should (= (string-width line) (- 80 beeper-msg-body-indent))))))
    ;; Target with only an attachment, or deleted.
    (should (string-search
             "↳ Éva Øberg: [Image]\n"
             (beeper-msg-test--body
              msg (beeper-msg-test--ctx
                   :reply-target
                   (lambda (_) (beeper-msg-test--msg "image"))))))
    (should (string-search
             "↳ Wheel Wizard 03: Message deleted\n"
             (beeper-msg-test--body
              msg (beeper-msg-test--ctx
                   :reply-target
                   (lambda (_) (beeper-msg-test--msg "deleted"))))))))

(ert-deftest beeper-msg-test-poll-patched ()
  (let* ((msg (beeper-msg-test--msg "poll-patched"))
         (ctx (beeper-msg-test--ctx))
         (body (beeper-msg-test--body msg ctx)))
    (should (string-match-p
             (concat "\nPaint day for the fence\\?\n"
                     "◉ Saturday  2\n◯ Sunday  1\n◯ Next weekend  0\n\\'")
             body))
    (beeper-msg-test--at ((list msg) "◉ Saturday" ctx)
      (should (equal (beeper-msg-part-at-point) (cons 'poll msg)))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-poll-self))
      (beeper-msg-test--goto "Paint day")
      (should (equal (beeper-msg-part-at-point) (cons 'poll msg)))
      (should (eq (key-binding "v") #'beeper-msg-poll-voters))
      (should (equal (beeper-msg-test--capture-messages (beeper-msg-poll-voters))
                     '("Saturday: 2 (Neighbour Two, Alice); Sunday: 1 (Neighbour Five); Next weekend: 0"))))
    ;; Final polls say so; nobody's vote is the user's.
    (setf (beeper-poll-final-p (beeper-msg-poll msg)) t)
    (should (string-match-p "\nPaint day for the fence\\? (closed)\n◯ Saturday  2\n"
                            (beeper-msg-test--body
                             msg (beeper-msg-test--ctx :self-ids '("@x:y")))))))

(ert-deftest beeper-msg-test-reactions ()
  (let ((msg (beeper-msg-test--msg "reactions")))
    (should (string-match-p "\n🎉 1  🔥 1  :wrench_spin: 1\n\\'"
                            (beeper-msg-test--body msg)))
    (beeper-msg-test--at ((list msg) "🎉")
      (should (equal (beeper-msg-part-at-point) (cons 'reactions msg)))
      (should (memq 'beeper-msg-reaction-self
                    (ensure-list (get-text-property (point) 'face))))
      (beeper-msg-test--goto "🔥")
      (should-not (memq 'beeper-msg-reaction-self
                        (ensure-list (get-text-property (point) 'face))))
      (should (equal (beeper-msg-test--capture-messages (beeper-msg--activate))
                     '("🎉 Alice; 🔥 Wheel Wizard 01; :wrench_spin: Wheel Wizard 02")))))
  ;; Several people with one key are counted together.
  (let ((msg (beeper-msg-test--msg
              "reactions"
              '(reactions . (((participantID . "@a:x") (reactionKey . "👍")
                              (emoji . t))
                             ((participantID . "@b:x") (reactionKey . "❤️")
                              (emoji . t))
                             ((participantID . "@c:x") (reactionKey . "👍")
                              (emoji . t)))))))
    (should (string-match-p "\n👍 2  ❤️ 1\n\\'" (beeper-msg-test--body msg)))))

;;;; Trailer and send status

(ert-deftest beeper-msg-test-send-status ()
  (pcase-dolist (`(,name ,status)
                 '(("own-pending" sending)
                   ("own-seen-boolean" read)
                   ("own-seen-timestamp" read)
                   ("own-sent-seen-map" read)
                   ("reactions-viber" sent)))
    (let ((msg (beeper-msg-test--msg name))
          (symbol (alist-get status beeper-msg-status-symbols)))
      (should (string-match-p (concat " " symbol "\n\\'")
                              (beeper-msg-test--body msg)))
      (beeper-msg-test--at ((list msg))
        (goto-char (point-max))
        (search-backward symbol)
        (should (equal (beeper-msg-part-at-point) (cons 'status msg)))
        (should (eq (get-text-property (point) 'beeper-msg-status) status))
        (should (equal (get-text-property (point) 'help-echo)
                       (capitalize (symbol-name status))))
        (should (eq (get-text-property (point) 'face) 'beeper-msg-trailer)))))
  ;; Seen only by the user's other device is not read.
  (should (string-match-p
           " ✓\n\\'"
           (beeper-msg-test--body
            (beeper-msg-test--msg
             "own-sent-seen-map"
             `(seen . ((,(intern beeper-msg-test--self) . t)))))))
  ;; Others' messages have no status.
  (let ((body (beeper-msg-test--body (beeper-msg-test--msg "edited"))))
    (pcase-dolist (`(,_ . ,symbol) beeper-msg-status-symbols)
      (should-not (string-search symbol body))))
  ;; A status with no symbol is shown as its name.
  (let ((beeper-msg-status-symbols nil))
    (should (string-match-p " sending\n\\'"
                            (beeper-msg-test--body
                             (beeper-msg-test--msg "own-pending"))))))

(ert-deftest beeper-msg-test-failed-status ()
  (let ((msg (beeper-msg-test--msg "own-failed")))
    (should (string-match-p
             "\nAre you there yet\\? ⛔ Could not reach the network\n\\'"
             (beeper-msg-test--body msg)))
    (beeper-msg-test--at ((list msg) "⛔")
      (should (equal (beeper-msg-part-at-point) (cons 'status msg)))
      (should (eq (get-text-property (point) 'beeper-msg-status) 'failed))
      (should (equal (get-text-property (point) 'help-echo)
                     "Failed: Could not reach the network"))
      (should (eq (get-text-property (point) 'face) 'beeper-msg-failed))
      (should (eq (keymap-lookup (get-text-property (point) 'keymap) "RET")
                  #'beeper-msg--activate))
      (let ((retried nil))
        (let ((beeper-msg-retry-function (lambda (m) (setq retried m))))
          (beeper-msg--activate))
        (should (eq retried msg)))
      (let ((beeper-msg-retry-function nil))
        (should (string-match-p "Could not reach the network"
                                (car (beeper-msg-test--capture-messages
                                      (beeper-msg--activate))))))))
  (should (string-search
           "⛔ Permanently refused"
           (beeper-msg-test--body
            (beeper-msg-test--msg
             "own-failed" '(sendStatus . ((status . "FAIL_PERMANENT")
                                          (message . "Permanently refused"))))))))

(ert-deftest beeper-msg-test-public-status ()
  "The status in words, through the context at a message."
  (pcase-dolist (`(,name ,status ,words)
                 '(("own-pending" sending "Sending")
                   ("own-sent-seen-map" read
                    "Read by Neighbour Three, Neighbour Two")
                   ("own-failed" failed "Failed: Could not reach the network")
                   ("reactions-viber" sent "Sent")))
    (let ((msg (beeper-msg-test--msg name))
          (ctx (beeper-msg-test--ctx)))
      (beeper-msg-test--at ((list msg) nil ctx)
        (goto-char (point-max))
        (backward-char)
        (should (eq (beeper-msg-context-at (point)) ctx))
        (should (eq (beeper-msg-status msg (beeper-msg-context-at (point)))
                    status))
        (should (equal (beeper-msg-describe-status
                        msg (beeper-msg-context-at (point)))
                       words))
        ;; Activating the status says the same; a failed one retries.
        (unless (eq status 'failed)
          (search-backward (alist-get status beeper-msg-status-symbols))
          (should (equal (beeper-msg-test--capture-messages (beeper-msg--activate))
                         (list words)))))))
  (with-temp-buffer
    (insert "not a message")
    (should-not (beeper-msg-context-at (point-min)))))

(ert-deftest beeper-msg-test-trailer-placement ()
  ;; The trailer joins the last line, whatever part it is, and stands
  ;; alone when there is no body.
  (should (string-match-p
           "\n❤️ 1 ✓\n\\'"
           (beeper-msg-test--body (beeper-msg-test--msg "reactions-viber"))))
  (should (string-match-p
           "  [0-9:]+\n✓\n\\'"
           (beeper-msg-test--body
            (beeper-msg-test--msg "own-seen-boolean" '(text) '(seen)))))
  (should (string-match-p
           "\n\\[Sticker\\] ✏️ ✓\n\\'"
           (beeper-msg-test--body
            (beeper-msg-test--msg "sticker" '(isSender . t)
                                  '(editedTimestamp . "2026-11-18T19:02:00.000Z"))))))

;;;; Opening and saving attachments

(defmacro beeper-msg-test--with-resolver (&rest body)
  "Run BODY with `beeper-api-resolve-asset' recording its calls.
The variables `resolved-url', `resolve-then' and `resolve-else' are
bound to the last call's arguments, and `opened' to the last (FILE
MIME) `beeper-open-file-function' got."
  `(let* ((resolved-url nil) (resolve-then nil) (resolve-else nil)
          (opened nil)
          (beeper-open-file-function
           (lambda (file mime) (setq opened (list file mime)))))
     (cl-letf (((symbol-function 'beeper-api-resolve-asset)
                (cl-function
                 (lambda (url &key then else)
                   (setq resolved-url url resolve-then then
                         resolve-else else)))))
       (prog1 (progn ,@body)
         (ignore resolved-url resolve-then resolve-else opened)))))

(defmacro beeper-msg-test--with-dir (&rest body)
  "Run BODY with `dir' bound to a new directory.
It is deleted afterwards, as are the links to opened attachments."
  (declare (indent 0) (debug t))
  `(let ((dir (make-temp-file "beeper-msg-test" t))
         (beeper-msg--open-dir nil))
     (unwind-protect (progn ,@body)
       (delete-directory dir t)
       (when beeper-msg--open-dir
         (delete-directory beeper-msg--open-dir t)))))

(defun beeper-msg-test--progress ()
  "Return the progress overlays in the current buffer."
  (cl-remove-if-not (lambda (o) (overlay-get o 'after-string))
                    (overlays-in (point-min) (point-max))))

(ert-deftest beeper-msg-test-open-attachment ()
  ;; Progress shows while it downloads and goes once it has come or
  ;; failed.
  (beeper-msg-test--at ((list (beeper-msg-test--msg "video")) "[Video")
    (beeper-msg-test--with-resolver
     (beeper-msg--activate)
     (should (equal resolved-url
                    "mxc://example.invalid/VidHubSpinW3e5R7t9Y1u3I5"))
     (let ((ov (car (beeper-msg-test--progress))))
       (should ov)
       (should (equal (overlay-get ov 'after-string) " downloading…"))
       (should (= (overlay-start ov) (pos-bol)))
       (should (= (overlay-end ov) (pos-eol))))
     (should-error (beeper-msg-open-attachment) :type 'user-error)
     (funcall resolve-then "/tmp/beeper-test/hub-spin.mp4")
     (should-not (beeper-msg-test--progress))
     (should (equal opened '("/tmp/beeper-test/hub-spin.mp4" "video/mp4")))
     (setq opened nil)
     (beeper-msg-open-attachment)
     (should (beeper-msg-test--progress))
     (should (string-match-p "Could not download .*No file returned"
                             (car (beeper-msg-test--capture-messages
                                   (funcall resolve-else
                                            (beeper-api-error--make
                                             :kind 'parse
                                             :message "No file returned"))))))
     (should-not (beeper-msg-test--progress))
     (should-not opened)))
  ;; The server's copy has no extension and the Viber image has no MIME
  ;; type: the opener gets a link named after the attachment.
  (beeper-msg-test--with-dir
    (let ((src (expand-file-name "VbImgQ2w4E6r8T0y1U3i5O7p9A2s4D6f8G0h" dir)))
      (with-temp-file src (insert "data"))
      (beeper-msg-test--at ((list (beeper-msg-test--msg "image")) "[Image")
        (beeper-msg-test--with-resolver
         (beeper-msg-open-attachment)
         (funcall resolve-then src)
         (should (equal (file-name-nondirectory (car opened))
                        "f8a1c3e5-7b9d-4f2a-8c6e-0b1d3f5a7c9e.jpg"))
         (should-not (file-symlink-p (car opened)))
         (should (equal (cadr opened) "image/jpeg"))
         (should (equal (with-temp-buffer
                          (insert-file-contents (car opened))
                          (buffer-string))
                        "data")))))))

(ert-deftest beeper-msg-test-progress-before-trailer ()
  ;; The progress text goes right after the label, not inside it or
  ;; after a trailer or transcript, with point on the label, on the
  ;; transcript, or on the part's final newline after the trailer.
  (pcase-dolist (`(,name ,label ,at)
                 '(("video" "[Video 0:12] hub-spin.mp4 3 MB" "hub-spin")
                   ("video" "[Video 0:12] hub-spin.mp4 3 MB" "✓\n")
                   ("voice" "[Voice message 0:07]" "Voice")
                   ("voice" "[Voice message 0:07]" "Heya")
                   ("voice" "[Voice message 0:07]" "✓\n")))
    (let ((msg (beeper-msg-test--msg name '(isSender . t))))
      (beeper-msg-test--at ((list msg))
        (let* ((beg (beeper-msg-test--goto label))
               (end (+ beg (length label))))
          (goto-char (point-min))
          (search-forward at)
          (unless (string-suffix-p "\n" at)
            (goto-char (match-beginning 0)))
          (when (string-suffix-p "\n" at)
            (backward-char))
          (should (eq (car (beeper-msg-part-at-point)) 'attachment))
          (beeper-msg-test--with-resolver
           (beeper-msg-open-attachment)
           (let ((ov (car (beeper-msg-test--progress))))
             (should ov)
             (should (= (overlay-start ov) beg))
             (should (= (overlay-end ov) end)))))))))

(defmacro beeper-msg-test--with-local-file (&rest body)
  "Run BODY with `file' bound to a file named \"my notes.txt\".
`url' is bound to its file URL.  The server is on this machine."
  (declare (indent 0) (debug t))
  `(beeper-msg-test--with-dir
     (let* ((file (expand-file-name "my notes.txt" dir))
            (url (concat "file://" (string-replace " " "%20" file))))
       (cl-letf (((symbol-function 'beeper-api-local-p) (lambda () t)))
         (with-temp-file file (insert "notes"))
         ,@body))))

(defun beeper-msg-test--file-msg (url)
  "Return a message with a file attachment at URL."
  (beeper-msg-test--msg
   "file" `(attachments . (((type . "unknown")
                            (fileName . "notes.txt")
                            (srcURL . ,url))))))

(ert-deftest beeper-msg-test-server-file-on-another-machine ()
  "A file of a server elsewhere is fetched from it, never taken from here."
  (beeper-msg-test--with-local-file
    (dolist (src (list url file))
      (let ((att (car (beeper-msg-attachments (beeper-msg-test--file-msg src))))
            (got nil))
        (cl-letf (((symbol-function 'beeper-api-local-p) #'ignore))
          (beeper-msg-test--with-resolver
           (beeper-msg-attachment-file att (lambda (f) (setq got f)) #'ignore)
           (should-not got)
           (should (equal resolved-url (if (equal src file)
                                           (concat "file://" file)
                                         url)))))))))

(ert-deftest beeper-msg-test-save-attachment ()
  (beeper-msg-test--with-dir
    (let ((src (expand-file-name "blob" dir))
          (target-dir (expand-file-name "out" dir)))
      (with-temp-file src (insert "pdf"))
      (make-directory target-dir)
      (beeper-msg-test--at ((list (beeper-msg-test--msg "file")) "[File")
        (beeper-msg-test--with-resolver
         (cl-letf (((symbol-function 'read-file-name)
                    (lambda (&rest _) target-dir)))
           (call-interactively #'beeper-msg-save-attachment))
         (should (beeper-msg-test--progress))
         (should (string-prefix-p
                  "Saved "
                  (car (beeper-msg-test--capture-messages
                        (funcall resolve-then src)))))
         (should-not (beeper-msg-test--progress))))
      (let ((saved (expand-file-name "Café_rota_November.pdf" target-dir)))
        (should (file-exists-p saved))
        (should (equal (with-temp-buffer
                         (insert-file-contents saved)
                         (buffer-string))
                       "pdf"))))))

(ert-deftest beeper-msg-test-attachment-file-names ()
  ;; Without a file name the server gives the message's text, which can
  ;; run over lines and end in a link with a slash: the name is never
  ;; just an extension.
  (pcase-dolist (`(,file-name ,mime ,wanted)
                 '(("photo.jpg" "image/jpeg" "photo.jpg")
                   ("dir/photo.jpg" nil "photo.jpg")
                   ("IMG_1" "image/jpeg" "IMG_1.jpeg")
                   ("dummybridge\nUnresolved image placeholder\n\
https://www.instagram.com/reel/C0ffee1/" "image/jpeg" "C0ffee1.jpeg")
                   ("/" "image/jpeg" "attachment.jpeg")
                   (" \n" "image/jpeg" "attachment.jpeg")
                   ("Two lines\nno slash" "video/mp4" "Two lines no slash.mp4")
                   (nil "image/jpeg" "attachment.jpeg")
                   ("noext" nil nil)))
    (should (equal (beeper-msg--wanted-name
                    (beeper-api--attachment
                     `((fileName . ,file-name) (mimeType . ,mime))))
                   wanted)))
  ;; Saving offers that name.
  (let ((msg (beeper-msg-test--msg
              "image" '(attachments . (((type . "img")
                                        (fileName . "Caption\nhttps://x.example/p/Q1/")
                                        (mimeType . "image/jpeg")
                                        (srcURL . "mxc://x/y"))))))
        (offered nil))
    (beeper-msg-test--at ((list msg) "[Image")
      (beeper-msg-test--with-resolver
       (cl-letf (((symbol-function 'read-file-name)
                  (lambda (_prompt _dir _default _mustmatch initial)
                    (setq offered initial)
                    (user-error "Stop"))))
         (should-error (beeper-msg-save-attachment) :type 'user-error))))
    (should (equal offered "Q1.jpeg"))))

(ert-deftest beeper-msg-test-wanted-name-from-the-file ()
  "With neither an extension nor a MIME type, the file's first bytes name it."
  (beeper-msg-test--with-dir
    (let ((jpeg (expand-file-name "AQDg" dir))
          (text (expand-file-name "notes" dir))
          (att (beeper-api--attachment
                '((type . "img") (fileName . "8ca1328a3da3") (mimeType . "")))))
      (let ((coding-system-for-write 'binary))
        (write-region "\377\330\377\340\0\20JFIF\0" nil jpeg nil 'quiet))
      (write-region "plain text" nil text nil 'quiet)
      (should (equal (beeper-msg--wanted-name att jpeg) "8ca1328a3da3.jpg"))
      (should (equal (beeper-msg--name-needed jpeg att) "8ca1328a3da3.jpg"))
      (should-not (beeper-msg--wanted-name att text))
      (should-not (beeper-msg--wanted-name att)))))

(ert-deftest beeper-msg-test-attachment-file ()
  "The local file of an attachment, downloaded and named after it."
  (beeper-msg-test--with-dir
    (let ((att (car (beeper-msg-attachments (beeper-msg-test--msg "image"))))
          (src (expand-file-name "VbImgQ2w4E6r8T0y1U3i5O7p9A2s4D6f8G0h" dir))
          (beeper-report-functions nil)
          (got nil))
      (beeper-msg-test--with-resolver
       (with-temp-file src (insert "data"))
       (should (beeper-msg-attachment-file att (lambda (file) (setq got file))))
       (should (equal resolved-url (beeper-attachment-src-url att)))
       (should-not got)
       (funcall resolve-then src)
       (should (equal (file-name-nondirectory got)
                      "f8a1c3e5-7b9d-4f2a-8c6e-0b1d3f5a7c9e.jpg"))
       (should (equal (with-temp-buffer (insert-file-contents got)
                                        (buffer-string))
                      "data"))
       ;; A picture already fetched for display is not fetched again.
       (setq resolved-url nil got nil)
       (let ((beeper-image--files (make-hash-table :test #'equal)))
         (puthash (beeper-attachment-src-url att) src beeper-image--files)
         (should-not (beeper-msg-attachment-file att (lambda (file) (setq got file)))))
       (should-not resolved-url)
       (should (string-suffix-p ".jpg" got))
       ;; A failure goes to ELSE when given, else to `beeper-report'.
       (let ((err (beeper-api-error--make :kind 'parse
                                          :message "No file returned"))
             (failed nil))
         (beeper-msg-attachment-file att #'ignore
                                     (lambda (e) (setq failed e)))
         (should (equal (beeper-msg-test--capture-messages
                         (funcall resolve-else err))
                        nil))
         (should (eq failed err))
         (beeper-msg-attachment-file att #'ignore)
         (should (string-match-p
                  "Could not download \\[Image\\].*No file returned"
                  (car (beeper-msg-test--capture-messages
                        (funcall resolve-else err))))))))))

(ert-deftest beeper-msg-test-attachment-file-local-and-missing ()
  "A local file is given at once; an attachment without a file fails."
  (beeper-msg-test--with-local-file
    (let ((local (car (beeper-msg-attachments (beeper-msg-test--file-msg url))))
          (stale (car (beeper-msg-attachments
                       (beeper-msg-test--file-msg
                        "file:///nonexistent/beeper/notes.txt"))))
          (none (car (beeper-msg-attachments
                      (beeper-msg-test--msg
                       "file" '(attachments . (((type . "unknown")
                                                (fileName . "x.txt"))))))))
          (got nil)
          (failed nil))
      (beeper-msg-test--with-resolver
       (should-not (beeper-msg-attachment-file local (lambda (f) (setq got f))))
       (should-not resolved-url)
       (should (equal got file))
       (setq got nil)
       (should-not (beeper-msg-attachment-file stale (lambda (f) (setq got f))
                                               (lambda (e) (setq failed e))))
       (should-not resolved-url)
       (should-not got)
       (should (string-search "/nonexistent/beeper/notes.txt"
                              (beeper-api-error-message failed)))
       (should-not (beeper-msg-attachment-file none #'ignore
                                               (lambda (e) (setq failed e))))
       (should-not resolved-url)
       (should (equal (beeper-api-error-message failed)
                      "The attachment has no file"))))))

(ert-deftest beeper-msg-test-not-on-attachment ()
  (beeper-msg-test--at ((list (beeper-msg-test--msg "edited")) "Bring")
    (should-error (beeper-msg-open-attachment) :type 'user-error)
    (should-error (beeper-msg-save-attachment) :type 'user-error)
    (should-error (beeper-msg--activate) :type 'user-error)))

(ert-deftest beeper-msg-test-open-file-default ()
  (let ((visited nil) (command nil))
    (cl-letf (((symbol-function 'find-file) (lambda (f) (setq visited f)))
              ((symbol-function 'make-process)
               (lambda (&rest args)
                 (should (eq (plist-get args :connection-type) 'pipe))
                 (setq command (car (last (plist-get args :command))))))
              ((symbol-function 'mailcap-parse-mailcaps) #'ignore)
              ((symbol-function 'mailcap-mime-info)
               (lambda (mime &rest _)
                 (pcase mime
                   ("video/mp4" "player '%s' --fs")
                   ("application/pdf" "reader")
                   ("text/plain" "pager %s")
                   ("application/zip" 'mailcap-save-binary-file)))))
      (dolist (case '(("/tmp/a.txt" "text/plain")
                      ("/tmp/a.zip" "application/zip")
                      ("/tmp/a.bin" "application/x-unknown")
                      ("/tmp/a.bin" nil)))
        (setq visited nil command nil)
        (apply #'beeper-open-file-default case)
        (should (equal visited (car case)))
        (should-not command))
      (when (image-supported-file-p "/tmp/a.png")
        (setq visited nil)
        (beeper-open-file-default "/tmp/a.png" "image/png")
        (should (equal visited "/tmp/a.png")))
      (setq visited nil command nil)
      (beeper-open-file-default "/tmp/my clip.mp4" "video/mp4")
      (should-not visited)
      (should (equal command
                     (concat "player "
                             (shell-quote-argument "/tmp/my clip.mp4")
                             " --fs")))
      (setq visited nil command nil)
      (beeper-open-file-default "/tmp/a.pdf" "application/pdf")
      (should-not visited)
      (should (equal command "reader /tmp/a.pdf")))))

;;;; Speed

(ert-deftest beeper-msg-test-speed ()
  ;; 300 fixture messages took about 6 ms byte-compiled and 40 ms
  ;; interpreted; the bound is loose so that a slow machine passes.
  (let* ((names '("text-html" "video" "audio" "link-preview" "reactions"
                  "edited" "notice" "own-sent-seen-map" "voice" "file"
                  "reply" "text-plain-newlines"))
         (msgs (cl-loop for i below 300
                        for name = (nth (% i (length names)) names)
                        collect (beeper-msg-test--msg
                                 name
                                 (cons 'timestamp
                                       (format-time-string
                                        "%FT%T.000Z" (+ 1790000000 (* i 97)) t))
                                 (cons 'sortKey (number-to-string i)))))
         (start (float-time)))
    (with-temp-buffer
      (beeper-msg-test--insert msgs (beeper-msg-test--ctx :unread-from 200)))
    (should (< (- (float-time) start) 1.0))))

(provide 'beeper-msg-test)

;;; beeper-msg-test.el ends here
