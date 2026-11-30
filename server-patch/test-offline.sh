#!/usr/bin/env bash
# Prove apply.sh, revert.sh and the module on a throwaway copy of the server.
#
# Usage: test-offline.sh [APP_DIR]
#
# APP_DIR (default: the newest ~/.cache/BeeperServer/*/) is only read. The
# copy, its data directory and the patch directory all live under a fresh
# directory in /tmp, removed at the end unless KEEP=1.
#
# The copy is also started on PORT (default 23399) with an empty data
# directory and a throwaway HOME, so it never sees real data and never logs
# in. Set SKIP_RUN=1 to skip that step, BEEPER_SERVER_BIN to choose the
# binary (default ~/.beeper/bin/beeper-server).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

src=$(resolve_app_dir "${1:-}")
key=$(basename "$src")
port=${PORT:-23399}
work=$(mktemp -d /tmp/beeper-el-offline.XXXXXX)
server_pid=

finish() {
  local status=$?
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill -TERM -- "-$server_pid" 2>/dev/null || kill -TERM "$server_pid" 2>/dev/null || true
  fi
  if [ "${KEEP:-0}" = 1 ]; then
    echo "kept: $work"
  else
    rm -rf "$work"
  fi
  if [ "$status" -eq 0 ]; then echo "ALL OFFLINE CHECKS PASSED"; else echo "OFFLINE CHECKS FAILED"; fi
}
trap finish EXIT

step() { printf '\n== %s\n' "$*"; }
ok() { printf 'ok: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# Snapshot of a directory tree: path, size and checksum of every file.
snapshot() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }

cd "$work"
app="$work/cache/BeeperServer/$key"
main="$app/app/build/main"
export XDG_CACHE_HOME="$work/cache"
export BEEPER_EL_PATCH_DIR="$work/patches"

step "copy $src"
mkdir -p "$work/cache/BeeperServer"
cp -a "$src" "$app"
ok "copied to $app"
# A source that is already patched is made pristine from its backups, which
# are only read.
src_backup="$PATCH_DIR/backup/$key"
while read -r f; do
  [ -n "$f" ] || continue
  b="$src_backup/${f#"$app"/}"
  [ -f "$b" ] || fail "$src is patched and has no backup at $b"
  grep -qF "$MARKER" "$b" && fail "backup $b is not pristine"
  cp -p "$b" "$f"
  ok "copy made pristine from backup: ${f#"$app"/}"
done < <(patched_chunks "$app")
cp -a "$main" "$work/pristine-main"

step "apply"
"$here/apply.sh" "$app"
mapfile -t patched < <(grep -lF "$MARKER" "$main"/*.mjs)
[ "${#patched[@]}" -eq 2 ] || fail "expected 2 patched chunks, found ${#patched[@]}"
for f in "${patched[@]}"; do
  [ "$(count_of "$MARKER" "$f")" -eq 1 ] || fail "$(basename "$f") carries the marker more than once"
  b="$BEEPER_EL_PATCH_DIR/backup/$key/app/build/main/$(basename "$f")"
  cmp "$b" "$work/pristine-main/$(basename "$f")" || fail "backup of $(basename "$f") is not pristine"
  ok "patched $(basename "$f"), backup identical to pristine"
done
cmp "$here/beeper-el.mjs" "$BEEPER_EL_PATCH_DIR/beeper-el.mjs" || fail "module not installed"
ok "module installed"
unchanged=$(diff -rq "$work/pristine-main" "$main" | grep -vF -e "${patched[0]}" -e "${patched[1]}" || true)
[ -z "$unchanged" ] || fail "unexpected changes: $unchanged"
ok "no other file changed"
grep -oF '/*beeper-el-patch:v1*/(()=>' "$main"/http-server-*.mjs >/dev/null || fail "injected line missing"

step "apply again changes nothing"
before=$( { snapshot "$app"; snapshot "$BEEPER_EL_PATCH_DIR"; } )
"$here/apply.sh" "$app"
after=$( { snapshot "$app"; snapshot "$BEEPER_EL_PATCH_DIR"; } )
[ "$before" = "$after" ] || fail "second apply changed files"
ok "second apply left every file byte-identical"

step "upgrade over a copy patched with an older module"
old_dir="$work/old"
mkdir -p "$old_dir"
cp "$here/apply.sh" "$here/lib.sh" "$old_dir/"
{ cat "$here/beeper-el.mjs"; echo "// an older module"; } >"$old_dir/beeper-el.mjs"
"$old_dir/apply.sh" "$app"
cmp -s "$old_dir/beeper-el.mjs" "$BEEPER_EL_PATCH_DIR/beeper-el.mjs" || fail "older module not installed"
bundle_before=$(snapshot "$app")
out=$("$here/apply.sh" "$app")
echo "$out"
grep -qF "module installed" <<<"$out" || fail "upgrade did not replace the module"
cmp "$here/beeper-el.mjs" "$BEEPER_EL_PATCH_DIR/beeper-el.mjs" || fail "module not upgraded"
[ "$bundle_before" = "$(snapshot "$app")" ] || fail "upgrade changed the bundle"
ok "module replaced, bundle edits unchanged"

step "syntax"
for f in "${patched[@]}" "$BEEPER_EL_PATCH_DIR/beeper-el.mjs"; do
  node --check "$f" || fail "node --check $(basename "$f")"
  ok "node --check $(basename "$f")"
done

step "unit tests"
node --test "$here"/test/*.test.mjs

step "isolated run of the patched copy"
bin=${BEEPER_SERVER_BIN:-$HOME/.beeper/bin/beeper-server}
if [ "${SKIP_RUN:-0}" = 1 ]; then
  echo "skipped (SKIP_RUN=1)"
elif [ ! -x "$bin" ]; then
  echo "skipped: no server binary at $bin"
elif curl -s -m 2 -o /dev/null "http://127.0.0.1:$port/"; then
  fail "port $port is already in use; set PORT"
else
  # The launcher runs <XDG_CACHE_HOME>/BeeperServer/<key>/app/build/main/server.mjs
  # and only unpacks its payload when that directory lacks .complete.
  mkdir -p "$work"/{home,data,cfg,share,run}
  setsid env -i PATH=/usr/bin:/bin HOME="$work/home" \
    XDG_CACHE_HOME="$work/cache" XDG_CONFIG_HOME="$work/cfg" XDG_DATA_HOME="$work/share" \
    XDG_RUNTIME_DIR="$work/run" TMPDIR="$work/run" DONT_USE_KEYCHAIN=1 \
    timeout 120 "$(readlink -f "$bin")" --host=127.0.0.1 --port="$port" \
    --data-dir="$work/data" --server-env=production >"$work/server.out" 2>&1 &
  server_pid=$!
  base="http://127.0.0.1:$port"
  for _ in $(seq 1 60); do
    curl -s -m 2 -o /dev/null "$base/v1/info" && break
    kill -0 "$server_pid" 2>/dev/null || { cat "$work/server.out"; fail "server exited"; }
    sleep 1
  done
  for _ in $(seq 1 20); do
    grep -qF '[beeper-el] installed' "$work"/data/logs/desktop-api/*.log 2>/dev/null && break
    sleep 0.5
  done
  [ "$(ls "$work/cache/BeeperServer")" = "$key" ] || fail "the launcher unpacked another payload; the copy was not used"

  probe() { # method path [curl args...] -> prints "status body"
    local m=$1 p=$2; shift 2
    curl -sS -m 5 -X "$m" -o "$work/body" -w '%{http_code}' "$@" "$base$p"
    printf ' %s\n' "$(cat "$work/body")"
  }
  r=$(probe GET /v1/info); echo "GET /v1/info -> ${r:0:120}..."
  [ "${r%% *}" = 200 ] || fail "/v1/info"
  r=$(probe GET /beeper-el/info); echo "GET /beeper-el/info -> $r"
  [ "$r" = "200 {\"name\":\"beeper-el\",\"serverVersion\":\"$(server_version "$app")\"}" ] || fail "info route"
  r=$(probe POST '/beeper-el/chats/%21x%3Aexample.org/typing' -H 'Content-Type: application/json' -d '{"typing":true}')
  echo "POST /beeper-el/chats/…/typing (no token) -> $r"
  [ "${r%% *}" = 401 ] || fail "typing without a token was not refused"
  r=$(probe POST '/beeper-el/chats/%21x%3Aexample.org/accept' -H 'Authorization: Bearer bdapi_invalid')
  echo "POST /beeper-el/chats/…/accept (bad token) -> $r"
  [ "${r%% *}" = 401 ] || fail "accept with a bad token was not refused"
  r=$(probe POST '/beeper-el/chats/%21x%3Aexample.org/block' -H 'Content-Type: application/json' -d '{}')
  echo "POST /beeper-el/chats/…/block (no token) -> $r"
  [ "${r%% *}" = 401 ] || fail "block without a token was not refused"
  r=$(probe GET /beeper-el/nope); echo "GET /beeper-el/nope -> $r"
  [ "$r" = '404 {"message":"Not found","code":"not_found"}' ] || fail "unknown route"
  grep -hF '[beeper-el]' "$work"/data/logs/desktop-api/*.log
  if grep -hF '[beeper-el]' "$work"/data/logs/desktop-api/*.log | grep -qiE 'fail|not found|not installed'; then
    fail "module logged a problem"
  fi
  kill -TERM -- "-$server_pid" 2>/dev/null || kill -TERM "$server_pid"
  wait "$server_pid" 2>/dev/null || true
  server_pid=
  ok "isolated server answered and stopped"
fi

step "revert"
"$here/revert.sh" "$app"
diff -r "$work/pristine-main" "$main" || fail "build/main differs from pristine after revert"
for f in "${patched[@]}"; do
  cmp "$f" "$work/pristine-main/$(basename "$f")" || fail "$(basename "$f") not restored"
  ok "restored $(basename "$f") byte-identical"
done
[ ! -e "$BEEPER_EL_PATCH_DIR/beeper-el.mjs" ] || fail "module not removed"
ok "module removed"

step "revert again is harmless"
before=$(snapshot "$app")
"$here/revert.sh" "$app"
[ "$before" = "$(snapshot "$app")" ] || fail "second revert changed files"
ok "second revert changed nothing"

step "refusals"
fake="$work/fake/$key"
mkdir -p "$fake/app/build/main"
cp "$app/app/package.json" "$fake/app/"
cp "$work/pristine-main"/*.mjs "$fake/app/build/main/"
fake_snapshot=$(snapshot "$fake")
patches_snapshot=$(snapshot "$BEEPER_EL_PATCH_DIR")

sed -i 's/"version": "[^"]*"/"version": "0.0.1"/' "$fake/app/package.json"
if out=$("$here/apply.sh" "$fake" 2>&1); then fail "unknown version was patched"; fi
echo "$out"
cp "$app/app/package.json" "$fake/app/"

http=$(ls "$fake"/app/build/main/http-server-*.mjs)
cp "$http" "$work/http.orig"
BEL_ANCHOR="$ANCHOR" perl -0777 -i -pe 's/\Q$ENV{BEL_ANCHOR}\E//' "$http"
if out=$("$here/apply.sh" "$fake" 2>&1); then fail "missing anchor was patched"; fi
echo "$out"
cp "$work/http.orig" "$http"
BEL_ANCHOR="$ANCHOR" perl -0777 -i -pe 's/(\Q$ENV{BEL_ANCHOR}\E)/$1,$1/' "$http"
if out=$("$here/apply.sh" "$fake" 2>&1); then fail "duplicated anchor was patched"; fi
echo "$out"
cp "$work/http.orig" "$http"
tools_chunk=$(grep -lF 'async mapChat(' "$fake"/app/build/main/*.mjs)
sed -i 's/async mapChat(/async mapChatRenamed(/' "$tools_chunk"
if out=$("$here/apply.sh" "$fake" 2>&1); then fail "missing internal name was patched"; fi
echo "$out"
cp "$work/pristine-main/$(basename "$tools_chunk")" "$tools_chunk"
[ -z "$(grep -lF "$MARKER" "$fake"/app/build/main/*.mjs || true)" ] || fail "a refused apply left a marker"
[ "$patches_snapshot" = "$(snapshot "$BEEPER_EL_PATCH_DIR")" ] || fail "a refused apply touched the patch directory"
cp "$work/pristine-main/$(basename "$http")" "$http"
[ "$fake_snapshot" = "$(snapshot "$fake")" ] || fail "refused applies changed the fake app"
ok "unknown version and bad anchors refused, nothing changed"

rm -rf "$BEEPER_EL_PATCH_DIR/backup"
"$here/apply.sh" "$fake" >/dev/null
rm -rf "$BEEPER_EL_PATCH_DIR/backup"
if out=$("$here/revert.sh" "$fake" 2>&1); then fail "revert without a backup succeeded"; fi
echo "$out"
grep -qF "delete the whole directory" <<<"$out" || fail "revert did not say what to do"
ok "revert without a backup refused with instructions"
