;;; eval-probe.el --- Zero-dependency startup timeline & load/require probe -*- lexical-binding: t; -*-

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

;; Ultra-lightweight startup instrumentation loaded at the very beginning of
;; an isolated overlay `early-init.el' so both unmodified Control (no elpreload)
;; and Treatment (elpreload ON) runs are measured identically from before
;; `early-init.el' through `window-setup-hook'.
;;
;; CRITICAL DESIGN INVARIANT:
;;   This file has ZERO top-level `require' calls.  In pure timing runs
;;   (`ELPRELOAD_EVAL_TIMING_ONLY=1'), neither `elpreload' nor `elpreload-diag'
;;   is ever loaded during a Control (vanilla) run.  In full equivalence /
;;   profile runs, `elpreload-diag' is loaded ONLY AFTER all startup hooks and
;;   profiler hooks have completed and been removed, preserving symmetric
;;   `obarray' state between Control and Treatment.

;;; Code:

(defvar native-comp-enable-subr-trampolines)
(defvar recentf-save-file)
(defvar savehist-file)
(defvar save-place-file)
(defvar bookmark-default-file)
(defvar tramp-persistency-file-name)
(defvar package-user-dir)
(defvar package-quickstart-file)
(defvar package-gnupghome-dir)
(defvar native-comp-eln-load-path)
(defvar custom-theme-directory)
(defvar user-lisp-directory)
(defvar elpreload-directory)
(defvar elpreload-auto-build-on-trace)
(defvar elpreload-auto-rebuild-on-stale)
(defvar elpreload--booted)
(defvar elpreload--state)
(defvar elpreload--bundle-file-count)
(defvar elpreload--load-time)
(defvar elpreload--short-circuit-count)
(defvar elpreload--loading-bundle)
(defvar elpreload--current-mem-load)
(defvar elpreload-log-buffer-name)

(declare-function elpreload-rebuild "elpreload-build")
(declare-function elpreload-diag-find-old-elcs "elpreload-diag")
(declare-function elpreload-diag-write-snapshot "elpreload-diag")
(declare-function desktop-owner "desktop")
(declare-function desktop-release-lock "desktop")
(declare-function startup-redirect-eln-cache "startup")
(declare-function profiler-cpu-running-p "profiler.c" ())
(declare-function profiler-cpu-log "profiler.c" ())
(declare-function profiler-cpu-stop "profiler.c" ())
(declare-function profiler-cpu-start "profiler.c" (sampling-interval))

(defvar elpreload-probe--t-spawn nil)
(defvar elpreload-probe--t-early-start nil)
(defvar elpreload-probe--t-early-end nil)
(defvar elpreload-probe--t-init-start nil)
(defvar elpreload-probe--t-init-end nil)
(defvar elpreload-probe--t-after-init-end nil)
(defvar elpreload-probe--t-command-line nil)
(defvar elpreload-probe--t-command-line-end nil)
(defvar elpreload-probe--echo-message-sec 0.0)
(defvar elpreload-probe--run-time-start nil
  "Process run time when `command-line-1' started.")
(defvar elpreload-probe--startup-cpu-sec 0.0
  "Processor time from `command-line-1' to `emacs-startup-hook'.")
(defvar elpreload-probe--redisplays 0
  "Redisplays from `command-line-1' to `emacs-startup-hook'.")
(defvar elpreload-probe--first-redisplay nil
  "Name of the startup stage in which the first redisplay happened.")
(defvar elpreload-probe--cpu-profile nil
  "Log of the processor profiler for the same stretch, or nil.")
(defvar elpreload-probe--t-startup-start nil)
(defvar elpreload-probe--t-startup-end nil)
(defvar elpreload-probe--t-window-setup-end nil)

(defvar elpreload-probe--profiling nil)
(defvar elpreload-probe--stack nil
  "Call stack of `(START-TIME . CHILD-SEC)' for exclusive self-time tracking.")
(defvar elpreload-probe--events nil
  "Recorded load/require profile events in reverse chronological order.")
(defvar elpreload-probe--disk-loads 0
  "Real disk loads counted via `after-load-functions' outside `preload.elc'.")
(defvar elpreload-probe--short-circuited 0
  "Direct `load' calls short-circuited during profiled startup.")
(defvar elpreload-probe--late-loads nil
  "Files loaded after `after-init-hook' and before `emacs-startup-hook'.")
(defvar elpreload-probe--char-lookups nil
  "List of (CHAR MS FAMILY) for the characters of ELPRELOAD_EVAL_PROBE_CHARS.")
(defvar elpreload-probe--char-font-function #'internal-char-font
  "Function that finds the font of a character: (nil CHAR) -> (FONT . CODE).")
(defvar elpreload-probe--forms-info nil
  "List (TOTAL LINE TEXT) when only the first forms of `init.el' ran.")
(defvar elpreload-probe--finalized nil)
(defvar elpreload-probe--init-error nil
  "Printed error that aborted the measured `init.el', or nil.")

(defun elpreload-probe--round-ms (sec)
  "Convert SEC (float seconds) to milliseconds rounded to 0.01 ms."
  (if (numberp sec)
      (/ (round (* (max 0.0 (float sec)) 100000.0)) 100.0)
    0.0))

(defun elpreload-probe--parse-env-float (name)
  "Parse positive floating-point epoch value from env var NAME, or nil."
  (let ((s (getenv name)))
    (when (and (stringp s) (string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'" s))
      (string-to-number s))))

(defun elpreload-probe--categorize (path)
  "Classify PATH into elpreload/elpa/mylisps/el-get/stdlib/other."
  (let ((s (and (stringp path) (downcase (subst-char-in-string ?\\ ?/ path)))))
    (cond
     ((null s) "other")
     ((string-match-p "/elpreload\\(?:/\\|\\.elc?\\'\\)" s) "elpreload")
     ((string-match-p "/elpa/" s) "elpa")
     ((string-match-p "/mylisps?/" s) "mylisps")
     ((string-match-p "/el-get/" s) "el-get")
     ((and (boundp 'lisp-directory)
           (stringp lisp-directory)
           (string-prefix-p (downcase (subst-char-in-string
                                       ?\\ ?/ (expand-file-name lisp-directory)))
                            s))
      "stdlib")
     (t "other"))))

(defun elpreload-probe--after-load-counter (file)
  "Count every real disk file load (including C `Frequire') outside `preload.elc'."
  (unless (or (bound-and-true-p elpreload--loading-bundle)
              (and (boundp 'elpreload--current-mem-load)
                   elpreload--current-mem-load
                   (equal file elpreload--current-mem-load)))
    (setq elpreload-probe--disk-loads (1+ elpreload-probe--disk-loads))
    (when (and elpreload-probe--t-after-init-end
               (not elpreload-probe--t-startup-start))
      (push file elpreload-probe--late-loads))))

(defun elpreload-probe--record-timed (kind name file-hint short-p total-sec self-sec)
  "Push a single profiling record for KIND (`load' or `require')."
  (let ((target (or file-hint name)))
    (push (list :kind kind
                :name name
                :file target
                :category (elpreload-probe--categorize target)
                :total-ms (elpreload-probe--round-ms total-sec)
                :self-ms (elpreload-probe--round-ms self-sec)
                :short-circuited (not (null short-p)))
          elpreload-probe--events)))

(defun elpreload-probe--load-advice
    (orig file &optional noerror nomessage nosuffix must-suffix)
  "Measure inclusive and exclusive time of Lisp `load' calls."
  (if (bound-and-true-p elpreload--loading-bundle)
      (funcall orig file noerror nomessage nosuffix must-suffix)
    (let* ((t0 (float-time))
           (frame (cons t0 0.0))
           (before-sc (or (and (boundp 'elpreload--short-circuit-count)
                               elpreload--short-circuit-count)
                          0))
           (before-lh load-history)
           (elpreload-probe--stack (cons frame elpreload-probe--stack))
           (res (funcall orig file noerror nomessage nosuffix must-suffix))
           (total (- (float-time) t0))
           (self (max 0.0 (- total (cdr frame))))
           (after-sc (or (and (boundp 'elpreload--short-circuit-count)
                              elpreload--short-circuit-count)
                         0))
           (was-sc (> after-sc before-sc)))
      (when (cdr elpreload-probe--stack)
        (let ((parent (cadr elpreload-probe--stack)))
          (setcdr parent (+ (cdr parent) total))))
      (when res
        (if was-sc
            (setq elpreload-probe--short-circuited
                  (1+ elpreload-probe--short-circuited))
          (let ((resolved (if (and (not (eq load-history before-lh))
                                   (consp (car load-history))
                                   (stringp (caar load-history)))
                              (caar load-history)
                            (format "%s" file))))
            (elpreload-probe--record-timed "load" (format "%s" file)
                                          resolved nil total self))))
      res)))

(defun elpreload-probe--require-advice (orig feature &optional filename noerror)
  "Measure inclusive and exclusive time of `require' calls that actually load."
  (if (or (bound-and-true-p elpreload--loading-bundle)
          (memq feature features))
      (funcall orig feature filename noerror)
    (let* ((t0 (float-time))
           (frame (cons t0 0.0))
           (before-sc (or (and (boundp 'elpreload--short-circuit-count)
                               elpreload--short-circuit-count)
                          0))
           (before-lh load-history)
           (elpreload-probe--stack (cons frame elpreload-probe--stack))
           (res (funcall orig feature filename noerror))
           (total (- (float-time) t0))
           (self (max 0.0 (- total (cdr frame))))
           (after-sc (or (and (boundp 'elpreload--short-circuit-count)
                              elpreload--short-circuit-count)
                         0))
           (was-sc (> after-sc before-sc)))
      (when (cdr elpreload-probe--stack)
        (let ((parent (cadr elpreload-probe--stack)))
          (setcdr parent (+ (cdr parent) total))))
      (when res
        (if was-sc
            (setq elpreload-probe--short-circuited
                  (1+ elpreload-probe--short-circuited))
          (let ((resolved (cond
                           ((and (not (eq load-history before-lh))
                                 (consp (car load-history))
                                 (stringp (caar load-history)))
                            (caar load-history))
                           ((stringp filename) filename)
                           (t (symbol-name feature)))))
            (elpreload-probe--record-timed "require" (symbol-name feature)
                                          resolved nil total self))))
      res)))

(defun elpreload-probe--call-without-native-comp-loading (fn)
  "Call FN, which advises primitives, without loading the native compiler.
Mirrors `elpreload--call-without-native-comp-loading'; duplicated because
this file must not `require' `elpreload' before Control runs finish."
  ;; `features' is not special by default (`make-var-non-special'), so
  ;; declare it locally to make the `let' below a dynamic binding.
  (with-suppressed-warnings ((lexical features))
    (defvar features))
  (let ((native-comp-enable-subr-trampolines nil))
    (if (and (< emacs-major-version 30) (featurep 'native-compile))
        (let ((features (remq 'native-compile features)))
          (funcall fn))
      (funcall fn))))

(defun elpreload-probe--enable-profiler ()
  "Install startup `load', `require', and `after-load-functions' probes."
  (unless elpreload-probe--profiling
    (setq elpreload-probe--profiling t
          elpreload-probe--stack nil
          elpreload-probe--events nil
          elpreload-probe--disk-loads 0
          elpreload-probe--short-circuited 0)
    (elpreload-probe--call-without-native-comp-loading
     (lambda ()
       (advice-add 'load :around #'elpreload-probe--load-advice
                   '((depth . -95)))
       (advice-add 'require :around #'elpreload-probe--require-advice
                   '((depth . -95)))))
    (add-hook 'after-load-functions #'elpreload-probe--after-load-counter -95)))

(defun elpreload-probe--disable-profiler ()
  "Remove all startup profiling advices and hooks cleanly."
  (when elpreload-probe--profiling
    (elpreload-probe--call-without-native-comp-loading
     (lambda ()
       (advice-remove 'load #'elpreload-probe--load-advice)
       (advice-remove 'require #'elpreload-probe--require-advice)))
    (remove-hook 'after-load-functions #'elpreload-probe--after-load-counter)
    (setq elpreload-probe--profiling nil)))

(defun elpreload-probe--apply-isolation ()
  "Redirect common Emacs state files to `ELPRELOAD_EVAL_STATE_DIR' if set."
  (let ((state-dir (getenv "ELPRELOAD_EVAL_STATE_DIR")))
    (when (and (stringp state-dir) (not (string-empty-p state-dir)))
      (let ((dir (file-name-as-directory (expand-file-name state-dir))))
        (make-directory dir t)
        (when (fboundp 'startup-redirect-eln-cache)
          (ignore-errors
            (startup-redirect-eln-cache (expand-file-name "eln-cache/" dir))))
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
          (setq tramp-persistency-file-name (expand-file-name "tramp" dir))))))
  (when (equal (getenv "ELPRELOAD_EVAL_SUPPRESS_SERVER") "1")
    (with-eval-after-load 'server
      (advice-add 'server-start :override #'ignore))))

(defun elpreload-probe--phases-plist ()
  "Compute startup phase breakdown plist in milliseconds."
  (let* ((t-sp elpreload-probe--t-spawn)
         (t-es (or elpreload-probe--t-early-start (float-time)))
         (t-ee (or elpreload-probe--t-early-end t-es))
         (t-is (or elpreload-probe--t-init-start t-ee))
         (t-ie (or elpreload-probe--t-init-end t-is))
         (t-ae (or elpreload-probe--t-after-init-end t-ie))
         (t-ss (or elpreload-probe--t-startup-start t-ae))
         (t-cl (or elpreload-probe--t-command-line t-ss))
         (t-ce (min t-ss (or elpreload-probe--t-command-line-end t-ss)))
         (t-se (or elpreload-probe--t-startup-end t-ss))
         (t-we (or elpreload-probe--t-window-setup-end t-se))
         (bundle-sec (or (and (boundp 'elpreload--load-time)
                              (numberp elpreload--load-time)
                              elpreload--load-time)
                         0.0))
         (init-file-sec (max 0.0 (- t-ie t-is))))
    (list :spawn-to-early-ms (if t-sp (elpreload-probe--round-ms (- t-es t-sp)) 0.0)
          :early-init-ms (elpreload-probe--round-ms (- t-ee t-es))
          :pre-init-ms (elpreload-probe--round-ms (- t-is t-ee))
          :init-file-ms (elpreload-probe--round-ms init-file-sec)
          :bundle-load-ms (elpreload-probe--round-ms bundle-sec)
          :init-other-ms (elpreload-probe--round-ms (max 0.0 (- init-file-sec bundle-sec)))
          :after-init-hook-ms (elpreload-probe--round-ms (- t-ae t-ie))
          :before-command-line-ms (elpreload-probe--round-ms (- t-cl t-ae))
          :command-line-ms (elpreload-probe--round-ms (max 0.0 (- t-ce t-cl)))
          :echo-message-ms (elpreload-probe--round-ms
                            elpreload-probe--echo-message-sec)
          :after-command-line-ms (elpreload-probe--round-ms (- t-ss t-ce))
          :startup-cpu-ms (elpreload-probe--round-ms
                           elpreload-probe--startup-cpu-sec)
          :emacs-startup-hook-ms (elpreload-probe--round-ms (- t-se t-ss))
          :window-setup-hook-ms (elpreload-probe--round-ms (- t-we t-se))
          :total-emacs-ms (elpreload-probe--round-ms (- t-we t-es))
          :total-from-spawn-ms (if t-sp (elpreload-probe--round-ms (- t-we t-sp)) 0.0))))

(defun elpreload-probe-profile-summary (&optional top-n)
  "Summarize profiled `load'/`require' events with TOP-N slowest by self-ms."
  (let* ((n (or top-n 20))
         (events (reverse elpreload-probe--events))
         (by-cat (make-hash-table :test #'equal))
         (total-self-ms 0.0)
         (load-calls 0)
         (req-calls 0))
    (dolist (ev events)
      (let* ((cat (plist-get ev :category))
             (sms (plist-get ev :self-ms))
             (cur (or (gethash cat by-cat) (cons 0 0.0))))
        (if (string= (plist-get ev :kind) "require")
            (setq req-calls (1+ req-calls))
          (setq load-calls (1+ load-calls)))
        (setq total-self-ms (+ total-self-ms sms))
        (puthash cat (cons (1+ (car cur)) (+ (cdr cur) sms)) by-cat)))
    (let* ((sorted (sort (copy-sequence events)
                         (lambda (a b)
                           (> (plist-get a :self-ms) (plist-get b :self-ms)))))
           (top (let ((acc nil) (i 0))
                  (dolist (x sorted (nreverse acc))
                    (when (< i n)
                      (push x acc)
                      (setq i (1+ i))))))
           (cat-list nil))
      (maphash (lambda (k v)
                 (push (list :category k
                             :count (car v)
                             :self-ms (/ (round (* (cdr v) 100.0)) 100.0))
                       cat-list))
               by-cat)
      (setq cat-list (sort cat-list
                           (lambda (a b)
                             (> (plist-get a :self-ms) (plist-get b :self-ms)))))
      (list :disk-load-count elpreload-probe--disk-loads
            :profiled-load-calls load-calls
            :profiled-require-calls req-calls
            :short-circuited-calls elpreload-probe--short-circuited
            :total-self-ms (/ (round (* total-self-ms 100.0)) 100.0)
            :by-category cat-list
            :top-loads top))))

(defun elpreload-probe--json-bool (val)
  "Encode Lisp boolean VAL as JSON literal."
  (if val "true" "false"))

(defun elpreload-probe--font-family-name (family)
  "Return the name of FAMILY, a symbol or string, as readable text.
Windows may return a name in the encoding of the system (Shift_JIS for
\"MS Gothic\" in Japanese), which stays raw bytes in the string."
  (let ((name (format "%s" family)))
    (if (and (string-match-p "[\x3fff80-\x3fffff]" name)
             locale-coding-system)
        (decode-coding-string (encode-coding-string name 'raw-text)
                              locale-coding-system)
      name)))

(defun elpreload-probe--lookup-chars (chars)
  "Return (CHAR MS FAMILY) for each of CHARS, looked up once in this order.
MS is the time of the lookup in `elpreload-probe--char-font-function', the
search redisplay makes for a character the face has no glyph for.  FAMILY is
the family of the font found, or nil."
  (mapcar (lambda (char)
            (let* ((start (float-time))
                   (found (funcall elpreload-probe--char-font-function nil char))
                   (ms (* 1000.0 (- (float-time) start))))
              (list char ms
                    (and found
                         (elpreload-probe--font-family-name
                          (font-get (car found) :family))))))
          chars))

(defun elpreload-probe--measure-chars ()
  "Look up the fonts of the code points in ELPRELOAD_EVAL_PROBE_CHARS.
The code points are hexadecimal, separated by commas.  A graphic display is
needed; the result is `elpreload-probe--char-lookups'."
  (let ((specs (split-string (or (getenv "ELPRELOAD_EVAL_PROBE_CHARS") "")
                             "," t)))
    (when (and specs (display-graphic-p))
      (setq elpreload-probe--char-lookups
            (elpreload-probe--lookup-chars
             (mapcar (lambda (spec) (string-to-number spec 16)) specs))))))

(defun elpreload-probe--json-str (s)
  "Encode string S as JSON string literal without requiring `json'."
  (concat "\""
          (replace-regexp-in-string
           "[\"\\\\\x00-\x1f]"
           (lambda (c)
             (let ((ch (aref c 0)))
               (cond ((memq ch '(?\" ?\\)) (concat "\\" c))
                     (t (format "\\u%04x" ch)))))
           (format "%s" s) t t)
          "\""))

(defun elpreload-probe--write-timing-json (file)
  "Write minimal timing & phase JSON to FILE with ZERO external `require'."
  (let* ((dir (file-name-directory file))
         (init-sec (when (and (boundp 'before-init-time) before-init-time
                              (boundp 'after-init-time) after-init-time)
                     (float-time (time-subtract after-init-time before-init-time))))
         (ph (elpreload-probe--phases-plist))
         (eb-loaded (featurep 'elpreload))
         (eb-booted (bound-and-true-p elpreload--booted))
         (eb-state (if (boundp 'elpreload--state) (symbol-name elpreload--state) "unloaded"))
         (eb-mods (or (and (boundp 'elpreload--bundle-file-count) elpreload--bundle-file-count) 0))
         (eb-sc (or (and (boundp 'elpreload--short-circuit-count) elpreload--short-circuit-count) 0))
         (coding-system-for-write 'utf-8-unix))
    (when dir (make-directory dir t))
    (with-temp-file file
      (insert
       (format
        "{\n  \"init-error\": %s,\n  \"native-comp-available\": %s,\n  \"package-quickstart\": %s,\n  \"package-quickstart-file-exists\": %s,\n  \"loads-after-init-hook\": [%s],\n  \"redisplays-before-startup-hook\": %d,\n  \"first-redisplay\": %s,\n  \"forms-total\": %s,\n  \"form-line\": %s,\n  \"form-text\": %s,\n  \"char-lookups\": [%s],\n  \"elpreload\": {\n    \"loaded\": %s,\n    \"booted\": %s,\n    \"state\": %s,\n    \"modules\": %d,\n    \"short-circuit-count\": %d\n  },\n  \"timing\": {\n    \"init-sec\": %s,\n    \"gcs-done\": %d,\n    \"gc-elapsed\": %.4f,\n    \"disk-load-count\": %d,\n    \"phases\": {\n      \"spawn-to-early-ms\": %.2f,\n      \"early-init-ms\": %.2f,\n      \"pre-init-ms\": %.2f,\n      \"init-file-ms\": %.2f,\n      \"bundle-load-ms\": %.2f,\n      \"init-other-ms\": %.2f,\n      \"after-init-hook-ms\": %.2f,\n      \"before-command-line-ms\": %.2f,\n      \"command-line-ms\": %.2f,\n      \"echo-message-ms\": %.2f,\n      \"after-command-line-ms\": %.2f,\n      \"startup-cpu-ms\": %.2f,\n      \"emacs-startup-hook-ms\": %.2f,\n      \"window-setup-hook-ms\": %.2f,\n      \"total-emacs-ms\": %.2f,\n      \"total-from-spawn-ms\": %.2f\n    }\n  }\n}\n"
        (if elpreload-probe--init-error
            (elpreload-probe--json-str elpreload-probe--init-error)
          "null")
        (elpreload-probe--json-bool (and (fboundp 'native-comp-available-p)
                                        (native-comp-available-p)))
        (elpreload-probe--json-bool (bound-and-true-p package-quickstart))
        ;; `package-activate-all' uses the file whenever it is readable.
        (elpreload-probe--json-bool
         (and (bound-and-true-p package-quickstart-file)
              (or (file-readable-p package-quickstart-file)
                  (file-readable-p (concat package-quickstart-file "c")))))
        (mapconcat #'elpreload-probe--json-str
                   (reverse elpreload-probe--late-loads) ", ")
        elpreload-probe--redisplays
        (if elpreload-probe--first-redisplay
            (elpreload-probe--json-str elpreload-probe--first-redisplay)
          "null")
        (or (nth 0 elpreload-probe--forms-info) "null")
        (or (nth 1 elpreload-probe--forms-info) "null")
        (if (nth 2 elpreload-probe--forms-info)
            (elpreload-probe--json-str (nth 2 elpreload-probe--forms-info))
          "null")
        (mapconcat
         (lambda (entry)
           (format "{\"char\": %d, \"ms\": %.2f, \"font\": %s}"
                   (nth 0 entry) (nth 1 entry)
                   (if (nth 2 entry)
                       (elpreload-probe--json-str (nth 2 entry))
                     "null")))
         elpreload-probe--char-lookups ", ")
        (elpreload-probe--json-bool eb-loaded)
        (elpreload-probe--json-bool eb-booted)
        (elpreload-probe--json-str eb-state)
        eb-mods
        eb-sc
        (if init-sec (format "%.6f" init-sec) "false")
        gcs-done
        (float gc-elapsed)
        elpreload-probe--disk-loads
        (plist-get ph :spawn-to-early-ms)
        (plist-get ph :early-init-ms)
        (plist-get ph :pre-init-ms)
        (plist-get ph :init-file-ms)
        (plist-get ph :bundle-load-ms)
        (plist-get ph :init-other-ms)
        (plist-get ph :after-init-hook-ms)
        (plist-get ph :before-command-line-ms)
        (plist-get ph :command-line-ms)
        (plist-get ph :echo-message-ms)
        (plist-get ph :after-command-line-ms)
        (plist-get ph :startup-cpu-ms)
        (plist-get ph :emacs-startup-hook-ms)
        (plist-get ph :window-setup-hook-ms)
        (plist-get ph :total-emacs-ms)
        (plist-get ph :total-from-spawn-ms))))))

(defun elpreload-probe--exit-cleanly (code)
  "Exit Emacs with CODE without running `kill-emacs-hook' to protect user files.
A desktop lock taken by this process is released first, because skipping
`kill-emacs-hook' would otherwise leave it in the user's directory."
  (when (and (fboundp 'desktop-owner) (fboundp 'desktop-release-lock)
             (eql (ignore-errors (desktop-owner)) (emacs-pid)))
    (ignore-errors (desktop-release-lock)))
  (let ((kill-emacs-hook nil))
    (kill-emacs code)))

(defun elpreload-probe--mark-init-start ()
  "Record `before-init-hook' timestamp."
  (unless elpreload-probe--t-init-start
    (setq elpreload-probe--t-init-start (float-time))))

(defun elpreload-probe--mark-init-end ()
  "Record `after-init-hook' start timestamp."
  (unless elpreload-probe--t-init-end
    (setq elpreload-probe--t-init-end (float-time))))

(defun elpreload-probe--mark-after-init-end ()
  "Record `after-init-hook' completion timestamp."
  (setq elpreload-probe--t-after-init-end (float-time)))

(defun elpreload-probe--mark-command-line (&rest _)
  "Record the time `command-line-1' starts, and profile from there."
  (setq elpreload-probe--run-time-start (float-time (get-internal-run-time))
        elpreload-probe--t-command-line (float-time))
  (when (and (equal (getenv "ELPRELOAD_EVAL_PROFILE") "1")
             (fboundp 'profiler-cpu-start))
    ;; Sample every millisecond.
    (ignore-errors (profiler-cpu-start 1000000))))

(defun elpreload-probe--mark-command-line-end (&rest _)
  "Record the time `command-line-1' returns."
  (setq elpreload-probe--t-command-line-end (float-time)))

(defun elpreload-probe--time-echo-message (fn &rest args)
  "Call FN with ARGS and record how long the startup message took."
  (let ((start (float-time)))
    (prog1 (apply fn args)
      (setq elpreload-probe--echo-message-sec (- (float-time) start)))))

(defun elpreload-probe--note-redisplay (&rest _)
  "Note where the first redisplay happens and count the late ones.
This runs once per redisplay, from `pre-redisplay-function'; the hook
`pre-redisplay-functions' would run once per window instead."
  (unless elpreload-probe--first-redisplay
    (setq elpreload-probe--first-redisplay
          (cond (elpreload-probe--t-startup-start "emacs-startup-hook or later")
                (elpreload-probe--t-command-line "command-line-1")
                (elpreload-probe--t-after-init-end "before command-line-1")
                (elpreload-probe--t-init-end "after-init-hook")
                (elpreload-probe--t-init-start "init.el")
                (t "before init.el"))))
  (when (and elpreload-probe--t-command-line
             (not elpreload-probe--t-startup-start))
    (setq elpreload-probe--redisplays (1+ elpreload-probe--redisplays))))

(defun elpreload-probe--mark-startup-start ()
  "Record `emacs-startup-hook' start timestamp and stop profiling."
  (setq elpreload-probe--t-startup-start (float-time))
  (when elpreload-probe--run-time-start
    (setq elpreload-probe--startup-cpu-sec
          (- (float-time (get-internal-run-time))
             elpreload-probe--run-time-start)))
  (when (and (fboundp 'profiler-cpu-running-p) (profiler-cpu-running-p))
    (profiler-cpu-stop)
    (setq elpreload-probe--cpu-profile (profiler-cpu-log))))

(defun elpreload-probe--format-cpu-profile (log &optional top-n)
  "Format profiler LOG as text lines for the TOP-N busiest functions.
LOG maps backtrace vectors, innermost frame first, to sample counts."
  (let ((self (make-hash-table :test #'equal))
        (total (make-hash-table :test #'equal))
        (samples 0)
        (name (lambda (f)
                (if (or (symbolp f) (stringp f)) (format "%s" f) "<anonymous>"))))
    (maphash
     (lambda (backtrace count)
       (let ((frames (delete-dups
                      (mapcar name (delq nil (append backtrace nil))))))
         (when frames
           (setq samples (+ samples count))
           (puthash (funcall name (aref backtrace 0))
                    (+ count (gethash (funcall name (aref backtrace 0)) self 0))
                    self)
           (dolist (f frames)
             (puthash f (+ count (gethash f total 0)) total)))))
     log)
    (let ((table (lambda (title counts)
                   (let (rows)
                     (maphash (lambda (f c) (push (cons f c) rows)) counts)
                     (concat
                      title "\n"
                      (mapconcat
                       (lambda (row) (format "  %5d  %s\n" (cdr row) (car row)))
                       (seq-take (sort rows (lambda (a b) (> (cdr a) (cdr b))))
                                 (or top-n 10))
                       ""))))))
      (concat (format "samples (1 ms each): %d\n" samples)
              (funcall table "innermost function:" self)
              (funcall table "including callees:" total)))))

(defun elpreload-probe--write-cpu-profile (json-file)
  "Write the collected processor profile next to JSON-FILE."
  (when (and elpreload-probe--cpu-profile json-file
             (not (string-empty-p json-file)))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file (concat json-file ".cpu-profile.txt")
        (insert (elpreload-probe--format-cpu-profile
                 elpreload-probe--cpu-profile))))))

(defun elpreload-probe--mark-startup-end ()
  "Record `emacs-startup-hook' completion timestamp."
  (setq elpreload-probe--t-startup-end (float-time)))

(defun elpreload-probe--mark-window-setup-end ()
  "Record `window-setup-hook' completion timestamp."
  (setq elpreload-probe--t-window-setup-end (float-time)))

(defun elpreload-probe--remove-all-hooks ()
  "Remove all temporary probe hooks and advices cleanly."
  (elpreload-probe--disable-profiler)
  (remove-hook 'after-load-functions #'elpreload-probe--after-load-counter)
  (remove-hook 'before-init-hook #'elpreload-probe--mark-init-start)
  (remove-hook 'after-init-hook #'elpreload-probe--mark-init-end)
  (remove-hook 'after-init-hook #'elpreload-probe--measure-chars)
  (remove-hook 'after-init-hook #'elpreload-probe--mark-after-init-end)
  (advice-remove 'command-line-1 #'elpreload-probe--mark-command-line)
  (advice-remove 'command-line-1 #'elpreload-probe--mark-command-line-end)
  (advice-remove 'display-startup-echo-area-message
                 #'elpreload-probe--time-echo-message)
  (remove-function pre-redisplay-function #'elpreload-probe--note-redisplay)
  (remove-hook 'emacs-startup-hook #'elpreload-probe--mark-startup-start)
  (remove-hook 'emacs-startup-hook #'elpreload-probe--mark-startup-end)
  (remove-hook 'window-setup-hook #'elpreload-probe--mark-window-setup-end)
  (remove-hook 'window-setup-hook #'elpreload-probe--finalize))

(defun elpreload-probe--finalize ()
  "Finalize measurement, optionally build/snapshot, and exit cleanly."
  (unless elpreload-probe--finalized
    (setq elpreload-probe--finalized t)
    (unless elpreload-probe--t-window-setup-end
      (setq elpreload-probe--t-window-setup-end (float-time)))
    (elpreload-probe--remove-all-hooks)
    (ignore-errors
      (elpreload-probe--write-cpu-profile (getenv "ELPRELOAD_EVAL_OUT_JSON")))
    (condition-case err
        (let ((timing-only (equal (getenv "ELPRELOAD_EVAL_TIMING_ONLY") "1"))
              (build-p (equal (getenv "ELPRELOAD_EVAL_BUILD") "1"))
              (snap-file (getenv "ELPRELOAD_EVAL_OUT_SNAP"))
              (json-file (getenv "ELPRELOAD_EVAL_OUT_JSON"))
              (bench-p (equal (getenv "ELPRELOAD_EVAL_BENCH") "1"))
              (no-obarray-p (equal (getenv "ELPRELOAD_EVAL_NO_OBARRAY") "1"))
              (old-elc-json (getenv "ELPRELOAD_EVAL_CHECK_OLD"))
              (lib-dir (getenv "ELPRELOAD_LIB_DIR")))
          (if (and timing-only (not build-p)
                   (or (null snap-file) (string-empty-p snap-file)))
              (when (and json-file (not (string-empty-p json-file)))
                (elpreload-probe--write-timing-json json-file))
            ;; Full snapshot / build run: load elpreload-diag only AFTER startup finished.
            (when (and (stringp lib-dir) (not (string-empty-p lib-dir)))
              (add-to-list 'load-path lib-dir))
            (require 'elpreload)
            (require 'elpreload-diag)
            (when build-p
              (unless (bound-and-true-p elpreload--booted)
                (error "elpreload-boot was not called during init.el"))
              (unless (elpreload-rebuild t)
                (error "elpreload-rebuild failed (see *elpreload-log*)")))
            (when (and old-elc-json (not (string-empty-p old-elc-json)))
              (require 'json)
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
              (elpreload-probe--write-timing-json json-file))))
          (elpreload-probe--exit-cleanly 0))
      (error
       (princ (format "ELPRELOAD_PROBE_ERROR: %S\n" err) #'external-debugging-output)
       (when (and (boundp 'elpreload-log-buffer-name)
                  (get-buffer elpreload-log-buffer-name))
         (with-current-buffer elpreload-log-buffer-name
           (princ (buffer-string) #'external-debugging-output)))
       (elpreload-probe--exit-cleanly 2)))))

(defun elpreload-probe--search-real-eln-cache ()
  "Also search the user's real `eln-cache' for already compiled `.eln' files.
The isolated directory set by `elpreload-probe--apply-isolation' stays
first, so new native compilations are written there, while both Control
and Treatment keep using the same native code as a normal startup."
  (when (and (boundp 'native-comp-eln-load-path)
             (consp native-comp-eln-load-path))
    (let ((real (expand-file-name "eln-cache/" user-emacs-directory)))
      (unless (member real native-comp-eln-load-path)
        (setq native-comp-eln-load-path
              (cons (car native-comp-eln-load-path)
                    (cons real (cdr native-comp-eln-load-path))))))))

(defun elpreload-probe-begin-early (real-user-emacs-dir)
  "Begin startup instrumentation from overlay `early-init.el'.
Restores `user-emacs-directory' to REAL-USER-EMACS-DIR, installs phase hooks,
optionally enables profiling, and loads the user's original `early-init.el'."
  (setq elpreload-probe--t-spawn (elpreload-probe--parse-env-float "ELPRELOAD_EVAL_T0")
        elpreload-probe--t-early-start (float-time))
  (elpreload-probe--apply-isolation)
  ;; Count real disk loads in both timing and profile runs (near-zero overhead).
  (add-hook 'after-load-functions #'elpreload-probe--after-load-counter -95)
  (when (equal (getenv "ELPRELOAD_EVAL_PROFILE") "1")
    (elpreload-probe--enable-profiler))
  (setq user-emacs-directory (file-name-as-directory
                              (expand-file-name real-user-emacs-dir))
        abbrev-file-name (expand-file-name "abbrev_defs" user-emacs-directory)
        custom-theme-directory user-emacs-directory)
  (elpreload-probe--search-real-eln-cache)
  (when (boundp 'user-lisp-directory)
    (setq user-lisp-directory (file-name-as-directory
                               (expand-file-name "user-lisp" user-emacs-directory))))
  (with-eval-after-load 'package
    (setq package-user-dir (expand-file-name "elpa" user-emacs-directory)
          package-gnupghome-dir (expand-file-name "elpa/gnupg" user-emacs-directory)
          package-quickstart-file
          (expand-file-name "package-quickstart.el" user-emacs-directory)))
  ;; Set them now as well: these autoloaded defcustoms were already
  ;; re-evaluated by `command-line' (before early-init) against the overlay
  ;; directory, and `package-activate-all' runs before package.el loads.
  (setq package-user-dir (expand-file-name "elpa" user-emacs-directory)
        package-gnupghome-dir (expand-file-name "elpa/gnupg" user-emacs-directory)
        package-quickstart-file
        (expand-file-name "package-quickstart.el" user-emacs-directory))
  ;; Install named phase boundary markers across the entire startup lifecycle.
  (add-hook 'before-init-hook #'elpreload-probe--mark-init-start -100)
  (add-hook 'after-init-hook #'elpreload-probe--mark-init-end -100)
  ;; Before the first redisplay, which would do these searches otherwise.
  (add-hook 'after-init-hook #'elpreload-probe--measure-chars 99)
  (add-hook 'after-init-hook #'elpreload-probe--mark-after-init-end 100)
  (add-hook 'emacs-startup-hook #'elpreload-probe--mark-startup-start -100)
  (add-hook 'emacs-startup-hook #'elpreload-probe--mark-startup-end 98)
  (add-hook 'window-setup-hook #'elpreload-probe--mark-window-setup-end 98)
  (when (equal (getenv "ELPRELOAD_EVAL_MODE") "gui")
    ;; Splits the work between `after-init-hook' and `emacs-startup-hook'.
    (advice-add 'command-line-1 :before #'elpreload-probe--mark-command-line)
    (advice-add 'command-line-1 :after #'elpreload-probe--mark-command-line-end)
    (advice-add 'display-startup-echo-area-message :around
                #'elpreload-probe--time-echo-message)
    (add-function :before pre-redisplay-function
                  #'elpreload-probe--note-redisplay)
    (add-hook 'window-setup-hook #'elpreload-probe--finalize 99))
  (let ((orig-early (expand-file-name "early-init.el" user-emacs-directory)))
    (when (file-readable-p orig-early)
      (load orig-early nil t t)))
  (setq elpreload-probe--t-early-end (float-time)))

(defun elpreload-probe--form-limit ()
  "Return the number of `init.el' forms to run, or nil for all of them."
  (let ((value (getenv "ELPRELOAD_EVAL_MAX_FORMS")))
    (and value (string-match-p "\\`[0-9]+\\'" value)
         (string-to-number value))))

(defun elpreload-probe--keep-forms (limit)
  "Delete all but the first LIMIT top-level forms of the current buffer.
Return a list (TOTAL LINE TEXT): the number of forms the buffer had, then
the line and the beginning of the last form kept, both nil if none is."
  (let ((total 0)
        (end (point-min))
        line text)
    (goto-char (point-min))
    (with-syntax-table emacs-lisp-mode-syntax-table
      (while (progn (forward-comment (buffer-size))
                    (not (eobp)))
        (let ((start (point)))
          (read (current-buffer))
          (setq total (1+ total))
          (when (<= total limit)
            (let ((first (car (split-string
                               (buffer-substring-no-properties start (point))
                               "\n"))))
              (setq end (point)
                    line (line-number-at-pos start)
                    text (substring first 0 (min 60 (length first)))))))))
    (delete-region end (point-max))
    (list total line text)))

;;; Commenting out lines of init.el (-DisableLines)

(defun elpreload-probe--read-error ()
  "Return the message of the error from reading this buffer, or nil."
  (goto-char (point-min))
  (condition-case err
      (with-syntax-table emacs-lisp-mode-syntax-table
        (while (progn (forward-comment (buffer-size))
                      (not (eobp)))
          (read (current-buffer))))
    (error (error-message-string err))))

(defun elpreload-probe--disable-lines-problem (text lines)
  "Return why the LINES of TEXT cannot be commented out, or nil.
TEXT is the contents of `init.el' and LINES a list of 1-based line numbers.
Each line must exist, hold code, and not start inside a string, and TEXT
must still be readable once the lines are commented out.  The first problem
found is returned."
  (with-temp-buffer
    (insert text)
    (delay-mode-hooks (emacs-lisp-mode))
    (let ((line-count (count-lines (point-min) (point-max)))
          problem)
      (dolist (line lines)
        (unless problem
          (goto-char (point-min))
          (cond
           ((or (< line 1) (> line line-count))
            (setq problem (format "line %d does not exist: init.el has %d lines"
                                  line line-count)))
           (t
            (forward-line (1- line))
            (cond
             ((looking-at-p "[ \t]*\\(?:;\\|$\\)")
              (setq problem (format "line %d is blank or a comment" line)))
             ((nth 3 (syntax-ppss))
              (setq problem (format "line %d starts inside a string" line))))))))
      (unless problem
        (dolist (line lines)
          (goto-char (point-min))
          (forward-line (1- line))
          (insert ";; "))
        (let ((read-error (elpreload-probe--read-error)))
          (when read-error
            (setq problem
                  (format (concat "init.el cannot be read once these lines are "
                                  "commented out (the parentheses must still "
                                  "balance): %s")
                          read-error)))))
      problem)))

(defun elpreload-probe-check-disable-lines ()
  "Exit with status 1 and a message unless the lines can be commented out.
Reads the UTF-8 file ELPRELOAD_EVAL_CHECK_FILE and the comma-separated line
numbers ELPRELOAD_EVAL_DISABLE_LINES."
  (let* ((numbers (split-string
                   (or (getenv "ELPRELOAD_EVAL_DISABLE_LINES") "") "," t))
         (text (with-temp-buffer
                 (let ((coding-system-for-read 'utf-8-unix))
                   (insert-file-contents (getenv "ELPRELOAD_EVAL_CHECK_FILE")))
                 (buffer-string)))
         (problem (elpreload-probe--disable-lines-problem
                   text (mapcar #'string-to-number numbers))))
    (when problem
      (message "%s" problem)
      (kill-emacs 1))))

(defun elpreload-probe-run-init (init-file-to-load)
  "Record `init.el' timing boundaries and evaluate INIT-FILE-TO-LOAD.
Binds `load-file-name' and `load-true-file-name' to the real `user-init-file'
so leaf's `(setq user-emacs-directory (file-name-directory load-file-name))'
boilerplate resolves to the real `.emacs.d/' instead of the %TEMP% overlay."
  ;; Overwrite the `before-init-hook' mark: `command-line' creates the
  ;; initial frame and loads site-start between that hook and `init.el'.
  (setq elpreload-probe--t-init-start (float-time))
  (let* ((real-ued (file-name-as-directory (expand-file-name user-emacs-directory)))
         (real-init (expand-file-name "init.el" real-ued))
         (load-file-name real-init)
         (load-true-file-name (or (ignore-errors (file-truename real-init)) real-init))
         (limit (elpreload-probe--form-limit)))
    (setq user-init-file real-init)
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8))
        (insert-file-contents init-file-to-load))
      (when limit
        (setq elpreload-probe--forms-info (elpreload-probe--keep-forms limit)))
      ;; `eval-buffer' honors the first-line `lexical-binding' cookie itself.
      (condition-case err
          (eval-buffer (current-buffer) nil real-init nil t)
        (error
         (setq elpreload-probe--init-error (format "%S" err))
         (signal (car err) (cdr err)))))
    ;; A cut-off `init.el' may not have inhibited the startup screen yet, and
    ;; showing it would take another path than the full configuration does.
    (when limit
      (setq inhibit-startup-screen t)))
  (setq elpreload-probe--t-init-end (float-time)))

(defun elpreload-probe-run-batch-overlay (overlay-dir)
  "Simulate full Emacs startup using OVERLAY-DIR (`early-init.el' + `init.el')."
  (let* ((dir (file-name-as-directory (expand-file-name overlay-dir)))
         (early (expand-file-name "early-init.el" dir))
         (init (expand-file-name "init.el" dir)))
    (setq after-init-time nil
          before-init-time (current-time))
    (when (file-readable-p early)
      (load early nil t t))
    (when (bound-and-true-p package-enable-at-startup)
      (require 'package)
      (package-activate-all))
    (run-hooks 'before-init-hook)
    (when (file-readable-p init)
      (load init nil t t))
    (setq after-init-time (current-time))
    (run-hooks 'after-init-hook)
    (run-hooks 'emacs-startup-hook)
    (run-hooks 'window-setup-hook)
    (elpreload-probe--finalize)))

(defun elpreload-probe-run-batch-overlay-env ()
  "Batch entry point reading `ELPRELOAD_EVAL_OVERLAY_DIR' from environment."
  (let ((dir (getenv "ELPRELOAD_EVAL_OVERLAY_DIR")))
    (unless (and (stringp dir) (not (string-empty-p dir)))
      (error "ELPRELOAD_EVAL_OVERLAY_DIR is not set"))
    (elpreload-probe-run-batch-overlay dir)))

(provide 'elpreload-eval-probe)
;;; eval-probe.el ends here
