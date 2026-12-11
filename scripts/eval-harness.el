;;; eval-harness.el --- Non-invasive startup measurement harness -*- lexical-binding: t; -*-

;; Copyright (C) 2026 twofaults

;; Author: twofaults <twofaults@example.invalid>
;; Assisted-by: Antigravity:gemini-4-neon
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

;; Invoked by `scripts/eval-windows.ps1' (or manually via CLI) to measure
;; real Emacs startup time, load profile, runtime micro-benchmarks, and
;; full equivalence snapshots without editing or polluting the user's config.
;;
;; Environment variables read:
;;   ELPRELOAD_DIR            : isolated bundle directory (typically under %TEMP%)
;;   ELPRELOAD_EVAL_MODE      : "gui" or "batch"
;;   ELPRELOAD_EVAL_STATE_DIR : isolated directory for Emacs runtime state files
;;   ELPRELOAD_EVAL_OUT_SNAP  : path to write .eld snapshot (optional)
;;   ELPRELOAD_EVAL_OUT_JSON  : path to write .json snapshot / timing summary
;;   ELPRELOAD_EVAL_NO_OBARRAY: "1" to skip full obarray capture (pure timing run)
;;   ELPRELOAD_EVAL_BENCH     : "1" to include runtime micro-benchmarks
;;   ELPRELOAD_EVAL_BUILD     : "1" to run `(elpreload-rebuild t)' before exit
;;   ELPRELOAD_EVAL_CHECK_OLD : path to write old-.elc diagnostic JSON (optional)

;;; Code:

(require 'elpreload)
(require 'elpreload-diag)

(defvar recentf-save-file)
(defvar savehist-file)
(defvar save-place-file)
(defvar bookmark-default-file)
(defvar tramp-persistency-file-name)

(defun elpreload-eval-harness--apply-isolation ()
  "Redirect common Emacs state files to `ELPRELOAD_EVAL_STATE_DIR' if set."
  (let ((state-dir (getenv "ELPRELOAD_EVAL_STATE_DIR")))
    (when (and (stringp state-dir) (not (string-empty-p state-dir)))
      (let ((dir (file-name-as-directory (expand-file-name state-dir))))
        (make-directory dir t)
        (setq auto-save-list-file-prefix (expand-file-name "auto-save-list/.saves-" dir))
        (with-eval-after-load 'recentf
          (setq recentf-save-file (expand-file-name "recentf" dir)))
        (with-eval-after-load 'savehist
          (setq savehist-file (expand-file-name "history" dir)))
        (with-eval-after-load 'saveplace
          (setq save-place-file (expand-file-name "places" dir)))
        (with-eval-after-load 'bookmark
          (setq bookmark-default-file (expand-file-name "bookmarks" dir)))
        (with-eval-after-load 'tramp-cache
          (setq tramp-persistency-file-name (expand-file-name "tramp" dir)))))))

(defun elpreload-eval-harness--exit-cleanly (code)
  "Exit Emacs with CODE without running `kill-emacs-hook' to protect user files."
  (let ((kill-emacs-hook nil))
    (kill-emacs code)))

(defun elpreload-eval-harness--finalize ()
  "Finish profiling, optionally rebuild, write snapshot, and exit cleanly."
  (condition-case err
      (progn
        (elpreload-diag-disable-startup-profiler)
        (when (equal (getenv "ELPRELOAD_EVAL_BUILD") "1")
          (unless (bound-and-true-p elpreload--booted)
            (error "elpreload-boot was not called during init.el"))
          (unless (elpreload-rebuild t)
            (error "elpreload-rebuild failed (see *elpreload-log*)")))
        (require 'json)
        (let ((snap-file (getenv "ELPRELOAD_EVAL_OUT_SNAP"))
              (json-file (getenv "ELPRELOAD_EVAL_OUT_JSON"))
              (bench-p (equal (getenv "ELPRELOAD_EVAL_BENCH") "1"))
              (no-obarray-p (equal (getenv "ELPRELOAD_EVAL_NO_OBARRAY") "1"))
              (old-elc-json (getenv "ELPRELOAD_EVAL_CHECK_OLD")))
          (when (and old-elc-json (not (string-empty-p old-elc-json)))
            (let ((old (elpreload-diag-find-old-elcs user-emacs-directory))
                  (json-encoding-pretty-print t)
                  (coding-system-for-write 'utf-8-unix)
                  (dir (file-name-directory old-elc-json)))
              (when dir (make-directory dir t))
              (with-temp-file old-elc-json
                (insert (json-encode
                         (vconcat
                          (mapcar (lambda (p)
                                    `((file . ,(car p)) (major . ,(cdr p))))
                                  old))))
                (insert "\n"))))
          (cond
           ((and snap-file (not (string-empty-p snap-file)))
            (elpreload-diag-write-snapshot snap-file bench-p json-file no-obarray-p))
           ((and json-file (not (string-empty-p json-file)))
            (let ((snap (elpreload-diag-capture-snapshot bench-p no-obarray-p))
                  (json-encoding-pretty-print t)
                  (coding-system-for-write 'utf-8-unix)
                  (dir (file-name-directory json-file)))
              (when dir (make-directory dir t))
              (with-temp-file json-file
                (insert (json-encode (elpreload-diag--plist-to-jsonable snap)))
                (insert "\n"))))))
        (elpreload-eval-harness--exit-cleanly 0))
    (error
     (princ (format "ELPRELOAD_HARNESS_ERROR: %S\n" err) #'external-debugging-output)
     (when (get-buffer elpreload-log-buffer-name)
       (with-current-buffer elpreload-log-buffer-name
         (princ (buffer-string) #'external-debugging-output)))
     (elpreload-eval-harness--exit-cleanly 2))))

(defun elpreload-eval-harness-batch ()
  "Simulate startup in `-Q --batch' with state isolation."
  (elpreload-eval-harness--apply-isolation)
  (when (equal (getenv "ELPRELOAD_EVAL_BUILD") "1")
    (setq elpreload-auto-build-on-trace nil
          elpreload-auto-rebuild-on-stale nil))
  (let ((user-dir (expand-file-name user-emacs-directory)))
    (setq after-init-time nil
          before-init-time (current-time))
    ;; Avoid colliding with a live Emacs server during batch evaluation.
    (with-eval-after-load 'server
      (advice-add 'server-start :override #'ignore))
    (when (equal (getenv "ELPRELOAD_DIAG_PROFILE") "1")
      (elpreload-diag-enable-startup-profiler))
    (let ((early (expand-file-name "early-init.el" user-dir))
          (init (expand-file-name "init.el" user-dir)))
      (when (file-readable-p early)
        (load early nil t t))
      (when (bound-and-true-p package-enable-at-startup)
        (require 'package)
        (package-activate-all))
      (when (file-readable-p init)
        (load init nil t t)))
    (setq after-init-time (current-time))
    (run-hooks 'after-init-hook)
    (run-hooks 'emacs-startup-hook)
    (elpreload-eval-harness--finalize)))

;; When loaded via `-l scripts/eval-harness.el' during real GUI startup
;; (command-line step 22, right before `emacs-startup-hook'), register the
;; finalizer at depth 99 so every startup hook completes first.
(when (equal (getenv "ELPRELOAD_EVAL_MODE") "gui")
  (when (equal (getenv "ELPRELOAD_EVAL_BUILD") "1")
    (setq elpreload-auto-build-on-trace nil
          elpreload-auto-rebuild-on-stale nil))
  (elpreload-eval-harness--apply-isolation)
  (add-hook 'emacs-startup-hook #'elpreload-eval-harness--finalize 99))

(provide 'elpreload-eval-harness)
;;; eval-harness.el ends here
