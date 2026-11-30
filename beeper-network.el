;;; beeper-network.el --- Network colors and badges  -*- lexical-binding: t; -*-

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

;; Each network has a color and a letter, looked up by the bridge
;; type of the account a chat belongs to.  A network's name is shown
;; in its color, made dark or light enough to read against the
;; background.  On a display that can show images, a badge, the letter
;; on a rounded tile of the color, marks the network as Beeper
;; Desktop's network icons do; where the bridge gives its network an
;; icon, which a patched server reports, the icon replaces the letter
;; once it arrives.  A badge is drawn over text that stays in the
;; buffer, so searching and copying find the network's name.
;;
;; The colors follow the backgrounds of Beeper Desktop's network
;; icons; for the networks whose icon is a colored logo on a white
;; tile, the logo's color is used instead.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'subr-x)
(require 'svg)
(require 'url-util)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-image)

(defgroup beeper-network nil
  "How networks are marked."
  :group 'beeper
  :prefix "beeper-network-")

(defcustom beeper-network-brands
  '((("hungryserv" "matrix" "beeper") "B" "#5A3FD9")
    (("whatsapp") "W" "#48C95F")
    (("telegram") "T" "#2EA4DB")
    (("signal") "S" "#3542FF")
    (("discordgo" "discord") "D" "#5865F2")
    (("slackgo" "slack") "S" "#4A154B")
    (("twitter") "X" "#202124")
    (("facebookgo" "facebook") "f" "#0866FF")
    (("instagramgo" "instagram") "I" "#E1306C")
    (("imessage" "imessagecloud" "imessagego" "local-imessage") "i" "#19BA3B")
    (("gmessages") "M" "#1A73E8")
    (("googlechat") "C" "#00AC47")
    (("gvoice") "V" "#34A853")
    (("linkedin") "in" "#086CE1")
    (("bluesky") "B" "#0A7AFF")
    (("groupme") "G" "#206CF8")
    (("line") "L" "#06C755")
    (("snapchat") "S" "#FFFC00")
    (("reddit") "R" "#FF4500")
    (("tumblrdms" "tumblr") "t" "#100F0D")
    (("viber") "V" "#7360F2")
    (("wechat") "W" "#07C160")
    (("threads") "@" "#000000"))
  "Letter and color of each network, by the bridge types it runs on.
Each element is (TYPES LETTER COLOR).  TYPES are bridge types, as an
account's bridge reports them; LETTER is shown on the network's badge
and COLOR is the badge's.  A network not listed has a gray badge with
the first letter of its name, and its name keeps its usual color."
  :type '(repeat (list (repeat :tag "Bridge types" string)
                       (string :tag "Letter")
                       (color :tag "Color")))
  :group 'beeper-network)

(defcustom beeper-network-colorize t
  "Non-nil means a network's name is shown in the network's color.
The color is made darker or lighter until it reads against the
background."
  :type 'boolean
  :group 'beeper-network)

(defcustom beeper-network-badges t
  "Non-nil means badges mark networks where images can be shown.
A badge is the network's letter on a tile of its color.  It is drawn
over the network's name in the chat list, and before it in the
account buttons, the accounts buffer and a chat's header line."
  :type 'boolean
  :group 'beeper-network)

(defconst beeper-network--gray "#7A8793"
  "Color of the badge of a network not in `beeper-network-brands'.")

(defconst beeper-network--contrast 4.5
  "Contrast a network's name keeps with the background, as WCAG counts it.")

;;;; Networks

(defun beeper-network-type (account-id)
  "Return the bridge type of ACCOUNT-ID, or nil if it is not known."
  (let ((account (and account-id (beeper-store-account account-id))))
    (and account (beeper-account-bridge-type account))))

(defun beeper-network--brand (type)
  "Return (LETTER COLOR) for bridge TYPE, or nil."
  (and type
       (cdr (cl-find-if (lambda (brand) (member type (car brand)))
                        beeper-network-brands))))

;;;; Colors

(defun beeper-network--rgb (color)
  "Return COLOR as a list of three numbers from 0 to 1, or nil.
A #RRGGBB color is read directly, as `color-name-to-rgb' cannot read
one on a text terminal."
  (if (and (stringp color)
           (string-match "\\`#\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\'"
                         color))
      (mapcar (lambda (i) (/ (string-to-number (match-string i color) 16) 255.0))
              '(1 2 3))
    (and (stringp color) (ignore-errors (color-name-to-rgb color)))))

(defun beeper-network--luminance (rgb)
  "Return the relative luminance of RGB, as WCAG has it."
  (cl-loop for c in rgb
           for weight in '(0.2126 0.7152 0.0722)
           sum (* weight (if (<= c 0.03928)
                             (/ c 12.92)
                           (expt (/ (+ c 0.055) 1.055) 2.4)))))

(defun beeper-network--contrast (a b)
  "Return the contrast ratio of colors A and B, given as RGB lists."
  (let ((la (beeper-network--luminance a))
        (lb (beeper-network--luminance b)))
    (/ (+ (max la lb) 0.05) (+ (min la lb) 0.05))))

(defun beeper-network--background ()
  "Return the background of the default face as an RGB list.
Where it is not known, white for a light frame and black for a dark."
  (or (beeper-network--rgb (face-background 'default nil t))
      (if (eq (frame-parameter nil 'background-mode) 'dark)
          '(0.0 0.0 0.0)
        '(1.0 1.0 1.0))))

(defvar beeper-network--readable-cache (make-hash-table :test #'equal)
  "Readable colors already computed, by (COLOR . BACKGROUND).")

(defun beeper-network--readable (color background)
  "Return COLOR, as #RRGGBB, made readable against BACKGROUND.
BACKGROUND is an RGB list.  COLOR is mixed with black on a light
background, with white on a dark one, until it has
`beeper-network--contrast' with it."
  (let ((key (cons color background)))
    (or (gethash key beeper-network--readable-cache)
        (puthash
         key
         (let* ((rgb (or (beeper-network--rgb color) '(0.5 0.5 0.5)))
                (towards (if (> (beeper-network--luminance background) 0.5)
                             0.0
                           1.0))
                (mixed rgb))
           (cl-loop for step from 1 to 20
                    while (< (beeper-network--contrast mixed background)
                             beeper-network--contrast)
                    do (setq mixed (mapcar (lambda (c)
                                             (+ c (* (- towards c) (* step 0.05))))
                                           rgb)))
           (apply #'color-rgb-to-hex (append mixed '(2))))
         beeper-network--readable-cache))))

(defun beeper-network-face (type)
  "Return a face giving names on bridge TYPE their network's color.
The face is an anonymous one to put before another in a list of faces.
Return nil if TYPE has no color or `beeper-network-colorize' is nil."
  (let ((brand (and beeper-network-colorize (beeper-network--brand type))))
    (and brand
         (list :foreground (beeper-network--readable
                            (cadr brand) (beeper-network--background))))))

(defun beeper-network-propertize (text type &optional face)
  "Return a copy of TEXT in the color of bridge TYPE over FACE.
FACE is the face TEXT has otherwise; it stays for whatever the
network's color leaves alone, such as the weight."
  (let ((color (beeper-network-face type)))
    (propertize text 'face (cond ((and color face) (list color face))
                                 (color color)
                                 (t face)))))

;;;; Names

(defun beeper-network-chat-network (chat)
  "Return the name of CHAT's network, or nil.
That is its account's network, as the account buttons name it, else
the chat's own."
  (let ((account (beeper-store-account (beeper-chat-account-id chat))))
    (or (and account (beeper-account-network account))
        (beeper-chat-network chat))))

(defun beeper-network-chat-name (chat &optional face)
  "Return the name of CHAT's network in the network's color, or nil.
FACE is as for `beeper-network-propertize'."
  (let ((name (beeper-network-chat-network chat)))
    (and name
         (beeper-network-propertize
          name (beeper-network-type (beeper-chat-account-id chat)) face))))

;;;; Members of merged chats

(defun beeper-network-user-text (user)
  "Return the text that identifies USER, a `beeper-user', or nil.
That is, as Beeper Desktop has it, the first given of the display
text, email, phone number, user name (with an @ before it), full name
and ID."
  (let ((raw (beeper-user-raw user)))
    (or (beeper-api-nonempty (alist-get 'displayText raw))
        (beeper-api-nonempty (beeper-user-email user))
        (beeper-api-nonempty (beeper-user-phone user))
        (let ((name (beeper-api-nonempty (beeper-user-username user))))
          (and name (if (string-prefix-p "@" name) name (concat "@" name))))
        (beeper-api-nonempty (alist-get 'fullName raw))
        (beeper-api-nonempty (beeper-user-id user)))))

(defun beeper-network-member-identifier (member siblings account)
  "Return the text telling MEMBER apart from SIBLINGS, or nil.
MEMBER is a member chat of a merged chat and SIBLINGS are the members
on its network, MEMBER among them; ACCOUNT is MEMBER's account, or nil.
When SIBLINGS are on more than one account, that is the text of your
own user on ACCOUNT; otherwise the text of the other person in MEMBER.
See `beeper-network-user-text'.  This is Beeper Desktop's rule."
  (let ((account-id (beeper-chat-account-id member)))
    (if (cl-some (lambda (chat) (not (equal (beeper-chat-account-id chat) account-id)))
                 siblings)
        (let ((user (and account (beeper-account-user account))))
          (and user (beeper-network-user-text user)))
      (let ((other (beeper-store-other-person member)))
        (and other (beeper-network-user-text other))))))

(defun beeper-network--member-identifier-among (member members)
  "Return MEMBER's identifier when another of MEMBERS shares its network.
MEMBER is a member chat among MEMBERS, a merged chat's.  Return nil
when no other member is on MEMBER's network, or it is not known."
  (when-let* ((name (beeper-network-chat-network member)))
    (let ((siblings
           (cons member
                 (cl-remove-if-not
                  (lambda (chat)
                    (and (not (equal (beeper-chat-id chat) (beeper-chat-id member)))
                         (equal (beeper-network-chat-network chat) name)))
                  members))))
      (and (cdr siblings)
           (beeper-network-member-identifier
            member siblings
            (beeper-store-account (beeper-chat-account-id member)))))))

(defun beeper-network--member-parts (member members)
  "Return (NETWORK . IDENTIFIER) naming MEMBER among MEMBERS, or nil.
IDENTIFIER is nil unless another of MEMBERS shares MEMBER's network.
Nil when MEMBER's network is not known."
  (let ((name (beeper-network-chat-network member)))
    (and name
         (cons name (beeper-network--member-identifier-among member members)))))

(defun beeper-network-member-name (member members)
  "Return the plain name of MEMBER, a member chat among MEMBERS, or nil.
That is the text of `beeper-network-member-label', with no badge and
no faces."
  (pcase (beeper-network--member-parts member members)
    (`(,name . ,identifier)
     (if identifier (concat name " • " identifier) name))))

(defun beeper-network-member-text (member members &optional title plain face)
  "Return the name of MEMBER, a member chat among MEMBERS.
That is its label over FACE, see `beeper-network-member-label'; with
PLAIN, its plain name, see `beeper-network-member-name'.  With TITLE,
MEMBER's title comes first, then \", \" and that name.  When MEMBER's
network is not known, the name is MEMBER's title alone; a member with
no title goes by its ID."
  (let ((name (if plain
                  (beeper-network-member-name member members)
                (beeper-network-member-label member members face)))
        (own (or (beeper-chat-title member) (beeper-chat-id member))))
    (cond ((null name) own)
          (title (concat own ", " name))
          (t name))))

(defun beeper-network-member-label (member members &optional face)
  "Return the name of MEMBER, a member chat among MEMBERS, or nil.
That is its network's name, with the network's badge and in its
color over FACE.  When another of MEMBERS is on the same network,
\" • \" and MEMBER's identifier follow, in FACE; see
`beeper-network-member-identifier'.  Return nil when MEMBER's
network is not known."
  (pcase (beeper-network--member-parts member members)
    (`(,name . ,identifier)
     (concat (beeper-network-label
              (beeper-network-type (beeper-chat-account-id member)) name face)
             (and identifier
                  (propertize (concat " • " identifier) 'face face))))))

;;;; Icons

(defvar beeper-network--icon-urls (make-hash-table :test #'equal)
  "The icon each account's bridge gives its network, by account ID.
Learnt from the chats a patched server sends.")

(defun beeper-network--note-chat (_old new)
  "Learn the network icon of chat NEW's account, if it carries one.
For `beeper-chat-updated-functions'."
  (let ((url (and new (beeper-chat-network-icon-url new))))
    (when (and (stringp url) (not (string-empty-p url)))
      (puthash (beeper-chat-account-id new) url beeper-network--icon-urls))))

(add-hook 'beeper-chat-updated-functions #'beeper-network--note-chat)

(defun beeper-network--icon-url (type)
  "Return the icon a bridge of TYPE gives its network, or nil.
Any account on such a bridge that has shown its icon will do."
  (and type
       (cl-some (lambda (account)
                  (and (equal (beeper-account-bridge-type account) type)
                       (gethash (beeper-account-id account)
                                beeper-network--icon-urls)))
                (beeper-store-accounts))))

;;;; Badges

(defvar beeper-network--badges (make-hash-table :test #'equal)
  "Badge image objects, by network and size.")

(defvar beeper-network--badge-sources (make-hash-table :test #'equal)
  "What each badge shows now, as (LETTER COLOR URL), by its key.")

(defun beeper-network-badge-columns ()
  "Return the width in columns of a badge."
  (beeper-image-avatar-columns 1))

(defun beeper-network--letter-color (rgb)
  "Return the color of a letter on a tile of RGB: white or black."
  (if (> (beeper-network--contrast rgb '(1.0 1.0 1.0))
         (beeper-network--contrast rgb '(0.0 0.0 0.0)))
      "white"
    "black"))

(defun beeper-network--badge-svg (width height letter color file)
  "Return a badge WIDTH by HEIGHT pixels: a rounded tile in its middle.
With FILE, a picture Emacs can show, the tile is that picture;
otherwise it is LETTER on COLOR."
  (let* ((svg (svg-create width height))
         (inset (max 1 (round height 10)))
         (side (- height (* 2 inset)))
         (x (/ (- width side) 2.0))
         (type (and file (beeper-image--type file))))
    (if type
        (progn
          (let ((clip (svg-clip-path svg :id "tile")))
            (svg-rectangle clip x inset side side :rx (/ side 4.0)))
          (svg-embed-base-uri-image
           svg (url-hexify-string (file-name-nondirectory file))
           :x x :y inset :width side :height side
           :preserveAspectRatio "xMidYMid slice" :clip-path "url(#tile)")
          (svg-image svg :scale 1.0 :ascent 'center :base-uri file))
      (svg-rectangle svg x inset side side :rx (/ side 4.0) :fill color)
      (svg-text svg letter
                :x (/ width 2.0) :y (+ inset (* side 0.72))
                :font-size (* side (if (> (length letter) 1) 0.5 0.66))
                :font-weight "bold"
                :font-family "sans-serif"
                :fill (beeper-network--letter-color (beeper-network--rgb color))
                :text-anchor "middle")
      (svg-image svg :scale 1.0 :ascent 'center))))

(defun beeper-network-badge-image (type name)
  "Return the badge image of bridge TYPE, whose network is called NAME.
The badge is the network's letter on its color until the icon its
bridge gives arrives, if it gives one; the icon then replaces the
letter wherever the badge is shown.  Return nil where badges are not
shown: when `beeper-network-badges' is nil or the display cannot show
SVG images."
  (when (and beeper-network-badges
             (beeper-image-available-p)
             (image-type-available-p 'svg))
    (let* ((brand (beeper-network--brand type))
           (letter (or (car brand)
                       (let ((name (string-trim (or name ""))))
                         (if (string-empty-p name) "?"
                           (upcase (substring name 0 1))))))
           (color (or (cadr brand) beeper-network--gray))
           (url (beeper-network--icon-url type))
           (height (beeper-image--char-height))
           (width (* (beeper-network-badge-columns)
                     (beeper-image--char-width)))
           (key (list (or type name) width height))
           (source (list letter color url))
           (image (gethash key beeper-network--badges)))
      (unless (and image
                   (equal (gethash key beeper-network--badge-sources) source))
        (let ((new (beeper-network--badge-svg
                    width height letter color (beeper-image-cached-file url))))
          (puthash key source beeper-network--badge-sources)
          (if image
              (beeper-image--update image new)
            (setq image (puthash key new beeper-network--badges)))
          (when (and url (not (beeper-image-cached-file url)))
            (let ((image image))
              (beeper-image-fetch
               url
               (lambda (file)
                 ;; The badge may have been given another source since.
                 (when (equal (gethash key beeper-network--badge-sources)
                              source)
                   (cond
                    (file
                     (beeper-image--update
                      image (beeper-network--badge-svg
                             width height letter color file)))
                    ((not (beeper-image-known-p url))
                     (remhash key beeper-network--badge-sources))))))))))
      image)))

(defun beeper-network-badge (type name)
  "Return a string showing the badge of bridge TYPE before a name, or nil.
NAME is the network's.  The string is spaces as wide as the badge, so
it reads as blank and is silent where the badge is not drawn.  Return
nil where badges are not shown."
  (let ((image (beeper-network-badge-image type name)))
    (and image
         (propertize (make-string (beeper-network-badge-columns) ?\s)
                     'display image))))

(defun beeper-network-label (type name &optional face)
  "Return NAME, a network's, with the badge of bridge TYPE before it.
NAME is in the network's color over FACE.  Without a badge it is
NAME alone."
  (let ((badge (beeper-network-badge type name)))
    (concat (and badge (concat badge " "))
            (beeper-network-propertize name type face))))

(provide 'beeper-network)

;;; beeper-network.el ends here
