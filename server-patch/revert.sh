#!/usr/bin/env bash
# Undo apply.sh: restore every patched file from its backup and remove the
# module.
#
# Usage: revert.sh [APP_DIR]
#
# APP_DIR defaults to the newest ~/.cache/BeeperServer/*/ directory.
# BEEPER_EL_PATCH_DIR (default ~/.beeper/patches) is where apply.sh put the
# module and the backups. Restart the server afterwards.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

app_dir=$(resolve_app_dir "${1:-}")
backup_dir=$(backup_dir_for "$app_dir")
module_dest="$PATCH_DIR/beeper-el.mjs"

mapfile -t patched < <(patched_chunks "$app_dir")
if [ "${#patched[@]}" -eq 0 ]; then
  say "not patched: $app_dir"
fi

# Check every backup before restoring anything.
for chunk in "${patched[@]}"; do
  rel=${chunk#"$app_dir"/}
  backup="$backup_dir/$rel"
  if [ ! -f "$backup" ]; then
    die "$rel carries the beeper-el patch but its backup $backup is missing.
Stop the server, then delete the whole directory $app_dir;
the server unpacks a pristine copy of it on its next start."
  fi
  if grep -qF "$MARKER" "$backup"; then
    die "backup $backup itself carries the patch marker. Stop the server and delete $app_dir;
the server unpacks a pristine copy of it on its next start."
  fi
done

restored=0
for chunk in "${patched[@]}"; do
  rel=${chunk#"$app_dir"/}
  backup="$backup_dir/$rel"
  tmp="${chunk%.mjs}.beeper-el-tmp.$$.mjs"
  cp -p "$backup" "$tmp"
  mv -f "$tmp" "$chunk"
  cmp -s "$backup" "$chunk" || die "restored $rel does not match its backup"
  say "restored: $rel"
  restored=$((restored + 1))
done

if [ -f "$module_dest" ]; then
  others=$(other_patched_chunks "$app_dir")
  if [ -n "$others" ]; then
    say "keeping $module_dest: still used by"
    printf '  %s\n' $others
  else
    rm -f "$module_dest"
    say "module removed: $module_dest"
  fi
fi

[ "$restored" -gt 0 ] && say "restart the server to unload the extension"
exit 0
