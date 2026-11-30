# beeper.el

beeper.el brings your WhatsApp, Signal, Telegram, Instagram and other
chats into Emacs, all in one place. [Beeper](https://www.beeper.com)
connects those networks, and beeper.el shows the result as ordinary
Emacs buffers. You can read and reply from the keyboard, merge one
person's chats from different networks into a single conversation,
search across every network at once, link to a chat or a message from
[Org](https://orgmode.org), and write your own rules for which messages
notify you.

It works with a Beeper Server or
[Beeper Desktop](https://www.beeper.com/download) that has its
[API](https://developers.beeper.com/desktop-api) turned on. Its
interface owes a lot to [telega.el](https://github.com/zevlg/telega.el),
which set the bar for chatting in Emacs.

## Installation

beeper.el needs Emacs 29.1 or newer, built with libxml2; the author
uses it on Emacs 30. Install it with `use-package`; its dependencies
come from GNU ELPA and NonGNU ELPA, which Emacs uses by default.

```elisp
(use-package beeper
  :vc (:url "https://github.com/OSadovy/beeper.el" :rev :newest)
  :config
  (beeper-mode-line-mode 1)        ; unread counts in the mode line
  (beeper-notifications-mode 1))   ; desktop notifications
```

On Emacs 29:

```elisp
(unless (package-installed-p 'transient '(0 7))
  (let ((package-install-upgrade-built-in t))
    (package-install 'transient)))
(unless (package-installed-p 'beeper)
  (package-vc-install "https://github.com/OSadovy/beeper.el"))
(use-package beeper
  :config
  (beeper-mode-line-mode 1)
  (beeper-notifications-mode 1))
```

## Connecting to Beeper

beeper.el needs a Beeper Server or Beeper Desktop to talk to.

### Beeper Server (recommended)

Beeper Server runs Beeper without a window. Setting it up takes three
steps.

1. Install the [Beeper CLI](https://github.com/beeper/cli), then
   install and start the server:

   ```sh
   beeper setup --server --install
   ```

   This also writes `~/.beeper/targets/server.json`, which is where
   beeper.el looks for the server.

2. Patch the server. This step is optional but recommended. The patch
   adds what the server's API leaves out, such as message requests,
   typing indicators, polls, drafts and editing merged chats
   ([full list](#the-server-patch)). The patch works on files the
   server unpacks when it first starts, which is why it comes after
   step 1:

   ```sh
   ~/.emacs.d/elpa/beeper/server-patch/apply.sh
   beeper targets restart -t server -y
   ```

3. [Sign in](#signing-in) from Emacs.

Later, if the server isn't running when you open Beeper, beeper.el
starts it as an Emacs subprocess, and `M-x beeper-kill` stops it.

### Beeper Desktop

If you already use Beeper Desktop, beeper.el can connect to it. Turn
on its API in Settings → Integrations, and create a token with the `+`
next to "Approved connections"
([Beeper's instructions](https://developers.beeper.com/desktop-api/auth)).
Put the token in `~/.authinfo.gpg`:

```
machine localhost port 23373 password YOUR-TOKEN
```

and tell beeper.el where Desktop is:

```elisp
(setq beeper-profiles
      '(("desktop" :url "http://localhost:23373" :token auth-source))
      beeper-profile "desktop")
```

This should work, but the author uses Beeper Server and has not tested
it with Desktop. The server patch is for Beeper Server only.

## Signing in

A new Beeper Server has to be signed in to your Beeper account. `M-x
beeper` tells you when it is not, and `M-x beeper-setup` signs it in.
It asks for your email address and the
code Beeper sends you. If there is no Beeper account for that address
yet, it creates one, asking you to choose a username. To read your
encrypted messages it then asks for your recovery key, or lets you
verify this device from another one where you are signed in.

## Adding chat networks

`M-x beeper-accounts` lists your network accounts and their state.
Press `+` to add one: choose the network and follow its steps. You
might type a phone number, scan a QR code with your phone, or enter a
pairing code. beeper.el can't yet add networks that sign in with
website cookies, such as Discord; add them with `beeper accounts add`
from the [Beeper CLI](https://github.com/beeper/cli).

| Key | In `*Beeper accounts*` |
|-----|------------------------|
| `+` | Add an account |
| `l` | Log in again |
| `D` | Remove an account |
| `g` | Refresh |

## Using it

`M-x beeper` opens the chat list. A row of buttons at the top chooses
the account and the view (Inbox, Unread, Low priority, Archive,
Requests, your labels). An account in trouble says so on its button.
In each buffer, `?` lists every command.

| Key | In the chat list |
|-----|------------------|
| `RET` | Open the chat |
| `n`, `p` | Next, previous chat |
| `M-g u` | Next unread chat |
| `a`, `v` | Choose the account, the view |
| `j` | Go to a chat by name |
| `N` | Start a new chat |
| `s` | Search chats, members and messages |
| `S` | Search messages by sender, date, media… |
| `i` | Chat info |
| `P`, `M`, `A`, `L` | Pin, mute, archive, low priority |
| `r` | Mark read or unread |

A chat buffer has the history above and the input below. The
single-letter keys work on the message at point.

| Key | In a chat |
|-----|-----------|
| `RET` | Send |
| `S-RET`, `C-j` | New line |
| `r`, `e`, `d` | Reply, edit, delete |
| `!` | React |
| `f` | Forward |
| `o` | Everything you can do with the message |
| `C-c C-a` | Attach a file |
| `C-c C-v` | Attach the copied files or image |
| `M-g u`, `M-g @` | First unread message, next mention |
| `M-g d` | Go to a date (`mar 5`, `-2w`) |
| `M-g <`, `M-g >` | First, newest message |
| `C-c C-i` | Chat info |
| `?`, `C-c ?` | All commands |

Merged chats show once in the chat list, as `«Name»`, and open as one
conversation. A line above the input shows which network your next
message goes through, and `C-c C-o` picks another. To merge chats,
choose "Merge with…" in a chat's info.

`org-store-link` in a chat stores a link to the chat, or to the
message at point.

## Options

`M-x customize-group RET beeper` shows them all; each one's docstring
says more.

Connecting:

| Option | |
|--------|-|
| `beeper-profiles` | Servers to connect to: target file, URL, token, and whether to start one |
| `beeper-profile` | Which of `beeper-profiles` to use |
| `beeper-api-timeout` | Seconds before a request to the server is abandoned |
| `beeper-api-asset-cache-directory` | Where files from a server on another machine are kept |
| `beeper-api-asset-cache-limit` | Largest total size of those files |

The chat list and search:

| Option | |
|--------|-|
| `beeper-root-views` | The views in the views row, in order |
| `beeper-root-requests-in-inbox` | Show message requests in the Inbox too |
| `beeper-root-account-names` | Your own names for the account buttons |
| `beeper-root-line-format` | The fields of a chat line, in order |
| `beeper-root-title-width` | Width of a chat line's title |
| `beeper-root-brackets` | Brackets around a chat's title, by kind of chat |
| `beeper-root-markers` | Strings in a chat line's markers field |
| `beeper-root-show-avatars` | Show avatars in the chat list |
| `beeper-root-fill-column` | Width of the chat list and search results |
| `beeper-root-auto-fill-mode` | Fit them to their windows' width instead |

Chats:

| Option | |
|--------|-|
| `beeper-chat-open-position` | Open a chat at its first unread message, or at the end |
| `beeper-chat-auto-mark-read` | Mark a chat read as you read it |
| `beeper-chat-jump-max-pages` | Most pages loaded to reach an old message in a merged chat |
| `beeper-chat-fill-column` | Width of a chat |
| `beeper-chat-auto-fill-mode` | Fit a chat to its window's width instead |
| `beeper-chat-show-avatars` | Show senders' avatars |
| `beeper-chat-show-images` | Show pictures, stickers and video stills |
| `beeper-chat-show-membership` | Show people joining and leaving |
| `beeper-info-disappearing-timers` | Timers offered for disappearing messages |

Messages:

| Option | |
|--------|-|
| `beeper-msg-favorite-reactions` | Reactions offered first |
| `beeper-msg-status-symbols` | How your messages' send status shows |
| `beeper-msg-edited-symbol` | What marks an edited message |
| `beeper-msg-mention-mark` | What marks an unread message that mentions you |
| `beeper-msg-body-indent` | Width of the margin left of each message |
| `beeper-html-quote-prefix` | What starts each line of a quote |
| `beeper-html-use-colors` | Show the colors senders set |
| `beeper-image-max-size` | Largest size of a picture in a chat |
| `beeper-image-sticker-size` | Largest size of a sticker |
| `beeper-image-auto-download-limit` | Largest picture fetched without asking |
| `beeper-open-file-function` | How a downloaded attachment is opened |
| `beeper-msg-copy-attachment-function` | How an attachment is copied ("Copy" in `o`) |

Typing:

| Option | |
|--------|-|
| `beeper-input-prompt` | The prompt before your message |
| `beeper-input-save-draft` | Keep unsent text as the chat's draft |
| `beeper-sync-drafts` | Share drafts with your other devices (needs the patch) |
| `beeper-input-send-typing` | Tell the chat while you type (needs the patch) |

Networks and notifications:

| Option | |
|--------|-|
| `beeper-network-colorize` | Show network names in the network's color |
| `beeper-network-badges` | Mark networks with a lettered badge |
| `beeper-network-brands` | Each network's letter and color |
| `beeper-notify-important-function` | Your rule for which messages matter |
| `beeper-notify-archived` | Count messages in archived chats as important |
| `beeper-notify-requests` | Count messages in message requests as important |
| `beeper-notify-predicate` | When a notification appears |
| `beeper-mode-line-function` | What `beeper-mode-line-mode` shows |

## Extending it

beeper.el runs hooks as chats and messages arrive, as you open a chat,
and when an action succeeds or fails, and it has functions that tell
what is at point. Each one's docstring says what it gets. To list the
hooks:

```
M-x apropos-variable RET ^beeper-.*-\(hook\|functions\)$ RET
```

Some examples. Hear from a busy group only when someone mentions you:

```elisp
(setq beeper-notify-important-function
      (lambda (msg chat)
        (if (equal (beeper-chat-title chat) "Neighbours")
            (beeper-notify-mentions-me-p msg chat)
          (beeper-notify-default-important-p msg chat))))
```

Send notifications through [alert](https://github.com/jwiegley/alert)
instead of `beeper-notifications-mode`:

```elisp
(add-hook 'beeper-notify-functions
          (lambda (msg chat)
            (alert (beeper-html-preview (beeper-msg-text msg))
                   :title (beeper-chat-title chat)
                   :category 'beeper)))
```

Track chats with new messages in the mode line with
[tracking](https://github.com/emacs-circe/circe) from Circe:

```elisp
(add-hook 'beeper-notify-functions
          (lambda (_msg chat)
            (when-let* ((buf (beeper-store-chat-buffer (beeper-chat-id chat))))
              (tracking-add-buffer buf))))
```

## The server patch

Beeper Server's API leaves out some of what the server knows and can
do. `server-patch/` holds a patch for Beeper Server 4.3.352 that adds
it. The patch is part of beeper.el, not something Beeper makes or
knows about, so if it causes trouble, report it here rather than to
Beeper. The author hopes Beeper's API catches up one day and the patch
is no longer needed.

beeper.el degrades gracefully without the patch; this is what changes:

| | Without the patch | With it |
|-|-------------------|---------|
| Message requests: list, accept, decline | no | yes |
| Block someone, report spam | no | yes |
| Delete or leave a chat | no | yes |
| Vote in polls | no | yes |
| Typing indicators | no | yes |
| Drafts kept, and shared with your other devices | no | yes |
| Copy a link to a message | no | yes |
| Names of members who have left | no | yes |
| Length of new voice messages and videos | no | yes |
| Merged chats: open, send, merge, unmerge | yes | yes |
| Merged chats: rename, edit members, set the default | no | yes |
| A merged chat changed on another device | after reconnecting | at once |
| An account disconnecting | within 15 s to 3 min | within seconds |

After updating beeper.el or the server, run
[step 2](#beeper-server-recommended) again; if Emacs started the
server, restart it with `M-x beeper-kill` and `M-x beeper` instead.
`server-patch/revert.sh`
undoes the patch, and `server-patch/README.md` describes what it
changes.

## Development

To try beeper.el from a checkout, in a separate `emacs -Q`:

```sh
make deps        # installs plz, websocket, qrencode and package-lint into .deps/
scripts/try.sh
```

`make all` byte-compiles with warnings as errors and runs checkdoc,
package-lint and the ERT suite. The tests run against a fake server in
`test/beeper-fake.el`; none needs a real Beeper account. `make test`
runs them in one Emacs, showing each result as it comes; `make check`
runs each test file in an Emacs of its own, `JOBS` at a time (one per
processor unless set), and sums up the logs it leaves in `test/`.

`make gui-test` runs graphical tests on a hidden X display; see
`test/gui/README.md`.

`make harness-smoke` runs beeper.el against the real Beeper Server,
installed and patched, on the fake server's data, offline and apart
from your own server and data; `make harness-diff` compares what the
fake and that server serve for the same data. See
`scripts/harness/README.md`. Neither is part of `make all` or `make
check`.

## Licence

GPL-3.0-or-later.
