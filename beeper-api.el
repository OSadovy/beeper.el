;;; beeper-api.el --- HTTP and WebSocket access to a Beeper server  -*- lexical-binding: t; -*-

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

;; The only module that touches the network.  It holds the connection
;; profile, turns JSON into the structs the rest of beeper.el uses,
;; performs every HTTP request asynchronously, through `plz' or, for
;; PATCH, `url-retrieve', owns the WebSocket, starts and stops a local
;; server process, and resolves media URLs to local files.
;;
;; Every request function takes THEN and ELSE callbacks.  THEN receives
;; the parsed result described in the function's docstring; ELSE
;; receives a `beeper-api-error'.
;;
;; While a connection is open (`beeper-api-open-connection'), requests
;; and the WebSocket go to the server its profile named when it
;; opened.  An answer to a request made while a connection was open
;; is not passed on once that connection has closed: ELSE receives a
;; `closed' error instead, so that callers can settle what they were
;; waiting for.  Requests made with no connection open are not checked.

;;; Code:

(require 'cl-lib)
(require 'plz)
(require 'websocket)
(require 'url-util)
(require 'auth-source)
(require 'parse-time)
(require 'url)
(require 'mailcap)
(require 'seq)

(defgroup beeper-server nil
  "Connection to the Beeper server."
  :group 'beeper
  :prefix "beeper-")

(defcustom beeper-profiles
  '(("local" :target-file "~/.beeper/targets/server.json"))
  "Connection profiles, as (NAME . PLIST).
PLIST keys:
  :target-file  a Beeper CLI target file, read for the base URL, the
                token, and the arguments that start the server;
  :url          base URL, overriding the target file;
  :token        a string, a function returning the token, or the
                symbol `auth-source' to look up the URL's host and
                port in `auth-source';
  :server-command  how to start the server when it is local and not
                running: `auto', the default, builds the command from
                the target file and the server the Beeper CLI installed;
                a list of strings is a command to run; nil never starts
                one."
  :type '(alist :key-type (string :tag "Name")
                :value-type (plist :options
                                   ((:target-file file)
                                    (:url string)
                                    (:token (choice string function
                                                    (const auth-source)))
                                    (:server-command
                                     (choice (const :tag "From the target file" auto)
                                             (const :tag "Never start" nil)
                                             (repeat string))))))
  :group 'beeper-server)

(defcustom beeper-profile "local"
  "Name of the active entry in `beeper-profiles'."
  :type 'string
  :group 'beeper-server)

(defcustom beeper-api-timeout 30
  "Seconds before an HTTP request is abandoned."
  :type 'natnum
  :group 'beeper-server)

(defconst beeper-api-minimum-server-version "4.3.352"
  "Oldest server version this client supports.")

;;;; Structs

(cl-defstruct (beeper-user (:constructor beeper-user--make) (:copier nil))
  "A person: a chat participant, an account's own user, a contact."
  id name username phone email img-url
  self-p admin-p bot-p pending-p cannot-message-p raw)

(cl-defstruct (beeper-account (:constructor beeper-account--make) (:copier nil))
  "A network account added to Beeper."
  id login-id bridge-id bridge-type network user status status-text raw)

(cl-defstruct (beeper-attachment (:constructor beeper-attachment--make)
                                 (:copier nil))
  "A file attached to a message."
  id type src-url mime-type file-name file-size
  gif-p sticker-p voice-note-p duration transcription poster
  width height raw)

(cl-defstruct (beeper-reaction (:constructor beeper-reaction--make) (:copier nil))
  "One person's reaction to a message."
  id key participant-id emoji-p img-url)

(cl-defstruct (beeper-poll (:constructor beeper-poll--make) (:copier nil))
  "A poll, as a patched server reports it.
ANSWERS is a list of (ID . TEXT).  RESPONSES is an alist of answer ID
to the list of participant IDs who chose it."
  question kind max-selections final-p answers responses)

(cl-defstruct (beeper-msg (:constructor beeper-msg--make) (:copier nil))
  "A message.  TIME and EDITED-TIME are float seconds since the epoch.
TEXT is HTML.  TYPE is the API's type string, or nil when the server
hides it.  SORT-KEY is the API's string; SORT-NUM its numeric value
for ordering.  REPLY-TO-ID is the ID of the message replied or reacted
to.  OUTGOING is non-nil only on a message the user sent that the server
has not shown yet, made here to stand for it: a plist of what was
sent, with `:text', the Markdown, `:file' and `:reply-to'.  Its ID is
the send's pendingMessageID.  LINKED is the message a reaction is to,
fetched for a chat's preview."
  id chat-id account-id sender-id sender-name time sort-key sort-num
  type text full-title edited-time sender-p send-status hidden-p deleted-p
  attachments unread-p reply-to-id mentions links reactions seen poll raw
  outgoing linked)

(cl-defstruct (beeper-chat (:constructor beeper-chat--make) (:copier nil))
  "A chat.  LAST-ACTIVITY is float seconds since the epoch.
TYPE is the symbol `single' or `group'.  PREVIEW is a `beeper-msg' or
nil.  ORDER is the precomputed sort key compared by
`beeper-chat-order<'.  MERGED-IDS lists the member chats of a merged
chat, one person's chats across networks, and is nil for other chats;
MERGE-DEFAULT is the merged chat's default member, if one is set.
MERGED-INTO is, on a member chat, the ID of its merged chat.
NETWORK-ICON-URL is the mxc:// icon the chat's bridge gives its
network, which only a patched server reports.  EXITED-P is non-nil when
the user left the chat or was removed from it; only a patched server
reports it.  CAN-BLOCK-P is non-nil when the network can block the
other person, and CAN-REPORT-SPAM-P when it can also report them as
spam; only a patched server reports these."
  id local-id account-id network title description type read-only-p
  exited-p can-block-p can-report-spam-p merged-ids merge-default merged-into
  participants participants-total last-activity unread-count
  unread-mentions last-read-sort-key draft archived-p marked-unread-p
  muted-p pinned-p low-priority-p labels expiry-seconds capabilities
  preview request-p order img-url network-icon-url raw)

(cl-defstruct (beeper-api-error (:constructor beeper-api-error--make)
                                (:copier nil))
  "A failed request.
KIND is `http' (the server answered with STATUS), `connection' (no
server answered), `refused' (blocked on the client side), `parse', or
`closed': the connection the request was made on closed before the
answer came, and the server may have acted on it; see
`beeper-api-error-closed-p'.
CODE and MESSAGE come from the server's error body when there is one.
REASON is the network's own words for a failure inside the server's
tool, as Beeper Desktop shows it, or nil."
  kind status code message reason)

;;;; JSON to structs

(defun beeper-api-nonempty (value)
  "Return VALUE if it is a non-empty string, else nil."
  (and (stringp value) (not (string-empty-p value)) value))

(defun beeper-api--time (string)
  "Parse ISO 8601 STRING into float seconds, or nil.
The fraction of a second is kept: a merged chat orders its members'
messages by time, and two may come within one second."
  (when (and (stringp string) (not (string-empty-p string)))
    (condition-case nil
        (float-time (parse-iso8601-time-string string t))
      (error nil))))

(defun beeper-api--sort-num (string)
  "Return the numeric value of sort key STRING, or 0."
  (if (stringp string) (string-to-number string) 0))

(defun beeper-api--user (json)
  "Build a `beeper-user' from JSON.
Its name is the first the server gives of the full name, display text
and username; the user's own entry with none is \"You\", any other
its ID.  The server names no field of the user's own entry in some
chats, where it is the Matrix account."
  (when json
    (let-alist json
      (beeper-user--make
       :id .id :name (or .fullName .displayText .username
                         (and (eq .isSelf t) "You")
                         .id)
       :username .username :phone .phoneNumber :email .email
       :img-url .imgURL :self-p (eq .isSelf t) :admin-p (eq .isAdmin t)
       :bot-p (eq .isNetworkBot t) :pending-p (eq .isPending t)
       :cannot-message-p (eq .cannotMessage t) :raw json))))

(defun beeper-api--account (json)
  "Build a `beeper-account' from JSON."
  (let-alist json
    (beeper-account--make
     :id .accountID :login-id .loginID :bridge-id .bridge.id
     :bridge-type .bridge.type :network (or .network .bridge.provider .accountID)
     :user (beeper-api--user .user) :status .status
     :status-text .statusText :raw json)))

(defun beeper-api--attachment (json)
  "Build a `beeper-attachment' from JSON."
  (let-alist json
    (beeper-attachment--make
     :id .id :type .type :src-url .srcURL :mime-type .mimeType
     :file-name .fileName :file-size .fileSize :gif-p (eq .isGif t)
     :sticker-p (eq .isSticker t) :voice-note-p (eq .isVoiceNote t)
     :duration .duration :transcription .transcription :poster .posterImg
     :width .size.width :height .size.height :raw json)))

(defun beeper-api--reaction (json)
  "Build a `beeper-reaction' from JSON."
  (let-alist json
    (beeper-reaction--make
     :id .id :key .reactionKey :participant-id .participantID
     :emoji-p (eq .emoji t) :img-url .imgURL)))

(defun beeper-api--poll (json)
  "Build a `beeper-poll' from the patched server's poll JSON."
  (when json
    (let-alist json
      (beeper-poll--make
       :question .question :kind .kind :max-selections .maxSelections
       :final-p (eq .isFinal t)
       :answers (mapcar (lambda (a)
                          (cons (alist-get 'id a) (alist-get 'text a)))
                        .answers)
       :responses (mapcar (lambda (cell)
                            (cons (symbol-name (car cell)) (cdr cell)))
                          .responses)))))

(defun beeper-api-msg (json)
  "Build a `beeper-msg' from message JSON."
  (let-alist json
    (beeper-msg--make
     :id .id :chat-id .chatID :account-id .accountID
     :sender-id .senderID :sender-name (or .senderName .senderID)
     :time (beeper-api--time .timestamp) :sort-key .sortKey
     :sort-num (beeper-api--sort-num .sortKey)
     :type .type :text .text :full-title .fullTitle
     :edited-time (beeper-api--time .editedTimestamp)
     :sender-p (eq .isSender t) :send-status .sendStatus
     :hidden-p (eq .isHidden t) :deleted-p (eq .isDeleted t)
     :attachments (mapcar #'beeper-api--attachment .attachments)
     :unread-p (eq .isUnread t) :reply-to-id .linkedMessageID
     :mentions .mentions :links .links
     :reactions (mapcar #'beeper-api--reaction .reactions)
     :seen .seen :poll (beeper-api--poll .poll) :raw json)))

(defun beeper-api-chat (json)
  "Build a `beeper-chat' from chat JSON."
  (let-alist json
    (let ((pinned (eq .isPinned t))
          (activity (or (beeper-api--time .lastActivity) 0.0)))
      (beeper-chat--make
       :id .id :local-id .localChatID :account-id .accountID
       :network .network :title (or .title .id) :description .description
       :type (if (equal .type "group") 'group 'single)
       :read-only-p (eq .isReadOnly t)
       :exited-p (eq .selfHasExited t)
       :can-block-p (eq .canBlockUser t)
       :can-report-spam-p (eq .canReportSpam t)
       :merged-ids (append .merge.chatIDs nil)
       :merge-default .merge.defaultChatID
       :merged-into .mergedIntoChatID
       :participants (mapcar #'beeper-api--user .participants.items)
       :participants-total .participants.total
       :last-activity activity
       :unread-count (or .unreadCount 0)
       :unread-mentions (or .unreadMentionsCount 0)
       :last-read-sort-key .lastReadMessageSortKey
       :draft .draft.text
       :archived-p (eq .isArchived t) :marked-unread-p (eq .isMarkedUnread t)
       :muted-p (eq .isMuted t) :pinned-p pinned
       :low-priority-p (eq .isLowPriority t)
       :labels .labels :expiry-seconds .messageExpirySeconds
       :capabilities .capabilities
       :preview (and .preview (beeper-api-msg .preview))
       :request-p (eq .isMessageRequest t)
       :img-url .imgURL
       :network-icon-url .networkIconURL
       :order (vector (if pinned 1 0) activity
                      (if (stringp .localChatID)
                          (string-to-number .localChatID)
                        0)
                      .id)
       :raw json))))

(defun beeper-chat-merged-p (chat)
  "Return non-nil if CHAT is a merged chat.
That is one that lists member chats: the server gives a chat a `merge'
field only when it has members, so one with none passes for a plain
chat."
  (and chat (beeper-chat-merged-ids chat) t))

(defun beeper-chat-order< (a b)
  "Return non-nil if chat A should come before chat B in the chat list.
Pinned chats come first, then by most recent activity.  Chats of the
same activity, as those with none, such as a message request with no
message yet, put the newest first, as the server and Beeper Desktop do:
the higher local chat ID, then by ID."
  (let ((ka (beeper-chat-order a))
        (kb (beeper-chat-order b)))
    (cond ((/= (aref ka 0) (aref kb 0)) (> (aref ka 0) (aref kb 0)))
          ((/= (aref ka 1) (aref kb 1)) (> (aref ka 1) (aref kb 1)))
          ((/= (aref ka 2) (aref kb 2)) (> (aref ka 2) (aref kb 2)))
          (t (string< (aref ka 3) (aref kb 3))))))

(defun beeper-api--sort-key-p (msg)
  "Return non-nil if MSG's sort key is a number.
The server gives a message without one its ID as the sort key."
  (let ((key (beeper-msg-sort-key msg)))
    (and (stringp key) (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" key))))

(defun beeper-msg-order< (a b)
  "Return non-nil if message A comes before message B in one chat.
Messages are ordered by sort key, as the server and Beeper Desktop
order them: timestamps can disagree with it, as when a bridge stamps a
message late.  Only when either sort key is not a number does time
decide.  For messages of several chats, see `beeper-msg-merged-order<'."
  (if (and (beeper-api--sort-key-p a) (beeper-api--sort-key-p b))
      (< (beeper-msg-sort-num a) (beeper-msg-sort-num b))
    (< (or (beeper-msg-time a) 0) (or (beeper-msg-time b) 0))))

(defun beeper-msg-merged-order< (a b)
  "Return non-nil if message A comes before message B across chats.
That is the order of a merged chat's timeline and of search results.
Sort keys of different chats do not compare, so messages are ordered
by time, then by chat ID, then by sort key, as the server orders a
merged chat."
  (let ((ta (or (beeper-msg-time a) 0))
        (tb (or (beeper-msg-time b) 0))
        (ca (or (beeper-msg-chat-id a) ""))
        (cb (or (beeper-msg-chat-id b) "")))
    (cond ((/= ta tb) (< ta tb))
          ((not (equal ca cb)) (string< ca cb))
          (t (< (beeper-msg-sort-num a) (beeper-msg-sort-num b))))))

(defun beeper-msg-mentions-self-p (msg self-ids)
  "Return non-nil if MSG mentions one of SELF-IDS or the whole room."
  (let ((mentions (beeper-msg-mentions msg)))
    (or (and (listp mentions)
             (or (member "@room" mentions)
                 (cl-intersection mentions self-ids :test #'equal)))
        (let ((text (beeper-msg-text msg)))
          (and (stringp text) (string-search "@room" text))))))

;;;; Profile

(defvar beeper-api--target-cache nil
  "Cons of (FILE . PARSED) for the last target file read.")

(cl-defstruct (beeper-api-connection (:constructor beeper-api--connection-make)
                                     (:copier nil))
  "The server a connection talks to, as its profile said when it opened.
PROFILE is the profile's name and PLIST its plist.  BASE-URL has no
trailing slash."
  profile plist base-url)

(defvar beeper-api--connection nil
  "The open `beeper-api-connection', or nil.
While one is open, every request and the WebSocket go to its server,
whatever `beeper-profile' and `beeper-profiles' say meanwhile.")

(defun beeper-api--target (plist)
  "Return the target file of profile PLIST as an alist, or nil."
  (let ((file (plist-get plist :target-file)))
    (when (and file (file-readable-p (expand-file-name file)))
      (let ((file (expand-file-name file)))
        (unless (equal (car beeper-api--target-cache) file)
          (setq beeper-api--target-cache
                (cons file
                      (with-temp-buffer
                        (insert-file-contents file)
                        (json-parse-buffer :object-type 'alist
                                           :null-object nil
                                           :false-object nil)))))
        (cdr beeper-api--target-cache)))))

(defun beeper-api--plist-base-url (plist)
  "Return the base URL of profile PLIST, without a trailing slash."
  (let ((target (beeper-api--target plist)))
    (string-trim-right
     (or (plist-get plist :url)
         (alist-get 'baseURL target)
         (let ((port (alist-get 'port target)))
           (and port (format "http://127.0.0.1:%s" port)))
         "http://127.0.0.1:23373")
     "/+")))

(defun beeper-api--resolve (name)
  "Return a `beeper-api-connection' for profile NAME as configured now."
  (let ((plist (or (cdr (assoc name beeper-profiles))
                   (user-error "No Beeper profile named %S" name))))
    (beeper-api--connection-make :profile name :plist plist
                                 :base-url (beeper-api--plist-base-url plist))))

(defun beeper-api--current ()
  "Return the open connection, or one for `beeper-profile' as it is now."
  (or beeper-api--connection (beeper-api--resolve beeper-profile)))

(defun beeper-api-open-connection ()
  "Open a connection to the server `beeper-profile' names now.
The connection open before is closed, with its WebSocket.  Until the
new one is closed, every request goes to its server.  Return the
connection."
  (beeper-api-close-connection)
  ;; The server rewrites its target file when it restarts, with a new
  ;; port or token.
  (setq beeper-api--target-cache nil)
  (setq beeper-api--connection (beeper-api--resolve beeper-profile)))

(defun beeper-api-reread-target ()
  "Read the open connection's target file again for its server's URL.
A server writes its port there only once it runs, so one starting or
restarting may have a new one.  The connection keeps its profile."
  (when beeper-api--connection
    (setq beeper-api--target-cache nil)
    (setf (beeper-api-connection-base-url beeper-api--connection)
          (beeper-api--plist-base-url
           (beeper-api-connection-plist beeper-api--connection)))))

(defun beeper-api-reread-profile ()
  "Take the open connection's profile as `beeper-profiles' has it now.
The user may have changed its token since the connection opened."
  (when-let* ((connection beeper-api--connection)
              (plist (cdr (assoc (beeper-api-connection-profile connection)
                                 beeper-profiles))))
    (setf (beeper-api-connection-plist connection) plist)
    (beeper-api-reread-target)))

(defun beeper-api-close-connection ()
  "Close the open connection and its WebSocket, if any."
  (beeper-api-ws-close)
  (setq beeper-api--connection nil))

(defun beeper-api-profile-name ()
  "Return the name of the open connection's profile, else `beeper-profile'."
  (if beeper-api--connection
      (beeper-api-connection-profile beeper-api--connection)
    beeper-profile))

(defun beeper-api-base-url ()
  "Return the server's base URL, without a trailing slash.
That is the open connection's server, or else the one of the active
profile."
  (beeper-api-connection-base-url (beeper-api--current)))

(defun beeper-api--token ()
  "Return the access token for the server of `beeper-api-base-url'.
It is looked up for every request, so a token function or
`auth-source' can change it while connected.  The token is never
logged or shown."
  (let* ((connection (beeper-api--current))
         (plist (beeper-api-connection-plist connection))
         (token (plist-get plist :token)))
    (cond ((stringp token) token)
          ((eq token 'auth-source)
           (beeper-api--auth-source-secret (beeper-api--auth-source-spec)))
          ((functionp token) (funcall token))
          (t (alist-get 'accessToken
                        (alist-get 'auth (beeper-api--target plist)))))))

(defun beeper-api--auth-source-spec ()
  "Return the `auth-source' spec of the server's token: its host and port.
The port is a string, which netrc writes as given and an integer does
not."
  (let ((url (url-generic-parse-url (beeper-api-base-url))))
    (list :host (url-host url) :port (number-to-string (url-port url)))))

(defun beeper-api--auth-source-secret (spec)
  "Return the secret `auth-source' has for SPEC, or nil."
  (let ((secret (plist-get (car (apply #'auth-source-search :max 1 spec))
                           :secret)))
    (if (functionp secret) (funcall secret) secret)))

(defun beeper-api--auth-source-delete (spec)
  "Delete the `auth-source' entry for SPEC; return non-nil if it went.
Of the backends in Emacs 30 only plstore deletes: netrc ignores the
request, and Secret Service and the macOS Keychain signal."
  (ignore-errors (apply #'auth-source-delete spec))
  (auth-source-forget-all-cached)
  (null (beeper-api--auth-source-secret spec)))

(defun beeper-api--store-in-auth-source (token)
  "Put TOKEN in `auth-source'; return t, or why it is not there.
An entry already there is replaced if its backend can delete it.  The
backend may ask whether to save."
  (let* ((spec (beeper-api--auth-source-spec))
         (where (format "%s port %s" (plist-get spec :host) (plist-get spec :port))))
    (condition-case err
        (let ((old (progn (auth-source-forget-all-cached)
                          (beeper-api--auth-source-secret spec))))
          (cond
           ((equal old token) t)
           ((and old (not (beeper-api--auth-source-delete spec)))
            (format "Your auth-source already has an entry for %s, which \
beeper.el cannot change: replace its secret with this token." where))
           (t
            (let ((save (plist-get (car (apply #'auth-source-search
                                               :user (user-login-name)
                                               :secret token :create t :max 1
                                               spec))
                                   :save-function)))
              (when (functionp save) (funcall save))
              (auth-source-forget-all-cached)
              (or (equal (beeper-api--auth-source-secret spec) token)
                  (format "It was not saved to auth-source: add an entry \
for %s with this token as its secret." where))))))
      (error (format "auth-source could not save it (%s): add an entry \
for %s with this token as its secret." (error-message-string err) where)))))

(defun beeper-api-store-token (token)
  "Store TOKEN in the token source of the active profile.
That is its target file or `auth-source'; the latter may ask whether
to save.  Return t if stored, else a sentence saying where the user
must put it."
  (let* ((plist (beeper-api-connection-plist (beeper-api--current)))
         (source (plist-get plist :token))
         (file (plist-get plist :target-file))
         (file (and file (expand-file-name file))))
    (cond
     ((eq source 'auth-source) (beeper-api--store-in-auth-source token))
     (source (format "Set the :token of profile %s in `beeper-profiles' \
to it." (beeper-api-profile-name)))
     ((and file (file-readable-p file) (file-writable-p file))
      (let* ((target (with-temp-buffer
                       (insert-file-contents file)
                       (json-parse-buffer :object-type 'alist)))
             (auth (alist-get 'auth target)))
        (setf (alist-get 'accessToken auth) token
              (alist-get 'auth target) auth)
        (with-temp-file file
          (insert (json-serialize target) "\n"))
        (setq beeper-api--target-cache nil)
        t))
     (t (format "The target file %s could not be written: put it there \
as auth.accessToken." (or file "of this profile"))))))

(defun beeper-api-local-p ()
  "Return non-nil if the server of `beeper-api-base-url' is on this machine."
  (member (url-host (url-generic-parse-url (beeper-api-base-url)))
          '("127.0.0.1" "localhost" "::1" "[::1]")))

;;;; Requests

(defvar beeper-api--inhibit-writes nil
  "When non-nil, refuse every request that could change the account.
Only GET requests and the read-only POST routes in
`beeper-api--read-only-posts' go through.")

(defconst beeper-api--read-only-posts '("/v1/assets/download")
  "POST routes that only read.")

(defvar beeper-api-log-function nil
  "When non-nil, called with METHOD and PATH for every request.
It sees refused requests too.  It never receives the token or bodies.")

(defun beeper-api--query-string (query)
  "Encode QUERY, an alist of (KEY . VALUE), as a URL query string.
A list VALUE repeats the key, which is how the server reads arrays.
Pairs whose value is nil are skipped; t becomes \"true\"."
  (mapconcat
   #'identity
   (cl-loop for (key . value) in query
            nconc (cl-loop for v in (if (and (listp value) value) value (list value))
                           when v
                           collect (concat (url-hexify-string (format "%s" key))
                                           "="
                                           (url-hexify-string
                                            (cond ((eq v t) "true")
                                                  ((eq v :false) "false")
                                                  (t (format "%s" v)))))))
   "&"))

(defun beeper-api--url (path &optional query)
  "Return the full URL for PATH with QUERY."
  (let ((qs (and query (beeper-api--query-string query))))
    (concat (beeper-api-base-url) path
            (if (and qs (not (string-empty-p qs))) (concat "?" qs) ""))))

(defun beeper-api-segment (string)
  "Escape STRING for use as one path segment."
  (url-hexify-string string))

(defun beeper-api--parse-json-string (string)
  "Parse JSON STRING, returning nil for an empty one."
  (unless (string-empty-p (string-trim string))
    (json-parse-string string :object-type 'alist :array-type 'list
                       :null-object nil :false-object nil)))

(defun beeper-api--tool-reason (json)
  "Return the reason in error body JSON for a failure inside a tool, or nil.
The server answers such a failure with TOOL_EXECUTION_ERROR and its
own words only (\"Failed to execute tool: submitLoginStep\"); the
SDK's error, which holds the network's, comes as the details."
  (let ((details (and (equal (alist-get 'code json) "TOOL_EXECUTION_ERROR")
                      (alist-get 'details json))))
    (and (consp details)
         (or (beeper-api-nonempty (alist-get 'displayError details))
             (beeper-api-nonempty (alist-get 'internalError details))))))

(defun beeper-api--http-error (status json)
  "Return the `beeper-api-error' for an answer with STATUS and error body JSON."
  (let ((json (and (listp json) json)))
    (beeper-api-error--make
     :kind 'http :status status
     ;; The Matrix routes answer {errcode, error}.
     :code (or (alist-get 'code json) (alist-get 'errcode json))
     :message (or (alist-get 'message json) (alist-get 'error json)
                  (format "HTTP %s" status))
     :reason (beeper-api--tool-reason json))))

(defun beeper-api--error-from-plz (err)
  "Turn plz error ERR into a `beeper-api-error'."
  (cond
   ((plz-error-response err)
    (let* ((response (plz-error-response err))
           (body (plz-response-body response))
           (json (and (stringp body)
                      (ignore-errors
                        (json-parse-string body :object-type 'alist
                                           :null-object nil
                                           :false-object nil)))))
      (beeper-api--http-error (plz-response-status response) json)))
   ((plz-error-curl-error err)
    (beeper-api-error--make
     :kind 'connection
     :message (or (cdr (plz-error-curl-error err)) "Connection failed")))
   (t (beeper-api-error--make :kind 'connection
                              :message (or (plz-error-message err)
                                           "Request failed")))))

(defun beeper-api-error-closed-p (err)
  "Return non-nil if ERR is that the request's connection closed first.
Its outcome is not known: the server may have acted on it.  See
`beeper-api-request'."
  (and (beeper-api-error-p err) (eq (beeper-api-error-kind err) 'closed)))

(defun beeper-api-error-string (err)
  "Return a one-line description of `beeper-api-error' ERR.
The network's reason, when there is one, is shown alone."
  (cond
   ((not (beeper-api-error-p err)) (format "%s" err))
   ((beeper-api-error-reason err))
   (t
    (let ((msg (or (beeper-api-error-message err) "Request failed")))
      (if (beeper-api-error-status err)
          (format "%s (%s)" msg (beeper-api-error-status err))
        msg)))))

(defun beeper-api--closed-error ()
  "Return the error for an answer whose connection has closed."
  (beeper-api-error--make
   :kind 'closed :message "The connection closed before the answer came"))

(cl-defun beeper-api-request (method path &key query body then else
                                     (auth t) as timeout)
  "Send an HTTP request and call THEN or ELSE asynchronously.
METHOD is a symbol such as `get'.  PATH starts with a slash.  QUERY is
an alist for the query string.  BODY is a Lisp value serialized with
`json-serialize' (use :false and :null for JSON false and null).
THEN receives the parsed JSON (alists and lists, false and null as
nil), or, when AS is `file' and BODY names a file, the file name.
AS may be (file FILENAME) to save the response to FILENAME.  ELSE
receives a `beeper-api-error'.  AUTH nil omits the token.  Return the
curl process, or nil when the request was refused locally.

A request made while a connection is open, see
`beeper-api-open-connection', belongs to it: an answer that comes once
it has closed is not passed to THEN, and ELSE receives an error of
kind `closed' instead of the answer or the failure.  That lets the
caller settle what it was waiting for; `beeper-report' says nothing
of such an error, as the server may have done what was asked."
  (let ((then (or then #'ignore))
        (else (or else #'ignore))
        (connection beeper-api--connection))
    (when connection
      (let ((then-1 then)
            (else-1 else))
        (setq then (lambda (value)
                     (if (eq connection beeper-api--connection)
                         (funcall then-1 value)
                       (funcall else-1 (beeper-api--closed-error))))
              else (lambda (err)
                     (funcall else-1 (if (eq connection beeper-api--connection)
                                         err
                                       (beeper-api--closed-error)))))))
    (when beeper-api-log-function
      (funcall beeper-api-log-function method path))
    (if (and beeper-api--inhibit-writes
             (not (eq method 'get))
             (not (member path beeper-api--read-only-posts)))
        (progn
          (run-at-time 0 nil else
                       (beeper-api-error--make
                        :kind 'refused
                        :message (format "Writes are disabled (%s %s)"
                                         (upcase (symbol-name method)) path)))
          nil)
      (if (eq method 'patch)
          (beeper-api--url-request path query body then else auth)
        (let ((headers (append
                        (when auth
                          (let ((token (beeper-api--token)))
                            (and token
                                 `(("Authorization"
                                    . ,(concat "Bearer " token))))))
                        (when body '(("Content-Type" . "application/json")))
                        '(("Accept" . "application/json")))))
          (condition-case err
              (plz method (beeper-api--url path query)
                :headers headers
                :body (and body (encode-coding-string
                                 (json-serialize body) 'utf-8))
                :body-type (if body 'binary 'text)
                :as (or as 'string)
                :timeout (or timeout beeper-api-timeout)
                :noquery t
                :then (if as
                          then
                        (lambda (body)
                          (let ((json (condition-case err
                                          (cons 'ok
                                                (beeper-api--parse-json-string
                                                 body))
                                        (error err))))
                            (if (eq (car json) 'ok)
                                (funcall then (cdr json))
                              (funcall else (beeper-api-error--make
                                             :kind 'parse
                                             :message (format "Bad JSON from %s"
                                                              path)))))))
                :else (lambda (e)
                        (funcall else (beeper-api--error-from-plz e))))
            (error
             (run-at-time 0 nil else
                          (beeper-api-error--make
                           :kind 'connection
                           :message (error-message-string err)))
             nil)))))))

(defvar url-http-response-status)
(defvar url-http-end-of-headers)

(defun beeper-api--url-request (path query body then else auth)
  "Send a PATCH to PATH with QUERY and BODY through `url-retrieve'.
plz cannot send PATCH, which the chat routes use.  THEN, ELSE and AUTH
are as for `beeper-api-request'."
  (let* ((url-request-method "PATCH")
         (url-request-extra-headers
          (append (when auth
                    (let ((token (beeper-api--token)))
                      (and token
                           `(("Authorization" . ,(concat "Bearer " token))))))
                  '(("Content-Type" . "application/json")
                    ("Accept" . "application/json"))))
         (url-request-data (and body (encode-coding-string
                                      (json-serialize body) 'utf-8)))
         (url-show-status nil))
    (url-retrieve
     (beeper-api--url path query)
     (lambda (status)
       (let* ((buffer (current-buffer))
              (code (bound-and-true-p url-http-response-status))
              (text (and url-http-end-of-headers
                         (decode-coding-string
                          (buffer-substring-no-properties
                           (1+ url-http-end-of-headers) (point-max))
                          'utf-8)))
              (json (and text (ignore-errors
                                (beeper-api--parse-json-string text)))))
         (kill-buffer buffer)
         (cond
          ((and code (<= 200 code 299)) (funcall then json))
          (code (funcall else (beeper-api--http-error code json)))
          (t (funcall else (beeper-api-error--make
                            :kind 'connection
                            :message (format "%S" (plist-get status
                                                             :error))))))))
     nil t t)))

(defun beeper-api--wrap (then fn)
  "Return a callback calling THEN with FN applied to its argument."
  (lambda (json) (funcall (or then #'ignore) (funcall fn json))))

(defun beeper-api--page (json item-fn)
  "Turn a paged response JSON into a plist, building items with ITEM-FN.
The plist has :items, :has-more, :oldest-cursor and :newest-cursor."
  (list :items (mapcar item-fn (alist-get 'items json))
        :has-more (eq (alist-get 'hasMore json) t)
        :oldest-cursor (alist-get 'oldestCursor json)
        :newest-cursor (alist-get 'newestCursor json)))

;;;; Server information

(cl-defun beeper-api-info (&key then else)
  "Fetch /v1/info without a token; THEN receives the raw alist.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get "/v1/info" :auth nil :then then :else else
                      :timeout 5))

(cl-defun beeper-api-patch-info (&key then else)
  "Fetch the server patch's info route.
THEN receives the raw alist; a stock server answers an empty 200 or an
error, which goes to ELSE."
  (beeper-api-request 'get "/beeper-el/info" :auth nil
                      :then then :else else :timeout 5))

(cl-defun beeper-api-accounts (&key then else)
  "Fetch the accounts; THEN receives a list of `beeper-account'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get "/v1/accounts"
   :then (beeper-api--wrap then (lambda (j) (mapcar #'beeper-api--account j)))
   :else else))

(cl-defun beeper-api-labels (&key then else)
  "Fetch the user's labels; THEN receives the raw list of label alists.
The response is a bare array of objects with id and name.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get "/v1/labels" :then then :else else))

;;;; Chats

(cl-defun beeper-api-list-chats (&key cursor (direction "before") (limit 200)
                                      account-ids then else)
  "Fetch one page of up to LIMIT chats, most recent activity first.
CURSOR and DIRECTION page through older chats; ACCOUNT-IDS narrows.
THEN receives a page plist (see `beeper-api--page') whose :items are
`beeper-chat'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get "/v1/chats"
   :query `((limit . ,limit) (cursor . ,cursor)
            (direction . ,(and cursor direction))
            (accountIDs . ,account-ids))
   :then (beeper-api--wrap then (lambda (j) (beeper-api--page j #'beeper-api-chat)))
   :else else))

(cl-defun beeper-api-get-chat (chat-id &key (max-participants 100) then else)
  "Fetch chat CHAT-ID; THEN receives a `beeper-chat'.
MAX-PARTICIPANTS limits the participant list; -1 asks for all.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get (concat "/v1/chats/" (beeper-api-segment chat-id))
   :query `((maxParticipantCount . ,max-participants))
   :then (beeper-api--wrap then #'beeper-api-chat)
   :else else))

(cl-defun beeper-api-patch-chat (chat-id fields &key then else)
  "Change chat CHAT-ID.  FIELDS is an alist of API field names to values.
Use :false for false and :null for null, e.g. ((isPinned . :false)).
THEN receives the updated `beeper-chat'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'patch (concat "/v1/chats/" (beeper-api-segment chat-id))
   :body fields
   :then (beeper-api--wrap then #'beeper-api-chat)
   :else else))

(cl-defun beeper-api-set-draft (chat-id text &key then else)
  "Set the server-side draft of CHAT-ID to Markdown TEXT, or clear it.
The server refuses to overwrite a non-empty draft, so a non-empty TEXT
is written after clearing.  THEN receives the updated `beeper-chat'.
ELSE is as for `beeper-api-request'."
  (let ((clear (lambda (next)
                 (beeper-api-patch-chat chat-id '((draft . :null))
                                        :then next :else else))))
    (if (or (null text) (string-empty-p text))
        (funcall clear then)
      (funcall clear
               (lambda (_)
                 (beeper-api-patch-chat chat-id `((draft . ((text . ,text))))
                                        :then then :else else))))))

(cl-defun beeper-api-mark-read (chat-id &key message-id then else)
  "Mark CHAT-ID read, through MESSAGE-ID when given.
THEN receives the updated `beeper-chat'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'post (format "/v1/chats/%s/read" (beeper-api-segment chat-id))
   :body (if message-id `((messageID . ,message-id)) (make-hash-table))
   :then (beeper-api--wrap then #'beeper-api-chat)
   :else else))

(cl-defun beeper-api-mark-unread (chat-id &key then else)
  "Mark CHAT-ID unread.  THEN receives the updated `beeper-chat'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'post (format "/v1/chats/%s/unread" (beeper-api-segment chat-id))
   :body (make-hash-table)
   :then (beeper-api--wrap then #'beeper-api-chat)
   :else else))

(cl-defun beeper-api-search-chats (&key query scope inbox type unread-only
                                        account-ids label-id cursor limit
                                        then else)
  "Search chats for QUERY.
SCOPE is \"titles\" or \"participants\"; INBOX is \"primary\",
\"low-priority\" or \"archive\"; TYPE is \"single\", \"group\" or
\"any\"; UNREAD-ONLY, ACCOUNT-IDS, LABEL-ID, CURSOR and LIMIT narrow and
page the results.
THEN receives a page plist of `beeper-chat'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get "/v1/chats/search"
   :query `((query . ,query) (scope . ,scope) (inbox . ,inbox) (type . ,type)
            (unreadOnly . ,(and unread-only t)) (accountIDs . ,account-ids)
            (labelID . ,label-id) (cursor . ,cursor)
            (direction . ,(and cursor "before")) (limit . ,limit))
   :then (beeper-api--wrap then (lambda (j) (beeper-api--page j #'beeper-api-chat)))
   :else else))

(cl-defun beeper-api-start-chat (account-id user-id &key then else)
  "Start or find the direct chat with USER-ID on ACCOUNT-ID.
THEN receives the raw response alist, which names the chat.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'post "/v1/chats/start"
   :body `((accountID . ,account-id) (user . ((id . ,user-id))))
   :then then :else else))

(cl-defun beeper-api-search-contacts (account-id query &key then else)
  "Search ACCOUNT-ID's contacts for QUERY.
THEN receives a list of `beeper-user'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get (format "/v1/accounts/%s/contacts" (beeper-api-segment account-id))
   :query `((query . ,query))
   :then (beeper-api--wrap then (lambda (j) (mapcar #'beeper-api--user
                                                    (alist-get 'items j))))
   :else else))

;;;; Messages

(cl-defun beeper-api-list-messages (chat-id &key cursor direction then else)
  "Fetch one page (20) of CHAT-ID's messages.
Without CURSOR, the newest page.  CURSOR is a message sort key;
DIRECTION is \"before\" (older) or \"after\" (newer), the page next to
CURSOR either way.  THEN receives a page plist whose :items are
`beeper-msg' in the server's order.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get (format "/v1/chats/%s/messages" (beeper-api-segment chat-id))
   :query `((cursor . ,cursor) (direction . ,(and cursor (or direction "before"))))
   :then (beeper-api--wrap then (lambda (j) (beeper-api--page j #'beeper-api-msg)))
   :else else))

(cl-defun beeper-api-get-message (chat-id message-id &key then else)
  "Fetch MESSAGE-ID in CHAT-ID; THEN receives a `beeper-msg'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get (format "/v1/chats/%s/messages/%s" (beeper-api-segment chat-id)
                (beeper-api-segment message-id))
   :then (beeper-api--wrap then #'beeper-api-msg)
   :else else))

(cl-defun beeper-api-send (chat-id text &key reply-to upload-id then else)
  "Send Markdown TEXT to CHAT-ID.
REPLY-TO is a message ID.  UPLOAD-ID attaches a file uploaded with
`beeper-api-upload'.  THEN receives the response alist with chatID and
pendingMessageID.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'post (format "/v1/chats/%s/messages" (beeper-api-segment chat-id))
   :body `(,@(and text `((text . ,text)))
           ,@(and reply-to `((replyToMessageID . ,reply-to)))
           ,@(and upload-id `((attachment . ((uploadID . ,upload-id))))))
   :then then :else else))

(cl-defun beeper-api-edit (chat-id message-id text &key then else)
  "Replace MESSAGE-ID's text in CHAT-ID with Markdown TEXT.
THEN receives the edited `beeper-msg'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'put (format "/v1/chats/%s/messages/%s" (beeper-api-segment chat-id)
                (beeper-api-segment message-id))
   :body `((text . ,text))
   :then (beeper-api--wrap then #'beeper-api-msg)
   :else else))

(cl-defun beeper-api-delete (chat-id message-id &key for-everyone then else)
  "Delete MESSAGE-ID in CHAT-ID, for everyone only if FOR-EVERYONE.
The server's own default is for everyone, so the flag is always sent.
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request
   'delete (format "/v1/chats/%s/messages/%s" (beeper-api-segment chat-id)
                   (beeper-api-segment message-id))
   :query `((forEveryone . ,(if for-everyone t :false)))
   :then then :else else))

(cl-defun beeper-api-react (chat-id message-id key &key then else)
  "Add reaction KEY to MESSAGE-ID in CHAT-ID.
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request
   'post (format "/v1/chats/%s/messages/%s/reactions"
                 (beeper-api-segment chat-id) (beeper-api-segment message-id))
   :body `((reactionKey . ,key))
   :then then :else else))

(cl-defun beeper-api-unreact (chat-id message-id key &key then else)
  "Remove own reaction KEY from MESSAGE-ID in CHAT-ID.
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request
   'delete (format "/v1/chats/%s/messages/%s/reactions/%s"
                   (beeper-api-segment chat-id) (beeper-api-segment message-id)
                   (beeper-api-segment key))
   :then then :else else))

(cl-defun beeper-api-search-messages (&key query chat-ids account-ids sender
                                           date-before date-after media-types
                                           chat-type cursor limit
                                           (exclude-low-priority :false)
                                           (include-muted t) then else)
  "Search messages for QUERY.
CHAT-IDS, ACCOUNT-IDS, SENDER (\"me\", \"others\" or a user ID),
MEDIA-TYPES and CHAT-TYPE narrow the search; CURSOR and LIMIT page it.
DATE-BEFORE and DATE-AFTER are ISO 8601 strings.  Low-priority and
muted chats are included unless asked otherwise.  THEN receives a page
plist of `beeper-msg' with the response's chats under :chats, an alist
of chat ID to `beeper-chat'.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'get "/v1/messages/search"
   :query `((query . ,query) (chatIDs . ,chat-ids) (accountIDs . ,account-ids)
            (sender . ,sender) (dateBefore . ,date-before)
            (dateAfter . ,date-after) (mediaTypes . ,media-types)
            (chatType . ,chat-type) (cursor . ,cursor)
            (direction . ,(and cursor "before")) (limit . ,limit)
            (excludeLowPriority . ,exclude-low-priority)
            (includeMuted . ,include-muted))
   :then (beeper-api--wrap
          then
          (lambda (j)
            (append (beeper-api--page j #'beeper-api-msg)
                    (list :chats
                          (mapcar (lambda (cell)
                                    (cons (symbol-name (car cell))
                                          (beeper-api-chat (cdr cell))))
                                  (alist-get 'chats j))))))
   :else else))

(cl-defun beeper-api-search (query &key then else)
  "Run the unified search for QUERY.  THEN receives the raw alist.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get "/v1/search" :query `((query . ,query))
                      :then then :else else))

;;;; Patched server routes

(defun beeper-api--patch-path (chat-id action)
  "Return the patch route for ACTION on CHAT-ID."
  (format "/beeper-el/chats/%s/%s" (beeper-api-segment chat-id) action))

(cl-defun beeper-api-accept-request (chat-id &key then else)
  "Accept the message request CHAT-ID (patched server).
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--patch-path chat-id "accept")
                      :body (make-hash-table) :then then :else else))

(cl-defun beeper-api-decline-request (chat-id &key then else)
  "Decline the message request CHAT-ID (patched server).
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--patch-path chat-id "decline")
                      :body (make-hash-table) :then then :else else))

(cl-defun beeper-api-delete-chat (chat-id &key for-everyone then else)
  "Delete CHAT-ID, for everyone only if FOR-EVERYONE (patched server).
A chat on the Beeper account itself is left instead.  THEN receives
the answer, whose `left' is t when the chat was left.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'delete (format "/beeper-el/chats/%s" (beeper-api-segment chat-id))
   :query `((forEveryone . ,(if for-everyone t :false)))
   :then then :else else))

(cl-defun beeper-api-block (chat-id &key participant-id report-spam then else)
  "Block PARTICIPANT-ID, or the other person in CHAT-ID (patched server).
REPORT-SPAM also reports them as spam.
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request
   'post (beeper-api--patch-path chat-id "block")
   :body `(,@(and participant-id `((participantID . ,participant-id)))
           (reportSpam . ,(if report-spam t :false)))
   :then then :else else))

(cl-defun beeper-api-send-typing (chat-id typing &key then else)
  "Tell CHAT-ID whether the user is TYPING (patched server).
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--patch-path chat-id "typing")
                      :body `((typing . ,(if typing t :false)))
                      :then then :else else))

(cl-defun beeper-api-set-draft-sync (enabled &key then else)
  "Tell the server whether to share drafts with other devices (patched).
ENABLED non-nil shares them.  THEN and ELSE are as for
`beeper-api-request'."
  (beeper-api-request 'post "/beeper-el/drafts/sync"
                      :body `((enabled . ,(if enabled t :false)))
                      :then then :else else))

(cl-defun beeper-api-poll-vote (chat-id message-id answer-ids &key then else)
  "Vote ANSWER-IDS in the poll MESSAGE-ID of CHAT-ID (patched server).
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request
   'post (format "/beeper-el/chats/%s/messages/%s/poll-vote"
                 (beeper-api-segment chat-id) (beeper-api-segment message-id))
   :body `((answerIDs . ,(vconcat answer-ids)))
   :then then :else else))

;;;; Merged chats

(defconst beeper-api--union-via ["beeper.com"]
  "The `via' Beeper Desktop gives each member of a merged chat.")

(cl-defun beeper-api-create-merged-chat (name chat-ids &key then else)
  "Create a merged chat called NAME over the chats CHAT-IDS.
That is a `com.beeper.union' room, made through the server's Matrix
proxy as Beeper Desktop makes it, with one `m.space.child' state event
per member.  THEN receives the new chat's ID.
ELSE is as for `beeper-api-request'; the homeserver's refusal, such as
a plan limit, comes with its message."
  (beeper-api-request
   'post "/_matrix/client/v3/createRoom"
   :body `((creation_content . ((type . "com.beeper.union")
                                (com.beeper.union . t)))
           (initial_state
            . ,(vconcat
                `(((type . "m.room.name") (state_key . "")
                   (content . ((name . ,name)))))
                (mapcar (lambda (id)
                          `((type . "m.space.child") (state_key . ,id)
                            (content . ((via . ,beeper-api--union-via)))))
                        chat-ids)))
           (preset . "private_chat")
           (visibility . "private"))
   :then (beeper-api--wrap then (lambda (j) (alist-get 'room_id j)))
   :else else))

(cl-defun beeper-api-leave-chat (chat-id &key then else)
  "Leave the Matrix room CHAT-ID through the server's Matrix proxy.
Leaving a merged chat unmerges it.  THEN receives the empty answer.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'post (format "/_matrix/client/v3/rooms/%s/leave" (beeper-api-segment chat-id))
   :body (make-hash-table) :then then :else else))

(cl-defun beeper-api-set-merged-members (chat-id member-ids &key then else)
  "Make MEMBER-IDS the members of the merged chat CHAT-ID (patched server).
Members not listed are removed.  THEN and ELSE are as for
`beeper-api-request'; the change shows once the server sends the
merged chat again."
  (beeper-api-request 'post (beeper-api--patch-path chat-id "merge/members")
                      :body `((chatIDs . ,(vconcat member-ids)))
                      :then then :else else))

(cl-defun beeper-api-set-merge-default (chat-id member-id &key then else)
  "Make MEMBER-ID the default member of the merged chat CHAT-ID (patched).
The server announces nothing: fetch the chat again for the change.
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--patch-path chat-id "merge/default")
                      :body `((chatID . ,member-id))
                      :then then :else else))

(cl-defun beeper-api-rename-merged-chat (chat-id name &key then else)
  "Rename the merged chat CHAT-ID to NAME (patched server).
A title sent with `beeper-api-patch-chat' never reaches a merged
chat's room.  THEN receives the renamed `beeper-chat' as the server
saved it, or nil if the answer has no chat.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--patch-path chat-id "merge/name")
                      :body `((name . ,name))
                      :then (beeper-api--wrap
                             then (lambda (json)
                                    (let ((chat (and (listp json)
                                                     (alist-get 'chat json))))
                                      (and chat (beeper-api-chat chat)))))
                      :else else))

;;;; Assets

(cl-defun beeper-api-upload (file &key mime-type then else)
  "Upload FILE for sending.  THEN receives the response alist.
Its uploadID goes to `beeper-api-send'.  MIME-TYPE is the file's type
when known; nil or \"\" means guess it from FILE's name.
ELSE is as for `beeper-api-request'."
  (let ((content (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally file)
                   (base64-encode-region (point-min) (point-max) t)
                   (buffer-string))))
    (beeper-api-request
     'post "/v1/assets/upload"
     :body `((content . ,content)
             (fileName . ,(file-name-nondirectory file))
             (mimeType . ,(or (and (stringp mime-type)
                                   (not (string-empty-p mime-type))
                                   mime-type)
                              (mailcap-file-name-to-mime-type file)
                              "application/octet-stream")))
     :timeout 600
     :then then :else else)))

(defun beeper-api--file-url-to-path (url)
  "Return the local file name for file URL URL, or URL unchanged."
  (if (string-prefix-p "file://" url)
      (url-unhex-string (url-filename (url-generic-parse-url url)))
    url))

(defcustom beeper-api-asset-cache-directory
  (locate-user-emacs-file "beeper/assets/")
  "Directory keeping files fetched from a server on another machine.
A server on this machine keeps its own copies, which are used where
they are."
  :type 'directory
  :group 'beeper-server)

(defcustom beeper-api-asset-cache-limit (* 500 1024 1024)
  "Largest total size in bytes of `beeper-api-asset-cache-directory'.
When it grows larger, the files unused for longest are deleted."
  :type 'natnum
  :group 'beeper-server)

(defvar beeper-api--asset-prune-timer nil
  "Timer that will trim the asset cache, or nil.")

(defun beeper-api--asset-cache-prune ()
  "Delete the longest unused cached assets until the cache fits its limit."
  (setq beeper-api--asset-prune-timer nil)
  (when (file-directory-p beeper-api-asset-cache-directory)
    (let* ((files (directory-files-and-attributes
                   beeper-api-asset-cache-directory t "\\`[^.]" t))
           (files (seq-remove (lambda (f) (file-attribute-type (cdr f)))
                              files))
           (total (apply #'+ (mapcar (lambda (f)
                                       (file-attribute-size (cdr f)))
                                     files))))
      (dolist (f (sort files
                       (lambda (a b)
                         (time-less-p
                          (file-attribute-modification-time (cdr a))
                          (file-attribute-modification-time (cdr b))))))
        (when (> total beeper-api-asset-cache-limit)
          (ignore-errors (delete-file (car f)))
          (setq total (- total (file-attribute-size (cdr f)))))))))

(defun beeper-api--asset-cache-file (url)
  "Return the cache file name for media URL, creating its directory."
  (make-directory beeper-api-asset-cache-directory t)
  (expand-file-name (md5 url) beeper-api-asset-cache-directory))

(cl-defun beeper-api-resolve-asset (url &key then else)
  "Resolve media URL (mxc:// or localmxc://) to a local file name.
On a local server the server's own copy is used; on a remote server
the file is fetched once into `beeper-api-asset-cache-directory',
which is kept within `beeper-api-asset-cache-limit'.  THEN receives
the file name.
ELSE is as for `beeper-api-request'."
  (if (beeper-api-local-p)
      (beeper-api-request
       'post "/v1/assets/download" :body `((url . ,url)) :timeout 300
       :then (lambda (json)
               (if-let* ((src (alist-get 'srcURL json)))
                   (funcall then (beeper-api--file-url-to-path src))
                 (funcall else (beeper-api-error--make
                                :kind 'parse
                                :message (or (alist-get 'error json)
                                             "No file returned")))))
       :else else)
    (let ((file (beeper-api--asset-cache-file url)))
      (if (file-exists-p file)
          (progn
            ;; A used file is a recent one, so it is deleted last.
            (ignore-errors (set-file-times file))
            (run-at-time 0 nil then file))
        (beeper-api-request
         'get "/v1/assets/serve" :query `((url . ,url))
         :as `(file ,file) :timeout 600
         :then (lambda (_)
                 (unless beeper-api--asset-prune-timer
                   (setq beeper-api--asset-prune-timer
                         (run-with-idle-timer
                          5 nil #'beeper-api--asset-cache-prune)))
                 (funcall then file))
         :else else)))))

;;;; WebSocket

(defvar beeper-api--ws nil
  "The open `websocket', or nil.")

(defun beeper-api--ws-url ()
  "Return the WebSocket URL of the server of `beeper-api-base-url'."
  (let ((base (beeper-api-base-url)))
    (concat (replace-regexp-in-string "\\`http" "ws" base) "/v1/ws")))

(defun beeper-api-ws-event (json)
  "Turn a WebSocket message JSON into an event plist.
Keys: :type (string), :seq, :chat-id, :ids, :messages (list of
`beeper-msg' for message.upserted), :app-state (raw), :participant-id,
:typing, :duration-ms, :code, :message, :raw."
  (let-alist json
    (list :type .type :seq .seq :chat-id .chatID :ids .ids
          :messages (and (equal .type "message.upserted")
                         (mapcar #'beeper-api-msg .entries))
          :app-state .appState :participant-id .participantID
          :typing (eq .typing t) :duration-ms .durationMs
          :code .code :message .message :raw json)))

(cl-defun beeper-api-ws-open (&key on-event on-open on-close on-refused)
  "Open the WebSocket and subscribe to every chat and to app state.
ON-EVENT receives each event plist (see `beeper-api-ws-event').
ON-OPEN, ON-CLOSE and ON-REFUSED take no arguments.  ON-REFUSED runs,
after ON-CLOSE, when the server refuses the access token.  Return the
websocket."
  (beeper-api-ws-close)
  (let ((token (beeper-api--token)))
    (setq beeper-api--ws
          (websocket-open
           (beeper-api--ws-url)
           :custom-header-alist (and token
                                     `(("Authorization" . ,(concat "Bearer " token))))
           :on-open
           (lambda (ws)
             ;; websocket.el calls this even after a refused handshake.
             (when (websocket-openp ws)
               (websocket-send-text
                ws (json-serialize '((type . "subscriptions.set")
                                     (chatIDs . ["*"])
                                     (app . ((state . t))))))
               (when on-open (funcall on-open))))
           :on-message
           (lambda (_ws frame)
             (let ((json (ignore-errors
                           (json-parse-string (websocket-frame-text frame)
                                              :object-type 'alist
                                              :array-type 'list
                                              :null-object nil
                                              :false-object nil))))
               (when (and json on-event)
                 (funcall on-event (beeper-api-ws-event json)))))
           :on-close
           (lambda (ws)
             (when (eq ws beeper-api--ws)
               (setq beeper-api--ws nil)
               (when on-close (funcall on-close))))
           :on-error
           (lambda (_ws type err)
             (if (and on-refused
                      (equal err '(websocket-received-error-http-response 401)))
                 (funcall on-refused)
               (message "Beeper: WebSocket %s: %S" type err)))))))

(defun beeper-api-ws-close ()
  "Close the WebSocket if it is open."
  (when beeper-api--ws
    (let ((ws beeper-api--ws))
      (setq beeper-api--ws nil)
      (ignore-errors (websocket-close ws)))))

(defun beeper-api-ws-open-p ()
  "Return non-nil if the WebSocket is open."
  (and beeper-api--ws (websocket-openp beeper-api--ws)))

;;;; Server process

(defvar beeper-api--server-process nil
  "The server process started by Emacs, or nil.")

(defvar beeper-api--installations-file "~/.beeper/installations.json"
  "The Beeper CLI's record of what it installed.")

(defun beeper-api--server-binary ()
  "Return the Beeper Server executable the Beeper CLI installed, or nil.
The CLI records its path in `beeper-api--installations-file'; without
a record, it is where the CLI puts it by default."
  (let* ((file (expand-file-name beeper-api--installations-file))
         (recorded (and (file-readable-p file)
                        (ignore-errors
                          (with-temp-buffer
                            (insert-file-contents file)
                            (let-alist (json-parse-buffer
                                        :object-type 'alist
                                        :null-object nil :false-object nil)
                              .server.path))))))
    (seq-find #'file-executable-p
              (mapcar #'expand-file-name
                      (delq nil (list recorded
                                      "~/.beeper/bin/beeper-server"))))))

(defun beeper-api-server-command ()
  "Return the command to start the server of `beeper-api-base-url', or nil."
  (let* ((profile (beeper-api-connection-plist (beeper-api--current)))
         (spec (if (plist-member profile :server-command)
                   (plist-get profile :server-command)
                 'auto)))
    (cond ((not (beeper-api-local-p)) nil)
          ((null spec) nil)
          ((listp spec) spec)
          ((eq spec 'auto)
           (let ((target (beeper-api--target profile))
                 (binary (beeper-api--server-binary)))
             (when (and target binary)
               (let-alist target
                 (delq nil
                       (list binary
                             (format "--host=%s"
                                     (url-host (url-generic-parse-url
                                                (beeper-api-base-url))))
                             (and .port (format "--port=%s" .port))
                             (and .dataDir (format "--data-dir=%s"
                                                   (expand-file-name .dataDir)))
                             (and .serverEnv (format "--server-env=%s"
                                                     .serverEnv)))))))))))

(defun beeper-api-server-start ()
  "Start the local server as a child of Emacs.
Return the process, or nil if there is no command."
  (when-let* ((command (beeper-api-server-command)))
    (setq beeper-api--server-process
          (make-process :name "beeper-server"
                        :buffer (get-buffer-create " *beeper-server*")
                        :command command
                        :noquery t
                        :connection-type 'pipe))))

(defun beeper-api-server-running-p ()
  "Return non-nil if Emacs started a server that is still running."
  (process-live-p beeper-api--server-process))

(defun beeper-api-server-stop ()
  "Stop the server Emacs started, if any."
  (when (process-live-p beeper-api--server-process)
    (interrupt-process beeper-api--server-process))
  (setq beeper-api--server-process nil))

;;;; Accounts and setup

;; These return the server's records as raw alists: bridges, login
;; flows, bridge logins, login sessions (loginSessionID, bridgeID,
;; status, currentStep, account, login, error), the app setup state
;; (state, matrix, e2ee, verification) and verifications (id, state,
;; methods, availableActions, sas, qr, error).

(defun beeper-api--bridge-path (bridge-id &rest segments)
  "Return the path of BRIDGE-ID's route made of SEGMENTS, each escaped."
  (mapconcat #'identity
             (cons (concat "/v1/bridges/" (beeper-api-segment bridge-id))
                   (mapcar #'beeper-api-segment segments))
             "/"))

(defun beeper-api--items (then)
  "Return a callback calling THEN with the items of a list response."
  (beeper-api--wrap then (lambda (j) (alist-get 'items j))))

(cl-defun beeper-api-bridges (&key then else)
  "Fetch the bridges that can add or reconnect accounts.
THEN receives the list of bridge alists (id, displayName, provider,
status, statusText, supportsMultipleAccounts, accounts...).
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get "/v1/bridges"
                      :then (beeper-api--items then) :else else))

(cl-defun beeper-api-login-flows (bridge-id &key then else)
  "Fetch BRIDGE-ID's login flows; THEN receives a list of alists.
Each has id, and name and description when the bridge gives them.
For a local bridge the server starts the bridge to answer.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get (beeper-api--bridge-path bridge-id "login-flows")
                      :then (beeper-api--items then) :else else))

(cl-defun beeper-api-bridge-logins (bridge-id &key then else)
  "Fetch BRIDGE-ID's logins; THEN receives a list of login alists.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get (beeper-api--bridge-path bridge-id "logins")
                      :then (beeper-api--items then) :else else))

(cl-defun beeper-api-bridge-login (bridge-id login-id &key then else)
  "Fetch login LOGIN-ID of BRIDGE-ID; THEN receives the login alist.
Its removeScopes lists what `beeper-api-remove-bridge-login' accepts.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get (beeper-api--bridge-path bridge-id "logins" login-id)
                      :then then :else else))

(cl-defun beeper-api-remove-bridge-login (bridge-id login-id scope &key then else)
  "Remove login LOGIN-ID of BRIDGE-ID.
SCOPE is \"current-device\" or \"all-devices\", one of the login's
removeScopes.  THEN receives the response alist.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--bridge-path bridge-id "logins" login-id
                                                     "remove")
                      :body `((scope . ,scope)) :then then :else else))

(cl-defun beeper-api-create-login-session (bridge-id &key flow-id login-id
                                                     then else)
  "Start logging in to BRIDGE-ID with FLOW-ID, or the bridge's first flow.
LOGIN-ID names an existing login to reconnect.  THEN receives the
login session alist.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post (beeper-api--bridge-path bridge-id "login-sessions")
                      :body (or `(,@(and flow-id `((flowID . ,flow-id)))
                                  ,@(and login-id `((loginID . ,login-id))))
                                (make-hash-table))
                      :then then :else else))

(cl-defun beeper-api-login-session (bridge-id session-id &key then else)
  "Fetch login session SESSION-ID of BRIDGE-ID; THEN receives its alist.
The server only remembers the session as the last create or submit
left it.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get (beeper-api--bridge-path bridge-id "login-sessions"
                                                    session-id)
                      :then then :else else))

(cl-defun beeper-api-submit-login-step (bridge-id session-id step-id type
                                                  &key fields timeout then else)
  "Answer step STEP-ID of login session SESSION-ID on BRIDGE-ID.
TYPE is the step's type: \"user_input\", \"cookies\" or
\"display_and_wait\".  FIELDS is an alist of field ID strings to
values.  A display_and_wait step is answered with no fields and the
server holds the request until the bridge moves on (the code was
scanned, or a fresh code replaces it), so TIMEOUT should be long.
THEN receives the session alist with its next step.
ELSE is as for `beeper-api-request'."
  (beeper-api-request
   'post (beeper-api--bridge-path bridge-id "login-sessions" session-id
                                  "steps" step-id)
   :body `((type . ,type)
           ,@(unless (equal type "display_and_wait")
               (let ((table (make-hash-table :test #'equal)))
                 (pcase-dolist (`(,id . ,value) fields)
                   (puthash id value table))
                 `((fields . ,table)))))
   :timeout timeout :then then :else else))

(cl-defun beeper-api-cancel-login-session (bridge-id session-id &key then else)
  "Cancel login session SESSION-ID of BRIDGE-ID.
THEN and ELSE are as for `beeper-api-request'."
  (beeper-api-request 'delete (beeper-api--bridge-path bridge-id "login-sessions"
                                                       session-id)
                      :then then :else else))

(cl-defun beeper-api-setup-state (&key then else)
  "Fetch the app's sign-in and encryption setup state.
THEN receives the state alist, whose state is one of \"needs-login\",
\"initializing\", \"needs-cross-signing-setup\",
\"needs-verification\", \"needs-secrets\", \"needs-first-sync\" and
\"ready\".
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get "/v1/app/setup" :then then :else else))

(cl-defun beeper-api-setup-start (&key then else)
  "Start signing in to Beeper.
THEN receives an alist with setupRequestID and signInMethods.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/start" :body (make-hash-table)
                      :then then :else else))

(cl-defun beeper-api-setup-email (request-id email &key then else)
  "Have a sign-in code for REQUEST-ID sent to EMAIL.
THEN receives nil.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/email"
                      :body `((setupRequestID . ,request-id) (email . ,email))
                      :then then :else else))

(cl-defun beeper-api-setup-response (request-id code &key then else)
  "Sign in with the emailed CODE for REQUEST-ID.
THEN receives either an alist with matrix and session (signed in) or
one with registrationRequired, leadToken, usernameSuggestions and copy
\(no account for this email yet).  A wrong code is a 401.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/response"
                      :body `((setupRequestID . ,request-id) (response . ,code))
                      :then then :else else))

(cl-defun beeper-api-setup-register (request-id lead-token username
                                                &key then else)
  "Create a Beeper account called USERNAME, accepting Beeper's terms.
REQUEST-ID and LEAD-TOKEN come from `beeper-api-setup-response'.
THEN receives an alist with matrix and session.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/register"
                      :body `((setupRequestID . ,request-id)
                              (leadToken . ,lead-token) (username . ,username)
                              (acceptTerms . t))
                      :then then :else else))

(cl-defun beeper-api-setup-recovery-key (key &key then else)
  "Unlock encrypted messages with the recovery KEY.
THEN receives an alist with session.  A wrong key is a 400 with code
invalid_recovery_code.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/verification/recovery-key"
                      :body `((recoveryKey . ,key)) :then then :else else))

(cl-defun beeper-api-setup-recovery-key-reset (&key existing-key then else)
  "Create a new recovery key, replacing EXISTING-KEY if given.
THEN receives an alist with recoveryKey, which takes effect only once
confirmed with `beeper-api-setup-recovery-key-confirm', and session.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/verification/recovery-key/reset"
                      :body (if existing-key `((existingRecoveryKey . ,existing-key))
                              (make-hash-table))
                      :then then :else else))

(cl-defun beeper-api-setup-recovery-key-confirm (key &key then else)
  "Confirm the new recovery KEY.  THEN receives an alist with session.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post
                      "/v1/app/setup/verification/recovery-key/reset/confirm"
                      :body `((recoveryKey . ,key)) :then then :else else))

(cl-defun beeper-api-setup-verifications (&key then else)
  "Fetch the device verifications in progress.
THEN receives a list of verification alists (at most one).
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get "/v1/app/setup/verifications"
                      :then (beeper-api--items then) :else else))

(cl-defun beeper-api-setup-verify (&key (purpose "device") user-id then else)
  "Ask another device of USER-ID, default the user, to verify this one.
PURPOSE is \"device\" or \"login\".  THEN receives an alist with
verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/verifications"
                      :body `((purpose . ,purpose)
                              ,@(and user-id `((userID . ,user-id))))
                      :then then :else else))

(defun beeper-api--verification-path (id &optional action)
  "Return the path of verification ID, or of its ACTION route."
  (concat "/v1/app/setup/verifications/" (beeper-api-segment id)
          (if action (concat "/" action) "")))

(cl-defun beeper-api-setup-verification (id &key then else)
  "Fetch verification ID.
THEN receives an alist with verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'get (beeper-api--verification-path id)
                      :then then :else else))

(defun beeper-api--verification-action (id action body then else)
  "POST BODY to ACTION of verification ID, calling THEN or ELSE."
  (beeper-api-request 'post (beeper-api--verification-path id action)
                      :body (or body (make-hash-table)) :then then :else else))

(cl-defun beeper-api-setup-verification-accept (id &key then else)
  "Accept the incoming verification ID.
THEN receives an alist with verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api--verification-action id "accept" nil then else))

(cl-defun beeper-api-setup-verification-cancel (id &key code reason then else)
  "Cancel verification ID, telling the other device CODE and REASON.
THEN receives an alist with verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api--verification-action
   id "cancel" `(,@(and code `((code . ,code)))
                 ,@(and reason `((reason . ,reason))))
   then else))

(cl-defun beeper-api-setup-sas-start (id &key then else)
  "Start comparing emoji in verification ID.
THEN receives an alist with verification and session; the emoji
arrive later, in the verification's sas.
ELSE is as for `beeper-api-request'."
  (beeper-api--verification-action id "sas/start" nil then else))

(cl-defun beeper-api-setup-sas-confirm (id &key then else)
  "Confirm that the emoji of verification ID match.
THEN receives an alist with verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api--verification-action id "sas/confirm" nil then else))

(cl-defun beeper-api-setup-qr-scan (data &key then else)
  "Hand over DATA, a verification QR code scanned from another device.
THEN receives an alist with verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api-request 'post "/v1/app/setup/verifications/qr/scan"
                      :body `((data . ,data)) :then then :else else))

(cl-defun beeper-api-setup-qr-confirm-scanned (id &key then else)
  "Confirm that the other device scanned the QR code of verification ID.
THEN receives an alist with verification and session.
ELSE is as for `beeper-api-request'."
  (beeper-api--verification-action id "qr/confirm-scanned" nil then else))

(provide 'beeper-api)

;;; beeper-api.el ends here
