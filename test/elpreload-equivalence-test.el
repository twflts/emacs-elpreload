;;; elpreload-equivalence-test.el --- Strict OFF-vs-ON equivalence tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 twofaults

;; Author: twofaults <twofaults@example.invalid>
;; Assisted-by: Antigravity:gemini-4-neon
;; Assisted-by: Claude:claude-opus-5-5
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Strict OFF-vs-ON functional equivalence and diagnostics ERT tests.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'elpreload)
(require 'elpreload-build)
(require 'elpreload-diag)
(require 'elpreload-fixture)

(defconst elpreload-equiv-test--dotfiles-dir
  (or (getenv "ELPRELOAD_TEST_DOTFILES") "/work/etc/dotfiles/dot.emacs.d")
  "Read-only dotfiles fixture directory (ELPRELOAD_TEST_DOTFILES overrides).")

(defun elpreload-equiv-test--sample-snapshot ()
  "Return a minimal baseline snapshot plist for diff engine unit tests."
  (list
   :snapshot-version 1
   :emacs-version emacs-version
   :elpreload (list :booted nil :state 'missing :short-circuit-active nil)
   :features '("cl-lib" "dired" "subr-x")
   :auto-mode-alist '(("\\.el\\'" . "emacs-lisp-mode"))
   :interpreter-mode-alist '(("python" . "python-mode"))
   :hooks '((after-init-hook "my-init-fn")
            (emacs-startup-hook "my-startup-fn"))
   :minor-modes '((delete-selection-mode . t) (recentf-mode . t))
   :variables '((tab-width . 4) (indent-tabs-mode . nil))
   :keybindings '(("C-k" . "my--delete-line-no-send-to-ring"))
   :advices '((load) (ibuffer-update "my-ibuffer-refresh-groups"))
   :file-name-handler-count 3
   :load-path '("/a" "/b")
   :find-fn-samples '((leaf . "/a/leaf"))
   :function-kinds '(:native 10 :bytecode 50 :interpreted 0 :autoload 20)
   :warnings '("preexisting warning")
   :runtime-bench '(:list-map-ms 10.0 :regexp-match-ms 20.0)))

(ert-deftest elpreload-test-diag-diff-allows-only-elpreload-metadata ()
  (let* ((base (elpreload-equiv-test--sample-snapshot))
         (bundled (copy-tree base)))
    ;; Expected elpreload additions must NOT trigger a diff.
    (plist-put bundled :features
               '("cl-lib" "dired" "elpreload" "elpreload-build" "elpreload-diag" "subr-x"))
    (plist-put bundled :hooks
               '((after-init-hook "my-init-fn")
                 (emacs-startup-hook "my-startup-fn" "elpreload--remove-short-circuit")))
    (plist-put bundled :load-path '("/work/project/elpreload" "/a" "/b"))
    (plist-put bundled :elpreload '(:booted t :state valid :short-circuit-active nil))
    (let ((res (elpreload-diag--diff-snapshots base bundled)))
      (should (plist-get res :equivalent))
      (should (= (plist-get res :diff-count) 0))
      (should (equal (plist-get res :runtime-ratios)
                     '((:list-map-ms . 1.0) (:regexp-match-ms . 1.0)))))
    ;; Symmetric case: baseline has `elpreload-diag' (e.g. EMACS_NO_PRELOAD=1 run)
    ;; while bundled does not load `elpreload-build'.
    (let ((base2 (copy-tree base))
          (bundled2 (copy-tree base)))
      (plist-put base2 :features '("cl-lib" "dired" "elpreload" "elpreload-diag" "subr-x"))
      (plist-put bundled2 :features '("cl-lib" "dired" "elpreload" "subr-x"))
      (let ((res2 (elpreload-diag--diff-snapshots base2 bundled2)))
        (should (plist-get res2 :equivalent))
        (should (= (plist-get res2 :diff-count) 0))))))

(ert-deftest elpreload-test-diag-diff-detects-every-regression ()
  (let ((base (elpreload-equiv-test--sample-snapshot)))
    ;; 1. Missing feature
    (let ((b (copy-tree base)))
      (plist-put b :features '("cl-lib" "subr-x"))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 2. Extra non-elpreload feature
    (let ((b (copy-tree base)))
      (plist-put b :features '("cl-lib" "dired" "subr-x" "unexpected-feat"))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 3. auto-mode-alist mismatch
    (let ((b (copy-tree base)))
      (plist-put b :auto-mode-alist '(("\\.el\\'" . "text-mode")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 4. Hook missing
    (let ((b (copy-tree base)))
      (plist-put b :hooks '((after-init-hook) (emacs-startup-hook "my-startup-fn")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 4b. Hook order-only change: advisory by default, diff when strict-hook-order=t
    (let ((b (copy-tree base)))
      (plist-put b :hooks '((after-init-hook "fn-a" "fn-b")
                            (emacs-startup-hook "my-startup-fn")))
      (let ((b2 (copy-tree b)))
        (plist-put b2 :hooks '((after-init-hook "fn-b" "fn-a")
                               (emacs-startup-hook "my-startup-fn")))
        (let ((res-normal (elpreload-diag--diff-snapshots b b2 nil))
              (res-strict (elpreload-diag--diff-snapshots b b2 t)))
          (should (plist-get res-normal :equivalent))
          (should (= (plist-get res-normal :advisory-count) 1))
          (should-not (plist-get res-strict :equivalent)))))
    ;; 5. Minor mode flipped
    (let ((b (copy-tree base)))
      (plist-put b :minor-modes '((delete-selection-mode . nil) (recentf-mode . t)))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 6. Variable value changed
    (let ((b (copy-tree base)))
      (plist-put b :variables '((tab-width . 8) (indent-tabs-mode . nil)))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 7. Keybinding changed
    (let ((b (copy-tree base)))
      (plist-put b :keybindings '(("C-k" . "kill-line")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 8. Leaked load advice (must NOT be ignored even though named elpreload-*)
    (let ((b (copy-tree base)))
      (plist-put b :advices '((load "elpreload--load-short-circuit-advice")
                              (ibuffer-update "my-ibuffer-refresh-groups")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 9. Leaked short-circuit-active flag
    (let ((b (copy-tree base)))
      (plist-put b :elpreload '(:booted t :state valid :short-circuit-active t))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 10. file-name-handler-alist not restored
    (let ((b (copy-tree base)))
      (plist-put b :file-name-handler-count 0)
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 11. Missing load-path directory
    (let ((b (copy-tree base)))
      (plist-put b :load-path '("/a"))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 12. New warning introduced
    (let ((b (copy-tree base)))
      (plist-put b :warnings '("preexisting warning" "new elpreload warning"))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))
    ;; 13. find-function target changed
    (let ((b (copy-tree base)))
      (plist-put b :find-fn-samples '((leaf . "/wrong/leaf")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base b) :equivalent)))))

(ert-deftest elpreload-test-diag-inspect-and-profiler ()
  (let* ((sandbox (make-temp-file "elpreload-diag-test-" t))
         (elpreload-directory (expand-file-name "elpreload/" sandbox))
         (elpreload-diag--prof-events nil)
         (elpreload-diag--prof-active nil)
         (elpreload-diag--prof-load-count 0))
    (unwind-protect
        (progn
          (elpreload-diag-enable-startup-profiler)
          (should elpreload-diag--prof-active)
          (let ((f (expand-file-name "sample.el" sandbox)))
            (with-temp-file f (insert "(provide 'elpreload-diag-sample)\n"))
            (load f nil t t))
          (elpreload-diag-disable-startup-profiler)
          (should-not elpreload-diag--prof-active)
          (let ((sum (elpreload-diag-profile-summary 5)))
            (should (>= (plist-get sum :real-load-calls) 1))
            (should (listp (plist-get sum :by-category)))
            (should (listp (plist-get sum :top-loads))))
          (let ((buf (elpreload-diag-inspect-bundle)))
            (should (buffer-live-p buf))
            (with-current-buffer buf
              (should buffer-read-only))
            ;; Re-running inspect on read-only special-mode buffer must succeed.
            (should (eq (elpreload-diag-inspect-bundle) buf))
            (kill-buffer buf))
          ;; Interactive runtime-bench executes cleanly.
          (let ((b (call-interactively #'elpreload-diag-runtime-bench)))
            (should (numberp (plist-get b :list-map-ms))))
          ;; Interactive capture-snapshot renders *elpreload-snapshot* and can re-run cleanly.
          (let ((snap1 (call-interactively #'elpreload-diag-capture-snapshot))
                (snap2 (call-interactively #'elpreload-diag-capture-snapshot)))
            (should (plist-get snap1 :features))
            (should (plist-get snap2 :features))
            (let ((sbuf (get-buffer "*elpreload-snapshot*")))
              (should (buffer-live-p sbuf))
              (with-current-buffer sbuf
                (should buffer-read-only)
                (should (string-match-p "=== elpreload session snapshot ===" (buffer-string)))
                (should (string-match-p "elpreload-diag-write-snapshot" (buffer-string))))
              (kill-buffer sbuf)))
          ;; write-snapshot writes readable .eld, rejects directory, and compare-files renders *elpreload-diff*.
          (let ((snap-file (expand-file-name "out/test-snap.eld" sandbox)))
            (elpreload-diag-write-snapshot snap-file nil nil t)
            (should (file-exists-p snap-file))
            (let ((loaded (elpreload--read-sexp-file snap-file)))
              (should (plist-get loaded :features))
              (should (null (plist-get loaded :obarray))))
            (should-error (elpreload-diag-write-snapshot sandbox nil nil t)
                          :type 'user-error)
            (cl-letf (((symbol-function 'read-file-name)
                       (lambda (&rest _) snap-file)))
              (let ((d1 (call-interactively #'elpreload-diag-compare-files))
                    (d2 (call-interactively #'elpreload-diag-compare-files)))
                (should (plist-get d1 :equivalent))
                (should (plist-get d2 :equivalent))
                (let ((dbuf (get-buffer "*elpreload-diff*")))
                  (should (buffer-live-p dbuf))
                  (with-current-buffer dbuf
                    (should buffer-read-only)
                    (should (string-match-p "Equivalent: PASS" (buffer-string))))
                  (kill-buffer dbuf))))))
      (elpreload-diag-disable-startup-profiler)
      (ignore-errors (delete-directory sandbox t)))))

(defun elpreload-equiv-test--run-dotfiles-session (home-dir no-bundle-env snap-file json-file extra-post)
  "Run dotfiles startup with EMACS_NO_PRELOAD=NO-BUNDLE-ENV and save snapshot."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (process-environment
          (append (list (concat "HOME=" home-dir)
                        (concat "EMACS_NO_PRELOAD=" no-bundle-env))
                  process-environment))
         (code-str
          (format
           "(progn
              (require 'elpreload)
              (require 'elpreload-diag)
              (setq user-emacs-directory (expand-file-name \".emacs.d/\" (getenv \"HOME\")))
              (setq after-init-time nil)
              (setq native-comp-enable-subr-trampolines nil)
              (setq elpreload-auto-build-on-trace nil)
              (dolist (fn '(scroll-bar-mode tool-bar-mode))
                (unless (fboundp fn) (fset fn #'ignore)))
              (advice-add 'package-refresh-contents :override #'ignore)
              (advice-add 'package-install :override #'ignore)
              (advice-add 'server-start :override #'ignore)
              (elpreload-diag-enable-startup-profiler)
              (load (expand-file-name \"early-init.el\" user-emacs-directory) nil t t)
              (require 'package)
              (package-activate-all)
              (condition-case nil
                  (load (expand-file-name \"init.el\" user-emacs-directory) nil t t)
                (error nil))
              (dolist (f (file-expand-wildcards (expand-file-name \"mylisps/*.el\" user-emacs-directory)))
                (unless (or (string-match-p \"-theme\\\\.el\\\\'\" f)
                            (string-match-p \"altodo\\\\.el\\\\'\\\\|skk_conf\\\\.el\\\\'\" f))
                  (ignore-errors (load f nil t t))))
              (setq after-init-time (current-time))
              (ignore-errors (run-hooks 'after-init-hook))
              (ignore-errors (run-hooks 'emacs-startup-hook))
              (elpreload-diag-disable-startup-profiler)
              %s
              (elpreload-diag-write-snapshot %S t %S))"
           extra-post snap-file json-file))
         (out-buf (generate-new-buffer " *elpreload-equiv-child*")))
    (unwind-protect
        (let ((code (call-process emacs-bin nil out-buf nil
                                  "-Q" "--batch" "-L" lib-dir "--eval" code-str)))
          (cons code (with-current-buffer out-buf (buffer-string))))
      (when (buffer-live-p out-buf) (kill-buffer out-buf)))))

(ert-deftest elpreload-test-dotfiles-full-equivalence ()
  "Verify OFF (EMACS_NO_PRELOAD=1) and ON (EMACS_NO_PRELOAD=0) are functionally identical."
  (skip-unless (file-directory-p elpreload-equiv-test--dotfiles-dir))
  (let* ((sandbox (make-temp-file "elpreload-equiv-df-" t))
         (home (expand-file-name "home" sandbox))
         (dot-emacs (expand-file-name ".emacs.d" home))
         (init-file (expand-file-name "init.el" dot-emacs))
         (snap-trace (expand-file-name "snap-trace.eld" sandbox))
         (snap-off (expand-file-name "snap-off.eld" sandbox))
         (snap-on (expand-file-name "snap-on.eld" sandbox))
         (json-off (expand-file-name "snap-off.json" sandbox))
         (json-on (expand-file-name "snap-on.json" sandbox)))
    (unwind-protect
        (progn
          (make-directory home t)
          (elpreload-fixture-copy-dotfiles
           elpreload-equiv-test--dotfiles-dir dot-emacs)
          (with-temp-file (expand-file-name "per-init-after.el" dot-emacs) (insert ""))
          ;; Align any old-Emacs .elc files (e.g. Emacs 29.4 auto-compile.elc)
          ;; in the test copy to the running Emacs version so OFF vs ON compares
          ;; elpreload behavior rather than Emacs 29 vs 30 macro expansion diffs.
          (let* ((elpa-dirs (cl-remove-if-not
                             #'file-directory-p
                             (directory-files (expand-file-name "elpa" dot-emacs) t "\\`[^.]")))
                 (load-path (append elpa-dirs load-path))
                 (byte-compile-warnings nil)
                 (inhibit-message t))
            (dolist (pair (elpreload-diag-find-old-elcs dot-emacs))
              (let ((src (elpreload-build--resolve-source (car pair))))
                (when (and src (string-suffix-p ".el" src))
                  (ignore-errors (byte-compile-file src))))))
          ;; Insert drop-in 3 lines after (package-initialize).
          (let ((orig (with-temp-buffer (insert-file-contents init-file) (buffer-string))))
            (with-temp-file init-file
              (insert orig)
              (goto-char (point-min))
              (should (search-forward "(package-initialize)" nil t))
              (insert "\n  (require 'elpreload)\n  (elpreload-boot)\n")))
          ;; Step 1: Trace + build preload.elc
          (let ((r1 (elpreload-equiv-test--run-dotfiles-session
                     home "0" snap-trace nil
                     "(unless (elpreload-rebuild t) (error \"rebuild failed\"))")))
            (should (= (car r1) 0)))
          ;; Step 2: Baseline run (elpreload OFF via EMACS_NO_PRELOAD=1)
          (let ((r-off (elpreload-equiv-test--run-dotfiles-session
                        home "1" snap-off json-off "")))
            (should (= (car r-off) 0)))
          ;; Step 3: Bundled run (elpreload ON via EMACS_NO_PRELOAD=0)
          (let ((r-on (elpreload-equiv-test--run-dotfiles-session
                       home "0" snap-on json-on "")))
            (should (= (car r-on) 0)))
          ;; Step 4: Strict equivalence diff!
          (let ((eb (plist-get (elpreload--read-sexp-file snap-on) :elpreload)))
            ;; The ON run must have used the bundle; a silent fallback to
            ;; a normal startup would compare OFF with OFF.
            (should (eq (plist-get eb :state) 'valid))
            (should (> (plist-get eb :short-circuit-count) 0)))
          (let ((diff (elpreload-diag-compare-files snap-off snap-on)))
            (unless (plist-get diff :equivalent)
              (message "EQUIV_DIFFS: %S" (plist-get diff :diffs)))
            (should (plist-get diff :equivalent))
            (should (= (plist-get diff :diff-count) 0))
            (should (file-exists-p json-off))
            (should (file-exists-p json-on))
            (message "EQUIV_PASS: diffs=0 advisories=%d runtime-ratios=%S"
                     (plist-get diff :advisory-count)
                     (plist-get diff :runtime-ratios))))
      (ignore-errors (delete-directory sandbox t)))))

(ert-deftest elpreload-test-diag-obarray-detects-regressions ()
  "Verify full `obarray' diff detects function, mode, hook, keymap, and var drift."
  (let* ((ob-base (list :fbound-symbols '("fn-a" "fn-b")
                        :global-minor-modes '("mode-a" "mode-b")
                        :all-hooks '(("custom-hook" "h1" "h2"))
                        :all-keymaps '(("custom-mode-map" . "2:aaaa"))
                        :bound-vars '(("custom-var" . "42"))))
         (base (list :features '("a")
                     :auto-mode-alist nil :interpreter-mode-alist nil
                     :hooks nil :minor-modes nil :variables nil
                     :keybindings nil :advices nil :find-fn-samples nil
                     :file-name-handler-count 1 :load-path '("/x")
                     :obarray ob-base :warnings nil
                     :elpreload '(:short-circuit-active nil))))
    ;; Identical obarray passes.
    (should (plist-get (elpreload-diag--diff-snapshots base base) :equivalent))
    ;; Missing fbound symbol fails.
    (let* ((bad (copy-sequence base)))
      (plist-put bad :obarray (plist-put (copy-sequence ob-base)
                                         :fbound-symbols '("fn-a")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base bad) :equivalent)))
    ;; Extra fbound symbol (non-elpreload) fails.
    (let* ((bad (copy-sequence base)))
      (plist-put bad :obarray (plist-put (copy-sequence ob-base)
                                         :fbound-symbols '("fn-a" "fn-b" "fn-c")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base bad) :equivalent)))
    ;; Extra elpreload-* fbound symbol is allowed.
    (let* ((ok (copy-sequence base)))
      (plist-put ok :obarray (plist-put (copy-sequence ob-base)
                                        :fbound-symbols '("elpreload-extra" "fn-a" "fn-b")))
      (should (plist-get (elpreload-diag--diff-snapshots base ok) :equivalent)))
    ;; Missing global minor mode fails.
    (let* ((bad (copy-sequence base)))
      (plist-put bad :obarray (plist-put (copy-sequence ob-base)
                                         :global-minor-modes '("mode-a")))
      (should-not (plist-get (elpreload-diag--diff-snapshots base bad) :equivalent)))
    ;; Hook order swap is advisory by default, failure when strict.
    (let* ((swapped (copy-sequence base)))
      (plist-put swapped :obarray (plist-put (copy-sequence ob-base)
                                             :all-hooks '(("custom-hook" "h2" "h1"))))
      (let ((d-lax (elpreload-diag--diff-snapshots base swapped nil))
            (d-strict (elpreload-diag--diff-snapshots base swapped t)))
        (should (plist-get d-lax :equivalent))
        (should (= (plist-get d-lax :advisory-count) 1))
        (should-not (plist-get d-strict :equivalent))))
    ;; Keymap digest mismatch fails.
    (let* ((bad (copy-sequence base)))
      (plist-put bad :obarray (plist-put (copy-sequence ob-base)
                                         :all-keymaps '(("custom-mode-map" . "2:bbbb"))))
      (should-not (plist-get (elpreload-diag--diff-snapshots base bad) :equivalent)))
    ;; Arbitrary bound variable mismatch fails.
    (let* ((bad (copy-sequence base)))
      (plist-put bad :obarray (plist-put (copy-sequence ob-base)
                                         :bound-vars '(("custom-var" . "99"))))
      (should-not (plist-get (elpreload-diag--diff-snapshots base bad) :equivalent)))))

(ert-deftest elpreload-test-diag-canonical-values-and-missing-obarray ()
  "Long lists keep their length, timers need real slots, obarray must pair."
  (should-not (equal (elpreload-diag--canonicalize-obarray-val
                      (number-sequence 1 65) 3)
                     (elpreload-diag--canonicalize-obarray-val
                      (number-sequence 1 265) 3)))
  (let ((timer (run-at-time 3600 nil #'ignore)))
    (unwind-protect
        (should (equal (elpreload-diag--canonicalize-obarray-val timer 3)
                       "<timer>"))
      (cancel-timer timer)))
  (should-not (equal (elpreload-diag--canonicalize-obarray-val
                      (make-vector 10 0) 3)
                     "<timer>"))
  (let* ((base (list :features '("a") :load-path '("/x") :warnings nil
                     :obarray (list :fbound-symbols '("fn-a"))
                     :elpreload '(:short-circuit-active nil)))
         (no-ob (plist-put (copy-sequence base) :obarray nil)))
    (should (plist-get (elpreload-diag--diff-snapshots base base) :equivalent))
    (let* ((diff (elpreload-diag--diff-snapshots base no-ob))
           (entry (cl-find 'captured (plist-get diff :diffs)
                           :key (lambda (d) (plist-get d :key)))))
      (should-not (plist-get diff :equivalent))
      (should (eq (plist-get entry :baseline) t))
      (should (eq (plist-get entry :bundled) nil))
      (should (plist-get (elpreload-diag--diff-snapshots no-ob base)
                         :diffs))))
  ;; Exactly 64 elements are complete; the 65th is summarized.
  (should-not (string-match-p
               "\\.\\.\\." (elpreload-diag--canonicalize-obarray-val
                           (number-sequence 1 64) 3)))
  (should (string-suffix-p "...+1)" (elpreload-diag--canonicalize-obarray-val
                                     (number-sequence 1 65) 3)))
  (with-current-buffer (get-buffer-create "*Warnings*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (propertize "Warning (x): boom" 'face 'error))))
  (unwind-protect
      (let ((lines (elpreload-diag--capture-warnings)))
        (should (equal lines '("Warning (x): boom")))
        (should-not (text-properties-at 0 (car lines))))
    (kill-buffer "*Warnings*"))
  (elpreload-diag-enable-startup-profiler)
  (elpreload-diag-disable-startup-profiler)
  (should-not (advice-member-p #'elpreload-diag--prof-load-advice 'load))
  (should (elpreload-diag--obarray-ignore-var-p "pure-bytes-used"))
  (should-not (elpreload-diag--obarray-ignore-var-p "my-pure-bytes-used")))

(ert-deftest elpreload-test-diag-inspect-separates-excluded-modules ()
  "Files left out for an unknown macro are not listed as bundled."
  (let* ((dir (make-temp-file "elpreload-inspect-" t))
         (elpreload-directory (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (elpreload--write-sexp-atomic
           (elpreload--path "manifest.eld")
           (list :modules (list (list :source "/s/kept.el" :size 1)
                                (list :source "/s/left-out.el" :size 2
                                      :excluded 'macro))))
          (with-current-buffer (elpreload-diag-inspect-bundle)
            (unwind-protect
                (let ((text (buffer-string)))
                  (should (string-match-p "Module count    : 1\n" text))
                  (should (string-match-p
                           "1\\..*kept\\.el\n\n--- Loaded from disk" text))
                  (should (string-match-p
                           "Loaded from disk.*\n +/s/left-out\\.el" text)))
              (kill-buffer)))
          ;; Nothing left out: no such section.
          (elpreload--write-sexp-atomic
           (elpreload--path "manifest.eld")
           (list :modules (list (list :source "/s/kept.el" :size 1))))
          (with-current-buffer (elpreload-diag-inspect-bundle)
            (unwind-protect
                (should-not (string-match-p "Loaded from disk" (buffer-string)))
              (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest elpreload-test-category-a-mid-init-setq-preserved-automatically ()
  "Verify Lazy-Thunk Bundling preserves Category A (mid-init `setq' / `:custom'
dependencies like `ddskk' and `treemacs') with ZERO exclusions and ZERO diffs."
  (let* ((sandbox (make-temp-file "elpreload-cex-" t))
         (home (expand-file-name "home" sandbox))
         (ued (expand-file-name ".emacs.d" home))
         (lisp-dir (expand-file-name "lisp" ued))
         (init-f (expand-file-name "init.el" ued))
         (mod-ok (expand-file-name "tmod-cex-ok.el" lisp-dir))
         (mod-dep (expand-file-name "tmod-cex-dep.el" lisp-dir))
         (mod-auto (expand-file-name "tmod-cex-auto.el" lisp-dir))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload"))))
    (unwind-protect
        (progn
          (make-directory lisp-dir t)
          (with-temp-file mod-ok
            (insert ";;; -*- lexical-binding: t; -*-\n(defvar tmod-cex-ok-val 'ok)\n(provide 'tmod-cex-ok)\n"))
          (with-temp-file mod-dep
            (insert ";;; -*- lexical-binding: t; -*-\n(defvar tmod-cex-captured (bound-and-true-p tmod-cex-prefix))\n(provide 'tmod-cex-dep)\n"))
          (with-temp-file mod-auto
            (insert ";;; -*- lexical-binding: t; -*-\n(defvar tmod-cex-auto-captured (bound-and-true-p tmod-cex-auto-cfg))\n(defun tmod-cex-auto-cmd () tmod-cex-auto-captured)\n(provide 'tmod-cex-auto)\n"))
          (cl-labels
              ((run-session (no-bundle snap-out extra-post)
                 (let ((process-environment
                        (append (list (concat "HOME=" home)
                                      (concat "EMACS_NO_PRELOAD=" no-bundle))
                                process-environment))
                       (code-str
                        (format
                         "(progn
                            (setq user-emacs-directory %S)
                            (setq user-init-file %S)
                            (setq after-init-time nil)
                            (require 'elpreload)
                            (require 'elpreload-diag)
                            (setq elpreload-directory (expand-file-name \"elpreload/\" user-emacs-directory))
                            (setq elpreload-auto-build-on-trace nil)
                            (load %S nil t t)
                            (setq after-init-time (current-time))
                            (run-hooks 'emacs-startup-hook)
                            %s
                            (when %S (elpreload-diag-write-snapshot %S nil nil)))"
                         ued init-f init-f extra-post snap-out snap-out)))
                   (should (= 0 (call-process emacs-bin nil nil nil
                                              "-Q" "--batch" "-L" lib-dir
                                              "--eval" code-str))))))
            ;; init.el calls (elpreload-boot), then sets mid-init variables BEFORE
            ;; requiring mod-dep AND before invoking C-autoloaded tmod-cex-auto-cmd.
            (with-temp-file init-f
              (insert (format "(add-to-list 'load-path %S)
(autoload 'tmod-cex-auto-cmd \"tmod-cex-auto\")
(elpreload-boot)
(require 'tmod-cex-ok)
(defvar tmod-cex-prefix nil)
(setq tmod-cex-prefix 'from-mid-init)
(require 'tmod-cex-dep)
(defvar tmod-cex-auto-cfg nil)
(setq tmod-cex-auto-cfg 'auto-mid-init)
(defvar tmod-cex-auto-result (tmod-cex-auto-cmd))
" lisp-dir)))
            ;; ZERO exclusions: build bundle, compare OFF vs ON -> 0 diffs & 0 advisories!
            (let ((snap-off (expand-file-name "off1.eld" sandbox))
                  (snap-on (expand-file-name "on1.eld" sandbox)))
              (run-session "0" nil "(unless (elpreload-rebuild t) (error \"build1 failed\"))")
              (run-session "1" snap-off "")
              (run-session "0" snap-on "")
              (let ((diff (elpreload-diag-compare-files snap-off snap-on))
                    (on-data (elpreload--read-sexp-file snap-on)))
                (should (plist-get diff :equivalent))
                (should (= (plist-get diff :diff-count) 0))
                (should (= (plist-get diff :advisory-count) 0))
                ;; All 3 modules (require + require + C autoload) served from memory!
                (should (= (plist-get (plist-get on-data :elpreload) :short-circuit-count) 3))))))
      (ignore-errors (delete-directory sandbox t)))))

(ert-deftest elpreload-test-diag-anonymous-fn-normalization ()
  "Verify interpreted/bytecode/anonymous-native functions normalize identically
while real symbol or binding differences still fail."
  (let* ((interp-fn (eval '(lambda (x) (+ x 1)) nil))
         (bc-fn (byte-compile (lambda (x) (+ x 1))))
         (km-a (let ((m (make-sparse-keymap)))
                 (define-key m (kbd "a") interp-fn)
                 (define-key m (kbd "b") #'forward-char)
                 m))
         (km-b (let ((m (make-sparse-keymap)))
                 (define-key m (kbd "a") bc-fn)
                 (define-key m (kbd "b") #'forward-char)
                 m))
         (km-diff (let ((m (make-sparse-keymap)))
                    (define-key m (kbd "a") bc-fn)
                    (define-key m (kbd "b") #'backward-char)
                    m)))
    (should (string= (elpreload-diag--canonicalize-obarray-val interp-fn 3) "<fn>"))
    (should (string= (elpreload-diag--canonicalize-obarray-val bc-fn 3) "<fn>"))
    (should (string= (elpreload-diag--keymap-digest km-a)
                     (elpreload-diag--keymap-digest km-b)))
    (should-not (string= (elpreload-diag--keymap-digest km-a)
                         (elpreload-diag--keymap-digest km-diff)))))

(provide 'elpreload-equivalence-test)
;;; elpreload-equivalence-test.el ends here
