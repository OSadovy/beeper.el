# Shared by apply.sh and revert.sh. Not meant to be run on its own.
# shellcheck shell=bash

KNOWN_VERSIONS="4.3.352"
MARKER='/*beeper-el-patch:v1*/'
# Edit 1, in the HTTP server chunk: the dispatcher is injected just before
# this route registration, which precedes Express's error and 404 handlers.
ANCHOR='this.app.get("/deeplink{/{*path}}",this.handleDeeplink.bind(this))'
# Edit 2: the outer HTTP server hands a request to the API only when its first
# path segment is in this set (CONNECT_FIRST_SEGMENTS); /beeper-el is added.
SEGMENTS_ANCHOR='new Set([".well-known","oauth","register","v0","v1","_matrix","deeplink","focus"])'
SEGMENTS_PATCHED='new Set([".well-known","oauth","register","v0","v1","_matrix","deeplink","focus",/*beeper-el-patch:v1*/"beeper-el"])'
PATCH_DIR=${BEEPER_EL_PATCH_DIR:-$HOME/.beeper/patches}

# Property names the module relies on, with the chunk that must contain them.
# Checked before patching so an incompatible build is refused, not broken.
REQUIRED_NAMES=(
  'http-server-*.mjs|wsEventsServer'
  'http-server-*.mjs|getSubscribedTargets('
  'http-server-*.mjs|requireAuth('
  'http-server-*.mjs|standardJSONParser'
  'http-server-*.mjs|this.beeperConnect.tools'
  '*.mjs|async mapMessage('
  '*.mjs|async mapChat('
  '*.mjs|async getChatMeta('
  '*.mjs|async callPAPIForChat('
  '*.mjs|getPlatformAPIAccount('
  '*.mjs|getParticipantsForRooms('
  '*.mjs|sendPollResponse=async'
  '*.mjs|sendActivityIndicator=async'
  '*.mjs|acceptMessageRequest='
  '*.mjs|declineMessageRequest='
  '*.mjs|deleteThread='
  '*.mjs|leaveRoom=async'
  '*.mjs|blockUser=async'
  '*.mjs|subscribeToAppEvents('
  '*.mjs|"chat_sync_received"'
  '*.mjs|"user_activity"'
  '*.mjs|getUnionMembers('
  '*.mjs|this.withRoomSyncContext=async('
  '*.mjs|async markChatRead('
  '*.mjs|async markChatUnread('
  '*.mjs|async getChat('
  '*.mjs|async patchChat('
  '*.mjs|replaceThreadProp=async'
  '*.mjs|deleteThreadProp=async'
  '*.mjs|setRoomDraftAccountData=async'
  '*.mjs|"draft_sync_received"'
  '*.mjs|getThreadPropsForAccount='
  '*.mjs|async setKeyValue('
  '*.mjs|async getKeyValue('
)

# Number of occurrences of fixed string $1 in file $2 (0 when absent).
count_of() { { grep -oF -- "$1" "$2" || true; } | wc -l; }

say() { printf 'beeper-el: %s\n' "$*"; }
die() { printf 'beeper-el: error: %s\n' "$*" >&2; exit 1; }

resolve_app_dir() {
  local dir=$1
  if [ -z "$dir" ]; then
    local root=${XDG_CACHE_HOME:-$HOME/.cache}/BeeperServer
    # Newest unpacked payload; the launcher marks complete ones with .complete.
    dir=$(ls -1td "$root"/*/ 2>/dev/null | while read -r d; do
      [ -f "$d/.complete" ] && { printf '%s\n' "$d"; break; }
    done || true)
    [ -n "$dir" ] || die "no unpacked server found under $root; start the server once, or pass APP_DIR"
  fi
  [ -d "$dir/app/build/main" ] || die "$dir does not look like an unpacked Beeper Server (no app/build/main)"
  (cd "$dir" && pwd -P)
}

server_version() {
  sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "$1/app/package.json" | head -n 1
}

check_version() {
  local version
  version=$(server_version "$1")
  [ -n "$version" ] || die "cannot read the server version from $1/app/package.json"
  case " $KNOWN_VERSIONS " in
    *" $version "*) ;;
    *) die "server version $version is not one this patch knows ($KNOWN_VERSIONS); refusing to patch" ;;
  esac
}

find_chunk() {
  local chunks=("$1"/app/build/main/http-server-*.mjs)
  [ -f "${chunks[0]}" ] || die "no http-server-*.mjs chunk in $1/app/build/main"
  [ "${#chunks[@]}" -eq 1 ] || die "more than one http-server-*.mjs chunk in $1/app/build/main"
  printf '%s\n' "${chunks[0]}"
}

# The chunk holding SEGMENTS_ANCHOR, or (once patched) SEGMENTS_PATCHED.
find_segments_chunk() {
  local found
  found=$(grep -lF -e "$SEGMENTS_ANCHOR" -e "$SEGMENTS_PATCHED" "$1"/app/build/main/*.mjs || true)
  [ -n "$found" ] || die "the API route segment list was not found in the server bundle; refusing to patch"
  [ "$(printf '%s\n' "$found" | wc -l)" -eq 1 ] || die "the API route segment list occurs in more than one chunk; refusing to patch"
  printf '%s\n' "$found"
}

# Prints every chunk under $1 that carries the marker.
patched_chunks() {
  grep -lF "$MARKER" "$1"/app/build/main/*.mjs 2>/dev/null || true
}

backup_dir_for() {
  printf '%s/backup/%s\n' "$PATCH_DIR" "$(basename "$1")"
}

# Sets ERR_FN and ERR_CLASS: the minified names of createErrorResponse and
# BeeperConnectError, read from the 404 handler that follows the anchor.
check_anchors() {
  local app_dir=$1 chunk=$2 segments=$3 count names
  if ! grep -qF "$MARKER" "$chunk"; then
    count=$(count_of "$ANCHOR" "$chunk")
    [ "$count" -eq 1 ] || die "anchor found $count times in $(basename "$chunk") (expected 1); refusing to patch"
    names=$(BEL_ANCHOR="$ANCHOR" perl -0777 -ne '
      my $a = quotemeta $ENV{BEL_ANCHOR};
      my @m = /$a.{0,1200}?\.json\(([\w\$]+)\(new ([\w\$]+)\("Not found","not_found",404\)\)\)/gs;
      print "$m[0] $m[1]\n" if @m == 2;
    ' "$chunk")
    [ -n "$names" ] || die "the 404 handler after the anchor was not found; refusing to patch"
    ERR_FN=${names% *}
    ERR_CLASS=${names#* }
    case "$ERR_FN $ERR_CLASS" in
      *__bel*) die "unexpected identifier names in the 404 handler" ;;
    esac
  fi
  if ! grep -qF "$MARKER" "$segments"; then
    count=$(count_of "$SEGMENTS_ANCHOR" "$segments")
    [ "$count" -eq 1 ] || die "segment anchor found $count times in $(basename "$segments") (expected 1); refusing to patch"
  fi
}

# Refuses a bundle that lacks any name the module relies on.
check_names() {
  local app_dir=$1 entry glob name found
  for entry in "${REQUIRED_NAMES[@]}"; do
    glob=${entry%%|*}
    name=${entry#*|}
    found=$({ grep -lF -- "$name" "$app_dir"/app/build/main/$glob 2>/dev/null || true; } | head -n 1)
    [ -n "$found" ] || die "internal name '$name' not found in the server bundle; refusing to patch"
  done
}

file_url() {
  case "$1" in
    /*) ;;
    *) die "module path must be absolute: $1" ;;
  esac
  case "$1" in
    *[!A-Za-z0-9/._+~-]*) die "module path contains characters this script does not quote: $1 (set BEEPER_EL_PATCH_DIR)" ;;
  esac
  printf '"file://%s"\n' "$1"
}

# Prints patched chunks in unpacked servers other than $1.
other_patched_chunks() {
  local root=${XDG_CACHE_HOME:-$HOME/.cache}/BeeperServer d
  for d in "$root"/*/; do
    [ -d "$d/app/build/main" ] || continue
    [ "$(cd "$d" && pwd -P)" = "$1" ] && continue
    patched_chunks "$d"
  done
  return 0
}
