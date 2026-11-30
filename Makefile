EMACS ?= emacs
BATCH = $(EMACS) -Q --batch -L . -L test -l scripts/init.el

SRCS = $(filter-out %-autoloads.el %-pkg.el,$(wildcard beeper*.el ol-beeper.el))
# beeper-harness-test.el needs a harness: `make harness-test'.
TESTS = $(filter-out test/beeper-harness-test.el,$(wildcard test/*-test.el))
GUI = $(wildcard test/gui/*.el)
GUI_OUT ?= /tmp/beeper-gui
LOGS = $(TESTS:.el=.log)
JOBS ?= $(shell nproc 2>/dev/null || echo 4)

.PHONY: all deps gui-deps compile test-compile checkdoc lint test check gui-test harness-smoke harness-diff harness-test clean

all: compile test-compile checkdoc lint test

deps:
	$(EMACS) -Q --batch -l scripts/install-deps.el

# Python with Pillow and zxing-cpp, for test/gui/grab.py.  When Emacs
# is a pgtk build, also the X11 build of the installed version, for the
# hidden display, unpacked in .deps/emacs-gtk-VERSION.
gui-deps:
	python3 -m venv .deps/gui-venv
	.deps/gui-venv/bin/pip install --quiet pillow zxing-cpp
	if $(EMACS) -Q --batch \
	     --eval '(kill-emacs (if (string-search "PGTK" system-configuration-features) 0 1))'; then \
	  v=$$(dpkg-query -W -f '$${Version}' emacs-common) && d=".deps/emacs-gtk-$$v" && \
	  if [ ! -x "$$d/usr/bin/emacs-gtk" ]; then \
	    mkdir -p "$$d" && (cd "$$d" && apt-get download "emacs-gtk=$$v") && \
	    dpkg -x "$$d"/emacs-gtk_*.deb "$$d"; \
	  fi; \
	fi

compile: clean
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(SRCS)

# Test files are compiled to check them, then the .elc files are removed
# so that `make test' never loads a stale one.
test-compile:
	$(BATCH) -L test/gui --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(wildcard test/*.el) $(GUI); \
	  status=$$?; rm -f test/*.elc test/gui/*.elc; exit $$status

checkdoc:
	$(BATCH) -l scripts/checkdoc.el $(SRCS) $(GUI)

lint:
	$(BATCH) -l scripts/lint.el $(SRCS)

# Every test in one Emacs, one after another, each result shown as it
# comes.  A test file another one requires has been loaded already, and
# loading it again would define its tests twice.
test:
	$(BATCH) $(foreach t,$(TESTS),--eval '(unless (featurep (quote $(basename $(notdir $(t))))) (load "$(t)" nil t))') \
	  -f ert-run-tests-batch-and-exit

# Each test file in an Emacs of its own, JOBS at a time, as Emacs's own
# `make check' does: each writes test/NAME-test.log, and the logs are
# summed up at the end, with the conditions of any failures.
check:
	@rm -f $(LOGS)
	@$(MAKE) --no-print-directory -j$(JOBS) $(LOGS)
	@$(BATCH) -l ert --eval '(ert-summarize-tests-batch-and-exit 5)' $(LOGS) || \
	  { grep -h -A10 '^Test .* condition:' $(LOGS); exit 1; }

# A file with failures still writes its whole log; `check' reports them.
test/%-test.log:
	@$(BATCH) -l test/$*-test.el \
	  --eval '(ert-run-tests-batch-and-exit "\\`$*-test-")' > $@ 2>&1 || true

# The graphical tests, on a hidden display; screenshots go to GUI_OUT.
gui-test:
	test/gui/gui.sh test $(GUI_OUT)

# scripts/smoke-live.el on the real server with the fake's world, offline,
# plus one injected message (scripts/harness/README.md).  Needs the
# installed server, patched; not part of `all' or `check'.
harness-smoke:
	scripts/harness/smoke.sh $(EMACS)

# The fake server against the real one on the same world: what they serve
# differently, less scripts/harness/accepted-differences.txt.  Needs the
# installed server, patched; not part of `all' or `check'.
harness-diff:
	scripts/harness/diff.sh $(EMACS)

# test/beeper-harness-test.el, in an Emacs inside the harness's namespaces,
# each test on a harness of its own.  Needs the installed server, patched;
# not part of `all' or `check'.
harness-test:
	scripts/harness/run --bare -- $(BATCH) -l test/beeper-harness-test.el \
	  --eval '(ert-run-tests-batch-and-exit "\\`beeper-harness-test-")'

clean:
	rm -f *.elc test/*.elc test/gui/*.elc $(LOGS)
