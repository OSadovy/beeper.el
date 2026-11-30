#!/usr/bin/env bash
# Apply the beeper-el extension to an unpacked Beeper Server.
#
# Usage: apply.sh [APP_DIR]
#
# APP_DIR is the server's unpacked payload, e.g.
# ~/.cache/BeeperServer/4.3.352-Production-linux-x64-<hash>; it defaults to
# the newest such directory. BEEPER_EL_PATCH_DIR (default ~/.beeper/patches)
# receives the module and the backups. Restart the server afterwards.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

app_dir=$(resolve_app_dir "${1:-}")
check_version "$app_dir"
chunk=$(find_chunk "$app_dir")
segments=$(find_segments_chunk "$app_dir")
[ "$chunk" != "$segments" ] || die "unexpected bundle layout: both edits fall in $(basename "$chunk")"
backup_dir=$(backup_dir_for "$app_dir")
module_dest="$PATCH_DIR/beeper-el.mjs"

install_module() {
  mkdir -p "$PATCH_DIR"
  if [ -f "$module_dest" ] && cmp -s "$here/beeper-el.mjs" "$module_dest"; then
    say "module already up to date: $module_dest"
  else
    cp "$here/beeper-el.mjs" "$module_dest.tmp.$$"
    chmod 644 "$module_dest.tmp.$$"
    mv -f "$module_dest.tmp.$$" "$module_dest"
    say "module installed: $module_dest"
  fi
}

todo=()
for f in "$chunk" "$segments"; do
  if grep -qF "$MARKER" "$f"; then
    say "already applied: ${f#"$app_dir"/}"
  else
    todo+=("$f")
  fi
done
check_names "$app_dir"
if [ "${#todo[@]}" -eq 0 ]; then
  install_module
  exit 0
fi

check_anchors "$app_dir" "$chunk" "$segments"
module_url=$(file_url "$module_dest")

# Back up every file about to change, keeping the first backup ever taken.
for f in "${todo[@]}"; do
  rel=${f#"$app_dir"/}
  mkdir -p "$backup_dir/$(dirname "$rel")"
  if [ -f "$backup_dir/$rel" ]; then
    grep -qF "$MARKER" "$backup_dir/$rel" \
      && die "backup $backup_dir/$rel carries the patch marker, so it is not pristine. Remove it and retry."
    cmp -s "$f" "$backup_dir/$rel" \
      || die "backup $backup_dir/$rel differs from the unpatched $rel. Remove the stale backup and retry."
    say "keeping existing backup: $backup_dir/$rel"
  else
    cp -p "$f" "$backup_dir/$rel"
    cmp -s "$f" "$backup_dir/$rel" || die "backup copy of $rel does not match"
    say "backed up: $backup_dir/$rel"
  fi
done

# Write each patched file next to its original, check it, then move all into
# place. Nothing in the server directory changes unless every step succeeds.
tmps=()
cleanup() { [ "${#tmps[@]}" -eq 0 ] || rm -f "${tmps[@]}"; }
trap cleanup EXIT

for f in "${todo[@]}"; do
  tmp="${f%.mjs}.beeper-el-tmp.$$.mjs"
  tmps+=("$tmp")
  cp -p "$f" "$tmp"
  if [ "$f" = "$chunk" ]; then
    BEL_ANCHOR="$ANCHOR" BEL_URL="$module_url" BEL_MARKER="$MARKER" \
    BEL_ERRFN="$ERR_FN" BEL_ERRCLS="$ERR_CLASS" perl -0777 -i -pe '
      my $a = $ENV{BEL_ANCHOR};
      my $line = "$ENV{BEL_MARKER}(()=>{const __belS=this,__belQ=[];let __belH=null,__belD=!1;"
        . "__belS.app.use((r,e,n)=>{if(__belH)return __belH(r,e,n);if(!__belD&&String(r.path).startsWith(\"/beeper-el/\"))return void __belQ.push([r,e,n]);n()});"
        . "import($ENV{BEL_URL}).then(m=>{__belH=m.install(__belS,{createErrorResponse:$ENV{BEL_ERRFN},BeeperConnectError:$ENV{BEL_ERRCLS}})})"
        . ".catch(x=>{__belS.beeperConnect.logger.error(\"[beeper-el] module failed to load:\",x)})"
        . ".finally(()=>{__belD=!0;for(const[r,e,n]of __belQ.splice(0))__belH?__belH(r,e,n):n()})})();";
      my $n = () = /\Q$a\E/g;
      die "anchor count $n\n" unless $n == 1;
      s/\Q$a\E/$line$a/;
    ' "$tmp"
  else
    BEL_FROM="$SEGMENTS_ANCHOR" BEL_TO="$SEGMENTS_PATCHED" perl -0777 -i -pe '
      my ($a, $b) = ($ENV{BEL_FROM}, $ENV{BEL_TO});
      my $n = () = /\Q$a\E/g;
      die "segment anchor count $n\n" unless $n == 1;
      s/\Q$a\E/$b/;
    ' "$tmp"
  fi
  [ "$(count_of "$MARKER" "$tmp")" -eq 1 ] || die "patched ${f#"$app_dir"/} does not carry exactly one marker"
  if command -v node >/dev/null 2>&1; then
    node --check "$tmp" || die "patched ${f#"$app_dir"/} fails node --check; nothing changed"
  fi
done

install_module
for i in "${!todo[@]}"; do
  mv -f "${tmps[$i]}" "${todo[$i]}"
  say "patched: ${todo[$i]#"$app_dir"/}"
done
tmps=()
say "restart the server to load the extension"
