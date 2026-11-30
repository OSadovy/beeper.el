#!/usr/bin/env bash
# The harness smoke check (make harness-smoke): scripts/smoke-live.el
# against a harness server loaded with the fake's world, then one injected
# incoming message checked through the API.
#
# Usage: scripts/harness/smoke.sh [EMACS]
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)

if [ "${1:-}" != --inside ]; then
  exec "$here/run" -- "$0" --inside "${1:-${EMACS:-emacs}}"
fi
emacs=$2
out=$(mktemp -d "${TMPDIR:-/tmp}/beeper-el-harness-smoke.XXXXXX")
trap 'rm -rf "$out"' EXIT

cd "$repo"
log=$out/emacs.log
status=0
"$emacs" -Q --batch -L . -l scripts/init.el \
  --eval "(setq beeper-profiles '((\"harness\" :url \"$BEEPER_HARNESS_URL\" :token \"$BEEPER_HARNESS_TOKEN\" :server-command nil)) beeper-profile \"harness\")" \
  -l scripts/smoke-live.el -f beeper-smoke-run "$out/smoke" 3 >"$log" 2>&1 || status=$?
grep -E '^(Connected|Writes attempted)' "$log" || true
if [ "$status" -ne 0 ]; then
  tail -n 20 "$log" >&2
  echo "harness-smoke: FAILED: smoke-live.el exited $status" >&2
  exit 1
fi
grep -q 'patched: t' "$log" || { echo "harness-smoke: FAILED: beeper.el did not see the patch" >&2; exit 1; }
for f in root.txt chat-0.txt chat-1.txt chat-2.txt; do
  [ -s "$out/smoke/$f" ] || { echo "harness-smoke: FAILED: no $f" >&2; exit 1; }
done

node "$here/inject.mjs"
echo "harness-smoke: passed"
