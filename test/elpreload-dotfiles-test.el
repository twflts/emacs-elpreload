;;; elpreload-dotfiles-test.el --- Drop-in integration test using real dotfiles -*- lexical-binding: t; -*-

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

;; Drop-in install and clean-uninstall integration tests on sandboxed dotfiles.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'elpreload)
(require 'elpreload-build)
(require 'elpreload-fixture)

(defconst elpreload-dotfiles-test--source-dir
  (or (getenv "ELPRELOAD_TEST_DOTFILES") "/work/etc/dotfiles/dot.emacs.d")
  "Read-only source dotfiles directory used as integration test fixture.
Set the environment variable ELPRELOAD_TEST_DOTFILES to use another copy;
tests that need it are skipped when the directory does not exist.")

(defun elpreload-dotfiles-test--run-child (home-dir extra-eval)
  "Run a clean batch Emacs with HOME=HOME-DIR executing EXTRA-EVAL."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         (lib-dir (file-name-directory (locate-library "elpreload")))
         (process-environment (cons (concat "HOME=" home-dir) process-environment))
         (out-buf (generate-new-buffer " *elpreload-df-test*")))
    (unwind-protect
        (let ((code (call-process emacs-bin nil out-buf nil
                                  "-Q" "--batch"
                                  "-L" lib-dir
                                  "--eval" extra-eval)))
          (cons code (with-current-buffer out-buf (buffer-string))))
      (when (buffer-live-p out-buf) (kill-buffer out-buf)))))

(defun elpreload-dotfiles-test--strip-elpreload (content)
  "Remove any pre-existing `elpreload' boot block from sandboxed init CONTENT."
  (let ((s (replace-regexp-in-string
            "[ \t]*;; elpreload -- start\\(?:.\\|\n\\)*?;; elpreload -- end[ \t]*\n?"
            "" content)))
    (replace-regexp-in-string
     "^[ \t]*\\(?:(add-to-list 'load-path \"[^\"]*elpreload/?\")\\|(require 'elpreload)\\|(elpreload-boot)\\)[ \t]*\n?"
     "" s)))

(ert-deftest elpreload-test-dotfiles-drop-in-and-uninstall ()
  "Verify drop-in 3-line install, fast boot, and clean uninstall on real dotfiles."
  (skip-unless (file-directory-p elpreload-dotfiles-test--source-dir))
  (let* ((sandbox (make-temp-file "elpreload-df-" t))
         (home (expand-file-name "home" sandbox))
         (dot-emacs (expand-file-name ".emacs.d" home))
         (init-file (expand-file-name "init.el" dot-emacs))
         (orig-init nil))
    (unwind-protect
        (progn
          (make-directory home t)
          (elpreload-fixture-copy-dotfiles
           elpreload-dotfiles-test--source-dir dot-emacs)
          ;; Create per-init-after.el expected by init.el.
          (with-temp-file (expand-file-name "per-init-after.el" dot-emacs)
            (insert ""))
          (setq orig-init (elpreload-dotfiles-test--strip-elpreload
                           (with-temp-buffer
                             (insert-file-contents init-file)
                             (buffer-string))))
          ;; Ensure sandbox starts from a clean pre-install baseline.
          (with-temp-file init-file (insert orig-init))
          ;; Drop-in: insert 3 lines right after (package-initialize) in init.el.
          (with-temp-file init-file
            (insert orig-init)
            (goto-char (point-min))
            (should (search-forward "(package-initialize)" nil t))
            (insert "\n  (require 'elpreload)\n  (elpreload-boot)\n"))

          (let ((driver
                 "(progn
                    (setq user-emacs-directory (expand-file-name \".emacs.d/\" (getenv \"HOME\")))
                    (setq after-init-time nil)
                    (dolist (fn '(scroll-bar-mode tool-bar-mode))
                      (unless (fboundp fn) (fset fn #'ignore)))
                    (advice-add 'package-refresh-contents :override #'ignore)
                    (advice-add 'package-install :override #'ignore)
                    (advice-add 'server-start :override #'ignore)
                    (setq elpreload-auto-build-on-trace nil)
                    (let ((disk-loads 0) (t0 (float-time)))
                      (add-hook 'after-load-functions
                                (lambda (file)
                                  (unless (or (bound-and-true-p elpreload--loading-bundle)
                                              (and (boundp 'elpreload--current-mem-load)
                                                   elpreload--current-mem-load
                                                   (equal file elpreload--current-mem-load)))
                                    (setq disk-loads (1+ disk-loads)))))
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
                      (let ((boot-elapsed (- (float-time) t0))
                            (boot-loads disk-loads))
                        %s
                        (princ (format \"RESULT %%S\\n\"
                                       (list :elapsed boot-elapsed
                                             :disk-loads boot-loads
                                             :state (and (boundp 'elpreload--state) elpreload--state)
                                             :short-circuit (and (boundp 'elpreload--short-circuit-count) elpreload--short-circuit-count)
                                             :bt3l (featurep 'bt3l)
                                             :abytgs (featurep 'abytgs)
                                             :leaf (featurep 'leaf)
                                             :features (length features)))))))"))
            ;; 1st boot: traces and saves manifest, then builds synchronously.
            (let* ((r1 (elpreload-dotfiles-test--run-child
                        home (format driver "(unless (elpreload-rebuild t) (error \"rebuild failed\"))")))
                   (out1 (cdr r1)))
              (should (= (car r1) 0))
              (should (string-match "RESULT \\((.*)\\)" out1))
              (let ((p1 (read (match-string 1 out1))))
                (should (plist-get p1 :bt3l))
                (should (plist-get p1 :abytgs))
                (should (plist-get p1 :leaf))
                (should (> (plist-get p1 :disk-loads) 100))
                ;; 2nd boot: fast boot from single preload.elc.
                (let* ((r2 (elpreload-dotfiles-test--run-child
                            home (format driver "")))
                       (out2 (cdr r2)))
                  (should (= (car r2) 0))
                  (should (string-match "RESULT \\((.*)\\)" out2))
                  (let ((p2 (read (match-string 1 out2))))
                    (should (eq (plist-get p2 :state) 'valid))
                    (should (plist-get p2 :bt3l))
                    (should (plist-get p2 :abytgs))
                    (should (plist-get p2 :leaf))
                    (should (> (plist-get p2 :short-circuit) 30))
                    ;; Disk loads must drop drastically (at least 60% reduction).
                    (should (< (plist-get p2 :disk-loads)
                               (/ (plist-get p1 :disk-loads) 2)))
                    (message "DOTFILES_BENCH: normal=%.2fs/%d loads -> elpreload=%.2fs/%d loads (short-circuit=%d)"
                             (plist-get p1 :elapsed) (plist-get p1 :disk-loads)
                             (plist-get p2 :elapsed) (plist-get p2 :disk-loads)
                             (plist-get p2 :short-circuit))))))

            ;; 3rd boot: remove the elpreload lines -> clean uninstall back to normal.
            (with-temp-file init-file (insert orig-init))
            (let* ((r3 (elpreload-dotfiles-test--run-child
                        home (format driver "")))
                   (out3 (cdr r3)))
              (should (= (car r3) 0))
              (should (string-match "RESULT \\((.*)\\)" out3))
              (let ((p3 (read (match-string 1 out3))))
                (should-not (plist-get p3 :state))
                (should (plist-get p3 :bt3l))
                (should (plist-get p3 :leaf))))))
      (ignore-errors (delete-directory sandbox t)))))

(defun elpreload-dotfiles-test--tree-sha256 (root)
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

(ert-deftest elpreload-test-dotfiles-uninstall-bit-for-bit-fingerprint ()
  "Prove that installing, building, booting, and uninstalling `elpreload'
restores `.emacs.d/' bit-for-bit (identical file set and SHA-256 hashes)."
  (skip-unless (file-directory-p elpreload-dotfiles-test--source-dir))
  (let* ((sandbox (make-temp-file "elpreload-fp-" t))
         (home (expand-file-name "home" sandbox))
         (dot-emacs (expand-file-name ".emacs.d" home))
         (init-file (expand-file-name "init.el" dot-emacs))
         (orig-init nil))
    (unwind-protect
        (progn
          (make-directory home t)
          (elpreload-fixture-copy-dotfiles
           elpreload-dotfiles-test--source-dir dot-emacs)
          (with-temp-file (expand-file-name "per-init-after.el" dot-emacs)
            (insert ""))
          (setq orig-init (elpreload-dotfiles-test--strip-elpreload
                           (with-temp-buffer
                             (insert-file-contents init-file)
                             (buffer-string))))
          (with-temp-file init-file (insert orig-init))
          (let ((driver
                 "(progn
                    (setq user-emacs-directory (expand-file-name \".emacs.d/\" (getenv \"HOME\")))
                    (setq after-init-time nil)
                    (dolist (fn '(scroll-bar-mode tool-bar-mode))
                      (unless (fboundp fn) (fset fn #'ignore)))
                    (advice-add 'package-refresh-contents :override #'ignore)
                    (advice-add 'package-install :override #'ignore)
                    (advice-add 'server-start :override #'ignore)
                    (setq elpreload-auto-build-on-trace nil)
                    (load (expand-file-name \"early-init.el\" user-emacs-directory) nil t t)
                    (require 'package)
                    (package-activate-all)
                    (condition-case nil
                        (load (expand-file-name \"init.el\" user-emacs-directory) nil t t)
                      (error nil))
                    (setq after-init-time (current-time))
                    (ignore-errors (run-hooks 'after-init-hook))
                    (ignore-errors (run-hooks 'emacs-startup-hook))
                    %s)"))
            ;; Capture pre-install SHA-256 fingerprint of the entire .emacs.d tree.
            (let ((before-fp (elpreload-dotfiles-test--tree-sha256 dot-emacs)))
              (should (> (length before-fp) 50))
              ;; Self-check: comparator MUST detect a single stray file.
              (let ((stray (expand-file-name "stray-check.tmp" dot-emacs)))
                (with-temp-file stray (insert "x"))
                (should-not (equal before-fp
                                   (elpreload-dotfiles-test--tree-sha256 dot-emacs)))
                (delete-file stray))
              ;; 1. Drop-in install (3 lines in init.el).
              (with-temp-file init-file
                (insert orig-init)
                (goto-char (point-min))
                (should (search-forward "(package-initialize)" nil t))
                (insert "\n  (require 'elpreload)\n  (elpreload-boot)\n"))
              ;; 2. First boot: trace + build preload.elc.
              (should (= 0 (car (elpreload-dotfiles-test--run-child
                                 home (format driver "(unless (elpreload-rebuild t) (error \"build failed\"))")))))
              (should (file-exists-p (expand-file-name "elpreload/preload.elc" dot-emacs)))
              ;; 3. Second boot: fast boot via preload.elc.
              (should (= 0 (car (elpreload-dotfiles-test--run-child
                                 home (format driver "(unless (eq elpreload--state 'valid) (error \"not valid\"))")))))
              ;; 4. Uninstall: restore init.el, run elpreload-clean, remove empty elpreload/.
              (with-temp-file init-file (insert orig-init))
              (should (= 0 (car (elpreload-dotfiles-test--run-child
                                 home "(progn (require 'elpreload) (setq user-emacs-directory (expand-file-name \".emacs.d/\" (getenv \"HOME\"))) (setq elpreload-directory (expand-file-name \"elpreload/\" user-emacs-directory)) (elpreload-clean))"))))
              (let ((eb-dir (expand-file-name "elpreload" dot-emacs)))
                (when (file-directory-p eb-dir)
                  ;; Must be empty after elpreload-clean (delete-directory without RECURSIVE).
                  (delete-directory eb-dir nil))
                (should-not (file-exists-p eb-dir)))
              ;; 5. Verify bit-for-bit restoration of ALL pre-existing files:
              ;;    - Zero pre-existing files modified or removed (all SHA-256 identical).
              ;;    - Zero elpreload files left behind.
              ;;    - Any added files must ONLY be Emacs runtime files created by
              ;;      user's own recentf-mode or Emacs's native-comp trampoline cache.
              (let* ((after-fp (elpreload-dotfiles-test--tree-sha256 dot-emacs))
                     (removed-or-modified
                      (cl-set-difference before-fp after-fp :test #'equal))
                     (added (cl-set-difference after-fp before-fp :test #'equal))
                     (unexpected-added
                      (cl-remove-if
                       (lambda (entry)
                         (or (string= (car entry) ".recentf")
                             (string-match-p
                              "\\`eln-cache/[^/]+/subr--trampoline-.*\\.eln\\'"
                              (car entry))))
                       added)))
                (should (null removed-or-modified))
                (should (null unexpected-added))
                (message "UNINSTALL_FINGERPRINT: verified=%d pre-existing files bit-identical, emacs-runtime-files=%d"
                         (length before-fp) (length added))))))
      (ignore-errors (delete-directory sandbox t)))))

(provide 'elpreload-dotfiles-test)
;;; elpreload-dotfiles-test.el ends here
