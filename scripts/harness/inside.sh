#!/usr/bin/env bash
# The part of scripts/harness/run that runs inside the private namespaces
# (user, network, mount and PID).  Not meant to be run on its own.
#
# Environment, from run:
#   BH_MODE        template: start once on an empty data directory and stop
#                  when the server gives up for want of a signed-in state;
#                  run: start, wait until ready, run the command, stop;
#                  bare: no server, only run the command, with
#                  BEEPER_HARNESS_BARE set to this network namespace
#   BH_BIN         the server launcher, resolved
#   BH_APP_DIR     the unpacked, patched server it runs
#   BH_MODULE_DIR  the directory the patched server imports beeper-el.mjs from
#   BH_WORK        this run's directory: data/, home/, patches/, …
#   BH_HERE        scripts/harness
set -euo pipefail

die() { printf 'harness: error: %s\n' "$*" >&2; exit 1; }

# Up already when this run shares the network namespace of a bare one,
# which this one may not change.
ip -o link show lo | grep -q '[<,]UP[,>]' || ip link set lo up

# The real ~/.beeper (profiles, targets, patches) and the unpacked server
# become read-only here; the harness's own module directory is put where
# the patched server imports its module from.  None of this is visible
# outside these namespaces.
ro_bind() {
  mount --bind "$1" "$1" && mount -o remount,bind,ro "$1" || die "cannot make $1 read-only"
}
[ -d "$HOME/.beeper" ] && ro_bind "$HOME/.beeper"
if [ "$BH_MODE" != bare ]; then
  app_root=$(dirname "$BH_APP_DIR")
  ro_bind "$app_root"
  mount --bind "$BH_WORK/patches" "$BH_MODULE_DIR" || die "cannot mount the harness module over $BH_MODULE_DIR"
  cmp -s "$BH_MODULE_DIR/beeper-el.mjs" "$BH_WORK/patches/beeper-el.mjs" \
    || die "the harness module is not in place at $BH_MODULE_DIR"
fi
if [ -d "$HOME/.beeper" ] && touch "$HOME/.beeper/.harness-probe" 2>/dev/null; then
  rm -f "$HOME/.beeper/.harness-probe"
  die "$HOME/.beeper is still writable"
fi
if ip -o link show | grep -qv ': lo:'; then
  die "the namespace has network interfaces besides lo"
fi

if [ "$BH_MODE" = bare ]; then
  BEEPER_HARNESS_BARE=$(readlink /proc/self/ns/net)
  export BEEPER_HARNESS_BARE
  status=0
  "$@" || status=$?
  exit "$status"
fi

port=$(node -e 'const s = require("net").createServer().listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close() })')
data=$BH_WORK/data
mkdir -p "$BH_WORK"/{home,cfg,share,run}
server_pid=

stop_server() {
  [ -n "$server_pid" ] || return 0
  kill -TERM "$server_pid" 2>/dev/null || true
  for _ in $(seq 1 50); do
    kill -0 "$server_pid" 2>/dev/null || break
    sleep 0.2
  done
  kill -KILL "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=
}
trap stop_server EXIT

# A clean environment for the server: a scratch HOME, the real cache only
# for the unpacked server (read-only above), harness mode on.
env -i PATH=/usr/bin:/bin HOME="$BH_WORK/home" \
  XDG_CACHE_HOME="$(dirname "$app_root")" XDG_CONFIG_HOME="$BH_WORK/cfg" \
  XDG_DATA_HOME="$BH_WORK/share" XDG_RUNTIME_DIR="$BH_WORK/run" TMPDIR="$BH_WORK/run" \
  DONT_USE_KEYCHAIN=1 BEEPER_AGENT_HARNESS=true \
  "$BH_BIN" --host=127.0.0.1 --port="$port" --data-dir="$data" --server-env=production \
  >"$BH_WORK/server.out" 2>&1 &
server_pid=$!

if [ "$BH_MODE" = template ]; then
  # The server makes its databases, then stops for want of a signed-in
  # state ("Agent harness profile has no beeperState").
  for _ in $(seq 1 600); do
    kill -0 "$server_pid" 2>/dev/null || break
    grep -qs 'no beeperState' "$BH_WORK/server.out" "$data"/logs/*/*.log && break
    sleep 0.2
  done
  stop_server
  [ -s "$data/index.db" ] || { tail -n 20 "$BH_WORK/server.out" >&2; die "the server made no index.db"; }
  exit 0
fi

export BEEPER_HARNESS_URL="http://127.0.0.1:$port"
export BEEPER_HARNESS_TOKEN=${BH_TOKEN:-harness-token}
export BEEPER_HARNESS_DATA="$data"
if ! node "$BH_HERE/ready.mjs" "$data"; then
  printf -- '--- server output (tail)\n' >&2
  tail -n 30 "$BH_WORK/server.out" >&2 || true
  die "the server did not become ready; its logs are in $data/logs (run with --keep to look)"
fi

status=0
"$@" || status=$?
exit "$status"
