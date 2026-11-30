;;; smoke-live.el --- Read-only smoke run against a real server  -*- lexical-binding: t; -*-

;;; Commentary:

;; Usage:
;;   emacs -Q --batch -L . -l scripts/init.el -l scripts/smoke-live.el \
;;     -f beeper-smoke-run OUTDIR [CHATS]
;;
;; Connects to the default profile with every write refused at the API
;; layer and read marking off, loads all chats, opens the WebSocket,
;; renders the root buffer and up to CHATS chat buffers (default 3), and
;; writes their text to OUTDIR.  The output holds real messages: keep
;; OUTDIR outside the project and delete it afterwards.

;;; Code:

(require 'beeper)

(defvar beeper-chat-auto-mark-read)
(declare-function beeper-chat-history-state "beeper-chat")
(declare-function beeper-root-buffer "beeper-root")
(declare-function beeper-root--flush "beeper-root")
(declare-function beeper-chat-open "beeper-chat")
(declare-function beeper-chat-at-point "beeper-root")

(defvar beeper-smoke--writes nil
  "Requests that were not GET, as (METHOD PATH).")

(defconst beeper-smoke--allowed-writes '((post "/beeper-el/drafts/sync"))
  "Writes made on every connect, refused like any other.
They change a setting of the server, not a chat, so they do not fail
the run.")

(defun beeper-smoke--wait (pred seconds what)
  "Wait up to SECONDS for PRED to return non-nil, or fail naming WHAT."
  (let ((end (+ (float-time) seconds)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.05))
    (unless (funcall pred)
      (error "Timed out waiting for %s" what))))

(defun beeper-smoke--dump (buffer file)
  "Write BUFFER's text, with properties summarised, to FILE."
  (with-current-buffer buffer
    (let ((text (buffer-substring-no-properties (point-min) (point-max)))
          (header (format "%s" header-line-format)))
      (with-temp-file file
        (insert "HEADER: " header "\n" text "\n")))))

(defun beeper-smoke-run ()
  "Run the smoke test; see the Commentary."
  (let* ((outdir (expand-file-name (pop command-line-args-left)))
         (chats (string-to-number (or (pop command-line-args-left) "3")))
         (start (float-time)))
    (make-directory outdir t)
    (setq beeper-api--inhibit-writes t
          beeper-chat-auto-mark-read nil
          beeper-api-log-function
          (lambda (method path)
            (unless (or (eq method 'get)
                        (member (list method path) beeper-smoke--allowed-writes))
              (push (list method path) beeper-smoke--writes))))
    (require 'beeper-root)
    (switch-to-buffer (beeper-root-buffer))
    (beeper-store-connect)
    (beeper-smoke--wait (lambda () (eq beeper-connection-state 'ready)) 60
                        "the connection")
    (beeper-smoke--wait (lambda () (and (null beeper-store-loading)
                                        (> (length (beeper-store-chats)) 0)))
                        120 "the chat list")
    (message "Connected and loaded %d chats in %.1fs; patched: %s"
             (length (beeper-store-chats)) (- (float-time) start)
             (beeper-store-patched-p))
    (accept-process-output nil 1)
    (beeper-root--flush)
    (beeper-smoke--dump (beeper-root-buffer) (expand-file-name "root.txt" outdir))
    (when (and (> chats 0) (require 'beeper-chat nil t))
      (with-current-buffer (beeper-root-buffer)
        (goto-char (point-min))
        (let ((n 0))
          (while (and (< n chats) (not (eobp)))
            (let ((chat (beeper-chat-at-point)))
              (if (not chat)
                  (forward-line 1)
                (let ((buf (beeper-chat-open (beeper-chat-id chat))))
                  (beeper-smoke--wait
                   (lambda () (with-current-buffer buf
                                (and (> (buffer-size) 0)
                                     (not (eq (beeper-chat-history-state)
                                              'loading)))))
                   60 "a chat to load")
                  (accept-process-output nil 3)
                  (beeper-smoke--dump
                   buf (expand-file-name (format "chat-%d.txt" n) outdir))
                  (set-buffer (beeper-root-buffer))
                  (cl-incf n)
                  (forward-line 1))))))))
    (message "Writes attempted: %S" beeper-smoke--writes)
    (beeper-store-disconnect)
    (kill-emacs (if beeper-smoke--writes 1 0))))

;;; smoke-live.el ends here
