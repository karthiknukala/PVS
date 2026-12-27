# Isolated demo and test setup.  An installed Emacs package is fine for normal use.
EMACS ?= emacs
WS := websocket-1.16
WS_SHA256 := b11ff735b0ac1d94d0024c63371e192c5e36c6f3619cf78ea08eaa4f963cc32a
PIM_EMACS := $(EMACS) -Q -L . -L .deps/$(WS)

.PHONY: test test-live test-mode-live demo deps
test: deps
	$(PIM_EMACS) --batch -l pim-tests -f ert-run-tests-batch-and-exit

test-live: deps
	PIM_LIVE=1 $(PIM_EMACS) --batch -l pim-live-test -f ert-run-tests-batch-and-exit

test-mode-live: deps
	@set -eu; dir=$$(mktemp -d "$${TMPDIR:-/tmp}/pim-mode.XXXXXXXX"); \
	trap 'rm -rf "$$dir"' EXIT; \
	cd "$$dir"; PIM_MODE_TEST="$$dir" "$(abspath ../../pvs)" -q -batch \
		-load-after "$(CURDIR)/pim-mode-live-test.el"

demo: deps .demo/sum.pvs
	$(PIM_EMACS) -l pvs-interaction-mode .demo/sum.pvs -f pvs-interaction-mode \
		--eval '(search-forward "closed_form" nil t)' -f pim-start

.demo/sum.pvs:
	mkdir -p .demo
	cp ../../Examples/sum.pvs $@

deps: .deps/$(WS)/websocket.el

.deps/$(WS)/websocket.el:
	mkdir -p .deps
	curl --fail --location --silent --show-error https://elpa.gnu.org/packages/$(WS).tar -o .deps/$(WS).tar
	echo "$(WS_SHA256)  .deps/$(WS).tar" | shasum -a 256 -c -
	tar -xf .deps/$(WS).tar -C .deps
