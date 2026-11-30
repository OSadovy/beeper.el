;;; beeper.el --- Client for Beeper  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Oleksii Sadovyi

;; Author: Oleksii Sadovyi <3742880+OSadovy@users.noreply.github.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (plz "0.9") (websocket "1.15") (qrencode "1.6") (transient "0.7") (visual-fill-column "2.7"))
;; Keywords: comm
;; URL: https://github.com/OSadovy/beeper.el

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

;; An Emacs client for Beeper.  It talks to a Beeper Server or Beeper
;; Desktop over the server's HTTP API and WebSocket.

;;; Code:

(require 'beeper-api)
(require 'beeper-store)

(defgroup beeper nil
  "Client for Beeper."
  :group 'comm
  :prefix "beeper-")

(declare-function beeper-root-buffer "beeper-root")

;;;###autoload
(defun beeper ()
  "Connect to Beeper if needed and show the chat list."
  (interactive)
  (require 'beeper-root)
  ;; Other packages attach to `beeper-notify-functions' without turning
  ;; on a notification mode.
  (require 'beeper-notify)
  (if (eq beeper-connection-state 'unauthorized)
      (beeper-store-resume)
    (when (memq beeper-connection-state '(nil server-not-running))
      (beeper-store-connect)))
  (pop-to-buffer-same-window (beeper-root-buffer)))

(defun beeper-kill ()
  "Disconnect, stop a server Emacs started, and kill Beeper's buffers."
  (interactive)
  (beeper-store-kill-buffers)
  (beeper-store-disconnect)
  (beeper-api-server-stop))

(provide 'beeper)

;;; beeper.el ends here
