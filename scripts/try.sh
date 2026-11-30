#!/bin/sh
# Start a separate Emacs with beeper.el and its dependencies from this
# checkout, without reading ~/.emacs.d.  Run `make deps` once first.
here=$(cd "$(dirname "$0")/.." && pwd)
exec emacs -Q -L "$here" -l "$here/scripts/init.el" \
  --eval '(require (quote beeper))' "$@"
