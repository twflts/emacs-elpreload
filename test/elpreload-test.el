;;; elpreload-test.el --- ERT unit and abnormal-case tests for elpreload -*- lexical-binding: t; -*-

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

;; Unit, abnormal-case, and security ERT tests for `elpreload'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'find-func)
(require 'elpreload)
(require 'elpreload-build)

;;;; Shared test helpers

(defmacro elpreload-test--with-sandbox (&rest body)
  "Execute BODY with an isolated temporary `elpreload-directory' and clean state."
  (declare (indent 0))
  `(let* ((sandbox (make-temp-file "elpreload-test-" t))
          (elpreload-directory (expand-file-name "elpreload/" sandbox))
          (elpreload-freshness-mode 'manual)
          (elpreload-watch-paths nil)
          (elpreload-exclude-features nil)
          (elpreload-exclude-regexp-list nil)
          (elpreload-bypass-predicate nil)
          (elpreload-auto-build-on-trace nil)
          (elpreload-auto-rebuild-on-stale nil)
          (elpreload-auto-retrace-on-config-change t)
          (elpreload-config-files nil)
          (elpreload-watch-after-save t)
          (elpreload-hook-package-managers t)
          (elpreload-max-files 500)
          (elpreload-max-file-bytes (* 10 1024 1024))
          (elpreload-max-failure-ratio 0.10)
          (elpreload-build-timeout-seconds 60)
          (elpreload--state 'missing)
          (elpreload--loaded-files nil)
          (elpreload--feature-thunks nil)
          (elpreload--path-thunks nil)
          (elpreload--sans-thunks nil)
          (elpreload--basename-thunks nil)
          (elpreload--handler-regexp nil)
          (elpreload--handler-entry nil)
          (elpreload--reg-current nil)
          (elpreload--in-progress nil)
          (elpreload--in-after-init-hook nil)
          (elpreload--bundle-manifest-hash nil)
          (elpreload--bundle-file-count 0)
          (elpreload--load-time nil)
          (elpreload--short-circuit-count 0)
          (elpreload--skipped-count 0)
          (elpreload--booted nil)
          ;; ERT runs after startup; `elpreload-boot' only acts during it.
          (after-init-time nil)
          (elpreload--short-circuit-active nil)
          (elpreload--after-save-hook-installed nil)
          (elpreload--build-process nil)
          (elpreload--tracing nil)
          (elpreload--trace-paths nil)
          ;; Unset variables an outer shell may export, so the code under
          ;; test and its child processes never leave the sandbox.
          (process-environment
           (append '("ELPRELOAD_DIR" "EMACS_NO_PRELOAD"
                     "ELPRELOAD_EVAL_BUILD" "ELPRELOAD_DIAG_PROFILE")
                   process-environment))
          (elpreload-test--orig-features (copy-sequence features)))
     (unwind-protect
         (progn ,@body)
       (set 'features elpreload-test--orig-features)
       (elpreload--remove-short-circuit)
       (remove-hook 'after-save-hook #'elpreload--on-after-save)
       (elpreload-build--remove-trace-hooks)
       (remove-hook 'emacs-startup-hook #'elpreload--remove-short-circuit)
       (when (timerp elpreload--debounce-timer)
         (cancel-timer elpreload--debounce-timer)
         (setq elpreload--debounce-timer nil))
       (when (timerp elpreload--idle-timer)
         (cancel-timer elpreload--idle-timer)
         (setq elpreload--idle-timer nil))
       (ignore-errors (delete-directory sandbox t)))))

(defun elpreload-test--write-file (path content)
  "Write CONTENT to PATH, creating parent directories."
  (make-directory (file-name-directory path) t)
  (with-temp-file path
    (insert content))
  path)

(defun elpreload-test--make-manifest (sources &optional lp)
  "Write a valid `manifest.eld' for SOURCES and return its plist."
  (let* ((modules (mapcar (lambda (s)
                            (let ((st (elpreload-build--file-stat s)))
                              (list :source s :loaded s
                                    :mtime (or (plist-get st :mtime) 0.0)
                                    :size (or (plist-get st :size) 0))))
                          sources))
         (m (list :format-version elpreload-format-version
                  :emacs-version emacs-version
                  :manifest-hash (elpreload-build--compute-manifest-hash modules)
                  :load-path (or lp load-path)
                  :modules modules)))
    (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") m)
    m))

(defmacro elpreload-test-with-registry (bindings &rest body)
  "Run BODY with fresh registry tables after evaluating BINDINGS in order.
Each binding is evaluated once the tables exist, so `elpreload--reg' calls
register into them."
  (declare (indent 1))
  `(elpreload-test--with-sandbox
     (elpreload--init-registry "h" 4)
     (let* ,bindings ,@body)))

;;;; 1. Pure logic unit tests

(ert-deftest elpreload-test-normalize-path ()
  (should-not (elpreload--normalize-path nil))
  (should-not (elpreload--normalize-path ""))
  (should-not (elpreload--normalize-path 123))
  (should (string= (elpreload--normalize-path "/tmp/Foo/Bar.el" 'posix)
                   "/tmp/Foo/Bar.el"))
  (should (string= (elpreload--normalize-path "C:\\Users\\Test\\Init.EL" t)
                   (downcase (expand-file-name "C:/Users/Test/Init.EL")))))

(ert-deftest elpreload-test-strip-elisp-suffix ()
  (should-not (elpreload--strip-elisp-suffix nil))
  (should (string= (elpreload--strip-elisp-suffix "/a/b.el") "/a/b"))
  (should (string= (elpreload--strip-elisp-suffix "/a/b.elc") "/a/b"))
  (should (string= (elpreload--strip-elisp-suffix "/a/b.el.gz") "/a/b"))
  (should (string= (elpreload--strip-elisp-suffix "/a/b.txt") "/a/b.txt")))

(ert-deftest elpreload-test-bypass-p ()
  (let ((elpreload-bypass-predicate nil))
    (should-not (elpreload--bypass-p 'unset nil))
    (should-not (elpreload--bypass-p "" nil))
    (should-not (elpreload--bypass-p "0" nil))
    (should (elpreload--bypass-p "1" nil))
    (should (elpreload--bypass-p "yes" nil))
    (should (elpreload--bypass-p 'unset (lambda () t)))
    (should-not (elpreload--bypass-p 'unset (lambda () nil)))
    ;; Exception in predicate must fail-safe to bypass=t.
    (should (elpreload--bypass-p 'unset (lambda () (error "boom"))))))

(ert-deftest elpreload-test-validate-config ()
  (let ((elpreload-freshness-mode 'idle-strict))
    (should (eq (elpreload--validated-freshness-mode) 'idle-strict)))
  (let ((elpreload-freshness-mode 'unknown-mode))
    (should (eq (elpreload--validated-freshness-mode) 'manual)))
  (should (= (elpreload--validated-positive-number 10 50 "x") 10))
  (should (= (elpreload--validated-positive-number 0 50 "x") 50))
  (should (= (elpreload--validated-positive-number -5 50 "x") 50))
  (should (= (elpreload--validated-positive-number "bad" 50 "x") 50))
  (should (= (elpreload--validated-positive-number 0.0e+NaN 50 "x") 50))
  (should (= (elpreload--validated-positive-number 1.0e+INF 50 "x") 50))
  (should (= (elpreload--validated-positive-number 101 50 "x" 100) 50))
  (should (= (elpreload--validated-positive-number 100 50 "x" 100) 100))
  (let ((elpreload-max-failure-ratio 0.0))
    (should (= (elpreload--validated-failure-ratio) 0.0)))
  (let ((elpreload-max-failure-ratio 1.0))
    (should (= (elpreload--validated-failure-ratio) 1.0)))
  (let ((elpreload-max-failure-ratio -0.01))
    (should (= (elpreload--validated-failure-ratio) 0.10)))
  (let ((elpreload-max-failure-ratio 1.01))
    (should (= (elpreload--validated-failure-ratio) 0.10)))
  (let ((elpreload-max-failure-ratio 0.0e+NaN))
    (should (= (elpreload--validated-failure-ratio) 0.10))))

(ert-deftest elpreload-test-safe-directory-p ()
  (elpreload-test--with-sandbox
    (let* ((home (expand-file-name "home" sandbox))
           (ued (expand-file-name ".emacs.d" home))
           (good (expand-file-name "elpreload" ued))
           (link (expand-file-name "link-dir" ued))
           (reg (expand-file-name "regular-file" ued)))
      (make-directory good t)
      (elpreload-test--write-file reg "data")
      (make-symbolic-link good link)
      (should-not (elpreload--safe-directory-p "/" home ued))
      (should-not (elpreload--safe-directory-p "" home ued))
      (should-not (elpreload--safe-directory-p nil home ued))
      (should-not (elpreload--safe-directory-p home home ued))
      (should-not (elpreload--safe-directory-p ued home ued))
      (should-not (elpreload--safe-directory-p link home ued))
      (should-not (elpreload--safe-directory-p reg home ued))
      (should (elpreload--safe-directory-p good home ued))
      ;; Non-existent dedicated subdirectory under ued is allowed.
      (should (elpreload--safe-directory-p
               (expand-file-name "new-elpreload" ued) home ued)))))

(ert-deftest elpreload-test-valid-elc-magic-p ()
  (let ((good (concat ";ELC" (char-to-string emacs-major-version) "\0\0\0\n")))
    (should (elpreload--valid-elc-magic-p good))
    (should-not (elpreload--valid-elc-magic-p (concat ";ELC" (char-to-string (+ emacs-major-version 2)) "\0\0\0\n")))
    (should-not (elpreload--valid-elc-magic-p ";ELC"))
    (should-not (elpreload--valid-elc-magic-p "XXXX\36\0\0\0"))
    (should-not (elpreload--valid-elc-magic-p (concat ";ELC" (char-to-string emacs-major-version) "\1\0\0")))
    (should-not (elpreload--valid-elc-magic-p nil))))

(ert-deftest elpreload-test-evaluate-failure-rate ()
  (should (eq (elpreload--evaluate-failure-rate 0 0 0.10) 'zero-targets))
  (should (eq (elpreload--evaluate-failure-rate 0 -1 0.10) 'zero-targets))
  (should (eq (elpreload--evaluate-failure-rate 0 10 0.10) 'ok))
  ;; Exact boundary 1/10 == 0.10 is allowed.
  (should (eq (elpreload--evaluate-failure-rate 1 10 0.10) 'ok))
  ;; Just over boundary 11/100 == 0.11 exceeds 0.10.
  (should (eq (elpreload--evaluate-failure-rate 11 100 0.10) 'exceeded)))

(ert-deftest elpreload-test-lock-stale-p ()
  (let ((now 1000.0)
        (live '(100 200)))
    (should (elpreload--lock-stale-p nil now 300 live))
    (should (elpreload--lock-stale-p 'not-a-list now 300 live))
    (should (elpreload--lock-stale-p '(:pid 0 :created-at 990.0) now 300 live))
    (should (elpreload--lock-stale-p '(:pid 100 :created-at nil) now 300 live))
    (should (elpreload--lock-stale-p '(:pid 100 :created-at 0.0e+NaN) now 300 live))
    (should (elpreload--lock-stale-p '(:pid 100 :created-at 1.0e+INF) now 300 live))
    ;; Future skew boundary: +59s valid, +61s stale.
    (should-not (elpreload--lock-stale-p '(:pid 100 :created-at 1059.0) now 300 live))
    (should (elpreload--lock-stale-p '(:pid 100 :created-at 1061.0) now 300 live))
    ;; Timeout boundary: age=300 valid, age=301 stale.
    (should-not (elpreload--lock-stale-p '(:pid 100 :created-at 700.0) now 300 live))
    (should (elpreload--lock-stale-p '(:pid 100 :created-at 699.0) now 300 live))
    ;; Dead PID is stale even within timeout.
    (should (elpreload--lock-stale-p '(:pid 999 :created-at 990.0) now 300 live))))

(ert-deftest elpreload-test-excluded-path-p ()
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/package-quickstart.elc"))
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/elpa/foo/foo-autoloads.el"))
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/elpa/foo/foo-pkg.el"))
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/themes/dark-theme.el"))
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/init.el"))
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/early-init.el"))
  (should (elpreload--excluded-path-p "/work/elpreload/elpreload.el"))
  (should (elpreload--excluded-path-p "/work/elpreload/elpreload-build.el"))
  (should (elpreload--excluded-path-p "/usr/lib/mod.so"))
  (should (elpreload--excluded-path-p "/usr/share/emacs/lisp/term/w32-win.el.gz"))
  (should-not (elpreload--excluded-path-p "/home/u/.emacs.d/mylisps/bt3l.el"))
  ;; Invalid regexp must not error; valid regexp still works.
  (should (elpreload--excluded-path-p "/a/secret/foo.el" '("[invalid" "/secret/")))
  ;; Truncation at 64 entries: 65th entry is ignored.
  (let ((many (append (make-list 64 "/never-match-xyz/") '("/hit-65/"))))
    (should-not (elpreload--excluded-path-p "/hit-65/a.el" many))))

(ert-deftest elpreload-test-short-circuit-key ()
  (should (stringp (elpreload--short-circuit-key "/a/b.el" nil nil 'posix)))
  (should (stringp (elpreload--short-circuit-key "~/a/b.el" nil nil 'posix)))
  (should (stringp (elpreload--short-circuit-key "C:\\a\\b.el" nil nil t)))
  ;; Relative library names must never short-circuit.
  (should-not (elpreload--short-circuit-key "foo" nil nil 'posix))
  (should-not (elpreload--short-circuit-key "sub/foo.el" nil nil 'posix))
  ;; must-suffix rejects paths without a Lisp suffix.
  (should-not (elpreload--short-circuit-key "/a/b" nil t 'posix))
  (should (stringp (elpreload--short-circuit-key "/a/b.el" nil t 'posix))))

(ert-deftest elpreload-test-strip-elc-header-and-dynamic-docstrings ()
  (let ((raw (concat ";ELC" (char-to-string emacs-major-version) "\0\0\0\n"
                     ";;; Compiled\n\n"
                     "(when (boundp 'comp--no-native-compile)\n"
                     "  (puthash load-file-name t comp--no-native-compile))\n\n"
                     "(provide 'foo)\n")))
    (should (string= (elpreload-build--strip-elc-header raw) "(provide 'foo)\n")))
  (should (elpreload-build--elc-has-dynamic-docstrings-p "#@15 hello doc\037"))
  (should-not (elpreload-build--elc-has-dynamic-docstrings-p "(defun f () \"doc\" 1)")))

;;;; 2. End-to-end & abnormal-case integration tests

(ert-deftest elpreload-test-e2e-lexical-dynamic-circle-doc-afterload-findfn ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-lex (elpreload-test--write-file
                   (expand-file-name "tmod-lex.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defvar tmod-lex-lfn load-file-name)\n(defun tmod-lex-adder (n) \"日本語ドキュメント\" (lambda (x) (+ n x)))\n(provide 'tmod-lex)\n"))
           (f-dyn (elpreload-test--write-file
                   (expand-file-name "tmod-dyn.el" src-dir)
                   ";;; -*- lexical-binding: nil; -*-\n(defvar tmod-dyn-lfn load-file-name)\n(defun tmod-dyn-read () (bound-and-true-p tmod-dyn-var))\n(defun tmod-dyn-run (v) (let ((tmod-dyn-var v)) (tmod-dyn-read)))\n(provide 'tmod-dyn)\n"))
           (f-c1 (elpreload-test--write-file
                  (expand-file-name "tmod-c1.el" src-dir)
                  ";;; -*- lexical-binding: t; -*-\n(defvar tmod-c1-val (let ((x (list 1 2))) (setcdr (cdr x) x) x))\n(provide 'tmod-c1)\n"))
           (f-c2 (elpreload-test--write-file
                  (expand-file-name "tmod-c2.el" src-dir)
                  ";;; -*- lexical-binding: t; -*-\n(defvar tmod-c2-val (let ((x (list 'a 'b))) (setcdr (cdr x) x) x))\n(provide 'tmod-c2)\n")))
      (elpreload-test--make-manifest (list f-lex f-dyn f-c1 f-c2) (cons src-dir load-path))
      (let ((res (elpreload-build--execute-build)))
        (should (= (plist-get res :bundled) 4))
        (should (= (plist-get res :errors) 0))
        ;; Original source directory must not be polluted with .elc files.
        (should-not (file-exists-p (concat f-lex "c")))
        (should-not (file-exists-p (concat f-dyn "c"))))
      ;; Load bundle in clean state & verify lazy on-demand execution.
      (let ((fired nil)
            (after-init-time nil))
        (set 'features (delq 'tmod-lex (delq 'tmod-dyn (delq 'tmod-c1 (delq 'tmod-c2 (copy-sequence features))))))
        (with-eval-after-load 'tmod-lex (push 'lex fired))
        (with-eval-after-load 'tmod-dyn (push 'dyn fired))
        (should (elpreload-boot))
        ;; Modules must NOT have executed prematurely during `elpreload-boot'.
        (should-not (featurep 'tmod-lex))
        (should-not fired)
        ;; Require in exact order -> served from memory without touching disk.
        (should (eq (require 'tmod-lex) 'tmod-lex))
        (should (eq (require 'tmod-dyn) 'tmod-dyn))
        (should (eq (require 'tmod-c1) 'tmod-c1))
        (should (eq (require 'tmod-c2) 'tmod-c2))
        (should (= elpreload--short-circuit-count 4))
        (should (= (funcall (tmod-lex-adder 10) 7) 17))
        (should (= (tmod-dyn-run 99) 99))
        (should (string= tmod-lex-lfn f-lex))
        (should (string= tmod-dyn-lfn f-dyn))
        (should (string-match-p "日本語ドキュメント" (documentation 'tmod-lex-adder)))
        (should (equal fired '(dyn lex)))
        (should (string= (cdr (find-function-library 'tmod-lex-adder)) f-lex))
        (should (= (car tmod-c1-val) 1))
        (should (eq (car tmod-c2-val) 'a))))))

(ert-deftest elpreload-test-short-circuit-and-dual-cleanup ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-mod (elpreload-test--write-file
                   (expand-file-name "tmod-sc.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defvar tmod-sc-count 0)\n(setq tmod-sc-count (1+ tmod-sc-count))\n(provide 'tmod-sc)\n"))
           (after-init-time nil))
      (defvar tmod-sc-count)
      (setq tmod-sc-count 0)
      (elpreload-test--make-manifest (list f-mod) (cons src-dir load-path))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      ;; Lazy registration: not executed until actually loaded/required.
      (should (= tmod-sc-count 0))
      ;; Direct load during startup serves from memory without disk I/O.
      (should (load f-mod nil t t))
      (should (= tmod-sc-count 1))
      (should (= elpreload--short-circuit-count 1))
      ;; During `after-init-hook' (even though `after-init-time' is already set,
      ;; as with `skk-preload'), lazy dispatch stays active until hook completes.
      (let ((after-init-hook (copy-sequence after-init-hook)))
        (add-hook 'after-init-hook (lambda () (load f-mod nil t t)))
        (setq after-init-time (current-time))
        (run-hooks 'after-init-hook)
        (should (= tmod-sc-count 2))
        (should (= elpreload--short-circuit-count 2))
        (should elpreload--short-circuit-active))
      ;; Once `after-init-hook' finishes with `after-init-time' set, safety guard
      ;; self-removes on next load and falls back to disk.
      (should (load f-mod nil t t))
      (should (= tmod-sc-count 3))
      (should-not elpreload--short-circuit-active)
      (should-not (memq #'elpreload--mark-after-init-start after-init-hook))
      (should-not (memq #'elpreload--mark-after-init-end after-init-hook)))))

(ert-deftest elpreload-test-startup-advice-does-not-load-native-compiler ()
  "Advising `load' and `require' must not load `comp' (Emacs 29 `nadvice')."
  (skip-unless (featurep 'native-compile))
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (code
          "(progn
             (require 'elpreload)
             (when (featurep 'comp) (princ \"PRELOADED\") (kill-emacs 2))
             (setq after-init-time nil
                   elpreload--path-thunks (make-hash-table :test #'equal))
             (puthash \"/nonexistent/tmod.el\" t elpreload--path-thunks)
             (elpreload--install-short-circuit)
             (princ (format \"advised=%S \"
                            (and (advice-member-p
                                  #'elpreload--load-short-circuit-advice 'load)
                                 (advice-member-p
                                  #'elpreload--require-short-circuit-advice
                                  'require)
                                 t)))
             (elpreload--remove-short-circuit)
             (princ (format \"removed=%S native=%S comp=%S\"
                            (not (advice-member-p
                                  #'elpreload--load-short-circuit-advice 'load))
                            (and (memq 'native-compile features) t)
                            (featurep 'comp))))")
         (out (with-temp-buffer
                (call-process emacs-bin nil t nil
                              "-Q" "--batch" "-L" lib-dir "--eval" code)
                (buffer-string))))
    (should (string-match-p
             "advised=t removed=t native=t comp=nil" out))))

(ert-deftest elpreload-test-after-init-hook-error-releases-dispatch ()
  "`emacs-startup-hook' releases dispatch after an error in `after-init-hook'.
`normal-top-level' runs it from an `unwind-protect', so it still runs."
  (elpreload-test--with-sandbox
    (let* ((f-mod (elpreload-test--write-file
                   (expand-file-name "src/tmod-abort.el" sandbox)
                   ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-abort)\n")))
      (elpreload-test--make-manifest (list f-mod))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (let ((after-init-hook (copy-sequence after-init-hook)))
        (add-hook 'after-init-hook (lambda () (error "User after-init error")))
        (setq after-init-time (current-time))
        (should-error (run-hooks 'after-init-hook)))
      ;; `elpreload--mark-after-init-end' never ran: dispatch is still on.
      (should elpreload--in-after-init-hook)
      (should elpreload--short-circuit-active)
      (run-hooks 'emacs-startup-hook)
      (should-not elpreload--short-circuit-active)
      (should-not elpreload--in-after-init-hook)
      (should-not elpreload--path-thunks)
      (should-not (advice-member-p #'elpreload--load-short-circuit-advice
                                   'load)))))

(ert-deftest elpreload-test-trace-stops-recording-after-init-hook ()
  "Loads after `after-init-hook' are not traced, matching dispatch."
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-in (elpreload-test--write-file
                  (expand-file-name "tmod-in-hook.el" src-dir)
                  ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-in-hook)\n"))
           (f-late (elpreload-test--write-file
                    (expand-file-name "tmod-late.el" src-dir)
                    ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-late)\n"))
           (after-init-time nil))
      (elpreload--start-trace)
      (let ((after-init-hook (copy-sequence after-init-hook)))
        (add-hook 'after-init-hook (lambda () (load f-in nil t)))
        (setq after-init-time (current-time))
        (run-hooks 'after-init-hook))
      (load f-late nil t)
      (elpreload-build--finish-trace)
      (let ((sources (mapcar (lambda (m) (plist-get m :source))
                             (plist-get (elpreload--read-sexp-file
                                         (elpreload--path "manifest.eld"))
                                        :modules))))
        (should (member f-in sources))
        (should-not (member f-late sources))))))

(ert-deftest elpreload-test-start-trace-does-not-load-build-library ()
  "Starting a trace must not load `elpreload-build' or its dependencies."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (code "(progn (require 'elpreload) (elpreload--start-trace)
                  (princ (format \"build=%S bytecomp=%S tracing=%S\"
                                 (featurep 'elpreload-build) (featurep 'bytecomp)
                                 elpreload--tracing)))")
         (out (with-temp-buffer
                (call-process emacs-bin nil t nil
                              "-Q" "--batch" "-L" lib-dir "--eval" code)
                (buffer-string))))
    (should (string-match-p "build=nil bytecomp=nil tracing=t" out))))

(ert-deftest elpreload-test-require-thunk-without-provide-signals-once ()
  "A bundled file that does not provide its feature is evaluated only once."
  (elpreload-test--with-sandbox
    (let* ((f-mod (elpreload-test--write-file
                   (expand-file-name "src/tmod-noprov.el" sandbox)
                   ";;; -*- lexical-binding: t; -*-\n(defvar tmod-noprov-count 0)\n(setq tmod-noprov-count (1+ tmod-noprov-count))\n(provide 'tmod-noprov)\n"))
           (load-path (cons (file-name-directory f-mod) load-path))
           (after-init-time nil))
      (defvar tmod-noprov-count)
      (elpreload-test--make-manifest (list f-mod))
      (elpreload-build--execute-build)
      ;; The source no longer provides the feature, but the bundle still
      ;; maps it; the thunk runs and must not fall back to a disk load.
      (elpreload-test--write-file
       f-mod ";;; -*- lexical-binding: t; -*-\n(setq tmod-noprov-count (1+ tmod-noprov-count))\n")
      (should (elpreload-boot))
      (let ((rec (gethash 'tmod-noprov elpreload--feature-thunks)))
        (aset rec 3 (list '(setq tmod-noprov-count (1+ tmod-noprov-count)))))
      (setq tmod-noprov-count 0)
      (should-error (require 'tmod-noprov) :type 'error)
      (should (= tmod-noprov-count 1)))))

(ert-deftest elpreload-test-safety-owner-case-and-preloaded ()
  "Reject foreign-owned directories; exclusions are case-sensitive on POSIX."
  (unless (eq system-type 'windows-nt)
    (should-not (elpreload--excluded-path-p "/home/u/.emacs.d/lisp/Init.el"))
    (should (elpreload--excluded-path-p "/home/u/.emacs.d/init.el")))
  (should (elpreload-build--preloaded-file-p (locate-library "subr")))
  (should-not (elpreload-build--preloaded-file-p (locate-library "ert"))))

(ert-deftest elpreload-test-safe-directory-rejects-foreign-owner ()
  "A directory owned by another user is rejected (not checked on Windows)."
  (skip-unless (not (eq system-type 'windows-nt)))
  (let ((dir (make-temp-file "elpreload-owner-" t))
        (me (user-uid)))
    (unwind-protect
        (progn
          (should (elpreload--safe-directory-p dir))
          ;; Pretend to be another user instead of `chown', which needs root.
          (cl-letf (((symbol-function 'user-uid) (lambda () (1+ me))))
            (should-not (elpreload--safe-directory-p dir))
            ;; A directory that does not exist yet has no owner to check.
            (should (elpreload--safe-directory-p
                     (expand-file-name "new" dir)))))
      (delete-directory dir t))))

(ert-deftest elpreload-test-save-during-build-and-clean-timers ()
  "Saves during an async build are kept; `elpreload-clean' cancels timers."
  (skip-unless (executable-find "sleep"))
  (elpreload-test--with-sandbox
    (elpreload--write-state 'valid)
    (let* ((proc (make-process :name "tbuild" :command (list "sleep" "30")
                               :noquery t))
           (elpreload--build-process proc))
      (unwind-protect
          (progn
            (elpreload-build--mark-stale "test-save")
            ;; Persisted state is untouched while the build runs.
            (should (eq (plist-get (elpreload--read-state) :state) 'valid))
            (should elpreload-build--stale-during-build))
        (delete-process proc)
        (setq elpreload-build--stale-during-build nil)))
    (setq elpreload--build-process nil)
    (elpreload-build--mark-stale "test-save")
    (should (eq (plist-get (elpreload--read-state) :state) 'stale))
    (let ((debounce (run-at-time 3600 nil #'ignore))
          (idle (run-with-idle-timer 3600 nil #'ignore)))
      (setq elpreload--debounce-timer debounce
            elpreload--idle-timer idle)
      (elpreload-clean)
      (should-not (memq debounce timer-list))
      (should-not (memq idle timer-idle-list))
      (should-not elpreload--debounce-timer)
      (should-not elpreload--idle-timer))))

(ert-deftest elpreload-test-boot-after-startup-does-nothing ()
  "`elpreload-boot' after startup changes no state and installs nothing."
  (elpreload-test--with-sandbox
    (let* ((f-mod (elpreload-test--write-file
                   (expand-file-name "src/tmod-late-boot.el" sandbox)
                   ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-late-boot)\n")))
      (elpreload-test--make-manifest (list f-mod))
      (elpreload-build--execute-build)
      (setq after-init-time (current-time)
            elpreload--short-circuit-count 7
            elpreload--load-time 1.5)
      ;; With a valid bundle present: not loaded, counters kept.
      (should-not (elpreload-boot))
      (should (with-current-buffer elpreload-log-buffer-name
                (save-excursion
                  (goto-char (point-min))
                  (search-forward "startup has already finished" nil t))))
      (should-not elpreload--booted)
      (should-not elpreload--feature-thunks)
      (should-not elpreload--short-circuit-active)
      (should (= elpreload--short-circuit-count 7))
      (should (= elpreload--load-time 1.5))
      ;; Without a bundle: no trace is started.
      (delete-file (elpreload--path "preload.elc"))
      (should-not (elpreload-boot))
      (should-not elpreload--tracing)
      (should-not (memq #'elpreload--trace-recorder after-load-functions)))))

(ert-deftest elpreload-test-fresh-session-defaults ()
  "A freshly loaded library is not tracing and has nothing pending."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (code "(progn (require 'elpreload-build)
                  (princ (format \"%S %S %S\" elpreload--trace-paths
                                 elpreload--tracing
                                 elpreload-build--stale-during-build)))")
         (out (with-temp-buffer
                (call-process emacs-bin nil t nil
                              "-Q" "--batch" "-L" lib-dir "--eval" code)
                (buffer-string))))
    (should (string-match-p "nil nil nil\\'" out))))

(ert-deftest elpreload-test-native-comp-hidden-only-before-emacs-30 ()
  "Only Emacs older than 30 needs `native-compile' hidden while advising."
  (skip-unless (featurep 'native-compile))
  (let ((seen (lambda (major)
                (let ((emacs-major-version major)
                      inside)
                  (elpreload--call-without-native-comp-loading
                   (lambda () (setq inside (featurep 'native-compile))))
                  inside))))
    (should-not (funcall seen 29))
    (should (funcall seen 30))
    (should (funcall seen 31))
    (should (featurep 'native-compile))))

(ert-deftest elpreload-test-require-thunk-records-load-history ()
  "A bundled `require' inside a load records `(require . F)', and errors name it."
  (elpreload-test--with-sandbox
    (let* ((f-mod (elpreload-test--write-file
                   (expand-file-name "src/tmod-rh.el" sandbox)
                   ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-rh)\n")))
      (elpreload-test--make-manifest (list f-mod))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (let ((load-in-progress t)
            (current-load-list (list "outer-file")))
        (require 'tmod-rh)
        (should (member '(require . tmod-rh) current-load-list)))
      ;; Outside a load, or without a load list, nothing is recorded.
      (dolist (state '((nil . ("outer-file")) (t . nil)))
        (set 'features (delq 'tmod-rh features))
        (let ((load-in-progress (car state))
              (current-load-list (copy-sequence (cdr state))))
          (require 'tmod-rh)
          (should (equal current-load-list (cdr state)))))
      ;; A thunk that stops providing its feature names the loaded file.
      (set 'features (delq 'tmod-rh features))
      (let ((rec (gethash 'tmod-rh elpreload--feature-thunks)))
        (aset rec 0 "/bundled/loaded-name.el")
        (aset rec 3 nil))
      (let ((err (should-error (require 'tmod-rh))))
        (should (string-match-p "/bundled/loaded-name\\.el" (cadr err)))))))

(ert-deftest elpreload-test-trace-hooks-recording-and-finish ()
  "Recording ignores junk, survives a second start, and finishing cleans up."
  (elpreload-test--with-sandbox
    (let ((after-init-hook (copy-sequence after-init-hook))
          (emacs-startup-hook (copy-sequence emacs-startup-hook))
          (manifest (elpreload--path "manifest.eld"))
          (recording nil))
      (elpreload--trace-recorder "/before-trace.el")
      (should-not elpreload--trace-paths)
      ;; Finishing without a trace writes nothing.
      (elpreload-build--finish-trace)
      (should-not (file-exists-p manifest))
      (elpreload--start-trace)
      (elpreload--trace-recorder "/a.el")
      (elpreload--trace-recorder nil)
      (elpreload--start-trace)
      (should (equal elpreload--trace-paths '("/a.el")))
      (should (memq #'elpreload-build--finish-trace emacs-startup-hook))
      ;; Functions at ordinary depths still run before recording stops.
      (add-hook 'after-init-hook
                (lambda ()
                  (setq recording
                        (memq #'elpreload--trace-recorder after-load-functions)))
                50)
      (run-hooks 'after-init-hook)
      (should recording)
      (should-not (memq #'elpreload--trace-recorder after-load-functions))
      (elpreload-build--finish-trace)
      (should-not elpreload--tracing)
      (should-not elpreload--trace-paths)
      (should-not (memq #'elpreload--stop-recording after-init-hook))
      (should-not (memq #'elpreload-build--finish-trace emacs-startup-hook))
      (should-not (memq #'elpreload--trace-recorder after-load-functions))
      (should (file-exists-p manifest)))))

(ert-deftest elpreload-test-watch-paths-boundaries ()
  "Only strictly newer, existing paths among the first eight count."
  (elpreload-test--with-sandbox
    (let* ((bundle (elpreload-test--write-file
                    (elpreload--path "preload.elc") "x"))
           (old (elpreload-test--write-file
                 (expand-file-name "old" sandbox) "x"))
           (new (elpreload-test--write-file
                 (expand-file-name "new" sandbox) "x"))
           (base (current-time))
           (check (lambda (paths)
                    (let ((elpreload-watch-paths paths))
                      (elpreload--watch-paths-stale-p bundle)))))
      (set-file-times bundle base)
      (set-file-times old base)
      (set-file-times new (time-add base 10))
      (should-not (funcall check nil))
      (should-not (funcall check (list old)))
      (should-not (funcall check (list 42 (expand-file-name "gone" sandbox))))
      (should (funcall check (list 42 old new)))
      (should-not (funcall check (append (make-list elpreload-max-watch-paths old)
                                         (list new))))
      (delete-file bundle)
      (should-not (funcall check (list new))))))

(ert-deftest elpreload-test-boot-schedules-checks-when-idle ()
  "`idle-strict' and a `stale' bundle schedule one-shot idle timers."
  (elpreload-test--with-sandbox
    (let ((f-mod (elpreload-test--write-file
                  (expand-file-name "src/tmod-idle.el" sandbox)
                  ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-idle)\n"))
          (elpreload-freshness-mode 'idle-strict)
          (elpreload-auto-rebuild-on-stale t))
      (elpreload-test--make-manifest (list f-mod))
      (elpreload-build--execute-build)
      (elpreload--write-state 'stale)
      (should (elpreload-boot))
      (dolist (pair (list (cons elpreload--idle-timer
                                #'elpreload-build--schedule-idle-check)
                          (cons elpreload--debounce-timer
                                #'elpreload-build--schedule-debounced-rebuild)))
        (let ((timer (car pair)))
          (should (memq timer timer-idle-list))
          (should (eq (timer--function timer) (cdr pair)))
          (should-not (timer--repeat-delay timer))
          (should (zerop (float-time (list (timer--high-seconds timer)
                                           (timer--low-seconds timer)
                                           (timer--usecs timer))))))))))

(ert-deftest elpreload-test-synthesized-manifest-skips-preloaded ()
  "A manifest synthesized from `load-history' omits dumped libraries."
  (elpreload-test--with-sandbox
    (let* ((mine (elpreload-test--write-file
                  (expand-file-name "src/tmod-synth.el" sandbox)
                  ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-synth)\n"))
           (load-history (list (list mine)
                               (list (locate-library "subr"))
                               '(nil . nil))))
      (elpreload-build--ensure-manifest)
      (should (equal (mapcar (lambda (m) (plist-get m :source))
                             (plist-get (elpreload--read-sexp-file
                                         (elpreload--path "manifest.eld"))
                                        :modules))
                     (list mine)))
      ;; An existing manifest is kept as is.
      (let ((load-history nil))
        (elpreload-build--ensure-manifest))
      (should (plist-get (elpreload--read-sexp-file
                          (elpreload--path "manifest.eld"))
                         :modules)))))

(ert-deftest elpreload-test-build-command-uses-running-library ()
  "The worker loads the same `elpreload' as the running session."
  (let* ((dir (file-name-directory (symbol-file 'elpreload-boot 'defun)))
         (other (make-temp-file "elpreload-other-" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "elpreload.el" other))
          (let ((load-path (cons other load-path)))
            (should (equal (cadr (member "-L" (elpreload-build--build-command)))
                           dir))))
      (delete-directory other t))))

(ert-deftest elpreload-test-auto-rebuild-attempts-default-zero ()
  "A state without a recorded attempt count has made zero attempts."
  (elpreload-test--with-sandbox
    (elpreload--write-sexp-atomic
     (elpreload--path "state.eld")
     (list :format-version elpreload-format-version :state 'stale
           :manifest-hash "h"))
    (should (= (elpreload-build--auto-rebuild-attempts "h") 0))))

(ert-deftest elpreload-test-async-build-reapplies-stale-saves ()
  "After an async build, saves made while it ran mark the bundle stale."
  (skip-unless (executable-find "true"))
  (elpreload-test--with-sandbox
    (dolist (saved '(t nil))
      (elpreload--write-state 'valid)
      (setq elpreload-build--stale-during-build saved)
      (should (elpreload-build--run-async (list "true") process-environment
                                          30 'valid nil))
      (with-timeout (10 (ert-fail "sentinel did not run"))
        (while elpreload--build-process
          (accept-process-output nil 0.05)))
      (should-not elpreload-build--stale-during-build)
      (should (eq (plist-get (elpreload--read-state) :state)
                  (if saved 'stale 'valid))))))

(ert-deftest elpreload-test-mark-stale-schedules-rebuild ()
  "A stale mark schedules a rebuild only when enabled and interactive."
  (skip-unless (executable-find "true"))
  (elpreload-test--with-sandbox
    ;; A finished build process does not postpone the mark.
    (let ((proc (make-process :name "tdone" :command (list "true")
                              :noquery t)))
      (while (process-live-p proc)
        (accept-process-output proc 0.05))
      (let ((elpreload--build-process proc))
        (elpreload--write-state 'valid)
        (elpreload-build--mark-stale "test")
        (should (eq (plist-get (elpreload--read-state) :state) 'stale))))
    (pcase-dolist (`(,auto ,batch ,scheduled)
                   '((t nil t) (nil nil nil) (t t nil)))
      (let ((elpreload-auto-rebuild-on-stale auto)
            (noninteractive batch))
        (when (timerp elpreload--debounce-timer)
          (cancel-timer elpreload--debounce-timer))
        (setq elpreload--debounce-timer nil)
        (elpreload-build--mark-stale)
        (should (eq (not (null elpreload--debounce-timer)) scheduled))))))

;;;; Macros the build worker does not know

(defun elpreload-test--lisp (dir name &rest forms)
  "Write library NAME made of FORMS (strings) into DIR and return its path."
  (elpreload-test--write-file
   (expand-file-name (concat name ".el") dir)
   (concat ";;; -*- lexical-binding: t; -*-\n"
           (mapconcat #'identity forms "\n")
           (format "\n(provide '%s)\n" name))))

(defun elpreload-test--excluded-sources ()
  "Return base names of manifest modules marked as excluded."
  (delq nil
        (mapcar (lambda (m)
                  (and (plist-get m :excluded)
                       (file-name-base (plist-get m :source))))
                (plist-get (elpreload--read-sexp-file
                            (elpreload--path "manifest.eld"))
                           :modules))))

(defun elpreload-test--build-with-macros (macros files)
  "Build FILES with a manifest whose session macros are MACROS."
  (elpreload--write-sexp-atomic
   (elpreload--path "manifest.eld")
   (plist-put (elpreload-test--make-manifest files) :macros macros))
  (elpreload-build--execute-build))

(ert-deftest elpreload-test-unrequired-macro-loads-from-disk ()
  "A file using a macro it does not require must not break in the bundle."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "src/" sandbox))
           (mac (elpreload-test--lisp
                 dir "tmac-def" "(defmacro tmac-twice (x) `(list ,x ,x))"))
           (user (elpreload-test--lisp
                  dir "tmac-user" "(defun tmac-user-get () (tmac-twice 1))"))
           (good (elpreload-test--lisp
                  dir "tmac-good" "(require 'tmac-def)"
                  "(defun tmac-good-get () (tmac-twice 2))"))
           (load-path (cons dir load-path)))
      (unwind-protect
          (progn
            ;; The session knows the macro, the `emacs -Q' worker does not.
            (load mac nil t t)
            (elpreload--write-sexp-atomic
             (elpreload--path "manifest.eld")
             (elpreload-build--build-manifest-from-paths (list mac user good)))
            (should (elpreload-rebuild t))
            (should (equal (elpreload-test--excluded-sources) '("tmac-user")))
            (set 'features (delq 'tmac-def features))
            (fmakunbound 'tmac-twice)
            (should (elpreload-boot))
            (should (gethash 'tmac-good elpreload--feature-thunks))
            (should-not (gethash 'tmac-user elpreload--feature-thunks))
            (require 'tmac-def)
            (require 'tmac-user)
            (require 'tmac-good)
            (should (equal (funcall 'tmac-user-get) '(1 1)))
            (should (equal (funcall 'tmac-good-get) '(2 2))))
        (fmakunbound 'tmac-twice)))))

(ert-deftest elpreload-test-macro-exclusion-cache-ratio-and-report ()
  "Exclusion follows the macro list, is cached, and is not a failure."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "src/" sandbox))
           (user (elpreload-test--lisp
                  dir "tmx-user" "(defun tmx-user-get () (tmx-unknown 1))"))
           ;; Fails to compile after already calling an unknown macro.
           (broken-macro (elpreload-test--lisp
                          dir "tmx-broken-macro"
                          "(defun tmx-b () (tmx-unknown 1))"
                          "(eval-when-compile (error \"needs macro\"))"))
           (broken (elpreload-test--lisp
                    dir "tmx-broken" "(eval-when-compile (error \"plain\"))"))
           (ok (elpreload-test--lisp
                dir "tmx-ok" "(defun tmx-ok () (list (tmx-plain-function)))"))
           (compiled nil)
           (spy (lambda (src &rest _) (push (file-name-base src) compiled)))
           (build (lambda (macros files ratio)
                    (setq compiled nil)
                    (let ((elpreload-max-failure-ratio ratio))
                      (elpreload-test--build-with-macros macros files)))))
      (advice-add 'elpreload-build--compile-one-to-cache :before spy)
      (unwind-protect
          (let ((res (funcall build '(tmx-unknown) (list user broken-macro ok)
                              0.0)))
            ;; Neither excluded file counts as a failure.
            (should (= (plist-get res :bundled) 1))
            (should (= (plist-get res :errors) 0))
            (should (equal (plist-get res :macro-excluded)
                           (list (format "%s (tmx-unknown)" user)
                                 (format "%s (tmx-unknown)" broken-macro))))
            (should (equal (elpreload-test--excluded-sources)
                           '("tmx-user" "tmx-broken-macro")))
            (should (equal (plist-get (elpreload--read-sexp-file
                                       (elpreload--path "manifest.eld"))
                                      :macros)
                           '(tmx-unknown)))
            ;; Cached result: same decision without compiling again, while
            ;; the file that failed to compile is retried.
            (funcall build '(tmx-unknown) (list user broken-macro ok) 0.0)
            (should (equal compiled '("tmx-broken-macro")))
            (should (member "tmx-user" (elpreload-test--excluded-sources)))
            ;; Without that macro in the session the cached file is bundled.
            (should (= (plist-get (funcall build nil (list user ok) 0.0)
                                  :bundled)
                       2))
            (should-not compiled)
            (should-not (elpreload-test--excluded-sources))
            ;; Excluded files leave the failure-ratio denominator.
            (should-error (funcall build '(tmx-unknown)
                                   (list user broken ok) 0.4)
                          :type 'elpreload-build-error))
        (advice-remove 'elpreload-build--compile-one-to-cache spy)))))

(ert-deftest elpreload-test-cache-without-recorded-calls-is-recompiled ()
  "A cache entry that predates call recording cannot be trusted."
  (elpreload-test--with-sandbox
    (let* ((src (elpreload-test--lisp
                 (expand-file-name "src/" sandbox) "tmx-old"
                 "(defun tmx-old () (tmx-old-unknown (car nil)))"))
           (meta (expand-file-name "meta.eld" (elpreload--cache-dir)))
           (compiled 0)
           (spy (lambda (&rest _) (setq compiled (1+ compiled))))
           (entry (lambda ()
                    (cdar (plist-get (elpreload--read-sexp-file meta)
                                     :entries)))))
      (elpreload-test--make-manifest (list src))
      (elpreload-build--execute-build)
      ;; Only the unknown name is recorded, not `car'.
      (should (equal (plist-get (funcall entry) :unresolved)
                     '(tmx-old-unknown)))
      (let ((data (elpreload--read-sexp-file meta)))
        (elpreload--write-sexp-atomic
         meta
         (plist-put data :entries
                    (mapcar (lambda (pair)
                              (list (car pair)
                                    :mtime (plist-get (cdr pair) :mtime)
                                    :size (plist-get (cdr pair) :size)
                                    :status 'ok))
                            (plist-get data :entries)))))
      (advice-add 'elpreload-build--compile-one-to-cache :before spy)
      (unwind-protect
          (elpreload-build--execute-build)
        (advice-remove 'elpreload-build--compile-one-to-cache spy))
      (should (= compiled 1))
      (should (plist-member (funcall entry) :unresolved)))))

(ert-deftest elpreload-test-macro-records-after-source-changes ()
  "Recorded calls follow the source that was compiled, never an older one."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "src/" sandbox))
           (src (elpreload-test--lisp
                 dir "tmx-chg" "(defun tmx-chg () (tmx-first))"))
           (meta (expand-file-name "meta.eld" (elpreload--cache-dir)))
           (rewrite (lambda (body)
                      (elpreload-test--lisp dir "tmx-chg" body)
                      (set-file-times src (time-add (current-time) 7))))
           (pending t)
           ;; Edit the source while the first compilation is running.
           (spy (lambda (&rest _)
                  (when pending
                    (setq pending nil)
                    (funcall rewrite
                             "(defun tmx-chg () (tmx-zz) (tmx-second))")))))
      (advice-add 'elpreload-build--compile-one-to-cache :after spy)
      (unwind-protect
          (elpreload-test--build-with-macros nil (list src))
        (advice-remove 'elpreload-build--compile-one-to-cache spy))
      (should (equal (plist-get (cdar (plist-get (elpreload--read-sexp-file meta)
                                                 :entries))
                                :unresolved)
                     '(tmx-second tmx-zz)))
      ;; Several macros are reported in a stable, sorted order.
      (funcall rewrite "(defun tmx-chg () (tmx-zz) (tmx-aa))")
      (let ((ok (elpreload-test--lisp dir "tmx-other" "(defvar tmx-other 1)")))
        (cl-flet ((build2 (macros)
                    (elpreload-test--build-with-macros macros (list src ok))))
          (should (equal (plist-get (build2 '(tmx-aa tmx-zz)) :macro-excluded)
                         (list (format "%s (tmx-aa tmx-zz)" src))))
          ;; The file now fails to compile: its earlier cache must not be
          ;; revived once the macro disappears from the session.
          (funcall rewrite
                   "(defun tmx-chg () (tmx-aa))\n(eval-when-compile (error \"x\"))")
          (should (plist-get (build2 '(tmx-aa)) :macro-excluded))
          (let ((elpreload-max-failure-ratio 0.9))
            (let ((res (build2 nil)))
              (should (= (plist-get res :errors) 1))
              (should (= (plist-get res :bundled) 1)))))))))

;;;; Libraries the compiler loads

(ert-deftest elpreload-test-helper-and-macro-edits-reach-users ()
  "Editing a macro, or a function it calls, rebuilds the files using it."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "src/" sandbox))
           (helper (elpreload-test--lisp
                    dir "tdep-helper" "(defun tdep-help () \"old\")"))
           (mac (elpreload-test--lisp
                 dir "tdep-mac" "(require 'tdep-helper)"
                 "(defmacro tdep-m () (concat (tdep-help) \"-1\"))"))
           (user (elpreload-test--lisp
                  dir "tdep-user" "(require 'tdep-mac)"
                  "(defun tdep-user-get () (tdep-m))"))
           (load-path (cons dir load-path))
           (edit (lambda (name seconds &rest forms)
                   (set-file-times
                    (apply #'elpreload-test--lisp dir name forms)
                    (time-add (current-time) seconds)))))
      (elpreload-test--make-manifest (list helper mac user))
      (should (elpreload-rebuild t))
      (funcall edit "tdep-helper" 5 "(defun tdep-help () \"new\")")
      (funcall edit "tdep-mac" 7 "(require 'tdep-helper)"
               "(defmacro tdep-m () (concat (tdep-help) \"-2\"))")
      (should (elpreload-rebuild t))
      (should (elpreload-boot))
      (require 'tdep-user)
      (should (equal (funcall 'tdep-user-get) "new-2")))))

(ert-deftest elpreload-test-dependency-change-recompiles-everything ()
  "Only a change in a library the compiler loaded discards the whole cache."
  (elpreload-test--with-sandbox
    (let* ((lib (elpreload-test--lisp
                 (expand-file-name "lib/" sandbox) "tdp-lib"))
           (dir (expand-file-name "src/" sandbox))
           (user (elpreload-test--lisp dir "tdp-user" "(require 'tdp-lib)"))
           (leaf (elpreload-test--lisp dir "tdp-leaf"))
           (load-path (cons (file-name-directory lib) load-path))
           (meta-file (expand-file-name "meta.eld" (elpreload--cache-dir)))
           (hooks (copy-sequence after-load-functions))
           (compiled nil)
           (spy (lambda (src &rest _) (push (file-name-base src) compiled)))
           (build (lambda ()
                    (setq compiled nil)
                    (set 'features (delq 'tdp-lib features))
                    (elpreload-build--execute-build)
                    (sort compiled #'string<)))
           (meta (lambda () (elpreload--read-sexp-file meta-file)))
           (all '("tdp-leaf" "tdp-user"))
           (later 0)
           (touch (lambda (file)
                    (setq later (+ later 5))
                    (set-file-times file (time-add (current-time) later)))))
      (elpreload-test--make-manifest (list user leaf))
      (advice-add 'elpreload-build--compile-one-to-cache :before spy)
      (unwind-protect
          (progn
            (should (equal (funcall build) all))
            (should (assoc lib (plist-get (funcall meta) :dependencies)))
            (should (equal after-load-functions hooks))
            ;; Nothing is loaded when everything is cached; the record stays.
            (should-not (funcall build))
            (should (assoc lib (plist-get (funcall meta) :dependencies)))
            (funcall touch leaf)
            (should (equal (funcall build) '("tdp-leaf")))
            (funcall touch lib)
            (should (equal (funcall build) all))
            (should (with-current-buffer elpreload-log-buffer-name
                      (save-excursion
                        (goto-char (point-min))
                        (search-forward (format "%s changed" lib) nil t))))
            ;; A recorded library without a status, such as a vanished one.
            (let ((data (funcall meta)))
              (elpreload--write-sexp-atomic
               meta-file
               (plist-put data :dependencies
                          (cons (list (expand-file-name "gone.el" sandbox))
                                (plist-get data :dependencies)))))
            (should (equal (funcall build) all))
            (should-not (funcall build))
            ;; A malformed cache record is skipped; the others still count.
            (let ((data (funcall meta)))
              (elpreload--write-sexp-atomic
               meta-file
               (plist-put data :entries
                          (append (list 42 (cons 7 nil))
                                  (plist-get data :entries)))))
            (should-not (funcall build))
            ;; Metadata that never recorded libraries is not trusted.
            (let ((data (funcall meta)))
              (elpreload--write-sexp-atomic
               meta-file
               (list :format-version (plist-get data :format-version)
                     :emacs-version (plist-get data :emacs-version)
                     :entries (plist-get data :entries))))
            (should (equal (funcall build) all)))
        (advice-remove 'elpreload-build--compile-one-to-cache spy)))))

(ert-deftest elpreload-test-dependency-edited-during-build-is-noticed ()
  "The status seen first is kept, so the next build compiles again."
  (elpreload-test--with-sandbox
    (let* ((lib (elpreload-test--lisp
                 (expand-file-name "lib/" sandbox) "tdq-lib"))
           (load-form (format "(eval-when-compile (load %S nil t t))" lib))
           (dir (expand-file-name "src/" sandbox))
           (one (elpreload-test--lisp dir "tdq-one" load-form))
           (two (elpreload-test--lisp dir "tdq-two" load-form))
           (compiled 0)
           (spy (lambda (&rest _)
                  (setq compiled (1+ compiled))
                  (when (= compiled 1)
                    (set-file-times lib (time-add (current-time) 9))))))
      (elpreload-test--make-manifest (list one two))
      (advice-add 'elpreload-build--compile-one-to-cache :after spy)
      (unwind-protect
          (progn
            (elpreload-build--execute-build)
            (setq compiled 1)
            (elpreload-build--execute-build))
        (advice-remove 'elpreload-build--compile-one-to-cache spy))
      (should (= compiled 3)))))

(ert-deftest elpreload-test-session-macros-and-advice-cleanup ()
  "Only macros are listed, and the compiler advice does not remain."
  (unwind-protect
      (progn
        (defalias 'tmx-listed-macro (cons 'macro (lambda () nil)))
        (defalias 'tmx-listed-function (lambda () nil))
        (let ((macros (elpreload-build--session-macros)))
          (should (memq 'tmx-listed-macro macros))
          (should (memq 'when macros))
          (should-not (memq 'tmx-listed-function macros))
          (should (equal macros (sort (copy-sequence macros) #'string<)))))
    (fmakunbound 'tmx-listed-macro)
    (fmakunbound 'tmx-listed-function))
  (let ((before nil)
        (after nil))
    (advice-mapc (lambda (fn _) (push fn before)) 'byte-compile-normal-call)
    (elpreload-test--with-sandbox
      (elpreload-build--compile-one-to-cache
       (elpreload-test--lisp (expand-file-name "src/" sandbox) "tmx-adv" "")
       (expand-file-name "tmx-adv.elc" sandbox)))
    (advice-mapc (lambda (fn _) (push fn after)) 'byte-compile-normal-call)
    (should (equal before after))))

(ert-deftest elpreload-test-nobc-negative-cache-and-versioned-cache ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-ok (elpreload-test--write-file
                  (expand-file-name "tmod-ok.el" src-dir)
                  ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-ok)\n"))
           (f-nobc (elpreload-test--write-file
                    (expand-file-name "tmod-nobc.el" src-dir)
                    ";;; -*- no-byte-compile: t; lexical-binding: t; -*-\n(provide 'tmod-nobc)\n")))
      (elpreload-test--make-manifest (list f-ok f-nobc))
      (let ((res1 (elpreload-build--execute-build)))
        (should (= (plist-get res1 :bundled) 1))
        (should (= (plist-get res1 :nobc) 1))
        (should (file-directory-p (elpreload--cache-dir)))
        (should (file-exists-p (expand-file-name "meta.eld" (elpreload--cache-dir)))))
      ;; Second build hits negative cache without invoking byte-compile-file.
      (let ((compile-calls 0))
        (cl-letf (((symbol-function 'byte-compile-file)
                   (lambda (&rest _) (setq compile-calls (1+ compile-calls)) t)))
          (elpreload-test--make-manifest (list f-ok f-nobc))
          (let ((res2 (elpreload-build--execute-build)))
            (should (= compile-calls 0))
            (should (= (plist-get res2 :bundled) 1))
            (should (= (plist-get res2 :nobc) 1))))))))

(ert-deftest elpreload-test-failure-ratio-and-zero-targets-preserve-old ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-good (elpreload-test--write-file
                    (expand-file-name "tmod-good.el" src-dir)
                    ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-good)\n"))
           (f-bad (elpreload-test--write-file
                   (expand-file-name "tmod-bad.el" src-dir)
                   "(defun broken (")))
      ;; First create a valid bundle.
      (elpreload-test--make-manifest (list f-good))
      (elpreload-build--execute-build)
      (let ((old-bytes (elpreload-build--read-unibyte (elpreload--path "preload.elc"))))
        ;; 1 error out of 2 attempts = 50% > 10% -> must abort and preserve old bundle.
        (elpreload-test--make-manifest (list f-good f-bad))
        (should-error (elpreload-build--execute-build) :type 'elpreload-build-error)
        (should (string= (elpreload-build--read-unibyte (elpreload--path "preload.elc"))
                         old-bytes))
        ;; 0 modules -> must abort with elpreload-build-error.
        (elpreload-test--make-manifest nil)
        (should-error (elpreload-build--execute-build) :type 'elpreload-build-error)))))

(ert-deftest elpreload-test-max-files-truncation ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (elpreload-max-files 2)
           (files (mapcar (lambda (i)
                            (elpreload-test--write-file
                             (expand-file-name (format "tmod-trunc-%d.el" i) src-dir)
                             (format ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-trunc-%d)\n" i)))
                          '(1 2 3))))
      (elpreload-test--make-manifest files)
      (let ((res (elpreload-build--execute-build)))
        (should (= (plist-get res :bundled) 2))))))

(ert-deftest elpreload-test-quarantine-broken-and-no-partial-trace ()
  (elpreload-test--with-sandbox
    (let ((bundle (elpreload--path "preload.elc")))
      (elpreload-test--write-file bundle "corrupted non-elc content (((")
      (elpreload--write-state 'valid)
      (let ((saved-lfn load-file-name))
        (should-not (elpreload-boot))
        (should (eq elpreload--state 'broken))
        (should-not elpreload--tracing)
        (should-not (file-exists-p bundle))
        (should (file-exists-p (concat bundle ".broken")))
        (should (equal load-file-name saved-lfn))))))

(ert-deftest elpreload-test-after-load-hook-error-isolated ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-iso (elpreload-test--write-file
                   (expand-file-name "tmod-iso.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-iso)\n")))
      (elpreload-test--make-manifest (list f-iso))
      (elpreload-build--execute-build)
      (with-eval-after-load 'tmod-iso
        (error "user hook boom"))
      (let ((after-init-time nil))
        (should (elpreload-boot))
        ;; The thunk runs the failing `eval-after-load' form; `require'
        ;; must still succeed and the error must only be logged.
        (should (eq (require 'tmod-iso) 'tmod-iso))
        (should (= elpreload--short-circuit-count 1)))
      (should (eq elpreload--state 'valid))
      (should (file-exists-p (elpreload--path "preload.elc")))
      (should (with-current-buffer elpreload-log-buffer-name
                (save-excursion
                  (goto-char (point-min))
                  (search-forward "after-load hook error" nil t)))))))

(ert-deftest elpreload-test-lock-and-clean-safety ()
  (elpreload-test--with-sandbox
    ;; Stale lock is recovered atomically.
    (elpreload-test--write-file
     (elpreload--path "build.lock")
     "(:pid 99999999 :created-at 1.0 :host \"x\")\n")
    (should (elpreload-build--acquire-lock))
    (elpreload-build--release-lock)
    (should-not (file-exists-p (elpreload--path "build.lock")))
    ;; Active lock owned by current PID blocks concurrent acquire.
    (should (elpreload-build--acquire-lock))
    (should-error (elpreload-build--acquire-lock) :type 'elpreload-lock-error)
    (elpreload-build--release-lock)
    ;; Clean refuses when state is building.
    (let ((elpreload--state 'building))
      (should-error (elpreload-clean) :type 'elpreload-lock-error))
    ;; Clean refuses unsafe directory.
    (let ((elpreload-directory "/"))
      (should-error (elpreload-clean) :type 'elpreload-unsafe-directory-error))
    ;; Normal clean removes artifacts and resets state to missing, but never
    ;; follows a symlink out of `elpreload-directory'.
    (let ((outside (elpreload-test--write-file
                    (expand-file-name "outside/keep.eld" sandbox) "keep")))
      (dolist (name '("preload.elc" "preload.elc.broken" "state.eld"))
        (elpreload-test--write-file (elpreload--path name) "dummy"))
      (elpreload-test--write-file
       (expand-file-name "cache/x/y.elc" elpreload-directory) "dummy")
      (make-symbolic-link outside (elpreload--path "manifest.eld"))
      (should (elpreload-clean))
      (should (eq elpreload--state 'missing))
      (dolist (name '("preload.elc" "preload.elc.broken" "state.eld" "cache"))
        (should-not (file-exists-p (elpreload--path name))))
      (should (file-exists-p outside))
      (should (equal (with-temp-buffer (insert-file-contents outside)
                                       (buffer-string))
                     "keep")))))

(ert-deftest elpreload-test-freshness-watch-and-idle-strict ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-m (elpreload-test--write-file
                 (expand-file-name "tmod-fresh.el" src-dir)
                 ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-fresh)\n")))
      (elpreload-test--make-manifest (list f-m))
      (elpreload-build--execute-build)
      (should (eq (elpreload-build--manifest-sources-stale-p) 'fresh))
      ;; Modify source file -> idle-strict detects stale.
      (elpreload-test--write-file f-m ";;; -*- lexical-binding: t; -*-\n(defvar tmod-fresh-2 t)\n(provide 'tmod-fresh)\n")
      (should (eq (elpreload-build--manifest-sources-stale-p) 'stale))
      ;; watch-dirs mode detects newer file.
      (let ((elpreload-watch-paths (list f-m)))
        (set-file-times f-m (time-add (current-time) 5))
        (should (elpreload--watch-paths-stale-p (elpreload--path "preload.elc")))))))

(ert-deftest elpreload-test-sync-rebuild-subprocess ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-sub (elpreload-test--write-file
                   (expand-file-name "tmod-sub.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defun tmod-sub-fn () 42)\n(provide 'tmod-sub)\n"))
           (after-init-time nil))
      (set 'features (delq 'tmod-sub (copy-sequence features)))
      (elpreload-test--make-manifest (list f-sub))
      (should (elpreload-rebuild t))
      (should (eq elpreload--state 'valid))
      (should (file-exists-p (elpreload--path "preload.elc")))
      (should (elpreload-boot))
      (should (eq (require 'tmod-sub) 'tmod-sub))
      (should (= (tmod-sub-fn) 42))
      ;; Failing sync rebuild returns nil, preserves the old bundle,
      ;; releases the lock, and restores the previous state.
      (elpreload-test--make-manifest nil)
      (should-not (elpreload-rebuild t))
      (should (file-exists-p (elpreload--path "preload.elc")))
      (should-not (file-exists-p (elpreload-build--lock-file)))
      (should (eq elpreload--state 'valid))
      (should (eq (plist-get (elpreload--read-state) :state) 'valid))
      (should (plist-get (elpreload--read-state) :last-error)))))

;;;; 4. Config-change tracking, invalidation, after-save, and context mismatch

(ert-deftest elpreload-test-sync-rebuild-quit-restores-state ()
  "C-g during a synchronous rebuild must not leave the state `building'."
  (skip-unless (executable-find "sleep"))
  (elpreload-test--with-sandbox
    (elpreload-test--make-manifest nil)
    (elpreload--write-state 'stale)
    (let ((timer (run-with-timer 0.3 nil (lambda () (signal 'quit nil)))))
      (unwind-protect
          (cl-letf (((symbol-function 'elpreload-build--build-command)
                     (lambda () (list "sleep" "30"))))
            (setq elpreload--state 'stale)
            (should (eq (condition-case nil
                            (progn (elpreload-rebuild t) 'finished)
                          (quit 'quit))
                        'quit)))
        (cancel-timer timer)))
    (should (eq elpreload--state 'stale))
    (should (eq (plist-get (elpreload--read-state) :state) 'stale))
    (should (string-match-p "quit"
                            (plist-get (elpreload--read-state) :last-error)))
    (should-not (file-exists-p (elpreload-build--lock-file)))))

(ert-deftest elpreload-test-auto-build-attempts-per-manifest-hash ()
  "Automatic builds after a trace stop at the limit for the same manifest."
  (elpreload-test--with-sandbox
    (let* ((src (elpreload-test--write-file
                 (expand-file-name "src/tmod-att.el" sandbox)
                 ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-att)\n"))
           (elpreload-auto-build-on-trace t)
           (noninteractive nil)
           (calls nil)
           (manifest-hash
            (lambda ()
              (plist-get (elpreload--read-sexp-file
                          (elpreload--path "manifest.eld"))
                         :manifest-hash)))
           (set-attempts
            (lambda (hash n)
              (elpreload--write-state 'missing
                                      (list :manifest-hash hash
                                            :auto-rebuild-attempts n
                                            :config-stats nil))))
           (trace-once
            (lambda ()
              (setq calls nil)
              (elpreload--start-trace)
              (setq elpreload--trace-paths (list src))
              (elpreload-build--finish-trace))))
      (cl-letf (((symbol-function 'elpreload-rebuild)
                 (lambda (&rest args) (push args calls) nil)))
        ;; The build after a trace counts as automatic.
        (funcall trace-once)
        (should (equal calls '((nil t))))
        ;; Limit reached for the same manifest: no build.
        (funcall set-attempts (funcall manifest-hash)
                 elpreload-max-auto-rebuild-attempts)
        (funcall trace-once)
        (should-not calls)
        ;; Attempts recorded for another manifest do not count.
        (funcall set-attempts "other-hash" elpreload-max-auto-rebuild-attempts)
        (funcall trace-once)
        (should (equal calls '((nil t))))))
    ;; Failures restart from zero when the manifest hash changes.
    (elpreload--write-state 'stale (list :manifest-hash "old-hash"
                                         :auto-rebuild-attempts 2
                                         :config-stats nil))
    (elpreload--write-sexp-atomic (elpreload--path "manifest.eld")
                                  (list :manifest-hash "new-hash"))
    (elpreload-build--record-failure 'stale "boom" t)
    (should (equal (plist-get (elpreload--read-state) :manifest-hash)
                   "new-hash"))
    (should (= (plist-get (elpreload--read-state) :auto-rebuild-attempts) 1))
    (elpreload-build--record-failure 'stale "boom" t)
    (should (= (plist-get (elpreload--read-state) :auto-rebuild-attempts) 2))))

(ert-deftest elpreload-test-config-stats-and-exclusions ()
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/per-init.el"))
  (should (elpreload--excluded-path-p "/home/u/.emacs.d/per-init-after.elc"))
  (should-not (elpreload--config-stats-changed-p nil))
  (should-not (elpreload--config-stats-changed-p '()))
  (should-not (elpreload--config-stats-changed-p "corrupt"))
  (let ((rec (list (list :path "/a/init.el" :exists t :mtime 100.0 :size 50)
                   (list :path "/a/custom.el" :exists nil :mtime nil :size nil))))
    (should-not
     (elpreload--config-stats-changed-p
      rec
      (lambda (p)
        (if (string= p "/a/init.el")
            (list :path p :exists t :mtime 100.0 :size 50)
          (list :path p :exists nil :mtime nil :size nil)))))
    ;; mtime changed.
    (should
     (elpreload--config-stats-changed-p
      rec
      (lambda (p)
        (if (string= p "/a/init.el")
            (list :path p :exists t :mtime 101.0 :size 50)
          (list :path p :exists nil :mtime nil :size nil)))))
    ;; size changed.
    (should
     (elpreload--config-stats-changed-p
      rec
      (lambda (p)
        (if (string= p "/a/init.el")
            (list :path p :exists t :mtime 100.0 :size 51)
          (list :path p :exists nil :mtime nil :size nil)))))
    ;; previously non-existent custom.el was created.
    (should
     (elpreload--config-stats-changed-p
      rec
      (lambda (p)
        (if (string= p "/a/init.el")
            (list :path p :exists t :mtime 100.0 :size 50)
          (list :path p :exists t :mtime 200.0 :size 10)))))
    ;; previously existing init.el was deleted.
    (should
     (elpreload--config-stats-changed-p
      rec
      (lambda (p)
        (list :path p :exists nil :mtime nil :size nil)))))
  ;; Explicit config list respects cap and deduplicates.
  (let* ((many (mapcar (lambda (i) (format "/tmp/cfg-%d.el" i))
                       (number-sequence 1 12)))
         (resolved (elpreload--resolve-config-files many)))
    (should (= (length resolved) elpreload-max-config-files))))

(ert-deftest elpreload-test-config-change-auto-retrace ()
  (elpreload-test--with-sandbox
    (let* ((ued (expand-file-name "ued/" sandbox))
           (init-f (elpreload-test--write-file
                    (expand-file-name "init.el" ued) "(setq dummy 1)\n"))
           (cust-f (elpreload-test--write-file
                    (expand-file-name "custom.el" ued) "(setq dummy-c 1)\n"))
           (src-dir (expand-file-name "src/" sandbox))
           (mod-a (elpreload-test--write-file
                   (expand-file-name "tmod-cfg-a.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defvar tmod-cfg-a-loaded t)\n(provide 'tmod-cfg-a)\n"))
           (mod-b (elpreload-test--write-file
                   (expand-file-name "tmod-cfg-b.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defvar tmod-cfg-b-loaded t)\n(provide 'tmod-cfg-b)\n"))
           (user-emacs-directory ued)
           (user-init-file init-f)
           (custom-file cust-f))
      (let ((manifest (elpreload-build--build-manifest-from-paths (list mod-a mod-b))))
        (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") manifest)
        (elpreload-build--execute-build))
      ;; Unchanged config -> fast boot succeeds.
      (should (elpreload-boot))
      (should (eq elpreload--state 'valid))
      ;; Edit init.el (simulating removal of pkg-b) -> next boot auto-retraces,
      ;; does NOT load old bundle (no ghost load of removed pkg-b).
      (setq tmod-cfg-b-loaded nil)
      (elpreload-test--write-file init-f "(setq dummy 2) ;; removed pkg-b\n")
      (set-file-times init-f (time-add (current-time) 5))
      (elpreload--remove-short-circuit)
      (setq elpreload--feature-thunks nil)
      (should-not (elpreload-boot))
      (should elpreload--tracing)
      ;; The old bundle (still holding tmod-cfg-b) must not be registered.
      (should-not elpreload--feature-thunks)
      (should-not tmod-cfg-b-loaded)
      ;; Finish trace with only mod-a, rebuild -> new bundle loads cleanly.
      (setq elpreload--trace-paths (list mod-a))
      (elpreload-build--finish-trace)
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (should (= elpreload--bundle-file-count 1))
      ;; Edit custom-file -> also triggers automatic retrace.
      (elpreload-test--write-file cust-f "(setq dummy-c 2)\n")
      (set-file-times cust-f (time-add (current-time) 10))
      (should-not (elpreload-boot))
      (should elpreload--tracing))))

(ert-deftest elpreload-test-rebuild-on-next-boot ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (mod (elpreload-test--write-file
                 (expand-file-name "tmod-inv.el" src-dir)
                 ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-inv)\n")))
      (elpreload-test--make-manifest (list mod))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (should (eq elpreload--state 'valid))
      (should (elpreload-rebuild-on-next-boot))
      (should (eq (plist-get (elpreload--read-state) :state) 'retrace))
      ;; Existing preload.elc is kept safely until replacement succeeds.
      (should (file-exists-p (elpreload--path "preload.elc")))
      ;; Next boot retraces instead of loading old bundle.
      (should-not (elpreload-boot))
      (should elpreload--tracing))))

(ert-deftest elpreload-test-after-save-hook-marks-stale ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (bundled (elpreload-test--write-file
                     (expand-file-name "tmod-asave.el" src-dir)
                     ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-asave)\n"))
           (other (elpreload-test--write-file
                   (expand-file-name "tmod-unrelated.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-unrelated)\n")))
      (elpreload-test--make-manifest (list bundled))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (should (eq elpreload--state 'valid))
      ;; Saving an unrelated file must NOT mark stale.
      (let ((buffer-file-name other))
        (elpreload--on-after-save))
      (should (eq (plist-get (elpreload--read-state) :state) 'valid))
      ;; When disabled, saving even a bundled file must NOT mark stale.
      (let ((elpreload-watch-after-save nil)
            (buffer-file-name bundled))
        (elpreload--on-after-save))
      (should (eq (plist-get (elpreload--read-state) :state) 'valid))
      ;; When enabled, saving a bundled file through `save-buffer' (that is,
      ;; through the hook installed by `elpreload-boot') marks stale.
      (should (memq #'elpreload--on-after-save after-save-hook))
      (with-current-buffer (find-file-noselect bundled)
        (unwind-protect
            (progn
              (goto-char (point-max))
              (insert ";; edited\n")
              (let ((inhibit-message t)) (save-buffer)))
          (kill-buffer)))
      (should (eq (plist-get (elpreload--read-state) :state) 'stale)))))

(ert-deftest elpreload-test-context-mismatch-non-destructive-fallback ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (mod (elpreload-test--write-file
                 (expand-file-name "tmod-ctx.el" src-dir)
                 ";;; -*- lexical-binding: t; -*-\n(defvar tmod-ctx-evaluated nil)\n(setq tmod-ctx-evaluated t)\n(provide 'tmod-ctx)\n"))
           (manifest (elpreload-build--build-manifest-from-paths (list mod))))
      ;; Record a GUI context while test runs under TTY (batch).
      (setq manifest (plist-put manifest :context (list system-type 'gui)))
      (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") manifest)
      (elpreload-build--execute-build)
      (setq tmod-ctx-evaluated nil)
      ;; Boot in TTY must fall back non-destructively without evaluating modules.
      (should-not (elpreload-boot))
      (should-not tmod-ctx-evaluated)
      (should-not elpreload--feature-thunks)
      (should (with-current-buffer elpreload-log-buffer-name
                (save-excursion
                  (goto-char (point-min))
                  (search-forward "Context mismatch" nil t))))
      (should (file-exists-p (elpreload--path "preload.elc")))
      (should-not (file-exists-p (elpreload--path "preload.elc.broken")))
      (should (eq (plist-get (elpreload--read-state) :state) 'valid))
      (should-not elpreload--tracing))))

;;;; 5. Non-ASCII paths, load-history integrity, nosuffix, package retrace, security

(ert-deftest elpreload-test-non-ascii-japanese-paths ()
  (elpreload-test--with-sandbox
    (let* ((jp-dir (expand-file-name "日本語パス/" sandbox))
           (jp-mod (elpreload-test--write-file
                    (expand-file-name "モジュール.el" jp-dir)
                    ";;; -*- lexical-binding: t; -*-\n(defvar tmod-jp-lfn load-file-name)\n(defun tmod-jp-fn () \"日本語\")\n(provide 'tmod-jp)\n"))
           (after-init-time nil))
      (set 'features (delq 'tmod-jp (copy-sequence features)))
      (elpreload-test--make-manifest (list jp-mod) (cons jp-dir load-path))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      ;; Direct load of Japanese path must execute from memory cleanly.
      (let ((before elpreload--short-circuit-count))
        (should (load jp-mod nil t t))
        (should (= elpreload--short-circuit-count (1+ before)))
        (should (string= (tmod-jp-fn) "日本語"))
        (should (string= tmod-jp-lfn jp-mod))))))

(ert-deftest elpreload-test-last-module-load-history-no-leak ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (mod-a (elpreload-test--write-file
                   (expand-file-name "tmod-lh-a.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defun tmod-lh-a-fn () 1)\n(provide 'tmod-lh-a)\n"))
           (mod-b (elpreload-test--write-file
                   (expand-file-name "tmod-lh-b.el" src-dir)
                   ";;; -*- lexical-binding: t; -*-\n(defun tmod-lh-b-fn () 2)\n(provide 'tmod-lh-b)\n"))
           (after-init-time nil))
      (set 'features (delq 'tmod-lh-a (delq 'tmod-lh-b (copy-sequence features))))
      (elpreload-test--make-manifest (list mod-a mod-b))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (should (eq (require 'tmod-lh-a) 'tmod-lh-a))
      (should (eq (require 'tmod-lh-b) 'tmod-lh-b))
      ;; Last module's definitions must belong to mod-b, NOT preload.elc!
      (let* ((sf (symbol-file 'tmod-lh-b-fn 'defun))
             (bundle-norm (elpreload--normalize-path (elpreload--path "preload.elc"))))
        (should (stringp sf))
        (should-not (string= (elpreload--normalize-path sf) bundle-norm))
        (should (string= (elpreload--normalize-path sf)
                         (elpreload--normalize-path mod-b)))))))

(ert-deftest elpreload-test-nosuffix-and-symlink-safety ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (real-f (elpreload-test--write-file
                    (expand-file-name "tmod-sym-real.el" src-dir)
                    ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-sym-real)\n"))
           (link-f (expand-file-name "tmod-sym-link.el" src-dir))
           (noext-f (elpreload-test--write-file
                     (expand-file-name "tmod-sym-real" src-dir)
                     "(setq tmod-noext-loaded t)\n"))
           (after-init-time nil))
      (make-symbolic-link real-f link-f)
      (elpreload-test--make-manifest (list real-f))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      ;; Direct load with nosuffix=t on extensionless file MUST NOT short-circuit!
      (defvar tmod-noext-loaded)
      (setq tmod-noext-loaded nil)
      (let ((before elpreload--short-circuit-count))
        (load noext-f nil t t)
        (should (= elpreload--short-circuit-count before))
        (should tmod-noext-loaded))
      ;; Direct load without nosuffix (suffix search) MUST short-circuit.
      (let ((before elpreload--short-circuit-count))
        (load noext-f nil t nil)
        (should (= elpreload--short-circuit-count (1+ before))))
      ;; Saving via symlink path still triggers after-save-hook stale marking.
      (let ((buffer-file-name link-f))
        (elpreload--on-after-save))
      (should (eq (plist-get (elpreload--read-state) :state) 'stale))
      ;; Reject a symlinked preload.elc on boot even when its target is a
      ;; valid bundle: no load, no quarantine, and a fresh trace instead.
      (let ((bundle (elpreload--path "preload.elc"))
            (other (expand-file-name "other.elc" sandbox)))
        (rename-file bundle other)
        (make-symbolic-link other bundle)
        (elpreload--remove-short-circuit)
        (setq elpreload--feature-thunks nil)
        (should-not (elpreload-boot))
        (should-not elpreload--feature-thunks)
        (should elpreload--tracing)
        (should (file-exists-p other))
        (should-not (file-exists-p (concat bundle ".broken")))))))

(ert-deftest elpreload-test-package-retrace-attempts-and-lock-host ()
  (elpreload-test--with-sandbox
    ;; Package mutation must transition to `retrace' (not stale with old dirs).
    (elpreload--write-state 'valid (list :auto-rebuild-attempts 2))
    (defvar package-alist)
    (let ((package-alist '((foo . nil))))
      (elpreload--on-package-mutation-around
       (lambda () (setq package-alist '((foo . nil) (bar . nil))))))
    (let ((st (elpreload--read-state)))
      (should (eq (plist-get st :state) 'retrace))
      ;; auto-rebuild-attempts must be preserved when not explicitly overridden!
      (should (= (plist-get st :auto-rebuild-attempts) 2)))
    ;; Remote-host lock within timeout must NOT be considered stale by local PID.
    (should-not (elpreload--lock-stale-p
                 '(:pid 99999999 :created-at 990.0 :host "remote-other-host")
                 1000.0 300 'query))
    ;; Remote-host lock past timeout IS stale.
    (should (elpreload--lock-stale-p
             '(:pid 99999999 :created-at 100.0 :host "remote-other-host")
             1000.0 300 'query))
    ;; Clean refuses when an active build.lock exists.
    (should (elpreload-build--acquire-lock))
    (unwind-protect
        (should-error (elpreload-clean) :type 'elpreload-lock-error)
      (elpreload-build--release-lock))))

(ert-deftest elpreload-test-dynamic-docstring-local-var-blocked ()
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (mod (elpreload-test--write-file
                 (expand-file-name "tmod-dyndoc.el" src-dir)
                 ";;; -*- lexical-binding: t; byte-compile-dynamic-docstrings: t; -*-\n(defun tmod-dyndoc-fn ()\n  \"Dynamic docstring override test with 日本語.\"\n  'ok)\n(provide 'tmod-dyndoc)\n"))
           (after-init-time nil))
      (set 'features (delq 'tmod-dyndoc (copy-sequence features)))
      (elpreload-test--make-manifest (list mod))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (should (eq (require 'tmod-dyndoc) 'tmod-dyndoc))
      (should (eq (tmod-dyndoc-fn) 'ok))
      (should (string= (documentation 'tmod-dyndoc-fn)
                       "Dynamic docstring override test with 日本語.")))))

(ert-deftest elpreload-test-symlink-target-updates-dedup-and-dangling ()
  (elpreload-test--with-sandbox
    (let* ((repo-dir (expand-file-name "repo/" sandbox))
           (ued (expand-file-name "ued/" sandbox))
           (mylisps (expand-file-name "mylisps/" ued))
           (real-mod (elpreload-test--write-file
                      (expand-file-name "sym-target.el" repo-dir)
                      ";;; -*- lexical-binding: t; -*-\n(defun tmod-sym-ver () 1)\n(provide 'tmod-sym-target)\n"))
           (link-mod (expand-file-name "sym-link.el" mylisps))
           (real-init (elpreload-test--write-file
                       (expand-file-name "dot-init.el" repo-dir)
                       "(setq init-ver 1)\n"))
           (link-init (expand-file-name "init.el" ued))
           (dangling (expand-file-name "dangling.el" mylisps))
           (user-emacs-directory ued)
           (user-init-file link-init)
           (after-init-time nil))
      (make-directory mylisps t)
      (make-symbolic-link real-mod link-mod)
      (make-symbolic-link real-init link-init)
      (make-symbolic-link (expand-file-name "does-not-exist.el" repo-dir) dangling)
      ;; 1. Dangling symlink safely returns nil / :exists nil.
      (should-not (elpreload-build--file-stat dangling))
      (should-not (plist-get (elpreload--stat-entry dangling) :exists))
      ;; 2. Deduplication when symlink is loaded first (typical mylisps/*.el)
      ;;    followed by real path: :source is the symlink, target edits must rebuild.
      (let ((manifest (elpreload-build--build-manifest-from-paths
                       (list link-mod real-mod))))
        (should (= (length (plist-get manifest :modules)) 1))
        (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") manifest)
        (elpreload-build--execute-build))
      ;; First boot: version 1, and BOTH real-mod & link-mod serve from memory.
      (should (elpreload-boot))
      (let ((before elpreload--short-circuit-count))
        (should (load real-mod nil t t))
        (should (= (tmod-sym-ver) 1))
        (should (load link-mod nil t t))
        (should (= elpreload--short-circuit-count (+ before 2))))
      (elpreload--remove-short-circuit)
      ;; 3. Edit symlink TARGET file -> rebuild MUST detect change and recompile!
      (elpreload-test--write-file
       real-mod
       ";;; -*- lexical-binding: t; -*-\n(defun tmod-sym-ver () 2)\n(provide 'tmod-sym-target)\n")
      (set-file-times real-mod (time-add (current-time) 5))
      (elpreload-build--execute-build)
      (should (elpreload-boot))
      (should (load link-mod nil t t))
      (should (= (tmod-sym-ver) 2))
      (elpreload--remove-short-circuit)
      ;; 4. Edit symlinked init.el TARGET -> config-change auto-retrace MUST fire!
      (elpreload-test--write-file real-init "(setq init-ver 2) ;; updated target\n")
      (set-file-times real-init (time-add (current-time) 10))
      (should-not (elpreload-boot))
      (should elpreload--tracing))))

(ert-deftest elpreload-test-lazy-autoload-lpn-circle-and-unused-branch ()
  "Verify C-level `autoload' interception (with `load-prefer-newer' t),
multi-form `#1=' circular read-label isolation, bare-name `nosuffix=t',
`safe-magic' `.elc' symlinks, re-entrancy guard, and unused conditional branch."
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-auto (elpreload-test--write-file
                    (expand-file-name "tmod-lauto.el" src-dir)
                    ";;; -*- lexical-binding: t; -*-\n(defvar tmod-lauto-seen (bound-and-true-p tmod-lauto-pre))\n(defun tmod-lauto-cmd () tmod-lauto-seen)\n(provide 'tmod-lauto)\n"))
           (f-auto-noext (elpreload-test--write-file
                          (expand-file-name "tmod-lauto" src-dir)
                          "(setq tmod-lauto-bare-noext t)\n"))
           (f-auto-elc (expand-file-name "tmod-lauto.elc" src-dir))
           (f-auto-el-link (expand-file-name "tmod-lauto-link.el" src-dir))
           ;; Source-less .elc containing TWO separate forms both defining `#1='
           ;; (as produced by Emacs bytecomp across independent top-level forms)
           ;; plus order-sensitive push calls to verify `elpreload--rf-done'.
           (f-circ-src (elpreload-test--write-file
                        (expand-file-name "tmod-lcirc-tmp.el" src-dir)
                        ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-lcirc-tmp)\n"))
           (f-circ-elc (expand-file-name "tmod-lcirc.elc" src-dir))
           ;; Self-reloading module to verify `elpreload--in-progress' guard.
           (f-reent (elpreload-test--write-file
                     (expand-file-name "tmod-lreent.el" src-dir)
                     ";;; -*- lexical-binding: t; -*-\n(defvar tmod-lreent-runs 0)\n(setq tmod-lreent-runs (1+ tmod-lreent-runs))\n(when (= tmod-lreent-runs 1)\n  (load load-file-name nil t t))\n(provide 'tmod-lreent)\n"))
           (f-unused (elpreload-test--write-file
                      (expand-file-name "tmod-lunused.el" src-dir)
                      ";;; -*- lexical-binding: t; -*-\n(defvar tmod-lunused-ran t)\n(provide 'tmod-lunused)\n"))
           (after-init-time nil)
           (load-prefer-newer t)
           (load-path (cons src-dir load-path)))
      (set 'features (delq 'tmod-lauto
                           (delq 'tmod-lcirc
                                 (delq 'tmod-lreent
                                       (delq 'tmod-lunused (copy-sequence features))))))
      (defvar tmod-lauto-pre)
      (defvar tmod-lauto-bare-noext)
      (defvar tmod-lunused-ran)
      (defvar tmod-lcirc-order)
      (defvar tmod-lcirc-1)
      (defvar tmod-lcirc-2)
      (defvar tmod-lreent-runs)
      (setq tmod-lauto-pre nil
            tmod-lauto-bare-noext nil
            tmod-lunused-ran nil
            tmod-lcirc-order nil
            tmod-lreent-runs 0)
      ;; Create valid .elc header then emit two independent `#1=' top-level forms.
      (let ((byte-compile-dynamic-docstrings nil)
            (byte-compile-warnings nil)
            (inhibit-message t))
        (byte-compile-file f-circ-src))
      (let ((hdr (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally (concat f-circ-src "c"))
                   (goto-char (point-min))
                   (while (looking-at "^;") (forward-line 1))
                   (buffer-substring-no-properties (point-min) (point))))
            (coding-system-for-write 'no-conversion))
        (with-temp-file f-circ-elc
          (set-buffer-multibyte nil)
          (insert hdr)
          (insert "(defvar tmod-lcirc-order nil)\n")
          (insert "(defvar tmod-lcirc-1 '#1=(10 20 . #1#))\n")
          (insert "(push 'first tmod-lcirc-order)\n")
          (insert "(defvar tmod-lcirc-2 '#1=(p q . #1#))\n")
          (insert "(push 'second tmod-lcirc-order)\n")
          (insert "(provide 'tmod-lcirc)\n")))
      (delete-file f-circ-src)
      (delete-file (concat f-circ-src "c"))
      ;; Create symlink to .el source so `.elc'-only handler leaves `file-truename' clean.
      (make-symbolic-link f-auto f-auto-el-link)
      ;; Build manifest (f-circ-elc has explicit :features '(tmod-lcirc)).
      (let ((m (elpreload-build--build-manifest-from-paths
                (list f-auto f-circ-elc f-reent f-unused)
                (list (list f-circ-elc '(provide . tmod-lcirc)))
                load-path)))
        (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") m)
        (elpreload-build--execute-build))
      (should (elpreload-boot))
      ;; 1. Unused conditional module must NOT execute unless requested.
      (should-not tmod-lunused-ran)
      ;; 2. `.elc'-only handler never prepends magic `/:' on `file-truename' of .el symlink.
      (should-not (string-prefix-p "/:" (file-truename f-auto-el-link)))
      ;; 3. `load-prefer-newer' direction: .el is NOT newer than bundled .elc.
      (should-not (file-newer-than-file-p f-auto f-auto-elc))
      (should (file-newer-than-file-p f-auto-elc f-auto))
      ;; 4. Bare library name with `nosuffix=t' MUST NOT short-circuit to .el/.elc.
      (let ((before elpreload--short-circuit-count))
        (load (file-name-nondirectory f-auto-noext) nil t t)
        (should (= elpreload--short-circuit-count before))
        (should tmod-lauto-bare-noext))
      ;; 5. Set variable AFTER elpreload-boot, then trigger C autoload!
      (setq tmod-lauto-pre 'after-boot-value)
      (autoload 'tmod-lauto-cmd "tmod-lauto")
      (let ((before elpreload--short-circuit-count))
        (should (eq (tmod-lauto-cmd) 'after-boot-value))
        (should (= elpreload--short-circuit-count (1+ before))))
      ;; 6. Multi-form duplicate `#1=' module uses isolated `(elpreload--rf ...)'
      ;;    splitting and loads in exact order without label collision.
      (should (string-match-p "(elpreload--rf "
                              (elpreload-build--read-unibyte (elpreload--path "preload.elc"))))
      (should (eq (require 'tmod-lcirc) 'tmod-lcirc))
      (should (equal tmod-lcirc-order '(second first)))
      (should (equal (list (car tmod-lcirc-1) (caddr tmod-lcirc-1)
                           (car tmod-lcirc-2) (caddr tmod-lcirc-2))
                     '(10 10 p p)))
      ;; 7. Bounded re-entrant self-load completes cleanly in memory.
      (let ((before elpreload--short-circuit-count))
        (should (eq (require 'tmod-lreent) 'tmod-lreent))
        (should (= tmod-lreent-runs 2))
        (should (= elpreload--short-circuit-count (+ before 2))))
      ;; 8. Cleanup removes file-name-handler-alist entry and frees thunk tables.
      (let ((before-handlers (length file-name-handler-alist)))
        (elpreload--remove-short-circuit)
        (should (= (length file-name-handler-alist) (1- before-handlers)))
        (should-not elpreload--feature-thunks)
        (should-not elpreload--path-thunks)
        (should-not tmod-lunused-ran)))))

(ert-deftest elpreload-test-mutual-require-and-handler-fallback ()
  "Verify mutual `require' (`skk-vars' <-> `skk' pattern) runs in memory and
`elpreload--autoload-file-handler' fallback on `.elc' never triggers fdopen(-1) EINVAL."
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-vars (elpreload-test--write-file
                    (expand-file-name "tmod-mvars.el" src-dir)
                    ";;; -*- lexical-binding: nil; -*-\n(require 'tmod-mcore)\n(defvar tmod-mvars-rules '(a b))\n(provide 'tmod-mvars)\n"))
           (f-core (elpreload-test--write-file
                    (expand-file-name "tmod-mcore.el" src-dir)
                    ";;; -*- lexical-binding: nil; -*-\n(provide 'tmod-mcore)\n(require 'tmod-mvars)\n(defvar tmod-mcore-seen tmod-mvars-rules)\n"))
           (f-vars-c (concat f-vars "c"))
           (f-core-c (concat f-core "c"))
           (after-init-time nil)
           (load-prefer-newer t)
           (load-path (cons src-dir load-path))
           (orig-features (copy-sequence features)))
      (unwind-protect
          (progn
            (let ((byte-compile-dynamic-docstrings nil)
                  (byte-compile-warnings nil)
                  (inhibit-message t))
              (should (byte-compile-file f-vars))
              (should (byte-compile-file f-core)))
            (let ((m (elpreload-build--build-manifest-from-paths
                      (list f-vars-c f-core-c)
                      (list (list f-vars-c '(provide . tmod-mvars))
                            (list f-core-c '(provide . tmod-mcore)))
                      load-path)))
              (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") m)
              (elpreload-build--execute-build))
            ;; Reset global `features' and vars that `byte-compile-file' evaluated.
            (set 'features (delq 'tmod-mvars (delq 'tmod-mcore (copy-sequence orig-features))))
            (makunbound 'tmod-mvars-rules)
            (makunbound 'tmod-mcore-seen)
            (should (elpreload-boot))
            ;; 1. Mutual cycle triggered by `(load "tmod-mvars")' completes in memory.
            (let ((before elpreload--short-circuit-count))
              (should (load "tmod-mvars" nil t))
              (should (featurep 'tmod-mvars))
              (should (featurep 'tmod-mcore))
              (should (equal (symbol-value 'tmod-mvars-rules) '(a b)))
              (should (equal (symbol-value 'tmod-mcore-seen) '(a b)))
              ;; Outer mvars + mcore + inner mvars = 3 in-memory thunk executions.
              (should (= elpreload--short-circuit-count (+ before 3))))
            ;; 2. Direct C `load' fallback when recursion depth limit is reached must
            ;;    decline thunk re-entry and open the real `.elc' cleanly (no EINVAL).
            (let ((elpreload--in-progress
                   (make-list elpreload-max-recursive-thunk-depth f-vars-c))
                  (c-load (advice--cd*r (symbol-function 'load)))
                  (rec (gethash 'tmod-mvars elpreload--feature-thunks))
                  (before elpreload--short-circuit-count))
              (should-not (elpreload--exec-thunk rec))
              (should (funcall c-load f-vars-c nil t t))
              (should (= elpreload--short-circuit-count before)))
            (elpreload--remove-short-circuit))
        (set 'features orig-features)))))

(ert-deftest elpreload-test-double-boot-empty-mod-and-memory-release ()
  "Verify double `elpreload-boot' does not leak handlers, empty modules clear
`elpreload--reg-current', and `elpreload-watch-after-save' nil releases memory."
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           (f-empty (elpreload-test--write-file
                     (expand-file-name "tmod-empty.el" src-dir)
                     ";;; -*- lexical-binding: t; -*-\n;; comments only, zero forms\n"))
           (f-ok (elpreload-test--write-file
                  (expand-file-name "tmod-after-empty.el" src-dir)
                  ";;; -*- lexical-binding: t; -*-\n(defun tmod-after-empty-fn () 'ok)\n(provide 'tmod-after-empty)\n"))
           (after-init-time nil)
           (load-path (cons src-dir load-path)))
      (set 'features (delq 'tmod-after-empty (copy-sequence features)))
      ;; Place `f-empty' LAST so a leaked `elpreload--reg-current' is not overwritten.
      (elpreload-test--make-manifest (list f-ok f-empty) load-path)
      (elpreload-build--execute-build)
      (let ((base-handlers (length file-name-handler-alist)))
        ;; 1. Calling `elpreload-boot' twice must NOT leak a handler entry.
        (should (elpreload-boot))
        (should (= (length file-name-handler-alist) (1+ base-handlers)))
        (should-not elpreload--reg-current)
        (should (elpreload-boot))
        (should (= (length file-name-handler-alist) (1+ base-handlers)))
        (should-not elpreload--reg-current)
        ;; 2. Empty module and subsequent module both work cleanly.
        (should (load f-empty nil t t))
        (should (eq (require 'tmod-after-empty) 'tmod-after-empty))
        (should (eq (tmod-after-empty-fn) 'ok))
        ;; 3. Cleanup with watch-after-save=t preserves loaded-files; nil releases it.
        (let ((elpreload-watch-after-save t))
          (elpreload--remove-short-circuit)
          (should (= (length file-name-handler-alist) base-handlers))
          (should (hash-table-p elpreload--loaded-files)))
        (let ((elpreload-watch-after-save nil))
          (should (elpreload-boot))
          (elpreload--remove-short-circuit)
          (should (= (length file-name-handler-alist) base-handlers))
          (should-not elpreload--loaded-files))))))

(ert-deftest elpreload-test-lexical-binding-detection-and-emit-optimizations ()
  "Verify `.el' / `.elc' lexical detection, conditional `load-file-name'
emission, single-`#1=' non-split optimization, and truename caching."
  (elpreload-test--with-sandbox
    (let* ((src-dir (expand-file-name "src/" sandbox))
           ;; File using 2nd-line `-*- lexical-binding: t -*-' (shebang on line 1).
           (f-lex2 (elpreload-test--write-file
                    (expand-file-name "tmod-lex2.el" src-dir)
                    "#!/usr/bin/env emacs --script\n;; -*- lexical-binding: t -*-\n(defun tmod-lex2-fn (x) (lambda (y) (+ x y)))\n(provide 'tmod-lex2)\n"))
           ;; Explicit `lexical-binding: nil'.
           (f-lex-nil (elpreload-test--write-file
                       (expand-file-name "tmod-lex-nil.el" src-dir)
                       ";;; -*- lexical-binding: nil; -*-\n(provide 'tmod-lex-nil)\n"))
           ;; Source-less .elc with lexical-binding: t header comment and single `#1='.
           (f-scirc-src (elpreload-test--write-file
                         (expand-file-name "tmod-scirc-tmp.el" src-dir)
                         ";;; -*- lexical-binding: t; -*-\n(provide 'tmod-scirc-tmp)\n"))
           (f-scirc-elc (expand-file-name "tmod-scirc.elc" src-dir))
           ;; Plain module without `#$' token (must omit `setq load-file-name').
           (f-plain (elpreload-test--write-file
                     (expand-file-name "tmod-plain.el" src-dir)
                     ";;; -*- lexical-binding: t; -*-\n(defun tmod-plain-fn () 7)\n(provide 'tmod-plain)\n"))
           (after-init-time nil)
           (load-path (cons src-dir load-path)))
      (set 'features (delq 'tmod-lex2 (delq 'tmod-scirc (delq 'tmod-plain (copy-sequence features)))))
      (let ((byte-compile-dynamic-docstrings nil)
            (byte-compile-warnings nil)
            (inhibit-message t))
        (byte-compile-file f-scirc-src))
      (let ((hdr (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally (concat f-scirc-src "c"))
                   (goto-char (point-min))
                   (while (looking-at "^;") (forward-line 1))
                   (buffer-substring-no-properties (point-min) (point))))
            (coding-system-for-write 'no-conversion))
        (with-temp-file f-scirc-elc
          (set-buffer-multibyte nil)
          (insert hdr)
          (insert ";;; -*- lexical-binding: t -*-\n")
          (insert "(defvar tmod-scirc-val '#1=(42 . #1#))\n")
          (insert "(provide 'tmod-scirc)\n")))
      (delete-file f-scirc-src)
      (delete-file (concat f-scirc-src "c"))
      ;; 1. Verify lexical-binding detection across line-2 `.el', `nil', and `.elc' header.
      (should (elpreload-build--detect-lexical-binding f-lex2))
      (should-not (elpreload-build--detect-lexical-binding f-lex-nil))
      (should (elpreload-build--detect-lexical-binding f-scirc-elc))
      ;; 2. Verify truename cache hits and memoizes.
      (let ((cache (make-hash-table :test #'equal)))
        (let ((r1 (elpreload-build--cached-truename f-plain cache)))
          (should (string= (gethash f-plain cache) r1))
          (should (string= (elpreload-build--cached-truename f-plain cache) r1))))
      ;; 3. Build bundle and verify emit optimizations.
      (let ((m (elpreload-build--build-manifest-from-paths
                (list f-lex2 f-scirc-elc f-plain)
                (list (list f-scirc-elc '(provide . tmod-scirc)))
                load-path)))
        (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") m)
        (elpreload-build--execute-build))
      (let ((bundle-raw (elpreload-build--read-unibyte (elpreload--path "preload.elc"))))
        ;; Single-`#1=' module must NOT trigger `(elpreload--rf ...)' splitting.
        (should-not (string-match-p "(elpreload--rf " bundle-raw))
        ;; Modules without `#$' must NOT emit `(setq load-file-name ...)'.
        (should-not (string-match-p "(setq load-file-name " bundle-raw)))
      ;; 4. Boot and verify all 3 modules execute accurately.
      (should (elpreload-boot))
      (should (eq (require 'tmod-lex2) 'tmod-lex2))
      (should (= (funcall (tmod-lex2-fn 30) 12) 42))
      (should (eq (require 'tmod-scirc) 'tmod-scirc))
      (should (eq (symbol-value 'tmod-scirc-val) (cdr (symbol-value 'tmod-scirc-val))))
      (should (= (car (symbol-value 'tmod-scirc-val)) 42))
      (should (eq (require 'tmod-plain) 'tmod-plain))
      (should (= (tmod-plain-fn) 7)))))

(ert-deftest elpreload-test-status-and-read-sexp-safety ()
  "Verify `elpreload-status' reporting and `elpreload--read-sexp-file' guards."
  (elpreload-test--with-sandbox
    (let ((s1 (elpreload-status)))
      (should (string-match-p "state=missing" s1))
      (should (string-match-p "file=absent" s1)))
    (let* ((good (elpreload-test--write-file
                  (expand-file-name "good.eld" sandbox)
                  "(:ok t)\n"))
           (bad (elpreload-test--write-file
                 (expand-file-name "bad.eld" sandbox)
                 "(:broken (\n"))
           (link (expand-file-name "link.eld" sandbox)))
      (make-symbolic-link good link)
      (should (equal (elpreload--read-sexp-file good) '(:ok t)))
      (should-not (elpreload--read-sexp-file bad))
      (should-not (elpreload--read-sexp-file link)))))

;;;; Functions that no other test reached (found by whole-file mutation)

(ert-deftest elpreload-test-basename-stem ()
  "The stem drops the directory and the Lisp suffix; Windows ignores case."
  (should (equal (elpreload-build--basename-stem "/a/b/Foo-Bar.el") "Foo-Bar"))
  (should (equal (elpreload-build--basename-stem "/a/b/baz.elc") "baz"))
  (should (equal (elpreload-build--basename-stem "/a/b/qux.el.gz") "qux"))
  (should (equal (elpreload-build--basename-stem "plain") "plain"))
  (should-not (elpreload-build--basename-stem nil))
  (should-not (elpreload-build--basename-stem 'symbol))
  (should-not (elpreload-build--basename-stem "/a/b/.el"))
  (let ((system-type 'windows-nt))
    (should (equal (elpreload-build--basename-stem "/a/Foo.el") "foo")))
  (let ((system-type 'gnu/linux))
    (should (equal (elpreload-build--basename-stem "/a/Foo.el") "Foo"))))

(ert-deftest elpreload-test-excluded-by-feature-p ()
  "A feature is excluded when it is among the first entries of the option."
  (let ((elpreload-exclude-features '(alpha beta gamma))
        (elpreload-max-exclude-entries 10))
    (should (elpreload-build--excluded-by-feature-p '(zeta beta)))
    (should-not (elpreload-build--excluded-by-feature-p '(zeta eta)))
    (should-not (elpreload-build--excluded-by-feature-p nil))
    ;; Only the first entries count: a long list cannot slow the build.
    (let ((elpreload-max-exclude-entries 2))
      (should (elpreload-build--excluded-by-feature-p '(beta)))
      (should-not (elpreload-build--excluded-by-feature-p '(gamma)))))
  (let ((elpreload-exclude-features nil))
    (should-not (elpreload-build--excluded-by-feature-p '(alpha)))))

(ert-deftest elpreload-test-cleanup-orphan-temps ()
  "Only regular, old, temporary files are removed; a bad timeout uses 300 s."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "cache/" sandbox))
           (outside (expand-file-name "outside.txt" sandbox))
           (now (float-time))
           (make (lambda (name age)
                   (let ((file (expand-file-name name dir)))
                     (with-temp-file file (insert "x"))
                     (set-file-times file (seconds-to-time (- now age)))
                     file)))
           (elpreload-build-timeout-seconds 60))
      (make-directory dir t)
      (with-temp-file outside (insert "x"))
      (set-file-times outside (seconds-to-time (- now 1000)))
      (let ((old (funcall make "a.tmp.123" 1000))
            (just-old (funcall make "b.tmp.1" 90))
            (just-new (funcall make "c.tmp.2" 30))
            (other (funcall make "d.txt" 1000))
            (no-digits (funcall make "e.tmp.x" 1000))
            (link (expand-file-name "f.tmp.3" dir))
            (subdir (expand-file-name "g.tmp.4" dir)))
        (make-symbolic-link outside link)
        (make-directory subdir)
        (set-file-times subdir (seconds-to-time (- now 1000)))
        (elpreload-build--cleanup-orphan-temps dir)
        (should-not (file-exists-p old))
        (should-not (file-exists-p just-old))
        (should (file-exists-p just-new))
        (should (file-exists-p other))
        (should (file-exists-p no-digits))
        (should (file-symlink-p link))
        (should (file-exists-p outside))
        (should (file-directory-p subdir))
        ;; An invalid timeout falls back to 300 seconds.
        (let ((elpreload-build-timeout-seconds nil)
              (young (funcall make "h.tmp.5" 200))
              (barely (funcall make "j.tmp.7" 300.5))
              (aged (funcall make "i.tmp.6" 400)))
          (elpreload-build--cleanup-orphan-temps dir)
          (should (file-exists-p young))
          (should-not (file-exists-p barely))
          (should-not (file-exists-p aged))))
      ;; A missing directory is not an error.
      (should-not (elpreload-build--cleanup-orphan-temps
                   (expand-file-name "absent/" sandbox))))))

(ert-deftest elpreload-test-schedule-idle-check ()
  "The idle check replaces the timer, waits the validated delay, and marks."
  (elpreload-test--with-sandbox
    (let (scheduled marked logged)
      (cl-letf (((symbol-function 'run-with-idle-timer)
                 (lambda (delay repeat function)
                   (setq scheduled (list delay repeat function))
                   'fake-timer))
                ((symbol-function 'elpreload-build--manifest-sources-stale-p)
                 (lambda () 'stale))
                ((symbol-function 'elpreload-build--mark-stale)
                 (lambda (reason) (push reason marked)))
                ((symbol-function 'elpreload--log)
                 (lambda (&rest args) (push (apply #'format args) logged))))
        (let ((old (run-with-timer 1000 nil #'ignore))
              (elpreload-idle-check-delay 7))
          (setq elpreload--idle-timer old)
          (elpreload-build--schedule-idle-check)
          (should-not (memq old timer-list))
          (should (eq elpreload--idle-timer 'fake-timer))
          (should (equal (seq-take scheduled 2) '(7 nil)))
          ;; Running the scheduled function marks the state and frees the slot.
          (funcall (nth 2 scheduled))
          (should (equal marked '("idle-strict")))
          (should-not elpreload--idle-timer)
          ;; Fresh sources are left alone.
          (setq marked nil)
          (cl-letf (((symbol-function 'elpreload-build--manifest-sources-stale-p)
                     (lambda () 'fresh)))
            (funcall (nth 2 scheduled)))
          (should-not marked)
          ;; An error is logged, not signaled.
          (cl-letf (((symbol-function 'elpreload-build--manifest-sources-stale-p)
                     (lambda () (error "boom"))))
            (funcall (nth 2 scheduled)))
          (should-not marked)
          (should (string-match-p "Idle freshness check error" (car logged))))
        ;; An invalid delay falls back to 10 seconds.
        (let ((elpreload-idle-check-delay nil))
          (elpreload-build--schedule-idle-check)
          (should (equal (seq-take scheduled 2) '(10 nil))))))))

(ert-deftest elpreload-test-kill-process-safely ()
  "A live process is stopped; nil and a finished process are accepted."
  (skip-unless (executable-find "sleep"))
  (should-not (elpreload-build--kill-process-safely nil))
  (let ((proc (make-process :name "elpreload-test-sleep" :noquery t
                            :command (list (executable-find "sleep") "30"))))
    (should (process-live-p proc))
    (elpreload-build--kill-process-safely proc)
    (let ((deadline (+ (float-time) 5)))
      (while (and (process-live-p proc) (< (float-time) deadline))
        (accept-process-output proc 0.1)))
    (should-not (process-live-p proc))
    (should-not (elpreload-build--kill-process-safely proc)))
  ;; A process that ignores the interrupt is killed as well.
  (let ((proc (make-process
               :name "elpreload-test-stubborn" :noquery t
               :command (list "sh" "-c" "trap '' INT; sleep 30"))))
    (sleep-for 0.3)
    (elpreload-build--kill-process-safely proc)
    (let ((deadline (+ (float-time) 5)))
      (while (and (process-live-p proc) (< (float-time) deadline))
        (accept-process-output proc 0.1)))
    (should-not (process-live-p proc))))

(ert-deftest elpreload-test-install-package-hooks-once ()
  "Package-manager advice is installed lazily, once, and only if enabled."
  (let ((calls nil)
        (elpreload--package-hooks-installed nil))
    (cl-letf (((symbol-function 'eval-after-load)
               (lambda (feature function) (push (cons feature function) calls))))
      (let ((elpreload-hook-package-managers nil))
        (elpreload--install-package-hooks)
        (should-not calls)
        (should-not elpreload--package-hooks-installed))
      (let ((elpreload-hook-package-managers t))
        (elpreload--install-package-hooks)
        (should elpreload--package-hooks-installed)
        (should (equal (reverse calls)
                       '((package . elpreload--attach-package-advice)
                         (el-get . elpreload--attach-el-get-advice))))
        (elpreload--install-package-hooks)
        (should (= (length calls) 2))))))

(ert-deftest elpreload-test-attach-package-manager-advice ()
  "Only the mutation commands that exist get the retrace advice."
  (let ((package-names '(package-install package-upgrade package-delete
                                         package-vc-install))
        (el-get-names '(el-get-install el-get-update el-get-remove))
        (saved nil))
    (dolist (name (append package-names el-get-names))
      (push (cons name (symbol-function name)) saved))
    (unwind-protect
        (progn
          (dolist (name (append package-names el-get-names))
            (fset name #'ignore))
          (fset 'package-vc-install nil)
          (fset 'el-get-update nil)
          (elpreload--attach-package-advice)
          (elpreload--attach-el-get-advice)
          (dolist (name '(package-install package-upgrade package-delete))
            (should (advice-member-p #'elpreload--on-package-mutation-around
                                     name)))
          (should-not (advice-member-p #'elpreload--on-package-mutation-around
                                       'package-vc-install))
          (dolist (name '(el-get-install el-get-remove))
            (should (advice-member-p #'elpreload--on-el-get-mutation name)))
          (should-not (advice-member-p #'elpreload--on-el-get-mutation
                                       'el-get-update)))
      (dolist (name (append package-names el-get-names))
        (advice-remove name #'elpreload--on-package-mutation-around)
        (advice-remove name #'elpreload--on-el-get-mutation))
      (dolist (entry saved)
        (fset (car entry) (cdr entry))))))

(ert-deftest elpreload-test-autoloaded-commands-and-defaults ()
  "Without the build library, only the commands are interactive."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (names '(elpreload-rebuild elpreload-clean
                  elpreload-diag-inspect-bundle elpreload-diag-capture-snapshot
                  elpreload-diag-write-snapshot elpreload-diag-compare-files
                  elpreload-diag-runtime-bench
                  elpreload-build--finish-trace
                  elpreload-build--remove-trace-hooks
                  elpreload-build--schedule-idle-check
                  elpreload-build--mark-stale
                  elpreload-build--schedule-debounced-rebuild
                  elpreload-diag-enable-startup-profiler))
         (code (format "(progn (require 'elpreload)
                  (princ (format \"%%S\" (mapcar (lambda (name) (and (commandp name) t))
                                              '%S))))" names))
         (out (with-temp-buffer
                (call-process emacs-bin nil t nil
                              "-Q" "--batch" "-L" lib-dir "--eval" code)
                (buffer-string))))
    (should (equal out "(t t t t t t t nil nil nil nil nil nil)")))
  ;; The size limit of one bundled file is 10 MiB by default.
  (should (= (eval (car (get 'elpreload-max-file-bytes 'standard-value)) t)
             10485760)))

;;;; 11. Runtime registry, lookup, execution and rename (whole-file mutation survivors)

(ert-deftest elpreload-test-rename-with-retry ()
  "A locked destination is retried `elpreload-rename-retry-count' more times."
  (elpreload-test--with-sandbox
    (let* ((src (elpreload-test--write-file
                 (expand-file-name "ren/src.txt" sandbox) "new"))
           (dst (expand-file-name "ren/dst.txt" sandbox))
           (elpreload-rename-retry-count 2)
           (elpreload-rename-retry-interval 0.25)
           (real-rename (symbol-function 'rename-file))
           (calls 0) (sleeps nil))
      (elpreload-test--write-file dst "old")
      (cl-letf (((symbol-function 'sleep-for)
                 (lambda (sec &rest _) (push sec sleeps))))
        ;; Succeeds on the first try: no sleep, destination replaced.
        (elpreload--rename-with-retry src dst)
        (should (equal (with-temp-buffer (insert-file-contents dst)
                                         (buffer-string))
                       "new"))
        (should-not (file-exists-p src))
        (should-not sleeps)
        ;; Fails twice, then succeeds: three tries, two sleeps.
        (elpreload-test--write-file src "again")
        (cl-letf (((symbol-function 'rename-file)
                   (lambda (&rest args)
                     (setq calls (1+ calls))
                     (if (< calls 3)
                         (signal 'file-error '("locked" "dst"))
                       (apply real-rename args)))))
          (elpreload--rename-with-retry src dst))
        (should (= calls 3))
        (should (equal sleeps '(0.25 0.25)))
        (should (equal (with-temp-buffer (insert-file-contents dst)
                                         (buffer-string))
                       "again"))
        ;; Always fails: count + 1 tries, count sleeps, the last error is
        ;; signaled and the source file is removed.
        (setq calls 0 sleeps nil)
        (elpreload-test--write-file src "stuck")
        (cl-letf (((symbol-function 'rename-file)
                   (lambda (&rest _)
                     (setq calls (1+ calls))
                     (signal 'file-error (list "locked" (number-to-string calls))))))
          (let ((err (should-error (elpreload--rename-with-retry src dst)
                                   :type 'file-error)))
            (should (equal err '(file-error "locked" "3")))))
        (should (= calls 3))
        (should (equal sleeps '(0.25 0.25)))
        (should-not (file-exists-p src))
        ;; A missing source still signals the rename error.
        (setq calls 0)
        (cl-letf (((symbol-function 'rename-file)
                   (lambda (&rest _)
                     (setq calls (1+ calls))
                     (signal 'file-error '("nope")))))
          (should-error (elpreload--rename-with-retry src dst) :type 'file-error))
        (should (= calls 3))))))

(ert-deftest elpreload-test-init-registry-resets-state ()
  "Initializing the registry creates empty tables and clears stale state."
  (elpreload-test--with-sandbox
    (setq elpreload--handler-regexp "stale"
          elpreload--reg-current (vector "a" "b" nil nil nil)
          elpreload--in-progress '("x"))
    (elpreload--init-registry "hash-1" 7)
    (should (equal elpreload--bundle-manifest-hash "hash-1"))
    (should (= elpreload--bundle-file-count 7))
    (should-not elpreload--handler-regexp)
    (should-not elpreload--reg-current)
    (should-not elpreload--in-progress)
    (should (eq (hash-table-test elpreload--feature-thunks) 'eq))
    (dolist (table (list elpreload--loaded-files elpreload--path-thunks
                         elpreload--sans-thunks elpreload--basename-thunks))
      (should (eq (hash-table-test table) 'equal)))
    (dolist (table (list elpreload--loaded-files elpreload--feature-thunks
                         elpreload--path-thunks elpreload--sans-thunks
                         elpreload--basename-thunks))
      (should (= (hash-table-count table) 0)))))

(ert-deftest elpreload-test-reg-fills-tables-first-wins ()
  "Registration fills every table, keeps the first record and skips bad keys."
  (elpreload-test--with-sandbox
    (elpreload--init-registry "h" 2)
    (let* ((rec1 (elpreload--reg "/l/a.el" "/t/a.el" '("/l/a.el" "/l/a.elc")
                                 '("/l/a") "a" '(fa fb "str" 3) t '(f1)))
           (rec2 (elpreload--reg "/l/b.el" "/t/b.el" '("/l/a.el" "/l/b.el")
                                 '("/l/a" "/l/b") "a" '(fa fc) nil '(f2))))
      (should (equal (append rec1 nil) '("/l/a.el" "/t/a.el" t (f1) nil)))
      (should (equal (append rec2 nil) '("/l/b.el" "/t/b.el" nil (f2) nil)))
      (should-not elpreload--reg-current)
      (dolist (k '("/l/a.el" "/l/a.elc" "/l/b.el"))
        (should (eq (gethash k elpreload--loaded-files) t)))
      (should (eq (gethash "/l/a.el" elpreload--path-thunks) rec1))
      (should (eq (gethash "/l/a.elc" elpreload--path-thunks) rec1))
      (should (eq (gethash "/l/b.el" elpreload--path-thunks) rec2))
      (should (eq (gethash "/l/a" elpreload--sans-thunks) rec1))
      (should (eq (gethash "/l/b" elpreload--sans-thunks) rec2))
      (should (eq (gethash "a" elpreload--basename-thunks) rec1))
      (should (= (hash-table-count elpreload--basename-thunks) 1))
      (should (eq (gethash 'fa elpreload--feature-thunks) rec1))
      (should (eq (gethash 'fb elpreload--feature-thunks) rec1))
      (should (eq (gethash 'fc elpreload--feature-thunks) rec2))
      ;; Strings and numbers are not features; nil is a symbol.
      (should (= (hash-table-count elpreload--feature-thunks) 3)))
    ;; A non-string basename registers nothing.
    (elpreload--reg "/l/c.el" "/t/c.el" nil nil nil nil nil '(f3))
    (should (= (hash-table-count elpreload--basename-thunks) 1))))

(ert-deftest elpreload-test-reg-without-tables-and-current-record ()
  "Registration tolerates missing tables and tracks the split record."
  (elpreload-test--with-sandbox
    (setq elpreload--loaded-files nil elpreload--path-thunks nil
          elpreload--sans-thunks nil elpreload--basename-thunks nil
          elpreload--feature-thunks nil)
    ;; Every table is nil: nothing is stored and no error is raised.
    (let ((rec (elpreload--reg "/l/a.el" "/t/a.el" '("/l/a.el") '("/l/a")
                               "a" '(fa) nil nil)))
      (should (vectorp rec))
      ;; A record without forms stays open for `elpreload--rf'.
      (should (eq elpreload--reg-current rec))
      (elpreload--rf '(one))
      (elpreload--rf '(two))
      (elpreload--rf-done)
      (should (equal (aref rec 3) '((one) (two))))
      (should-not elpreload--reg-current))
    ;; EMPTY-P closes a module without forms; forms also close it.
    (elpreload--reg "/l/b.el" "/t/b.el" nil nil nil nil nil nil t)
    (should-not elpreload--reg-current)
    (elpreload--reg "/l/c.el" "/t/c.el" nil nil nil nil nil '(f))
    (should-not elpreload--reg-current)
    ;; With no open record, `elpreload--rf' and `elpreload--rf-done' are no-ops.
    (elpreload--rf '(ignored))
    (elpreload--rf-done)
    (should-not elpreload--reg-current)))

(ert-deftest elpreload-test-lookup-thunk-routes ()
  "Lookup by path, path without suffix and bare library name."
  (elpreload-test-with-registry
   ((path-rec (elpreload--reg "/lk/p.el" "/lk/p.el" '("/lk/p.el") nil nil nil nil nil t))
    (sans-rec (elpreload--reg "/lk/s.el" "/lk/s.el" nil '("/lk/s") nil nil nil nil t))
    (base-rec (elpreload--reg "/lk/b.el" "/lk/b.el" nil nil "bare" nil nil nil t))
    (empty-rec (elpreload--reg "/lk/e.el" "/lk/e.el" nil nil "" nil nil nil t)))
   ;; 1. Exact path.
   (should (eq (elpreload--lookup-thunk "/lk/p.el") path-rec))
   (should-not (elpreload--lookup-thunk "/lk/p.elc" t))
   ;; 2. Path whose suffix is searched: only the stripped key is registered.
   (should (eq (elpreload--lookup-thunk "/lk/s.el") sans-rec))
   (should (eq (elpreload--lookup-thunk "/lk/s") sans-rec))
   (should-not (elpreload--lookup-thunk "/lk/s" t))
   ;; 3. Bare names: with or without suffix, never with a directory part.
   (should (eq (elpreload--lookup-thunk "bare") base-rec))
   (should (eq (elpreload--lookup-thunk "bare.el") base-rec))
   (should (eq (elpreload--lookup-thunk "bare.elc" t) base-rec))
   (should-not (elpreload--lookup-thunk "bare" t))
   (should-not (elpreload--lookup-thunk "sub/bare"))
   (should-not (elpreload--lookup-thunk "sub\\bare"))
   ;; Case: folded only on Windows.
   (should-not (elpreload--lookup-thunk "BARE"))
   (cl-letf (((symbol-value 'system-type) 'windows-nt))
     (should (eq (elpreload--lookup-thunk "BARE") base-rec))
     (should (eq (elpreload--lookup-thunk "Bare.EL") base-rec)))
   ;; Empty and non-string arguments never match, even a registered "".
   (should-not (elpreload--lookup-thunk ""))
   (should-not (elpreload--lookup-thunk nil))
   (should-not (elpreload--lookup-thunk 5))
   (should (eq empty-rec (gethash "" elpreload--basename-thunks)))
   ;; Missing tables are tolerated.
   (setq elpreload--path-thunks nil elpreload--sans-thunks nil
         elpreload--basename-thunks nil)
   (should-not (elpreload--lookup-thunk "/lk/p.el"))
   (should-not (elpreload--lookup-thunk "bare"))))

(ert-deftest elpreload-test-exec-thunk-environment ()
  "A thunk runs its forms with `load' variables and records the result."
  (elpreload-test--with-sandbox
    (let* ((seen nil)
           (rec (vector "/ex/a.el" "/ex/true-a.el" t
                        (list '(setq elpreload-test--seen
                                     (list load-file-name load-true-file-name
                                           load-in-progress
                                           (let ((f (let ((v 1)) (lambda () v))))
                                             (condition-case nil (funcall f)
                                               (void-variable 'dynamic)))
                                           (car current-load-list))))
                        nil))
           (history-before load-history)
           (before elpreload--short-circuit-count)
           (loaded-by-hook nil)
           (after-load-alist (list (cons "/ex/a\\.el"
                                         (list (lambda ()
                                                 (setq loaded-by-hook
                                                       (list elpreload--current-mem-load))))))))
      (defvar elpreload-test--seen)
      (ignore seen)
      (should (eq (elpreload--exec-thunk rec) t))
      (should (equal elpreload-test--seen
                     '("/ex/a.el" "/ex/true-a.el" t 1 "/ex/a.el")))
      (should (eq (aref rec 4) t))
      (should (= elpreload--short-circuit-count (1+ before)))
      (should (equal (car load-history) (list "/ex/a.el")))
      (should (= (length load-history) (1+ (length history-before))))
      (should (equal loaded-by-hook '("/ex/a.el")))
      (setq load-history history-before)
      ;; A dynamic-binding module sees no closure.
      (let ((dyn (vector "/ex/d.el" "/ex/d.el" nil
                         (list '(setq elpreload-test--seen
                                      (let ((f (let ((v 1)) (lambda () v))))
                                        (condition-case nil (funcall f)
                                          (void-variable 'dynamic)))))
                         nil)))
        (elpreload--exec-thunk dyn)
        (should (eq elpreload-test--seen 'dynamic))
        (setq load-history history-before)))))

(defvar recursive-load-depth-limit)

(ert-deftest elpreload-test-exec-thunk-recursion-limit ()
  "The nesting limit counts only the same module and honors the Emacs limit."
  (elpreload-test--with-sandbox
    (let* ((rec (vector "/ex/r.el" "/ex/r.el" t nil nil))
           (history load-history)
           (elpreload-max-recursive-thunk-depth 3)
           (recursive-load-depth-limit 50))
      (cl-flet ((run (in-progress)
                  (let ((elpreload--in-progress in-progress))
                    (prog1 (elpreload--exec-thunk rec)
                      (setq load-history history)))))
        ;; Fewer nested copies than the limit run; the limit itself does not.
        (should (run nil))
        (should (run (make-list 2 "/ex/r.el")))
        (should-not (run (make-list 3 "/ex/r.el")))
        ;; Other modules in the stack do not count.
        (should (run (make-list 5 "/ex/other.el")))
        ;; The smaller of the two limits wins.
        (let ((recursive-load-depth-limit 2))
          (should (run (make-list 1 "/ex/r.el")))
          (should-not (run (make-list 2 "/ex/r.el"))))
        ;; A non-positive or missing Emacs limit is ignored.
        (let ((recursive-load-depth-limit 0))
          (should (run nil))
          (should (run (make-list 2 "/ex/r.el"))))
        ;; A limit of exactly 1 is honored.
        (let ((recursive-load-depth-limit 1))
          (should (run nil))
          (should-not (run (make-list 1 "/ex/r.el"))))
        (let ((recursive-load-depth-limit nil))
          (should (run (make-list 2 "/ex/r.el"))))
        (let ((elpreload-max-recursive-thunk-depth 1))
          (should (run nil))
          (should-not (run (list "/ex/r.el"))))))))

;;;; 12. Build-side path, history and source helpers (whole-file mutation survivors)

(ert-deftest elpreload-test-resolve-source ()
  "A loaded path resolves to the source, a compressed source or itself."
  (elpreload-test--with-sandbox
    (let ((d (expand-file-name "rs/" sandbox)))
      (dolist (f '("a.el" "a.elc" "b.elc" "b.el.gz" "c.elc" "d.txt" "e.el"
                   "e.elc.gz" "g.el.gz" "z.elc.gz" "z.el.gz"))
        (elpreload-test--write-file (expand-file-name f d) "x"))
      (cl-flet ((r (f) (elpreload-build--resolve-source (expand-file-name f d))))
        (should (equal (r "a.elc") (expand-file-name "a.el" d)))
        (should (equal (r "a.el") (expand-file-name "a.el" d)))
        (should (equal (r "b.elc") (expand-file-name "b.el.gz" d)))
        (should (equal (r "e.elc.gz") (expand-file-name "e.el" d)))
        (should (equal (r "z.elc.gz") (expand-file-name "z.el.gz" d)))
        ;; Only the compressed source exists for a plain `.el' name.
        (should (equal (r "g.el") (expand-file-name "g.el.gz" d)))
        (should (equal (r "g.el.gz") (expand-file-name "g.el.gz" d)))
        ;; No source: the compiled file itself; other names as they are.
        (should (equal (r "c.elc") (expand-file-name "c.elc" d)))
        (should (equal (r "d.txt") (expand-file-name "d.txt" d)))
        (should-not (r "missing.el"))
        (should-not (r "missing.elc"))
        (should-not (r "missing.txt")))
      (should-not (elpreload-build--resolve-source nil))
      (should-not (elpreload-build--resolve-source "")))))

(ert-deftest elpreload-test-index-load-history-and-provided-features ()
  "Provided features are indexed under the path and the path without suffix."
  (let* ((history `(("/h/a.elc" (provide . fa) (defun . f) bare (provide . fb))
                    ("/h/a.el" (provide . fc))
                    ("/h/n.el" (defvar . v) bare-only)
                    (nil (provide . nope))
                    "/h/str.el"
                    (("/h/odd.el") (provide . odd))))
         (ht (elpreload-build--index-load-history history)))
    (should (equal (gethash "/h/a.elc" ht) '(fb fa)))
    (should (equal (gethash "/h/a.el" ht) '(fc)))
    ;; The stripped key gathers both files, the later entry first.
    (should (equal (gethash "/h/a" ht) '(fc fb fa)))
    (dolist (k '("/h/n.el" "/h/n" "/h/str.el" "/h/odd.el"))
      (should-not (gethash k ht)))
    (should (= (hash-table-count ht) 3))
    ;; Lookup by path accepts raw history and an index; both keys count.
    (should (equal (elpreload-build--file-provided-features "/h/a.el" history)
                   '(fc fb fa)))
    (should (equal (elpreload-build--file-provided-features "/h/a.el" ht)
                   '(fc fb fa)))
    (let ((only-sans (make-hash-table :test #'equal)))
      (puthash "/h/x" '(fx) only-sans)
      (should (equal (elpreload-build--file-provided-features "/h/x.el" only-sans)
                     '(fx)))
      (puthash "/h/x.el" '(fy fx) only-sans)
      (should (equal (elpreload-build--file-provided-features "/h/x.el" only-sans)
                     '(fy fx))))
    (should-not (elpreload-build--file-provided-features "/h/none.el" history))))

(ert-deftest elpreload-test-build-manifest-from-paths ()
  "Modules, aliases, exclusions, the file limit and the skipped count."
  (elpreload-test--with-sandbox
    (let* ((d (file-truename (expand-file-name "bm/" sandbox)))
           (files (mapcar (lambda (n) (expand-file-name n d))
                          '("a.el" "b.el" "c.el" "skip-me.el" "feat.el" "cust.el"
                            "n.el" "h.el" "ghost.el")))
           (logs nil)
           (elpreload-exclude-regexp-list '("skip-me"))
           (elpreload-exclude-features '(excluded-feature))
           (custom-file (expand-file-name "custom-link.el" d))
           (elpreload-max-files 500))
      (dolist (f (butlast files))
        (elpreload-test--write-file f (format ";;; %s -*- lexical-binding: t -*-\n"
                                              (file-name-nondirectory f))))
      (make-symbolic-link (nth 0 files) (expand-file-name "link.el" d))
      ;; The custom file is given through a symbolic link.
      (make-symbolic-link (nth 5 files) custom-file)
      (let* ((link (expand-file-name "link.el" d))
             (compiled (concat (file-name-sans-extension (nth 1 files)) ".elc"))
             (history (list (list (nth 0 files) '(provide . pa))
                            (list (nth 4 files) '(provide . excluded-feature))))
             (paths (list (nth 0 files) link compiled (nth 3 files) (nth 4 files)
                          (nth 5 files) (nth 8 files) (nth 2 files)
                          (nth 2 files) (nth 6 files)))
             (m nil))
        (cl-letf (((symbol-function 'elpreload--log)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
          (setq m (elpreload-build--build-manifest-from-paths paths history '("/lp"))))
        (let ((mods (plist-get m :modules)))
          (should (equal (mapcar (lambda (e) (plist-get e :source)) mods)
                         (list (nth 0 files) (nth 1 files) (nth 2 files)
                               (nth 6 files))))
          (let ((first (car mods)))
            (should (equal (plist-get first :loaded) (nth 0 files)))
            (should (equal (plist-get first :features) '(pa)))
            (should (equal (plist-get first :aliases) (list link)))
            (should (> (plist-get first :size) 0))
            (should (floatp (plist-get first :mtime))))
          (should (equal (plist-get (nth 1 mods) :loaded) compiled))
          ;; A path listed twice is recorded once as an alias of itself.
          (should (equal (plist-get (nth 2 mods) :aliases) (list (nth 2 files))))
          (should-not (plist-get (nth 3 mods) :aliases)))
        ;; Skipped: regexp, feature, custom file, one repeated skip counts once.
        (should (= elpreload--skipped-count 3))
        (should (equal (plist-get m :load-path) '("/lp")))
        (should (equal (plist-get m :manifest-hash)
                       (elpreload-build--compute-manifest-hash
                        (plist-get m :modules))))
        (should-not logs)
        ;; A file whose stat is unavailable is skipped and counted.
        (cl-letf (((symbol-function 'elpreload-build--file-stat) #'ignore))
          (setq m (elpreload-build--build-manifest-from-paths
                   (list (nth 0 files)) nil '("/lp"))))
        (should-not (plist-get m :modules))
        (should (= elpreload--skipped-count 1))
        ;; ... and a repeated path is not counted again.
        (cl-letf (((symbol-function 'elpreload-build--file-stat) #'ignore))
          (elpreload-build--build-manifest-from-paths
           (list (nth 0 files) (nth 0 files)) nil '("/lp")))
        (should (= elpreload--skipped-count 1))
        ;; An invalid limit falls back to the default.
        (let ((elpreload-max-files -5))
          (setq m (elpreload-build--build-manifest-from-paths
                   (list (nth 0 files)) nil '("/lp")))
          (should (= (length (plist-get m :modules)) 1)))
        ;; The limit keeps the first files and logs once; reaching it exactly
        ;; does not truncate.
        (let ((elpreload-max-files 2)
              (three (list (nth 0 files) (nth 1 files) (nth 2 files))))
          (cl-letf (((symbol-function 'elpreload--log)
                     (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
            (setq m (elpreload-build--build-manifest-from-paths three nil '("/lp"))))
          (should (= (length (plist-get m :modules)) 2))
          (should (= elpreload--skipped-count 1))
          (should (equal logs '("Module count exceeded elpreload-max-files (2); truncated")))
          (setq logs nil)
          (cl-letf (((symbol-function 'elpreload--log)
                     (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
            (setq m (elpreload-build--build-manifest-from-paths
                     (list (nth 0 files) (nth 1 files)) nil '("/lp"))))
          (should (= (length (plist-get m :modules)) 2))
          (should (= elpreload--skipped-count 0))
          (should-not logs))))))

(ert-deftest elpreload-test-detect-lexical-binding-and-features-from-source ()
  "Header detection reads the first two lines; `.elc' reads its whole head."
  (elpreload-test--with-sandbox
    (let ((d (expand-file-name "lb/" sandbox)))
      (cl-flet ((w (name text) (elpreload-test--write-file (expand-file-name name d) text))
                (lex (name) (elpreload-build--detect-lexical-binding
                             (expand-file-name name d))))
        (w "start.el" "-*- lexical-binding: t -*-\n(x)\n")
        (w "l1.el" ";;; a.el --- x -*- lexical-binding: t -*-\n")
        (w "l2.el" ";; one\n;; -*- lexical-binding: t -*-\n")
        (w "l3.el" ";; one\n;; two\n;; -*- lexical-binding: t -*-\n")
        (w "off.el" ";;; a.el -*- lexical-binding: nil -*-\n")
        (w "far.elc" (concat ";ELC\n;;; Compiled\n" (make-string 600 ?\;)
                             "\n;;; -*- lexical-binding: t -*-\n"))
        (w "far.el" (concat ";;;" (make-string 600 ?-) " -*- lexical-binding: t -*-\n"))
        (w "c.elc" ";ELC\n;;; Compiled\n;;; in Emacs\n;;; -*- lexical-binding: t -*-\n")
        (w "dyn.elc" ";ELC\n;;; Compiled\n;;; in Emacs\n;;; -*- lexical-binding: nil -*-\n")
        (should (eq (lex "start.el") t))
        (should (eq (lex "l1.el") t))
        (should (eq (lex "l2.el") t))
        (should-not (lex "l3.el"))
        (should-not (lex "off.el"))
        (should-not (lex "far.el"))
        (should (eq (lex "c.elc") t))
        (should (eq (lex "far.elc") t))
        (should-not (lex "dyn.elc"))
        (should-not (lex "missing.el"))
        (should-not (elpreload-build--detect-lexical-binding nil)))
      ;; Features come from `(provide ...)' at the start of a line only.
      (let ((src (expand-file-name "pf.el" d)))
        (elpreload-test--write-file
         src (concat ";; (provide 'commented)\n(provide 'one)\n  (provide 'two)\n"
                     "(provide 'one)\n(foo (provide 'inner))\n"))
        (should (equal (elpreload-build--extract-features-from-source src)
                       '(one two)))
        ;; A compiled file is never scanned.
        (let ((elc (expand-file-name "pf.elc" d)))
          (elpreload-test--write-file elc "(provide 'one)\n")
          (should-not (elpreload-build--extract-features-from-source elc)))
        (should-not (elpreload-build--extract-features-from-source
                     (expand-file-name "nope.el" d)))
        (should-not (elpreload-build--extract-features-from-source nil))))))

(ert-deftest elpreload-test-split-top-level-forms ()
  "Forms are cut at their own boundaries, without comments or white space."
  (should (equal (elpreload-build--split-top-level-forms
                  "; head\n  (a 1)\n;; c1\n ;; c2\n(b \"x\")  \n#1=(c #1#)\n; tail\n"
                  "/s/x.elc")
                 '("(a 1)" "(b \"x\")" "#1=(c #1#)")))
  (should-not (elpreload-build--split-top-level-forms "" "/s/x.elc"))
  (should-not (elpreload-build--split-top-level-forms " \n; only a comment\n"
                                                      "/s/x.elc"))
  ;; Raw bytes stay unibyte.
  (let* ((body (encode-coding-string "(s \"あ\")\n(t)" 'utf-8))
         (slices (elpreload-build--split-top-level-forms body "/s/x.elc")))
    (should (equal slices (list (encode-coding-string "(s \"あ\")" 'utf-8) "(t)")))
    (should-not (multibyte-string-p (car slices)))))

(ert-deftest elpreload-test-cached-truename-and-handler-paths ()
  "Truenames are memoized; handler paths cover the `.elc' names."
  (elpreload-test--with-sandbox
    (let* ((real (file-truename (elpreload-test--write-file
                                 (expand-file-name "ht/real.el" sandbox) "x")))
           (link (expand-file-name "ht/link.el" sandbox))
           (cache (make-hash-table :test #'equal)))
      (make-symbolic-link real link)
      (should (equal (elpreload-build--cached-truename link cache) real))
      (should (equal (gethash link cache) real))
      (puthash link "cached" cache)
      (should (equal (elpreload-build--cached-truename link cache) "cached"))
      (should (equal (elpreload-build--cached-truename link nil) real))
      (should (equal (elpreload-build--cached-truename link 'not-a-table) real))
      (cl-letf (((symbol-function 'file-truename)
                 (lambda (&rest _) (error "no truename"))))
        (should (equal (elpreload-build--cached-truename "/q/y.el" nil) "/q/y.el")))
      ;; Handler paths: `.elc' of the loaded path, its truename and the source.
      (let ((paths (elpreload-build--collect-handler-paths
                    (list (list :source real :loaded link)
                          (list :source (expand-file-name "ht/s.el" sandbox)))
                    nil)))
        (should (equal (sort (copy-sequence paths) #'string<)
                       (sort (list (concat (file-name-sans-extension link) ".elc")
                                   (concat (file-name-sans-extension real) ".elc")
                                   (expand-file-name "ht/s.elc" sandbox))
                             #'string<)))))))

(ert-deftest elpreload-test-gc-cache-keeps-active-files ()
  "Cache cleanup removes unreferenced `.elc' files and orphaned temp files."
  (elpreload-test--with-sandbox
    (let* ((d (expand-file-name "gc/" sandbox))
           (active (make-hash-table :test #'equal)))
      (dolist (f '("keep.elc" "drop.elc" "a.elc.tmp.123" "b.elc.tmp.123.456"
                   "other.txt"))
        (elpreload-test--write-file (expand-file-name f d) "x"))
      (make-directory (expand-file-name "dir.elc" d))
      (puthash (elpreload--normalize-path (expand-file-name "keep.elc" d)) t active)
      (elpreload-build--gc-cache d active)
      (should (equal (sort (directory-files d nil "\\`[^.]") #'string<)
                     '("dir.elc" "keep.elc" "other.txt")))
      ;; A missing directory is not an error.
      (should-not (elpreload-build--gc-cache (expand-file-name "none/" sandbox)
                                             active)))))

;;;; 13. Validators, lock, exclusion, config files and state files (whole-file mutation survivors)

(defvar emacs-minor-version)
(defvar window-system)

(ert-deftest elpreload-test-log-keeps-the-newest-lines-in-order ()
  "The log buffer appends in order and drops the oldest lines past the limit."
  (let ((elpreload-log-buffer-name (format " *elpreload-test-log-%d*" (random 100000)))
        (elpreload-log-max-lines 3))
    (unwind-protect
        (progn
          (dolist (n '(1 2 3))
            (elpreload--log "entry %d" n))
          (let ((lines (split-string (with-current-buffer elpreload-log-buffer-name
                                       (buffer-string))
                                     "\n" t)))
            (should (= (length lines) 3))
            (dotimes (i 3)
              (should (string-suffix-p (format "entry %d" (1+ i)) (nth i lines)))))
          (elpreload--log "entry %d" 4)
          (elpreload--log "entry %d" 5)
          (let ((lines (split-string (with-current-buffer elpreload-log-buffer-name
                                       (buffer-string))
                                     "\n" t)))
            (should (= (length lines) 3))
            (should (string-suffix-p "entry 3" (nth 0 lines)))
            (should (string-suffix-p "entry 5" (nth 2 lines))))
          ;; One line over the limit is also trimmed.
          (with-current-buffer elpreload-log-buffer-name (erase-buffer))
          (dolist (n '(1 2 3 4))
            (elpreload--log "x%d" n))
          (should (= (with-current-buffer elpreload-log-buffer-name
                       (count-lines (point-min) (point-max)))
                     3)))
      (when (get-buffer elpreload-log-buffer-name)
        (kill-buffer elpreload-log-buffer-name)))))

(ert-deftest elpreload-test-validators-and-context-edges ()
  "Edge values of the number validator, magic check and context tag."
  (let ((elpreload-log-buffer-name " *elpreload-test-log-v*"))
    (unwind-protect
        (progn
          (should (= (elpreload--validated-positive-number 1 9 "n") 1))
          (should (= (elpreload--validated-positive-number 0.5 9 "n") 0.5))
          (should (= (elpreload--validated-positive-number 0 9 "n") 9))
          (should (= (elpreload--validated-positive-number -1 9 "n") 9))
          (should (= (elpreload--validated-positive-number 5 9 "n" 5) 5))
          (should (= (elpreload--validated-positive-number 6 9 "n" 5) 9)))
      (when (get-buffer elpreload-log-buffer-name)
        (kill-buffer elpreload-log-buffer-name))))
  ;; ELC magic: exactly eight bytes are enough; the last three must be zero.
  (let* ((major emacs-major-version)
         (head (lambda (ver &optional b5 b6 b7)
                 (concat ";ELC" (string ver (or b5 0) (or b6 0) (or b7 0))))))
    (should (elpreload--valid-elc-magic-p (funcall head major)))
    (should-not (elpreload--valid-elc-magic-p (substring (funcall head major) 0 7)))
    (should-not (elpreload--valid-elc-magic-p (funcall head major 1)))
    (should-not (elpreload--valid-elc-magic-p (funcall head major 0 1)))
    (should-not (elpreload--valid-elc-magic-p (funcall head major 0 0 1)))
    ;; A development snapshot (minor version 0) writes the previous major.
    (let ((emacs-minor-version 0))
      (should (elpreload--valid-elc-magic-p (funcall head (1- major))))
      (should-not (elpreload--valid-elc-magic-p (funcall head (1+ major))))
      (should-not (elpreload--valid-elc-magic-p (funcall head (+ major 2))))
      (should-not (elpreload--valid-elc-magic-p (funcall head 10))))
    (let ((emacs-minor-version 1))
      (should-not (elpreload--valid-elc-magic-p (funcall head (1- major))))
      (should (elpreload--valid-elc-magic-p (funcall head major)))))
  ;; The context tag names the system and the display kind.
  (let ((window-system nil))
    (should (equal (elpreload--current-context) (list system-type 'tty))))
  (let ((window-system 'x))
    (should (equal (elpreload--current-context) (list system-type 'gui)))))

(ert-deftest elpreload-test-lock-stale-p-edges ()
  "Malformed locks, non-positive PIDs, the skew boundary and live PIDs."
  (let ((now 1000.0)
        (elpreload-lock-future-skew-seconds 10)
        (me (emacs-pid)))
    ;; A non-list lock is stale and does not raise.
    (should (elpreload--lock-stale-p "text" now 300 (list me)))
    ;; PID must be a positive integer.
    (should (elpreload--lock-stale-p (list :pid nil :created-at now) now 300 (list me)))
    (should (elpreload--lock-stale-p (list :pid -5 :created-at now) now 300 '(-5)))
    (should (elpreload--lock-stale-p (list :pid 0 :created-at now) now 300 '(0)))
    (should-not (elpreload--lock-stale-p (list :pid 1 :created-at now) now 300 '(1)))
    ;; The future skew itself is allowed; one second more is stale.
    (should-not (elpreload--lock-stale-p (list :pid me :created-at (+ now 10.0))
                                         now 300 (list me)))
    (should (elpreload--lock-stale-p (list :pid me :created-at (+ now 11.0))
                                     now 300 (list me)))
    ;; Age equal to the timeout is still valid.
    (should-not (elpreload--lock-stale-p (list :pid me :created-at (- now 300.0))
                                         now 300 (list me)))
    ;; `query' asks the system for live processes.
    (should-not (elpreload--lock-stale-p (list :pid me :created-at now
                                               :host (system-name))
                                         now 300 'query))
    (should (elpreload--lock-stale-p (list :pid #x7ffffff0 :created-at now
                                           :host (system-name))
                                     now 300 'query))))

(ert-deftest elpreload-test-excluded-path-p-edges ()
  "Non-string paths and regexps are ignored; the regexp list is capped."
  (let ((logs nil)
        (elpreload-max-exclude-entries 2))
    (cl-letf (((symbol-function 'elpreload--log)
               (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
      (should-not (elpreload--excluded-path-p nil))
      (should-not (elpreload--excluded-path-p 5))
      (should (elpreload--excluded-path-p "/a/b.el" '(5 "b\\.el")))
      (should-not logs)
      ;; Only the first two regexps count; the cut is logged.
      (should-not (elpreload--excluded-path-p "/a/third.el"
                                              '("nomatch1" "nomatch2" "third")))
      (should (equal logs '("Truncating exclude regexps to 2 entries")))
      (setq logs nil)
      (should (elpreload--excluded-path-p "/a/second.el" '("nomatch1" "second")))
      (should-not logs)
      ;; A match among the first entries still counts when the list is cut.
      (should (elpreload--excluded-path-p "/a/second.el"
                                          '("nomatch1" "second" "third")))
      (should (equal logs '("Truncating exclude regexps to 2 entries"))))))

(ert-deftest elpreload-test-resolve-config-files-edges ()
  "Explicit lists are capped; defaults fall back to `init.el' and dedupe."
  (let ((elpreload-max-config-files 2)
        (elpreload-config-files nil)
        (user-init-file "/ued/from-var.el"))
    (should (equal (elpreload--resolve-config-files '("/c/a.el" "/c/b.el" "/c/c.el"))
                   '("/c/a.el" "/c/b.el")))
    (should (equal (elpreload--resolve-config-files '("/c/a.el" "/c/b.el"))
                   '("/c/a.el" "/c/b.el")))
    ;; Non-string and empty entries are dropped without error.
    (should-not (elpreload--resolve-config-files '(nil "")))
    (let ((elpreload-max-config-files 10))
      (should (equal (elpreload--resolve-config-files
                      '("/c/a.el" nil "/c/./a.el" "" "/c/b.el"))
                     '("/c/a.el" "/c/b.el")))
      ;; Defaults: early-init, init file (argument wins over the variable),
      ;; custom file, then the two personal files; a duplicate is kept once.
      (should (equal (elpreload--resolve-config-files
                      nil "/ued" "/ued/my-init.el" "/ued/custom.el")
                     '("/ued/early-init.el" "/ued/my-init.el" "/ued/custom.el"
                       "/ued/per-init.el" "/ued/per-init-after.el")))
      (should (equal (elpreload--resolve-config-files
                      nil "/ued" "/ued/early-init.el" "/ued/custom.el")
                     '("/ued/early-init.el" "/ued/custom.el"
                       "/ued/per-init.el" "/ued/per-init-after.el")))
      ;; The variable is used without an argument; an empty name falls back.
      (should (equal (nth 1 (elpreload--resolve-config-files nil "/ued"))
                     "/ued/from-var.el"))
      (let ((user-init-file ""))
        (should (equal (nth 1 (elpreload--resolve-config-files nil "/ued"))
                       "/ued/init.el")))
      (let ((user-init-file nil))
        (should (equal (nth 1 (elpreload--resolve-config-files nil "/ued"))
                       "/ued/init.el"))))))

(ert-deftest elpreload-test-stat-entry-and-config-stats-changed ()
  "Stat entries describe files; changes are found without stat of later paths."
  (elpreload-test--with-sandbox
    (let* ((f (elpreload-test--write-file (expand-file-name "st/a.el" sandbox) "abc"))
           (dangling (expand-file-name "st/dangling.el" sandbox))
           (entry (elpreload--stat-entry f)))
      (make-symbolic-link (expand-file-name "st/none.el" sandbox) dangling)
      (should (equal (plist-get entry :path) f))
      (should (eq (plist-get entry :exists) t))
      (should (floatp (plist-get entry :mtime)))
      (should (= (plist-get entry :size) 3))
      (dolist (path (list (expand-file-name "st/none.el" sandbox) dangling nil))
        (let ((e (elpreload--stat-entry path)))
          (should (eq (plist-get e :exists) nil))
          (should-not (plist-get e :mtime))
          (should-not (plist-get e :size))))
      ;; Change detection.
      (should-not (elpreload--config-stats-changed-p (list entry)))
      (should-not (elpreload--config-stats-changed-p nil))
      (should-not (elpreload--config-stats-changed-p 'not-a-list))
      (elpreload-test--write-file f "abcd")
      (should (elpreload--config-stats-changed-p (list entry)))
      ;; Entries that are not plists with a path are skipped without error,
      ;; and nothing is examined after the first difference.
      (let ((seen nil))
        (should (elpreload--config-stats-changed-p
                 (list 5 "str" '(:no-path 1)
                       '(:path "/first" :mtime 1.0 :size 1)
                       '(:path "/second" :mtime 1.0 :size 1))
                 (lambda (path) (push path seen) (list :mtime 2.0 :size 1))))
        (should (equal seen '("/first"))))
      (should-not (elpreload--config-stats-changed-p
                   (list 5 '(:path "/x" :mtime 1.0 :size 1))
                   (lambda (_p) (list :mtime 1.0 :size 1))))
      ;; A size-only difference counts.
      (should (elpreload--config-stats-changed-p
               (list '(:path "/x" :mtime 1.0 :size 1))
               (lambda (_p) (list :mtime 1.0 :size 2)))))))

(ert-deftest elpreload-test-sexp-files-limits-and-printing ()
  "S-expression files: size limit, circular syntax, printing and encoding."
  (elpreload-test--with-sandbox
    (let ((d (expand-file-name "sx/" sandbox)))
      ;; Exactly 10 MiB is read; one byte more is rejected.
      (let ((at-limit (expand-file-name "limit.eld" d))
            (over (expand-file-name "over.eld" d))
            (pad (make-string (- (* 10 1024 1024) 3) ?\s)))
        (elpreload-test--write-file at-limit (concat "(1)" pad))
        (elpreload-test--write-file over (concat "(1)" pad " "))
        (should (= (file-attribute-size (file-attributes at-limit)) (* 10 1024 1024)))
        (should (equal (elpreload--read-sexp-file at-limit) '(1)))
        (should-not (elpreload--read-sexp-file over)))
      ;; Empty file, circular labels and malformed content read as nil;
      ;; only the last two are logged as failures.
      (let ((logs nil))
        (cl-letf (((symbol-function 'elpreload--log)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
          (should-not (elpreload--read-sexp-file
                       (elpreload-test--write-file (expand-file-name "empty.eld" d) "")))
          (should-not logs)
          (should-not (elpreload--read-sexp-file
                       (elpreload-test--write-file (expand-file-name "bad0.eld" d) "(a")))
          (should (= (length logs) 1))))
      (should-not (elpreload--read-sexp-file
                   (elpreload-test--write-file (expand-file-name "circ.eld" d)
                                               "#1=(a . #1#)")))
      (should-not (elpreload--read-sexp-file
                   (elpreload-test--write-file (expand-file-name "bad.eld" d) "(a")))
      ;; Writing ignores the caller's print settings and ends with a newline.
      (let ((file (expand-file-name "out.eld" d))
            (shared (list 'a)))
        (let ((print-length 1) (print-level 1) (print-circle t))
          (elpreload--write-sexp-atomic file (list 1 2 3 (list 4 (list 5))
                                                   shared shared "あ")))
        (should (equal (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally file)
                         (decode-coding-string (buffer-string) 'utf-8))
                       "(1 2 3 (4 (5)) (a) (a) \"あ\")\n"))
        (should (equal (elpreload--read-sexp-file file)
                       '(1 2 3 (4 (5)) (a) (a) "あ")))
        (should-not (directory-files d nil "\\.tmp\\.")))
      ;; A failing rename leaves neither the temporary file nor the target.
      (let ((file (expand-file-name "fail.eld" d))
            (elpreload-rename-retry-count 0))
        (cl-letf (((symbol-function 'rename-file)
                   (lambda (&rest _) (signal 'file-error '("locked")))))
          (should-error (elpreload--write-sexp-atomic file '(x)) :type 'file-error))
        (should-not (file-exists-p file))
        (should-not (directory-files d nil "\\`fail"))))))

(ert-deftest elpreload-test-state-file-read-and-merge ()
  "State files are validated on read and merge earlier values on write."
  (elpreload-test--with-sandbox
    (let ((state-file (elpreload--path "state.eld")))
      ;; Reading: only a plist with the current version and a known state.
      (cl-flet ((put (data) (elpreload--write-sexp-atomic state-file data)))
        (put (list :format-version elpreload-format-version :state 'valid :x 1))
        (should (equal (plist-get (elpreload--read-state) :x) 1))
        (put (list :format-version (1+ elpreload-format-version) :state 'valid))
        (should-not (elpreload--read-state))
        (put (list :format-version elpreload-format-version :state 'bogus))
        (should-not (elpreload--read-state))
        (put 5)
        (should-not (elpreload--read-state)))
      (delete-file state-file)
      ;; Writing: the first state records the given extras, defaults to zero
      ;; attempts and the in-memory hash.
      (setq elpreload--bundle-manifest-hash "mem-hash")
      (elpreload--write-state 'valid)
      (let ((st (elpreload--read-state)))
        (should (eq (plist-get st :state) 'valid))
        (should (= (plist-get st :auto-rebuild-attempts) 0))
        (should (equal (plist-get st :manifest-hash) "mem-hash"))
        (should-not (plist-get st :config-stats))
        (should (floatp (plist-get st :updated-at))))
      (elpreload--write-state
       'stale (list :config-stats '((:path "/c" :exists nil))
                    :auto-rebuild-attempts 2 :manifest-hash "h2"
                    :last-error "boom"))
      (let ((st (elpreload--read-state)))
        (should (eq elpreload--state 'stale))
        (should (equal (plist-get st :config-stats) '((:path "/c" :exists nil))))
        (should (= (plist-get st :auto-rebuild-attempts) 2))
        (should (equal (plist-get st :manifest-hash) "h2"))
        (should (equal (plist-get st :last-error) "boom")))
      ;; Values not given again are kept; the last error is not.
      (elpreload--write-state 'valid)
      (let ((st (elpreload--read-state)))
        (should (equal (plist-get st :config-stats) '((:path "/c" :exists nil))))
        (should (= (plist-get st :auto-rebuild-attempts) 2))
        (should (equal (plist-get st :manifest-hash) "h2"))
        (should-not (plist-get st :last-error)))
      ;; Giving only some values still keeps the others.
      (elpreload--write-state 'valid (list :config-stats nil))
      (let ((st (elpreload--read-state)))
        (should-not (plist-get st :config-stats))
        (should (= (plist-get st :auto-rebuild-attempts) 2))
        (should (equal (plist-get st :manifest-hash) "h2")))
      ;; Explicitly giving every value, even nil, replaces the stored ones.
      (setq elpreload--bundle-manifest-hash "mem-hash")
      (elpreload--write-state 'valid (list :config-stats nil :auto-rebuild-attempts 0
                                           :manifest-hash nil))
      (let ((st (elpreload--read-state)))
        (should (= (plist-get st :auto-rebuild-attempts) 0))
        (should (equal (plist-get st :manifest-hash) "mem-hash")))
      ;; An unsafe (symbolic link) directory gets no file.
      (let* ((target (expand-file-name "real/" sandbox))
             (link (expand-file-name "evil" sandbox)))
        (make-directory target t)
        (make-symbolic-link target link)
        (let ((elpreload-directory link))
          (elpreload--write-state 'valid)
          (should (eq elpreload--state 'valid)))
        (should-not (file-exists-p (expand-file-name "state.eld" target)))))))

;;;; 14. Initial values in a fresh session (whole-file mutation survivors)

(ert-deftest elpreload-test-fresh-session-constants-and-initial-values ()
  "Constants, option defaults and internal state of a newly loaded library."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (code "(progn (require 'elpreload)
                  (prin1 (list
                    (mapcar #'symbol-value
                            '(elpreload-format-version elpreload-max-exclude-entries
                              elpreload-max-watch-paths elpreload-max-config-files
                              elpreload-rename-retry-count elpreload-rename-retry-interval
                              elpreload-max-auto-rebuild-attempts
                              elpreload-rebuild-debounce-seconds
                              elpreload-startup-cleanup-hook-depth
                              elpreload-max-recursive-thunk-depth
                              elpreload-lock-future-skew-seconds
                              elpreload-log-buffer-name elpreload-log-max-lines))
                    (mapcar #'symbol-value
                            '(elpreload-freshness-mode elpreload-watch-paths
                              elpreload-idle-check-delay elpreload-max-files
                              elpreload-max-file-bytes elpreload-build-timeout-seconds
                              elpreload-max-failure-ratio elpreload-exclude-features
                              elpreload-exclude-regexp-list elpreload-bypass-predicate
                              elpreload-auto-build-on-trace elpreload-auto-rebuild-on-stale
                              elpreload-auto-retrace-on-config-change
                              elpreload-config-files elpreload-watch-after-save
                              elpreload-hook-package-managers))
                    (mapcar #'symbol-value
                            '(elpreload--state elpreload--loaded-files
                              elpreload--feature-thunks elpreload--path-thunks
                              elpreload--sans-thunks elpreload--basename-thunks
                              elpreload--handler-regexp elpreload--handler-entry
                              elpreload--reg-current elpreload--in-progress
                              elpreload--current-mem-load elpreload--in-after-init-hook
                              elpreload--bundle-manifest-hash elpreload--bundle-file-count
                              elpreload--load-time elpreload--short-circuit-count
                              elpreload--skipped-count elpreload--booted
                              elpreload--loading-bundle elpreload--short-circuit-active
                              elpreload--package-hooks-installed
                              elpreload--after-save-hook-installed
                              elpreload--build-process elpreload--debounce-timer
                              elpreload--idle-timer elpreload--trace-paths
                              elpreload--tracing)))))")
         (out (with-temp-buffer
                (call-process emacs-bin nil t nil
                              "-Q" "--batch" "-L" lib-dir "--eval" code)
                (buffer-string)))
         (result (read out)))
    (should (equal (nth 0 result)
                   '(2 64 8 8 3 0.2 3 2.0 90 4 60 "*elpreload-log*" 2000)))
    (should (equal (nth 1 result)
                   '(manual nil 10 500 10485760 300 0.1 nil nil nil
                     t t t nil t t)))
    (should (equal (nth 2 result)
                   '(missing nil nil nil nil nil nil nil nil nil nil nil nil
                     0 nil 0 0 nil nil nil nil nil nil nil nil nil nil)))))

;;;; 15. Startup dispatch, hooks, quarantine and status (whole-file mutation survivors)

(defvar package-alist)

(defun elpreload-test--thunk (loaded &rest forms)
  "Return a thunk record for LOADED whose FORMS are evaluated lexically."
  (vector loaded loaded t forms nil))

(ert-deftest elpreload-test-short-circuit-key-system-dependence ()
  "Drive-letter paths are eligible on Windows only; `~/' paths everywhere."
  (let ((system-type 'gnu/linux))
    (should-not (elpreload--short-circuit-key "C:/a/b.el" nil nil))
    (should-not (elpreload--short-circuit-key "C:/a/b.el" nil nil 'posix))
    (should-not (elpreload--short-circuit-key "rel/b.el" nil nil))
    (should (elpreload--short-circuit-key "/a/b.el" nil nil))
    (should (elpreload--short-circuit-key "~/a/b.el" nil nil))
    (should (elpreload--short-circuit-key "C:/a/b.el" nil nil t)))
  (let ((system-type 'windows-nt))
    (should (elpreload--short-circuit-key "C:/a/b.el" nil nil))
    (should-not (elpreload--short-circuit-key "C:/a/b.el" nil nil 'posix))))

(ert-deftest elpreload-test-safe-directory-p-case-and-errors ()
  "An empty HOME, case-different names and invalid arguments."
  (elpreload-test--with-sandbox
    (let* ((base (expand-file-name "sd/" sandbox))
           (upper (expand-file-name "Home" base))
           (lower (expand-file-name "home" base))
           (ued (expand-file-name "ued" base)))
      (make-directory base t)
      ;; Different case is a different directory on a case-sensitive system.
      (should (elpreload--safe-directory-p lower upper ued))
      ;; An empty HOME falls back to `~'.
      (should-not (elpreload--safe-directory-p (expand-file-name "~/") "" ued))
      ;; An argument that makes the check fail is not safe.
      (should-not (elpreload--safe-directory-p lower upper 5)))))

(ert-deftest elpreload-test-clear-thunk-tables-keeps-loaded-files-for-watch ()
  "Startup tables are released; the loaded-file table follows the watch option."
  (dolist (watch '(t nil))
    (elpreload-test--with-sandbox
      (setq elpreload--feature-thunks (make-hash-table)
            elpreload--path-thunks (make-hash-table)
            elpreload--sans-thunks (make-hash-table)
            elpreload--basename-thunks (make-hash-table)
            elpreload--loaded-files (make-hash-table)
            elpreload--handler-regexp "x"
            elpreload--reg-current (vector 1 2 3 4 5)
            elpreload--in-progress '("a"))
      (let ((elpreload-watch-after-save watch))
        (elpreload--clear-thunk-tables))
      (dolist (v '(elpreload--feature-thunks elpreload--path-thunks
                   elpreload--sans-thunks elpreload--basename-thunks
                   elpreload--handler-regexp elpreload--reg-current
                   elpreload--in-progress))
        (should-not (symbol-value v)))
      (should (eq (and elpreload--loaded-files t) watch)))))

(ert-deftest elpreload-test-require-and-load-advice-dispatch ()
  "`require' and `load' are served from memory, expire, or reach the original."
  (elpreload-test-with-registry
   ((ran nil)
    (rec (elpreload--reg "/adv/m.el" "/adv/m.el" '("/adv/m.el") '("/adv/m")
                         "m" '(elpreload-test-adv-feature) t
                         (list '(setq elpreload-test--adv-ran t)
                               '(provide 'elpreload-test-adv-feature))))
    (by-name (elpreload--reg "/adv/p.el" "/adv/p.el" '("/adv/p.el") '("/adv/p")
                             "p" nil t
                             (list '(setq elpreload-test--adv-ran 'p)
                                   '(provide 'elpreload-test-adv-byname))))
    (no-provide (elpreload--reg "/adv/n.el" "/adv/n.el" '("/adv/n.el") '("/adv/n")
                                "n" '(elpreload-test-adv-missing) t
                                (list '(setq elpreload-test--adv-ran t))))
    (calls nil)
    (orig (lambda (&rest args) (push args calls) 'orig-result)))
   (defvar elpreload-test--adv-ran)
   (setq elpreload-test--adv-ran nil)
   (unwind-protect
       (let ((history load-history))
         ;; A provided feature is returned and recorded in the load list.
         (let ((load-in-progress t) (current-load-list (list "f")))
           (should (eq (elpreload--require-short-circuit-advice orig 'ert) 'ert))
           (should (equal current-load-list '((require . ert) "f"))))
         (let ((load-in-progress nil) (current-load-list (list "f")))
           (should (eq (elpreload--require-short-circuit-advice orig 'ert) 'ert))
           (should (equal current-load-list '("f"))))
         (let ((load-in-progress t) (current-load-list nil))
           (elpreload--require-short-circuit-advice orig 'ert)
           (should-not current-load-list))
         (should-not calls)
         ;; A bundled feature runs its thunk and is not passed on.
         (let ((load-in-progress t) (current-load-list (list "f")))
           (should (eq (elpreload--require-short-circuit-advice
                        orig 'elpreload-test-adv-feature)
                       'elpreload-test-adv-feature))
           (should (equal (car current-load-list)
                          '(require . elpreload-test-adv-feature))))
         (should elpreload-test--adv-ran)
         (should-not calls)
         (setq load-history history)
         (setq features (delq 'elpreload-test-adv-feature features))
         ;; A file name is looked up by path, also without its suffix.
         (setq elpreload-test--adv-ran nil)
         (should (eq (elpreload--require-short-circuit-advice
                      orig 'elpreload-test-adv-byname "/adv/p.el")
                     'elpreload-test-adv-byname))
         (should (eq elpreload-test--adv-ran 'p))
         (setq load-history history)
         (setq features (delq 'elpreload-test-adv-byname features))
         (setq elpreload-test--adv-ran nil)
         (elpreload--require-short-circuit-advice
          orig 'elpreload-test-adv-byname "/adv/p")
         (should (eq elpreload-test--adv-ran 'p))
         (setq load-history history)
         (setq features (delq 'elpreload-test-adv-byname features))
         (should-not calls)
         ;; Lookup by file name, with and without a registered record.
         (setq elpreload-test--adv-ran nil)
         (elpreload--require-short-circuit-advice
          orig 'elpreload-test-adv-feature "/adv/m.el")
         (should elpreload-test--adv-ran)
         (setq load-history history)
         (setq features (delq 'elpreload-test-adv-feature features))
         (should (eq (elpreload--require-short-circuit-advice
                      orig 'elpreload-test-adv-unknown) 'orig-result))
         (should (equal (car calls) '(elpreload-test-adv-unknown nil nil)))
         (setq calls nil)
         (should (eq (elpreload--require-short-circuit-advice
                      orig 'elpreload-test-adv-unknown "/adv/unknown.el" t)
                     'orig-result))
         (should (equal (car calls) '(elpreload-test-adv-unknown "/adv/unknown.el" t)))
         ;; A module that does not provide the feature signals once.
         (setq calls nil)
         (should-error (elpreload--require-short-circuit-advice
                        orig 'elpreload-test-adv-missing)
                       :type 'error)
         (should-not calls)
         (setq load-history history)
         ;; `load': a bundled path is served, anything else is passed on.
         (setq elpreload-test--adv-ran nil)
         (should (eq (elpreload--load-short-circuit-advice orig "/adv/m.el" nil t) t))
         (should elpreload-test--adv-ran)
         (setq load-history history)
         (should (eq (elpreload--load-short-circuit-advice
                      orig "/adv/other.el" t t nil t)
                     'orig-result))
         (should (equal (car calls) '("/adv/other.el" t t nil t)))
         ;; After startup the advice removes itself and passes the call on.
         (setq calls nil)
         (let ((after-init-time (current-time)))
           (setq elpreload--in-after-init-hook t)
           (should (eq (elpreload--require-short-circuit-advice orig 'ert) 'ert))
           (should-not calls)
           (setq elpreload--in-after-init-hook nil)
           (should (eq (elpreload--require-short-circuit-advice
                        orig 'elpreload-test-adv-unknown "f" t)
                       'orig-result))
           (should (equal (car calls) '(elpreload-test-adv-unknown "f" t)))
           (setq calls nil)
           (should (eq (elpreload--load-short-circuit-advice orig "/adv/m.el" t nil t nil)
                       'orig-result))
           (should (equal (car calls) '("/adv/m.el" t nil t nil)))))
     (ignore rec no-provide by-name ran))))

(ert-deftest elpreload-test-expired-dispatch-removes-itself ()
  "After startup each entry point drops the tables and calls the original."
  (dolist (entry '(require load handler))
    (elpreload-test-with-registry
     ((rec (elpreload--reg "/ex2/m.el" "/ex2/m.el" '("/ex2/m.el") '("/ex2/m")
                           "m" '(elpreload-test-ex2) t
                           (list '(setq elpreload-test--ex2-ran t)
                                 '(provide 'elpreload-test-ex2))))
      (real (elpreload-test--write-file (expand-file-name "ex2/real.txt" sandbox) "x"))
      (calls nil)
      (orig (lambda (&rest args) (push args calls) 'orig-result)))
     (defvar elpreload-test--ex2-ran)
     (setq elpreload-test--ex2-ran nil
           elpreload--short-circuit-active t)
     (let ((after-init-time (current-time)))
       (pcase entry
         ('require
          (should (eq (elpreload--require-short-circuit-advice orig 'elpreload-test-ex2)
                      'orig-result))
          (should (equal (car calls) '(elpreload-test-ex2 nil nil))))
         ('load
          (should (eq (elpreload--load-short-circuit-advice orig "/ex2/m.el")
                      'orig-result))
          (should (equal (car calls) '("/ex2/m.el" nil nil nil nil))))
         ('handler
          (should (eq (elpreload--autoload-file-handler 'file-exists-p real) t))
          (should-not (elpreload--autoload-file-handler 'file-exists-p "/ex2/none.elc")))))
     (should-not elpreload-test--ex2-ran)
     (should-not elpreload--short-circuit-active)
     (should-not elpreload--path-thunks)
     (ignore rec))))

(ert-deftest elpreload-test-autoload-file-handler-operations ()
  "The `.elc' handler answers for bundled paths and passes the rest on."
  (elpreload-test-with-registry
   ((rec (elpreload--reg "/hd/m.elc" "/hd/m.elc" '("/hd/m.elc") '("/hd/m")
                         "m" nil t
                         (list '(setq elpreload-test--hd-ran t)) )))
   (defvar elpreload-test--hd-ran)
   (setq elpreload-test--hd-ran nil)
   (let ((real (elpreload-test--write-file (expand-file-name "hd/real.txt" sandbox) "x"))
         (history load-history))
     ;; Existence of a bundled path is claimed; others are asked of the file system.
     (should (eq (elpreload--autoload-file-handler 'file-exists-p "/hd/m.elc") t))
     (should (eq (elpreload--autoload-file-handler 'file-readable-p "/hd/m.el") t))
     (should (eq (elpreload--autoload-file-handler 'file-exists-p real) t))
     (should-not (elpreload--autoload-file-handler 'file-exists-p "/hd/none.elc"))
     ;; Directories are never claimed.
     (should-not (elpreload--autoload-file-handler 'file-directory-p sandbox))
     ;; A bundled source is not newer than its compiled file.
     (should-not (elpreload--autoload-file-handler
                  'file-newer-than-file-p "/hd/m.el" "/hd/m.elc"))
     (should (elpreload--autoload-file-handler
              'file-newer-than-file-p "/hd/m.elc" "/hd/m.el"))
     (let ((other (elpreload-test--write-file (expand-file-name "hd/other.txt" sandbox) "y")))
       (set-file-times real (time-add (current-time) 100))
       (should (elpreload--autoload-file-handler 'file-newer-than-file-p real other))
       (should-not (elpreload--autoload-file-handler 'file-newer-than-file-p other real))
       ;; Different libraries, even when both are bundled, are compared on disk.
       (should (elpreload--autoload-file-handler
                'file-newer-than-file-p real "/hd/m.elc")))
     ;; Loading a bundled path runs the thunk; another path is loaded normally.
     (should (eq (elpreload--autoload-file-handler 'load "/hd/m.elc") t))
     (should elpreload-test--hd-ran)
     (setq load-history history)
     (let ((lisp (elpreload-test--write-file (expand-file-name "hd/plain.el" sandbox)
                                             ";;; -*- lexical-binding: t -*-\n(setq elpreload-test--hd-plain 7)\n")))
       (defvar elpreload-test--hd-plain)
       (should (elpreload--autoload-file-handler 'load lisp nil t t))
       (should (= elpreload-test--hd-plain 7)))
     ;; Other operations reach the real implementation without our entry.
     (should (equal (elpreload--autoload-file-handler 'expand-file-name "x" "/y/")
                    "/y/x"))
     ;; After startup the handler removes the short circuit and passes through.
     (let ((after-init-time (current-time)))
       (should-not (elpreload--autoload-file-handler 'file-exists-p "/hd/m.elc"))))))

(ert-deftest elpreload-test-install-short-circuit-and-removal ()
  "Installing adds advice, handler and hooks; removing undoes exactly that."
  (elpreload-test-with-registry
   ((rec (elpreload--reg "/in/m.el" "/in/m.el" '("/in/m.el") nil nil nil t nil t)))
   (let ((file-name-handler-alist (list (cons "zzz" #'ignore)))
         (after-init-hook (list 'elpreload-test-dummy-a))
         (emacs-startup-hook (list 'elpreload-test-dummy-b)))
     (unwind-protect
         (progn
           ;; Empty tables or a finished startup install nothing.
           (let ((elpreload--path-thunks (make-hash-table :test #'equal)))
             (elpreload--install-short-circuit)
             (should-not elpreload--short-circuit-active))
           (let ((after-init-time (current-time)))
             (elpreload--install-short-circuit)
             (should-not elpreload--short-circuit-active))
           (should-not (advice-member-p #'elpreload--require-short-circuit-advice
                                        'require))
           ;; A regexp is required for the handler.
           (elpreload--install-short-circuit)
           (should elpreload--short-circuit-active)
           (should (advice-member-p #'elpreload--require-short-circuit-advice 'require))
           (should (advice-member-p #'elpreload--load-short-circuit-advice 'load))
           (should-not elpreload--handler-entry)
           (should (equal file-name-handler-alist (list (cons "zzz" #'ignore))))
           (elpreload--remove-short-circuit)
           (setq elpreload--handler-regexp "")
           (elpreload--install-short-circuit)
           (should-not elpreload--handler-entry)
           (elpreload--remove-short-circuit)
           ;; An earlier entry is dropped even when no new one is made.
           (setq elpreload--handler-entry (cons "old" #'ignore))
           (push elpreload--handler-entry file-name-handler-alist)
           (elpreload--init-registry "h" 1)
           (elpreload--reg "/in/m.el" "/in/m.el" '("/in/m.el") nil nil nil t nil t)
           (elpreload--install-short-circuit)
           (should-not elpreload--handler-entry)
           (should-not (assoc "old" file-name-handler-alist))
           (elpreload--remove-short-circuit)
           ;; With a regexp the handler entry is first in the alist; a second
           ;; install replaces it instead of adding another.
           (elpreload--init-registry "h" 1)
           (elpreload--reg "/in/m.el" "/in/m.el" '("/in/m.el") nil nil nil t nil t)
           (setq elpreload--handler-regexp "\\.elc\\'")
           (elpreload--install-short-circuit)
           (let ((first elpreload--handler-entry))
             (should (equal first (cons "\\.elc\\'" #'elpreload--autoload-file-handler)))
             (should (eq (car file-name-handler-alist) first))
             (elpreload--install-short-circuit)
             (should-not (memq first file-name-handler-alist))
             (should (= (length (cl-remove-if-not
                                 (lambda (e) (eq (cdr e) #'elpreload--autoload-file-handler))
                                 file-name-handler-alist))
                        1)))
           ;; Hook order: ours bracket other hooks by depth.
           (add-hook 'after-init-hook 'elpreload-test-dummy-first -99.5)
           (add-hook 'after-init-hook 'elpreload-test-dummy-last 100.5)
           (add-hook 'after-init-hook 'elpreload-test-dummy-mid 50)
           (add-hook 'emacs-startup-hook 'elpreload-test-dummy-c 50)
           (add-hook 'emacs-startup-hook 'elpreload-test-dummy-d 91)
           (elpreload--install-short-circuit)
           (let ((hooks (copy-sequence after-init-hook)))
             (should (< (cl-position 'elpreload--mark-after-init-start hooks)
                        (cl-position 'elpreload-test-dummy-first hooks)))
             (should (< (cl-position 'elpreload-test-dummy-mid hooks)
                        (cl-position 'elpreload--mark-after-init-end hooks)))
             (should (< (cl-position 'elpreload--mark-after-init-end hooks)
                        (cl-position 'elpreload-test-dummy-last hooks))))
           (let ((hooks (copy-sequence emacs-startup-hook)))
             (should (< (cl-position 'elpreload-test-dummy-c hooks)
                        (cl-position 'elpreload--remove-short-circuit hooks)))
             (should (< (cl-position 'elpreload--remove-short-circuit hooks)
                        (cl-position 'elpreload-test-dummy-d hooks))))
           ;; Removal restores advice, handler, hooks and the flag.
           (setq elpreload--in-after-init-hook t)
           (elpreload--remove-short-circuit)
           (should-not elpreload--short-circuit-active)
           (should-not elpreload--handler-entry)
           (should-not elpreload--in-after-init-hook)
           (should-not (advice-member-p #'elpreload--require-short-circuit-advice
                                        'require))
           (should-not (advice-member-p #'elpreload--load-short-circuit-advice 'load))
           (should-not (cl-find #'elpreload--autoload-file-handler
                                file-name-handler-alist :key #'cdr))
           (should-not (memq 'elpreload--mark-after-init-start after-init-hook))
           (should-not (memq 'elpreload--mark-after-init-end after-init-hook))
           (should-not elpreload--path-thunks)
           ;; An active dispatch drops its handler entry on removal.
           (elpreload--init-registry "h" 1)
           (elpreload--reg "/in/m.el" "/in/m.el" '("/in/m.el") nil nil nil t nil t)
           (setq elpreload--handler-regexp "\\.elc\\'")
           (elpreload--install-short-circuit)
           (should elpreload--handler-entry)
           (elpreload--remove-short-circuit)
           (should-not elpreload--handler-entry)
           (should-not (cl-find #'elpreload--autoload-file-handler
                                file-name-handler-alist :key #'cdr))
           ;; Without an active dispatch, removal leaves the tables alone.
           (elpreload--init-registry "h" 1)
           (elpreload--remove-short-circuit)
           (should (hash-table-p elpreload--path-thunks)))
       (elpreload--remove-short-circuit)))))

(ert-deftest elpreload-test-package-mutation-and-after-save-hooks ()
  "Package changes schedule a retrace; the save watcher installs once."
  (elpreload-test--with-sandbox
    (let ((package-alist (list (cons 'a 1)))
          (logs nil))
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
        ;; No change: no state is written; the value of the original is returned.
        (should (eq (elpreload--on-package-mutation-around
                     (lambda (&rest args) (should (equal args '(1 2))) 'same)
                     1 2)
                    'same))
        (should-not (elpreload--read-state))
        (should-not logs)
        ;; A change schedules a retrace and logs it.
        (should (eq (elpreload--on-package-mutation-around
                     (lambda () (push (cons 'b 2) package-alist) 'changed))
                    'changed))
        (should (eq (plist-get (elpreload--read-state) :state) 'retrace))
        (should (equal logs '("Package mutation detected; scheduling retrace on next startup")))))
    ;; `el-get' changes always schedule a retrace.
    (delete-file (elpreload--path "state.eld"))
    (let ((logs nil))
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
        (elpreload--on-el-get-mutation 'any 'args))
      (should (equal logs '("el-get mutation detected; scheduling retrace on next startup"))))
    (should (eq (plist-get (elpreload--read-state) :state) 'retrace))
    ;; The save watcher is attached once, and only when enabled.
    (let ((after-save-hook nil))
      (let ((elpreload-watch-after-save nil))
        (elpreload--install-after-save-hook)
        (should-not elpreload--after-save-hook-installed)
        (should-not (memq #'elpreload--on-after-save after-save-hook)))
      (let ((elpreload-watch-after-save t))
        (elpreload--install-after-save-hook)
        (should elpreload--after-save-hook-installed)
        (should (equal after-save-hook '(elpreload--on-after-save)))
        (setq after-save-hook nil)
        (elpreload--install-after-save-hook)
        (should-not after-save-hook)))))

(ert-deftest elpreload-test-quarantine-broken-bundle-details ()
  "A failing bundle is renamed and every in-memory trace of it is dropped."
  (elpreload-test--with-sandbox
    (let* ((bundle (elpreload-test--write-file (elpreload--path "preload.elc") "bad"))
           (logs nil) (warnings nil))
      (elpreload--init-registry "h" 1)
      (setq elpreload--loaded-files (make-hash-table)
            elpreload--bundle-manifest-hash "h"
            elpreload--bundle-file-count 4
            elpreload--short-circuit-active t)
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs)))
                ((symbol-function 'display-warning)
                 (lambda (&rest args) (push args warnings))))
        (elpreload--quarantine-broken-bundle bundle '(error "boom")))
      (should-not (file-exists-p bundle))
      (should (file-exists-p (concat bundle ".broken")))
      (should-not elpreload--loaded-files)
      (should-not elpreload--bundle-manifest-hash)
      (should (= elpreload--bundle-file-count 0))
      (should-not elpreload--path-thunks)
      (should-not elpreload--short-circuit-active)
      (should (eq elpreload--state 'broken))
      (should (equal (plist-get (elpreload--read-state) :last-error)
                     (format "%S" '(error "boom"))))
      (should (equal logs (list "Quarantined broken bundle after error: (error \"boom\")")))
      (should (equal (car warnings)
                     (list 'elpreload
                           "Bundle load failed; falling back to normal startup (see *elpreload-log*)."
                           :warning)))
      ;; Tables are cleared even when no dispatch was active.
      (elpreload--init-registry "h" 1)
      (setq elpreload--short-circuit-active nil)
      (cl-letf (((symbol-function 'display-warning) #'ignore)
                ((symbol-function 'elpreload--log) #'ignore))
        (elpreload--quarantine-broken-bundle bundle '(error "x")))
      (should-not elpreload--path-thunks)
      (should-not elpreload--feature-thunks)
      ;; Without a bundle file nothing is renamed and no rename failure is logged.
      (setq logs nil warnings nil)
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs)))
                ((symbol-function 'display-warning) #'ignore))
        (elpreload--quarantine-broken-bundle bundle '(error "again")))
      (should (= (length logs) 1))
      (should (string-prefix-p "Quarantined" (car logs))))))

(ert-deftest elpreload-test-status-and-schedule-next-boot ()
  "The status line and the next-boot request report what they did."
  (elpreload-test--with-sandbox
    (let ((messages nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (setq elpreload--state 'valid
              elpreload--bundle-file-count 12
              elpreload--load-time nil
              elpreload--short-circuit-count 3
              elpreload--skipped-count 2)
        (should (equal (elpreload-status)
                       "elpreload: state=valid modules=12 load=n/a short-circuit=3 skipped=2 file=absent"))
        (should (equal (car messages)
                       "elpreload: state=valid modules=12 load=n/a short-circuit=3 skipped=2 file=absent"))
        (elpreload-test--write-file (elpreload--path "preload.elc") "x")
        (setq elpreload--load-time 0.12345)
        (should (equal (elpreload-status)
                       "elpreload: state=valid modules=12 load=0.123s short-circuit=3 skipped=2 file=present"))
        (setq messages nil)
        (let ((logs nil))
          (cl-letf (((symbol-function 'elpreload--log)
                     (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
            (should (eq (elpreload-rebuild-on-next-boot) t))
            (should (equal logs '("Scheduled retrace and rebuild on next startup")))))
        (should (equal messages
                       '("elpreload: scheduled rebuild on next startup (state=retrace)")))
        (should (eq (plist-get (elpreload--read-state) :state) 'retrace))
        ;; An unsafe directory is refused before anything is written.
        (let* ((target (expand-file-name "real/" sandbox))
               (link (expand-file-name "evil" sandbox)))
          (make-directory target t)
          (make-symbolic-link target link)
          (let ((elpreload-directory link))
            (should-error (elpreload-rebuild-on-next-boot)
                          :type 'elpreload-unsafe-directory-error))
          (should-not (file-exists-p (expand-file-name "state.eld" target))))))))

;;;; 16. Bundle emission details (whole-file mutation survivors)

(ert-deftest elpreload-test-emit-bundle-registration-details ()
  "The emitted bundle registers keys, features, flags and split forms exactly."
  (elpreload-test--with-sandbox
    (let* ((d (expand-file-name "em/" sandbox))
           (src (lambda (name &optional lexical)
                  (elpreload-test--write-file
                   (expand-file-name name d)
                   (if lexical ";;; x -*- lexical-binding: t -*-\n(x)\n" "(x)\n"))))
           (solo (funcall src "solo.el" t))
           (dup-a (funcall src "a/dup.el"))
           (dup-b (funcall src "b/dup.el"))
           (gz (funcall src "z.el.gz"))
           (tok (funcall src "tok.el"))
           (empty (funcall src "empty.el"))
           (split (funcall src "split.el"))
           (circ (funcall src "circ.el"))
           (head (concat ";ELC" (string emacs-major-version 0 0 0)
                         "\n;;; Compiled\n;;; in Emacs version " emacs-version "\n"))
           (raw (lambda (body) (encode-coding-string (concat head body) 'utf-8)))
           (entries
            (list (list :source solo :loaded (concat d "solo.elc")
                        :raw (funcall raw "(setq elpreload-test--em-1 1) ; no newline")
                        :aliases (list (concat d "alias.el")) :features '(solo-f))
                  (list :source dup-a :loaded dup-a :raw (funcall raw "(a)\n"))
                  (list :source dup-b :loaded dup-b :raw (funcall raw "(b)\n"))
                  (list :source gz :loaded gz :raw (funcall raw "(z)\n"))
                  (list :source tok :loaded (concat d "tok.elc")
                        :raw (funcall raw "(defvar elpreload-test--tok #$)\n"))
                  (list :source empty :loaded empty :raw (funcall raw "\n\n"))
                  (list :source split :loaded split
                        :raw (funcall raw "(setq a1 '#1=(x . #1#))\n(setq a2 '#2=(y . #2#))\n"))
                  (list :source circ :loaded circ
                        :raw (funcall raw "(setq c1 '#1=(x . #1#))\n(setq c2 1)\n"))))
           (manifest (list :manifest-hash "mh-1" :context '(gnu/linux tty)))
           (bundle (expand-file-name "out.elc" d))
           (print-length 1) (print-level 1) (print-circle t))
      (elpreload-build--emit-bundle bundle entries manifest)
      (let ((text (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally bundle)
                    (buffer-string))))
        ;; The header is the leading comment block of the first module only.
        (should (string-prefix-p (concat head "(unless (and (boundp 'elpreload-format-version)") text))
        ;; A `#$' token gets its `load-file-name' binding, once.
        (should (= (length (split-string text "(setq load-file-name " t)) 2))
        ;; A comment at the end of a body does not swallow the closing parens.
        (should (string-match-p "no newline\n))" text)))
      ;; Load the bundle into fresh tables (the context tag is accepted).
      (let ((print-length nil) (print-level nil) (print-circle nil))
        (elpreload--init-registry "x" 1)
        (cl-letf (((symbol-function 'elpreload--current-context)
                   (lambda () '(gnu/linux tty))))
          (load bundle nil t t)))
      (should (equal elpreload--bundle-manifest-hash "mh-1"))
      (should (= elpreload--bundle-file-count 8))
      (should-not elpreload--reg-current)
      ;; Handler regexp covers compiled names only.
      (should (string-match-p elpreload--handler-regexp (concat d "solo.elc")))
      (should-not (string-match-p elpreload--handler-regexp (concat d "alias.elc")))
      (should (string-match-p elpreload--handler-regexp (concat d "z.elc")))
      (should-not (string-match-p elpreload--handler-regexp (concat d "solo.el")))
      ;; Exact and stripped keys, with aliases and without `.gz'.
      (dolist (k (list solo (concat d "solo.elc") (concat d "alias.el")
                       gz (concat d "z.el") (concat d "tok.elc")))
        (should (gethash (elpreload--normalize-path k) elpreload--path-thunks)))
      (dolist (k (list (concat d "solo") (concat d "alias") (concat d "z")
                       (concat d "tok")))
        (should (gethash (elpreload--normalize-path k) elpreload--sans-thunks)))
      ;; Only an unambiguous library name is registered.
      (should (gethash "solo" elpreload--basename-thunks))
      (should (gethash "tok" elpreload--basename-thunks))
      (should (gethash "z" elpreload--basename-thunks))
      (should-not (gethash "dup" elpreload--basename-thunks))
      (should (eq (gethash 'solo-f elpreload--feature-thunks)
                  (gethash "solo" elpreload--basename-thunks)))
      ;; Lexical flag follows the source header; an empty body has no forms.
      (should (eq (aref (gethash "solo" elpreload--basename-thunks) 2) t))
      (should-not (aref (gethash "tok" elpreload--basename-thunks) 2))
      (should-not (aref (gethash "empty" elpreload--basename-thunks) 3))
      (should (equal (aref (gethash "solo" elpreload--basename-thunks) 3)
                     '((setq elpreload-test--em-1 1))))
      ;; Two circular forms are split; one circular form among others is not.
      (should (= (length (aref (gethash "split" elpreload--basename-thunks) 3)) 2))
      (should (= (length (aref (gethash "circ" elpreload--basename-thunks) 3)) 2)))))

;;;; 17. Build lock, clean and the build worker (whole-file mutation survivors)

(ert-deftest elpreload-test-acquire-lock-details ()
  "The lock records its owner, recovers stale locks and refuses live ones."
  (elpreload-test--with-sandbox
    (let ((lock (elpreload-build--lock-file))
          (logs nil))
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
        ;; The directory is created; the lock names this process.
        (should-not (file-directory-p elpreload-directory))
        (should (eq (elpreload-build--acquire-lock) t))
        (let ((data (elpreload--read-sexp-file lock)))
          (should (= (plist-get data :pid) (emacs-pid)))
          (should (equal (plist-get data :host) (system-name)))
          (should (floatp (plist-get data :created-at))))
        ;; A second request while the owner lives fails and names the owner.
        (let ((err (should-error (elpreload-build--acquire-lock)
                                 :type 'elpreload-lock-error)))
          (should (equal (cdr err)
                         (list "Another elpreload build is already running"
                               (emacs-pid)))))
        ;; An invalid timeout falls back to 300 s: a lock aged 200 s stays valid.
        (let ((elpreload-build-timeout-seconds -1))
          (elpreload--write-sexp-atomic
           lock (list :pid (emacs-pid) :created-at (- (float-time) 200)
                      :host (system-name)))
          (should-error (elpreload-build--acquire-lock) :type 'elpreload-lock-error))
        (setq logs nil)
        ;; A stale lock is moved aside and replaced; nothing is left behind.
        (elpreload--write-sexp-atomic
         lock (list :pid #x7ffffff0 :created-at (- (float-time) 5) :host (system-name)))
        (should (eq (elpreload-build--acquire-lock) t))
        (should (= (plist-get (elpreload--read-sexp-file lock) :pid) (emacs-pid)))
        (should (equal logs '("Recovered stale build.lock")))
        (should-not (directory-files elpreload-directory nil "\\.stale\\."))
        ;; A lock that cannot be moved aside is reported.
        (elpreload--write-sexp-atomic
         lock (list :pid #x7ffffff0 :created-at (- (float-time) 5) :host (system-name)))
        (cl-letf (((symbol-function 'rename-file)
                   (lambda (&rest _) (signal 'file-error '("denied")))))
          (let ((err (should-error (elpreload-build--acquire-lock)
                                   :type 'elpreload-lock-error)))
            (should (equal (cadr err) "Could not recover stale lock"))))
        ;; A lock that vanishes while being moved leaves a failure after two tries.
        (cl-letf (((symbol-function 'rename-file)
                   (lambda (&rest _) (signal 'file-missing '("gone")))))
          (let ((err (should-error (elpreload-build--acquire-lock)
                                   :type 'elpreload-lock-error)))
            (should (equal (cadr err) "Failed to acquire build.lock")))))
      ;; An unsafe directory is refused before anything is written.
      (let* ((target (expand-file-name "real/" sandbox))
             (link (expand-file-name "evil" sandbox)))
        (make-directory target t)
        (make-symbolic-link target link)
        (let ((elpreload-directory link))
          (should-error (elpreload-build--acquire-lock)
                        :type 'elpreload-unsafe-directory-error))
        (should-not (file-exists-p (expand-file-name "build.lock" target)))))))

(ert-deftest elpreload-test-release-lock-ownership ()
  "Only a regular lock file owned by this process is removed."
  (elpreload-test--with-sandbox
    (let ((lock (elpreload-build--lock-file)))
      ;; No lock: nothing happens.
      (should-not (elpreload-build--release-lock))
      ;; Foreign owner: kept.
      (elpreload--write-sexp-atomic lock (list :pid 1 :created-at (float-time)))
      (elpreload-build--release-lock)
      (should (file-exists-p lock))
      ;; Unreadable content: kept.
      (elpreload-test--write-file lock "garbage (")
      (elpreload-build--release-lock)
      (should (file-exists-p lock))
      ;; Own lock: removed.
      (elpreload--write-sexp-atomic lock (list :pid (emacs-pid) :created-at (float-time)))
      (elpreload-build--release-lock)
      (should-not (file-exists-p lock))
      ;; A symbolic link is never followed, even when its target is ours.
      (let ((target (expand-file-name "target.lock" elpreload-directory)))
        (elpreload--write-sexp-atomic target (list :pid (emacs-pid)))
        (make-symbolic-link target lock)
        (elpreload-build--release-lock)
        (should (file-exists-p target))
        (should (file-symlink-p lock))))))

(ert-deftest elpreload-test-clean-removes-only-artifacts ()
  "Clean deletes the artifacts, resets state and refuses while a build is active."
  (elpreload-test--with-sandbox
    (let* ((dir elpreload-directory)
           (artifact (lambda (name)
                       (elpreload-test--write-file (expand-file-name name dir) "x")))
           (keep (funcall artifact "keep.txt"))
           (old-temp (funcall artifact "old.tmp.123"))
           (logs nil) (messages nil))
      (dolist (n '("preload.elc" "preload.elc.broken" "manifest.eld" "state.eld"))
        (funcall artifact n))
      (funcall artifact "cache/29.3/a.elc")
      (set-file-times old-temp (time-subtract (current-time) 100000))
      ;; A stale lock does not block cleaning and is removed.
      (elpreload--write-sexp-atomic
       (elpreload-build--lock-file)
       (list :pid #x7ffffff0 :created-at (- (float-time) 5) :host (system-name)))
      (setq elpreload--state 'valid
            elpreload--loaded-files (make-hash-table)
            elpreload--bundle-manifest-hash "h"
            elpreload--bundle-file-count 3
            elpreload--load-time 0.5
            elpreload--short-circuit-active t
            elpreload--path-thunks (make-hash-table)
            elpreload--debounce-timer (run-with-timer 1000 nil #'ignore)
            elpreload--idle-timer (run-with-timer 1000 nil #'ignore))
      (let ((debounce elpreload--debounce-timer) (idle elpreload--idle-timer))
        (cl-letf (((symbol-function 'elpreload--log)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) logs)))
                  ((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
          (should (eq (elpreload-clean) t)))
        (should-not (memq debounce timer-list))
        (should-not (memq idle timer-list)))
      (should (equal (sort (directory-files dir nil "\\`[^.]") #'string<)
                     '("keep.txt")))
      (should (file-exists-p keep))
      (should (eq elpreload--state 'missing))
      (dolist (v '(elpreload--loaded-files elpreload--bundle-manifest-hash
                   elpreload--load-time elpreload--debounce-timer
                   elpreload--idle-timer elpreload--short-circuit-active
                   elpreload--path-thunks))
        (should-not (symbol-value v)))
      (should (= elpreload--bundle-file-count 0))
      (should (equal logs (list (format "Cleaned elpreload artifacts under %s" dir))))
      (should (equal messages '("elpreload: cleaned")))
      ;; Links are not followed: a link named like an artifact, and a link to
      ;; a cache directory elsewhere, stay in place with their targets.
      (let* ((elsewhere (expand-file-name "elsewhere/" sandbox))
             (target (elpreload-test--write-file (expand-file-name "t.eld" elsewhere) "x")))
        (make-symbolic-link target (expand-file-name "state.eld" dir))
        (make-symbolic-link elsewhere (expand-file-name "cache" dir))
        (elpreload-clean)
        (should (file-exists-p target))
        (should (file-symlink-p (expand-file-name "state.eld" dir)))
        (should (file-symlink-p (expand-file-name "cache" dir)))))))

(ert-deftest elpreload-test-clean-refuses-while-busy ()
  "Clean refuses during a build, with a live lock owner or a running process."
  (elpreload-test--with-sandbox
    (let ((lock (elpreload-build--lock-file))
          (artifact (elpreload-test--write-file (elpreload--path "state.eld") "x")))
      ;; State `building'.
      (setq elpreload--state 'building)
      (let ((err (should-error (elpreload-clean) :type 'elpreload-lock-error)))
        (should (equal (cadr err) "Cannot clean while elpreload build is active")))
      (setq elpreload--state 'valid)
      ;; A running build process.
      (let ((proc (start-process "elpreload-test-sleeper" nil "sleep" "30")))
        (unwind-protect
            (progn
              (setq elpreload--build-process proc)
              (should-error (elpreload-clean) :type 'elpreload-lock-error))
          (delete-process proc)))
      ;; A finished process object does not block.
      (let ((proc (start-process "elpreload-test-quick" nil "true")))
        (while (process-live-p proc) (accept-process-output proc 0.1))
        (setq elpreload--build-process proc)
        (should (file-exists-p artifact))
        (should (eq (elpreload-clean) t))
        (should-not (file-exists-p artifact)))
      (setq elpreload--build-process nil)
      ;; A lock of a live owner (this process) blocks and names the owner.
      (elpreload-test--write-file artifact "x")
      (elpreload--write-sexp-atomic
       lock (list :pid (emacs-pid) :created-at (float-time) :host (system-name)))
      (let ((err (should-error (elpreload-clean) :type 'elpreload-lock-error)))
        (should (equal (cdr err)
                       (list "Cannot clean while another elpreload build holds build.lock"
                             (emacs-pid)))))
      (should (file-exists-p artifact))
      ;; An invalid timeout falls back to 300 s: a lock aged 200 s still blocks.
      (let ((elpreload-build-timeout-seconds -1))
        (elpreload--write-sexp-atomic
         lock (list :pid (emacs-pid) :created-at (- (float-time) 200)
                    :host (system-name)))
        (should-error (elpreload-clean) :type 'elpreload-lock-error)
        (should (file-exists-p artifact)))
      ;; A symbolic link named build.lock is not examined.
      (delete-file lock)
      (let ((target (elpreload-test--write-file
                     (expand-file-name "other.lock" sandbox)
                     (format "(:pid %d :created-at %f :host %S)" (emacs-pid)
                             (float-time) (system-name)))))
        (make-symbolic-link target lock)
        (should (eq (elpreload-clean) t))
        (should (file-exists-p target))))))

(ert-deftest elpreload-test-emit-bundle-header-and-key-sources ()
  "Header cut, names without `:loaded', and keys from each path variant."
  (elpreload-test--with-sandbox
    (let* ((d (file-truename (expand-file-name "em2/" sandbox)))
           (mk (lambda (name) (elpreload-test--write-file (expand-file-name name d) "(x)\n")))
           (src-link (expand-file-name "s/srclnk.el" d))
           (loaded-link (expand-file-name "q/lnk.el" d))
           (plain (funcall mk "p/src-name.el"))
           (src-target (funcall mk "s/srctgt.el"))
           (loaded-target (funcall mk "q/tgt.el"))
           (alone (funcall mk "alone-src.el"))
           (bundle (expand-file-name "out2.elc" d))
           (magic (concat ";ELC" (string emacs-major-version 0 0 0) "\n"))
           (hdr1 (concat magic ";;; Compiled\n"))
           (hdr (concat hdr1 ";;; in Emacs version " emacs-version "\n"))
           (entries
            (list (list :source plain :loaded (expand-file-name "r/loaded-name.elc" d)
                        :raw (concat hdr "(a)\n"))
                  (list :source src-link :loaded loaded-link :raw (concat hdr "(b)\n"))
                  (list :source alone :raw (concat hdr "(c)\n"))))
           (manifest (list :manifest-hash "h2" :context (elpreload--current-context))))
      (make-symbolic-link src-target src-link)
      (make-symbolic-link loaded-target loaded-link)
      ;; Only the leading comment block is copied as the header: here a
      ;; single comment line is followed directly by code.
      (elpreload-build--emit-bundle
       bundle (list (list :source plain :raw (concat hdr1 "(a)\n"))) manifest)
      (let ((text (with-temp-buffer (set-buffer-multibyte nil)
                                    (insert-file-contents-literally bundle)
                                    (buffer-string))))
        (should (string-prefix-p (concat hdr1 "(unless (and (boundp") text)))
      ;; Keys: every spelling of both paths, and a name from `:source' alone.
      (delete-file bundle)
      (elpreload-build--emit-bundle bundle entries manifest)
      (elpreload--init-registry "x" 1)
      (load bundle nil t t)
      (dolist (k (list "p/src-name" "r/loaded-name" "s/srclnk" "q/lnk" "s/srctgt"
                       "q/tgt" "alone-src"))
        (should (gethash (elpreload--normalize-path (expand-file-name k d))
                         elpreload--sans-thunks)))
      (should (gethash "alone-src" elpreload--basename-thunks))
      (should (gethash "loaded-name" elpreload--basename-thunks))
      (should (gethash "lnk" elpreload--basename-thunks)))))

(ert-deftest elpreload-test-worker-main-environment ()
  "The batch worker reads its directory and limits from the environment."
  (elpreload-test--with-sandbox
    (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
           (lib-dir (file-name-directory (locate-library "elpreload-build")))
           (src-dir (expand-file-name "wsrc/" sandbox))
           (ok (elpreload-test--lisp src-dir "twk-ok" "(defun twk-ok () 1)"))
           (bad (elpreload-test--lisp src-dir "twk-bad"
                                      "(eval-when-compile (error \"boom\"))"))
           (home (expand-file-name "home/" sandbox)))
      (make-directory home t)
      (cl-flet ((run (&rest env)
                  ;; Fresh cache and manifest for every run.
                  (ignore-errors (delete-directory (elpreload--path "cache") t))
                  (elpreload-test--make-manifest (list ok bad))
                  (let* ((err-file (make-temp-file "twk-err"))
                         (process-environment
                          (append (list (format "HOME=%s" home)) env process-environment))
                         (code nil)
                         (out (with-temp-buffer
                                (setq code (call-process
                                            emacs-bin nil (list t err-file) nil
                                            "-Q" "--batch" "-L" lib-dir
                                            "-l" "elpreload-build"
                                            "-f" "elpreload-build--worker-main"))
                                (buffer-string)))
                         (err (with-temp-buffer (insert-file-contents err-file)
                                                (buffer-string))))
                    (delete-file err-file)
                    (list code out err))))
        (let ((dir-env (format "ELPRELOAD_DIR=%s" elpreload-directory)))
          ;; Defaults: one of two files fails, above the 10 % limit.
          (let ((r (run dir-env)))
            (should (= (nth 0 r) 1))
            (should (string-match-p "ELPRELOAD_ERR (elpreload-build-error \"Compile failure ratio exceeded (1/2)\")"
                                    (nth 2 r))))
          ;; The ratio, as a number, is honored; text is ignored.
          (let ((r (run dir-env "ELPRELOAD_MAX_FAILURE_RATIO=1.0")))
            (should (= (nth 0 r) 0))
            (should (string-match-p "\\`ELPRELOAD_OK (:bundled 1 :nobc 0 :errors 1 " (nth 1 r))))
          (let ((r (run dir-env "ELPRELOAD_MAX_FAILURE_RATIO=abc")))
            (should (= (nth 0 r) 1)))
          ;; The file limit.
          (let ((r (run dir-env "ELPRELOAD_MAX_FAILURE_RATIO=1.0" "ELPRELOAD_MAX_FILES=1")))
            (should (= (nth 0 r) 0))
            (should (string-match-p ":bundled 1 :nobc 0 :errors 0 " (nth 1 r))))
          (let ((r (run dir-env "ELPRELOAD_MAX_FAILURE_RATIO=1.0" "ELPRELOAD_MAX_FILES=x")))
            (should (string-match-p ":errors 1 " (nth 1 r))))
          ;; The size limit leaves nothing to compile.
          (let ((r (run dir-env "ELPRELOAD_MAX_FAILURE_RATIO=1.0"
                        "ELPRELOAD_MAX_FILE_BYTES=20")))
            (should (= (nth 0 r) 1))
            (should (string-match-p "Zero compilable targets" (nth 2 r))))
          (let ((r (run dir-env "ELPRELOAD_MAX_FAILURE_RATIO=1.0"
                        "ELPRELOAD_MAX_FILE_BYTES=big")))
            (should (= (nth 0 r) 0))))
        ;; An empty directory variable does not select the empty directory.
        (let ((r (run "ELPRELOAD_DIR=")))
          (should (= (nth 0 r) 1))
          (should (string-match-p "Missing or invalid manifest.eld" (nth 2 r))))))))

;;;; 18. Build driver results, errors and cleanup (whole-file mutation survivors)

(defun elpreload-test--build-error-message (thunk)
  "Return the message of the `elpreload-build-error' signaled by THUNK."
  (let ((err (should-error (funcall thunk) :type 'elpreload-build-error)))
    (cadr err)))

(ert-deftest elpreload-test-execute-build-manifest-errors ()
  "Invalid manifests and empty results are reported with their own message."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "eb/" sandbox))
           (ok (elpreload-test--lisp dir "teb-ok" "(defun teb-ok () 1)"))
           (bad (elpreload-test--lisp dir "teb-bad" "(eval-when-compile (error \"boom\"))"))
           (build (lambda () (elpreload-build--execute-build)))
           (write (lambda (m) (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") m))))
      (let ((msg (elpreload-test--build-error-message build)))
        (should (equal msg "Missing or invalid manifest.eld")))
      (dolist (m (list (list :format-version 999 :modules (list))
                       (list :format-version elpreload-format-version :modules "text")
                       'not-a-plist))
        (funcall write m)
        (should (equal (elpreload-test--build-error-message build)
                       "Missing or invalid manifest.eld")))
      (funcall write (list :format-version elpreload-format-version :modules nil))
      (should (equal (elpreload-test--build-error-message build)
                     "No modules in manifest"))
      ;; Every file too large or unreadable: nothing to compile.
      (let ((elpreload-max-file-bytes 5))
        (elpreload-test--make-manifest (list ok))
        (should (equal (elpreload-test--build-error-message build)
                       "Zero compilable targets")))
      ;; Every attempt fails but the ratio allows it: nothing was produced.
      (let ((elpreload-max-failure-ratio 1.0))
        (elpreload-test--make-manifest (list bad))
        (should (equal (elpreload-test--build-error-message build)
                       "No compiled entries produced")))
      ;; One of two failing is above the default limit.
      (elpreload-test--make-manifest (list ok bad))
      (should (equal (elpreload-test--build-error-message build)
                     "Compile failure ratio exceeded (1/2)"))
      ;; A missing file counts as a failed attempt.
      (let ((elpreload-max-failure-ratio 1.0)
            (missing (expand-file-name "gone.el" dir)))
        (elpreload-test--make-manifest (list ok))
        (let ((m (elpreload--read-sexp-file (elpreload--path "manifest.eld"))))
          (funcall write (plist-put m :modules
                                    (append (plist-get m :modules)
                                            (list (list :source missing :loaded missing
                                                        :mtime 0.0 :size 0))))))
        (let ((res (elpreload-build--execute-build)))
          (should (= (plist-get res :bundled) 1))
          (should (= (plist-get res :errors) 1)))))))

(ert-deftest elpreload-test-execute-build-limits-and-load-path ()
  "File count and size limits, their defaults, and manifest load paths."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ebl/" sandbox))
           (a (elpreload-test--lisp dir "tebl-a" "(defun tebl-a () 1)"))
           (b (elpreload-test--lisp dir "tebl-b" "(defun tebl-b () 1)"))
           (logs nil))
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
        ;; More modules than the limit: the first ones are built and it is logged.
        (elpreload-test--make-manifest (list a b))
        (let ((elpreload-max-files 1))
          (should (= (plist-get (elpreload-build--execute-build) :bundled) 1)))
        (should (member "Truncating manifest modules to 1" logs))
        (setq logs nil)
        ;; Exactly as many as the limit: no cut.
        (elpreload-test--make-manifest (list a b))
        (let ((elpreload-max-files 2))
          (should (= (plist-get (elpreload-build--execute-build) :bundled) 2)))
        (should-not (member "Truncating manifest modules to 2" logs))
        ;; Invalid limits fall back to their defaults (500 files, 10 MiB).
        (elpreload-test--make-manifest (list a b))
        (let ((elpreload-max-files -1) (elpreload-max-file-bytes -1))
          (should (= (plist-get (elpreload-build--execute-build) :bundled) 2)))
        ;; A file of exactly the size limit is accepted, one byte more is not.
        (let* ((size (plist-get (elpreload-build--file-stat a) :size))
               (elpreload-max-failure-ratio 1.0))
          (elpreload-test--make-manifest (list a b))
          (let ((elpreload-max-file-bytes size))
            (should (= (plist-get (elpreload-build--execute-build) :bundled) 2)))
          (elpreload-test--make-manifest (list a b))
          (let ((elpreload-max-file-bytes (1- size)))
            (should (equal (elpreload-test--build-error-message
                            #'elpreload-build--execute-build)
                           "Zero compilable targets")))))
      ;; The manifest's load path is added once; only strings count.
      (let ((load-path (list "/already"))
            (m (elpreload-test--make-manifest (list a))))
        (elpreload--write-sexp-atomic
         (elpreload--path "manifest.eld")
         (plist-put m :load-path (list "/new-one" "/already" 5 "/new-two")))
        (elpreload-build--execute-build)
        (should (equal load-path '("/new-one" "/new-two" "/already")))))))

(ert-deftest elpreload-test-execute-build-source-less-elc ()
  "A compiled file without source is bundled as it is when it is valid."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ebe/" sandbox))
           (ok (elpreload-test--lisp dir "tebe-ok" "(defun tebe-ok () 1)"))
           (hdr (concat ";ELC" (string emacs-major-version 0 0 0)
                        "\n;;; Compiled\n;;; in Emacs version " emacs-version "\n"))
           (good (elpreload-test--write-file
                  (expand-file-name "tebe-pre.elc" dir)
                  (encode-coding-string (concat hdr "(defun tebe-pre () 7)\n") 'utf-8)))
           (dynamic (elpreload-test--write-file
                     (expand-file-name "tebe-dyn.elc" dir)
                     (encode-coding-string (concat hdr "#@10 abcdefghij\n") 'utf-8)))
           (logs nil))
      (let* ((m (elpreload-test--make-manifest (list ok good dynamic)))
             (mods (mapcar (lambda (mod)
                             (if (equal (plist-get mod :source) good)
                                 (list :source good :loaded nil :aliases '("/al")
                                       :features '(tebe-pre-feature)
                                       :mtime (plist-get mod :mtime)
                                       :size (plist-get mod :size))
                               mod))
                           (plist-get m :modules))))
        (elpreload--write-sexp-atomic (elpreload--path "manifest.eld")
                                      (plist-put m :modules mods)))
      (cl-letf (((symbol-function 'elpreload--log)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
        (let ((res (elpreload-build--execute-build)))
          (should (= (plist-get res :bundled) 2))
          (should (= (plist-get res :errors) 0))))
      (should (cl-some (lambda (l) (string-prefix-p "Skipping source-less .elc" l)) logs))
      (let* ((mods (plist-get (elpreload--read-sexp-file (elpreload--path "manifest.eld"))
                              :modules))
             (pre (cl-find good mods :key (lambda (x) (plist-get x :source)) :test #'equal)))
        (should (= (length mods) 2))
        (should (equal (plist-get pre :aliases) '("/al")))
        (should (equal (plist-get pre :features) '(tebe-pre-feature)))
        (should-not (plist-get pre :loaded))
        (should (> (plist-get pre :size) 0))
        (should (floatp (plist-get pre :mtime))))
      ;; The bundle registers it under its own path.
      (elpreload--init-registry "x" 1)
      (load (elpreload--path "preload.elc") nil t t)
      (should (gethash (elpreload--normalize-path good) elpreload--path-thunks))
      (should (gethash 'tebe-pre-feature elpreload--feature-thunks)))))

(ert-deftest elpreload-test-execute-build-edit-during-compile ()
  "A source edited while it compiles is compiled again; a second edit marks stale."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ebd/" sandbox))
           (a (elpreload-test--lisp dir "tebd-a" "(defun tebd-a () 1)"))
           (edits 0)
           (limit 1)
           (spy (lambda (src &rest _)
                  (when (and (equal src a) (< edits limit))
                    (setq edits (1+ edits))
                    (with-temp-buffer
                      (insert-file-contents src)
                      (goto-char (point-max))
                      (insert (format ";; edit %d\n" edits))
                      (write-region nil nil src nil 'silent))
                    (set-file-times src (time-add (current-time) (* 10 edits)))))))
      (elpreload-test--make-manifest (list a))
      (advice-add 'elpreload-build--compile-one-to-cache :before spy)
      (unwind-protect
          (progn
            ;; One edit: the retry sees the final state.
            (let ((res (elpreload-build--execute-build)))
              (should (= edits 1))
              (should-not (plist-get res :stale))
              (should (eq (plist-get (elpreload--read-state) :state) 'valid))
              (let ((mod (car (plist-get (elpreload--read-sexp-file
                                          (elpreload--path "manifest.eld"))
                                         :modules))))
                (should (= (plist-get mod :size)
                           (plist-get (elpreload-build--file-stat a) :size)))))
            ;; An edit during the retry as well: stale.
            (setq edits 0 limit 2)
            (ignore-errors (delete-directory (elpreload--cache-dir) t))
            (elpreload-test--make-manifest (list a))
            (let ((res (elpreload-build--execute-build)))
              (should (= edits 2))
              (should (eq (plist-get res :stale) t))
              (should (eq (plist-get (elpreload--read-state) :state) 'stale))))
        (advice-remove 'elpreload-build--compile-one-to-cache spy)))))

(ert-deftest elpreload-test-execute-build-outputs-and-cleanup ()
  "A build records its state, collects old cache files and removes temp files."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ebo/" sandbox))
           (a (elpreload-test--lisp dir "tebo-a" "(defun tebo-a () 1)")))
      (elpreload-test--make-manifest (list a))
      (let* ((cache (elpreload--cache-dir))
             (junk (elpreload-test--write-file (expand-file-name "junk.elc" cache) "x"))
             (old-temp (elpreload-test--write-file
                        (elpreload--path "left.tmp.5") "x")))
        (set-file-times old-temp (time-subtract (current-time) 100000))
        (let ((res (elpreload-build--execute-build)))
          (should (equal (sort (cl-loop for (k v) on res by #'cddr
                                        collect k)
                               #'string<)
                         '(:bundled :errors :macro-excluded :manifest-hash :nobc :stale)))
          (should (= (plist-get res :bundled) 1))
          (should (= (plist-get res :nobc) 0))
          (should-not (plist-get res :macro-excluded))
          (let ((st (elpreload--read-state)))
            (should (eq (plist-get st :state) 'valid))
            (should (equal (plist-get st :manifest-hash) (plist-get res :manifest-hash)))
            (should (= (plist-get st :auto-rebuild-attempts) 0))))
        (should-not (file-exists-p junk))
        (should-not (file-exists-p old-temp))
        (should (file-exists-p (elpreload--path "preload.elc")))
        (should-not (directory-files (elpreload--path ".") nil "\\.tmp\\.[0-9]+\\.[0-9]+\\'")))
      ;; A bundle that fails verification is refused and its temp file removed.
      (let ((before (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally (elpreload--path "preload.elc"))
                      (buffer-string))))
        (dolist (content '("" ";ELC"))
          (cl-letf (((symbol-function 'elpreload-build--emit-bundle)
                     (lambda (tmp &rest _)
                       (let ((coding-system-for-write 'no-conversion))
                         (write-region content nil tmp nil 'silent)))))
            (should (equal (elpreload-test--build-error-message
                            #'elpreload-build--execute-build)
                           "Generated preload.elc failed verification"))))
        ;; A 64-byte file is too short, a longer one with a bad header fails.
        (cl-letf (((symbol-function 'elpreload-build--emit-bundle)
                   (lambda (tmp &rest _)
                     (let ((coding-system-for-write 'no-conversion))
                       (write-region (make-string 100 ?x) nil tmp nil 'silent)))))
          (should (equal (elpreload-test--build-error-message
                          #'elpreload-build--execute-build)
                         "Generated preload.elc failed verification")))
        (should-not (directory-files (elpreload--path ".") nil "\\.tmp\\.[0-9]+\\.[0-9]+\\'"))
        (should (equal (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally (elpreload--path "preload.elc"))
                         (buffer-string))
                       before))))))

;;;; 19. Boot, trace end, build processes and rebuild control (whole-file mutation survivors)

(defun elpreload-test--logging (thunk)
  "Call THUNK with `elpreload--log' recording; return the list of messages."
  (let ((logs nil))
    (cl-letf (((symbol-function 'elpreload--log)
               (lambda (fmt &rest args) (push (apply #'format fmt args) logs))))
      (funcall thunk))
    (nreverse logs)))

(defun elpreload-test--built-bundle (sandbox)
  "Build a one-module bundle under SANDBOX and return its source path."
  (let* ((src (elpreload-test--lisp (expand-file-name "bt/" sandbox) "tbt-mod"
                                    "(defun tbt-mod () 1)")))
    (elpreload-test--make-manifest (list src))
    (elpreload-build--execute-build)
    src))

(ert-deftest elpreload-test-boot-environment-and-bypass ()
  "Environment variables and the bypass path of the startup entry point."
  (elpreload-test--with-sandbox
    (let* ((other (expand-file-name "other-dir/" sandbox))
           (profiler 0) (hooks 0))
      (setq elpreload--short-circuit-count 7 elpreload--load-time 1.5)
      (cl-letf (((symbol-function 'elpreload-diag-enable-startup-profiler)
                 (lambda () (setq profiler (1+ profiler))))
                ((symbol-function 'elpreload--install-package-hooks)
                 (lambda () (setq hooks (1+ hooks)))))
        ;; A bypassed boot still records itself and resets the counters.
        (let ((process-environment (append (list "EMACS_NO_PRELOAD=1") process-environment))
              (logs nil))
          (setq logs (elpreload-test--logging (lambda () (should-not (elpreload--boot)))))
          (should (equal logs '("Bypassed via environment or predicate"))))
        (should elpreload--booted)
        (should (= elpreload--short-circuit-count 0))
        (should-not elpreload--load-time)
        (should (= hooks 1))
        (should (= profiler 0))
        ;; The directory variable replaces the directory; an empty one does not.
        (let ((process-environment (append (list "EMACS_NO_PRELOAD=1"
                                                 (format "ELPRELOAD_DIR=%s" other))
                                           process-environment)))
          (elpreload--boot)
          (should (equal elpreload-directory other)))
        (let ((elpreload-directory "/keep/")
              (process-environment (append (list "EMACS_NO_PRELOAD=1" "ELPRELOAD_DIR=")
                                           process-environment)))
          (elpreload--boot)
          (should (equal elpreload-directory "/keep/")))
        ;; The evaluation variable turns off automatic builds; the profiler
        ;; variable turns the profiler on.
        (let ((elpreload-auto-build-on-trace t) (elpreload-auto-rebuild-on-stale t)
              (process-environment (append (list "EMACS_NO_PRELOAD=1") process-environment)))
          (elpreload--boot)
          (should elpreload-auto-build-on-trace)
          (should elpreload-auto-rebuild-on-stale)
          (let ((process-environment
                 (append (list "ELPRELOAD_EVAL_BUILD=1" "ELPRELOAD_DIAG_PROFILE=1")
                         process-environment)))
            (elpreload--boot)
            (should-not elpreload-auto-build-on-trace)
            (should-not elpreload-auto-rebuild-on-stale)
            (should (= profiler 1))))
        (let ((elpreload-auto-build-on-trace t)
              (process-environment (append (list "EMACS_NO_PRELOAD=1" "ELPRELOAD_EVAL_BUILD=0"
                                                 "ELPRELOAD_DIAG_PROFILE=0")
                                           process-environment)))
          (elpreload--boot)
          (should elpreload-auto-build-on-trace)
          (should (= profiler 1)))))))

(ert-deftest elpreload-test-boot-unsafe-directory-and-trace-branches ()
  "Unsafe directories fall back; missing, broken, retrace and changed configs trace."
  (elpreload-test--with-sandbox
    (let ((traces 0) (warnings nil))
      (cl-letf (((symbol-function 'elpreload--start-trace)
                 (lambda () (setq traces (1+ traces))))
                ((symbol-function 'display-warning)
                 (lambda (&rest args) (push args warnings))))
        ;; Unsafe directory (a symbolic link): warning and no tracing.
        (let* ((target (expand-file-name "real/" sandbox))
               (link (expand-file-name "evil" sandbox)))
          (make-directory target t)
          (make-symbolic-link target link)
          (let ((elpreload-directory link))
            (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload--boot))))))
              (should (equal logs (list (format "Refusing unsafe elpreload-directory: %S" link)))))
            (should (= traces 0))
            (should (equal (cadr (car warnings)) "elpreload-directory failed safety validation; falling back to normal startup."))
            (should (eq (nth 2 (car warnings)) :warning))))
        ;; No bundle: normal startup with a trace, no retrace message.
        (setq elpreload--state 'valid)
        (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload--boot))))))
          (should-not logs))
        (should (= traces 1))
        (should (eq elpreload--state 'missing))
        ;; Retrace: logged, traced even when a bundle exists.
        (elpreload-test--write-file (elpreload--path "preload.elc") "x")
        (elpreload--write-state 'retrace)
        (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload--boot))))))
          (should (equal logs '("Retrace scheduled; performing normal startup with trace"))))
        (should (= traces 2))
        ;; Broken: traced without the retrace message.
        (elpreload--write-state 'broken)
        (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload--boot))))))
          (should-not logs))
        (should (= traces 3))
        ;; A symbolic link as bundle is not trusted.
        (delete-file (elpreload--path "preload.elc"))
        (let ((target (elpreload-test--write-file (expand-file-name "t.elc" sandbox) "x")))
          (make-symbolic-link target (elpreload--path "preload.elc")))
        (elpreload--write-state 'valid)
        (should-not (elpreload--boot))
        (should (= traces 4))
        (delete-file (elpreload--path "preload.elc"))
        ;; A changed tracked config file triggers a retrace, if enabled.
        (elpreload-test--write-file (elpreload--path "preload.elc") "x")
        (let* ((cfg (elpreload-test--write-file (expand-file-name "cfg.el" sandbox) "1"))
               (stats (list (elpreload--stat-entry cfg))))
          (elpreload--write-state 'valid (list :config-stats stats))
          (elpreload-test--write-file cfg "12345")
          (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload--boot))))))
            (should (equal logs '("Config file change detected; retracing during normal startup"))))
          (should (= traces 5))
          (should (eq elpreload--state 'missing)))))))

(ert-deftest elpreload-test-boot-watch-and-fast-path-details ()
  "A bundle loads quickly; state, timers and fallbacks follow the mode and state."
  (elpreload-test--with-sandbox
    (let* ((src (elpreload-test--built-bundle sandbox))
           (idle-timers nil) (messages nil))
      (cl-letf (((symbol-function 'run-with-idle-timer)
                 (lambda (secs repeat fn) (push (list secs repeat fn) idle-timers) 'fake-timer))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        ;; A newer watched path in `manual' mode does not matter.
        (set-file-times src (time-add (current-time) 100))
        (let ((elpreload-watch-paths (list src)))
          (let ((elpreload-freshness-mode 'manual))
            (should (elpreload--boot))
            (should (eq elpreload--state 'valid))
            (should-not idle-timers)
            (elpreload--remove-short-circuit))
          ;; In `watch-dirs' mode it forces a retrace.
          (let ((elpreload-freshness-mode 'watch-dirs) (traces 0))
            (cl-letf (((symbol-function 'elpreload--start-trace)
                       (lambda () (setq traces (1+ traces)))))
              (should-not (elpreload--boot)))
            (should (= traces 1))
            (should (eq (plist-get (elpreload--read-state) :state) 'stale))))
        ;; Fast path: duration, state, no loading message, no leftovers.
        (elpreload--write-state 'valid)
        (setq elpreload--load-time nil elpreload--state 'missing)
        (let ((load-file-name "/saved/name.el"))
          (should (eq (elpreload--boot) t))
          (should (equal load-file-name "/saved/name.el")))
        (should (and (floatp elpreload--load-time) (>= elpreload--load-time 0.0)
                     (< elpreload--load-time 100.0)))
        (should-not (cl-some (lambda (m) (string-match-p "Loading" m)) messages))
        (should elpreload--short-circuit-active)
        (should elpreload--after-save-hook-installed)
        (should-not idle-timers)
        (elpreload--remove-short-circuit)
        ;; A stale state is kept, and starts the automatic rebuild when enabled.
        (elpreload--write-state 'stale)
        (let ((elpreload-auto-rebuild-on-stale nil))
          (setq elpreload--state 'missing)
          (should (elpreload--boot))
          (should (eq elpreload--state 'stale))
          (should-not idle-timers)
          (elpreload--remove-short-circuit))
        (let ((elpreload-auto-rebuild-on-stale t))
          (should (elpreload--boot))
          (should (equal (car idle-timers)
                         (list 0 nil #'elpreload-build--schedule-debounced-rebuild)))
          (should (eq elpreload--debounce-timer 'fake-timer))
          (elpreload--remove-short-circuit))
        (setq idle-timers nil elpreload--debounce-timer nil)
        ;; A valid state with automatic rebuild enabled starts nothing.
        (elpreload--write-state 'valid)
        (let ((elpreload-auto-rebuild-on-stale t))
          (should (elpreload--boot))
          (should-not idle-timers)
          (elpreload--remove-short-circuit))
        ;; `idle-strict' schedules the freshness check.
        (let ((elpreload-freshness-mode 'idle-strict))
          (should (elpreload--boot))
          (should (equal (car idle-timers)
                         (list 0 nil #'elpreload-build--schedule-idle-check)))
          (elpreload--remove-short-circuit))
        (setq elpreload--idle-timer nil)))))

(ert-deftest elpreload-test-boot-context-mismatch-and-broken-bundle ()
  "A bundle for another context is kept; a broken one is quarantined."
  (elpreload-test--with-sandbox
    (elpreload-test--built-bundle sandbox)
    (let ((bundle (elpreload--path "preload.elc")))
      ;; Context mismatch: tables are cleared, the bundle and state are kept.
      (setq elpreload--loaded-files (make-hash-table)
            elpreload--bundle-manifest-hash "old"
            elpreload--bundle-file-count 3)
      (cl-letf (((symbol-function 'elpreload--current-context)
                 (lambda () '(other-system tty))))
        (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload--boot))))))
          (should (= (length logs) 1))
          (should (string-prefix-p "Context mismatch" (car logs)))))
      (should-not elpreload--loaded-files)
      (should-not elpreload--bundle-manifest-hash)
      (should (= elpreload--bundle-file-count 0))
      (should-not elpreload--path-thunks)
      (should (file-exists-p bundle))
      (should-not (elpreload--short-circuit-active-p-for-test))
      ;; A bundle that fails to load is renamed and recorded.
      (let ((bytes (with-temp-buffer (set-buffer-multibyte nil)
                                     (insert-file-contents-literally bundle)
                                     (buffer-string))))
        (let ((coding-system-for-write 'no-conversion))
          (write-region (concat (substring bytes 0 (min 120 (length bytes)))
                                "\n(this-is-not-defined-anywhere)\n")
                        nil bundle nil 'silent)))
      (cl-letf (((symbol-function 'display-warning) #'ignore))
        (should-not (elpreload--boot)))
      (should-not (file-exists-p bundle))
      (should (file-exists-p (concat bundle ".broken")))
      (should (eq elpreload--state 'broken)))))

(defun elpreload--short-circuit-active-p-for-test ()
  "Return non-nil when startup dispatch is active."
  elpreload--short-circuit-active)

(ert-deftest elpreload-test-finish-trace-saves-and-starts-build ()
  "Ending a trace saves the manifest and starts a build only when allowed."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ft/" sandbox))
           (a (elpreload-test--lisp dir "tft-a" "(defun tft-a () 1)"))
           (b (elpreload-test--lisp dir "tft-b" "(defun tft-b () 1)"))
           (rebuilds nil)
           (noninteractive nil))
      (cl-letf (((symbol-function 'elpreload-rebuild)
                 (lambda (&rest args) (push args rebuilds) t)))
        (cl-flet ((finish (paths &optional logs-p)
                    (setq elpreload--tracing t
                          elpreload--trace-paths (reverse paths))
                    (let ((logs (elpreload-test--logging #'elpreload-build--finish-trace)))
                      (ignore logs-p)
                      logs)))
          ;; Saved, logged, and the build starts with the automatic flag.
          (let ((elpreload-auto-build-on-trace t))
            (let ((logs (finish (list a b))))
              (should (equal logs '("Saved startup manifest with 2 modules"))))
            (should (equal rebuilds '((nil t))))
            (should-not elpreload--tracing)
            (should-not elpreload--trace-paths)
            (should (equal (mapcar (lambda (m) (plist-get m :source))
                                   (plist-get (elpreload--read-sexp-file
                                               (elpreload--path "manifest.eld"))
                                              :modules))
                           (list a b))))
          ;; Not when disabled, not in batch mode, not for an evaluation run,
          ;; not without modules.
          (setq rebuilds nil)
          (let ((elpreload-auto-build-on-trace nil)) (finish (list a)))
          (let ((elpreload-auto-build-on-trace t) (noninteractive t)) (finish (list a)))
          (let ((elpreload-auto-build-on-trace t)
                (process-environment (cons "ELPRELOAD_EVAL_BUILD=1" process-environment)))
            (finish (list a)))
          (let ((elpreload-auto-build-on-trace t)
                (process-environment (cons "ELPRELOAD_EVAL_BUILD=0" process-environment)))
            (finish (list a))
            (should (= (length rebuilds) 1)))
          (setq rebuilds nil)
          (let ((elpreload-auto-build-on-trace t))
            (let ((logs (finish nil)))
              (should (equal logs '("Saved startup manifest with 0 modules"))))
            (should-not rebuilds))
          ;; Attempts used up for this manifest: suppressed and logged.
          (let ((elpreload-auto-build-on-trace t))
            (finish (list a))
            (let ((hash (plist-get (elpreload--read-sexp-file (elpreload--path "manifest.eld"))
                                   :manifest-hash)))
              (elpreload--write-state 'stale (list :manifest-hash hash
                                                   :auto-rebuild-attempts 3))
              (setq rebuilds nil)
              (let ((logs (finish (list a))))
                (should (member "Auto-build after trace suppressed: reached max attempts" logs)))
              (should-not rebuilds)
              (elpreload--write-state 'stale (list :manifest-hash hash
                                                   :auto-rebuild-attempts 2))
              (finish (list a))
              (should (= (length rebuilds) 1))))
          ;; Not tracing: nothing happens.
          (setq elpreload--tracing nil elpreload--trace-paths (list a))
          (should-not (elpreload-test--logging #'elpreload-build--finish-trace))
          (should (equal elpreload--trace-paths (list a)))
          ;; An unsafe directory gets no manifest, but tracing ends.
          (let* ((target (expand-file-name "real/" sandbox))
                 (link (expand-file-name "evil" sandbox)))
            (make-directory target t)
            (make-symbolic-link target link)
            (let ((elpreload-directory link) (elpreload-auto-build-on-trace t))
              (setq rebuilds nil)
              (should-not (finish (list a)))
              (should-not rebuilds)
              (should-not elpreload--tracing)
              (should-not (file-exists-p (expand-file-name "manifest.eld" target))))))))))

(ert-deftest elpreload-test-record-failure-state-and-attempts ()
  "A failed build restores the previous state and counts automatic attempts."
  (elpreload-test--with-sandbox
    (elpreload--write-sexp-atomic (elpreload--path "manifest.eld")
                                  (list :manifest-hash "m1"))
    (elpreload--write-state 'building (list :manifest-hash "m1" :auto-rebuild-attempts 1
                                            :config-stats nil))
    (cl-flet ((fail (prev reason auto)
                (let ((logs (elpreload-test--logging
                             (lambda () (elpreload-build--record-failure prev reason auto)))))
                  (cons (elpreload--read-state) logs))))
      (let* ((r (fail 'valid "why" t)) (st (car r)))
        (should (eq (plist-get st :state) 'valid))
        (should (= (plist-get st :auto-rebuild-attempts) 2))
        (should (equal (plist-get st :last-error) "why"))
        (should (equal (plist-get st :manifest-hash) "m1"))
        (should (equal (cdr r) '("Build failed (why); restored state=valid"))))
      (let* ((st (car (fail 'valid "again" nil))))
        (should (= (plist-get st :auto-rebuild-attempts) 2)))
      (dolist (prev '(missing stale retrace broken))
        (should (eq (plist-get (car (fail prev "x" nil)) :state) prev)))
      ;; Any other state, such as `building', becomes `stale'.
      (let ((r (fail 'building "x" nil)))
        (should (eq (plist-get (car r) :state) 'stale))
        (should (equal (cdr r) '("Build failed (x); restored state=building"))))
      ;; Without a manifest the persisted hash is used; another hash counts from zero.
      (delete-file (elpreload--path "manifest.eld"))
      (should (= (plist-get (car (fail 'valid "x" t)) :auto-rebuild-attempts) 3))
      (elpreload--write-sexp-atomic (elpreload--path "manifest.eld")
                                    (list :manifest-hash "other"))
      (should (= (plist-get (car (fail 'valid "x" t)) :auto-rebuild-attempts) 1)))))

(ert-deftest elpreload-test-run-sync-outcomes ()
  "Synchronous builds report success, failure, timeout and spawn errors."
  (elpreload-test--with-sandbox
    (let ((env process-environment)
          (failures nil))
      (cl-letf (((symbol-function 'elpreload-build--record-failure)
                 (lambda (prev reason &optional auto) (push (list prev reason auto) failures))))
        (cl-flet ((run (script timeout)
                    (elpreload-build--acquire-lock)
                    (prog1 (elpreload-test--logging
                            (lambda ()
                              (setq elpreload-test--result
                                    (elpreload-build--run-sync
                                     (list "sh" "-c" script) env timeout 'valid))))
                      (should-not (file-exists-p (elpreload-build--lock-file)))
                      (should-not (cl-some (lambda (b) (string-match-p "elpreload-sync-out"
                                                                       (buffer-name b)))
                                           (buffer-list))))))
          (defvar elpreload-test--result)
          ;; Success: the recorded state is adopted, the output is cut after 3999 characters.
          (elpreload--write-state 'stale)
          (setq elpreload--state 'building)
          (let ((logs (run "head -c 5000 /dev/zero | tr '\\0' x; sleep 0.3" 20)))
            (should (eq elpreload-test--result t))
            (should (eq elpreload--state 'stale))
            (should (equal logs (list (concat "Sync build succeeded: "
                                              (make-string 3999 ?x))))))
          ;; Without a recorded state, `valid'.
          (delete-file (elpreload--path "state.eld"))
          (setq elpreload--state 'building)
          (run "echo ok" 20)
          (should (eq elpreload--state 'valid))
          (should-not failures)
          ;; A failing exit is reported with its output.
          (run "echo boom; exit 3" 20)
          (should-not elpreload-test--result)
          (should (= (length failures) 1))
          (should (eq (nth 0 (car failures)) 'valid))
          (should (string-prefix-p "exit=3 output=boom" (nth 1 (car failures))))
          (should-not (nth 2 (car failures)))
          ;; A timeout kills the process and is reported.
          (setq failures nil)
          (let ((start (float-time)))
            (run "sleep 30" 0.5)
            (should (< (- (float-time) start) 10)))
          (should-not elpreload-test--result)
          (should (equal failures '((valid "timeout after 0.5s" nil))))
          (should-not (cl-some (lambda (p) (and (process-live-p p)
                                                (equal (process-name p) "elpreload-build-sync")))
                               (process-list)))
          ;; An exit while waiting is not a timeout even when slow to finish.
          (setq failures nil)
          (run "exit 0" 5)
          (should-not failures)
          ;; A program that cannot be started.
          (setq failures nil)
          (elpreload-build--acquire-lock)
          (should-not (elpreload-build--run-sync '("/nonexistent/program-x") env 5 'valid))
          (should (string-prefix-p "(file-missing" (cadr (car failures))))
          (should-not (file-exists-p (elpreload-build--lock-file))))))))

(ert-deftest elpreload-test-run-async-outcomes ()
  "Asynchronous builds finish through the sentinel, time out or fail to start."
  (elpreload-test--with-sandbox
    (let ((env process-environment)
          (failures nil) (messages nil) (stale-marks nil))
      (cl-letf (((symbol-function 'elpreload-build--record-failure)
                 (lambda (prev reason &optional auto) (push (list prev reason auto) failures)))
                ((symbol-function 'elpreload-build--mark-stale)
                 (lambda (&optional reason) (push reason stale-marks)))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (cl-flet ((run (script timeout auto)
                    (elpreload-build--acquire-lock)
                    (let ((logs nil) (res nil))
                      (setq logs (elpreload-test--logging
                                  (lambda ()
                                    (setq res (elpreload-build--run-async
                                               (list "sh" "-c" script) env timeout 'valid auto))
                                    (let ((deadline (+ (float-time) 20)))
                                      (while (and elpreload--build-process
                                                  (< (float-time) deadline))
                                        (accept-process-output nil 0.1))))))
                      (list res logs))))
          ;; Success: sentinel adopts the state, cleans up and reports.
          (elpreload--write-state 'stale)
          (setq elpreload--state 'building)
          (let ((r (run "head -c 5000 /dev/zero | tr '\\0' x; sleep 0.3" 30 nil)))
            (should (eq (car r) t))
            (should (eq elpreload--state 'stale))
            (should (equal (cadr r) (list (concat "Async build succeeded: "
                                                  (make-string 3999 ?x)))))
            (should (equal (car messages) "elpreload: rebuild complete"))
            (should-not elpreload-build--timeout-timer)
            (should-not elpreload--build-process)
            (should-not (file-exists-p (elpreload-build--lock-file)))
            (should-not (cl-some (lambda (b) (string-match-p "elpreload-async-out" (buffer-name b)))
                                 (buffer-list)))
            (should-not failures))
          (delete-file (elpreload--path "state.eld"))
          (setq elpreload--state 'building)
          (run "exit 0" 30 nil)
          (should (eq elpreload--state 'valid))
          ;; A failing exit.
          (setq messages nil)
          (run "echo bad; exit 2" 30 t)
          (should (equal failures '((valid "async exit=2 output=bad" t))))
          (should (equal (car messages) "elpreload: rebuild failed (see *elpreload-log*)"))
          (should-not (file-exists-p (elpreload-build--lock-file)))
          ;; A save during the build leads to a new stale mark afterwards.
          (setq elpreload-build--stale-during-build t failures nil)
          (run "exit 0" 30 nil)
          (should-not elpreload-build--stale-during-build)
          (should (equal stale-marks '("saved during build")))
          (setq stale-marks nil)
          (run "exit 0" 30 nil)
          (should-not stale-marks)
          ;; The process does not ask on exit and the timer is armed while it runs.
          (elpreload-build--acquire-lock)
          (should (elpreload-build--run-async '("sh" "-c" "sleep 2") env 30 'valid nil))
          (should (timerp elpreload-build--timeout-timer))
          (should-not (timer--repeat-delay elpreload-build--timeout-timer))
          (should (processp elpreload--build-process))
          (should-not (process-query-on-exit-flag elpreload--build-process))
          (let ((timer elpreload-build--timeout-timer))
            (while elpreload--build-process (accept-process-output nil 0.1))
            (should-not (memq timer timer-list)))
          ;; A timeout kills the process and reports a failure exit.
          (setq failures nil)
          (let ((r (run "sleep 30" 0.3 nil)))
            (should (member "Async build timed out after 0.3s" (cadr r)))
            (should (cl-some (lambda (f) (string-prefix-p "async exit=" (cadr f))) failures)))
          ;; Spawn failure: nil, lock released, failure recorded, no buffer left.
          (setq failures nil)
          (elpreload-build--acquire-lock)
          (should-not (elpreload-build--run-async '("/nonexistent/program-x") env 5 'valid t))
          (should (string-prefix-p "spawn error: (file-missing" (cadr (car failures))))
          (should (nth 2 (car failures)))
          (should-not (file-exists-p (elpreload-build--lock-file)))
          (should-not (cl-some (lambda (b) (string-match-p "elpreload-async-out" (buffer-name b)))
                               (buffer-list))))))))

(ert-deftest elpreload-test-rebuild-control-flow ()
  "Rebuild rejects concurrent builds, passes validated limits and cleans up."
  (elpreload-test--with-sandbox
    (let ((src (elpreload-test--lisp (expand-file-name "rb/" sandbox) "trb" "(defun trb () 1)"))
          (calls nil) (messages nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages)))
                ((symbol-function 'elpreload-build--run-sync)
                 (lambda (&rest args)
                   (push (cons 'sync (cons (file-exists-p (elpreload-build--lock-file))
                                           (cons elpreload--state args)))
                         calls)
                   'sync-result))
                ((symbol-function 'elpreload-build--run-async)
                 (lambda (&rest args) (push (cons 'async args) calls) 'async-result)))
        ;; Concurrent builds are refused: by state, and by a running process.
        (setq elpreload--state 'building)
        (let ((logs (elpreload-test--logging (lambda () (should-not (elpreload-rebuild t))))))
          (should (equal logs '("Rebuild rejected: another build is already in progress"))))
        (should (equal (car messages) "elpreload: build already in progress"))
        (setq elpreload--state 'valid)
        (let ((proc (start-process "elpreload-test-rb" nil "sleep" "30")))
          (unwind-protect
              (progn (setq elpreload--build-process proc)
                     (should-not (elpreload-rebuild t)))
            (delete-process proc)
            (setq elpreload--build-process nil)))
        (should-not calls)
        (let ((proc (start-process "elpreload-test-rb2" nil "true")))
          (while (process-live-p proc) (accept-process-output proc 0.1))
          (setq elpreload--build-process proc)
          (elpreload-test--make-manifest (list src))
          (should (eq (elpreload-rebuild t) 'sync-result))
          (setq elpreload--build-process nil))
        (elpreload-build--release-lock)
        ;; The synchronous run sees the lock, the building state and the limits.
        (setq calls nil)
        (let ((elpreload-build-timeout-seconds -1) (elpreload-max-files -1)
              (elpreload-max-file-bytes -1) (elpreload-max-failure-ratio 7)
              (elpreload--state 'stale))
          (should (eq (elpreload-rebuild t) 'sync-result))
          (let* ((c (car calls)) (cmd (nth 3 c)) (env (nth 4 c)))
            (should (eq (nth 0 c) 'sync))
            (should (eq (nth 1 c) t))
            (should (eq (nth 2 c) 'building))
            (should (equal (car cmd) (expand-file-name invocation-name invocation-directory)))
            (should (member (format "ELPRELOAD_DIR=%s" (expand-file-name elpreload-directory))
                            env))
            (should (member "ELPRELOAD_MAX_FILES=500" env))
            (should (member "ELPRELOAD_MAX_FILE_BYTES=10485760" env))
            (should (member "ELPRELOAD_MAX_FAILURE_RATIO=0.1" env))
            (should (equal (nth 5 c) 300))
            (should (eq (nth 6 c) 'stale))))
        (elpreload-build--release-lock)
        (setq elpreload--state 'valid)
        ;; Valid limits are passed on; asynchronous runs get the automatic flag.
        (setq calls nil)
        (let ((elpreload-build-timeout-seconds 12) (elpreload-max-files 7)
              (elpreload-max-file-bytes 1234) (elpreload-max-failure-ratio 0.5))
          (should (eq (elpreload-rebuild nil t) 'async-result))
          (let* ((c (car calls)) (env (nth 2 c)))
            (should (eq (nth 0 c) 'async))
            (should (member "ELPRELOAD_MAX_FILES=7" env))
            (should (member "ELPRELOAD_MAX_FILE_BYTES=1234" env))
            (should (member "ELPRELOAD_MAX_FAILURE_RATIO=0.5" env))
            (should (equal (nth 3 c) 12))
            (should (eq (nth 5 c) t))))
        (elpreload-build--release-lock)
        (setq elpreload--state 'valid)
        ;; The manifest is synthesized when it is missing.
        (delete-file (elpreload--path "manifest.eld"))
        (elpreload-rebuild t)
        (should (file-exists-p (elpreload--path "manifest.eld")))
        (elpreload-build--release-lock)
        (setq elpreload--state 'valid)
        ;; A failure before the run releases the lock and restores the state.
        (setq calls nil)
        (let ((failures nil))
          (cl-letf (((symbol-function 'elpreload-build--build-command)
                     (lambda () (signal 'elpreload-build-error '("no command"))))
                    ((symbol-function 'elpreload-build--record-failure)
                     (lambda (&rest args) (push args failures))))
            (should-not (elpreload-rebuild t t)))
          (should-not (file-exists-p (elpreload-build--lock-file)))
          (should (equal (car failures)
                         (list 'valid "(elpreload-build-error \"no command\")" t)))
          (should (equal (car messages) "elpreload: rebuild failed (see *elpreload-log*)")))
        ;; An unsafe directory fails before any lock exists.
        (setq elpreload--state 'valid)
        (let* ((target (expand-file-name "real/" sandbox))
               (link (expand-file-name "evil" sandbox))
               (failures nil))
          (make-directory target t)
          (make-symbolic-link target link)
          (cl-letf (((symbol-function 'elpreload-build--record-failure)
                     (lambda (&rest args) (push args failures)))
                    ((symbol-function 'elpreload--write-state) #'ignore))
            (let ((elpreload-directory link))
              (should-not (elpreload-rebuild t))))
          (should (= (length failures) 1))
          (should-not (file-exists-p (expand-file-name "build.lock" target))))))))

(ert-deftest elpreload-test-manifest-sources-stale-p-details ()
  "Freshness compares size and time, stops at the first change and handles bad files."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ms/" sandbox))
           (a (elpreload-test--lisp dir "tms-a" "(defun tms-a () 1)"))
           (b (elpreload-test--lisp dir "tms-b" "(defun tms-b () 1)")))
      ;; Without a manifest there is nothing to compare.
      (should (eq (elpreload-build--manifest-sources-stale-p) 'fresh))
      (dolist (content '("5" "(:modules \"x\")" "(:modules 7)"))
        (elpreload-test--write-file (elpreload--path "manifest.eld") content)
        (should (eq (elpreload-build--manifest-sources-stale-p) 'stale)))
      (elpreload-test--make-manifest (list a b))
      (should (eq (elpreload-build--manifest-sources-stale-p) 'fresh))
      ;; The scan stops at the first stale module.
      (let ((stats 0) (real (symbol-function 'elpreload-build--file-stat)))
        (set-file-times a (time-add (current-time) 50))
        (cl-letf (((symbol-function 'elpreload-build--file-stat)
                   (lambda (path) (setq stats (1+ stats)) (funcall real path))))
          (should (eq (elpreload-build--manifest-sources-stale-p) 'stale)))
        (should (= stats 1)))
      ;; A size change alone, a time change alone and a missing file are stale.
      (elpreload-test--make-manifest (list a b))
      (let ((m (elpreload--read-sexp-file (elpreload--path "manifest.eld"))))
        (let ((mods (plist-get m :modules)))
          (setcar (cdr (memq :size (car mods))) (1+ (plist-get (car mods) :size)))
          (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") m)
          (should (eq (elpreload-build--manifest-sources-stale-p) 'stale))))
      (elpreload-test--make-manifest (list a b))
      (delete-file b)
      (should (eq (elpreload-build--manifest-sources-stale-p) 'stale))
      ;; Pending input interrupts the scan.
      (elpreload-test--write-file b "x")
      (elpreload-test--make-manifest (list a b))
      (cl-letf (((symbol-function 'input-pending-p) (lambda (&rest _) t)))
        (should (eq (elpreload-build--manifest-sources-stale-p) 'interrupted))))))

(ert-deftest elpreload-test-schedule-debounced-rebuild-limits-and-timer ()
  "The automatic rebuild respects the attempt limit and replaces a pending timer."
  (elpreload-test--with-sandbox
    (let ((timers nil) (rebuilds nil))
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (secs repeat fn) (push (list secs repeat fn) timers) 'fake-timer))
                ((symbol-function 'elpreload-rebuild)
                 (lambda (&rest args) (push args rebuilds))))
        ;; Without a state file the attempts are zero.
        (setq elpreload--debounce-timer nil)
        (elpreload-build--schedule-debounced-rebuild)
        (should (= (length timers) 1))
        (should (equal (car (car timers)) elpreload-rebuild-debounce-seconds))
        (should (eq (cadr (car timers)) nil))
        (should (eq elpreload--debounce-timer 'fake-timer))
        ;; With a limit of one attempt and none recorded, it still schedules.
        (setq timers nil elpreload--debounce-timer nil)
        (let ((elpreload-max-auto-rebuild-attempts 1))
          (elpreload-build--schedule-debounced-rebuild)
          (should (= (length timers) 1)))
        ;; The limit: below it schedules, at it suppresses and logs.
        (setq timers nil elpreload--debounce-timer nil)
        (elpreload--write-state 'stale (list :auto-rebuild-attempts 2))
        (elpreload-build--schedule-debounced-rebuild)
        (should (= (length timers) 1))
        (setq timers nil elpreload--debounce-timer nil)
        (elpreload--write-state 'stale (list :auto-rebuild-attempts 3))
        (let ((logs (elpreload-test--logging #'elpreload-build--schedule-debounced-rebuild)))
          (should (equal logs '("Auto-rebuild suppressed: reached max attempts (3)"))))
        (should-not timers)
        (should-not elpreload--debounce-timer)
        ;; A pending timer is cancelled when a new one is scheduled.
        (elpreload--write-state 'stale (list :auto-rebuild-attempts 0))
        (let ((old (run-with-idle-timer 1000 nil #'ignore)))
          (setq elpreload--debounce-timer old)
          (elpreload-build--schedule-debounced-rebuild)
          (should-not (memq old timer-idle-list))
          (should (= (length timers) 1)))
        ;; The timer callback clears its own handle and starts an automatic rebuild
        ;; unless in batch mode or while building.
        (let ((fn (nth 2 (car timers))))
          (setq elpreload--debounce-timer 'x rebuilds nil)
          (let ((noninteractive nil) (elpreload--state 'valid))
            (funcall fn))
          (should-not elpreload--debounce-timer)
          (should (equal rebuilds '((nil t))))
          (setq rebuilds nil)
          (let ((noninteractive t) (elpreload--state 'valid)) (funcall fn))
          (let ((noninteractive nil) (elpreload--state 'building)) (funcall fn))
          (should-not rebuilds))))))

(ert-deftest elpreload-test-build-command-and-compile-to-cache ()
  "The worker command, and the compile helper's results and cleanup."
  (elpreload-test--with-sandbox
    (let ((cmd (elpreload-build--build-command)))
      (should (equal (butlast (cddr cmd) 0)
                     (list "--batch" "-L" (file-name-directory (symbol-file 'elpreload-boot 'defun))
                           "-l" "elpreload-build" "-f" "elpreload-build--worker-main")))
      (should (equal (car cmd) (expand-file-name invocation-name invocation-directory)))
      (should (equal (cadr cmd) "-Q")))
    (cl-letf (((symbol-function 'symbol-file) (lambda (&rest _) nil))
              ((symbol-function 'locate-library) (lambda (&rest _) nil)))
      (should (equal (elpreload-test--build-error-message #'elpreload-build--build-command)
                     "Cannot locate elpreload library directory")))
    (let* ((dir (expand-file-name "cc/" sandbox))
           (docs (elpreload-test--lisp
                  dir "tcc-doc"
                  (concat "(defun tcc-doc () \"" (make-string 300 ?d) "\" (tcc-unknown-fn 1) (car '(1)))")))
           (nobc (elpreload-test--write-file
                  (expand-file-name "tcc-nobc.el" dir)
                  ";;; -*- lexical-binding: t; no-byte-compile: t; -*-\n(defun tcc-n () 1)\n"))
           (cache (expand-file-name "out/doc.elc" dir))
           (calls (make-hash-table :test #'eq)))
      (make-directory (file-name-directory cache) t)
      ;; Compiled without dynamic docstrings, with unknown calls recorded.
      (should (eq (elpreload-build--compile-one-to-cache docs cache calls) 'ok))
      (let ((raw (elpreload-build--read-unibyte cache)))
        (should (elpreload--valid-elc-magic-p raw))
        (should-not (elpreload-build--elc-has-dynamic-docstrings-p raw)))
      (should (gethash 'tcc-unknown-fn calls))
      (should-not (gethash 'car calls))
      (should-not (directory-files (file-name-directory cache) nil "\\.tmp\\."))
      ;; `no-byte-compile' files are reported as such and leave no temp file.
      (should (eq (elpreload-build--compile-one-to-cache
                   nobc (expand-file-name "out/nobc.elc" dir))
                  'no-byte-compile))
      (should-not (directory-files (file-name-directory cache) nil "nobc"))
      ;; A compiler result without output, or with a bad header, is an error
      ;; that names the cause and removes the temp file.
      (let ((make-output (lambda (content)
                           (lambda (src &rest _)
                             (when content
                               (let ((coding-system-for-write 'no-conversion))
                                 (write-region content nil
                                               (funcall byte-compile-dest-file-function src)
                                               nil 'silent)))
                             t)))
            (bad (expand-file-name "out/bad.elc" dir)))
        (cl-letf (((symbol-function 'byte-compile-file) (funcall make-output nil)))
          (let ((logs (elpreload-test--logging
                       (lambda () (should (eq (elpreload-build--compile-one-to-cache docs bad)
                                              'error))))))
            (should (equal logs (list (format "byte-compile-file returned t for %s" docs))))))
        (cl-letf (((symbol-function 'byte-compile-file) (funcall make-output "garbage")))
          (let ((logs (elpreload-test--logging
                       (lambda () (should (eq (elpreload-build--compile-one-to-cache docs bad)
                                              'error))))))
            (should (equal logs (list (format "Invalid or dynamic-docstring compiled output for %s"
                                              docs))))))
        (should-not (file-exists-p bad))
        (should-not (directory-files (file-name-directory cache) nil "\\.tmp\\."))))))


(ert-deftest elpreload-test-execute-build-edge-cases ()
  "Unsafe directory, source-less ratio, bad cache, macro-only and bundle size."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ee/" sandbox))
           (ok (elpreload-test--lisp dir "tee-ok" "(defun tee-ok () 1)"))
           (bad (elpreload-test--lisp dir "tee-bad" "(eval-when-compile (error \"boom\"))"))
           (hdr (concat ";ELC" (string emacs-major-version 0 0 0)
                        "\n;;; Compiled\n;;; in Emacs version " emacs-version "\n"))
           (pre (elpreload-test--write-file
                 (expand-file-name "tee-pre.elc" dir)
                 (encode-coding-string (concat hdr "(defun tee-pre () 7)\n") 'utf-8)))
           (magic (lambda (n) (concat ";ELC" (string emacs-major-version 0 0 0)
                                      (make-string (- n 8) ?x)))))
      ;; An unsafe directory is refused by its own error.
      (let* ((target (expand-file-name "real/" sandbox))
             (link (expand-file-name "evil" sandbox)))
        (make-directory target t)
        (make-symbolic-link target link)
        (let ((elpreload-directory link))
          (should-error (elpreload-build--execute-build)
                        :type 'elpreload-unsafe-directory-error)))
      ;; A source-less `.elc' counts as a successful attempt in the ratio.
      (let ((elpreload-max-failure-ratio 0.5))
        (elpreload-test--make-manifest (list pre bad))
        (let ((res (elpreload-build--execute-build)))
          (should (= (plist-get res :bundled) 1))
          (should (= (plist-get res :errors) 1))))
      ;; A damaged cache file is compiled again, not reused.
      (elpreload-test--make-manifest (list ok))
      (elpreload-build--execute-build)
      (let ((cache (car (directory-files (elpreload--cache-dir) t "\\.elc\\'"))))
        (elpreload-test--write-file cache "garbage")
        (elpreload-test--make-manifest (list ok))
        (let ((res (elpreload-build--execute-build)))
          (should (= (plist-get res :bundled) 1))
          (should (= (plist-get res :errors) 0)))
        (should (elpreload--valid-elc-magic-p (elpreload-build--read-unibyte cache))))
      ;; Only a file left out for a missing macro: nothing to compile.
      (let ((user (elpreload-test--lisp dir "tee-user" "(defun tee-user () (tee-unknown 1))")))
        (should (equal (elpreload-test--build-error-message
                        (lambda () (elpreload-test--build-with-macros '(tee-unknown) (list user))))
                       "Zero compilable targets")))
      ;; A generated bundle needs more than 64 bytes and a valid header.
      (dolist (case '((8 . nil) (64 . nil) (65 . t)))
        (elpreload-test--make-manifest (list ok))
        (cl-letf (((symbol-function 'elpreload-build--emit-bundle)
                   (lambda (tmp &rest _)
                     (let ((coding-system-for-write 'no-conversion))
                       (write-region (funcall magic (car case)) nil tmp nil 'silent)))))
          (if (cdr case)
              (should (plist-get (elpreload-build--execute-build) :bundled))
            (should (equal (elpreload-test--build-error-message
                            #'elpreload-build--execute-build)
                           "Generated preload.elc failed verification"))))))))

(ert-deftest elpreload-test-execute-build-detects-size-or-time-edits ()
  "A source edit during compilation is noticed by size alone or by time alone."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "ek/" sandbox))
           (a (elpreload-test--lisp dir "tek-a" "(defun tek-a () 1)"))
           (compiles 0) (edited nil) (kind nil)
           (spy (lambda (src &rest _)
                  (setq compiles (1+ compiles))
                  (unless edited
                    (setq edited t)
                    (let ((mtime (file-attribute-modification-time (file-attributes src))))
                      (pcase kind
                        ('size (with-temp-buffer
                                 (insert-file-contents src) (goto-char (point-max))
                                 (insert ";; more\n")
                                 (write-region nil nil src nil 'silent))
                         (set-file-times src mtime))
                        ('time (set-file-times src (time-add mtime 30)))))))))
      (advice-add 'elpreload-build--compile-one-to-cache :before spy)
      (unwind-protect
          (dolist (k '(size time))
            (setq kind k edited nil compiles 0)
            (ignore-errors (delete-directory (elpreload--cache-dir) t))
            (elpreload-test--make-manifest (list a))
            (elpreload-build--execute-build)
            (should (= compiles 2)))
        (advice-remove 'elpreload-build--compile-one-to-cache spy)))))

(ert-deftest elpreload-test-emit-bundle-keeps-non-ascii-bytes ()
  "Non-ASCII paths and bodies are written as the same bytes, not re-encoded."
  (elpreload-test--with-sandbox
    (let* ((d (expand-file-name "ja/" sandbox))
           (src (elpreload-test--write-file (expand-file-name "日本語.el" d) "(x)\n"))
           (hdr (concat ";ELC" (string emacs-major-version 0 0 0)
                        "\n;;; Compiled\n;;; in Emacs version " emacs-version "\n"))
           (raw (encode-coding-string (concat hdr "(setq x \"あいう\")\n") 'utf-8))
           (bundle (expand-file-name "ja.elc" d)))
      (elpreload-build--emit-bundle
       bundle (list (list :source src :loaded src :raw raw))
       (list :manifest-hash "h" :context (elpreload--current-context)))
      (let ((text (with-temp-buffer (set-buffer-multibyte nil)
                                    (insert-file-contents-literally bundle)
                                    (buffer-string))))
        (should (string-search (encode-coding-string "(setq x \"あいう\")" 'utf-8) text))
        (should (string-search (encode-coding-string "日本語.el" 'utf-8) text))
        (should-not (string-search (encode-coding-string
                                    (decode-coding-string
                                     (encode-coding-string "あいう" 'utf-8) 'latin-1)
                                    'utf-8)
                                   text))))))

(ert-deftest elpreload-test-temp-files-removed-after-rename-failure ()
  "A failing final rename leaves no temporary file behind."
  (elpreload-test--with-sandbox
    (let* ((d (expand-file-name "tf/" sandbox))
           (file (expand-file-name "x.eld" d))
           (src (elpreload-test--lisp d "ttf" "(defun ttf () 1)"))
           (cache (expand-file-name "cache.elc" d)))
      (cl-letf (((symbol-function 'elpreload--rename-with-retry)
                 (lambda (&rest _) (error "rename refused"))))
        (should-error (elpreload--write-sexp-atomic file '(a)))
        (should-not (directory-files d nil "\\.tmp\\."))
        (should (eq (elpreload-build--compile-one-to-cache src cache) 'error))
        (should-not (directory-files d nil "\\.tmp\\."))
        (should-not (file-exists-p cache))))))

(ert-deftest elpreload-test-normalize-path-and-failure-rate-arguments ()
  "Backslashes stay on POSIX; an explicit ratio replaces the configured one."
  (let ((system-type 'gnu/linux))
    (should (equal (elpreload--normalize-path "/a\\b/C") "/a\\b/C")))
  (let ((elpreload-max-failure-ratio 0.1))
    (should (eq (elpreload--evaluate-failure-rate 1 2 0.5) 'ok))
    (should (eq (elpreload--evaluate-failure-rate 1 2) 'exceeded))))


(ert-deftest elpreload-test-execute-build-nobc-load-path-and-default-size ()
  "Files marked `no-byte-compile' are not attempts; defaults apply to bad limits."
  (elpreload-test--with-sandbox
    (let* ((dir (expand-file-name "en/" sandbox))
           (nobc (elpreload-test--write-file
                  (expand-file-name "ten-nobc.el" dir)
                  ";;; -*- lexical-binding: t; no-byte-compile: t; -*-\n(defun ten-n () 1)\n"))
           (huge (elpreload-test--write-file
                  (expand-file-name "ten-huge.el" dir)
                  (concat ";; huge\n" (make-string (- (1+ (* 10 1024 1024)) 8) ?\s)))))
      ;; Only a `no-byte-compile' file: there is nothing to compile.
      (elpreload-test--make-manifest (list nobc))
      (should (equal (elpreload-test--build-error-message #'elpreload-build--execute-build)
                     "Zero compilable targets"))
      ;; A load path that is not a list is ignored.
      (let ((m (elpreload-test--make-manifest (list nobc))))
        (elpreload--write-sexp-atomic (elpreload--path "manifest.eld")
                                      (plist-put m :load-path "not-a-list"))
        (should (equal (elpreload-test--build-error-message #'elpreload-build--execute-build)
                       "Zero compilable targets")))
      ;; An invalid size limit means 10 MiB: a file one byte over is skipped.
      (should (= (file-attribute-size (file-attributes huge)) (1+ (* 10 1024 1024))))
      (let ((elpreload-max-file-bytes -1))
        (elpreload-test--make-manifest (list huge))
        (should (equal (elpreload-test--build-error-message #'elpreload-build--execute-build)
                       "Zero compilable targets"))))))


(ert-deftest elpreload-test-small-build-helpers-edges ()
  "Stat of bad arguments, raw reads, header stripping and the manifest hash."
  (elpreload-test--with-sandbox
    (let* ((f (elpreload-test--write-file (expand-file-name "sh/a.bin" sandbox) "abcde")))
      (should-not (elpreload-build--file-stat nil))
      (should-not (elpreload-build--file-stat 5))
      (should-not (elpreload-build--file-stat (expand-file-name "sh/none" sandbox)))
      (should (= (plist-get (elpreload-build--file-stat f) :size) 5))
      ;; Raw reads give unibyte strings, nil on failure.
      (let ((raw (elpreload-build--read-unibyte
                  (let ((g (expand-file-name "sh/raw.bin" sandbox))
                        (coding-system-for-write 'no-conversion))
                    (write-region (string-to-unibyte "\300\301ab") nil g nil 'silent)
                    g))))
        (should (equal raw "\300\301ab"))
        (should-not (multibyte-string-p raw)))
      (should-not (elpreload-build--read-unibyte (expand-file-name "sh/none" sandbox)))
      ;; Header stripping keeps raw bytes raw.
      (let ((out (elpreload-build--strip-elc-header
                  (string-to-unibyte (concat ";ELC\0\0\0\n;;; c\n(a \"\300\301\")\n")))))
        (should (equal out (string-to-unibyte "(a \"\300\301\")\n")))
        (should-not (multibyte-string-p out)))
      ;; Manifest hash: 40 hex digits, stable, and sensitive to every field.
      (let* ((m (list :source "/h/a.el" :mtime 1.5 :size 10))
             (h (elpreload-build--compute-manifest-hash (list m))))
        (should (string-match-p "\\`[0-9a-f]\\{40\\}\\'" h))
        (should (equal h (elpreload-build--compute-manifest-hash (list (copy-sequence m)))))
        (dolist (changed (list (list :source "/h/b.el" :mtime 1.5 :size 10)
                               (list :source "/h/a.el" :mtime 2.5 :size 10)
                               (list :source "/h/a.el" :mtime 1.5 :size 11)))
          (should-not (equal h (elpreload-build--compute-manifest-hash (list changed)))))
        (should-not (equal h (elpreload-build--compute-manifest-hash nil)))))))

(provide 'elpreload-test)
;;; elpreload-test.el ends here
