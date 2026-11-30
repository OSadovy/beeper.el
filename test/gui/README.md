# Graphical tests

The ERT suite runs in batch Emacs, which never redisplays: idle timers,
`window-scroll-functions`, window start and point, pixel alignment,
images and real key presses go untested there. These tests run a
graphical Emacs on a hidden X display, type into it with real key
events, ask it questions, and capture the screen from the X server.

They run locally only, not in CI.

## Requirements

- Xvfb and xdotool (`apt install xvfb xdotool`).
- `make deps`, which also installs vertico, orderless and marginalia.
- `make gui-deps`, which makes a Python virtual environment in
  `.deps/gui-venv` with Pillow (screenshots) and zxing-cpp (QR codes).

## Running

```sh
make gui-test                          # every fake scenario; screenshots in /tmp/beeper-gui
make gui-test GUI_OUT=/some/dir
test/gui/gui.sh test OUTDIR menus send # chosen scenarios
test/gui/gui.sh list                   # the scenarios
```

Each check is reported as PASS or FAIL in `OUTDIR/report.txt`, with the
screenshots and the test Emacs's `*Messages*` beside it. The exit status
is the number of failed checks.

`test` runs against the fake server of `test/beeper-fake.el`, in the
test Emacs, which starts afresh from its world file before every
scenario.

### Against a real server

```sh
test/gui/gui.sh live OUTDIR [SCENARIO...]
```

This uses the default profile's server, read-only: every write is
refused at the API layer, nothing is marked read, and no typing or
drafts are sent. The POSTs that only read, such as downloading
pictures (`beeper-api--read-only-posts`), go through. The run ends by
checking that no write was attempted. OUTDIR then holds screenshots of
real chats.

### With Beeper's test network

```sh
test/gui/gui.sh hold dummy
```

This also uses the default profile's server, which must have the
`local-dummy` network switched on (`server-patch/README.md`) and signed
in. Reads go through as usual. Writes go through only to that network's
rooms, sign-in and accounts, plus uploads and starting a chat on its
account. Every other write is refused as in `live`, and each write is
logged in `beeper-gui-dummy-writes` as allowed or refused. Real chats
share the list: leave them alone. Set `BEEPER_GUI_HOLD` to a directory of
its own per session to hold several at once. `gui.sh stop` deletes that
directory, so keep screenshots elsewhere.

### On the real server, offline

```sh
test/gui/gui.sh hold harness
BEEPER_HARNESS_WORLD=some/world.json test/gui/gui.sh hold harness
```

This starts a harness server of its own (`scripts/harness/README.md`):
the installed Beeper Server, patched, on the fake's world (or
`BEEPER_HARNESS_WORLD`), with no network and no real account behind it.
Every write is let through, as nothing it reaches is real; those the
server would send to Matrix (sending, reacting, marking read, archiving
and the like) come back as a 500, and the echo area says so. Drafts and
what else the patch keeps locally work.

The display, the test Emacs and the server all run inside the harness's
namespaces; `eval`, `keys`, `type`, `shot` and `settle` join them with
`nsenter`, so they are used as for any other session. `gui.sh stop`
ends the server too, and its data with it. The test Emacs has
`test/beeper-harness.el` loaded and pointed at the server, so `eval`
can make things arrive:

```sh
test/gui/gui.sh eval '(beeper-harness-receive "!chat-id…" "Hello")'
test/gui/gui.sh eval '(beeper-harness-typing "!chat-id…" "@someone…")'
```

It needs what `make harness-test` needs: Linux user namespaces, Node
22.13 or newer, and the patched server; `gui.sh hold harness` says what
is missing.

## A held session, to look around

```sh
test/gui/gui.sh hold fake            # or live, dummy, harness; stops by itself after 60 minutes
test/gui/gui.sh keys alt+x           # xdotool's key names
test/gui/gui.sh type beeper
test/gui/gui.sh keys Return
test/gui/gui.sh eval '(buffer-name (window-buffer (selected-window)))'
test/gui/gui.sh shot /tmp/now.png    # --qr decodes QR codes, --pixel X,Y gives a color
test/gui/gui.sh stop
```

`keys` and `type` wait until the test Emacs is idle before returning.
`eval` runs in the test Emacs, so its functions and variables are at
hand, including the measuring ones in `beeper-gui-measure.el`.

## How it works

- `gui.sh` starts Xvfb on a free display, then `emacs -Q` on it with
  `beeper-gui-profile.el` and 144 DPI. On WSL, WSLg owns
  `/tmp/.X11-unix`, so Xvfb listens on an abstract socket; the user's
  screen and Emacs are never involved.
- The profile is a typical setup: default theme, no menu or tool bar,
  no blinking cursor, a frame filling the screen, vertico, orderless and
  marginalia. It starts a server on a socket in the run's directory.
- `beeper-gui-driver.el`, in a batch Emacs, presses keys with xdotool,
  so the test Emacs's command loop handles them as a user's; it asks
  questions with `server-eval-at`, and takes screenshots with `grab.py`.
- `beeper-gui-scenarios.el` holds the scenarios.

## Writing a scenario

```elisp
(beeper-gui-scenario "name" fake
  "What it shows, in a line"
  (beeper-gui-open-chat "Design")
  (beeper-gui-key "o")
  (beeper-gui-check "o opens the message menu"
                    (beeper-gui-wait (beeper-gui-menu-p 'beeper-msg-menu) 3))
  (beeper-gui-shot "message-menu"))
```

- A scenario starts from a fresh state and sets up what it needs.
- Wait for conditions with `beeper-gui-wait`, never for a fixed time;
  `beeper-gui-settle` waits until the test Emacs is idle.
- Type text with `beeper-gui-type` (or `beeper-gui-answer` and
  `beeper-gui-type-input`, which also check what arrived), never with
  one `xdotool type`. It sends a key only once the test Emacs has
  handled the one before. A key that arrives while vertico computes
  candidates can leave a `while-no-input` quit behind, and the quit
  throws away the keys still queued (see `beeper-gui-type`).
- Forms sent with `beeper-gui-eval` must return printable values: a
  buffer or a window cannot come back, so wrap such tests in `(and ...
  t)`.
- Look at the screenshots too. Some faults have no check yet: a stale
  `.elc` loaded instead of the source shows in the echo area, and an
  empty menu section only on the screen.
