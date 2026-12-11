EMACS ?= emacs

.PHONY: compile test test-unit test-dotfiles test-equivalence test-scale check clean

# `check' lists `compile' and `test' as prerequisites; under `make -j' they
# would run concurrently and the tests could load half-written `.elc' files.
.NOTPARALLEL:

# Prefer a source newer than a stale `.elc' left from an earlier compile.
TEST_FLAGS = -Q --batch --eval "(setq load-prefer-newer t)" -L . -L test

compile:
	$(EMACS) -Q --batch -L . --eval "(progn (require 'bytecomp) (let ((byte-compile-error-on-warn t)) (dolist (f '(\"elpreload.el\" \"elpreload-build.el\" \"elpreload-diag.el\" \"scripts/eval-probe.el\" \"scripts/eval-harness.el\")) (unless (byte-compile-file f) (kill-emacs 1)))))"

test-unit:
	$(EMACS) $(TEST_FLAGS) -l elpreload-test -f ert-run-tests-batch-and-exit

test-dotfiles:
	$(EMACS) $(TEST_FLAGS) -l elpreload-dotfiles-test -f ert-run-tests-batch-and-exit

test-equivalence:
	$(EMACS) $(TEST_FLAGS) -l elpreload-equivalence-test -f ert-run-tests-batch-and-exit

test-scale:
	$(EMACS) $(TEST_FLAGS) -l elpreload-scale-test -f ert-run-tests-batch-and-exit

test: test-unit test-dotfiles test-equivalence test-scale

check: compile test

clean:
	rm -f elpreload.elc elpreload-build.elc elpreload-diag.elc scripts/eval-probe.elc scripts/eval-harness.elc
