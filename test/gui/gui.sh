#!/usr/bin/env bash
# Graphical tests of beeper.el on a hidden X display.  See README.md.
#
#   gui.sh test OUTDIR [SCENARIO...]  fake-server scenarios; exit status
#                                     is the number of failed checks
#   gui.sh live OUTDIR [SCENARIO...]  read-only scenarios on the default
#                                     profile's server; OUTDIR gets real chats
#   gui.sh list                       the scenarios
#   gui.sh hold fake|live|dummy|harness [MINUTES]  start a session and
#                                     keep it, for at most MINUTES (default
#                                     60); dummy writes only to local-dummy,
#                                     harness to the real server offline
#   gui.sh stop                       end the held session
#   gui.sh eval FORM                  in the held session: evaluate FORM
#   gui.sh keys KEY...                press keys (xdotool's names)
#   gui.sh type TEXT                  type TEXT
#   gui.sh shot FILE [--qr] [--pixel X,Y]  capture the screen
#   gui.sh settle                     wait until the test Emacs is idle
#
# The test Emacs runs on its own Xvfb display and server socket: nothing
# appears on the user's screen, and the user's Emacs is never reached.
# A harness session runs, display and all, inside the namespaces of
# scripts/harness/run; the commands above join them with nsenter.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
python="$root/.deps/gui-venv/bin/python"
harness="$root/scripts/harness/run"
world=${BEEPER_HARNESS_WORLD:-$root/test/fixtures/world.json}
hold_dir=${BEEPER_GUI_HOLD:-${TMPDIR:-/tmp}/beeper-gui-hold}

die() { echo "gui.sh: $*" >&2; exit 2; }

# Start Xvfb; set display and xvfb_pid.  WSLg owns /tmp/.X11-unix, so
# Xvfb cannot pick a free display itself (-displayfd); it listens on an
# abstract socket, and the first number without a lock file is taken.
start_display() {
  local tmp=$1 n
  xvfb_pid=
  for n in $(seq 90 130); do
    [ -e "/tmp/.X$n-lock" ] && continue
    setsid Xvfb ":$n" -screen 0 1920x1080x24 -nolisten tcp >"$tmp/xvfb.log" 2>&1 &
    xvfb_pid=$!
    for _ in $(seq 50); do [ -e "/tmp/.X$n-lock" ] && break; sleep 0.1; done
    if kill -0 "$xvfb_pid" 2>/dev/null; then display=":$n"; return; fi
    xvfb_pid=
  done
  cat "$tmp/xvfb.log" >&2
  die "Xvfb did not start"
}

# Set test_emacs to the command of an X11 Emacs: a pgtk one opens on
# the user's Wayland screen, or with GDK_BACKEND=x11 takes no xdotool
# keys.  When `emacs' is pgtk, the emacs-gtk of its version that
# `make gui-deps' unpacks.
find_emacs() {
  local version gtk
  if emacs -Q --batch --eval '(kill-emacs (if (string-search "PGTK" system-configuration-features) 1 0))'; then
    test_emacs=(emacs)
    return
  fi
  version=$(dpkg-query -W -f '${Version}' emacs-common) ||
    die "emacs is a pgtk build, and emacs-common is not installed"
  gtk="$root/.deps/emacs-gtk-$version/usr"
  [ -x "$gtk/bin/emacs-gtk" ] ||
    die "emacs is a pgtk build; run make gui-deps for the X11 build of $version"
  test_emacs=("$gtk/bin/emacs-gtk" --dump-file="$(echo "$gtk"/libexec/emacs/*/*/*.pdmp)")
}

# Start the test Emacs in MODE; set emacs_pid.  GDK_BACKEND keeps GTK
# off WSLg's wayland-0, which it finds without WAYLAND_DISPLAY.  TMPDIR
# keeps what it and its fake server leave behind in the session's
# directory.
start_emacs() {
  local mode=$1 tmp=$2 log=$3 test_emacs
  find_emacs
  mkdir -p "$tmp/tmp"
  env -u WAYLAND_DISPLAY GDK_BACKEND=x11 DISPLAY="$display" BEEPER_GUI_TMP="$tmp" BEEPER_GUI_MODE="$mode" \
    TMPDIR="$tmp/tmp" \
    setsid "${test_emacs[@]}" -Q -xrm 'Xft.dpi: 144' -L "$here" -l beeper-gui-profile >"$log" 2>&1 &
  emacs_pid=$!
  for _ in $(seq 300); do [ -S "$tmp/sock/beeper-gui" ] && return; sleep 0.1; done
  die "the test Emacs did not start; see $log"
}

# Run the driver with ARGS: a function and its arguments.  In a held
# harness session, inside its user and network namespaces, where its
# display is.
driver() {
  local enter=()
  [ -n "${ns_pid:-}" ] && enter=(nsenter -t "$ns_pid" -U -n --preserve-credentials)
  "${enter[@]}" env -u WAYLAND_DISPLAY DISPLAY="${display:-}" BEEPER_GUI_TMP="${tmp:-}" \
    BEEPER_GUI_PYTHON="$python" \
    emacs -Q --batch -L "$root" -L "$root/test" -L "$here" -l "$root/scripts/init.el" \
    -l beeper-gui-scenarios -f "$@"
}

check_tools() {
  command -v Xvfb >/dev/null || die "Xvfb is missing (apt install xvfb)"
  command -v xdotool >/dev/null || die "xdotool is missing (apt install xdotool)"
  [ -x "$python" ] || die "no $python; run make gui-deps"
}

run() {
  local mode=$1 outdir
  outdir=$(realpath -m "${2:?gui.sh $mode OUTDIR [SCENARIO...]}")
  shift 2
  check_tools
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/beeper-gui.XXXXXX")
  xvfb_pid= emacs_pid=
  trap 'kill $emacs_pid $xvfb_pid 2>/dev/null; wait 2>/dev/null; rm -rf "$tmp"' EXIT
  mkdir -p "$outdir"
  start_display "$tmp"
  start_emacs "$mode" "$tmp" "$outdir/emacs.log"
  driver beeper-gui-run "$mode" "$outdir" "$@"
}

hold() {
  local mode=${1:?gui.sh hold fake|live|dummy|harness [MINUTES]} minutes=${2:-60}
  [ -e "$hold_dir/env" ] && die "a session is held already; gui.sh stop ends it"
  check_tools
  if [ "$mode" = harness ]; then
    local why
    why=$("$harness" --check 2>&1) || die "no harness can run here: $why"
  fi
  mkdir -p "$hold_dir"
  tmp="$hold_dir/session"
  mkdir -p "$tmp"
  if [ "$mode" = harness ]; then
    hold_harness "$minutes"
    return
  fi
  start_display "$tmp"
  start_emacs "$mode" "$tmp" "$tmp/emacs.log"
  setsid bash -c "sleep $((minutes * 60)); exec '$0' stop" >/dev/null 2>&1 &
  cat >"$hold_dir/env" <<EOF
display=$display
tmp=$tmp
mode=$mode
xvfb_pid=$xvfb_pid
emacs_pid=$emacs_pid
watchdog_pid=$!
EOF
  echo "held: $mode session on $display for at most $minutes minutes"
}

# Hold a session on a harness server of its own for MINUTES, on the world
# BEEPER_HARNESS_WORLD, by default the fake's.  scripts/harness/run runs
# `gui.sh hold-inside' in its namespaces, which starts the display and
# the test Emacs there and keeps them until told to stop.  The commands
# join the namespaces through run's unshare, which is outside them.
hold_harness() {
  local minutes=$1 run_pid
  setsid "$harness" --world "$world" -- "$0" hold-inside "$tmp" \
    >"$tmp/harness.log" 2>&1 </dev/null &
  run_pid=$!
  for _ in $(seq 1800); do
    [ -e "$tmp/inside" ] && break
    kill -0 "$run_pid" 2>/dev/null || break
    sleep 0.1
  done
  [ -e "$tmp/inside" ] && ns_pid=$(pgrep -P "$run_pid" -x unshare | head -n 1)
  if [ -z "${ns_pid:-}" ]; then
    kill -- "-$run_pid" 2>/dev/null || true
    tail -n 20 "$tmp/harness.log" >&2
    rm -rf "$hold_dir"
    die "the harness session did not start"
  fi
  # shellcheck disable=SC1091
  . "$tmp/inside"
  setsid bash -c "sleep $((minutes * 60)); exec '$0' stop" >/dev/null 2>&1 &
  cat >"$hold_dir/env" <<EOF
display=$display
tmp=$tmp
mode=harness
run_pid=$run_pid
ns_pid=$ns_pid
watchdog_pid=$!
EOF
  echo "held: harness session on $display for at most $minutes minutes"
}

# In the harness's namespaces: start the display and the test Emacs in
# TMP, say which display in TMP/inside, and keep them until TMP/stop
# appears or the Emacs ends.
hold_inside() {
  tmp=${1:?gui.sh hold-inside TMP}
  xvfb_pid= emacs_pid=
  trap 'kill $emacs_pid $xvfb_pid 2>/dev/null; wait 2>/dev/null' EXIT
  start_display "$tmp"
  start_emacs harness "$tmp" "$tmp/emacs.log"
  printf 'display=%s\n' "$display" >"$tmp/inside.new"
  mv "$tmp/inside.new" "$tmp/inside"
  while [ ! -e "$tmp/stop" ] && kill -0 "$emacs_pid" 2>/dev/null; do sleep 0.5; done
}

held() {
  [ -e "$hold_dir/env" ] || die "no held session; gui.sh hold fake|live starts one"
  # shellcheck disable=SC1091
  . "$hold_dir/env"
}

stop() {
  held
  if [ "$mode" = harness ]; then
    # The run ends once hold-inside does, and takes its server and
    # scratch directory with it.
    touch "$tmp/stop"
    for _ in $(seq 100); do kill -0 "$run_pid" 2>/dev/null || break; sleep 0.2; done
    kill -- "-$run_pid" 2>/dev/null || true
  else
    kill "$emacs_pid" "$xvfb_pid" 2>/dev/null || true
  fi
  [ "${watchdog_pid:-}" != "$$" ] && kill "$watchdog_pid" 2>/dev/null || true
  rm -rf "$hold_dir"
  echo "stopped"
}

case "${1:-}" in
  test) shift; run fake "$@" ;;
  live) shift; run live "$@" ;;
  list) driver beeper-gui-cli list ;;
  hold) shift; hold "$@" ;;
  hold-inside) shift; hold_inside "$@" ;;
  stop) stop ;;
  eval|keys|type|shot|settle) held; driver beeper-gui-cli "$@" ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
