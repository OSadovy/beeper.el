#!/usr/bin/env python3
"""Fail if any given file contains data from the live Beeper account.

Usage: python3 -I scripts/leak-check.py FILE_OR_DIR...

Reads the API token from ~/.beeper/targets/server.json, fetches the
accounts, every chat page and the newest message page of up to 60 chats
from the local Beeper Server with GET requests only, and builds the set of
sensitive strings in memory. Nothing is written to disk, and no sensitive
string is ever printed: a hit is reported as its first two characters and
its length.

Exit status: 0 when every file is clean, 1 when something was found, 2
when the server could not be read (a check that did not run is a failure).
"""

import argparse
import base64
import html
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_BASE_URL = 'http://127.0.0.1:23374'
TARGET_FILE = os.path.expanduser('~/.beeper/targets/server.json')
MESSAGE_CHATS = 60
CHAT_PAGE_LIMIT = 200

MIN_ID_LENGTH = 6
MIN_NAME_LENGTH = 4
MIN_TEXT_LENGTH = 12
RUN_WORDS = 6

# Values that occur in real responses but say nothing about anyone:
# network and bridge names, server names, enum values, MIME types and
# generic Discord channel names.  Compared in lower case.
ALLOWED = {
    # networks and bridges
    'beeper', 'beeper (matrix)', 'matrix', 'hungryserv', 'whatsapp',
    'signal', 'viber', 'discord', 'discordgo', 'telegram', 'instagram',
    'instagramgo', 'facebook', 'facebookgo', 'facebook/messenger',
    'messenger', 'imessage', 'imessagego', 'imessagecloud', 'linkedin',
    'slack', 'slackgo', 'google chat', 'googlechat', 'google messages',
    'gmessages', 'google voice', 'gvoice', 'twitter', 'twitter/x',
    'bluesky', 'local-viber', 'local-whatsapp', 'local-signal',
    'local-telegram', 'local-imessage',
    # servers and URL prefixes
    'beeper.com', 'beeper.local', 'local.beeper.com', 'localhost',
    'local-viber.localhost', 'local-whatsapp.localhost', 'mxc://',
    'localmxc://', 'file://', 'http://', 'https://',
    # enum values
    'connected', 'connecting', 'backfilling', 'connection_required',
    'reconnect_required', 'attention_required', 'disconnected',
    'disabled', 'cloud', 'local', 'self-hosted', 'single', 'group',
    'text', 'notice', 'image', 'video', 'voice', 'audio', 'file',
    'sticker', 'location', 'reaction', 'poll', 'unknown', 'img',
    'success', 'pending', 'fail_retriable', 'fail_permanent', 'ready',
    'none', 'true', 'false', 'null', 'everyone', 'room',
    # MIME types
    'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/svg+xml',
    'video/mp4', 'video/webm', 'audio/ogg', 'audio/mpeg', 'audio/mp4',
    'application/pdf', 'text/plain', 'text/vcard',
    # generic channel names
    'general', 'random', 'announcements', 'welcome', 'rules',
    'off-topic', 'introductions',
}


def fail(message):
    print(f'leak-check: {message}', file=sys.stderr)
    sys.exit(2)


def read_token():
    try:
        with open(TARGET_FILE, encoding='utf-8') as f:
            return json.load(f)['auth']['accessToken']
    except (OSError, KeyError, ValueError) as err:
        fail(f'cannot read the token from {TARGET_FILE}: {type(err).__name__}')


class Server:
    def __init__(self, base_url, token):
        self.base_url = base_url.rstrip('/')
        self._headers = {'Authorization': 'Bearer ' + token,
                         'Accept': 'application/json'}

    def get(self, path, **query):
        url = self.base_url + path
        if query:
            url += '?' + urllib.parse.urlencode(query)
        request = urllib.request.Request(url, headers=self._headers,
                                         method='GET')
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return json.load(response)
        except urllib.error.HTTPError as err:
            fail(f'GET {path} answered {err.code}')
        except (urllib.error.URLError, OSError, ValueError) as err:
            fail(f'GET {path} failed: {type(err).__name__}')


class Sensitive:
    """The sensitive strings, by kind."""

    def __init__(self):
        self.ids = set()       # IDs, URLs, phones, emails: substring match
        self.names = set()     # names and titles: case-insensitive
        self.texts = set()     # message texts, as plain text
        self.phones = set()    # digits only
        self.runs = set()      # RUN_WORDS-word runs from message texts

    def add_id(self, value):
        if isinstance(value, str):
            value = value.strip()
            if len(value) >= MIN_ID_LENGTH and value.lower() not in ALLOWED:
                self.ids.add(value)

    def add_url(self, value):
        if not isinstance(value, str) or not value:
            return
        base = value.split('?', 1)[0]
        self.add_id(base)
        # The media ID alone, so a fixture that kept a real ID under an
        # invented host is still caught.
        tail = base.rstrip('/').rsplit('/', 1)[-1]
        if len(tail) >= 12:
            self.add_id(tail)

    def add_name(self, value):
        if not isinstance(value, str):
            return
        value = ' '.join(value.split())
        if value.startswith(('@', '!')) and ':' in value:
            self.add_id(value)
        elif len(value) >= MIN_NAME_LENGTH and value.lower() not in ALLOWED:
            self.names.add(value.lower())

    def add_phone(self, value):
        if not isinstance(value, str):
            return
        self.add_id(value)
        digits = re.sub(r'\D', '', value)
        if len(digits) >= 7:
            self.phones.add(digits[-9:])

    def add_text(self, value):
        if not isinstance(value, str):
            return
        plain = normalise_text(strip_html(value))
        if len(plain) >= MIN_TEXT_LENGTH:
            self.texts.add(plain)
        words = word_list(plain)
        for i in range(len(words) - RUN_WORDS + 1):
            self.runs.add(tuple(words[i:i + RUN_WORDS]))

    def add_user(self, user):
        if not isinstance(user, dict):
            return
        self.add_id(user.get('id'))
        for key in ('fullName', 'username', 'displayText'):
            self.add_name(user.get(key))
        self.add_phone(user.get('phoneNumber'))
        self.add_id(user.get('email'))
        self.add_url(user.get('imgURL'))
        display = user.get('displayText')
        if isinstance(display, str) and re.fullmatch(r'[+\d][\d \-().]{6,}',
                                                     display):
            self.add_phone(display)

    def add_message(self, message):
        if not isinstance(message, dict):
            return
        self.add_id(message.get('chatID'))
        self.add_id(message.get('accountID'))
        self.add_id(message.get('senderID'))
        self.add_name(message.get('senderName'))
        self.add_text(message.get('text'))
        for mention in message.get('mentions') or []:
            self.add_id(mention)
        seen = message.get('seen')
        if isinstance(seen, dict):
            for participant in seen:
                self.add_id(participant)
        for attachment in message.get('attachments') or []:
            self.add_url(attachment.get('id'))
            self.add_url(attachment.get('srcURL'))
            self.add_url(attachment.get('posterImg'))
            self.add_name(attachment.get('fileName'))
        for link in message.get('links') or []:
            for key in ('url', 'originalURL', 'favicon', 'img'):
                self.add_url(link.get(key))
            self.add_name(link.get('title'))
            self.add_text(link.get('summary'))
        for reaction in message.get('reactions') or []:
            self.add_id(reaction.get('participantID'))
            self.add_url(reaction.get('imgURL'))

    def add_chat(self, chat):
        self.add_id(chat.get('id'))
        self.add_id(chat.get('localChatID'))
        self.add_id(chat.get('accountID'))
        self.add_name(chat.get('title'))
        self.add_text(chat.get('description'))
        self.add_url(chat.get('imgURL'))
        for participant in (chat.get('participants') or {}).get('items', []):
            self.add_user(participant)
        for label in chat.get('labels') or []:
            self.add_id(label.get('id'))
            self.add_name(label.get('name'))
        self.add_message(chat.get('preview'))

    def add_account(self, account):
        self.add_id(account.get('accountID'))
        self.add_id(account.get('loginID'))
        self.add_user(account.get('user'))

    def size(self):
        return (len(self.ids) + len(self.names) + len(self.texts)
                + len(self.phones) + len(self.runs))


def strip_html(value):
    return html.unescape(re.sub(r'<[^>]*>', ' ', value))


def normalise_text(value):
    return ' '.join(value.split()).lower()


def word_list(value):
    return re.findall(r'\w+', value.lower())


def collect(server):
    sensitive = Sensitive()
    for account in server.get('/v1/accounts'):
        sensitive.add_account(account)

    chats = []
    page = server.get('/v1/chats', limit=CHAT_PAGE_LIMIT)
    while True:
        chats.extend(page.get('items', []))
        cursor = page.get('oldestCursor')
        if not page.get('hasMore') or not cursor:
            break
        page = server.get('/v1/chats', limit=CHAT_PAGE_LIMIT,
                          cursor=cursor, direction='before')
    for chat in chats:
        sensitive.add_chat(chat)

    for chat in chats[:MESSAGE_CHATS]:
        path = '/v1/chats/' + urllib.parse.quote(chat['id'], safe='')
        for message in server.get(path + '/messages').get('items', []):
            sensitive.add_message(message)

    return sensitive, len(chats)


def json_strings(value, out):
    if isinstance(value, dict):
        for key, item in value.items():
            out.append(key)
            json_strings(item, out)
    elif isinstance(value, list):
        for item in value:
            json_strings(item, out)
    elif isinstance(value, str):
        out.append(value)


def decoded_base64(text):
    out = []
    for token in re.findall(r'[A-Za-z0-9+/_-]{16,}={0,2}', text):
        padded = token + '=' * (-len(token) % 4)
        for decode in (base64.b64decode, base64.urlsafe_b64decode):
            try:
                raw = decode(padded)
                decoded = raw.decode('utf-8')
            except ValueError:  # also binascii.Error and decode errors
                continue
            if decoded.isprintable():
                out.append(decoded)
                break
    return out


def views(raw):
    """The forms of a file in which a sensitive string could hide."""
    parts = [raw, urllib.parse.unquote(raw)]
    try:
        strings = []
        json_strings(json.loads(raw), strings)
        parts.append('\n'.join(strings))
    except ValueError:
        pass
    parts.extend(decoded_base64(raw))
    return parts


def mask(value):
    return f'"{value[:2]}..." (length {len(value)})'


def check_file(path, sensitive):
    try:
        with open(path, 'rb') as f:
            raw = f.read().decode('utf-8', errors='replace')
    except OSError as err:
        return [f'cannot read: {type(err).__name__}']

    hits = []
    texts = views(raw)
    lowered = [t.lower() for t in texts]
    plain = [normalise_text(strip_html(t)) for t in texts]

    for value in sorted(sensitive.ids):
        low = value.lower()
        if any(value in t for t in texts) or ('@' in value and '.' in value
                                             and any(low in t for t in lowered)):
            hits.append(f'id/url/phone/email {mask(value)}')
    for value in sorted(sensitive.names):
        if any(value in t for t in lowered):
            hits.append(f'name/title {mask(value)}')
    for value in sorted(sensitive.texts):
        if any(value in t for t in plain):
            hits.append(f'message text {mask(value)}')

    digit_runs = set()
    for t in texts:
        for run in re.findall(r'\+?\d[\d \-().]{5,}\d', t):
            digit_runs.add(re.sub(r'\D', '', run))
    for digits in sorted(sensitive.phones):
        if any(digits in run for run in digit_runs):
            hits.append(f'phone number {mask(digits)}')

    words = []
    for t in plain:
        w = word_list(t)
        words.extend(tuple(w[i:i + RUN_WORDS])
                     for i in range(len(w) - RUN_WORDS + 1))
    shared = sorted(set(words) & sensitive.runs)
    for run in shared:
        hits.append(f'{RUN_WORDS}-word run from a message '
                    f'{mask(" ".join(run))}')
    return hits


def files_under(paths):
    for path in paths:
        if os.path.isdir(path):
            for root, dirs, names in os.walk(path):
                dirs.sort()
                for name in sorted(names):
                    yield os.path.join(root, name)
        elif os.path.exists(path):
            yield path
        else:
            fail(f'no such file or directory: {path}')


def main():
    parser = argparse.ArgumentParser(
        description='Fail if files contain data from the live Beeper account.')
    parser.add_argument('paths', nargs='+', metavar='FILE_OR_DIR')
    parser.add_argument('--base-url', default=DEFAULT_BASE_URL,
                        help=f'Beeper Server URL (default {DEFAULT_BASE_URL})')
    args = parser.parse_args()

    files = list(files_under(args.paths))
    server = Server(args.base_url, read_token())
    sensitive, chat_count = collect(server)
    print(f'leak-check: {sensitive.size()} sensitive strings from '
          f'{chat_count} chats; checking {len(files)} files',
          file=sys.stderr)

    dirty = 0
    for path in files:
        hits = check_file(path, sensitive)
        if hits:
            dirty += 1
            print(f'{path}:')
            for hit in hits:
                print(f'  {hit}')
    if dirty:
        print(f'leak-check: {dirty} of {len(files)} files contain real data',
              file=sys.stderr)
        return 1
    print('leak-check: clean', file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main())
