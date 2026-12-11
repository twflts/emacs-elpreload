;;; elpreload-scale-test.el --- Large-scale use-package/leaf & isolation tests -*- lexical-binding: t; -*-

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

;; Large-scale 100-package use-package/leaf and eval-harness isolation tests.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'elpreload)
(require 'elpreload-build)
(require 'elpreload-diag)
(require 'json)

(defvar native-comp-eln-load-path)
(defvar package-quickstart-file)

(defconst elpreload-scale-test--leaf-elpa-dir
  (expand-file-name "elpa" (or (getenv "ELPRELOAD_TEST_DOTFILES")
                               "/work/etc/dotfiles/dot.emacs.d"))
  "Optional elpa dir containing real `leaf' for scale tests.
The parent directory comes from ELPRELOAD_TEST_DOTFILES when set.")

(defun elpreload-scale-test--find-leaf-dirs ()
  "Return load-path dirs for real `leaf' and `leaf-keywords' if available."
  (when (file-directory-p elpreload-scale-test--leaf-elpa-dir)
    (let ((dirs (cl-remove-if-not
                 (lambda (d)
                   (and (file-directory-p d)
                        (string-match-p "/leaf\\(?:-keywords\\)?-[0-9]" d)))
                 (directory-files elpreload-scale-test--leaf-elpa-dir t "\\`[^.]"))))
      (when (>= (length dirs) 1) dirs))))

(defun elpreload-scale-test--load-probe ()
  "Load `scripts/eval-probe.el' of the library under test."
  (load (expand-file-name "scripts/eval-probe.el"
                          (file-name-directory (locate-library "elpreload")))
        nil t t))

(defun elpreload-scale-test--tree-sha256 (root)
  "Return sorted alist of (REL-PATH . SHA256) for all regular files under ROOT."
  (let* ((root-dir (file-name-as-directory (expand-file-name root)))
         (files (directory-files-recursively root-dir "." nil))
         (entries nil))
    (dolist (f files)
      (when (and (file-regular-p f) (not (file-symlink-p f)))
        (let ((rel (file-relative-name f root-dir))
              (hash (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally f)
                      (secure-hash 'sha256 (current-buffer)))))
          (push (cons rel hash) entries))))
    (sort entries (lambda (a b) (string-lessp (car a) (car b))))))

(defun elpreload-scale-test--assert-json-no-ci-dup-keys (json-file)
  "Verify JSON-FILE parses cleanly with zero case-insensitive duplicate keys.
This guarantees Windows PowerShell `ConvertFrom-Json' compatibility.
`json-read' with alist objects keeps every pair, so duplicates stay visible."
  (let ((data (with-temp-buffer
                (let ((coding-system-for-read 'utf-8))
                  (insert-file-contents json-file))
                (let ((json-object-type 'alist)
                      (json-array-type 'list)
                      (json-key-type 'string))
                  (json-read))))
        (dups nil))
    (cl-labels
        ((walk (node)
           (cond
            ((and (consp node) (consp (car node)) (stringp (caar node)))
             (let ((seen (make-hash-table :test #'equal)))
               (dolist (pair node)
                 (let ((key (downcase (car pair))))
                   (when (gethash key seen) (push (car pair) dups))
                   (puthash key t seen))
                 (walk (cdr pair)))))
            ((consp node) (mapc #'walk node)))))
      (walk data))
    (should (equal (list json-file nil) (list json-file dups)))))

(ert-deftest elpreload-test-large-use-package-and-leaf-equivalence ()
  "Verify 100-package diverse `use-package' + `leaf' config has diffs=0 across
full `obarray', preserves deferred autoloads, :after chains, :bind, :hook,
:custom, .el/.elc/.el.gz mix, and produces PowerShell-safe JSON."
  (let* ((sandbox (make-temp-file "elpreload-scale-" t))
         (home (expand-file-name "home" sandbox))
         (ued (expand-file-name ".emacs.d" home))
         (pkg-dir (expand-file-name "site-pkgs" ued))
         (init-f (expand-file-name "init.el" ued))
         (leaf-dirs (elpreload-scale-test--find-leaf-dirs))
         (has-leaf (not (null leaf-dirs)))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload"))))
    (unwind-protect
        (progn
          (make-directory pkg-dir t)
          ;; Shared base library (diamond dependency).
          (with-temp-file (expand-file-name "sc-common-base.el" pkg-dir)
            (insert ";;; -*- lexical-binding: t; -*-\n"
                    "(defvar sc-common-counter 0)\n"
                    "(defun sc-common-bump (n) (setq sc-common-counter (+ sc-common-counter n)))\n"
                    "(provide 'sc-common-base)\n"))
          ;; Generate 100 diverse packages:
          ;;   01..30: eager (:demand/:require), diamond dep, minor-mode, keymap, hook
          ;;   31..60: deferred (:defer + :commands), must NOT enter bundle
          ;;   61..80: :bind + :hook + :custom
          ;;   81..90: :after chains (5 eager chains + 5 deferred chains)
          ;;   91..100: :init + :config + mixed .elc / .el.gz
          (dotimes (idx 100)
            (let* ((n (1+ idx))
                   (name (format "sc-pkg-%03d" n))
                   (file (expand-file-name (concat name ".el") pkg-dir)))
              (with-temp-file file
                (insert ";;; -*- lexical-binding: t; -*-\n")
                (when (<= n 30)
                  (insert "(require 'sc-common-base)\n"
                          (format "(sc-common-bump %d)\n" n)))
                (insert (format "(defgroup %s nil \"Group %d\" :group 'tools)\n" name n)
                        (format "(defcustom %s-opt %d \"Opt\" :type 'integer :group '%s)\n" name n name)
                        (format "(defvar %s-map (let ((m (make-sparse-keymap))) (define-key m (kbd \"C-c %d\") #'%s-cmd) m))\n"
                                name (mod n 10) name)
                        (format "(defvar %s-after-fired nil)\n" name)
                        (format "(defun %s-cmd () (interactive) (list '%s %s-opt))\n" name name name))
                (when (<= n 15)
                  (insert (format "(define-minor-mode %s-mode \"Mode %d\" :global t :init-value nil :lighter \" S%d\")\n"
                                  name n n)))
                (insert (format "(provide '%s)\n" name)))
              ;; Byte-compile every 3rd eager package and gzip packages 96..100.
              (cond
               ((and (<= n 30) (= (mod n 3) 0))
                (let ((load-path (cons pkg-dir load-path))
                      (byte-compile-warnings nil))
                  (byte-compile-file file)))
               ((>= n 96)
                (let ((gz (concat file ".gz")))
                  (let ((auto-compression-mode t))
                    (with-temp-file gz
                      (insert-file-contents file))
                    (delete-file file)))))))

          ;; Build realistic init.el with both `use-package' and `leaf'.
          (with-temp-file init-f
            (insert ";;; -*- lexical-binding: t; -*-\n")
            (insert (format "(add-to-list 'load-path %S)\n" pkg-dir))
            (dolist (d leaf-dirs)
              (insert (format "(add-to-list 'load-path %S)\n" d)))
            (insert "(require 'use-package)\n")
            (when has-leaf
              (insert "(require 'leaf)\n"))
            (insert "(require 'elpreload)\n(elpreload-boot)\n\n")
            (dotimes (idx 100)
              (let* ((n (1+ idx))
                     (name (format "sc-pkg-%03d" n))
                     (use-leaf (and has-leaf (= (mod n 2) 0))))
                (cond
                 ;; 1..30: eager
                 ((<= n 30)
                  (if use-leaf
                      (insert (format "(leaf %s :require t :config %s)\n"
                                      name
                                      (if (<= n 15) (format "(%s-mode 1)" name) "nil")))
                    (insert (format "(use-package %s :demand t :config %s)\n"
                                    name
                                    (if (<= n 15) (format "(%s-mode 1)" name) "nil")))))
                 ;; 31..60: deferred via :commands
                 ((<= n 60)
                  (if use-leaf
                      (insert (format "(leaf %s :commands (%s-cmd))\n" name name))
                    (insert (format "(use-package %s :defer t :commands (%s-cmd))\n" name name))))
                 ;; 61..80: :bind + :hook + :custom
                 ((<= n 80)
                  (let ((key (format "C-c t %02d" (- n 60))))
                    (if use-leaf
                        (insert (format "(leaf %s :require t :custom ((%s-opt . %d)) :hook ((prog-mode-hook . %s-cmd)) :bind ((%S . %s-cmd)))\n"
                                        name name (+ n 100) name key name))
                      (insert (format "(use-package %s :demand t :custom (%s-opt %d) :hook (prog-mode . %s-cmd) :bind (%S . %s-cmd))\n"
                                      name name (+ n 100) name key name)))))
                 ;; 81..85: :after eager packages (1..5)
                 ((<= n 85)
                  (let ((dep (format "sc-pkg-%03d" (- n 80))))
                    (insert (format "(use-package %s :after %s :config (setq %s-after-fired 'eager-ok))\n"
                                    name dep name))))
                 ;; 86..90: :after deferred packages (31..35) -> must stay deferred!
                 ((<= n 90)
                  (let ((dep (format "sc-pkg-%03d" (- n 55))))
                    (insert (format "(use-package %s :after %s :config (setq %s-after-fired 'deferred-ok))\n"
                                    name dep name))))
                 ;; 91..100: :init + :config (including .el.gz 96..100)
                 (t
                  (insert (format "(use-package %s :demand t :init (defvar %s-init-ran t) :config (setq %s-opt %d))\n"
                                  name name name (+ n 500))))))))

          (let ((snap-off (expand-file-name "snap-off.eld" sandbox))
                (json-off (expand-file-name "snap-off.json" sandbox))
                (snap-on (expand-file-name "snap-on.eld" sandbox))
                (json-on (expand-file-name "snap-on.json" sandbox))
                (diff-json (expand-file-name "diff.json" sandbox))
                (post-off (expand-file-name "post-off.eld" sandbox))
                (post-on (expand-file-name "post-on.eld" sandbox)))
            (cl-labels
                ((run-one (no-bundle snap json post-out extra)
                   (let* ((process-environment
                           (append (list (concat "HOME=" home)
                                         (concat "EMACS_NO_PRELOAD=" no-bundle))
                                   process-environment))
                          (code
                           (format
                            "(progn
                               (setq user-emacs-directory %S user-init-file %S after-init-time nil)
                               (require 'elpreload)
                               (require 'elpreload-diag)
                               (setq elpreload-directory (expand-file-name \"elpreload/\" user-emacs-directory)
                                     elpreload-auto-build-on-trace nil)
                               (elpreload-diag-enable-startup-profiler)
                               (let ((disk-loads 0))
                                 (add-hook 'after-load-functions
                                           (lambda (file)
                                             (unless (or (bound-and-true-p elpreload--loading-bundle)
                                                         (and (boundp 'elpreload--current-mem-load)
                                                              elpreload--current-mem-load
                                                              (equal file elpreload--current-mem-load)))
                                               (setq disk-loads (1+ disk-loads)))))
                                 (load %S nil t t)
                                 (setq after-init-time (current-time))
                                 (run-hooks 'after-init-hook)
                                 (run-hooks 'emacs-startup-hook)
                                 (elpreload-diag-disable-startup-profiler)
                                 %s
                                 (when %S (elpreload-diag-write-snapshot %S nil %S))
                                 (when %S
                                   ;; Verify deferred packages are still NOT loaded, then trigger them!
                                   (let* ((pre-31 (featurep 'sc-pkg-031))
                                          (pre-86 (featurep 'sc-pkg-086))
                                          (cmd-res (sc-pkg-031-cmd))
                                          (post-31 (featurep 'sc-pkg-031))
                                          (post-86 (featurep 'sc-pkg-086))
                                          (fired-81 sc-pkg-081-after-fired)
                                          (fired-86 (and (boundp 'sc-pkg-086-after-fired)
                                                         sc-pkg-086-after-fired)))
                                     (elpreload--write-sexp-atomic
                                      %S
                                      (list :pre-31 pre-31 :pre-86 pre-86
                                            :cmd-res cmd-res
                                            :post-31 post-31 :post-86 post-86
                                            :fired-81 fired-81 :fired-86 fired-86
                                            :counter sc-common-counter
                                            :disk-loads disk-loads
                                            :bundled-count elpreload--bundle-file-count))))))"
                            ued init-f init-f extra snap snap json post-out post-out))
                          (buf (generate-new-buffer " *scale-child*")))
                     (unwind-protect
                         (let ((rc (call-process emacs-bin nil buf nil
                                                 "-Q" "--batch" "-L" lib-dir "--eval" code)))
                           (unless (= rc 0)
                             (ert-fail (format "scale child failed (%d): %s"
                                               rc (with-current-buffer buf (buffer-string))))))
                       (when (buffer-live-p buf) (kill-buffer buf))))))
              ;; 1. Trace & build
              (run-one "0" nil nil nil "(unless (elpreload-rebuild t) (error \"build failed\"))")
              ;; 2. OFF & ON full runs
              (run-one "1" snap-off json-off post-off "")
              (run-one "0" snap-on json-on post-on "")
              ;; 3. Strict full obarray equivalence check
              (let ((eb (plist-get (elpreload--read-sexp-file snap-on) :elpreload)))
                ;; The ON run must have used the bundle; a silent fallback to
                ;; a normal startup would compare OFF with OFF.
                (should (eq (plist-get eb :state) 'valid))
                (should (> (plist-get eb :short-circuit-count) 0)))
              (let ((diff (elpreload-diag-compare-files snap-off snap-on diff-json)))
                (unless (plist-get diff :equivalent)
                  (message "SCALE_DIFFS: %S" (plist-get diff :diffs)))
                (should (plist-get diff :equivalent))
                (should (= (plist-get diff :diff-count) 0)))
              ;; 4. Verify PowerShell-compatible JSON (zero case-insensitive duplicate keys)
              (elpreload-scale-test--assert-json-no-ci-dup-keys json-off)
              (elpreload-scale-test--assert-json-no-ci-dup-keys json-on)
              (elpreload-scale-test--assert-json-no-ci-dup-keys diff-json)
              ;; 5. Verify post-startup deferred autoloads & :after chains match identically
              (let ((po (elpreload--read-sexp-file post-off))
                    (pn (elpreload--read-sexp-file post-on)))
                (should-not (plist-get po :pre-31))
                (should-not (plist-get pn :pre-31))
                (should-not (plist-get po :pre-86))
                (should-not (plist-get pn :pre-86))
                (should (equal (plist-get po :cmd-res) '(sc-pkg-031 31)))
                (should (equal (plist-get pn :cmd-res) '(sc-pkg-031 31)))
                (should (plist-get po :post-31))
                (should (plist-get pn :post-31))
                (should (plist-get po :post-86))
                (should (plist-get pn :post-86))
                (should (eq (plist-get po :fired-81) 'eager-ok))
                (should (eq (plist-get pn :fired-81) 'eager-ok))
                (should (eq (plist-get po :fired-86) 'deferred-ok))
                (should (eq (plist-get pn :fired-86) 'deferred-ok))
                (should (= (plist-get po :counter) (plist-get pn :counter)))
                ;; Bundled real disk loads must drop drastically (>80% reduction).
                (let ((off-loads (plist-get po :disk-loads))
                      (on-loads (plist-get pn :disk-loads)))
                  (should (> off-loads 60))
                  (should (< on-loads (/ off-loads 3)))
                  (message "SCALE_100_PASS: leaf=%S bundled=%d disk-loads=%d->%d diffs=0"
                           has-leaf (plist-get pn :bundled-count) off-loads on-loads))))))
      (ignore-errors (delete-directory sandbox t)))))

(ert-deftest elpreload-test-eval-harness-zero-pollution ()
  "Verify `scripts/eval-harness.el' with isolated `ELPRELOAD_DIR' and
`ELPRELOAD_EVAL_STATE_DIR' leaves user's `.emacs.d/' 100% untouched (0 bytes modified)."
  (let* ((sandbox (make-temp-file "elpreload-harness-iso-" t))
         (home (expand-file-name "home" sandbox))
         (ued (expand-file-name ".emacs.d" home))
         (lisp-dir (expand-file-name "lisp" ued))
         (init-f (expand-file-name "init.el" ued))
         (live-bundle (expand-file-name "elpreload/preload.elc" ued))
         (temp-out (expand-file-name "temp-eval-out" sandbox))
         (iso-bundle-dir (expand-file-name "elpreload" temp-out))
         (iso-state-dir (expand-file-name "emacs-state" temp-out))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (harness (expand-file-name "scripts/eval-harness.el" lib-dir)))
    (unwind-protect
        (progn
          (make-directory lisp-dir t)
          (make-directory (file-name-directory live-bundle) t)
          (make-directory iso-bundle-dir t)
          (make-directory iso-state-dir t)
          ;; Pre-existing user bundle sentinel (must NOT be modified!).
          (with-temp-file live-bundle (insert "LIVE-USER-BUNDLE-DO-NOT-TOUCH\n"))
          (with-temp-file (expand-file-name "h-mod-1.el" lisp-dir)
            (insert ";;; -*- lexical-binding: t; -*-\n(defvar h-mod-1-val 123)\n(provide 'h-mod-1)\n"))
          (with-temp-file init-f
            (insert (format "(add-to-list 'load-path %S)\n(require 'elpreload)\n(elpreload-boot)\n(require 'h-mod-1)\n(recentf-mode 1)\n(savehist-mode 1)\n"
                            lisp-dir)))
          ;; Fingerprint user's entire .emacs.d BEFORE running evaluation.
          (let ((before-fp (elpreload-scale-test--tree-sha256 ued)))
            (cl-labels
                ((run-harness (no-bundle build snap json no-obarray)
                   (let ((process-environment
                          (append
                           (list (concat "HOME=" home)
                                 (concat "EMACS_NO_PRELOAD=" no-bundle)
                                 (concat "ELPRELOAD_DIR=" iso-bundle-dir)
                                 (concat "ELPRELOAD_EVAL_MODE=batch")
                                 (concat "ELPRELOAD_EVAL_STATE_DIR=" iso-state-dir)
                                 (concat "ELPRELOAD_EVAL_BUILD=" (if build "1" "0"))
                                 (concat "ELPRELOAD_EVAL_NO_OBARRAY=" (if no-obarray "1" "0"))
                                 (concat "ELPRELOAD_EVAL_OUT_SNAP=" (or snap ""))
                                 (concat "ELPRELOAD_EVAL_OUT_JSON=" (or json ""))
                                 "ELPRELOAD_DIAG_PROFILE=1")
                           process-environment))
                         (buf (generate-new-buffer " *h-iso*")))
                     (unwind-protect
                         (let ((rc (call-process emacs-bin nil buf nil
                                                 "--init-directory" ued
                                                 "-Q" "--batch"
                                                 "-L" lib-dir
                                                 "-l" harness
                                                 "-f" "elpreload-eval-harness-batch")))
                           (unless (= rc 0)
                             (ert-fail (format "harness failed (%d): %s"
                                               rc (with-current-buffer buf (buffer-string))))))
                       (when (buffer-live-p buf) (kill-buffer buf))))))
              (let ((snap-off (expand-file-name "snap-off.eld" temp-out))
                    (json-off (expand-file-name "snap-off.json" temp-out))
                    (snap-on (expand-file-name "snap-on.eld" temp-out))
                    (json-on (expand-file-name "snap-on.json" temp-out))
                    (diff-json (expand-file-name "diff.json" temp-out)))
                ;; Prep build -> timing runs -> full snapshot runs -> CLI diff
                (run-harness "0" t nil (expand-file-name "prep.json" temp-out) t)
                (run-harness "1" nil nil (expand-file-name "t-off.json" temp-out) t)
                (run-harness "0" nil nil (expand-file-name "t-on.json" temp-out) t)
                (run-harness "1" nil snap-off json-off nil)
                (run-harness "0" nil snap-on json-on nil)
                ;; Isolated bundle was created under temp-out, NOT under user's .emacs.d.
                (should (file-exists-p (expand-file-name "preload.elc" iso-bundle-dir)))
                (let ((eb (plist-get (elpreload--read-sexp-file snap-on) :elpreload)))
                  ;; The ON run must have used the bundle; a silent fallback to
                  ;; a normal startup would compare OFF with OFF.
                  (should (eq (plist-get eb :state) 'valid))
                  (should (> (plist-get eb :short-circuit-count) 0)))
                (let ((diff (elpreload-diag-compare-files snap-off snap-on diff-json)))
                  (should (plist-get diff :equivalent)))
                (elpreload-scale-test--assert-json-no-ci-dup-keys json-off)
                (elpreload-scale-test--assert-json-no-ci-dup-keys json-on)
                (elpreload-scale-test--assert-json-no-ci-dup-keys diff-json)))
            ;; Assert user's .emacs.d is 100% bit-for-bit UNCHANGED (0 added, 0 modified)!
            (let ((after-fp (elpreload-scale-test--tree-sha256 ued)))
              (should (equal before-fp after-fp)))))
      (ignore-errors (delete-directory sandbox t)))))

(ert-deftest elpreload-test-probe-json-string-round-trip ()
  "Probe JSON strings survive quotes, backslashes, and control characters."
  (elpreload-scale-test--load-probe)
  (let ((text "(error \"C:\\tmp\\x\")\nline2\ttab\r\f end ユニコード"))
    (should (equal (json-read-from-string (elpreload-probe--json-str text))
                   text))))

(ert-deftest elpreload-test-probe-searches-real-eln-cache ()
  "The probe keeps its isolated cache first and adds the real one second."
  (elpreload-scale-test--load-probe)
  (let* ((user-emacs-directory "/real/emacs.d/")
         (real "/real/emacs.d/eln-cache/"))
    (let ((native-comp-eln-load-path (list "/iso/" "/system/")))
      (elpreload-probe--search-real-eln-cache)
      (should (equal native-comp-eln-load-path (list "/iso/" real "/system/")))
      ;; Already present: unchanged.
      (elpreload-probe--search-real-eln-cache)
      (should (equal native-comp-eln-load-path (list "/iso/" real "/system/"))))
    ;; Without native compilation support there is nothing to adjust.
    (let ((native-comp-eln-load-path nil))
      (elpreload-probe--search-real-eln-cache)
      (should-not native-comp-eln-load-path))))

(ert-deftest elpreload-test-controlled-vanilla-vs-bundled-full-phases ()
  "Verify true controlled experiment (Vanilla 0 lines vs overlay Bundled ON):
- Live user `.emacs.d/' has ZERO elpreload lines and stays 100% bit-identical.
- Vanilla pure timing run NEVER loads `elpreload'.
- All 7 startup phases are captured as non-negative ms values.
- Full profile captures BOTH `require' and `load' with self-ms <= total-ms.
- Full `obarray' equivalence between Vanilla and Bundled ON yields diffs=0."
  (let* ((sandbox (make-temp-file "elpreload-ctrl-exp-" t))
         (home (expand-file-name "home" sandbox))
         (ued (expand-file-name ".emacs.d" home))
         (repo-dir (expand-file-name "repo" sandbox))
         (mylisps (expand-file-name "mylisps" ued))
         (pkgs (expand-file-name "pkgs" ued))
         (temp-out (expand-file-name "temp-eval" sandbox))
         (iso-bundle (expand-file-name "elpreload" temp-out))
         (iso-state (expand-file-name "emacs-state" temp-out))
         (ov-vanilla (expand-file-name "overlay-vanilla" temp-out))
         (ov-bundled (expand-file-name "overlay-bundled" temp-out))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (probe-file (expand-file-name "scripts/eval-probe.el" lib-dir)))
    (unwind-protect
        (progn
          (dolist (d (list repo-dir mylisps pkgs iso-bundle iso-state ov-vanilla ov-bundled))
            (make-directory d t))
          ;; Create user packages (require) + symlinked mylisp (direct load).
          (dotimes (i 12)
            (let ((n (1+ i)))
              (with-temp-file (expand-file-name (format "ce-pkg-%02d.el" n) pkgs)
                (insert (format ";;; -*- lexical-binding: t; -*-\n(defvar ce-pkg-%02d-v %d)\n(defun ce-pkg-%02d-fn () ce-pkg-%02d-v)\n(provide 'ce-pkg-%02d)\n"
                                n n n n n)))))
          (let ((real-ml (expand-file-name "real-my.el" repo-dir))
                (link-ml (expand-file-name "linked-my.el" mylisps)))
            (with-temp-file real-ml
              (insert ";;; -*- lexical-binding: t; -*-\n(defvar ce-my-linked 'ok)\n(provide 'ce-my-linked)\n"))
            (make-symbolic-link real-ml link-ml))
          ;; Live user early-init.el and init.el (ZERO elpreload lines!).
          (with-temp-file (expand-file-name "early-init.el" ued)
            (insert "(setq package-enable-at-startup nil)\n"))
          (let ((orig-init
                 (concat
                  ";;; -*- lexical-binding: t; -*-\n"
                  ;; Standard leaf boilerplate that sets user-emacs-directory from load-file-name!
                  "(eval-and-compile\n"
                  "  (when (or load-file-name byte-compile-current-file)\n"
                  "    (setq user-emacs-directory\n"
                  "          (expand-file-name (file-name-directory (or load-file-name byte-compile-current-file))))))\n"
                  (format "(add-to-list 'load-path %S)\n" pkgs)
                  "(dotimes (i 12) (require (intern (format \"ce-pkg-%02d\" (1+ i)))))\n"
                  "(dolist (f (file-expand-wildcards (expand-file-name \"mylisps/*.el\" user-emacs-directory)))\n"
                  "  (load f nil t t))\n"
                  "(recentf-mode 1)\n(savehist-mode 1)\n")))
            (with-temp-file (expand-file-name "init.el" ued)
              (insert orig-init))
            ;; Build %TEMP% overlay-vanilla and overlay-bundled (mirroring eval-windows.ps1).
            ;; Overlay files carry the cookie like eval-windows.ps1 writes them;
            ;; Emacs 31 warns about missing cookies with group-specific paths.
            (let ((early-wrap (format ";;; -*- lexical-binding: t; -*-\n(load %S nil t t)\n(elpreload-probe-begin-early %S)\n"
                                      probe-file ued))
                  (van-init (expand-file-name "init-vanilla.el" ov-vanilla))
                  (bun-init (expand-file-name "init-bundled.el" ov-bundled)))
              (with-temp-file (expand-file-name "early-init.el" ov-vanilla) (insert early-wrap))
              (with-temp-file (expand-file-name "early-init.el" ov-bundled) (insert early-wrap))
              (with-temp-file van-init (insert orig-init))
              (with-temp-file bun-init
                ;; Keep the cookie on line 1, as eval-windows.ps1 does.
                (insert (format ";;; -*- lexical-binding: t; -*-\n(add-to-list 'load-path %S)\n(require 'elpreload)\n(elpreload-boot)\n%s"
                                lib-dir orig-init)))
              (with-temp-file (expand-file-name "init.el" ov-vanilla)
                (insert (format ";;; -*- lexical-binding: t; -*-\n(elpreload-probe-run-init %S)\n" van-init)))
              (with-temp-file (expand-file-name "init.el" ov-bundled)
                (insert (format ";;; -*- lexical-binding: t; -*-\n(elpreload-probe-run-init %S)\n" bun-init)))))

          ;; Fingerprint live user .emacs.d BEFORE running controlled experiment.
          (let ((before-fp (elpreload-scale-test--tree-sha256 ued)))
            (cl-labels
                ((run-ov (ov-dir timing-only profile build snap json)
                   (let ((process-environment
                          (append
                           (list (concat "HOME=" home)
                                 (concat "ELPRELOAD_DIR=" iso-bundle)
                                 (concat "ELPRELOAD_LIB_DIR=" lib-dir)
                                 "ELPRELOAD_EVAL_MODE=batch"
                                 (concat "ELPRELOAD_EVAL_OVERLAY_DIR=" ov-dir)
                                 (concat "ELPRELOAD_EVAL_STATE_DIR=" iso-state)
                                 "ELPRELOAD_EVAL_SUPPRESS_SERVER=1"
                                 (concat "ELPRELOAD_EVAL_TIMING_ONLY=" (if timing-only "1" "0"))
                                 (concat "ELPRELOAD_EVAL_PROFILE=" (if profile "1" "0"))
                                 (concat "ELPRELOAD_EVAL_BUILD=" (if build "1" "0"))
                                 (concat "ELPRELOAD_EVAL_NO_OBARRAY=" (if timing-only "1" "0"))
                                 "ELPRELOAD_EVAL_BENCH=0"
                                 (concat "ELPRELOAD_EVAL_OUT_SNAP=" (or snap ""))
                                 (concat "ELPRELOAD_EVAL_OUT_JSON=" (or json ""))
                                 (format "ELPRELOAD_EVAL_T0=%.3f" (float-time)))
                           process-environment))
                         (buf (generate-new-buffer " *ctrl-exp*")))
                     (unwind-protect
                         (let ((rc (call-process emacs-bin nil buf nil
                                                 "-Q" "--batch"
                                                 "-l" probe-file
                                                 "-f" "elpreload-probe-run-batch-overlay-env")))
                           (unless (= rc 0)
                             (ert-fail (format "probe failed (%d): %s"
                                               rc (with-current-buffer buf (buffer-string))))))
                       (when (buffer-live-p buf) (kill-buffer buf))))))
              (let ((prep-j (expand-file-name "prep.json" temp-out))
                    (t-van-j (expand-file-name "t-van.json" temp-out))
                    (t-bun-j (expand-file-name "t-bun.json" temp-out))
                    (s-van (expand-file-name "snap-van.eld" temp-out))
                    (j-van (expand-file-name "snap-van.json" temp-out))
                    (s-bun (expand-file-name "snap-bun.eld" temp-out))
                    (j-bun (expand-file-name "snap-bun.json" temp-out))
                    (diff-j (expand-file-name "diff.json" temp-out)))
                ;; 1. Build isolated bundle.
                (run-ov ov-bundled nil nil t nil prep-j)
                (should (file-exists-p (expand-file-name "preload.elc" iso-bundle)))
                ;; 2. Pure timing runs (Vanilla vs Bundled ON).
                (run-ov ov-vanilla t nil nil nil t-van-j)
                (run-ov ov-bundled t nil nil nil t-bun-j)
                (let* ((jv (json-read-file t-van-j))
                       (jb (json-read-file t-bun-j))
                       (ph-v (alist-get 'phases (alist-get 'timing jv)))
                       (ph-b (alist-get 'phases (alist-get 'timing jb))))
                  ;; True Vanilla must NEVER load elpreload!
                  (should (eq (alist-get 'loaded (alist-get 'elpreload jv)) :json-false))
                  (should (eq (alist-get 'loaded (alist-get 'elpreload jb)) t))
                  (should (equal (alist-get 'state (alist-get 'elpreload jb)) "valid"))
                  ;; All 7 phase metrics must be present and non-negative.
                  (dolist (k '(spawn-to-early-ms early-init-ms pre-init-ms
                               init-file-ms bundle-load-ms init-other-ms
                               after-init-hook-ms emacs-startup-hook-ms
                               window-setup-hook-ms total-emacs-ms total-from-spawn-ms))
                    (should (numberp (alist-get k ph-v)))
                    (should (>= (alist-get k ph-v) 0.0))
                    (should (numberp (alist-get k ph-b)))
                    (should (>= (alist-get k ph-b) 0.0)))
                  ;; Disk loads must drop significantly in Bundled ON.
                  (should (> (alist-get 'disk-load-count (alist-get 'timing jv))
                             (alist-get 'disk-load-count (alist-get 'timing jb)))))
                ;; 3. Full profile + full obarray runs (Vanilla vs Bundled ON).
                (run-ov ov-vanilla nil t nil s-van j-van)
                (run-ov ov-bundled nil t nil s-bun j-bun)
                (let ((eb (plist-get (elpreload--read-sexp-file s-bun) :elpreload)))
                  ;; The ON run must have used the bundle; a silent fallback to
                  ;; a normal startup would compare OFF with OFF.
                  (should (eq (plist-get eb :state) 'valid))
                  (should (> (plist-get eb :short-circuit-count) 0)))
                (let* ((diff (elpreload-diag-compare-files s-van s-bun diff-j))
                       (sv (elpreload--read-sexp-file s-van))
                       (prof (plist-get (plist-get sv :timing) :profile)))
                  (unless (plist-get diff :equivalent)
                    (message "CTRL_EXP_DIFFS: %S" (plist-get diff :diffs)))
                  (should (plist-get diff :equivalent))
                  (should (= (plist-get diff :diff-count) 0))
                  ;; Profile must capture BOTH require and load calls with valid self<=total!
                  (should (>= (plist-get prof :profiled-require-calls) 12))
                  (should (>= (plist-get prof :profiled-load-calls) 1))
                  (should (listp (plist-get prof :by-category)))
                  (dolist (ev (plist-get prof :top-loads))
                    (should (<= (plist-get ev :self-ms)
                                (+ (plist-get ev :total-ms) 0.02)))))
                ;; 4. PowerShell-safe JSON checks (zero case-insensitive dup keys).
                (dolist (jf (list t-van-j t-bun-j j-van j-bun diff-j))
                  (elpreload-scale-test--assert-json-no-ci-dup-keys jf))))
            ;; 5. Live user .emacs.d must be 100% bit-for-bit untouched!
            (should (equal before-fp (elpreload-scale-test--tree-sha256 ued)))))
      (ignore-errors (delete-directory sandbox t)))))

(provide 'elpreload-scale-test)
;;;; Startup phase marks of the evaluation probe

(ert-deftest elpreload-test-probe-intervals-after-init-hook ()
  "The time before `emacs-startup-hook' is split and its loads are listed."
  (elpreload-scale-test--load-probe)
  (let ((elpreload-probe--t-spawn nil)
        (elpreload-probe--t-early-start 1.0)
        (elpreload-probe--t-early-end 1.0)
        (elpreload-probe--t-init-start 1.0)
        (elpreload-probe--t-init-end 2.0)
        (elpreload-probe--t-after-init-end 3.0)
        (elpreload-probe--t-command-line 3.25)
        (elpreload-probe--t-command-line-end 3.75)
        (elpreload-probe--echo-message-sec 0.125)
        (elpreload-probe--startup-cpu-sec 0.5)
        (elpreload-probe--t-startup-start 4.0)
        (elpreload-probe--t-startup-end 4.0)
        (elpreload-probe--t-window-setup-end 4.0))
    (let ((ph (elpreload-probe--phases-plist)))
      (should (= (plist-get ph :before-command-line-ms) 250.0))
      (should (= (plist-get ph :command-line-ms) 500.0))
      (should (= (plist-get ph :after-command-line-ms) 250.0))
      (should (= (plist-get ph :echo-message-ms) 125.0))
      (should (= (plist-get ph :startup-cpu-ms) 500.0)))
    ;; The hook may run while `command-line-1' is still active.
    (dolist (end '(nil 9.0))
      (let* ((elpreload-probe--t-command-line-end end)
             (ph (elpreload-probe--phases-plist)))
        (should (= (plist-get ph :command-line-ms) 750.0))
        (should (= (plist-get ph :after-command-line-ms) 0.0))))
    ;; Without the `command-line-1' mark the whole interval is the first part.
    (let* ((elpreload-probe--t-command-line nil)
           (elpreload-probe--t-command-line-end nil)
           (ph (elpreload-probe--phases-plist)))
      (should (= (plist-get ph :before-command-line-ms) 1000.0))
      (should (= (plist-get ph :command-line-ms) 0.0))))
  (let ((elpreload-probe--disk-loads 0)
        (elpreload-probe--late-loads nil)
        (elpreload-probe--t-after-init-end nil)
        (elpreload-probe--t-startup-start nil))
    (elpreload-probe--after-load-counter "/during-init.el")
    (setq elpreload-probe--t-after-init-end 3.0)
    (elpreload-probe--after-load-counter "/late.el")
    (setq elpreload-probe--t-startup-start 4.0)
    (elpreload-probe--after-load-counter "/startup-hook.el")
    (should (equal elpreload-probe--late-loads '("/late.el")))
    (should (= elpreload-probe--disk-loads 3))
    ;; The mark and the list reach the timing file.
    (let ((file (make-temp-file "elpreload-probe-")))
      (unwind-protect
          (let* ((elpreload-probe--t-command-line nil)
                 (package-quickstart-file (concat file "-quickstart.el"))
                 (read-json (lambda ()
                              (elpreload-probe--write-timing-json file)
                              (with-temp-buffer
                                (insert-file-contents file)
                                (json-parse-buffer :object-type 'alist
                                                   :false-object nil)))))
            (elpreload-probe--mark-command-line 'ignored)
            (should (numberp elpreload-probe--t-command-line))
            (let ((json (funcall read-json)))
              (should (eq (alist-get 'forms-total json) :null))
              (should (eq (alist-get 'form-line json) :null))
              (should (eq (alist-get 'form-text json) :null)))
            (let ((elpreload-probe--forms-info '(7 12 "(setq x 1)")))
              (let ((json (funcall read-json)))
                (should (eql (alist-get 'forms-total json) 7))
                (should (eql (alist-get 'form-line json) 12))
                (should (equal (alist-get 'form-text json) "(setq x 1)"))))
            (let ((elpreload-probe--forms-info '(0 nil nil)))
              (let ((json (funcall read-json)))
                (should (eql (alist-get 'forms-total json) 0))
                (should (eq (alist-get 'form-line json) :null))
                (should (eq (alist-get 'form-text json) :null))))
            (should (equal (alist-get 'char-lookups (funcall read-json)) []))
            (let ((elpreload-probe--char-lookups
                   '((9656 281.256 "Segoe UI Symbol") (9650 0.5 nil))))
              (should (equal (alist-get 'char-lookups (funcall read-json))
                             [((char . 9656) (ms . 281.26)
                               (font . "Segoe UI Symbol"))
                              ((char . 9650) (ms . 0.5) (font . :null))])))
            (let ((elpreload-probe--first-redisplay nil)
                  (elpreload-probe--redisplays 0))
              (let ((json (funcall read-json)))
                (should (eq (alist-get 'first-redisplay json) :null))
                (should (= (alist-get 'redisplays-before-startup-hook json) 0))))
            (let ((elpreload-probe--first-redisplay "init.el")
                  (elpreload-probe--redisplays 3))
              (let ((json (funcall read-json)))
                (should (equal (alist-get 'first-redisplay json) "init.el"))
                (should (= (alist-get 'redisplays-before-startup-hook json) 3))))
            (let ((json (funcall read-json)))
              (should (equal (alist-get 'loads-after-init-hook json)
                             ["/late.el"]))
              (should-not (alist-get 'package-quickstart-file-exists json)))
            (with-temp-file (concat package-quickstart-file "c"))
            (unwind-protect
                (should (alist-get 'package-quickstart-file-exists
                                   (funcall read-json)))
              (delete-file (concat package-quickstart-file "c"))))
        (delete-file file)))))

(ert-deftest elpreload-test-probe-redisplay-and-message-timing ()
  "The first redisplay is named; later ones count only in the late stretch."
  (elpreload-scale-test--load-probe)
  (let ((elpreload-probe--t-init-start nil)
        (elpreload-probe--t-init-end nil)
        (elpreload-probe--t-after-init-end nil)
        (elpreload-probe--t-command-line nil)
        (elpreload-probe--t-startup-start nil)
        (seen (lambda ()
                (let ((elpreload-probe--first-redisplay nil)
                      (elpreload-probe--redisplays 0))
                  (elpreload-probe--note-redisplay 'windows)
                  (list elpreload-probe--first-redisplay
                        elpreload-probe--redisplays)))))
    (should (equal (funcall seen) '("before init.el" 0)))
    (setq elpreload-probe--t-init-start 1.0)
    (should (equal (funcall seen) '("init.el" 0)))
    (setq elpreload-probe--t-init-end 2.0)
    (should (equal (funcall seen) '("after-init-hook" 0)))
    (setq elpreload-probe--t-after-init-end 3.0)
    (should (equal (funcall seen) '("before command-line-1" 0)))
    (setq elpreload-probe--t-command-line 4.0)
    (should (equal (funcall seen) '("command-line-1" 1)))
    (setq elpreload-probe--t-startup-start 5.0)
    (should (equal (funcall seen) '("emacs-startup-hook or later" 0)))
    ;; Only the first name is kept.
    (let ((elpreload-probe--first-redisplay "init.el"))
      (elpreload-probe--note-redisplay)
      (should (equal elpreload-probe--first-redisplay "init.el"))))
  (let ((elpreload-probe--echo-message-sec 0.0))
    (should (eq (elpreload-probe--time-echo-message
                 (lambda (x) (sleep-for 0.02) x) 'value)
                'value))
    (should (< 0.01 elpreload-probe--echo-message-sec 5.0))))

(ert-deftest elpreload-test-probe-cpu-profile ()
  "Samples are totalled per innermost function and including callees."
  (elpreload-scale-test--load-probe)
  (let ((log (make-hash-table :test #'equal))
        (file (make-temp-file "elpreload-cpu-")))
    ;; `outer' appears twice in one backtrace and must count once there.
    (puthash (vector 'inner 'outer 'outer nil) 5 log)
    (puthash (vector "Automatic GC" 'outer nil nil) 7 log)
    (puthash (vector (lambda () nil) nil nil nil) 2 log)
    (puthash (vector nil nil nil nil) 100 log)
    (puthash (vector 'inner nil nil nil) 1 log)
    (should (equal (elpreload-probe--format-cpu-profile log 2)
                   (concat "samples (1 ms each): 15\n"
                           "innermost function:\n"
                           "      7  Automatic GC\n"
                           "      6  inner\n"
                           "including callees:\n"
                           "     12  outer\n"
                           "      7  Automatic GC\n")))
    (let ((many (make-hash-table :test #'equal)))
      (dotimes (i 12)
        (puthash (vector (intern (format "f%d" i))) (1+ i) many))
      (should (= (length (split-string (elpreload-probe--format-cpu-profile many)
                                       "  f" nil))
                 21)))
    (unwind-protect
        (let ((out (concat file ".cpu-profile.txt")))
          (let ((elpreload-probe--cpu-profile nil))
            (elpreload-probe--write-cpu-profile file)
            (should-not (file-exists-p out)))
          (let ((elpreload-probe--cpu-profile log))
            (elpreload-probe--write-cpu-profile "")
            (elpreload-probe--write-cpu-profile file)
            (should (with-temp-buffer
                      (insert-file-contents out)
                      (search-forward "<anonymous>" nil t))))
          (delete-file out))
      (delete-file file)))
  ;; The profiler runs only between the two marks, and only on request.
  (when (fboundp 'profiler-cpu-start)
    (dolist (want '(t nil))
      (let ((process-environment
             (cons (concat "ELPRELOAD_EVAL_PROFILE=" (if want "1" "0"))
                   process-environment))
            (elpreload-probe--t-command-line nil)
            (elpreload-probe--t-startup-start nil)
            (elpreload-probe--run-time-start nil)
            (elpreload-probe--startup-cpu-sec -1.0)
            (elpreload-probe--cpu-profile nil))
        (elpreload-probe--mark-command-line)
        (should (eq (and (profiler-cpu-running-p) t) want))
        (elpreload-probe--mark-startup-start)
        (should-not (profiler-cpu-running-p))
        (should (eq (hash-table-p elpreload-probe--cpu-profile) want))
        (should (< -0.5 elpreload-probe--startup-cpu-sec 5.0))
        (should (numberp elpreload-probe--t-startup-start)))))
  (let ((elpreload-probe--t-command-line-end nil)
        (elpreload-probe--t-startup-start nil)
        (elpreload-probe--startup-cpu-sec -1.0))
    (elpreload-probe--mark-command-line-end 'ignored)
    (should (numberp elpreload-probe--t-command-line-end))
    ;; Without the first mark there is no processor time to compute.
    (let ((elpreload-probe--run-time-start nil))
      (elpreload-probe--mark-startup-start)
      (should (= elpreload-probe--startup-cpu-sec -1.0)))
    (let ((elpreload-probe--run-time-start
           (- (float-time (get-internal-run-time)) 100.0)))
      (elpreload-probe--mark-startup-start)
      (should (< 99.0 elpreload-probe--startup-cpu-sec 105.0)))))

(ert-deftest elpreload-test-probe-finalize-writes-cpu-profile ()
  "Finishing a run writes the collected profile next to the result file."
  (let* ((lib-dir (file-name-directory (locate-library "elpreload")))
         (dir (make-temp-file "elpreload-probe-fin-" t))
         (json (expand-file-name "run.json" dir))
         (code (format "(progn
  (load %S nil t t)
  (setq elpreload-probe--cpu-profile (make-hash-table :test 'equal))
  (puthash (vector 'busy) 4 elpreload-probe--cpu-profile)
  (elpreload-probe--finalize))"
                       (expand-file-name "scripts/eval-probe.el" lib-dir)))
         (process-environment
          (append (list (concat "ELPRELOAD_EVAL_OUT_JSON=" json)
                        "ELPRELOAD_EVAL_TIMING_ONLY=1"
                        "ELPRELOAD_EVAL_BUILD=0"
                        "ELPRELOAD_EVAL_OUT_SNAP=")
                  process-environment)))
    (unwind-protect
        (progn
          (should (equal 0 (call-process
                            (expand-file-name invocation-name
                                              invocation-directory)
                            nil nil nil "-Q" "--batch" "--eval" code)))
          (should (with-temp-buffer
                    (insert-file-contents (concat json ".cpu-profile.txt"))
                    (search-forward "4  busy" nil t))))
      (delete-directory dir t))))

(ert-deftest elpreload-test-probe-command-line-mark-lifecycle ()
  "The `command-line-1' mark is installed for GUI runs and removed again."
  (let* ((lib-dir (file-name-directory (locate-library "elpreload")))
         (ued (make-temp-file "elpreload-probe-ued-" t))
         (code (format "(progn
  (load %S nil t t)
  (princ (format \"%%S \" (list elpreload-probe--t-command-line
                               elpreload-probe--late-loads
                               elpreload-probe--t-command-line-end
                               elpreload-probe--redisplays
                               elpreload-probe--first-redisplay
                               elpreload-probe--run-time-start
                               elpreload-probe--cpu-profile)))
  (elpreload-probe-begin-early %S)
  ;; Hooks of init.el: the font lookups run after those at depth 0 (fonts are
  ;; set up by then) and before the ones that run late.
  (defun ps-early () nil)
  (defun ps-mid () nil)
  (defun ps-late () nil)
  (add-hook 'after-init-hook 'ps-early)
  (add-hook 'after-init-hook 'ps-mid 50)
  (add-hook 'after-init-hook 'ps-late 99.5)
  (let ((installed
         (lambda ()
           (list (and (advice-member-p 'elpreload-probe--mark-command-line
                                       'command-line-1) t)
                 (and (advice-member-p 'elpreload-probe--mark-command-line-end
                                       'command-line-1) t)
                 (and (advice-member-p 'elpreload-probe--time-echo-message
                                       'display-startup-echo-area-message) t)
                 (and (advice-function-member-p
                       'elpreload-probe--note-redisplay pre-redisplay-function)
                      t)
                 (seq-filter (lambda (f)
                               (memq f '(ps-early ps-mid elpreload-probe--measure-chars
                                         ps-late)))
                             after-init-hook)))))
    (princ (format \"%%S \" (funcall installed)))
    (elpreload-probe--remove-all-hooks)
    (princ (format \"%%S\" (funcall installed)))))"
                       (expand-file-name "scripts/eval-probe.el" lib-dir) ued))
         (process-environment (cons "ELPRELOAD_EVAL_MODE=gui"
                                    process-environment)))
    (unwind-protect
        (with-temp-buffer
          (should (equal 0 (call-process
                            (expand-file-name invocation-name
                                              invocation-directory)
                            nil t nil "-Q" "--batch" "--eval" code)))
          (should (string-match-p
                   (concat (regexp-quote
                            (concat "(nil nil nil 0 nil nil nil) "
                                    "(t t t t (ps-early ps-mid elpreload-probe--measure-chars ps-late)) "
                                    "(nil nil nil nil (ps-early ps-mid ps-late))"))
                           "\\'")
                   (buffer-string))))
      (delete-directory ued t))))

;;;; Running only the first forms of init.el

(ert-deftest elpreload-test-probe-keep-forms ()
  "Only the first forms stay; their count, line, and text are reported."
  (elpreload-scale-test--load-probe)
  (let* ((text (concat ";;; -*- lexical-binding: t; -*-\n"
                      ";; comment (with a paren\n"
                      "(setq a \"str ) (\")\n"
                      "\n"
                      "(defun f ()\n  ?\\( ?\;)\n"
                      "; trailing comment\n"
                      "(setq c (list 1 2)) (setq d 4)\n"
                      "(setq long-form-with-a-very-long-first-line-beyond-sixty-characters 1)\n"))
        (keep (lambda (limit)
                (with-temp-buffer
                  (insert text)
                  (let ((info (elpreload-probe--keep-forms limit)))
                    (list info (buffer-string)))))))
    (let ((result (funcall keep 0)))
      (should (equal (car result) '(5 nil nil)))
      (should (equal (cadr result) "")))
    (let ((result (funcall keep 2)))
      (should (equal (car result) '(5 5 "(defun f ()")))
      (should (equal (cadr result)
                     (concat ";;; -*- lexical-binding: t; -*-\n"
                             ";; comment (with a paren\n"
                             "(setq a \"str ) (\")\n\n(defun f ()\n  ?\\( ?\;)"))))
    (let ((result (funcall keep 4)))
      (should (equal (car (car result)) 5))
      (should (equal (cadr (car result)) 8))
      (should (equal (caddr (car result)) "(setq d 4)")))
    ;; The line number is that of the form, not of the comment before it.
    (should (= (nth 1 (car (funcall keep 1))) 3))
    ;; Beyond the last form the forms stay; the text is cut at 60 characters.
    (let ((result (funcall keep 99)))
      ;; Only what follows the last form, here its newline, is cut.
      (should (equal (cadr result) (substring text 0 -1)))
      (should (equal (nth 2 (car result))
                     (substring "(setq long-form-with-a-very-long-first-line-beyond-sixty-characters 1)" 0 60)))
      (should (= (nth 1 (car result)) 9))))
  (let ((process-environment (cons "ELPRELOAD_EVAL_MAX_FORMS=0" process-environment)))
    (should (eql (elpreload-probe--form-limit) 0)))
  (dolist (case '(("" . nil) ("abc" . nil) ("-1" . nil) ("1x" . nil) ("12" . 12)))
    (let ((process-environment (cons (concat "ELPRELOAD_EVAL_MAX_FORMS=" (car case))
                                     process-environment)))
      (should (eql (elpreload-probe--form-limit) (cdr case)))))
  (let ((process-environment
         (cl-remove-if (lambda (e) (string-prefix-p "ELPRELOAD_EVAL_MAX_FORMS" e))
                       process-environment)))
    (should-not (elpreload-probe--form-limit))))

(ert-deftest elpreload-test-probe-run-init-with-form-limit ()
  "A form limit runs only those forms, inhibits the startup screen, reports."
  (let* ((lib-dir (file-name-directory (locate-library "elpreload")))
         (target (make-temp-file "elpreload-limit-" t))
         (dir (concat target "-link"))
         (init (expand-file-name "init.el" dir))
         (code (format "(progn
  (load %S nil t t)
  (setq user-emacs-directory %S)
  (setq inhibit-startup-screen nil)
  (elpreload-probe-run-init %S)
  (princ (format \"%%S\" (list (boundp 'lim-a) (boundp 'lim-b) (boundp 'lim-c)
                              inhibit-startup-screen
                              elpreload-probe--forms-info
                              (and (boundp 'lim-true) lim-true)))))"
                       (expand-file-name "scripts/eval-probe.el" lib-dir)
                       (file-name-as-directory dir) init))
         (run (lambda (limit)
                (let ((process-environment
                       (append (if limit
                                   (list (format "ELPRELOAD_EVAL_MAX_FORMS=%d" limit))
                                 (list "ELPRELOAD_EVAL_MAX_FORMS="))
                               process-environment)))
                  (with-temp-buffer
                    (should (equal 0 (call-process
                                      (expand-file-name invocation-name
                                                        invocation-directory)
                                      nil t nil "-Q" "--batch" "--eval" code)))
                    (buffer-string))))))
    (unwind-protect
        (progn
          (make-symbolic-link target dir)
          (with-temp-file init
            (insert ";;; -*- lexical-binding: t; -*-\n"
                    "(defvar lim-a 1)\n(defvar lim-b 2)\n(defvar lim-c 3)\n"
                    "(defvar lim-true load-true-file-name)\n"))
          (should (equal (funcall run 2)
                         "(t t nil t (4 3 \"(defvar lim-b 2)\") nil)"))
          (should (equal (funcall run 4)
                         (format "(t t t t (4 5 \"(defvar lim-true load-true-file-name)\") %S)"
                                 (file-truename init))))
          (should (equal (funcall run 0)
                         "(nil nil nil t (4 nil nil) nil)"))
          ;; Without a limit all forms run and nothing is changed or reported.
          (should (equal (funcall run nil)
                         (format "(t t t nil nil %S)" (file-truename init)))))
      (delete-file dir)
      (delete-directory target t))))

(ert-deftest elpreload-test-eval-script-argument-errors ()
  "Unusable -DisableLines and -ProbeChars values stop the run at the start."
  (skip-unless (elpreload-scale-test--pwsh))
  (let ((sandbox (make-temp-file "elpreload-ps1-dl-" t))
        (init '(";;; -*- lexical-binding: t; -*-"
                "(setq dl-a \"one"
                "two\")"
                "(progn"
                "  (setq dl-b 1))"))
        (squeeze (lambda (text)
                   ;; PowerShell colors and wraps the message anywhere.
                   (replace-regexp-in-string
                    "[ \t\n|]+" ""
                    (replace-regexp-in-string "\e\\[[0-9;]*m" "" text)))))
    (unwind-protect
        (dolist (case '(("-DisableLines" "abc"
                         "takes line numbers separated by commas")
                        ("-DisableLines" "9"
                         "line 9 does not exist: init.el has 5 lines")
                        ("-DisableLines" "3" "line 3 starts inside a string")
                        ("-DisableLines" "4"
                         "cannot be read once these lines are commented")
                        ("-ProbeChars" "zz" "takes hexadecimal code points")
                        ("-ProbeChars" "110000"
                         "takes hexadecimal code points")))
          (let ((result (elpreload-scale-test--eval-script
                         sandbox init (list (nth 0 case) (nth 1 case)))))
            (ert-info ((cdr result))
              (should-not (equal (car result) 0))
              (should (string-search (funcall squeeze (nth 2 case))
                                     (funcall squeeze (cdr result))))
              (should-not (file-exists-p
                           (expand-file-name "out/report.md" sandbox))))))
      (delete-directory sandbox t))))

(ert-deftest elpreload-test-find-slow-draw-names-the-slow-form ()
  "The search names the form after which the startup message becomes slow."
  (skip-unless (and (elpreload-scale-test--pwsh) (executable-find "script")
                    (not (eq system-type 'windows-nt))))
  (let* ((sandbox (make-temp-file "elpreload-fsd-" t))
         (emacs (expand-file-name invocation-name invocation-directory))
         (wrapper (expand-file-name "emacs-tty" sandbox))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (slow-init
          '(";;; -*- lexical-binding: t; -*-"
            ";; a comment"
            "(setq fsd-a 1)"
            "(setq inhibit-startup-message t)"
            "(advice-add 'startup-echo-area-message :before"
            "  (lambda () (let ((t0 (float-time)))"
            "    (while (< (- (float-time) t0) 0.25)))))"
            "(setq fsd-b 2)"
            "(setq fsd-c 3)"))
         (run (lambda (name lines &optional extra-args)
                (let* ((init-dir (expand-file-name (concat name "/") sandbox))
                       (out (expand-file-name (concat name "-out/") sandbox))
                       (process-environment
                        (append (list (concat "HOME=" sandbox)
                                      (concat "TEMP=" sandbox)
                                      "TERM=xterm")
                                process-environment)))
                  (make-directory init-dir t)
                  (with-temp-file (expand-file-name "init.el" init-dir)
                    (dolist (l lines) (insert l "\n")))
                  (with-temp-buffer
                    (let ((code (apply #'call-process
                                       (elpreload-scale-test--pwsh) nil t nil
                                       "-NoProfile" "-File"
                                       (expand-file-name
                                        "scripts/find-slow-draw.ps1" lib-dir)
                                       "-EmacsPath" wrapper "-InitDir" init-dir
                                       "-OutputDir" out "-Runs" "1"
                                       extra-args)))
                      (ert-info ((buffer-string))
                        (should (equal code 0)))))
                  (with-temp-buffer
                    (insert-file-contents (expand-file-name "slow-draw.md" out))
                    (buffer-string))))))
    (unwind-protect
        (progn
          ;; Runs the graphical startup in a pseudo terminal.
          (with-temp-file wrapper
            (insert "#!/bin/bash\n"
                    "for a in \"$@\"; do\n"
                    "  case \"$a\" in\n"
                    "    --init-directory=*)\n"
                    (format "      cmd=$(printf '%%q ' %s -nw \"$@\")\n" emacs)
                    "      TERM=xterm exec script -qfec \"$cmd\" /dev/null ;;\n"
                    "  esac\ndone\n"
                    (format "exec %s \"$@\"\n" emacs)))
          (set-file-modes wrapper #o755)
          (let ((report (funcall run "slow" slow-init)))
            (should (string-match-p
                     (regexp-quote "at form 3 of 5, line 5: (advice-add") report))
            (should (string-match-p "^| 3 | 5 | " report))
            (should (string-match-p "^| 0 |  | " report)))
          ;; With the three lines of the advice commented out, nothing draws slowly.
          (let ((report (funcall run "disabled" slow-init
                                 '("-DisableLines" "5,6,7"))))
            (should (string-search "init.el adds only" report))
            (should (string-search "    - line 5: (advice-add" report))))
      (delete-directory sandbox t))))

;;;; Timing the font lookup of characters (-ProbeChars)

(ert-deftest elpreload-test-probe-lookup-chars ()
  "Each character is looked up once, in order, and timed."
  (elpreload-scale-test--load-probe)
  (let* ((calls nil)
         (elpreload-probe--char-font-function
          (lambda (position char)
            (push (cons position char) calls)
            (cond ((= char #x25B8) (sleep-for 0.05)
                   (cons (font-spec :family "Slow Family") 1))
                  ((= char #x25B2) nil)
                  (t (cons (font-spec :family "Fast Family") 2)))))
         (result (elpreload-probe--lookup-chars '(#x25B8 #x25B2 #x2192))))
    (should (equal (reverse calls)
                   '((nil . #x25B8) (nil . #x25B2) (nil . #x2192))))
    (should (equal (mapcar #'car result) '(#x25B8 #x25B2 #x2192)))
    (should (equal (mapcar #'caddr result)
                   '("Slow Family" nil "Fast Family")))
    ;; The time of one lookup, not the time since the first one.
    (should (<= 45 (nth 1 (nth 0 result)) 400))
    (should (< (nth 1 (nth 1 result)) (nth 1 (nth 0 result))))
    (should (< (nth 1 (nth 2 result)) (nth 1 (nth 0 result))))))

(ert-deftest elpreload-test-probe-font-family-name ()
  "A name of raw system-encoded bytes is decoded; other names are kept."
  (elpreload-scale-test--load-probe)
  (let ((locale-coding-system 'japanese-shift-jis))
    (should (equal (elpreload-probe--font-family-name
                    (intern (string-to-multibyte "\202l\202r \203S\203V\203b\203N")))
                   "ＭＳ ゴシック"))
    (should (equal (elpreload-probe--font-family-name 'Courier\ New)
                   "Courier New"))
    (should (equal (elpreload-probe--font-family-name "ＭＳ ゴシック")
                   "ＭＳ ゴシック")))
  ;; Without a system encoding the name is left as it is.
  (let ((locale-coding-system nil))
    (should (equal (elpreload-probe--font-family-name
                    (string-to-multibyte "\202l"))
                   (string-to-multibyte "\202l")))))

(ert-deftest elpreload-test-probe-measure-chars-needs-graphic-display ()
  "The code points are read as hexadecimal, and only on a graphic display."
  (elpreload-scale-test--load-probe)
  (let* ((looked-up nil)
         (process-environment
          (cons "ELPRELOAD_EVAL_PROBE_CHARS=25B8,25b2,10FFFF" process-environment))
         (elpreload-probe--char-lookups nil)
         (elpreload-probe--char-font-function
          (lambda (_position char) (push char looked-up) nil)))
    (should-not (display-graphic-p))
    (elpreload-probe--measure-chars)
    (should-not looked-up)
    (should-not elpreload-probe--char-lookups)
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
      (elpreload-probe--measure-chars))
    (should (equal (reverse looked-up) '(#x25B8 #x25B2 #x10FFFF)))
    (should (equal (mapcar #'car elpreload-probe--char-lookups)
                   '(#x25B8 #x25B2 #x10FFFF)))
    ;; Without the variable nothing is looked up.
    (setq looked-up nil elpreload-probe--char-lookups nil)
    (let ((process-environment
           (cons "ELPRELOAD_EVAL_PROBE_CHARS=" process-environment)))
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
        (elpreload-probe--measure-chars)))
    (should-not looked-up)))

;;;; Commenting out lines of init.el

(ert-deftest elpreload-test-probe-disable-lines-problem ()
  "Lines that cannot be commented out are refused with their number."
  (elpreload-scale-test--load-probe)
  (dolist (case
           `(;; (TEXT LINES EXPECTED): a string is a part of the message.
             ("(a)\n(b)\n" (1) nil)
             ("(a)\n(b)" (2) nil)
             ("(a)\n(b)\n" (3) "line 3 does not exist: init.el has 2 lines")
             ("(a)\n(b)\n" (0) "line 0 does not exist")
             ("(a)\n(b)\n" (1 9) "line 9 does not exist")
             ;; The first problem is reported, even when another follows.
             ("(a)\n\n(b)\n" (2 9) "line 2 is blank or a comment")
             ("(progn\n  (a)\n\n  (b))\n" (3 1) "line 3 is blank or a comment")
             ("(a)\n\n(b)\n" (2) "line 2 is blank or a comment")
             ("(a)\n  ;; c\n(b)\n" (2) "line 2 is blank or a comment")
             ("(a \"x\ny\")\n(b)\n" (2) "line 2 starts inside a string")
             ;; Character literals do not open a string or a comment.
             ("(a)\n(b ?\\\")\n(c)\n(d)\n" (3) nil)
             ("(a)\n(b ?\;)\n(c)\n" (3) nil)
             ;; One complete statement inside a form.
             ("(progn\n  (a)\n  (b))\n" (2) nil)
             ;; Parentheses that no longer balance.
             ("(progn\n  (a)\n  (b))\n" (1) "cannot be read")
             ("(progn\n  (a)\n  (b))\n" (3) "cannot be read")
             ;; Both ends of a form together are balanced again.
             ("(progn\n  (a)\n  (b))\n" (1 3) nil)
             ("(a\n  (b)\n  )\n(x)\n" (1 3) nil)))
    (let ((problem (elpreload-probe--disable-lines-problem
                    (nth 0 case) (nth 1 case)))
          (expected (nth 2 case)))
      (ert-info ((format "%S %S -> %S" (nth 0 case) (nth 1 case) problem))
        (if expected
            (should (and problem (string-search expected problem)))
          (should-not problem))))))

(ert-deftest elpreload-test-probe-check-disable-lines-command ()
  "The batch entry point exits 0 for usable lines and 1 with a message."
  (let* ((lib-dir (file-name-directory (locate-library "elpreload")))
         (file (make-temp-file "elpreload-dl-"))
         (run (lambda (lines)
                (let ((process-environment
                       (append (list (concat "ELPRELOAD_EVAL_CHECK_FILE=" file)
                                     (concat "ELPRELOAD_EVAL_DISABLE_LINES="
                                             lines))
                               process-environment)))
                  (with-temp-buffer
                    (let ((code (call-process
                                 (expand-file-name invocation-name
                                                   invocation-directory)
                                 nil t nil "-Q" "--batch" "-l"
                                 (expand-file-name "scripts/eval-probe.el"
                                                   lib-dir)
                                 "-f" "elpreload-probe-check-disable-lines")))
                      (cons code (string-trim (buffer-string)))))))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file file
              (insert ";;; -*- lexical-binding: t; -*-\n"
                      "(setq a \"日本語\")\n"
                      ";; コメント\n"
                      "(setq b 2)\n")))
          (should (equal (funcall run "2,4") '(0 . "")))
          (should (equal (funcall run "") '(0 . "")))
          (should (equal (funcall run "3")
                         '(1 . "line 3 is blank or a comment")))
          (should (equal (funcall run "5")
                         '(1 . "line 5 does not exist: init.el has 4 lines"))))
      (delete-file file))))

;;;; scripts/eval-windows.ps1 against init.el files that already boot

(defun elpreload-scale-test--pwsh ()
  "Return a PowerShell 7 executable, or nil (see scripts/setup-pwsh.sh)."
  (or (executable-find "pwsh")
      (let ((installed "/tmp/elpreload_pwsh/pwsh"))
        (and (file-executable-p installed) installed))))

(defun elpreload-scale-test--eval-script (sandbox init-lines &optional extra-args)
  "Run the evaluation script on an init.el made of INIT-LINES in SANDBOX.
The file gets CRLF line endings.  EXTRA-ARGS are more script arguments.
Return a cons (EXIT-CODE . OUTPUT)."
  (let* ((home (expand-file-name "home/" sandbox))
         (ued (expand-file-name ".emacs.d/" home))
         (out (expand-file-name "out/" sandbox))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (process-environment
          (append (list (concat "HOME=" home) (concat "TEMP=" sandbox)
                        "EMACS_NO_PRELOAD" "ELPRELOAD_DIR")
                  process-environment)))
    (make-directory ued t)
    (let ((coding-system-for-write 'utf-8-dos))
      (with-temp-file (expand-file-name "init.el" ued)
        (dolist (line init-lines)
          (insert line "\n"))))
    (with-temp-buffer
      (let ((code (apply #'call-process
                         (elpreload-scale-test--pwsh) nil t nil
                         "-NoProfile" "-File"
                         (expand-file-name "scripts/eval-windows.ps1" lib-dir)
                         "-EmacsPath" (expand-file-name invocation-name
                                                        invocation-directory)
                         "-InitDir" ued "-OutputDir" out
                         "-Mode" "batch" "-Runs" "1" "-WarmupRuns" "0"
                         extra-args)))
        (cons code (buffer-string))))))

(ert-deftest elpreload-test-eval-script-existing-setup ()
  "A wrapped setup is evaluated; one that never boots aborts the run."
  (skip-unless (elpreload-scale-test--pwsh))
  (let ((sandbox (make-temp-file "elpreload-ps1-" t)))
    (unwind-protect
        (let* ((installed (expand-file-name "installed/" sandbox))
               (result
                (progn
                  (make-directory installed t)
                  (with-temp-file (expand-file-name "ps1mod.el" sandbox)
                    (insert ";;; -*- lexical-binding: t; -*-\n"
                            "(provide 'ps1mod)\n"))
                  ;; Loading this "installed copy" would fail the run.
                  (with-temp-file (expand-file-name "elpreload.el" installed)
                    (insert "(error \"installed copy loaded\")\n"))
                  (elpreload-scale-test--eval-script
                   sandbox
                   (list ";;; -*- lexical-binding: t; -*-"
                         "(eval-and-compile"
                         "  (unless (bound-and-true-p byte-compile-current-file)"
                         (format "    (add-to-list 'load-path %S)" installed)
                         "    (require 'elpreload)"
                         "    (elpreload-boot)))"
                         ;; Something to bundle.
                         (format "(add-to-list 'load-path %S)" sandbox)
                         "(require 'ps1mod)"
                         ;; Differs if only one side extends `load-path'.
                         "(defvar ps1-path-copy (copy-sequence load-path))"
                         "(defvar ps1-text \"two"
                         "lines\")"
                         ;; Run only if -DisableLines does not comment them out.
                         "(error \"disabled line ran\")"
                         "(when t"
                         "  (error \"disabled inner line ran\")"
                         "  )")
                   '("-DisableLines" "12,14"))))
               (contents (lambda (name)
                       (with-temp-buffer
                         (insert-file-contents-literally
                          (expand-file-name name (concat sandbox "/out/")))
                         (buffer-string)))))
          (ert-info ((cdr result))
            (should (equal (car result) 0)))
          (let ((report (funcall contents "report.md")))
            (should (string-match-p "Verdict: \\*\\*PASS\\*\\*" report))
            (should (string-match-p "elpreload\\.loaded=False" report))
            (should (string-match-p "at the existing (elpreload-boot)" report))
            (should (string-match-p "| 6\\. after-init-hook -> command-line-1" report))
            (should (string-match-p "7a\\. startup echo area message" report))
            (should (string-match-p
                     "first redisplay of the startup in: (none seen)" report))
            (should (string-match-p "^- ON: 0 file(s): (none)" report))
            (should (string-match-p "(file present: `False`)" report)))
          (should-not (string-match-p
                       "\r" (funcall contents "overlay-bundled/init-bundled.el")))
          ;; Both copies have the lines commented out, in place.
          (dolist (overlay '("overlay-vanilla/init-vanilla.el"
                             "overlay-bundled/init-bundled.el"))
            (let ((text (funcall contents overlay)))
              (should (string-search "\n;; (error \"disabled line ran\")\n" text))
              (should (string-search
                       "\n;;   (error \"disabled inner line ran\")\n" text))
              (should (string-search "(when t\n;;   (error" text))))
          (let ((report (funcall contents "report.md")))
            (should (string-search "- Commented out in both copies" report))
            (should (string-search "    - line 12: (error \"disabled line ran\")"
                                   report))
            (should (string-search
                     "    - line 14: (error \"disabled inner line ran\")"
                     report)))
          (should (string-search "Disabled   : line 12: (error"
                                 (cdr result)))
          (let ((never (elpreload-scale-test--eval-script
                        sandbox
                        (list ";;; -*- lexical-binding: t; -*-"
                              "(when nil (elpreload-boot))"
                              (format "(add-to-list 'load-path %S)" sandbox)
                              "(require 'ps1mod)"))))
            (should-not (equal (car never) 0))
            ;; PowerShell colors and wraps the message.
            (should (string-match-p
                     "was not called during init"
                     (replace-regexp-in-string
                      "[ \n|]+" " "
                      (replace-regexp-in-string
                       "\e\\[[0-9;]*m" "" (cdr never)))))))
      (delete-directory sandbox t))))

;;; elpreload-scale-test.el ends here
