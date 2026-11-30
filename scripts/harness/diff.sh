#!/usr/bin/env bash
# The fake against the real server (make harness-diff): start the harness
# and, inside its namespaces, the fake server (patched) on the same world,
# then compare what both serve (diff.mjs), minus the accepted differences
# in accepted-differences.txt.
#
# Usage: scripts/harness/diff.sh [EMACS] [-- DIFF.MJS ARGS…]
#   e.g. scripts/harness/diff.sh emacs -- --all --json /tmp/views
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
world=${BEEPER_HARNESS_WORLD:-$repo/test/fixtures/world.json}

if [ "${1:-}" != --inside ]; then
  emacs=${EMACS:-emacs}
  if [ $# -gt 0 ] && [ "$1" != -- ]; then emacs=$1; shift; fi
  [ "${1:-}" = -- ] && shift
  exec "$here/run" --world "$world" -- "$0" --inside "$emacs" "$@"
fi
emacs=$2
shift 2

out=$(mktemp -d "${TMPDIR:-/tmp}/beeper-el-harness-diff.XXXXXX")
fake_pid=
cleanup() {
  [ -n "$fake_pid" ] && kill "$fake_pid" 2>/dev/null
  rm -rf "$out"
}
trap cleanup EXIT

cd "$repo"
"$emacs" -Q --batch -L . -L test -l scripts/init.el -l test/beeper-fake.el \
  -f beeper-fake-serve-batch 0 patched "$world" >"$out/fake.log" 2>&1 &
fake_pid=$!
port=
for _ in $(seq 1 100); do
  port=$(sed -n 's/^beeper-fake listening on \([0-9]*\)$/\1/p' "$out/fake.log")
  [ -n "$port" ] && break
  kill -0 "$fake_pid" 2>/dev/null || break
  sleep 0.1
done
if [ -z "$port" ]; then
  cat "$out/fake.log" >&2
  echo "harness-diff: the fake did not start" >&2
  exit 2
fi

node "$here/diff.mjs" --fake "http://127.0.0.1:$port" --world "$world" \
  --accepted "$here/accepted-differences.txt" "$@"
