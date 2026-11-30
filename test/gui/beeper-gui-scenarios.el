;;; beeper-gui-scenarios.el --- What the graphical tests check  -*- lexical-binding: t; -*-

;;; Commentary:

;; Scenarios for beeper-gui-driver.el.  Each starts from a fresh test
;; Emacs state (`beeper-gui-reset'): in a fake run with a fake server
;; reloaded from its world file.  Live scenarios only read.

;;; Code:

(require 'cl-lib)
(require 'beeper-gui-driver)

;;;; Helpers

(defun beeper-gui-start ()
  "Open *Beeper* by its command and wait until the chat list is loaded."
  (beeper-gui-mx "beeper")
  (beeper-gui-check "*Beeper* is shown and loaded"
                    (beeper-gui-wait '(and (eq (buffer-local-value
                                                'major-mode (window-buffer (selected-window)))
                                               'beeper-root-mode)
                                           (beeper-store-ready-p) (null beeper-store-loading)
                                           (> (length (beeper-store-chats)) 0))
                                     60))
  (beeper-gui-settle))

(defun beeper-gui-chat-loaded-p ()
  "Return a form, true when the selected window has a loaded chat."
  '(with-current-buffer (window-buffer (selected-window))
     (and (eq major-mode 'beeper-chat-mode)
          (not (eq (beeper-chat-history-state) 'loading)))))

(defun beeper-gui-open-chat (title)
  "Switch to the chat whose title matches TITLE, through the prompt."
  (beeper-gui-start)
  (beeper-gui-mx "beeper-chat-switch")
  (beeper-gui-answer title)
  (beeper-gui-check (format "the chat %s opened and loaded" title)
                    (beeper-gui-wait (beeper-gui-chat-loaded-p) 20))
  (beeper-gui-settle))

(defun beeper-gui-chat-id (title-regexp)
  "Return the ID of the chat whose title matches TITLE-REGEXP."
  (beeper-gui-eval
   `(beeper-chat-id (seq-find (lambda (c) (string-match-p ,title-regexp (beeper-chat-title c)))
                              (beeper-store-listed-chats)))))

(defun beeper-gui-shows (text)
  "Return a form true when the selected window's buffer has TEXT."
  `(with-current-buffer (window-buffer (selected-window))
     (save-excursion (goto-char (point-min)) (and (search-forward ,text nil t) t))))

(defun beeper-gui-to-input ()
  "Move to the end of the chat buffer, which is the input."
  (beeper-gui-key "alt+greater")
  (beeper-gui-check "M-> reaches the input"
                    (beeper-gui-wait '(with-current-buffer (window-buffer (selected-window))
                                        (>= (point) beeper-chat--input-start))
                                     3)))

(defun beeper-gui-type-input (text)
  "Type TEXT into the chat's input; signal an error if it gets anything else."
  (beeper-gui-type text)
  (let ((got (beeper-gui-eval-in-window '(beeper-input-text))))
    (unless (equal got text)
      (error "The input got %S, not %S" got text))))

(defun beeper-gui-to-message ()
  "Move from the input to the last message."
  (beeper-gui-to-input)
  (beeper-gui-key "ctrl+p" "ctrl+p" "ctrl+p")
  (beeper-gui-check "point is on a message"
                    (beeper-gui-wait '(with-current-buffer (window-buffer (selected-window))
                                        (and (get-text-property (point) 'beeper-msg) t))
                                     3)))

(defun beeper-gui-menu-p (prefix)
  "Return a form true when transient menu PREFIX is open."
  `(and (bound-and-true-p transient--prefix)
        (eq (oref transient--prefix command) ',prefix)))

;;;; The chat list

(beeper-gui-scenario "root" fake
  "The chat list loads, and its columns line up in pixels"
  (beeper-gui-start)
  (dolist (column '(1 2 3))
    (let ((xs (beeper-gui-eval-in-window `(beeper-gui-column-xs ,column))))
      (beeper-gui-check (format "field %d starts at the same pixel on every line" column)
                        (and (> (length xs) 5) (= (length (delete-dups (copy-sequence xs))) 1))
                        (format "%S" xs))))
  (beeper-gui-shot "root"))

(beeper-gui-scenario "search" fake
  "s shows its results in a buffer of their own, and q returns to the list"
  (beeper-gui-start)
  (let ((first-line '(with-current-buffer (window-buffer (selected-window))
                       (save-excursion (goto-char (point-min))
                                       (buffer-substring-no-properties
                                        (point) (line-end-position))))))
    (beeper-gui-key "s")
    (beeper-gui-answer "harbor")
    (beeper-gui-check "the results are shown in *Beeper search*"
                      (beeper-gui-wait '(equal (buffer-name (window-buffer (selected-window)))
                                               "*Beeper search*")
                                       5))
    (beeper-gui-check "the first line names the text, the accounts and the counts"
                      (beeper-gui-wait `(string-match-p
                                         "\\`Search: harbor · All accounts (3 chats, "
                                         ,first-line)
                                       10)
                      (format "%S" (beeper-gui-eval first-line)))
    (beeper-gui-check "point is on the first section, in sight"
                      (beeper-gui-eval-in-window
                       '(and (looking-at "Chats (3)")
                             (= (window-point) (point))
                             (pos-visible-in-window-p (point-min)))))
    (beeper-gui-shot "search")
    (beeper-gui-key "a")
    (beeper-gui-answer "Discord")
    (beeper-gui-check "a narrows the results to the account chosen"
                      (beeper-gui-wait `(string-match-p "\\`Search: harbor · Discord ("
                                                        ,first-line)
                                       5)
                      (format "%S" (beeper-gui-eval first-line)))
    (beeper-gui-shot "search-discord")
    ;; The window scrolled to the messages, and accounts chosen that
    ;; empty the sections above: the window stays on the messages.
    (beeper-gui-eval-in-window '(progn (goto-char (point-min))
                                       (search-forward "Messages (")
                                       (beginning-of-line)
                                       (recenter 0)
                                       t))
    (beeper-gui-settle)
    (beeper-gui-key "a")
    ;; The prompt starts from the accounts chosen.
    (beeper-gui-wait '(and (active-minibuffer-window) t) 10)
    (beeper-gui-key "ctrl+a" "ctrl+k")
    (beeper-gui-answer "Signal")
    (beeper-gui-check "the window stays on the messages through a redraw"
                      (beeper-gui-wait
                       '(with-current-buffer (window-buffer (selected-window))
                          (and (string-match-p "· Signal (0 chats"
                                               (save-excursion
                                                 (goto-char (point-min))
                                                 (buffer-substring (point) (line-end-position))))
                               (save-excursion
                                 (goto-char (window-start))
                                 (looking-at-p "Messages (0)"))
                               (looking-at-p "Messages (0)")))
                       5)
                      (format "%S" (beeper-gui-eval-in-window
                                    '(buffer-substring-no-properties
                                      (window-start) (min (point-max) (+ (window-start) 40))))))
    (beeper-gui-shot "search-scrolled")
    (beeper-gui-key "q")
    (beeper-gui-check "q returns to the chat list as it was"
                      (beeper-gui-wait '(with-current-buffer (window-buffer (selected-window))
                                          (and (eq major-mode 'beeper-root-mode)
                                               (equal header-line-format "All · Inbox")))
                                       5))))

(beeper-gui-scenario "chat-picture" fake
  "A chat's picture reaches the screen, and so does a new one"
  (beeper-gui-start)
  (let ((close (lambda (got url)
                 (cl-every (lambda (a b) (<= (abs (- a b)) 6)) got
                           (beeper-gui-eval `(beeper-fake-media-color ,url)))))
        (volleyball "mxc://example.invalid/AvatarVolleyballG7s4Xe1")
        (new "mxc://example.invalid/AvatarDesignNewK2w8")
        (id (beeper-gui-chat-id "Design")))
    ;; The fake's pictures are of one color each, so the middle of an
    ;; avatar on the screen tells which picture it shows.
    (beeper-gui-check "the picture was fetched"
                      (beeper-gui-wait `(beeper-image-cached-file ,volleyball)))
    (let ((got (apply #'beeper-gui-shot-pixel "root-avatars"
                      (beeper-gui-eval-in-window '(beeper-gui-avatar-centre "Volleyball")))))
      (beeper-gui-check "the screen shows the chat's picture" (funcall close got volleyball)
                        (format "color %S" got)))
    (let ((before (beeper-gui-eval-in-window '(beeper-gui-avatar-centre "Design team"))))
      (beeper-gui-eval `(progn (beeper-fake-update-chat ,id '((imgURL . ,new))) t))
      (beeper-gui-check "the new picture was fetched"
                        (beeper-gui-wait `(beeper-image-cached-file ,new)))
      (let ((got (apply #'beeper-gui-shot-pixel "root-new-avatar" before)))
        (beeper-gui-check "the screen shows the new picture where the initials were"
                          (funcall close got new)
                          (format "color %S" got))))))

;;;; A chat

(beeper-gui-scenario "chat-opens" fake
  "A chat chosen through vertico opens at its first unread message"
  (beeper-gui-start)
  (beeper-gui-mx "beeper-chat-switch")
  (beeper-gui-type "Design")
  (beeper-gui-shot "switch-prompt")
  (beeper-gui-answer "Design")
  (beeper-gui-check "the chat opened and loaded" (beeper-gui-wait (beeper-gui-chat-loaded-p) 20))
  (beeper-gui-settle)
  (beeper-gui-check "point is at the start of the first unread message"
                    (beeper-gui-eval-in-window
                     '(let ((node (beeper-chat--first-unread-node)))
                        (and node (= (point) (beeper-chat--message-start node))))))
  (beeper-gui-check "point is visible"
                    (beeper-gui-eval-in-window '(and (pos-visible-in-window-p) t)))
  (beeper-gui-shot "chat")
  (beeper-gui-to-input))

(beeper-gui-scenario "read-chat" fake
  "A chat with nothing unread opens at its end, with history above"
  (beeper-gui-start)
  (let ((title (beeper-gui-eval
                '(beeper-chat-title
                  (seq-find (lambda (c) (and (zerop (beeper-chat-unread-count c))
                                             (not (beeper-chat-request-p c))
                                             (beeper-fake-messages (beeper-chat-id c))))
                            (beeper-store-listed-chats))))))
    (beeper-gui-open-chat title)
    (beeper-gui-check "point is at the end"
                      (beeper-gui-eval-in-window '(= (point) (point-max))))
    (beeper-gui-check "the window shows history above the input"
                      (beeper-gui-eval-in-window
                       '(< (window-start) beeper-chat--input-start)))
    (beeper-gui-shot "read-chat")))

(beeper-gui-scenario "send" fake
  "A message typed in the input is sent, and the input cleared"
  (beeper-gui-open-chat "Design")
  (beeper-gui-to-input)
  (beeper-gui-type-input "Hello from the graphical test, **bold** and _italic_")
  (beeper-gui-shot "typed")
  (beeper-gui-key "Return")
  (beeper-gui-check "the input is cleared"
                    (beeper-gui-wait '(with-current-buffer (window-buffer (selected-window))
                                        (string-empty-p (beeper-input-text)))))
  (beeper-gui-check "the message is shown"
                    (beeper-gui-wait (beeper-gui-shows "Hello from the graphical test")))
  (beeper-gui-shot "sent"))

(beeper-gui-scenario "incoming" fake
  "A message arriving while the user types leaves the input alone"
  (beeper-gui-open-chat "Design")
  (beeper-gui-to-input)
  (beeper-gui-type-input "half a sentence")
  (beeper-gui-eval `(beeper-fake-receive ,(beeper-gui-chat-id "Design")
                                         "An incoming message, while you type"))
  (beeper-gui-check "it is shown"
                    (beeper-gui-wait (beeper-gui-shows "An incoming message, while you type")))
  (beeper-gui-settle)
  (beeper-gui-check "the unsent text is untouched"
                    (equal (beeper-gui-eval-in-window '(beeper-input-text)) "half a sentence"))
  (beeper-gui-check "point is still at the end of the input"
                    (beeper-gui-eval-in-window '(= (point) (point-max))))
  (beeper-gui-check "point is visible"
                    (beeper-gui-eval-in-window '(and (pos-visible-in-window-p) t)))
  (beeper-gui-shot "incoming"))

(beeper-gui-scenario "menus" fake
  "The chat menu on ? and the message menu on o"
  (beeper-gui-open-chat "Design")
  (beeper-gui-to-message)
  (beeper-gui-key "question")
  (beeper-gui-check "? opens the chat menu" (beeper-gui-wait (beeper-gui-menu-p 'beeper-chat-menu) 3))
  (beeper-gui-shot "chat-menu")
  (beeper-gui-key "ctrl+g")
  (beeper-gui-settle)
  (beeper-gui-key "o")
  (beeper-gui-check "o opens the message menu" (beeper-gui-wait (beeper-gui-menu-p 'beeper-msg-menu) 3))
  (beeper-gui-shot "message-menu")
  (beeper-gui-key "i")
  (beeper-gui-check "its i shows the message's details"
                    (beeper-gui-wait '(and (get-buffer "*Beeper message*") t) 3)))

(beeper-gui-scenario "react-prompt" fake
  "The reaction prompt, through vertico, names its emoji"
  (beeper-gui-open-chat "Design")
  (beeper-gui-to-message)
  (beeper-gui-key "exclam")
  (beeper-gui-check "a prompt is open" (beeper-gui-wait '(and (active-minibuffer-window) t) 3))
  (beeper-gui-shot "react-prompt"))

(beeper-gui-scenario "older-history" fake
  "Going to the top loads older history, keeping the place"
  (beeper-gui-open-chat "Design")
  (let ((before (beeper-gui-eval-in-window '(hash-table-count beeper-chat--nodes))))
    (beeper-gui-key "alt+less")
    (beeper-gui-check "older messages were loaded"
                      (beeper-gui-wait `(with-current-buffer (window-buffer (selected-window))
                                          (and (not (eq (beeper-chat-history-state) 'loading))
                                               (> (hash-table-count beeper-chat--nodes) ,before)))
                                       10))
    (beeper-gui-shot "top")))

(defun beeper-gui-wheel-to (button done edge)
  "Turn the wheel, BUTTON 4 up or 5 down, until form DONE is true.
Return the notches turned, or a string saying why it stopped: form
EDGE, true when the window shows an end of the loaded history with no
page coming, was true first, or 300 notches did not get there."
  (let ((window (beeper-gui-focus))
        (n 0)
        (stop nil))
    (beeper-gui-xdo "mousemove" "--window" window "600" "400")
    (while (not (or stop (beeper-gui-eval-in-window done)))
      (cond ((beeper-gui-eval-in-window edge)
             (setq stop (format "an end of what is loaded was shown at notch %d" n)))
            ((> (cl-incf n) 300) (setq stop "300 notches did not get there"))
            (t (beeper-gui-xdo "click" (number-to-string button))
               (beeper-gui-settle))))
    (or stop n)))

(beeper-gui-scenario "wheel-pages" fake
  "The wheel loads history both ways before the window reaches an end"
  (beeper-gui-start)
  (let* ((id (beeper-gui-eval
              '(beeper-chat-id
                (seq-find (lambda (c) (> (length (beeper-fake-messages (beeper-chat-id c)))
                                         100))
                          (beeper-store-listed-chats)))))
         (target (beeper-gui-eval `(alist-get 'id (nth 40 (beeper-fake-messages ,id)))))
         (pages `(length (cl-remove-if-not
                          (lambda (r) (equal (plist-get r :path)
                                             ,(format "/v1/chats/%s/messages" id)))
                          (beeper-fake-requests)))))
    (beeper-gui-eval `(progn (beeper-fake-clear-requests)
                             (beeper-chat-open ,id ,target) t))
    (beeper-gui-check "the chat opened at a message away from the newest"
                      (beeper-gui-wait `(with-current-buffer (window-buffer (selected-window))
                                          (and (eq major-mode 'beeper-chat-mode)
                                               (null beeper-chat--loading)
                                               (gethash ,target beeper-chat--nodes)
                                               (not beeper-chat--live-p)))
                                       20))
    (beeper-gui-settle)
    (beeper-gui-log "pages on open: %s" (beeper-gui-eval pages))
    (let ((notches (beeper-gui-wheel-to
                    5 'beeper-chat--live-p
                    '(and (not beeper-chat--live-p) (null beeper-chat--loading)
                          (>= (window-end nil t) beeper-chat--input-start)))))
      (beeper-gui-check "wheeling down reached the newest messages, paging ahead"
                        (numberp notches) notches)
      (beeper-gui-log "down to the newest: %s notches, %s pages, %s messages"
                      notches (beeper-gui-eval pages)
                      (beeper-gui-eval-in-window '(hash-table-count beeper-chat--nodes))))
    (beeper-gui-shot "wheel-newest")
    (let ((notches (beeper-gui-wheel-to
                    4 'beeper-chat--start-p
                    '(and (not beeper-chat--start-p) (null beeper-chat--loading)
                          (<= (window-start)
                              (ewoc-location (ewoc-nth beeper-chat--ewoc 0)))))))
      (beeper-gui-check "wheeling up reached the start of history, paging ahead"
                        (numberp notches) notches)
      (beeper-gui-log "up to the start: %s notches, %s pages, %s messages"
                      notches (beeper-gui-eval pages)
                      (beeper-gui-eval-in-window '(hash-table-count beeper-chat--nodes))))
    (beeper-gui-shot "wheel-start")))

(beeper-gui-scenario "two-windows" fake
  "A chat in two windows"
  (beeper-gui-open-chat "Design")
  (beeper-gui-key "ctrl+x" "2")
  (beeper-gui-check "both windows show the chat"
                    (beeper-gui-wait '(= 2 (length (get-buffer-window-list
                                                    (window-buffer (selected-window)))))
                                     3))
  (beeper-gui-shot "split"))

(beeper-gui-scenario "pictures" fake
  "Avatars and pictures keep to the lines of text"
  (beeper-gui-open-chat "Design")
  ;; A photo arrives from someone who has a picture of their own.
  (beeper-gui-eval
   `(progn (beeper-fake-receive
            ,(beeper-gui-chat-id "Design") nil
            :sender-id "@whatsapp_15550100213:local-whatsapp.localhost"
            :attachments '(((id . "mxc://example.invalid/GuiPhotoR3n7") (type . "img")
                            (mimeType . "image/png") (fileName . "photo.png")
                            (fileSize . 20480) (srcURL . "mxc://example.invalid/GuiPhotoR3n7")
                            (size (width . 800) (height . 450)))))
           t))
  (beeper-gui-check "the photo and its sender's picture were fetched"
                    (beeper-gui-wait
                     '(and (beeper-image-cached-file "mxc://example.invalid/GuiPhotoR3n7")
                           (beeper-image-cached-file "mxc://example.invalid/AvatarJulesP4k9Wm2Zx7")
                           t)))
  (beeper-gui-settle)
  (let ((line (beeper-gui-eval '(frame-char-height)))
        (avatars (beeper-gui-eval-in-window '(beeper-gui-avatar-line-heights)))
        (pictures (beeper-gui-eval-in-window '(beeper-gui-pictures))))
    (beeper-gui-check "a line beside an avatar is as tall as a line of text"
                      (and (>= (length avatars) 4)
                           (cl-every (lambda (h) (= h line)) avatars))
                      (format "a line is %s; found %S" line avatars))
    (beeper-gui-check "the photo is shown as a picture"
                      (cl-find 'png pictures :key #'car)
                      (format "%S" pictures))
    (beeper-gui-check "a picture's strips are each one line tall and cover it"
                      (and pictures
                           (cl-every (pcase-lambda (`(,_ ,height ,strips))
                                       (and (cl-every (lambda (h) (= h line)) strips)
                                            (= height (* line (length strips)))))
                                     pictures))
                      (format "a line is %s; found %S" line pictures)))
  (beeper-gui-shot "pictures"))

(beeper-gui-scenario "dark-theme" fake
  "The chat list and a chat in a dark theme"
  (beeper-gui-eval '(progn (load-theme 'modus-vivendi t) t))
  (beeper-gui-open-chat "Design")
  (beeper-gui-shot "dark-chat")
  (beeper-gui-mx "beeper")
  (beeper-gui-shot "dark-root"))

;;;; Merged chats

(defun beeper-gui-notes-right-p (notes)
  "Return non-nil if NOTES, from `beeper-gui-source-notes', are right.
The first message and each from another chat than the one before have
a note with a badge; no other message has one."
  (and notes
       (cl-loop for (chat note badge) in notes
                for prev = nil then prev-chat
                for prev-chat = chat
                always (if (equal chat prev)
                           (null note)
                         (and note badge)))))

(beeper-gui-scenario "merged-notes" fake
  "A merged chat names each member where it changes, and keeps that paging back"
  ;; More WhatsApp history than the chat opens with.
  (beeper-gui-eval
   '(progn (beeper-fake-add-older-messages
            (car (beeper-fake--union-members
                  (seq-find (lambda (c) (equal (alist-get 'title c) "Sophie Morgan"))
                            (hash-table-values beeper-fake--chats))))
            80)
           t))
  (beeper-gui-open-chat "Sophie Morgan")
  (beeper-gui-check "the members are fetched and the notes drawn"
                    (beeper-gui-wait
                     '(with-current-buffer (window-buffer (selected-window))
                        (and (cl-every #'beeper-store-chat
                                       (beeper-chat-merged-ids (beeper-chat-buffer-chat)))
                             (not (beeper-chat--pending-p))
                             (cl-some #'cadr (beeper-gui-source-notes))))
                     10))
  (beeper-gui-settle)
  (let ((notes (beeper-gui-eval-in-window '(beeper-gui-source-notes))))
    (beeper-gui-check "a note with a badge where the member changes, and nowhere else"
                      (beeper-gui-notes-right-p notes)
                      (format "%S" (cl-remove nil (mapcar #'cadr notes))))
    (beeper-gui-check "notes name WhatsApp and Signal"
                      (cl-every (lambda (name)
                                  (cl-some (lambda (note)
                                             (and (cadr note)
                                                  (string-suffix-p (concat " " name " ──")
                                                                   (cadr note))))
                                           notes))
                                '("WhatsApp" "Signal"))
                      (format "%S" (delete-dups (mapcar #'cadr notes)))))
  ;; The last change of member, in the middle of the window.
  (beeper-gui-eval-in-window
   '(let ((pos beeper-chat--input-start) (found nil))
      (while (and (not found) (> pos (point-min)))
        (setq pos (previous-single-property-change pos 'beeper-msg-part nil (point-min)))
        (when (equal (get-text-property pos 'beeper-msg-part) '(separator . source))
          (setq found pos)))
      (goto-char found)
      (recenter)
      t))
  (beeper-gui-settle)
  (beeper-gui-shot "merged-notes")
  (let ((before (beeper-gui-eval-in-window '(hash-table-count beeper-chat--nodes))))
    (beeper-gui-key "alt+less")
    (beeper-gui-check "older messages were loaded"
                      (beeper-gui-wait `(with-current-buffer (window-buffer (selected-window))
                                          (and (not (eq (beeper-chat-history-state) 'loading))
                                               (> (hash-table-count beeper-chat--nodes) ,before)))
                                       10)))
  (beeper-gui-settle)
  (let ((notes (beeper-gui-eval-in-window '(beeper-gui-source-notes))))
    (beeper-gui-check "after paging back, the notes are still right"
                      (beeper-gui-notes-right-p notes)
                      (format "%S" (cl-remove nil (mapcar #'cadr notes)))))
  (beeper-gui-shot "merged-notes-older"))

(defun beeper-gui-target-line ()
  "Return the text of the send target line in the selected window, or nil."
  (beeper-gui-eval-in-window '(and beeper-input--target-shown
                                   (string-trim beeper-input--target-shown))))

(defun beeper-gui-pick-target (keys name)
  "Press KEYS to pick the send target, answer NAME, and check the line."
  (apply #'beeper-gui-key keys)
  (beeper-gui-check (format "%s asks for the member" (string-join keys " "))
                    (beeper-gui-wait '(and (active-minibuffer-window) t) 5))
  (beeper-gui-answer name)
  (beeper-gui-check (format "the target line names %s" name)
                    (beeper-gui-wait `(with-current-buffer (window-buffer (selected-window))
                                        (and beeper-input--target-shown
                                             (string-suffix-p ,(concat " " name)
                                                              beeper-input--target-shown)))
                                     5)
                    (format "%S" (beeper-gui-target-line))))

(beeper-gui-scenario "merged-target" fake
  "A merged chat shows its send target; RET on it and C-c C-o pick another"
  (beeper-gui-open-chat "Sophie Morgan")
  (beeper-gui-check "the members are fetched"
                    (beeper-gui-wait
                     '(with-current-buffer (window-buffer (selected-window))
                        (cl-every #'beeper-store-chat
                                  (beeper-chat-merged-ids (beeper-chat-buffer-chat))))
                     10))
  (beeper-gui-settle)
  (beeper-gui-check "her latest message is on Signal, so the target is"
                    (string-suffix-p " Signal" (or (beeper-gui-target-line) ""))
                    (format "%S" (beeper-gui-target-line)))
  (beeper-gui-check "the target line has the network's badge"
                    (beeper-gui-eval-in-window
                     '(save-excursion
                        (goto-char beeper-chat--input-start)
                        (and (text-property-search-forward
                              'display nil (lambda (_ v) (imagep v)))
                             (< (point) beeper-input--start)))))
  (beeper-gui-to-input)
  (beeper-gui-shot "merged-target")
  ;; Up from the input, onto the target line, and RET.
  (beeper-gui-key "ctrl+p")
  (beeper-gui-check "C-p from the input reaches the target line's button"
                    (beeper-gui-wait '(with-current-buffer (window-buffer (selected-window))
                                        (and (button-at (point)) t))
                                     3))
  (beeper-gui-pick-target '("Return") "WhatsApp")
  (beeper-gui-shot "merged-target-whatsapp")
  (beeper-gui-pick-target '("ctrl+c" "ctrl+o") "Signal")
  (beeper-gui-pick-target '("ctrl+c" "ctrl+o") "WhatsApp")
  (beeper-gui-to-input)
  (beeper-gui-type-input "Through WhatsApp, as picked")
  (beeper-gui-key "Return")
  (beeper-gui-check "the message is shown"
                    (beeper-gui-wait (beeper-gui-shows "Through WhatsApp, as picked")))
  ;; The text shows in the input until the server took it, so the
  ;; message itself is waited for.
  (beeper-gui-check "it went to the WhatsApp member"
                    (beeper-gui-wait
                     '(with-current-buffer (window-buffer (selected-window))
                        (let ((wa (car (beeper-chat-merged-ids (beeper-chat-buffer-chat)))))
                          (and (cl-find-if (lambda (m)
                                             (and (equal (beeper-msg-chat-id m) wa)
                                                  (string-search "Through WhatsApp, as picked"
                                                                 (or (beeper-msg-text m) ""))))
                                           (ewoc-collect beeper-chat--ewoc #'always))
                               t)))
                     10))
  (beeper-gui-settle)
  (beeper-gui-shot "merged-target-sent"))

(beeper-gui-scenario "merged-info" fake
  "A merged chat's info lists its members with badges; RET shows a member's info"
  (beeper-gui-start)
  (beeper-gui-eval-in-window
   '(let ((chat (seq-find (lambda (c) (and (beeper-chat-merged-ids c)
                                           (equal (beeper-chat-title c) "Sophie Morgan")))
                          (beeper-store-chats))))
      (beeper-root--flush)
      (goto-char (ewoc-location (gethash (beeper-chat-id chat) beeper-root--nodes)))
      t))
  (beeper-gui-key "i")
  (beeper-gui-check "i shows the merged chat's info with both members"
                    (beeper-gui-wait `(and (eq (buffer-local-value
                                                'major-mode (window-buffer (selected-window)))
                                               'beeper-info-mode)
                                           ,(beeper-gui-shows "Members (2):"))
                                     10))
  (beeper-gui-settle)
  (dolist (text '("Type: merged chat" "Sophie Morgan, " "WhatsApp (default)" "Signal"
                  "[Mute]" "[Pin]" "[Archive]" "[Make low priority]"))
    (beeper-gui-check (format "the info shows %S" text)
                      (beeper-gui-eval (beeper-gui-shows text))))
  (beeper-gui-check "no participants or timer for a merged chat"
                    (not (or (beeper-gui-eval (beeper-gui-shows "Participants"))
                             (beeper-gui-eval (beeper-gui-shows "Disappearing")))))
  (beeper-gui-check "each member line has its network's badge"
                    (beeper-gui-eval-in-window
                     '(save-excursion
                        (goto-char (point-min))
                        (search-forward "Members (2):\n")
                        (cl-loop repeat 2
                                 always (let ((end (line-end-position)))
                                          (prog1 (text-property-search-forward
                                                  'display nil
                                                  (lambda (_ v) (and (imagep v)
                                                                     (< (point) end))))
                                            (forward-line 1)))))))
  (beeper-gui-shot "merged-info")
  ;; TAB reaches the first member, RET shows its own info.
  (beeper-gui-eval-in-window '(progn (goto-char (point-min)) t))
  (beeper-gui-key "Tab")
  (beeper-gui-check "TAB lands on the first member"
                    (beeper-gui-wait '(with-current-buffer (window-buffer (selected-window))
                                        (let ((b (button-at (point))))
                                          (and b (eq (button-type b) 'beeper-info-member))))
                                     3))
  (beeper-gui-key "Return")
  (beeper-gui-check "RET shows the WhatsApp member's own info"
                    (beeper-gui-wait `(and ,(beeper-gui-shows "Type: direct chat")
                                           ,(beeper-gui-shows "Network: WhatsApp"))
                                     10))
  (beeper-gui-check "no chat buffer was opened for the member"
                    (beeper-gui-eval
                     '(let ((merged (seq-find (lambda (c) (and (beeper-chat-merged-ids c)
                                                               (equal (beeper-chat-title c)
                                                                      "Sophie Morgan")))
                                              (beeper-store-chats))))
                        (not (beeper-store-chat-buffer
                              (car (beeper-chat-merged-ids merged)))))))
  (beeper-gui-settle)
  (beeper-gui-shot "merged-member-info"))

(beeper-gui-scenario "merge-prompt" fake
  "Chats to merge are typed in one prompt, separated by \";\"; RET ends it"
  (beeper-gui-start)
  (beeper-gui-eval-in-window
   '(progn (beeper-root--flush)
           (goto-char (ewoc-location
                       (gethash (beeper-chat-id
                                 (seq-find (lambda (c) (equal (beeper-chat-title c)
                                                              "Tobias Barker"))
                                           (beeper-store-listed-chats)))
                                beeper-root--nodes)))
           t))
  (beeper-gui-mx "beeper-chat-merge")
  (beeper-gui-check "the prompt says how to separate chats"
                    (beeper-gui-wait '(and (active-minibuffer-window)
                                           (string-prefix-p
                                            "Merge chats (separate chats with \";\")"
                                            (minibuffer-prompt)))
                                     5))
  (beeper-gui-check "it starts with the chat at point and a separator"
                    (equal (beeper-gui-prompt-contents) "Tobias Barker; ")
                    (format "%S" (beeper-gui-prompt-contents)))
  (beeper-gui-check "the chats offered are annotated with their date"
                    (beeper-gui-eval
                     '(with-current-buffer (window-buffer (active-minibuffer-window))
                        (let ((annotate (completion-metadata-get
                                         (completion-metadata
                                          "" minibuffer-completion-table
                                          minibuffer-completion-predicate)
                                         'annotation-function)))
                          (and annotate
                               (string-match-p "  Signal • .*  [0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'"
                                               (funcall annotate "Katherine Lowe")))))))
  (beeper-gui-type "Katherine")
  (beeper-gui-shot "merge-prompt")
  ;; RET takes the chat Vertico shows first and ends the prompt: the
  ;; one-chat-at-a-time prompt this replaced took it as one more chat.
  (beeper-gui-key "Return")
  (beeper-gui-check "RET ends the choice and asks for the name, prefilled"
                    (beeper-gui-wait '(let ((window (active-minibuffer-window)))
                                        (and window
                                             (with-current-buffer (window-buffer window)
                                               (and (string-prefix-p "Name of the merged chat"
                                                                     (minibuffer-prompt))
                                                    (equal (minibuffer-contents-no-properties)
                                                           "Tobias Barker")))))
                                     5)
                    (format "%S" (beeper-gui-prompt-contents)))
  (beeper-gui-key "Return")
  (beeper-gui-check "the merged chat of both comes in"
                    (beeper-gui-wait
                     '(and (seq-find (lambda (c)
                                       (equal (mapcar (lambda (id)
                                                        (let ((member (beeper-store-chat id)))
                                                          (and member (beeper-chat-title member))))
                                                      (beeper-chat-merged-ids c))
                                              '("Tobias Barker" "Katherine Lowe")))
                                     (beeper-store-listed-chats))
                           t)
                     10))
  (beeper-gui-check "the chat list shows it in place of its members"
                    (beeper-gui-wait
                     '(with-current-buffer (beeper-root-buffer)
                        (beeper-root--flush)
                        (let ((merged (seq-find (lambda (c) (equal (beeper-chat-title c)
                                                                   "Tobias Barker"))
                                                (beeper-store-listed-chats))))
                          (and (beeper-chat-merged-p merged)
                               (gethash (beeper-chat-id merged) beeper-root--nodes)
                               (= 1 (cl-count-if
                                     (lambda (c) (member (beeper-chat-title c)
                                                         '("Tobias Barker"
                                                           "Katherine Lowe")))
                                     (beeper-store-listed-chats)))
                               (save-excursion (goto-char (point-min))
                                               (search-forward "«Tobias Barker»" nil t))
                               t)))
                     10))
  (beeper-gui-settle)
  (beeper-gui-shot "merge-done"))

;;;; Accounts and sign-in

(beeper-gui-scenario "login-qr" fake
  "A network login shows its QR code as an image that scans"
  (beeper-gui-eval '(progn (beeper-fake-login-wait 60) t))
  (beeper-gui-start)
  (beeper-gui-mx "beeper-accounts")
  (beeper-gui-check "the accounts buffer is shown"
                    (beeper-gui-wait '(eq (buffer-local-value 'major-mode (window-buffer (selected-window)))
                                          'beeper-accounts-mode)))
  (beeper-gui-key "a")
  (beeper-gui-check "asked for the network" (beeper-gui-wait '(and (active-minibuffer-window) t) 5))
  (beeper-gui-answer "whatsapp device")
  (beeper-gui-check "asked for the way" (beeper-gui-wait '(and (active-minibuffer-window) t) 5))
  (beeper-gui-answer "QR")
  (beeper-gui-check "the login buffer shows a code"
                    (beeper-gui-wait '(let ((b (get-buffer "*Beeper login*")))
                                        (and b (with-current-buffer b
                                                 (save-excursion
                                                   (goto-char (point-min))
                                                   (and (search-forward "The code's text" nil t) t)))))))
  (beeper-gui-check "it is an image"
                    (beeper-gui-eval '(with-current-buffer "*Beeper login*"
                                        (save-excursion
                                          (goto-char (point-min))
                                          (and (text-property-search-forward
                                                'display nil (lambda (_ v) (imagep v)))
                                               t)))))
  (let ((codes (beeper-gui-shot "login-qr" t)))
    (beeper-gui-check "the screen shows a QR code holding the login link"
                      (member "https://example.invalid/link#CT3IYFkGLMusIYseMwn3RiiD" codes)
                      (format "found %S" codes))))

(beeper-gui-scenario "verify-qr" fake
  "Device verification shows a QR code that scans to the right bytes"
  (beeper-gui-eval '(progn (beeper-fake--set beeper-fake--app 'state "needs-verification") t))
  (beeper-gui-mx "beeper-setup")
  (beeper-gui-check "asked how to verify" (beeper-gui-wait '(and (active-minibuffer-window) t) 10))
  (beeper-gui-answer "another device")
  (beeper-gui-check "asked for the method"
                    (beeper-gui-wait '(and (active-minibuffer-window)
                                           (string-match-p "by: " (minibuffer-prompt))
                                           t)
                                     10))
  (beeper-gui-answer "scan")
  (beeper-gui-check "the verification buffer shows the code"
                    (beeper-gui-wait '(and (get-buffer "*Beeper verification*") t)))
  (let ((codes (beeper-gui-shot "verify-qr" t))
        (expected (base64-decode-string
                   (beeper-gui-eval '(beeper-fake--verification-qr "fake-verification-1")))))
    (beeper-gui-check "the screen shows a QR code holding the verification bytes"
                      (member expected codes)
                      (format "found %d codes" (length codes))))
  (beeper-gui-eval '(progn (beeper-fake-scan-qr) t))
  (beeper-gui-check "asked whether the scan was accepted"
                    (beeper-gui-wait '(and (active-minibuffer-window)
                                           (string-match-p "scanned" (minibuffer-prompt))
                                           t)
                                     10))
  (beeper-gui-answer "yes")
  (beeper-gui-check "signed in"
                    (beeper-gui-wait '(equal (alist-get 'state beeper-fake--app) "ready") 15))
  (beeper-gui-shot "verified"))

;;;; Live, read only

(beeper-gui-scenario "root" live
  "The chat list loads"
  (beeper-gui-start)
  (beeper-gui-shot "root"))

(beeper-gui-scenario "chats" live
  "The first three chats open and load"
  (beeper-gui-start)
  (dotimes (i 3)
    (beeper-gui-mx "beeper")
    (beeper-gui-eval-in-window `(progn (goto-char (point-min))
                                       (let ((n 0))
                                         (while (and (not (eobp))
                                                     (or (not (beeper-chat-at-point))
                                                         (< (cl-incf n) ,(1+ i))))
                                           (forward-line 1)))
                                       t))
    (beeper-gui-key "Return")
    (beeper-gui-check (format "chat %d opened and loaded" (1+ i))
                      (beeper-gui-wait (beeper-gui-chat-loaded-p) 20))
    (beeper-gui-shot (format "chat-%d" (1+ i)))))

(beeper-gui-scenario "requests" live
  "The Requests view and a request chat"
  (beeper-gui-start)
  (beeper-gui-key "v")
  (beeper-gui-check "asked for a view" (beeper-gui-wait '(and (active-minibuffer-window) t) 5))
  (beeper-gui-answer "Requests")
  (beeper-gui-shot "requests")
  (beeper-gui-eval-in-window '(progn (goto-char (point-min))
                                     (while (and (not (eobp)) (not (beeper-chat-at-point)))
                                       (forward-line 1))
                                     t))
  (beeper-gui-key "Return")
  (beeper-gui-check "the request chat opened and loaded"
                    (beeper-gui-wait (beeper-gui-chat-loaded-p) 20))
  (beeper-gui-shot "request-chat"))

(provide 'beeper-gui-scenarios)

;;; beeper-gui-scenarios.el ends here
