;;; beeper-network-test.el --- Tests for beeper-network  -*- lexical-binding: t; -*-

;;; Commentary:

;; Colors are checked by their contrast with a given background, and
;; badges by the image objects built, without a display.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'beeper-network)

(ert-deftest beeper-network-test-readable ()
  "Every network's color is made readable on white and on black."
  (let ((white '(1.0 1.0 1.0))
        (black '(0.0 0.0 0.0)))
    (dolist (brand beeper-network-brands)
      (dolist (background (list white black))
        (let ((color (beeper-network--readable (nth 2 brand) background)))
          (should (>= (beeper-network--contrast
                       (beeper-network--rgb color) background)
                      beeper-network--contrast)))))
    ;; A color already readable is kept.
    (should (equal (beeper-network--readable "#000000" white) "#000000"))))

(ert-deftest beeper-network-test-face ()
  "A known network colors a name over the face it had; others keep it."
  (let ((text (beeper-network-propertize "WhatsApp" "whatsapp" 'bold)))
    (should (equal (cdr (get-text-property 0 'face text)) '(bold)))
    (should (stringp (plist-get (car (get-text-property 0 'face text))
                                :foreground))))
  (should (eq (get-text-property 0 'face (beeper-network-propertize
                                          "Other" "nosuchbridge" 'bold))
              'bold))
  (let ((beeper-network-colorize nil))
    (should-not (beeper-network-face "whatsapp"))
    (should (eq (get-text-property
                 0 'face (beeper-network-propertize "WhatsApp" "whatsapp" 'bold))
                'bold))))

(ert-deftest beeper-network-test-badge ()
  "A badge is drawn only where images show, and once for each network."
  (let ((beeper-image-available-function (lambda () nil)))
    (should-not (beeper-network-badge "whatsapp" "WhatsApp"))
    (should (equal (beeper-network-label "whatsapp" "WhatsApp") "WhatsApp")))
  (skip-unless (image-type-available-p 'svg))
  (let ((beeper-image-available-function (lambda () t)))
    (let ((badge (beeper-network-badge "whatsapp" "WhatsApp")))
      (should (equal (substring-no-properties badge)
                     (make-string (beeper-network-badge-columns) ?\s)))
      (should (eq (car (get-text-property 0 'display badge)) 'image))
      (should (eq (get-text-property 0 'display badge)
                  (beeper-network-badge-image "whatsapp" "WhatsApp"))))
    (should (string-suffix-p " WhatsApp"
                             (beeper-network-label "whatsapp" "WhatsApp")))
    ;; An unknown network gets a gray badge with its first letter.
    (should (beeper-network-badge-image "zulip" "Zulip"))
    (should-not (eq (beeper-network-badge-image "zulip" "Zulip")
                    (beeper-network-badge-image "matter" "Matter")))
    (let ((beeper-network-badges nil))
      (should-not (beeper-network-badge "whatsapp" "WhatsApp")))))

(ert-deftest beeper-network-test-badge-for-face ()
  "A badge for a face's font keeps its size as the buffer's text scales.
The header line, drawn in its own face, is not scaled with the text."
  (skip-unless (image-type-available-p 'svg))
  (let ((beeper-image-available-function (lambda () t)))
    ;; The buffer's text, scaled up.
    (cl-letf (((symbol-function 'default-font-height) (lambda () 40))
              ((symbol-function 'default-font-width) (lambda () 20)))
      (should (= (beeper-image--char-height) 40))
      (let ((scaled (beeper-network-badge-image "whatsapp" "WhatsApp")))
        (let ((beeper-image-font-face 'header-line))
          ;; A batch frame has no fonts: the frame's size stands in.
          (should (= (beeper-image--char-height) (frame-char-height)))
          (should (= (beeper-image--char-width) (frame-char-width)))
          (should-not (eq (beeper-network-badge-image "whatsapp" "WhatsApp")
                          scaled)))))))

;;;; Chat networks

(defmacro beeper-network-test--with-accounts (accounts &rest body)
  "Run BODY with the store holding only ACCOUNTS, a list of JSON alists."
  (declare (indent 1))
  `(progn
     (beeper-store-disconnect)
     (unwind-protect
         (progn
           (setq beeper-store--accounts (mapcar #'beeper-api--account ,accounts))
           ,@body)
       (beeper-store-disconnect))))

(ert-deftest beeper-network-test-chat-network ()
  "A chat's network is named as its account names it, else as it does."
  (beeper-network-test--with-accounts
      '(((accountID . "vb") (network . "Viber") (bridge (type . "viber"))))
    (let ((known (beeper-api-chat '((id . "c1") (accountID . "vb")
                                    (network . "viber") (title . "x"))))
          (unknown (beeper-api-chat '((id . "c2") (accountID . "zz")
                                      (network . "zulip") (title . "y")))))
      (should (equal (beeper-network-chat-network known) "Viber"))
      (should (equal (beeper-network-chat-network unknown) "zulip"))
      (should (equal (substring-no-properties
                      (beeper-network-chat-name known))
                     "Viber")))))

;;;; Members of merged chats

(ert-deftest beeper-network-test-user-text ()
  "A person is identified as Beeper Desktop does, by the first field given."
  (cl-flet ((text (json) (beeper-network-user-text (beeper-api--user json))))
    (should (equal (text '((id . "u") (displayText . "+1 555-010-0100")
                           (email . "a@example.invalid") (phoneNumber . "+15550100100")))
                   "+1 555-010-0100"))
    (should (equal (text '((id . "u") (displayText . "") (email . "a@example.invalid")
                           (phoneNumber . "+15550100100")))
                   "a@example.invalid"))
    (should (equal (text '((id . "u") (phoneNumber . "+15550100100") (username . "ann")))
                   "+15550100100"))
    (should (equal (text '((id . "u") (username . "ann") (fullName . "Ann Lee")))
                   "@ann"))
    (should (equal (text '((id . "u") (username . "@ann"))) "@ann"))
    (should (equal (text '((id . "u") (fullName . "Ann Lee"))) "Ann Lee"))
    (should (equal (text '((id . "u"))) "u"))))

(defun beeper-network-test--member (id account other)
  "Return a member chat ID on ACCOUNT with OTHER, a person's JSON or nil."
  (beeper-api-chat `((id . ,id) (accountID . ,account) (type . "single")
                     (title . "x")
                     (participants
                      (items . (((id . "me") (isSelf . t) (displayText . "Me"))
                                ,@(and other (list other))))))))

(ert-deftest beeper-network-test-member-identifier ()
  "Members on one account are told apart by the person, else by the account."
  (let* ((account (beeper-api--account
                   '((accountID . "wa1") (network . "WhatsApp")
                     (user (id . "self1") (displayText . "+1 555-010-0100")
                           (isSelf . t)))))
         (a (beeper-network-test--member
             "a" "wa1" '((id . "p1") (phoneNumber . "+15550100262"))))
         (b (beeper-network-test--member
             "b" "wa2" '((id . "p2") (phoneNumber . "+15550100263"))))
         (c (beeper-network-test--member
             "c" "wa1" '((id . "p3") (username . "ann")))))
    ;; Two accounts: your own user on the member's account.
    (should (equal (beeper-network-member-identifier a (list a b) account)
                   "+1 555-010-0100"))
    (should-not (beeper-network-member-identifier a (list a b) nil))
    ;; One account: the other person, never yourself.
    (should (equal (beeper-network-member-identifier a (list a c) account)
                   "+15550100262"))
    (should (equal (beeper-network-member-identifier c (list a c) account)
                   "@ann"))
    (should-not (beeper-network-member-identifier
                 (beeper-network-test--member "d" "wa1" nil) (list a) account))))

(ert-deftest beeper-network-test-member-label ()
  "A member is named by its network, and its identifier when one is shared."
  (beeper-network-test--with-accounts
      '(((accountID . "wa1") (network . "WhatsApp")
         (bridge (type . "whatsapp"))
         (user (id . "s1") (displayText . "+1 555-010-0100")))
        ((accountID . "wa2") (network . "WhatsApp")
         (bridge (type . "whatsapp"))
         (user (id . "s2") (displayText . "+1 555-010-0177")))
        ((accountID . "sg") (network . "Signal")
         (bridge (type . "signal"))))
    (let ((beeper-image-available-function (lambda () nil)))
      (let* ((other '((id . "p") (fullName . "Sophie")))
             (wa1 (beeper-network-test--member "m1" "wa1" other))
             (wa2 (beeper-network-test--member "m2" "wa2" other))
             (sg (beeper-network-test--member "m3" "sg" other))
             (label (beeper-network-member-label wa1 (list wa1 sg) 'bold)))
	(should (equal label "WhatsApp"))
	;; The network's color over the face given.
	(should (equal (cdr (get-text-property 0 'face label)) '(bold)))
	(should (equal (beeper-network-member-label sg (list wa1 sg)) "Signal"))
	(should (equal (substring-no-properties
			(beeper-network-member-label wa1 (list wa1 wa2 sg) 'bold))
                       "WhatsApp • +1 555-010-0100"))
	(should (equal (substring-no-properties
			(beeper-network-member-label wa2 (list wa1 wa2 sg)))
                       "WhatsApp • +1 555-010-0177"))
	;; The plain name: the same text, without faces.
	(should (equal-including-properties
                 (beeper-network-member-name wa1 (list wa1 wa2 sg))
                 "WhatsApp • +1 555-010-0100"))
	(should (equal-including-properties
                 (beeper-network-member-name sg (list wa1 wa2 sg)) "Signal"))
	(should-not (beeper-network-member-name
                     (beeper-api-chat '((id . "z") (title . "z"))) nil))
	;; With its title, or only its title when the network is
	;; not known.
	(let ((named (beeper-api-chat '((id . "z") (title . "Zed"))))
              (bare (beeper-api-chat '((id . "z")))))
          (should (equal (substring-no-properties
                          (beeper-network-member-text wa1 (list wa1 wa2) t))
			 "x, WhatsApp • +1 555-010-0100"))
          (should (equal-including-properties
                   (beeper-network-member-text sg (list sg) t t) "x, Signal"))
          (should (equal (cdr (get-text-property
                               0 'face (beeper-network-member-text
					sg (list sg) nil nil 'bold)))
			 '(bold)))
          (should (equal (beeper-network-member-text named nil t) "Zed"))
          (should (equal (beeper-network-member-text named nil nil t) "Zed"))
          (should (equal (beeper-network-member-text bare nil) "z")))
	;; A member alone in the list is named by its network.
	(should (equal (beeper-network-member-label wa2 nil) "WhatsApp"))
	(should-not (beeper-network-member-label
                     (beeper-api-chat '((id . "z") (title . "z"))) nil))))))

;;;; Icons

(defconst beeper-network-test--icon
  (concat "data:image/png;base64,"
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
  "A one-pixel PNG picture, as a URL that is read without a server.")

(ert-deftest beeper-network-test-icon ()
  "The bridge's icon, once known and fetched, replaces the letter in place."
  (skip-unless (image-type-available-p 'svg))
  (let ((beeper-image-available-function (lambda () t))
        (beeper-network--icon-urls (make-hash-table :test #'equal))
        (beeper-network--badges (make-hash-table :test #'equal))
        (beeper-network--badge-sources (make-hash-table :test #'equal)))
    (beeper-network-test--with-accounts
        '(((accountID . "dc") (network . "Discord") (bridge (type . "discordgo"))))
      (let* ((badge (beeper-network-badge-image "discordgo" "Discord"))
             (letter (copy-tree (cdr badge))))
        (should-not (plist-get (cdr badge) :base-uri))
        ;; A chat from a patched server says what the icon is.
        (beeper-store-put-chat
         (beeper-api-chat `((id . "c1") (accountID . "dc") (title . "x")
                            (type . "group")
                            (networkIconURL . ,beeper-network-test--icon))))
        (should (equal (gethash "dc" beeper-network--icon-urls)
                       beeper-network-test--icon))
        ;; The same object now shows the icon.
        (should (eq (beeper-network-badge-image "discordgo" "Discord") badge))
        (should-not (equal (cdr badge) letter))
        (should (plist-get (cdr badge) :base-uri))))))

(provide 'beeper-network-test)

;;; beeper-network-test.el ends here
