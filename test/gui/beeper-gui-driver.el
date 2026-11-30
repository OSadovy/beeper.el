;;; beeper-gui-driver.el --- Drive the test Emacs on the hidden display  -*- lexical-binding: t; -*-

;;; Commentary:

;; Runs in a batch Emacs started by test/gui/gui.sh.  Keys reach the
;; test Emacs as real X key events (xdotool, through XTEST), so its own
;; command loop handles them: idle timers, redisplay, the minibuffer and
;; transient all run as they do for a user.  Questions go to it over its
;; private server socket.  Screenshots come from the X server (grab.py),
;; not from Emacs, so they show what is on the screen.
;;
;; `beeper-gui-scenario' defines a scenario; beeper-gui-scenarios.el
;; holds them.  `beeper-gui-run' runs them, each from a fresh start, and
;; records every check as PASS or FAIL in OUTDIR/report.txt; the exit
;; status is the number of failures, at most 100.  `beeper-gui-cli'
;; answers the single commands gui.sh offers for a session it holds.

;;; Code:

(require 'server)
(require 'cl-lib)
(require 'subr-x)

(defvar beeper-gui-out nil "The output directory, or nil to keep nothing.")
(defvar beeper-gui-failures 0 "Failed checks so far.")
(defvar beeper-gui-shots 0 "Screenshots taken so far.")

(defconst beeper-gui-python (getenv "BEEPER_GUI_PYTHON")
  "The Python that runs grab.py, with Pillow and zxing-cpp.")

(defconst beeper-gui-grab
  (expand-file-name "grab.py" (file-name-directory (or load-file-name buffer-file-name)))
  "The screen grabber.")

(defvar beeper-gui-scenarios nil
  "The scenarios, in order, as (NAME MODE DOC FUNCTION).")

(defmacro beeper-gui-scenario (name mode doc &rest body)
  "Define scenario NAME, a string, for MODE `fake' or `live'.
DOC says what it shows; BODY runs it, from a fresh start."
  (declare (indent 2) (doc-string 3))
  `(beeper-gui--add-scenario ,name ',mode ,doc (lambda () ,@body)))

(defun beeper-gui--add-scenario (name mode doc fn)
  "Add or replace scenario NAME for MODE, with DOC and FN."
  (setq beeper-gui-scenarios
        (append (cl-remove-if (lambda (s) (and (equal (car s) name) (eq (nth 1 s) mode)))
                              beeper-gui-scenarios)
                (list (list name mode doc fn)))))

;;;; Talking to the test Emacs

(when (getenv "BEEPER_GUI_TMP")
  (setq server-socket-dir (expand-file-name "sock" (getenv "BEEPER_GUI_TMP"))))

(defun beeper-gui-eval (form)
  "Evaluate FORM in the test Emacs and return its value."
  (server-eval-at "beeper-gui" form))

(defun beeper-gui-eval-in-window (form)
  "Evaluate FORM in the test Emacs, in the selected window's buffer."
  (beeper-gui-eval `(with-current-buffer (window-buffer (selected-window)) ,form)))

(defun beeper-gui-xdo (&rest args)
  "Run xdotool with ARGS; return its output."
  (with-temp-buffer
    (apply #'call-process "xdotool" nil t nil args)
    (string-trim (buffer-string))))

(defun beeper-gui-focus ()
  "Give the test Emacs's frame the keyboard."
  (let ((window (car (split-string (beeper-gui-xdo "search" "--sync" "--onlyvisible"
                                                   "--class" "Emacs")
                                   "\n" t))))
    (beeper-gui-xdo "windowfocus" "--sync" window)
    window))

(defun beeper-gui-key (&rest keys)
  "Press KEYS, in xdotool's names (\"ctrl+x\", \"Return\"), one by one."
  (dolist (key keys)
    (beeper-gui-xdo "key" "--clearmodifiers" key)))

(defun beeper-gui-type (text)
  "Type TEXT, each key once the test Emacs has handled the one before.
A key that arrives while a command still runs can lose the keys after
it.  Emacs reads X input on SIGIO, and a key read inside
`while-no-input' after its last look at `quit-flag' leaves the flag
set when the form ends.  Vertico computes candidates that way after
each key, so the command loop then quits, and a quit in the
minibuffer discards the keys still queued.  A fast typist meets this
too; the tests keep clear of it."
  (beeper-gui-settle)
  (dolist (char (string-to-list text))
    (let ((events (beeper-gui-eval 'num-nonmacro-input-events))
          (end (+ (float-time) 10)))
      (beeper-gui-xdo "type" "--" (string char))
      (while (and (not (beeper-gui-eval `(and (> num-nonmacro-input-events ,events)
                                              (beeper-gui-quiet-p 0))))
                  (< (float-time) end))
        (sleep-for 0.01))))
  (beeper-gui-settle))

(defun beeper-gui-wait (form &optional seconds)
  "Wait up to SECONDS (default 10) for FORM to be non-nil in the test Emacs.
Return its value, or nil after the time."
  (let ((end (+ (float-time) (or seconds 10))) v)
    (while (and (not (setq v (ignore-errors (beeper-gui-eval form))))
                (< (float-time) end))
      (sleep-for 0.05))
    v))

(defun beeper-gui-settle ()
  "Wait until the test Emacs has handled what it was given, and redraw."
  (beeper-gui-wait '(beeper-gui-quiet-p 0.3) 10)
  (beeper-gui-eval '(progn (redisplay t) t)))

(defun beeper-gui-prompt-p ()
  "Return non-nil if the test Emacs asks something in the minibuffer."
  (beeper-gui-eval '(and (active-minibuffer-window) t)))

(defun beeper-gui-prompt-contents ()
  "Return the text typed so far into the open prompt, or nil."
  (beeper-gui-eval '(let ((window (active-minibuffer-window)))
                      (and window (with-current-buffer (window-buffer window)
                                    (minibuffer-contents-no-properties))))))

(defun beeper-gui-answer (text)
  "Answer the open prompt with TEXT, then press Return.
TEXT already in the prompt is not typed again.  Signal an error if
the prompt ends up with anything else."
  (beeper-gui-wait '(and (active-minibuffer-window) t) 10)
  (unless (equal (beeper-gui-prompt-contents) text)
    (beeper-gui-type text))
  (let ((got (beeper-gui-prompt-contents)))
    (unless (equal got text)
      (error "The prompt got %S, not %S" got text)))
  (beeper-gui-key "Return")
  (beeper-gui-settle))

(defun beeper-gui-mx (command)
  "Run COMMAND by name, as typed after Alt-x, and wait until it is done."
  (beeper-gui-key "alt+x")
  (beeper-gui-answer command))

(defun beeper-gui-major-mode ()
  "Return the major mode of the selected window's buffer."
  (beeper-gui-eval-in-window 'major-mode))

;;;; Results

(defun beeper-gui-log (format-string &rest args)
  "Write FORMAT-STRING with ARGS to standard output and the report."
  (let ((line (apply #'format format-string args)))
    (message "%s" line)
    (when beeper-gui-out
      (let ((coding-system-for-write 'utf-8))
        (write-region (concat line "\n") nil
                      (expand-file-name "report.txt" beeper-gui-out) t 'silent)))))

(defun beeper-gui-check (what ok &optional detail)
  "Record check WHAT as passed if OK, with DETAIL on failure; return OK."
  (beeper-gui-log "%s %s%s" (if ok "PASS" "FAIL") what
                  (if (and (not ok) detail) (format " (%s)" detail) ""))
  (unless ok (cl-incf beeper-gui-failures))
  ok)

(defun beeper-gui--grab (file &rest args)
  "Capture the screen to FILE after settling; return what grab.py printed.
ARGS are grab.py's options after the file."
  (beeper-gui-settle)
  (with-temp-buffer
    (apply #'call-process beeper-gui-python nil t nil "-I" beeper-gui-grab
           (getenv "DISPLAY") file args)
    (split-string (buffer-string) "\n" t)))

(defun beeper-gui--shot-file (name)
  "Return the file of the next screenshot, called NAME."
  (expand-file-name (format "%02d-%s.png" (cl-incf beeper-gui-shots) name)
                    (or beeper-gui-out temporary-file-directory)))

(defun beeper-gui-shot (name &optional qr)
  "Capture the screen as NAME; with QR, return the QR codes on it.
The codes are a list of byte strings."
  (let* ((file (beeper-gui--shot-file name))
         (out (apply #'beeper-gui--grab file (and qr '("--qr")))))
    (beeper-gui-log "shot %s" (file-name-nondirectory file))
    (unless beeper-gui-out (delete-file file))
    (mapcar #'base64-decode-string out)))

(defun beeper-gui-shot-pixel (name x y)
  "Capture the screen as NAME; return the color at screen position X, Y.
The color is a list (RED GREEN BLUE), each from 0 to 255."
  (let* ((file (beeper-gui--shot-file name))
         (out (beeper-gui--grab file "--pixel" (format "%d,%d" x y))))
    (beeper-gui-log "shot %s" (file-name-nondirectory file))
    (unless beeper-gui-out (delete-file file))
    (mapcar #'string-to-number (split-string (car out)))))

;;;; Running scenarios

(defun beeper-gui--close-prompts ()
  "Quit a prompt or a transient menu that a scenario left open."
  (dotimes (_ 3)
    (when (beeper-gui-eval '(or (and (active-minibuffer-window) t)
                                (and (bound-and-true-p transient--prefix) t)))
      (beeper-gui-key "ctrl+g")
      (beeper-gui-settle))))

(defun beeper-gui--run-one (scenario)
  "Run SCENARIO, a (NAME MODE DOC FUNCTION), from a fresh start."
  (pcase-let ((`(,name ,_mode ,doc ,fn) scenario))
    (beeper-gui-log "\n== %s: %s" name doc)
    (beeper-gui--close-prompts)
    (beeper-gui-eval '(beeper-gui-reset))
    (beeper-gui-settle)
    (condition-case err
        (funcall fn)
      (error (beeper-gui-check "the scenario ran to its end" nil
                               (error-message-string err))))
    (beeper-gui--close-prompts)
    (let ((errors (cl-remove-if (lambda (e) (string-match-p "\\`\\s-*Quit\\'" e))
                                (beeper-gui-eval '(reverse beeper-gui-errors)))))
      (beeper-gui-check "no command signalled an error" (null errors)
                        (format "%S" errors)))))

(defun beeper-gui-run ()
  "Run scenarios; arguments are MODE, OUTDIR and scenario names.
With no names, every scenario of MODE runs.  A live run ends by
checking that no write was attempted."
  (let* ((mode (intern (pop command-line-args-left)))
         (names command-line-args-left)
         (scenarios (cl-remove-if-not (lambda (s) (eq (nth 1 s) mode))
                                      beeper-gui-scenarios)))
    (setq beeper-gui-out (file-name-as-directory (expand-file-name (pop names)))
          command-line-args-left nil)
    (make-directory beeper-gui-out t)
    (when names
      (dolist (name names)
        (unless (assoc name scenarios)
          (error "No %s scenario %s; gui.sh list names them" mode name)))
      (setq scenarios (cl-remove-if-not (lambda (s) (member (car s) names)) scenarios)))
    (beeper-gui-log "Emacs window %s; frame %S" (beeper-gui-focus)
                    (beeper-gui-eval '(list (frame-pixel-width) (frame-pixel-height)
                                            (frame-char-height) (frame-parameter nil 'font))))
    (mapc #'beeper-gui--run-one scenarios)
    (when (eq mode 'live)
      (let ((writes (beeper-gui-eval 'beeper-gui-writes)))
        (beeper-gui-log "\n== No write was attempted")
        (beeper-gui-check "no write was attempted" (null writes) (format "%S" writes))))
    (let ((coding-system-for-write 'utf-8))
      (write-region (beeper-gui-eval '(with-current-buffer "*Messages*" (buffer-string)))
                    nil (expand-file-name "messages.txt" beeper-gui-out) nil 'silent))
    (beeper-gui-log "\n%d scenarios, %d failed checks" (length scenarios) beeper-gui-failures)
    (kill-emacs (min beeper-gui-failures 100))))

;;;; Single commands, for a held session

(defun beeper-gui-cli ()
  "Do one thing in a held session; the arguments say what.
The first argument is one of: list, the scenarios by mode; eval FORM,
print FORM's value in the test Emacs; keys KEY..., press keys in
xdotool's names; type TEXT; shot FILE [OPTION...], capture the screen
with grab.py's options; settle, wait until the test Emacs is idle."
  (let* ((args command-line-args-left)
         (command (pop args)))
    (setq command-line-args-left nil)
    (pcase command
      ("list"
       (pcase-dolist (`(,name ,mode ,doc ,_) beeper-gui-scenarios)
         (princ (format "%-4s %-24s %s\n" mode name doc))))
      ("eval" (prin1 (beeper-gui-eval (car (read-from-string (car args))))) (terpri))
      ("keys" (beeper-gui-focus) (apply #'beeper-gui-key args) (beeper-gui-settle))
      ("type" (beeper-gui-focus) (beeper-gui-type (car args)) (beeper-gui-settle))
      ("shot" (mapc (lambda (line) (princ line) (terpri))
                    (apply #'beeper-gui--grab (expand-file-name (car args)) (cdr args))))
      ("settle" (beeper-gui-settle))
      (_ (error "Unknown command %S; see `beeper-gui-cli'" command)))))

(provide 'beeper-gui-driver)

;;; beeper-gui-driver.el ends here
