;;; ol-beeper.el --- Org links to Beeper chats and messages  -*- lexical-binding: t; -*-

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

;; The `beeper:' Org link type.  A link is beeper:CHAT-ID for a chat
;; and beeper:CHAT-ID/MESSAGE-ID for a message, each ID with "%" and
;; "/" percent-escaped.  `org-store-link' in a chat buffer stores the
;; chat, or the message at point; following the link connects to Beeper
;; if needed and opens the chat at the message.
;;
;; The link type is registered once Org's link library is loaded, so
;; nothing here loads Org.  This file is small and loads on the first
;; `org-store-link'; the rest of beeper.el loads only when a link is
;; followed.

;;; Code:

(require 'cl-lib)
(require 'ol)

(defvar beeper-connection-state)
(defvar beeper-store-loading)
(declare-function beeper "beeper" ())
(declare-function beeper-chat-open "beeper-chat" (chat-id &optional message-id))
(declare-function beeper-chat-buffer-chat "beeper-chat" ())
(declare-function beeper-msg-at-point "beeper-msg" (&optional pos))
(declare-function beeper-store-chat "beeper-store" (chat-id))
(declare-function beeper-store-put-chat "beeper-store" (chat &optional own))
(declare-function beeper-store-ready-p "beeper-store" ())
(declare-function beeper-report "beeper-store" (action status text &rest props))
(declare-function beeper-api-get-chat "beeper-api" (chat-id &rest args))
(declare-function beeper-api-error-string "beeper-api" (err))
(declare-function beeper-chat-id "beeper-api" (chat))
(declare-function beeper-chat-title "beeper-api" (chat))
(declare-function beeper-msg-id "beeper-api" (msg))
(declare-function beeper-msg-chat-id "beeper-api" (msg))
(declare-function beeper-msg-text "beeper-api" (msg))
(declare-function beeper-msg-attachments "beeper-api" (msg))
(declare-function beeper-attachment-file-name "beeper-api" (attachment))
(declare-function beeper-attachment-type "beeper-api" (attachment))
(declare-function beeper-html-preview "beeper-html" (html))

(defvar beeper-org--wait-seconds 60
  "Seconds a followed link waits for the connection before giving up.")

(defconst beeper-org--preview-width 60
  "Most columns of message text in a stored link's description.")

(defun beeper-org--escape (id)
  "Percent-escape the characters of ID that would break a link path."
  (replace-regexp-in-string "[%/]" (lambda (c) (format "%%%02X" (aref c 0))) id t t))

(defun beeper-org--unescape (string)
  "Undo `beeper-org--escape' on STRING."
  (replace-regexp-in-string "%\\([0-9A-Fa-f][0-9A-Fa-f]\\)"
                            (lambda (m)
                              (string (string-to-number (substring m 1) 16)))
                            string t t))

(defun beeper-org-link (chat-id &optional message-id)
  "Return the `beeper:' link to CHAT-ID, or to MESSAGE-ID in it."
  (concat "beeper:" (beeper-org--escape chat-id)
          (and message-id (concat "/" (beeper-org--escape message-id)))))

(defun beeper-org--parse (path)
  "Return (CHAT-ID . MESSAGE-ID) for the link PATH; MESSAGE-ID may be nil."
  (let ((parts (split-string path "/")))
    (cons (beeper-org--unescape (car parts))
          (and (cadr parts) (not (string-empty-p (cadr parts)))
               (beeper-org--unescape (cadr parts))))))

(defun beeper-org--preview (msg)
  "Return a one-line preview of MSG for a link description, or nil."
  (let* ((html (beeper-msg-text msg))
         (text (and html (not (string-empty-p html)) (beeper-html-preview html)))
         (attachment (car (beeper-msg-attachments msg)))
         (text (if (and text (not (string-empty-p text)))
                   text
                 (and attachment
                      (or (beeper-attachment-file-name attachment)
                          (beeper-attachment-type attachment))))))
    (and text (truncate-string-to-width text beeper-org--preview-width
                                        nil nil "…"))))

;;;###autoload
(defun beeper-org-store-link (&optional _interactive)
  "Store a link to the chat of the current chat buffer, or its message at point.
The description is the chat's title, followed by a preview of the
message for a message link."
  (when (derived-mode-p 'beeper-chat-mode)
    (let* ((chat (beeper-chat-buffer-chat))
           (msg (beeper-msg-at-point))
           (chat-id (or (and chat (beeper-chat-id chat))
                        (and msg (beeper-msg-chat-id msg))))
           (title (if chat (beeper-chat-title chat) chat-id)))
      (when chat-id
        (let ((preview (and msg (beeper-org--preview msg))))
          (org-link-store-props
           :type "beeper"
           :link (beeper-org-link chat-id (and msg (beeper-msg-id msg)))
           :description (if preview (format "%s: %s" title preview) title)))
        t))))

(defun beeper-org--open-fetched (chat-id message-id)
  "Fetch CHAT-ID, store it and open it at MESSAGE-ID."
  (beeper-api-get-chat
   chat-id
   :then (lambda (chat)
           (beeper-store-put-chat chat)
           (beeper-chat-open chat-id message-id))
   :else (lambda (err)
           (beeper-report 'open-link 'failed
                          (format "Beeper: cannot open the linked chat: %s"
                                  (beeper-api-error-string err))
                          :error err))))

(defun beeper-org--open-when-loaded (chat-id message-id)
  "Open CHAT-ID at MESSAGE-ID once it is in the store.
If the connection becomes ready and the chat list is loaded without
it, fetch it on its own.  Give up when the connection fails, or after
`beeper-org--wait-seconds'."
  (let (chat-fn check-fn timer)
    (cl-flet ((done ()
                (cancel-timer timer)
                (remove-hook 'beeper-chat-updated-functions chat-fn)
                (remove-hook 'beeper-store-loading-hook check-fn)
                (remove-hook 'beeper-connection-state-functions check-fn)))
      (setq chat-fn (lambda (_old new)
                      (when (and new (equal (beeper-chat-id new) chat-id))
                        (done)
                        ;; Not from inside the store's hook.
                        (run-at-time 0 nil #'beeper-chat-open chat-id message-id)))
            check-fn (lambda (&rest _)
                       (cond
                        ((not (memq beeper-connection-state
                                    '(connecting reconnecting ready)))
                         (done)
                         (beeper-report 'open-link 'refused
                                        "Not connected; link not opened"))
                        ((and (beeper-store-ready-p) (null beeper-store-loading))
                         (done)
                         (if (beeper-store-chat chat-id)
                             (beeper-chat-open chat-id message-id)
                           (beeper-org--open-fetched chat-id message-id)))))
            timer (run-at-time beeper-org--wait-seconds nil
                               (lambda ()
                                 (done)
                                 (beeper-report 'open-link 'failed
                                                "Beeper: link not opened; \
the connection took too long"))))
      (add-hook 'beeper-chat-updated-functions chat-fn)
      (add-hook 'beeper-store-loading-hook check-fn)
      (add-hook 'beeper-connection-state-functions check-fn))))

;;;###autoload
(defun beeper-org-open (path &optional _arg)
  "Open the `beeper:' link PATH, connecting to Beeper first if needed."
  (require 'beeper)
  (require 'beeper-chat)
  (pcase-let ((`(,chat-id . ,message-id) (beeper-org--parse path)))
    (when (memq beeper-connection-state '(nil server-not-running unauthorized))
      (save-window-excursion (beeper)))
    (cond
     ((beeper-store-chat chat-id) (beeper-chat-open chat-id message-id))
     ((and (beeper-store-ready-p) (null beeper-store-loading))
      (beeper-org--open-fetched chat-id message-id))
     ;; Only wait for a connection that is being made, or a chat list
     ;; that is loading.
     ((memq beeper-connection-state '(connecting reconnecting ready))
      (beeper-report 'open-link 'progress
                     "Beeper: connecting to open the link...")
      (beeper-org--open-when-loaded chat-id message-id))
     (t (beeper-report 'open-link 'refused "Not connected; link not opened")))))

;; The cookie's form goes only into the autoloads file, where it
;; registers the link type whenever Org's link library loads.
;;;###autoload (with-eval-after-load 'ol (org-link-set-parameters "beeper" :follow #'beeper-org-open :store #'beeper-org-store-link))

(org-link-set-parameters "beeper"
                         :follow #'beeper-org-open
                         :store #'beeper-org-store-link)

(provide 'ol-beeper)

;;; ol-beeper.el ends here
