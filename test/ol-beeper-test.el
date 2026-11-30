;;; ol-beeper-test.el --- Org links to Beeper chats  -*- lexical-binding: t; -*-

;;; Commentary:

;; The `beeper:' link type against test/beeper-fake.el: escaping,
;; storing from a chat buffer, and following when connected and when
;; not.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'ol-beeper)
(require 'beeper)
(require 'beeper-chat)
(require 'beeper-root)
(require 'beeper-fake)
(require 'beeper-test-helpers)

(defconst ol-beeper-test--chat
  "!LB7mgeyINSyA8AFJhR15Cmdz0x1:ba_Kq3vT9mZpW2xLr8NfYc4HdJ7sBe.local-whatsapp.localhost"
  "The ID of a chat the fake serves.")

(defmacro ol-beeper-test--opening (&rest body)
  "Run BODY with `beeper-chat-open' only recording its arguments in `opened'."
  (declare (indent 0) (debug t))
  `(let (opened)
     (cl-letf (((symbol-function 'beeper-chat-open)
                (lambda (&rest args) (setq opened args))))
       ,@body)))

(defun ol-beeper-test--chat-id (title)
  "Return the ID of the stored chat called TITLE."
  (beeper-chat-id (cl-find title (beeper-store-listed-chats)
                           :key #'beeper-chat-title :test #'equal)))

(ert-deftest ol-beeper-test-escaping ()
  (should (equal (beeper-org-link "!a:b.c") "beeper:!a:b.c"))
  (should (equal (beeper-org-link "!a/b%c:d" "$e/f")
                 "beeper:!a%2Fb%25c:d/$e%2Ff"))
  (should (equal (beeper-org--parse "!a%2Fb%25c:d/$e%2Ff") '("!a/b%c:d" . "$e/f")))
  (should (equal (beeper-org--parse "!a:b.c") '("!a:b.c")))
  (should (equal (beeper-org--parse "!é:b/12") '("!é:b" . "12"))))

(ert-deftest ol-beeper-test-store ()
  (beeper-test-with-fake ()
    (let* ((id (ol-beeper-test--chat-id "Irene Miller"))
           (buffer (beeper-chat-open id)))
      (with-current-buffer buffer
        (beeper-test-wait (lambda () (and (null beeper-chat--loading)
                                              (> (hash-table-count
                                                  beeper-chat--nodes)
                                                 0))))
        (goto-char (point-min))
        (text-property-search-forward 'beeper-msg)
        (backward-char)
        (let* ((msg (beeper-msg-at-point))
               (stored (org-store-link nil)))
          (should (equal stored
                         (org-link-make-string
                          (beeper-org-link id (beeper-msg-id msg))
                          (concat "Irene Miller: "
                                  (beeper-html-preview (beeper-msg-text msg)))))))
        ;; In the input area there is no message: the chat is stored.
        (goto-char (point-max))
        (should (equal (org-store-link nil)
                       (org-link-make-string (beeper-org-link id)
                                             "Irene Miller")))))))

(ert-deftest ol-beeper-test-not-in-other-buffers ()
  (with-temp-buffer
    (should-not (beeper-org-store-link))))

(ert-deftest ol-beeper-test-follow-connected ()
  (beeper-test-with-fake ()
    (let ((id (ol-beeper-test--chat-id "Irene Miller")))
      (ol-beeper-test--opening
        (org-link-open-from-string
         (org-link-make-string (beeper-org-link id "4242")))
        (should (equal opened (list id "4242")))))))

(ert-deftest ol-beeper-test-follow-disconnected ()
  (beeper-test-with-fake (:connect nil)
    (should-not beeper-connection-state)
    (ol-beeper-test--opening
      (beeper-org-open (concat ol-beeper-test--chat "/12"))
      (should beeper-connection-state)
      (beeper-test-wait (lambda () opened))
      (should (equal opened (list ol-beeper-test--chat "12")))
      (should (beeper-store-chat ol-beeper-test--chat)))))

(ert-deftest ol-beeper-test-follow-unknown-chat ()
  (beeper-test-with-fake ()
    (ol-beeper-test--opening
      (beeper-org-open "!nope:beeper.local")
      (beeper-test-wait
       (lambda () (cl-some (lambda (m) (string-prefix-p "Beeper: cannot open" m))
                           beeper-test-messages)))
      (should-not opened))))

(ert-deftest ol-beeper-test-follow-not-connecting ()
  (beeper-test-with-fake (:connect nil)
    (ol-beeper-test--opening
      (let ((beeper-connection-state 'needs-login))
        (beeper-org-open ol-beeper-test--chat)
        (should (member "Not connected; link not opened" beeper-test-messages))
        (should-not (cl-some (lambda (m) (string-search "connecting" m))
                             beeper-test-messages))
        (beeper-store-put-chat
         (beeper-api-chat `((id . ,ol-beeper-test--chat) (title . "X"))))
        (beeper-test-wait-idle)
        (should-not opened)))))

(ert-deftest ol-beeper-test-follow-gives-up ()
  (beeper-test-with-fake (:connect nil)
    (let ((beeper-org--wait-seconds 0.1)
          (beeper-connection-state 'connecting))
      (ol-beeper-test--opening
        (beeper-org-open ol-beeper-test--chat)
        (beeper-test-wait-message
         "Beeper: link not opened; the connection took too long")
        (beeper-store-put-chat
         (beeper-api-chat `((id . ,ol-beeper-test--chat) (title . "X"))))
        (beeper-test-wait-idle)
        (should-not opened)))))

(provide 'ol-beeper-test)

;;; ol-beeper-test.el ends here
