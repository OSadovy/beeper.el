;;; beeper-merge.el --- Merging, editing and unmerging merged chats  -*- lexical-binding: t; -*-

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

;; Commands that make and change merged chats: `beeper-chat-merge'
;; merges direct chats with one person, through the server's Matrix
;; proxy as Beeper Desktop does, suggesting first the chats whose other
;; person shares a phone number, email or full name with one chosen;
;; `beeper-chat-unmerge' unmerges one by leaving it.  Renaming a merged
;; chat (`beeper-chat-rename'), editing its members
;; (`beeper-chat-edit-members') and setting its default member
;; (`beeper-chat-set-default-member') need the server patch.
;;
;; Like the other chat commands, these act on the chat at point in the
;; chat list, on the chat of a chat buffer, or on the chat of an info
;; buffer, and nothing changes on screen until the server answers.

;;; Code:

(require 'cl-lib)
(require 'crm)
(require 'subr-x)
(require 'beeper-api)
(require 'beeper-store)
(require 'beeper-network)
(require 'beeper-info)

(autoload 'beeper-input-kill-keeping-text "beeper-input")

;;;; Suggesting and choosing members

(defconst beeper-merge--space
  "[ \t\n\r\f\v\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]+"
  "Whitespace as JavaScript's \\s matches it, which Beeper Desktop uses.")

(defun beeper-merge--full-name (user)
  "Return the full name USER's network gives, or nil."
  (beeper-api-nonempty (alist-get 'fullName (beeper-user-raw user))))

(defun beeper-merge--keys (chat)
  "Return the keys telling whose direct CHAT is, for merge suggestions.
They come from its other person: \"tel:\" and the phone number's
digits and plus signs; \"mailto:\" and the email, trimmed, in lower
case; \"name:\" and a full name of two or more words, in lower case
with single spaces.  Chats sharing a key are suggested together, as
Beeper Desktop suggests them."
  (when-let* ((user (beeper-store-other-person chat)))
    (let ((phone (beeper-user-phone user))
          (email (beeper-user-email user))
          (words (let ((name (beeper-merge--full-name user)))
                   (and name (split-string name beeper-merge--space t)))))
      (delq nil
            (list (and (beeper-api-nonempty phone)
                       (concat "tel:" (replace-regexp-in-string
                                       "[^0-9+]" "" phone)))
                  (and (beeper-api-nonempty email)
                       (concat "mailto:"
                               (downcase (string-trim email beeper-merge--space
                                                      beeper-merge--space))))
                  (and (cdr words)
                       (concat "name:" (downcase (string-join words " ")))))))))

(defun beeper-merge--suggested (selection chats)
  "Return those of CHATS not in SELECTION sharing a merge key with it.
See `beeper-merge--keys'."
  (let ((keys (mapcan (lambda (chat) (copy-sequence (beeper-merge--keys chat)))
                      selection))
        (chosen (mapcar #'beeper-chat-id selection)))
    (and keys
         (cl-remove-if-not
          (lambda (chat)
            (and (not (member (beeper-chat-id chat) chosen))
                 (cl-intersection (beeper-merge--keys chat) keys
                                  :test #'equal)))
          chats))))

(defun beeper-merge-mergeable-p (chat &optional merged-id)
  "Return non-nil if CHAT may be a member of a merged chat.
That is a direct chat, not a merged chat, not read-only, and in no
merged chat, or only in MERGED-ID's: Beeper Desktop's rule."
  (and (eq (beeper-chat-type chat) 'single)
       (not (beeper-chat-merged-p chat))
       (not (beeper-chat-read-only-p chat))
       (or (beeper-store-listed-p chat)
           (let ((merged (beeper-store-merged-chat-of (beeper-chat-id chat))))
             (and merged merged-id (equal (beeper-chat-id merged) merged-id))))))

(defun beeper-merge--candidates (&optional merged-id)
  "Return the chats that may be members, the most recently active first.
MERGED-ID is the merged chat whose members are being chosen, if any."
  (sort (cl-remove-if-not (lambda (chat) (beeper-merge-mergeable-p chat merged-id))
                          (beeper-store-chats))
        #'beeper-info--more-recent-p))

(defconst beeper-merge--separator "; "
  "The text put between chats where several are asked for at once.
Chat names seldom hold a semicolon; they often hold a comma, which
`completing-read-multiple' would otherwise split at.")

(defconst beeper-merge--separator-regexp "[ \t]*;[ \t]*"
  "The `crm-separator' where several chats are asked for at once.
See `beeper-merge--separator'.")

(defun beeper-merge--identifier (chat)
  "Return the phone number, email or user name of CHAT's other person, or nil.
That is their text as `beeper-network-user-text' gives it, unless it
only repeats their name or ID."
  (when-let* ((user (beeper-store-other-person chat)))
    (let ((text (beeper-network-user-text user)))
      (and text
           (not (member text (list (beeper-merge--full-name user)
                                   (beeper-user-name user) (beeper-user-id user)
                                   (beeper-chat-title chat))))
           text))))

(defun beeper-merge--annotation (chat &optional note)
  "Return the annotation of CHAT where chats are chosen to merge.
That is its network, the other person's phone number or user name
when known (see `beeper-merge--identifier'), the date of its last
activity, and NOTE, if non-nil.  Two chats with the same title are
told apart by them."
  (let ((network (beeper-network-chat-name chat 'completions-annotations))
        (identifier (beeper-merge--identifier chat)))
    (concat (and (or network identifier) "  ") network
            (and identifier
                 (propertize (concat (and network " • ") identifier)
                             'face 'completions-annotations))
            (beeper-info--date-annotation chat)
            (and note (propertize (concat "  " note) 'face 'completions-annotations)))))

(defun beeper-merge--chosen (answers names min)
  "Return the chats ANSWERS, strings, name in NAMES, an alist from names.
A chat named twice is taken once.  Signal a user error when an answer
names no chat or one that cannot be merged, or when fewer than MIN
chats are named."
  (let (chats unknown refused)
    (dolist (answer answers)
      (let* ((name (string-trim answer))
             (chat (cdr (assoc name names))))
        (cond (chat (cl-pushnew chat chats :test #'eq))
              ((string-empty-p name))
              ((cl-find name (beeper-store-chats)
                        :key #'beeper-chat-title :test #'equal)
               (push name refused))
              (t (push name unknown)))))
    (cond
     (unknown
      (user-error "No %s called %s" (if (cdr unknown) "chats" "chat")
                  (string-join (nreverse unknown) beeper-merge--separator)))
     (refused
      (user-error "%s cannot be merged"
                  (string-join (nreverse refused) beeper-merge--separator)))
     ((and (< (length chats) min) (= min 1))
      (user-error "Choose at least one chat"))
     ((< (length chats) min)
      (user-error "Choose at least %d chats" min)))
    (nreverse chats)))

(defun beeper-merge--read-members (what selection candidates min &optional more)
  "Choose chats among CANDIDATES with `completing-read-multiple'.
The prompt starts with WHAT and says how to separate the chats (see
`beeper-merge--separator').  The answer starts with the chats of
SELECTION, then, with MORE, the separator, ready for another.
Return the chats chosen, each once, in their order; signal a user
error unless there are at least MIN, and for a name that is no chat
or a chat that cannot be merged.

The chats offered follow what is typed: first those suggested for
the chats already named (see `beeper-merge--keys'), then the rest by
recent activity, then the chats already named, last so that RET on
the first offered, as under Vertico, does not name one twice.  Each
is annotated by `beeper-merge--annotation'."
  (let* ((names (beeper-info--unique-names candidates))
         (name-of (lambda (chat)
                    (car (cl-rassoc (beeper-chat-id chat) names
                                    :key #'beeper-chat-id :test #'equal))))
         (initial (and selection
                       (concat (mapconcat name-of selection beeper-merge--separator)
                               (and more beeper-merge--separator))))
         (crm-separator beeper-merge--separator-regexp)
         (minibuffer nil)
         (cache nil)
         ;; (CHOSEN SUGGESTED . CHOICES) for the text typed so far,
         ;; computed again only when it names other chats.
         (state
          (lambda ()
            (let* ((typed (if (buffer-live-p minibuffer)
                              (with-current-buffer minibuffer
                                (minibuffer-contents-no-properties))
                            (or initial "")))
                   (chosen (delete-dups
                            (delq nil (mapcar (lambda (name)
                                                (cdr (assoc (string-trim name) names)))
                                              (split-string typed crm-separator t))))))
              (unless (and cache (equal (car cache) chosen))
                (let* ((suggested (beeper-merge--suggested chosen candidates))
                       (rest (cl-remove-if (lambda (chat)
                                             (or (memq chat chosen) (memq chat suggested)))
                                           candidates)))
                  (setq cache (cl-list* chosen chosen suggested
                                        (mapcar (lambda (chat) (rassq chat names))
                                                (append suggested rest chosen))))))
              (cdr cache))))
         (annotate
          (lambda (name)
            (when-let* ((chat (cdr (assoc name names))))
              (pcase-let ((`(,chosen ,suggested . ,_) (funcall state)))
                (beeper-merge--annotation
                 chat (cond ((memq chat chosen) "chosen")
                            ((memq chat suggested) "suggested")))))))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata (category . beeper-chat)
                                 (annotation-function . ,annotate)
                                 (display-sort-function . identity)
                                 (cycle-sort-function . identity))
                    (complete-with-action action (cddr (funcall state))
                                          string pred))))
         (answers (minibuffer-with-setup-hook
                      (lambda () (setq minibuffer (current-buffer)))
                    (completing-read-multiple
                     (format "%s (separate chats with \"%s\"): " what
                             (string-trim beeper-merge--separator))
                     table nil t initial))))
    (beeper-merge--chosen answers names min)))

(defun beeper-merge--name (chats)
  "Return the name to offer for a merged chat of CHATS.
That is the full name of the first other person who has one, else the
first chat's title, as in Beeper Desktop."
  (or (cl-some (lambda (chat)
                 (let ((user (beeper-store-other-person chat)))
                   (and user (beeper-merge--full-name user))))
               chats)
      (and chats (beeper-chat-title (car chats)))
      ""))

;;;; Commands

(defun beeper-merge--require-merged (chat)
  "Signal a user error unless CHAT is a merged chat."
  (unless (beeper-chat-merged-p chat)
    (user-error "%s is not a merged chat" (beeper-chat-title chat))))

(defun beeper-chat-merge (&optional chat)
  "Merge direct chats with one person into a merged chat.
Choose two or more chats in one answer, separated by \";\" (see
`completing-read-multiple'), then the merged chat's name.  The answer
starts with CHAT, if given, and a separator.  Chats whose other
person has the same phone number, email or full name as one named
are offered first, marked \"suggested\"; each chat offered shows its
network, the other person's number or user name when known, and the
date of its last activity.  Any networks and accounts may be merged;
groups, merged chats and members of one may not.  Interactively,
CHAT is the chat at point or of the current buffer, if it may be
merged."
  (interactive (list (let ((chat (beeper-info--chat-here)))
                       (and chat (beeper-merge-mergeable-p chat) chat))))
  (beeper-info--require-connection "nothing merged")
  (let ((candidates (beeper-merge--candidates)))
    (when (and chat (not (cl-find (beeper-chat-id chat) candidates
                                  :key #'beeper-chat-id :test #'equal)))
      (user-error "%s cannot be merged" (beeper-chat-title chat)))
    (unless (cdr candidates)
      (user-error "There are no two chats to merge"))
    (let* ((chosen (beeper-merge--read-members "Merge chats" (and chat (list chat))
                                              candidates 2 t))
           (name (string-trim (read-string "Name of the merged chat: "
                                           (beeper-merge--name chosen)))))
      (when (string-empty-p name)
        (user-error "A merged chat needs a name; nothing merged"))
      (beeper-info--require-connection "nothing merged")
      (beeper-api-create-merged-chat
       name (mapcar #'beeper-chat-id chosen)
       :then (lambda (id)
               (beeper-report 'merge 'done
                              (format "Merged %d chats into %s"
                                      (length chosen) name)
                              :chat (and id (beeper-store-chat id))
                              :members chosen)
               ;; The server announces it too, once it has it.
               (when id
                 (beeper-store-refresh-chat id)))
       :else (beeper-report-on-error 'merge "merge the chats" :members chosen)))))

(defun beeper-merge--patch-fail (action what chat)
  "Return an error callback reporting that ACTION, WHAT, failed on CHAT.
It failed on a patch route: a server patch older than beeper.el lacks
the route, and then the report says to apply the patch again."
  (let ((fail (beeper-report-on-error action what :chat chat)))
    (lambda (err)
      (if (and (eql (beeper-api-error-status err) 404)
               (not (equal (beeper-api-error-code err) "NOT_FOUND")))
          (beeper-report action 'failed
                         (format "Beeper: could not %s: the server patch is \
older than beeper.el; apply it again" what)
                         :chat chat :error err)
        (funcall fail err)))))

(defun beeper-chat-rename (chat)
  "Rename the merged CHAT, asking for the name.
This needs the beeper.el server patch.  Interactively, CHAT is the
chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-merge--require-merged chat)
  (beeper-info--require-patch "Renaming a merged chat")
  (beeper-info--require-connection "name not changed")
  (let ((old (beeper-chat-title chat))
        (name (string-trim (read-string "Rename the merged chat to: "
                                        (beeper-chat-title chat)))))
    (cond
     ((string-empty-p name)
      (user-error "A merged chat needs a name; name not changed"))
     ((equal name old)
      (beeper-report 'rename 'none "Name not changed" :chat chat))
     (t
      (beeper-info--require-connection "name not changed")
      (beeper-api-rename-merged-chat
       (beeper-chat-id chat) name
       ;; The answer brings the chat with the name saved.
       :then (lambda (new)
               (when new (beeper-store-put-chat new))
               (beeper-report 'rename 'done (format "Renamed to %s" name)
                              :chat (or new chat)))
       :else (beeper-merge--patch-fail 'rename "rename the chat" chat))))))

(defun beeper-chat-edit-members (chat)
  "Choose the member chats of the merged CHAT, adding or removing some.
The answer starts with the members on this device, separated by
\";\": delete a name to remove that member, and add a separator and
a name to add one, as for `beeper-chat-merge'.  Members not on this
device stay.  This needs the beeper.el server patch.  Interactively,
CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-merge--require-merged chat)
  (beeper-info--require-patch "Editing a merged chat's members")
  (beeper-info--require-connection "members not changed")
  (let* ((id (beeper-chat-id chat))
         (here (beeper-store-member-chats chat))
         (absent (cl-remove-if #'beeper-store-chat (beeper-chat-merged-ids chat)))
         (candidates (append here (cl-remove-if (lambda (c) (memq c here))
                                                (beeper-merge--candidates id))))
         (chosen (beeper-merge--read-members "Members" here candidates
                                            (if absent 0 1)))
         (ids (append (mapcar #'beeper-chat-id chosen) absent)))
    (if (not (cl-set-exclusive-or ids (append (beeper-chat-merged-ids chat)
                                              (mapcar #'beeper-chat-id here))
                                  :test #'equal))
        (beeper-report 'edit-members 'none "Members not changed" :chat chat)
      (beeper-info--require-connection "members not changed")
      (beeper-api-set-merged-members
       id ids
       ;; The new members come with the chat, once the server has them.
       :then (lambda (_)
               (beeper-report 'edit-members 'done
                              (format "Members of %s changed"
                                      (beeper-chat-title chat))
                              :chat chat :members chosen))
       :else (beeper-merge--patch-fail 'edit-members "change the members"
                                       chat)))))

(defun beeper-merge--member-choice (member members)
  "Return the name MEMBER, one of MEMBERS, is offered under.
That is its title and network, as in a merged chat's info."
  (beeper-network-member-text member members t t))

(defun beeper-chat-set-default-member (chat)
  "Choose the default member of the merged CHAT.
Messages go through it unless you wrote recently through another (see
`beeper-input-pick-target').  This needs the beeper.el server patch.
Interactively, CHAT is the chat at point or of the current buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-merge--require-merged chat)
  (beeper-info--require-patch "Setting a merged chat's default member")
  (beeper-info--require-connection "default member not changed")
  (let* ((id (beeper-chat-id chat))
         (members (or (beeper-store-member-chats chat)
                      (user-error "No member of %s is on this device"
                                  (beeper-chat-title chat))))
         (member (beeper-merge-read-member
                  "Default member" members
                  (lambda (member) (beeper-merge--member-choice member members))
                  (beeper-info--default-member chat members)))
         (name (beeper-merge--member-choice member members)))
    (if (equal (beeper-chat-id member) (beeper-chat-merge-default chat))
        (beeper-report 'set-default-member 'none "Default member not changed"
                       :chat chat :member member)
      (beeper-info--require-connection "default member not changed")
      (beeper-api-set-merge-default
       id (beeper-chat-id member)
       ;; Nothing announces it: fetch the chat for it.
       :then (lambda (_)
               (beeper-report 'set-default-member 'done
                              (format "Default member: %s" name)
                              :chat chat :member member)
               (beeper-store-refresh-chat id))
       :else (beeper-merge--patch-fail 'set-default-member
                                       "set the default member" chat)))))

(defun beeper-chat-unmerge (chat)
  "Unmerge the merged CHAT, after confirmation.
Its member chats are listed on their own again, and its buffer is
killed.  Interactively, CHAT is the chat at point or of the current
buffer."
  (interactive (list (beeper-info--chat-arg)))
  (beeper-merge--require-merged chat)
  (beeper-info--require-connection "nothing unmerged")
  (let ((title (beeper-chat-title chat)))
    (if (not (yes-or-no-p (format "Unmerge %s, so that its chats are listed \
on their own again? " title)))
        (beeper-report 'unmerge 'cancelled "Not unmerged" :chat chat)
      (beeper-info--require-connection "nothing unmerged")
      (let ((id (beeper-chat-id chat)))
        (beeper-api-leave-chat
         id
         :then (lambda (_)
                 (beeper-report 'unmerge 'done (format "Unmerged %s" title)
                                :chat chat)
                 (beeper-info--kill-when-removed
                  id
                  ;; Unsent text goes to the kill ring, not to a draft
                  ;; of the chat gone.
                  (lambda (buffer)
                    (when-let* ((note (beeper-input-kill-keeping-text buffer)))
                      (beeper-report 'unmerge 'done
                                     (format "Unmerged %s%s" title note)
                                     :chat chat))))
                 ;; Gone already, or soon, when the server says so.
                 (beeper-store-refresh-chat id))
         :else (beeper-report-on-error 'unmerge "unmerge the chat" :chat chat))))))

;;;; Choosing one member

(defun beeper-merge-read-member (prompt members name-fn &optional current
                                        annotate)
  "Read one of MEMBERS, member chats, with completion; return it.
NAME-FN returns the name a member is offered under; a name given
twice is followed by the member's ID.  PROMPT goes through
`format-prompt' with the name of CURRENT, the member chosen on an
empty answer.  Each member is annotated with the date of its last
activity, then what ANNOTATE, if non-nil, returns for it, if
anything.  MEMBERS are offered in their order."
  (let ((choices nil))
    (dolist (member members)
      (let ((name (funcall name-fn member)))
        (when (assoc name choices)
          (setq name (format "%s %s" name (beeper-chat-id member))))
        (push (cons name member) choices)))
    (setq choices (nreverse choices))
    (let* ((default (car (rassq current choices)))
           (completion-extra-properties
            (list :annotation-function
                  (lambda (name)
                    (when-let* ((member (cdr (assoc name choices))))
                      (concat (beeper-info--date-annotation member)
                              (and annotate (funcall annotate member)))))))
           (name (completing-read
                  (format-prompt prompt default)
                  (lambda (string pred action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity))
                      (complete-with-action action choices string pred)))
                  nil t nil nil default)))
      (or (cdr (assoc name choices))
          (user-error "No member chosen")))))

(provide 'beeper-merge)

;;; beeper-merge.el ends here
