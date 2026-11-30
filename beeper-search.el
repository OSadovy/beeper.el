;;; beeper-search.el --- Searching chats and messages  -*- lexical-binding: t; -*-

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

;; Two searches.
;;
;; `beeper-search' runs Beeper's unified search and shows its three
;; sections (chats, groups with a matching member, messages) in the
;; buffer *Beeper search*.  The unified search route takes only the
;; text, so the accounts chosen narrow the results here, and choosing
;; others asks the server nothing.
;;
;; `beeper-search-messages' sets criteria in a transient menu and lists
;; the matching messages in the same buffer, a page at a time.
;;
;; Both only send GET requests.  The chat list knows nothing of them:
;; chats are drawn here with its public functions, and the results
;; follow the store's hooks on their own.

;;; Code:

(require 'cl-lib)
(require 'ewoc)
(require 'subr-x)
(require 'transient)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-html)
(require 'beeper-msg)
(require 'beeper-root)
(require 'beeper-view)

(autoload 'beeper-chat-open "beeper-chat")
(declare-function beeper-chat-buffer-chat "beeper-chat" ())

(defgroup beeper-search nil
  "Searching chats and messages."
  :group 'beeper
  :prefix "beeper-search-")

(defface beeper-search-heading '((t :inherit bold))
  "Face for section headings and the title of search results."
  :group 'beeper-search)

(defface beeper-search-chat '((t :inherit font-lock-function-name-face))
  "Face for the chat's name in a message result."
  :group 'beeper-search)

(defface beeper-search-sender '((t :inherit font-lock-variable-name-face))
  "Face for the sender's name in a message result."
  :group 'beeper-search)

(defface beeper-search-time '((t :inherit shadow))
  "Face for the time of a message result."
  :group 'beeper-search)

(defface beeper-search-note '((t :inherit font-lock-doc-face))
  "Face for criteria, notes and the state of a search."
  :group 'beeper-search)

(defface beeper-search-error '((t :inherit error))
  "Face for a search that failed."
  :group 'beeper-search)

(defconst beeper-search--page-size 20
  "Messages per page of a message search; the server's maximum.")

(defvar beeper-search--history nil
  "Minibuffer history of search texts.")

;;;; Shared helpers

(defun beeper-search--plural (n word)
  "Return N followed by WORD, with an s unless N is 1."
  (format "%d %s%s" n word (if (= n 1) "" "s")))

(defun beeper-search--chat (msg chats)
  "Return the chat of MSG: the store's, else from CHATS, an alist by ID."
  (let ((id (beeper-msg-chat-id msg)))
    (or (beeper-store-chat id) (cdr (assoc id chats)))))

(defun beeper-search--chat-title (msg chat)
  "Return the name of CHAT, the chat of MSG, on one line."
  (beeper-html-one-line (or (and chat (beeper-chat-title chat))
                             (beeper-msg-chat-id msg)
                             "")))

(defun beeper-search--sender (msg)
  "Return the name of MSG's sender, propertized."
  (propertize (if (beeper-msg-sender-p msg)
                  "You"
                (beeper-html-one-line (or (beeper-msg-sender-name msg) "?")))
              'face 'beeper-search-sender))

(defun beeper-search--text (msg)
  "Return MSG's text on one line, or a description of its content."
  (or (beeper-msg-summary msg) "(no text)"))

(defun beeper-search--hit-props (string msg chat)
  "Mark STRING as the result for MSG in CHAT, and return it."
  (add-text-properties 0 (length string)
                       (list 'beeper-msg msg 'beeper-chat chat
                             'beeper-search-hit t
                             'beeper-search-key (cons 'messages
                                                      (beeper-msg-id msg)))
                       string)
  string)

(defun beeper-search--open-msg (msg)
  "Open the chat of MSG at MSG."
  (beeper-chat-open (beeper-msg-chat-id msg) (beeper-msg-id msg)))

(defun beeper-search--error-text (err)
  "Return a sentence describing the failed request ERR."
  (if (and (beeper-api-error-p err)
           (eq (beeper-api-error-kind err) 'connection))
      (format "the Beeper server did not answer (%s)"
              (beeper-api-error-string err))
    (beeper-api-error-string err)))

(defun beeper-search--failure-text (err &optional retry)
  "Return what to show of the search ERR ended; RETRY is the key to try again.
Without RETRY, the text only says what happened.  ERR is a
`beeper-api-error', or `disconnected' for results dropped as the store
emptied.  A search whose connection closed first did not fail: it was
not answered, and can be asked again of the next connection, see
`beeper-api-error-closed-p'."
  (cond ((eq err 'disconnected)
         (concat "Not connected: the results came from a connection since \
closed."
                 (and retry (format "  Press %s to search again once \
connected." retry))))
        ((beeper-api-error-closed-p err)
         (concat "Not answered: the connection to the server closed first."
                 (and retry (format "  Press %s to search again." retry))))
        (t (concat (format "Search failed: %s."
                           (beeper-search--error-text err))
                   (and retry (format "  Press %s to try again." retry))))))

(defun beeper-search--failure-state (err)
  "Return the state of the search ERR ended, in a word or two.
ERR is as for `beeper-search--failure-text'."
  (cond ((eq err 'disconnected) "not connected")
        ((beeper-api-error-closed-p err) "not answered")
        (t "failed")))

;;;; The results buffer: state

(defconst beeper-search--buffer-name "*Beeper search*")

(defconst beeper-search--redraw-delay 0.05
  "Seconds after a chat in the results changes before they are redrawn.")

(defvar beeper-search--live nil
  "The live buffers in `beeper-search-mode'.
The store's and windows' hooks are on while there is one.")

(defvar-local beeper-search--ewoc nil
  "The ewoc of the results shown.")

(defvar-local beeper-search--buffer-criteria nil
  "Criteria of the search shown, a plist as `beeper-search--criteria'.
A search of chats and messages has only :text and :accounts.")

(defvar-local beeper-search--gen 0
  "Incremented when the search restarts; older callbacks do nothing.")

(defvar-local beeper-search--unified nil
  "The search of chats and messages shown, a `beeper-search--answer'.
Nil for a message search.")

(defvar-local beeper-search--ids nil
  "IDs of the chats in the answer to the search of chats and messages.
Those the accounts chosen leave out too, as a change may bring them in.")

(defvar-local beeper-search--shown nil
  "What the search of chats and messages shows, to tell when it changes.
A list of the IDs of the chats, of the groups and of the messages.")

(defvar-local beeper-search--dirty nil
  "Hash table of the IDs of chats changed since the results were drawn.")

(defvar-local beeper-search--rebuild nil
  "Non-nil when the results must be drawn afresh at the next flush.")

(defvar-local beeper-search--format-time nil
  "The function formatting message times, for the day drawn on.
See `beeper-root-time-formatter'.")

(defvar-local beeper-search--day-end 0.0
  "When the day the search of chats and messages was drawn on ends.
In seconds since the epoch: its times say \"today\" until then.")

(defvar-local beeper-search--timer nil
  "The timer that will flush the results, or nil.")

(defvar-local beeper-search--chats nil
  "Alist of chat ID to `beeper-chat' from the pages received.")

(defvar-local beeper-search--cursor nil
  "Cursor of the next page, or nil.")

(defvar-local beeper-search--more-p nil
  "Non-nil when the server has more results.")

(defvar-local beeper-search--loading nil
  "Non-nil while a page is being fetched.")

(defvar-local beeper-search--failure nil
  "The `beeper-api-error' the last page ended with, or nil.
Or `disconnected' when the results were dropped as the store emptied.")

(defun beeper-search--stop-timer ()
  "Cancel the timer that would flush the current results buffer."
  (when (timerp beeper-search--timer)
    (cancel-timer beeper-search--timer))
  (setq beeper-search--timer nil))

(defun beeper-search--reset (&optional printer)
  "Empty the current results buffer for a new search.
PRINTER is the printer of its ewoc; without it, the ewoc is left to
the first drawing.  Callbacks of the search shown until now do
nothing from now on."
  (let ((inhibit-read-only t))
    (erase-buffer))
  (cl-incf beeper-search--gen)
  (beeper-search--stop-timer)
  (clrhash beeper-search--dirty)
  (setq beeper-search--ewoc (and printer (ewoc-create printer nil nil t))
        beeper-search--unified nil
        beeper-search--ids nil
        beeper-search--shown nil
        beeper-search--rebuild nil
        beeper-search--chats nil
        beeper-search--cursor nil
        beeper-search--more-p nil
        beeper-search--failure nil
        beeper-search--loading nil))

(defun beeper-search--buffer ()
  "Return the results buffer, in `beeper-search-mode', creating it if needed."
  (let ((buffer (get-buffer-create beeper-search--buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'beeper-search-mode)
        (beeper-search-mode)))
    buffer))

;;;; Positions

;; Every line of the results carries a `beeper-search-key' naming what
;; it shows, so that point, the windows and the mark find it again
;; after a redraw, see beeper-view.el.

(defun beeper-search--anchor (pos &optional footer)
  "Return what is at POS, for finding it again after the results change.
That is `end' at or after FOOTER, when given; otherwise the key of the
line at POS, the column and the line's number."
  (if (and footer (>= pos footer))
      'end
    (save-excursion
      (goto-char pos)
      (list (get-text-property pos 'beeper-search-key)
            (current-column)
            (line-number-at-pos)))))

(defun beeper-search--anchor-position (anchor &optional first-new)
  "Return the position of ANCHOR from `beeper-search--anchor'.
The line with its key, else its line number.  FIRST-NEW is the node of
the first result just added, where an anchor at the end goes; with
none, return nil for it."
  (if (eq anchor 'end)
      (and first-new (ewoc-location first-new))
    (pcase-let ((`(,key ,column ,line) anchor))
      (save-excursion
        (goto-char (point-min))
        (if-let* ((match (and key (text-property-search-forward
                                   'beeper-search-key key #'equal))))
            (goto-char (prop-match-beginning match))
          (forward-line (1- line)))
        (move-to-column column)
        (point)))))

(defun beeper-search--goto-start ()
  "Move point, in every window too, to the start of the results."
  (let ((pos (save-excursion
               (goto-char (point-min))
               (if-let* ((match (text-property-search-forward
                                 'beeper-search-start t t)))
                   (prop-match-beginning match)
                 (point-min)))))
    (goto-char pos)
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window pos))))

;;;; Search of chats and messages

(cl-defstruct (beeper-search--answer (:constructor beeper-search--answer-make)
                                     (:copier nil))
  "A search of chats and messages, as the results buffer shows it.
STATUS is `loading', `done' or `error', and ERROR the
`beeper-api-error' it ended with, or `disconnected', see
`beeper-search--failure-text'.  CHATS and GROUPS are lists of
`beeper-chat'; MESSAGES a list of (MSG . CHAT); MORE-P non-nil when
the server has more messages.  COUNTS holds the numbers of chats,
groups and messages drawn, after narrowing to the accounts chosen."
  status error chats groups messages more-p counts)

(defun beeper-search--parse (json)
  "Return (CHATS GROUPS MESSAGES MORE-P) from the unified search JSON.
A message's chat is the one the answer has; the store's is taken
when the results are drawn."
  (let* ((results (alist-get 'results json))
         (messages (alist-get 'messages results))
         (chats (mapcar (lambda (cell)
                          (cons (symbol-name (car cell))
                                (beeper-api-chat (cdr cell))))
                        (alist-get 'chats messages))))
    (list (mapcar #'beeper-api-chat (alist-get 'chats results))
          (mapcar #'beeper-api-chat (alist-get 'in_groups results))
          (mapcar (lambda (item)
                    (let ((msg (beeper-api-msg item)))
                      (cons msg (cdr (assoc (beeper-msg-chat-id msg) chats)))))
                  (alist-get 'items messages))
          (eq (alist-get 'hasMore messages) t))))

(defun beeper-search--accounts-text (accounts names)
  "Return the names of ACCOUNTS, a list of IDs; none means all.
NAMES is the alist of `beeper-root-account-name-alist'."
  (if accounts
      (mapconcat (lambda (id) (beeper-search--account-name id names))
                 accounts ", ")
    "All accounts"))

(defun beeper-search--answer-state-text (state)
  "Return how far STATE got, in words: its counts once done."
  (pcase (beeper-search--answer-status state)
    ('loading "searching…")
    ('error (beeper-search--failure-state (beeper-search--answer-error state)))
    (_ (pcase-let ((`(,chats ,groups ,messages)
                    (or (beeper-search--answer-counts state) '(0 0 0))))
         (format "%s, %s, %s"
                 (beeper-search--plural chats "chat")
                 (beeper-search--plural groups "group")
                 (beeper-search--plural messages "message"))))))

(defun beeper-search--unified-header (state accounts)
  "Return the first line of the results of STATE, and a blank line.
It names the text, ACCOUNTS, the names of the accounts chosen, as a
button choosing others, and the counts."
  (concat
   (propertize (format "Search: %s · "
                       (plist-get beeper-search--buffer-criteria :text))
               'face 'beeper-search-heading)
   (make-text-button accounts nil
                     'action (lambda (_)
                               (call-interactively
                                #'beeper-search-choose-accounts))
                     'follow-link t
                     'help-echo "Choose the accounts to show results from")
   (propertize (format " (%s)" (beeper-search--answer-state-text state))
               'face 'beeper-search-heading)
   "\n\n"))

(defun beeper-search--unified-message-line (msg chat)
  "Return the line for message MSG in CHAT, newline included."
  (let* ((width beeper-view-width)
         (prefix (concat (propertize (beeper-search--chat-title msg chat)
                                     'face 'beeper-search-chat)
                         " · " (beeper-search--sender msg) ": "))
         (time (beeper-msg-time msg))
         (suffix (if time
                     (concat " · "
                             (propertize (funcall beeper-search--format-time time)
                                         'face 'beeper-search-time))
                   ""))
         (room (max 10 (- width (string-width prefix) (string-width suffix))))
         (text (truncate-string-to-width (beeper-search--text msg) room
                                         nil nil "…"))
         (line (concat (truncate-string-to-width (concat prefix text suffix)
                                                 width nil nil "…")
                       "\n")))
    (beeper-search--hit-props line msg chat)))

(defun beeper-search-all-messages ()
  "Search the messages of the search of chats and messages shown.
They are listed a page at a time, in the same buffer, with the search's
text and accounts."
  (interactive nil beeper-search-mode)
  (if (null beeper-search--unified)
      (beeper-report 'search-more 'refused
                     "Not a search of chats and messages")
    (beeper-search--messages-show
     (list :text (plist-get beeper-search--buffer-criteria :text)
           :accounts (plist-get beeper-search--buffer-criteria :accounts))
     (current-buffer))))

(defun beeper-search--unified-print (item)
  "Insert ITEM of the search of chats and messages; the ewoc's printer."
  (pcase item
    (`(heading ,section ,text ,first)
     (insert (if first "" "\n")
             (propertize text 'face 'beeper-search-heading
                         'beeper-search-start first
                         'beeper-search-key (cons 'heading section))
             "\n"))
    (`(chat ,chat ,section ,line)
     (insert (propertize line 'beeper-search-key
                         (cons section (beeper-chat-id chat)))))
    (`(message ,msg ,chat)
     (insert (beeper-search--unified-message-line msg chat)))
    (`(note ,key ,text ,face ,first)
     (insert (propertize (concat text "\n") 'face face
                         'beeper-search-start first
                         'beeper-search-key (cons 'note key))))
    ('(more)
     (insert (propertize "\n" 'beeper-search-key '(more))
             (propertize
              (make-text-button
               "[All matching messages]" nil
               'action (lambda (_) (beeper-search-all-messages))
               'follow-link t
               'help-echo "Search messages only, a page at a time")
              'beeper-search-key '(more))
             "\n"))))

(defun beeper-search--single-account ()
  "Return the account chosen when it is the only one, else nil.
Chat lines leave its network out, as the chat list does."
  (let ((accounts (plist-get beeper-search--buffer-criteria :accounts)))
    (and accounts (null (cdr accounts)) (car accounts))))

(defun beeper-search--shown-results (state)
  "Return (CHATS GROUPS MESSAGES) of STATE to show now.
They are narrowed to the accounts chosen, as the store has them now."
  (let* ((accounts (plist-get beeper-search--buffer-criteria :accounts))
         (fresh (lambda (chat)
                  (or (beeper-store-chat (beeper-chat-id chat)) chat)))
         ;; A member of a merged chat is never a result of its own; the
         ;; merged chat is under its members' accounts.
         (keep-chat (lambda (chat)
                      (and (beeper-store-listed-p chat)
                           (or (null accounts)
                               (cl-intersection
                                accounts (beeper-store-chat-accounts chat)
                                :test #'equal))))))
    (list (cl-remove-if-not keep-chat
                            (mapcar fresh (beeper-search--answer-chats state)))
          (cl-remove-if-not keep-chat
                            (mapcar fresh (beeper-search--answer-groups state)))
          (cl-remove-if-not
           (lambda (cell)
             (or (null accounts)
                 (member (or (beeper-msg-account-id (car cell))
                             (and (cdr cell) (beeper-chat-account-id (cdr cell))))
                         accounts)))
           (mapcar (lambda (cell)
                     (cons (car cell)
                           (or (beeper-store-chat (beeper-msg-chat-id (car cell)))
                               (cdr cell))))
                   (beeper-search--answer-messages state))))))

(defun beeper-search--shown-ids (shown)
  "Return the IDs of the chats, groups and messages in SHOWN.
SHOWN is as `beeper-search--shown-results' returns."
  (pcase-let ((`(,chats ,groups ,messages) shown))
    (list (mapcar #'beeper-chat-id chats)
          (mapcar #'beeper-chat-id groups)
          (mapcar (lambda (cell) (beeper-msg-id (car cell))) messages))))

(defun beeper-search--unified-section (section heading items first)
  "Enter SECTION of the results: HEADING, then ITEMS.
FIRST non-nil means the section comes first."
  (let ((ewoc beeper-search--ewoc))
    (ewoc-enter-last ewoc (list 'heading section
                                (format "%s (%d)" heading (length items))
                                first))
    (if (null items)
        (ewoc-enter-last ewoc (list 'note section "None." 'beeper-search-note
                                    nil))
      (dolist (item items)
        (ewoc-enter-last ewoc item)))))

(defun beeper-search--unified-fill (state)
  "Enter the results of STATE in the ewoc, narrowed to the accounts chosen."
  (let ((ewoc beeper-search--ewoc)
        (text (plist-get beeper-search--buffer-criteria :text)))
    (pcase (beeper-search--answer-status state)
      ('loading
       (ewoc-enter-last ewoc `(note status ,(format "Searching for “%s”…" text)
                                    beeper-search-note t)))
      ('error
       (ewoc-enter-last
        ewoc `(note status
                    ,(format "%s  Press q to leave."
                             (beeper-search--failure-text
                              (beeper-search--answer-error state) "g"))
                    beeper-search-error t)))
      (_
       (pcase-let* ((shown (beeper-search--shown-results state))
                    (`(,chats ,groups ,messages) shown)
                    (lines (beeper-root-chat-lines
                            (append chats groups) beeper-view-width
                            (beeper-search--single-account))))
         (setf (beeper-search--answer-counts state)
               (list (length chats) (length groups) (length messages)))
         (setq beeper-search--shown (beeper-search--shown-ids shown))
         (beeper-search--unified-section
          'chats "Chats"
          (mapcar (lambda (chat) (list 'chat chat 'chats (pop lines))) chats)
          t)
         (beeper-search--unified-section
          'groups "Groups with a matching member"
          (mapcar (lambda (chat) (list 'chat chat 'groups (pop lines))) groups)
          nil)
         (beeper-search--unified-section
          'messages "Messages"
          (mapcar (lambda (cell) (list 'message (car cell) (cdr cell)))
                  messages)
          nil)
         (when (beeper-search--answer-more-p state)
           (ewoc-enter-last ewoc '(more))))))))

(defun beeper-search--tomorrow ()
  "Return the start of tomorrow, in seconds since the epoch."
  (let ((time (decode-time)))
    (setf (decoded-time-second time) 0
          (decoded-time-minute time) 0
          (decoded-time-hour time) 0
          (decoded-time-day time) (1+ (decoded-time-day time))
          (decoded-time-dst time) -1)
    (float-time (encode-time time))))

(defun beeper-search--unified-draw (&optional start)
  "Draw the current buffer's search of chats and messages afresh.
Point, the windows and the mark stay on the lines they were on; with
START non-nil, point goes to the start of the results instead."
  (let* ((inhibit-read-only t)
         (state beeper-search--unified)
         (saved (and (not start)
                     (beeper-view-save-positions #'beeper-search--anchor)))
         (accounts (beeper-search--accounts-text
                    (plist-get beeper-search--buffer-criteria :accounts)
                    (beeper-root-account-name-alist))))
    (beeper-search--stop-timer)
    (clrhash beeper-search--dirty)
    (setq beeper-search--rebuild nil
          beeper-search--day-end (beeper-search--tomorrow)
          beeper-search--format-time (beeper-root-time-formatter))
    (erase-buffer)
    (setq beeper-search--ewoc
          (ewoc-create #'beeper-search--unified-print nil nil t))
    (beeper-search--unified-fill state)
    (ewoc-set-hf beeper-search--ewoc
                 (beeper-search--unified-header state accounts) "")
    (setq header-line-format
          (string-replace
           "%" "%%"
           (format "Beeper search: %s · %s · %s"
                   (plist-get beeper-search--buffer-criteria :text)
                   accounts
                   (beeper-search--answer-state-text state))))
    (if start
        (beeper-search--goto-start)
      (beeper-view-restore-positions saved #'beeper-search--anchor-position))
    (restore-buffer-modified-p nil)))

(defun beeper-search--refresh (shown)
  "Redraw in place the lines of the changed chats, SHOWN being unchanged.
SHOWN is as `beeper-search--shown-results' returns.  Only those lines
change, so the windows keep their starts."
  (pcase-let* ((inhibit-read-only t)
               (`(,chats ,groups ,messages) shown)
               (ewoc beeper-search--ewoc)
               (dirty beeper-search--dirty)
               (saved (beeper-view-save-positions #'beeper-search--anchor)))
    (ewoc-map
     (lambda (item)
       (pcase item
         (`(chat ,chat ,section ,_)
          (let ((id (beeper-chat-id chat)))
            (when (gethash id dirty)
              (let ((new (cl-find id (if (eq section 'chats) chats groups)
                                  :key #'beeper-chat-id :test #'equal)))
                (setcar (cdr item) new)
                (setcar (nthcdr 3 item)
                        (car (beeper-root-chat-lines
                              (list new) beeper-view-width
                              (beeper-search--single-account))))
                t))))
         (`(message ,msg ,_)
          (when (gethash (beeper-msg-chat-id msg) dirty)
            (setcar (cddr item)
                    (cdr (cl-find (beeper-msg-id msg) messages
                                  :key (lambda (cell) (beeper-msg-id (car cell)))
                                  :test #'equal)))
            t))))
     ewoc)
    (beeper-view-restore-positions saved #'beeper-search--anchor-position t)
    (restore-buffer-modified-p nil)))

(defun beeper-search--flush ()
  "Bring the current buffer's search of chats and messages up to date.
Draw it afresh when what it shows changed, or the day, the width or
the accounts did; otherwise redraw only the lines of changed chats."
  (beeper-search--stop-timer)
  (let ((state beeper-search--unified))
    (cond
     ((null state))
     ((or beeper-search--rebuild
          (>= (float-time) beeper-search--day-end))
      (beeper-search--unified-draw))
     ((eq (beeper-search--answer-status state) 'done)
      (let ((shown (beeper-search--shown-results state)))
        (if (equal (beeper-search--shown-ids shown) beeper-search--shown)
            (beeper-search--refresh shown)
          (beeper-search--unified-draw)))))
    (clrhash beeper-search--dirty)))

(defun beeper-search--report-unified (&optional err)
  "Report the search of chats and messages shown, as failed with ERR if non-nil."
  (beeper-report 'search (if err 'failed 'done) nil
                 :text (plist-get beeper-search--buffer-criteria :text)
                 :accounts (plist-get beeper-search--buffer-criteria :accounts)
                 :counts (beeper-search--answer-counts beeper-search--unified)
                 :error err))

(defun beeper-search--unified-run ()
  "Run the current buffer's search of chats and messages afresh."
  (beeper-search--reset)
  (let ((buffer (current-buffer))
        (gen beeper-search--gen)
        (state (beeper-search--answer-make :status 'loading)))
    (setq beeper-search--unified state)
    (beeper-search--unified-draw t)
    (beeper-api-search
     (plist-get beeper-search--buffer-criteria :text)
     :then (lambda (json)
             (beeper-search--unified-arrived
              buffer gen nil
              (lambda ()
                (pcase-let ((`(,chats ,groups ,messages ,more)
                             (beeper-search--parse json)))
                  (setf (beeper-search--answer-chats state) chats
                        (beeper-search--answer-groups state) groups
                        (beeper-search--answer-messages state) messages
                        (beeper-search--answer-more-p state) more
                        (beeper-search--answer-status state) 'done)
                  (setq beeper-search--ids
                        (delete-dups
                         (append (mapcar #'beeper-chat-id chats)
                                 (mapcar #'beeper-chat-id groups)
                                 (mapcar (lambda (cell)
                                           (beeper-msg-chat-id (car cell)))
                                         messages))))))))
     :else (lambda (err)
             (beeper-search--unified-arrived
              buffer gen err
              (lambda ()
                (setf (beeper-search--answer-error state) err
                      (beeper-search--answer-status state) 'error)))))))

(defun beeper-search--unified-arrived (buffer gen err fn)
  "Call FN to fill the search and redraw BUFFER, if it is still generation GEN.
Then report the search, as failed with ERR when that is non-nil."
  (when (and (buffer-live-p buffer)
             (= gen (buffer-local-value 'beeper-search--gen buffer)))
    (with-current-buffer buffer
      (funcall fn)
      (beeper-search--unified-draw t)
      (beeper-search--report-unified err))))

;;;###autoload
(defun beeper-search (text)
  "Search chats, their members and messages for TEXT.
The buffer *Beeper search* shows the results in three sections,
narrowed to the account active in the chat list, or to none if All
is; \\<beeper-search-mode-map>\\[beeper-search-choose-accounts] there \
chooses others."
  (interactive (list (read-string "Search chats and messages: " nil
                                  'beeper-search--history)))
  (let ((text (string-trim text))
        (account (beeper-root-active-account)))
    (if (string-empty-p text)
        (beeper-report 'search 'refused "Nothing to search for")
      (let ((buffer (beeper-search--buffer)))
        (with-current-buffer buffer
          (setq beeper-search--buffer-criteria
                (list :text text :accounts (and account (list account)))))
        (pop-to-buffer-same-window buffer)
        (with-current-buffer buffer
          (beeper-search--unified-run))
        buffer))))

;;;; Following the store

;; As in chat buffers, changes are drawn a moment after they come,
;; whether the results are shown or not, on an ordinary timer: an
;; idle timer would wait for a command after a prompt read from a
;; timer; see beeper-chat.el.

(defun beeper-search--on-timer (buffer)
  "Flush the results in BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq beeper-search--timer nil)
      (beeper-search--flush))))

(defun beeper-search--schedule ()
  "Flush the current buffer's results in a moment."
  (unless beeper-search--timer
    (setq beeper-search--timer
          (run-at-time beeper-search--redraw-delay nil
                       #'beeper-search--on-timer (current-buffer)))))

(defun beeper-search--note-chats (ids)
  "Note that the chats IDS changed, in the results that have any of them.
Results drawn on another day are flushed too, for their times, as the
chat list is when anything changes."
  (let ((now (float-time)))
    (dolist (buffer beeper-search--live)
      (with-current-buffer buffer
        (when (and beeper-search--unified
                   (eq (beeper-search--answer-status beeper-search--unified)
                       'done))
          (let ((ours (cl-remove-if-not
                       (lambda (id) (member id beeper-search--ids)) ids)))
            (dolist (id ours)
              (puthash id t beeper-search--dirty))
            (when (or ours (>= now beeper-search--day-end))
              (beeper-search--schedule))))))))

(defun beeper-search--on-chat-updated (old new)
  "Note the chat that changed from OLD to NEW, and the chats it concerns.
See `beeper-store-related-chat-ids'."
  (beeper-search--note-chats (beeper-store-related-chat-ids old new)))

(defun beeper-search--on-chat (chat-id &rest _)
  "Note that CHAT-ID changed: someone types, or its buffer came or went."
  (beeper-search--note-chats (list chat-id)))

(defun beeper-search--on-accounts (&rest _)
  "Draw the results afresh in a moment, the accounts having changed."
  (dolist (buffer beeper-search--live)
    (with-current-buffer buffer
      (when beeper-search--unified
        (setq beeper-search--rebuild t)
        (beeper-search--schedule)))))

(defun beeper-search--disconnected ()
  "Drop the current buffer's results, the store having emptied.
They came from the connection that found them.  An answer still to
come is dropped too; the criteria stay, for searching again."
  (if beeper-search--unified
      (progn
        (beeper-search--reset)
        (setq beeper-search--unified
              (beeper-search--answer-make :status 'error :error 'disconnected))
        (beeper-search--unified-draw t))
    (beeper-search--reset #'beeper-search--print)
    (setq beeper-search--failure 'disconnected)
    (let ((inhibit-read-only t))
      (beeper-search--update-hf))))

(defun beeper-search--on-connection-state (state)
  "Drop the results of every results buffer when STATE is nil.
The connection is then closed and the store empty; see
`beeper-search--disconnected'."
  (unless state
    (dolist (buffer beeper-search--live)
      (with-current-buffer buffer
        (when (derived-mode-p 'beeper-search-mode)
          (beeper-search--disconnected))))))

(defun beeper-search--on-windows (&optional _)
  "Refit each results buffer, see `beeper-view-refit'.
Run when windows change size or buffer, or come and go: a window
leaving the results may have been the narrowest."
  (dolist (buffer beeper-search--live)
    (with-current-buffer buffer
      (beeper-view-refit))))

(defun beeper-search--on-width ()
  "Draw a search of chats and messages afresh, for a new width."
  (when beeper-search--unified
    (setq beeper-search--rebuild t)
    (beeper-search--flush)))

(defconst beeper-search--hooks
  '((beeper-chat-updated-functions . beeper-search--on-chat-updated)
    (beeper-typing-functions . beeper-search--on-chat)
    (beeper-store-chat-buffer-functions . beeper-search--on-chat)
    (beeper-store-accounts-hook . beeper-search--on-accounts)
    (beeper-connection-state-functions . beeper-search--on-connection-state)
    (window-size-change-functions . beeper-search--on-windows)
    (window-buffer-change-functions . beeper-search--on-windows))
  "The hooks results buffers follow while there is one.")

(defun beeper-search--teardown ()
  "Forget the results buffer, on a kill or a change of mode.
With the last one gone, stop following the store and the windows."
  ;; `kill-buffer-hook' outlives a change of mode: run only once.
  (remove-hook 'kill-buffer-hook #'beeper-search--teardown t)
  (beeper-search--stop-timer)
  (setq beeper-search--live (delq (current-buffer) beeper-search--live))
  (unless beeper-search--live
    (pcase-dolist (`(,hook . ,fn) beeper-search--hooks)
      (remove-hook hook fn))))

;;;; Message search: criteria

(defconst beeper-search--senders '(nil "me" "others")
  "Values of the sender criterion, in the order the menu cycles them.")

(defconst beeper-search--media-choices
  '(("all messages" . nil) ("any media" . "any") ("images" . "image")
    ("videos" . "video") ("files" . "file") ("links" . "link"))
  "Names of the media criterion's values.
The values are the server's media types; it has none for audio.")

(defvar beeper-search--criteria nil
  "Criteria of the message search being set up in the menu.
A plist: :text, :sender (nil, \"me\" or \"others\"), :after and
:before (YYYY-MM-DD strings), :media (a value of
`beeper-search--media-choices'), :chat (the ID of the chat :chat-only
refers to), :chat-only, and :accounts (account IDs).")

(defun beeper-search--date-time (date)
  "Return the start of DATE, a YYYY-MM-DD string, in local time, or nil."
  (when (and (stringp date)
             (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\'"
                           date))
    (let* ((y (string-to-number (match-string 1 date)))
           (m (string-to-number (match-string 2 date)))
           (d (string-to-number (match-string 3 date)))
           (time (encode-time (list 0 0 0 d m y nil -1 nil))))
      ;; `encode-time' carries 2026-02-31 into March; refuse that.
      (and (equal (format-time-string "%F" time) date) time))))

(defun beeper-search--date-iso (date)
  "Return the start of DATE, a YYYY-MM-DD string, as ISO 8601, or nil."
  (let ((time (beeper-search--date-time date)))
    (and time (format-time-string "%FT%T%:z" time))))

(defun beeper-search--account-name (id &optional names)
  "Return the name of account ID.
NAMES is the alist of `beeper-root-account-name-alist', by default
asked for afresh."
  (or (cdr (assoc id (or names (beeper-root-account-name-alist)))) id))

(defun beeper-search--chat-name (id)
  "Return the name of chat ID."
  (if-let* ((chat (beeper-store-chat id)))
      (beeper-html-one-line (beeper-chat-title chat))
    id))

(defun beeper-search--media-name (media)
  "Return the name of media criterion MEDIA."
  (car (rassoc media beeper-search--media-choices)))

(defun beeper-search--describe (criteria)
  "Return the CRITERIA other than the text as a list of strings."
  (let ((chat-only (and (plist-get criteria :chat-only)
                        (plist-get criteria :chat))))
    (delq nil
          (list
           (let ((sender (plist-get criteria :sender)))
             (and sender (format "Sender: %s" sender)))
           (let ((after (plist-get criteria :after)))
             (and after (format "After: %s" after)))
           (let ((before (plist-get criteria :before)))
             (and before (format "Before: %s" before)))
           (let ((media (plist-get criteria :media)))
             (and media (format "Media: %s" (beeper-search--media-name media))))
           (and chat-only
                (format "Chat: %s" (beeper-search--chat-name chat-only)))
           (let ((accounts (plist-get criteria :accounts)))
             (and accounts (not chat-only)
                  (format "Accounts: %s"
                          (mapconcat #'beeper-search--account-name
                                     accounts ", "))))))))

(defun beeper-search--initial-criteria ()
  "Return the initial criteria of a message search from this buffer.
In search results, their criteria; in a chat buffer, that chat only;
elsewhere, the account active in the chat list, and in the chat list
the chat at point available for current chat only."
  (cond
   ((derived-mode-p 'beeper-search-mode)
    (copy-sequence beeper-search--buffer-criteria))
   ((derived-mode-p 'beeper-chat-mode)
    (let ((chat (beeper-chat-buffer-chat)))
      (list :chat (and chat (beeper-chat-id chat)) :chat-only (and chat t))))
   (t
    (let ((account (beeper-root-active-account))
          (chat (and (derived-mode-p 'beeper-root-mode)
                     (get-text-property (point) 'beeper-chat))))
      (list :chat (and chat (beeper-chat-id chat))
            :accounts (and account (list account)))))))

;;;; Message search: the menu

(defclass beeper-search--infix (transient-variable)
  ((criterion :initarg :criterion)
   (read-fn :initarg :read-fn)
   (format-fn :initarg :format-fn))
  "An infix setting one criterion in `beeper-search--criteria'.
CRITERION is the criterion's keyword.  READ-FN is called with the current
value and returns the new one.  FORMAT-FN is called with the value and
returns the string shown.")

(cl-defmethod transient-init-value ((obj beeper-search--infix))
  "Set OBJ's value from `beeper-search--criteria'."
  (oset obj value (plist-get beeper-search--criteria (oref obj criterion))))

(cl-defmethod transient-infix-read ((obj beeper-search--infix))
  "Read a new value for OBJ with its READ-FN."
  (funcall (oref obj read-fn) (oref obj value)))

(cl-defmethod transient-infix-set ((obj beeper-search--infix) value)
  "Set OBJ's criterion to VALUE."
  (oset obj value value)
  (setq beeper-search--criteria
        (plist-put beeper-search--criteria (oref obj criterion) value)))

(cl-defmethod transient-format-description ((obj beeper-search--infix))
  "Return OBJ's description padded, so that the values line up."
  (string-pad (cl-call-next-method obj) 18))

(cl-defmethod transient-format-value ((obj beeper-search--infix))
  "Return OBJ's value formatted by its FORMAT-FN."
  (funcall (oref obj format-fn) (oref obj value)))

(defun beeper-search--value (string)
  "Return STRING in the face of a set value."
  (propertize string 'face 'transient-value))

(defun beeper-search--unset (string)
  "Return STRING in the face of an unset value."
  (propertize string 'face 'transient-inactive-value))

(defun beeper-search--read-text (value)
  "Read the text to search for, starting from VALUE; empty means any."
  (let ((text (string-trim (read-string "Text (empty for any): " value
                                        'beeper-search--history))))
    (and (not (string-empty-p text)) text)))

(defun beeper-search--format-text (value)
  "Show text criterion VALUE."
  (if value (beeper-search--value (format "“%s”" value))
    (beeper-search--unset "any")))

(defun beeper-search--next-sender (value)
  "Return the sender criterion after VALUE."
  (or (cadr (member value beeper-search--senders))
      (car beeper-search--senders)))

(defun beeper-search--format-sender (value)
  "Show sender criterion VALUE among the choices."
  (concat "["
          (mapconcat (lambda (choice)
                       (if (equal choice value)
                           (beeper-search--value (or choice "any"))
                         (beeper-search--unset (or choice "any"))))
                     beeper-search--senders "|")
          "]"))

(defun beeper-search--read-date (prompt value)
  "Read a YYYY-MM-DD date with PROMPT, starting from VALUE.
An empty answer clears the date."
  (let ((error-note "")
        (result 'unset))
    (while (eq result 'unset)
      (let ((text (string-trim
                   (read-string (concat error-note prompt) value))))
        (cond ((string-empty-p text) (setq result nil))
              ((beeper-search--date-time text) (setq result text))
              (t (setq error-note (format "Not a date: %s.  " text)
                       value text)))))
    result))

(defun beeper-search--read-after (value)
  "Read the after date, starting from VALUE."
  (beeper-search--read-date
   "After (YYYY-MM-DD, that day included; empty for any): " value))

(defun beeper-search--read-before (value)
  "Read the before date, starting from VALUE."
  (beeper-search--read-date
   "Before (YYYY-MM-DD, that day excluded; empty for any): " value))

(defun beeper-search--format-date (value)
  "Show date criterion VALUE."
  (if value (beeper-search--value value) (beeper-search--unset "any")))

(defun beeper-search--read-media (value)
  "Read the media criterion, defaulting to VALUE."
  (let ((name (completing-read "Media: " beeper-search--media-choices nil t
                               nil nil (beeper-search--media-name value))))
    (cdr (assoc name beeper-search--media-choices))))

(defun beeper-search--format-media (value)
  "Show media criterion VALUE."
  (if value
      (beeper-search--value (beeper-search--media-name value))
    (beeper-search--unset "all messages")))

(defun beeper-search--toggle-chat-only (value)
  "Return the current-chat-only criterion toggled from VALUE.
It stays off when there is no current chat."
  (cond (value nil)
        ((plist-get beeper-search--criteria :chat) t)
        (t (beeper-report 'search-chat-only 'refused
                          "No current chat: open the menu from a chat, \
or from a chat line in the chat list")
           nil)))

(defun beeper-search--format-chat-only (value)
  "Show current-chat-only criterion VALUE with the chat's name."
  (let ((chat (plist-get beeper-search--criteria :chat)))
    (cond ((null chat) (beeper-search--unset "off (no current chat)"))
          (value (beeper-search--value
                  (format "on: %s" (beeper-search--chat-name chat))))
          (t (beeper-search--unset
              (format "off (%s)" (beeper-search--chat-name chat)))))))

(defun beeper-search--read-accounts (value)
  "Read the accounts to search, starting from VALUE; none means all."
  (let* ((choices (mapcar (lambda (cell) (cons (cdr cell) (car cell)))
                          (beeper-root-account-name-alist)))
         (names (completing-read-multiple
                 "Accounts (empty for all): " choices nil t
                 (mapconcat #'beeper-search--account-name value ","))))
    (delq nil (mapcar (lambda (name) (cdr (assoc name choices))) names))))

(defun beeper-search--format-accounts (value)
  "Show accounts criterion VALUE."
  (cond ((and (plist-get beeper-search--criteria :chat-only)
              (plist-get beeper-search--criteria :chat))
         (beeper-search--unset "(the current chat's)"))
        (value (beeper-search--value
                (mapconcat #'beeper-search--account-name value ", ")))
        (t (beeper-search--unset "all"))))

(transient-define-infix beeper-search--set-text ()
  :class 'beeper-search--infix :criterion :text :description "Text"
  :read-fn #'beeper-search--read-text :format-fn #'beeper-search--format-text)

(transient-define-infix beeper-search--set-sender ()
  :class 'beeper-search--infix :criterion :sender :description "Sender"
  :read-fn #'beeper-search--next-sender
  :format-fn #'beeper-search--format-sender)

(transient-define-infix beeper-search--set-after ()
  :class 'beeper-search--infix :criterion :after :description "After"
  :read-fn #'beeper-search--read-after :format-fn #'beeper-search--format-date)

(transient-define-infix beeper-search--set-before ()
  :class 'beeper-search--infix :criterion :before :description "Before"
  :read-fn #'beeper-search--read-before :format-fn #'beeper-search--format-date)

(transient-define-infix beeper-search--set-media ()
  :class 'beeper-search--infix :criterion :media :description "Media"
  :read-fn #'beeper-search--read-media :format-fn #'beeper-search--format-media)

(transient-define-infix beeper-search--set-chat-only ()
  :class 'beeper-search--infix :criterion :chat-only :description "Current chat only"
  :read-fn #'beeper-search--toggle-chat-only
  :format-fn #'beeper-search--format-chat-only)

(transient-define-infix beeper-search--set-accounts ()
  :class 'beeper-search--infix :criterion :accounts :description "Accounts"
  :read-fn #'beeper-search--read-accounts
  :format-fn #'beeper-search--format-accounts)

(defun beeper-search--check (criteria)
  "Signal a user error if CRITERIA cannot be searched."
  (let ((after (beeper-search--date-time (plist-get criteria :after)))
        (before (beeper-search--date-time (plist-get criteria :before))))
    (when (and after before (not (time-less-p after before)))
      (user-error "The after date must be earlier than the before date"))))

(defun beeper-search--run ()
  "Search messages with the criteria set in the menu."
  (interactive)
  (beeper-search--check beeper-search--criteria)
  (beeper-search--messages-show (copy-sequence beeper-search--criteria)))

;;;###autoload (autoload 'beeper-search-messages "beeper-search" nil t)
(transient-define-prefix beeper-search-messages ()
  "Search messages by text, sender, date, media, chat and account.
From a chat buffer the search starts limited to that chat; from the
chat list, to its active account.  The results are listed in the
buffer *Beeper search*."
  ["Search messages"
   ("t" beeper-search--set-text)
   ("s" beeper-search--set-sender)
   ("a" beeper-search--set-after)
   ("b" beeper-search--set-before)
   ("m" beeper-search--set-media)
   ("c" beeper-search--set-chat-only)
   ("A" beeper-search--set-accounts)]
  [("RET" "Search" beeper-search--run)]
  (interactive)
  (setq beeper-search--criteria (beeper-search--initial-criteria))
  (transient-setup 'beeper-search-messages))

;;;; Message search: the results buffer

(defun beeper-search--query-args (criteria cursor)
  "Return the keyword arguments of `beeper-api-search-messages'.
CRITERIA is a plist as `beeper-search--criteria'; CURSOR pages."
  (let ((chat (and (plist-get criteria :chat-only) (plist-get criteria :chat)))
        (media (plist-get criteria :media)))
    (list :query (plist-get criteria :text)
          :chat-ids (and chat (list chat))
          :account-ids (and (not chat) (plist-get criteria :accounts))
          :sender (plist-get criteria :sender)
          :date-after (beeper-search--date-iso (plist-get criteria :after))
          :date-before (beeper-search--date-iso (plist-get criteria :before))
          :media-types (and media (list media))
          :cursor cursor
          :limit beeper-search--page-size)))

(defun beeper-search--hit-line (item)
  "Return the line for ITEM, a (MSG . CHAT) result, without a newline."
  (let* ((msg (car item))
         (chat (cdr item))
         (time (beeper-msg-time msg)))
    (beeper-search--hit-props
     (concat (if time
                 (concat (propertize (format-time-string
                                      "%Y-%m-%d %H:%M" time)
                                     'face 'beeper-search-time)
                         " · ")
               "")
             (propertize (beeper-search--chat-title msg chat)
                         'face 'beeper-search-chat)
             " · " (beeper-search--sender msg) ": "
             (beeper-search--text msg))
     msg chat)))

(defun beeper-search--print (item)
  "Insert result ITEM; the ewoc's printer."
  (insert (beeper-search--hit-line item) "\n"))

(defun beeper-search--count ()
  "Return the number of results shown."
  (length (ewoc-collect beeper-search--ewoc #'always)))

(defun beeper-search--header ()
  "Return the header of the results buffer."
  (let* ((criteria beeper-search--buffer-criteria)
         (text (plist-get criteria :text))
         (others (beeper-search--describe criteria))
         (count (beeper-search--count)))
    (concat
     (propertize (if text (format "Messages matching “%s”" text)
                   "Messages")
                 'face 'beeper-search-heading)
     "\n"
     (propertize (if others (string-join others " · ") "No other criteria")
                 'face 'beeper-search-note)
     "\n"
     (propertize (format "%s%s" (beeper-search--plural count "result")
                         (if beeper-search--more-p " so far" ""))
                 'face 'beeper-search-note)
     "\n\n")))

(defun beeper-search--footer ()
  "Return the footer of the results buffer."
  (let ((empty (null (ewoc-nth beeper-search--ewoc 0))))
    (concat
     (cond
      (beeper-search--loading
       (propertize (if empty "Searching…" "Loading more…")
                   'face 'beeper-search-note))
      ((and beeper-search--failure empty)
       (propertize (beeper-search--failure-text beeper-search--failure "g")
                   'face 'beeper-search-error))
      (beeper-search--failure
       (concat (propertize (beeper-search--failure-text beeper-search--failure)
                           'face 'beeper-search-error)
               "  "
               (make-text-button "[Try again]" nil
                                 'action (lambda (_) (beeper-search-load-more))
                                 'follow-link t
                                 'help-echo "Fetch the page that failed again")))
      (beeper-search--more-p
       (concat (make-text-button "[Load more]" nil
                                 'action (lambda (_) (beeper-search-load-more))
                                 'follow-link t
                                 'help-echo "Fetch the next page of results")
               (propertize (format "  (the next %d)" beeper-search--page-size)
                           'face 'beeper-search-note)))
      (empty (propertize "No messages found." 'face 'beeper-search-note))
      (t (propertize "End of results." 'face 'beeper-search-note)))
     "\n")))

(defun beeper-search--update-hf ()
  "Redraw the header, footer and header line of the results buffer."
  (let ((inhibit-read-only t))
    (ewoc-set-hf beeper-search--ewoc (beeper-search--header)
                 (beeper-search--footer)))
  (setq header-line-format
        (string-replace
         "%" "%%"
         (format "Beeper search: %s · %s%s"
                 (or (plist-get beeper-search--buffer-criteria :text)
                     "any text")
                 (beeper-search--plural (beeper-search--count) "result")
                 (cond (beeper-search--loading ", loading")
                       (beeper-search--failure
                        (concat ", " (beeper-search--failure-state
                                      beeper-search--failure)))
                       (beeper-search--more-p ", more available")
                       (t ""))))))

(defun beeper-search--footer-start ()
  "Return the start of the footer."
  (if-let* ((last (ewoc-nth beeper-search--ewoc -1)))
      (save-excursion (goto-char (ewoc-location last))
                      (forward-line 1)
                      (point))
    (point-max)))

(defun beeper-search--fetch ()
  "Fetch the next page of results into the current results buffer."
  (let ((buffer (current-buffer))
        (gen beeper-search--gen))
    (setq beeper-search--loading t
          beeper-search--failure nil)
    (beeper-search--update-hf)
    (apply #'beeper-api-search-messages
           :then (lambda (page)
                   (beeper-search--arrived buffer gen page nil))
           :else (lambda (err)
                   (beeper-search--arrived buffer gen nil err))
           (beeper-search--query-args beeper-search--buffer-criteria
                                      beeper-search--cursor))))

(defun beeper-search--add (items)
  "Add ITEMS, a list of (MSG . CHAT), keeping all results newest first.
The server orders results by sort key, and sort keys are per chat, so
its pages are not in time order.  Return the node of the first added
result in buffer order, or nil."
  (let ((ewoc beeper-search--ewoc)
        (new (make-hash-table :test #'eq))
        (first nil)
        all)
    (dolist (item items) (puthash item t new))
    (setq all (sort (append (ewoc-collect ewoc #'always) items nil)
                    (lambda (a b) (beeper-msg-merged-order< (car b) (car a)))))
    (ewoc-filter ewoc #'ignore)
    (dolist (item all)
      (let ((node (ewoc-enter-last ewoc item)))
        (when (and (not first) (gethash item new))
          (setq first node))))
    first))

(defun beeper-search--arrived (buffer gen page err)
  "Add PAGE, or note ERR, in BUFFER if its search is still generation GEN.
Then report the page, as failed with ERR when that is non-nil."
  (when (and (buffer-live-p buffer)
             (= gen (buffer-local-value 'beeper-search--gen buffer)))
    (with-current-buffer buffer
      (setq beeper-search--loading nil)
      (let ((before (beeper-search--count))
            (first nil))
        (if err
            (setq beeper-search--failure err)
          (let* ((footer (beeper-search--footer-start))
                 ;; On the first page, point goes to the first result;
                 ;; a position waiting at the end, where "Load more"
                 ;; was, goes to the first new one; one on a result
                 ;; stays on it.
                 (first-page (null (ewoc-nth beeper-search--ewoc 0)))
                 (saved (beeper-view-save-positions
                         (lambda (pos) (beeper-search--anchor pos footer)))))
            (setq beeper-search--chats (append beeper-search--chats
                                               (plist-get page :chats))
                  beeper-search--cursor (plist-get page :oldest-cursor)
                  beeper-search--more-p (plist-get page :has-more))
            (let ((inhibit-read-only t))
              (setq first
                    (beeper-search--add
                     (mapcar (lambda (msg)
                               (cons msg (beeper-search--chat
                                          msg beeper-search--chats)))
                             (plist-get page :items))))
              (beeper-search--update-hf))
            (beeper-view-restore-positions
             saved (lambda (anchor)
                     (beeper-search--anchor-position anchor first)))
            (when (and first-page first)
              (goto-char (ewoc-location first))
              (dolist (window (get-buffer-window-list nil nil t))
                (set-window-point window (point))))))
        (beeper-search--update-hf)
        (let ((count (beeper-search--count)))
          (beeper-report 'search-messages (if err 'failed 'done) nil
                         :text (plist-get beeper-search--buffer-criteria :text)
                         :count count
                         :added (- count before)
                         :message (and first (car (ewoc-data first)))
                         :more beeper-search--more-p
                         :error err))))))

(defun beeper-search--restart ()
  "Clear the current results buffer and fetch the first page."
  (beeper-search--reset #'beeper-search--print)
  (beeper-search--fetch))

(defun beeper-search--messages-show (criteria &optional buffer)
  "Search messages matching CRITERIA and show the results in BUFFER.
CRITERIA is a plist as `beeper-search--criteria'.  BUFFER is a buffer
in `beeper-search-mode', by default *Beeper search*."
  (let ((buffer (or buffer (beeper-search--buffer))))
    (with-current-buffer buffer
      (setq beeper-search--buffer-criteria criteria)
      (beeper-search--restart))
    (pop-to-buffer-same-window buffer)
    buffer))

;;;; Commands of the results buffer

(defun beeper-search-load-more ()
  "Fetch the next page of a message search's results.
A search of chats and messages has no pages; see
`beeper-search-all-messages'."
  (interactive nil beeper-search-mode)
  (cond (beeper-search--unified
         (beeper-report 'search-more 'none
                        (if (beeper-search--answer-more-p beeper-search--unified)
                            "[All matching messages] lists the rest"
                          "No more results")))
        (beeper-search--loading
         (beeper-report 'search-more 'refused "Already loading"))
        ((and beeper-search--failure (null (ewoc-nth beeper-search--ewoc 0)))
         (beeper-search--restart))
        ((or beeper-search--more-p beeper-search--failure)
         (beeper-search--fetch))
        (t (beeper-report 'search-more 'none "No more results"))))

(defun beeper-search-rerun ()
  "Run the search again from the start."
  (interactive nil beeper-search-mode)
  (if beeper-search--unified
      (beeper-search--unified-run)
    (beeper-search--restart)))

(defun beeper-search--one-chat-p ()
  "Return non-nil if the search shown is of the current chat only."
  (and (plist-get beeper-search--buffer-criteria :chat-only)
       (plist-get beeper-search--buffer-criteria :chat)))

(defun beeper-search-choose-accounts (accounts)
  "Show the results from ACCOUNTS, a list of account IDs; none means all.
Interactively, read them as the Accounts criterion of
`beeper-search-messages' does.  A search of chats and messages is
narrowed here, without asking the server again; a message search
runs again."
  (interactive (list (unless (beeper-search--one-chat-p)
                       (beeper-search--read-accounts
                        (plist-get beeper-search--buffer-criteria :accounts))))
               beeper-search-mode)
  (if (beeper-search--one-chat-p)
      (beeper-report 'search-accounts 'refused
                     (substitute-command-keys
                      "This search is of one chat: \
\\<beeper-search-mode-map>\\[beeper-search-messages] changes its criteria"))
    (setq beeper-search--buffer-criteria
          (plist-put (copy-sequence beeper-search--buffer-criteria)
                     :accounts accounts))
    (if (null beeper-search--unified)
        (beeper-search--restart)
      (beeper-search--unified-draw)
      (when (eq (beeper-search--answer-status beeper-search--unified) 'done)
        (beeper-search--report-unified)))))

(defun beeper-search-open-result ()
  "Open the result at point: a chat, or a message's chat at the message."
  (interactive nil beeper-search-mode)
  (let ((msg (and (get-text-property (point) 'beeper-search-hit)
                  (get-text-property (point) 'beeper-msg)))
        (chat (get-text-property (point) 'beeper-chat)))
    (cond (msg (beeper-search--open-msg msg))
          (chat (beeper-chat-open (beeper-chat-id chat)))
          (t (user-error "No result here")))))

(defun beeper-search--result-p (data)
  "Return non-nil if ewoc DATA is a result rather than a heading or note.
Every item of a message search is; a search of chats and messages
has chats and messages."
  (or (null beeper-search--unified)
      (memq (car-safe data) '(chat message))))

(defun beeper-search--move (n)
  "Move point N results forward, or backward if N is negative.
Headings and notes are passed over.  With fewer than N results that
way, point stays."
  (let* ((ewoc beeper-search--ewoc)
         (bol (line-beginning-position))
         (here (ewoc-locate ewoc bol))
         (step (if (> n 0) #'ewoc-next #'ewoc-prev))
         ;; Above the first node or below the last, the nearest node
         ;; is the first step.
         (node (cond ((null here) nil)
                     ((< bol (ewoc-location here)) (and (> n 0) here))
                     ((>= bol (beeper-search--footer-start)) (and (< n 0) here))
                     (t (funcall step ewoc here))))
         (left (abs n))
         (found nil))
    (while (and node (> left 0))
      (when (beeper-search--result-p (ewoc-data node))
        (setq found node
              left (1- left)))
      (when (> left 0)
        (setq node (funcall step ewoc node))))
    (if (zerop left)
        (goto-char (ewoc-location found))
      (beeper-report 'move 'none "No more results"))))

(defun beeper-search-next-result (&optional n)
  "Move to the next result, or the Nth next."
  (interactive "p" beeper-search-mode)
  (beeper-search--move (or n 1)))

(defun beeper-search-previous-result (&optional n)
  "Move to the previous result, or the Nth previous."
  (interactive "p" beeper-search-mode)
  (beeper-search--move (- (or n 1))))

(transient-define-prefix beeper-search-menu ()
  "Commands of the search results."
  [["Results"
    ("RET" "Open" beeper-search-open-result)
    ("n" "Next" beeper-search-next-result)
    ("p" "Previous" beeper-search-previous-result)
    ("l" "Load more" beeper-search-load-more)]
   ["Search"
    ("a" "Accounts" beeper-search-choose-accounts)
    ("s" "Messages by criteria" beeper-search-messages)
    ("g" "Run again" beeper-search-rerun)
    ("q" "Quit" quit-window)]
   ["Change chat"
    ("i" "Info" beeper-chat-info)
    ("P" "Pin" beeper-chat-toggle-pin)
    ("M" "Mute" beeper-chat-toggle-mute)
    ("A" "Archive" beeper-chat-toggle-archive)
    ("L" "Low priority" beeper-chat-toggle-low-priority)
    ("r" "Read or unread" beeper-chat-toggle-read)
    ("=" "Merge with other chats" beeper-chat-merge)
    ("K" "Delete" beeper-chat-delete)]
   ["Message request (m)"
    ("m a" "Accept" beeper-chat-accept-request)
    ("m d" "Decline" beeper-chat-decline-request)
    ("m b" "Block" beeper-chat-block)
    ("m r" "Report spam and block" beeper-chat-report-spam)]])

(defvar-keymap beeper-search-mode-map
  :doc "Keymap for `beeper-search-mode'.
The keys of `beeper-root-chat-map' act on the chat of the result at
point, a chat or the chat of a message."
  :parent (make-composed-keymap beeper-root-chat-map special-mode-map)
  "TAB" #'forward-button
  "<backtab>" #'backward-button
  "RET" #'beeper-search-open-result
  "n" #'beeper-search-next-result
  "p" #'beeper-search-previous-result
  "a" #'beeper-search-choose-accounts
  "s" #'beeper-search-messages
  "g" #'beeper-search-rerun
  "?" #'beeper-search-menu)

(define-derived-mode beeper-search-mode special-mode "Beeper Search"
  "Major mode for search results.
It shows a search of chats and messages, from `beeper-search', or a
message search, from `beeper-search-messages'.

\\{beeper-search-mode-map}"
  (setq-local truncate-lines t)
  (beeper-view-setup-width 'beeper-root-fill-column 'beeper-root-auto-fill-mode)
  (add-hook 'beeper-view-width-change-hook #'beeper-search--on-width nil t)
  (setq buffer-undo-list t
        beeper-search--dirty (make-hash-table :test #'equal))
  (cl-pushnew (current-buffer) beeper-search--live)
  (add-hook 'kill-buffer-hook #'beeper-search--teardown nil t)
  (add-hook 'change-major-mode-hook #'beeper-search--teardown nil t)
  (pcase-dolist (`(,hook . ,fn) beeper-search--hooks)
    (add-hook hook fn)))

(provide 'beeper-search)

;;; beeper-search.el ends here
