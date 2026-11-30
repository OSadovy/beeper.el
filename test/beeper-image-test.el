;;; beeper-image-test.el --- Tests for beeper-image  -*- lexical-binding: t; -*-

;;; Commentary:

;; Image objects are built without a display, so these tests run in
;; batch: they check what an object is and when it changes, not how
;; it looks.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-image)
(require 'beeper-msg)
(require 'beeper-chat)
(require 'beeper-info)
(require 'beeper-notify)

(defconst beeper-image-test--png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
  "A one-pixel PNG picture.")

(defmacro beeper-image-test--with (&rest body)
  "Run BODY with empty image tables and a directory `dir'.
It holds the picture `png', a.png, its copy `png2', b.png, and `odd',
a file that is no picture.  Media URLs resolve through `resolve', a
list of (URL THEN ELSE) the test answers itself.  A column is 10
pixels wide, a line 20 high."
  (declare (indent 0) (debug t))
  `(let* ((dir (file-name-as-directory (make-temp-file "beeper-image-test" t)))
          (png (expand-file-name "a.png" dir))
          (png2 (expand-file-name "b.png" dir))
          (odd (expand-file-name "odd.bin" dir))
          (resolve nil)
          (beeper-image--objects (make-hash-table :test #'equal))
          (beeper-image--avatar-sources (make-hash-table :test #'equal))
          (beeper-image--files (make-hash-table :test #'equal))
          (beeper-image--waiting (make-hash-table :test #'equal))
          (beeper-image--data-dir nil))
     (ignore resolve)
     (let ((coding-system-for-write 'binary))
       (with-temp-file png
         (set-buffer-multibyte nil)
         (insert beeper-image-test--png)))
     (copy-file png png2)
     (with-temp-file odd (insert "not a picture"))
     (unwind-protect
         (cl-letf (((symbol-function 'beeper-api-local-p) (lambda () t))
                   ((symbol-function 'beeper-image--char-width) (lambda () 10))
                   ((symbol-function 'beeper-image--char-height) (lambda () 20))
                   ((symbol-function 'beeper-api-resolve-asset)
                    (lambda (url &rest keys)
                      (push (list url (plist-get keys :then)
                                  (plist-get keys :else))
                            resolve))))
           ,@body)
       (delete-directory dir t)
       (when (and beeper-image--data-dir
                  (file-directory-p beeper-image--data-dir))
         (delete-directory beeper-image--data-dir t)))))

(ert-deftest beeper-image-test-fit ()
  (beeper-image-test--with
    ;; The limit is 400 by 200 pixels.
    (should (equal (beeper-image-fit 800 400 '(40 . 10)) '(400 . 200)))
    (should (equal (beeper-image-fit 800 800 '(40 . 10)) '(200 . 200)))
    (should (equal (beeper-image-fit 1600 400 '(40 . 10)) '(400 . 100)))
    ;; The height is a whole number of lines, the width follows it.
    (should (equal (beeper-image-fit 300 130 '(40 . 10)) '(277 . 120)))
    (should (equal (beeper-image-fit 300 109 '(40 . 10)) '(275 . 100)))
    (should (equal (beeper-image-fit 800 395 '(40 . 10)) '(400 . 200)))
    ;; Small pictures are not enlarged beyond a line.
    (should (equal (beeper-image-fit 30 20 '(40 . 10)) '(30 . 20)))
    (should (equal (beeper-image-fit 30 5 '(40 . 10)) '(120 . 20)))
    ;; Unknown sizes take the height of the limit.
    (should (equal (cdr (beeper-image-fit nil nil '(40 . 10))) 200))
    (should (equal (beeper-image-avatar-columns 2) 4))
    (should (equal (beeper-image-avatar-columns 1) 2))))

(ert-deftest beeper-image-test-initials-and-color ()
  (should (equal (beeper-image-initials "Anna Bell") "AB"))
  (should (equal (beeper-image-initials "mikko") "M"))
  (should (equal (beeper-image-initials "Anna van der Bell") "AB"))
  (should (equal (beeper-image-initials "Éva Øberg") "ÉØ"))
  (should (equal (beeper-image-initials "🚲") "?"))
  (should (equal (beeper-image-initials nil) "?"))
  (should (equal (beeper-image--color "a") (beeper-image--color "a")))
  (should (seq-contains-p beeper-image--palette (beeper-image--color nil))))

(ert-deftest beeper-image-test-fetch-local ()
  (beeper-image-test--with
    (let ((got nil))
      ;; A file on a local server is used where it is.
      (beeper-image-fetch (concat "file://" png) (lambda (f) (push f got)))
      (should (equal got (list png)))
      (should (equal (beeper-image-cached-file (concat "file://" png)) png))
      (beeper-image-fetch png (lambda (f) (push f got)))
      (should (equal (car got) png))
      (should-not resolve)
      ;; A missing file fails, and is not tried again.
      (beeper-image-fetch "/nowhere/x.png" (lambda (f) (push (list f) got)))
      (should (equal (car got) '(nil)))
      (should (eq (gethash "/nowhere/x.png" beeper-image--files) 'failed))
      (beeper-image-fetch nil (lambda (f) (push (list f) got)))
      (should (equal (car got) '(nil))))))

(ert-deftest beeper-image-test-fetch-media ()
  (beeper-image-test--with
    (let ((got nil))
      ;; Two requests for one URL ask the server once.
      (beeper-image-fetch "mxc://x/1" (lambda (f) (push (cons 1 f) got)))
      (beeper-image-fetch "mxc://x/1" (lambda (f) (push (cons 2 f) got)))
      (should (= (length resolve) 1))
      (should-not got)
      (funcall (nth 1 (car resolve)) png)
      (should (equal (sort (mapcar #'car got) #'<) '(1 2)))
      (should (equal (cdar got) png))
      (beeper-image-fetch "mxc://x/1" (lambda (f) (push (cons 3 f) got)))
      (should (= (length resolve) 1))
      (should (equal (car got) (cons 3 png)))
      ;; A failure is remembered.
      (beeper-image-fetch "mxc://x/2" (lambda (f) (push (cons 4 f) got)))
      (funcall (nth 2 (car resolve)) 'err)
      (should (equal (car got) '(4)))
      (beeper-image-fetch "mxc://x/2" (lambda (f) (push (cons 5 f) got)))
      (should (= (length resolve) 2)))
    ;; On a remote server a file name is fetched through the server.
    (cl-letf (((symbol-function 'beeper-api-local-p) (lambda () nil)))
      (beeper-image-fetch "/srv/a.png" #'ignore)
      (should (equal (caar resolve) "file:///srv/a.png")))))

(ert-deftest beeper-image-test-fetch-across-closed-connection ()
  "A fetch whose connection closed first is no failure.
Those waiting hear of no file, and the next fetch asks again."
  (beeper-image-test--with
    (let ((got nil))
      (beeper-image-fetch "mxc://x/1" (lambda (f) (push (cons 1 f) got)))
      (funcall (nth 2 (car resolve)) (beeper-api--closed-error))
      (should (equal got '((1))))
      (should-not (gethash "mxc://x/1" beeper-image--files))
      (beeper-image-fetch "mxc://x/1" (lambda (f) (push (cons 2 f) got)))
      (should (= (length resolve) 2))
      (funcall (nth 1 (car resolve)) png)
      (should (equal (car got) (cons 2 png))))))

(ert-deftest beeper-image-test-fetch-data ()
  (skip-unless (image-type-available-p 'png))
  (beeper-image-test--with
    (let ((got nil))
      (beeper-image-fetch
       (concat "data:image/png;base64,"
               (base64-encode-string beeper-image-test--png t))
       (lambda (f) (setq got f)))
      (should (file-exists-p got))
      (should (eq (beeper-image--type got) 'png))
      (should-not resolve)
      ;; The directory goes when Emacs exits.
      (should (memq #'beeper-image--remove-data-dir kill-emacs-hook))
      (let ((data-dir beeper-image--data-dir))
        (beeper-image--remove-data-dir)
        (should-not (file-exists-p data-dir))
        (should-not beeper-image--data-dir)))))

(ert-deftest beeper-image-test-avatar ()
  (skip-unless (image-type-available-p 'svg))
  (beeper-image-test--with
    (let* ((plain (beeper-image-avatar "k" "Anna Bell" nil 2))
           (pending (beeper-image-avatar "k" "Anna Bell" "mxc://x/1" 2)))
      (should (eq (car plain) 'image))
      (should (eq (plist-get (cdr plain) :type) 'svg))
      (should (string-search "AB" (plist-get (cdr plain) :data)))
      ;; One object for a key and size, whatever it shows; another
      ;; size is another object.
      (should (eq pending plain))
      (should-not (eq (beeper-image-avatar "k" "Anna Bell" "mxc://x/1" 1)
                      plain))
      ;; A picture that never arrives leaves the initials.
      (let ((lost (beeper-image-avatar "k2" "Cy Dee" "mxc://x/2" 2)))
        (funcall (nth 2 (car resolve)) 'err)
        (should (string-search "CD" (plist-get (cdr lost) :data))))
      ;; A file Emacs cannot show leaves the initials too.
      (let ((image (beeper-image-avatar "k3" "Ed Fox" (concat "file://" odd) 2)))
        (should (string-search "EF" (plist-get (cdr image) :data)))))))

(ert-deftest beeper-image-test-avatar-changes ()
  ;; A new picture, a first picture, a removed picture and a new name
  ;; all change the one object that is already on show.
  (skip-unless (image-type-available-p 'svg))
  (beeper-image-test--with
    (let* ((image (beeper-image-avatar "k" "Anna Bell" nil 2))
           (data (lambda () (plist-get (cdr image) :data))))
      (should (string-search "AB" (funcall data)))
      ;; A first picture.
      (should (eq (beeper-image-avatar "k" "Anna Bell" "mxc://x/1" 2) image))
      (should (string-search "AB" (funcall data)))
      (funcall (nth 1 (car resolve)) png)
      (should (string-search "a.png" (funcall data)))
      ;; Another picture: the old one stays until the new one arrives.
      (should (eq (beeper-image-avatar "k" "Anna Bell" "mxc://x/2" 2) image))
      (should (string-search "a.png" (funcall data)))
      (funcall (nth 1 (car resolve)) png2)
      (should (string-search "b.png" (funcall data)))
      (should (equal (plist-get (cdr image) :base-uri) png2))
      ;; Back to a picture already fetched: at once.
      (beeper-image-avatar "k" "Anna Bell" "mxc://x/1" 2)
      (should (string-search "a.png" (funcall data)))
      (should (= (length resolve) 2))
      ;; The picture removed, and a new name.
      (beeper-image-avatar "k" "Anna Bell" nil 2)
      (should (string-search "AB" (funcall data)))
      (beeper-image-avatar "k" "Cy Dee" nil 2)
      (should (string-search "CD" (funcall data)))
      ;; A picture that arrives after the avatar moved on is dropped.
      (beeper-image-avatar "k" "Cy Dee" "mxc://x/3" 2)
      (beeper-image-avatar "k" "Cy Dee" nil 2)
      (funcall (nth 1 (car resolve)) png)
      (should (string-search "CD" (funcall data))))))

(ert-deftest beeper-image-test-avatar-string ()
  (skip-unless (image-type-available-p 'svg))
  (beeper-image-test--with
    (let* ((image (beeper-image-avatar "k" "Anna" nil 2))
           (top (beeper-image-avatar-string image 2 0))
           (bottom (beeper-image-avatar-string image 2 1))
           (one (beeper-image-avatar-string
                 (beeper-image-avatar "k" "Anna" nil 1) 1 0)))
      (should (equal (substring-no-properties top) "    "))
      (should (equal (get-text-property 0 'display top)
                     (list '(slice 0 0 40 20) image)))
      (should (equal (car (get-text-property 0 'display bottom))
                     '(slice 0 20 40 20)))
      (should (eq (cadr (get-text-property 0 'display bottom)) image))
      (should (equal (substring-no-properties one) "  "))
      (should (eq (car (get-text-property 0 'display one)) 'image)))))

(ert-deftest beeper-image-test-picture ()
  (skip-unless (image-type-available-p 'svg))
  (beeper-image-test--with
    (let ((image (beeper-image-picture "mxc://x/1" 800 400 '(40 . 10))))
      ;; A frame of the final size until the picture arrives.
      (should (eq (plist-get (cdr image) :type) 'svg))
      (should (string-match-p "width=\"400\" height=\"200\""
                              (plist-get (cdr image) :data)))
      (should (eq (beeper-image-picture "mxc://x/1" 800 400 '(40 . 10)) image))
      (funcall (nth 1 (car resolve)) png)
      (should (eq (plist-get (cdr image) :type) 'png))
      (should (equal (plist-get (cdr image) :file) png))
      (should (equal (plist-get (cdr image) :width) 400))
      (should (equal (plist-get (cdr image) :height) 200))
      ;; In a buffer it is shown as line-high strips of that object.
      (let ((lines (beeper-image-picture-lines "mxc://x/1" 800 400
                                               '(40 . 10))))
        (should (= (length lines) 10))
        (should (equal (substring-no-properties (car lines)) " "))
        (should (equal (get-text-property 0 'display (car lines))
                       (list '(slice 0 0 400 20) image)))
        (should (equal (car (get-text-property 0 'display (nth 9 lines)))
                       '(slice 0 180 400 20))))
      ;; Once fetched, another size is ready at once.
      (let ((small (beeper-image-picture "mxc://x/1" 800 400 '(20 . 10))))
        (should (eq (plist-get (cdr small) :type) 'png))
        (should (equal (plist-get (cdr small) :width) 200)))
      (should-not (beeper-image-picture nil 1 1 '(40 . 10))))))

(ert-deftest beeper-image-test-inline-and-callback ()
  "Nothing the first time: the picture is fetched for the next.
The caller is told when the picture is here, and only then."
  (skip-unless (image-type-available-p 'png))
  (beeper-image-test--with
    (let ((told 0))
      (should-not (beeper-image-inline "mxc://x/e" (lambda () (cl-incf told))))
      (should (= (length resolve) 1))
      (should (= told 0))
      (funcall (nth 1 (car resolve)) png)
      (should (= told 1))
      (let ((image (beeper-image-inline "mxc://x/e" (lambda () (cl-incf told)))))
        (should (eq (plist-get (cdr image) :type) 'png))
        (should (eq (beeper-image-inline "mxc://x/e") image)))
      (should (= told 1))
      ;; A failure, or a file that is no picture, tells nobody.
      (beeper-image-inline "mxc://x/f" (lambda () (cl-incf told)))
      (funcall (nth 2 (car resolve)) 'err)
      (beeper-image-inline "mxc://x/g" (lambda () (cl-incf told)))
      (funcall (nth 1 (car resolve)) odd)
      (should (= told 1)))))

(ert-deftest beeper-image-test-without-svg ()
  ;; Without SVG an avatar is the square picture, a blank until it is
  ;; here, and a picture's placeholder is a blank too.
  (skip-unless (image-type-available-p 'png))
  (cl-letf* ((available (symbol-function 'image-type-available-p))
             ((symbol-function 'image-type-available-p)
              (lambda (type) (and (not (eq type 'svg))
                                  (funcall available type)))))
    (beeper-image-test--with
      (let ((avatar (beeper-image-avatar "k" "Anna" "mxc://x/1" 2))
            (none (beeper-image-avatar "k2" "Bo" nil 2))
            (picture (beeper-image-picture "mxc://x/2" 80 40 '(40 . 10))))
        (should (eq (plist-get (cdr avatar) :type) 'xbm))
        (should (eq (plist-get (cdr none) :type) 'xbm))
        (should (eq (plist-get (cdr picture) :type) 'xbm))
        (funcall (nth 1 (cadr resolve)) png)
        (should (eq (plist-get (cdr avatar) :type) 'png))
        (should (equal (plist-get (cdr avatar) :file) png))
        (funcall (nth 1 (car resolve)) png)
        (should (eq (plist-get (cdr picture) :type) 'png))))))

(ert-deftest beeper-image-test-asset-cache ()
  ;; Files from a remote server are kept in a directory that is
  ;; trimmed to its limit, the longest unused first.
  (let* ((beeper-api-asset-cache-directory
          (file-name-as-directory (make-temp-file "beeper-cache-test" t)))
         (beeper-api-asset-cache-limit 25)
         (beeper-api--asset-prune-timer nil)
         (file (lambda (url) (beeper-api--asset-cache-file url)))
         (now (float-time)))
    (unwind-protect
        (progn
          (cl-loop for (url age) in '(("a" 300) ("b" 200) ("c" 100))
                   do (with-temp-file (funcall file url)
                        (insert (make-string 10 ?x)))
                   (set-file-times (funcall file url) (- now age)))
          ;; Using a file makes it the newest.
          (cl-letf (((symbol-function 'beeper-api-local-p) (lambda () nil))
                    ((symbol-function 'run-at-time) #'ignore))
            (beeper-api-resolve-asset "a" :then #'ignore :else #'ignore))
          (beeper-api--asset-cache-prune)
          (should (file-exists-p (funcall file "a")))
          (should-not (file-exists-p (funcall file "b")))
          (should (file-exists-p (funcall file "c")))
          (let ((beeper-api-asset-cache-limit 0))
            (beeper-api--asset-cache-prune))
          (should-not (directory-files beeper-api-asset-cache-directory nil
                                       "\\`[^.]")))
      (delete-directory beeper-api-asset-cache-directory t))))

(ert-deftest beeper-image-test-chat-url ()
  (let ((chat (lambda (&rest fields)
                (beeper-api-chat
                 (append fields
                         '((id . "c")
                           (participants
                            (items . (((id . "me") (isSelf . t)
                                       (imgURL . "mxc://x/me"))
                                      ((id . "them")
                                       (imgURL . "mxc://x/them")))))))))))
    (should (equal (beeper-image-chat-url
                    (funcall chat '(type . "single") '(imgURL . "mxc://x/own")))
                   "mxc://x/own"))
    ;; A direct chat falls back to the other person's picture.
    (should (equal (beeper-image-chat-url (funcall chat '(type . "single")))
                   "mxc://x/them"))
    (should (equal (beeper-image-chat-url
                    (funcall chat '(type . "single") '(imgURL . "")))
                   "mxc://x/them"))
    ;; A group does not.
    (should-not (beeper-image-chat-url (funcall chat '(type . "group"))))))

(ert-deftest beeper-image-test-notification-picture ()
  ;; A notification uses the sender's avatar, else the chat's, and
  ;; only a file that is already here.
  (beeper-image-test--with
    (let* ((chat (beeper-api-chat
                  '((id . "c") (type . "group") (imgURL . "mxc://x/chat")
                    (participants
                     (items . (((id . "a") (imgURL . "mxc://x/a"))
                               ((id . "b"))))))))
           (from-a (beeper-api-msg '((id . "1") (senderID . "a"))))
           (from-b (beeper-api-msg '((id . "2") (senderID . "b")))))
      (should-not (beeper-notify--picture from-a chat))
      (should-not resolve)
      (puthash "mxc://x/chat" png beeper-image--files)
      (should (equal (beeper-notify--picture from-a chat) png))
      (should (equal (beeper-notify--picture from-b chat) png))
      (puthash "mxc://x/a" png2 beeper-image--files)
      (should (equal (beeper-notify--picture from-a chat) png2))
      (should (equal (beeper-notify--picture from-b chat) png)))))

(ert-deftest beeper-image-test-info-avatars ()
  ;; Chat info shows the chat's avatar beside its first three lines
  ;; and a one-line avatar before each participant, where avatars are
  ;; shown.
  (skip-unless (image-type-available-p 'svg))
  (beeper-image-test--with
    (let ((chat (beeper-api-chat
                 '((id . "c") (title . "Crew") (type . "group")
                   (accountID . "wa") (network . "WhatsApp")
                   (participants (items . (((id . "a") (fullName . "Anna"))))))))
          (shown (lambda ()
                   (let ((n 0) (pos (point-min)))
                     (while (setq pos (text-property-not-all
                                       pos (point-max) 'display nil))
                       (setq n (1+ n)
                             pos (or (next-single-property-change pos 'display)
                                     (point-max))))
                     n))))
      (with-temp-buffer
        (beeper-info--insert chat)
        (should (= (funcall shown) 0))
        (should (string-prefix-p "Crew\nType: group\nNetwork: WhatsApp\nAccount: "
                                 (buffer-string))))
      (let ((beeper-image-available-function (lambda () t)))
        (with-temp-buffer
          (beeper-info--insert chat)
          (should (= (funcall shown) 4))
          (let ((columns (make-string (beeper-image-avatar-columns 3) ?\s)))
            (should (string-prefix-p
                     (concat columns " Crew\n"
                             columns " Type: group\n"
                             columns " Network: WhatsApp\n"
                             "Account: ")
                     (buffer-string)))
            (goto-char (point-min))
            (forward-line 2)
            (should (equal (car (car (get-text-property (point) 'display)))
                           'slice))))
        (let ((beeper-chat-show-avatars nil))
          (with-temp-buffer
            (beeper-info--insert chat)
            (should (= (funcall shown) 0))))))))

(provide 'beeper-image-test)
;;; beeper-image-test.el ends here
