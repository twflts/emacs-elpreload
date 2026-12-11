;;; elpreload-build.el --- Trace, cache-compile, and merge engine for elpreload -*- lexical-binding: t; -*-

;; Copyright (C) 2026 twofaults

;; Author: twofaults <twofaults@example.invalid>
;; Assisted-by: Antigravity:gemini-4-neon
;; Assisted-by: Claude:claude-opus-5-5
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: convenience, lisp, maint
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

;; Build, startup trace, freshness verification, lock management, and cleanup
;; subsystem for `elpreload'.  Loaded lazily via autoloads so normal fast-boot
;; startup never reads this file.

;;; Code:

(require 'elpreload)
(require 'bytecomp)
(require 'cl-lib)
(require 'regexp-opt)

(defvar elpreload-build--timeout-timer nil
  "Active timeout timer for asynchronous batch build process.")

(defvar elpreload-build--stale-during-build nil
  "Non-nil when a bundled file was saved while an asynchronous build ran.")

;;;; Pure helpers for .elc processing & manifest construction

(defun elpreload-build--strip-elc-header (raw-bytes)
  "Strip leading `;ELC' magic, comments, blank lines, and native-comp guard.
RAW-BYTES must be a unibyte string.  Returns top-level forms as unibyte text."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert raw-bytes)
    (goto-char (point-min))
    (while (and (not (eobp))
                (or (looking-at ";")
                    (looking-at "[ \t\r]*\n")))
      (forward-line 1))
    ;; Strip per-file no-native-compile guard if bytecomp emitted one;
    ;; preload.elc emits a single top-level guard for the whole bundle.
    (when (looking-at
           "(when (boundp 'comp--no-native-compile)\n  (puthash load-file-name t comp--no-native-compile))\n+")
      (goto-char (match-end 0)))
    (buffer-substring-no-properties (point) (point-max))))

(defun elpreload-build--elc-has-dynamic-docstrings-p (raw-bytes)
  "Return non-nil if unibyte `.elc' RAW-BYTES appears to use `#@' docstrings.
Uses a conservative scan so existing `.elc' files with offset-based docstrings
are never merged broken."
  (and (stringp raw-bytes)
       (not (null (string-match-p "#@[0-9]+" raw-bytes)))))

(defun elpreload-build--resolve-source (loaded-path)
  "Resolve source `.el' or `.el.gz' from LOADED-PATH; fallback to existing `.elc'."
  (when (and (stringp loaded-path) (not (string-empty-p loaded-path)))
    (let* ((lower (downcase loaded-path))
           (base (cond
                  ((string-suffix-p ".elc.gz" lower)
                   (substring loaded-path 0 -4))
                  ((string-suffix-p ".elc" lower)
                   (substring loaded-path 0 -1))
                  ((string-suffix-p ".el.gz" lower) loaded-path)
                  ((string-suffix-p ".el" lower) loaded-path)
                  (t nil))))
      (cond
       ((and base (file-exists-p base)) base)
       ((and base (file-exists-p (concat base ".gz"))) (concat base ".gz"))
       ((file-exists-p loaded-path) loaded-path)
       (t nil)))))

(defun elpreload-build--index-load-history (history)
  "Build O(M) hash table mapping normalized/sans paths to provided features."
  (let ((ht (make-hash-table :test #'equal :size (max 64 (* 2 (length history))))))
    (dolist (entry history ht)
      (when (and (consp entry) (stringp (car entry)))
        (let ((feats nil))
          (dolist (item (cdr entry))
            (when (and (consp item) (eq (car item) 'provide))
              (push (cdr item) feats)))
          (when feats
            (let* ((hnorm (elpreload--normalize-path (car entry)))
                   (hsans (elpreload--strip-elisp-suffix hnorm)))
              (when hnorm
                (puthash hnorm (delete-dups (append feats (gethash hnorm ht))) ht))
              (when (and hsans (not (string= hsans hnorm)))
                (puthash hsans (delete-dups (append feats (gethash hsans ht))) ht)))))))))

(defun elpreload-build--file-provided-features (path history)
  "Return list of features provided by PATH according to `load-history' HISTORY.
HISTORY may be a raw `load-history' list or a pre-indexed hash table."
  (let* ((ht (if (hash-table-p history)
                 history
               (elpreload-build--index-load-history history)))
         (norm (elpreload--normalize-path path))
         (norm-sans (and norm (elpreload--strip-elisp-suffix norm))))
    (delete-dups (append (and norm (gethash norm ht))
                         (and norm-sans (gethash norm-sans ht))))))

(defun elpreload-build--excluded-by-feature-p (feats)
  "Return non-nil if any symbol in FEATS is in `elpreload-exclude-features'."
  (let* ((raw elpreload-exclude-features)
         (limited (if (> (length raw) elpreload-max-exclude-entries)
                      (seq-take raw elpreload-max-exclude-entries)
                    raw)))
    (cl-some (lambda (f) (memq f limited)) feats)))

(defun elpreload-build--file-stat (path)
  "Return plist (:mtime FLOAT :size INT) for PATH target, or nil if unreadable.
Follows symlinks via `file-truename' so target edits invalidate caches and
dangling symlinks return nil."
  (when (and (stringp path) (file-exists-p path))
    (let* ((target (or (ignore-errors (file-truename path)) path))
           (attrs (ignore-errors (file-attributes target))))
      (when attrs
        (list :mtime (float-time (file-attribute-modification-time attrs))
              :size (file-attribute-size attrs))))))

(defun elpreload-build--compute-manifest-hash (modules)
  "Compute deterministic SHA-1 hash over MODULES metadata list."
  (sha1 (prin1-to-string
         (mapcar (lambda (m)
                   (list (elpreload--normalize-path (plist-get m :source))
                         (plist-get m :mtime)
                         (plist-get m :size)))
                 modules))))

(defun elpreload-build--session-macros ()
  "Return the symbols that are macros in the current session, sorted.
The build worker runs `emacs -Q', so a macro it does not know would be
compiled as a function call; this list lets it recognize such calls."
  (let (macros)
    (mapatoms (lambda (sym) (when (macrop sym) (push sym macros))))
    (sort macros #'string<)))

(defun elpreload-build--build-manifest-from-paths (loaded-paths &optional history lp)
  "Build manifest plist from LOADED-PATHS in completion order.
HISTORY defaults to `load-history'; LP defaults to `load-path'.
Deduplicates by `file-truename' so a file loaded via both symlink and real
path is bundled once while recording all alias paths for short-circuiting."
  (let* ((hist-index (elpreload-build--index-load-history (or history load-history)))
         (seen (make-hash-table :test #'equal :size (max 64 (length loaded-paths))))
         (max-files (elpreload--validated-positive-number
                     elpreload-max-files 500 "elpreload-max-files"))
         (custom-norm (and (boundp 'custom-file) (stringp custom-file)
                           (elpreload--normalize-path
                            (or (ignore-errors (file-truename custom-file))
                                custom-file))))
         (modules nil)
         (modules-count 0)
         (truncated nil)
         (skipped 0))
    (dolist (loaded loaded-paths)
      (let* ((src (elpreload-build--resolve-source loaded))
             (true-src (and src (or (ignore-errors (file-truename src)) src)))
             (norm-key (and true-src (elpreload--normalize-path true-src)))
             (existing (and norm-key (gethash norm-key seen))))
        (cond
         ((or (null src) (null norm-key)) nil)
         ;; Already recorded via real path or another symlink: record alias paths only.
         ((consp existing)
          (let ((aliases (plist-get existing :aliases)))
            (dolist (p (list src loaded))
              (when (and (stringp p) (not (member p aliases)))
                (push p aliases)))
            (plist-put existing :aliases aliases)))
         ((eq existing 'skipped) nil)
         (t
          (let ((feats (elpreload-build--file-provided-features loaded hist-index)))
            (cond
             ((or (elpreload--excluded-path-p src)
                  (elpreload--excluded-path-p true-src)
                  (and custom-norm (string= norm-key custom-norm))
                  (elpreload-build--excluded-by-feature-p feats))
              (puthash norm-key 'skipped seen)
              (setq skipped (1+ skipped)))
             ((>= modules-count max-files)
              (puthash norm-key 'skipped seen)
              (setq truncated t
                    skipped (1+ skipped)))
             (t
              (let ((st (elpreload-build--file-stat src)))
                (if (null st)
                    (progn
                      (puthash norm-key 'skipped seen)
                      (setq skipped (1+ skipped)))
                  (let ((entry (list :source src
                                     :loaded loaded
                                     :aliases nil
                                     :features feats
                                     :mtime (plist-get st :mtime)
                                     :size (plist-get st :size))))
                    (puthash norm-key entry seen)
                    (setq modules-count (1+ modules-count))
                    (push entry modules)))))))))))
    (setq modules (nreverse modules)
          elpreload--skipped-count skipped)
    (when truncated
      (elpreload--log "Module count exceeded elpreload-max-files (%d); truncated"
                     max-files))
    (list :format-version elpreload-format-version
          :emacs-version emacs-version
          :context (elpreload--current-context)
          :config-stats (elpreload--capture-config-stats)
          :manifest-hash (elpreload-build--compute-manifest-hash modules)
          :load-path (copy-sequence (or lp load-path))
          :macros (elpreload-build--session-macros)
          :modules modules)))

;;;; Startup trace completion (recording itself lives in `elpreload.el')

(defun elpreload-build--remove-trace-hooks ()
  "Remove every hook function installed by `elpreload--start-trace'."
  (remove-hook 'after-load-functions #'elpreload--trace-recorder)
  (remove-hook 'after-init-hook #'elpreload--stop-recording)
  (remove-hook 'emacs-startup-hook #'elpreload-build--finish-trace))

(defun elpreload-build--finish-trace ()
  "Stop startup tracing, persist `manifest.eld', and optionally start build."
  (when elpreload--tracing
    (setq elpreload--tracing nil)
    (elpreload-build--remove-trace-hooks)
    (when (elpreload--safe-directory-p elpreload-directory)
      (let* ((ordered (nreverse elpreload--trace-paths))
             (manifest (elpreload-build--build-manifest-from-paths ordered)))
        (setq elpreload--trace-paths nil)
        (condition-case err
            (progn
              (elpreload--write-sexp-atomic (elpreload--path "manifest.eld") manifest)
              (elpreload--log "Saved startup manifest with %d modules"
                             (length (plist-get manifest :modules)))
              (when (and elpreload-auto-build-on-trace
                         (not noninteractive)
                         (not (equal (getenv "ELPRELOAD_EVAL_BUILD") "1"))
                         (> (length (plist-get manifest :modules)) 0))
                (if (< (elpreload-build--auto-rebuild-attempts
                        (plist-get manifest :manifest-hash))
                       elpreload-max-auto-rebuild-attempts)
                    (elpreload-rebuild nil t)
                  (elpreload--log
                   "Auto-build after trace suppressed: reached max attempts"))))
          (error
           (elpreload--log "Failed to save manifest.eld: %S" err)))))))

;;;; Lock management (parent-owned, TOCTOU-safe stale recovery)

(defun elpreload-build--lock-file ()
  "Return path to `build.lock'."
  (elpreload--path "build.lock"))

(defun elpreload-build--acquire-lock ()
  "Acquire exclusive `build.lock' or signal `elpreload-lock-error'."
  (elpreload--assert-safe-directory)
  (let* ((dir (file-name-as-directory (expand-file-name elpreload-directory)))
         (lock (elpreload-build--lock-file))
         (timeout (elpreload--validated-positive-number
                   elpreload-build-timeout-seconds 300
                   "elpreload-build-timeout-seconds"))
         (payload (prin1-to-string (list :pid (emacs-pid)
                                         :created-at (float-time)
                                         :host (system-name))))
         (acquired nil)
         (attempt 0))
    (make-directory dir t)
    (while (and (not acquired) (< attempt 2))
      (setq attempt (1+ attempt))
      (condition-case nil
          (progn
            (write-region (concat payload "\n") nil lock nil 'silent nil 'excl)
            (setq acquired t))
        (file-already-exists
         (let ((data (elpreload--read-sexp-file lock)))
           (if (elpreload--lock-stale-p data (float-time) timeout 'query)
               ;; Atomically move stale lock aside to avoid TOCTOU with peers.
               (let ((retired (format "%s.stale.%d.%d"
                                      lock (emacs-pid) (random 1000000))))
                 (condition-case nil
                     (progn
                       (rename-file lock retired nil)
                       (ignore-errors (delete-file retired))
                       (elpreload--log "Recovered stale build.lock"))
                   (file-missing nil)
                   (file-error
                    (signal 'elpreload-lock-error
                            (list "Could not recover stale lock" lock)))))
             (signal 'elpreload-lock-error
                     (list "Another elpreload build is already running"
                           (plist-get data :pid))))))))
    (unless acquired
      (signal 'elpreload-lock-error (list "Failed to acquire build.lock" lock)))
    t))

(defun elpreload-build--release-lock ()
  "Release `build.lock' only when explicitly owned by current Emacs PID."
  (let ((lock (elpreload-build--lock-file)))
    (when (and (file-exists-p lock) (not (file-symlink-p lock)))
      (let ((data (elpreload--read-sexp-file lock)))
        (when (and (listp data) (eql (plist-get data :pid) (emacs-pid)))
          (ignore-errors (delete-file lock)))))))

;;;; Worker implementation (runs inside batch subprocess or direct test call)

(defun elpreload-build--read-meta (meta-file)
  "Read META-FILE and return a cons (ENTRIES . DEPENDENCIES) of hash tables.
ENTRIES maps a source to its cache record.  DEPENDENCIES maps each library
the compiler has loaded to its file status.  Both are empty when one of
those libraries changed: any cached file may have expanded a macro from
it, so everything has to be compiled again."
  (let ((entries (make-hash-table :test #'equal))
        (dependencies (make-hash-table :test #'equal))
        (data (elpreload--read-sexp-file meta-file)))
    (when (and (listp data)
               (eql (plist-get data :format-version) elpreload-format-version)
               (equal (plist-get data :emacs-version) emacs-version)
               (listp (plist-get data :entries))
               ;; Without this key the libraries used are unknown.
               (plist-member data :dependencies))
      (let ((changed (seq-find
                      (lambda (dep)
                        (not (and (cdr dep)
                                  (equal (elpreload-build--file-stat (car dep))
                                         (cdr dep)))))
                      (plist-get data :dependencies))))
        (if changed
            (elpreload--log "Recompiling every file: %s changed" (car changed))
          (dolist (dep (plist-get data :dependencies))
            (puthash (car dep) (cdr dep) dependencies))
          (dolist (pair (plist-get data :entries))
            (when (and (consp pair) (stringp (car pair)) (listp (cdr pair)))
              (puthash (car pair) (cdr pair) entries))))))
    (cons entries dependencies)))

(defun elpreload-build--write-meta (meta-file entries-ht dependencies-ht)
  "Persist ENTRIES-HT and DEPENDENCIES-HT to META-FILE atomically."
  (let (entries dependencies)
    (maphash (lambda (k v) (push (cons k v) entries)) entries-ht)
    (maphash (lambda (k v) (push (cons k v) dependencies)) dependencies-ht)
    (elpreload--write-sexp-atomic
     meta-file
     (list :format-version elpreload-format-version
           :emacs-version emacs-version
           :entries entries
           :dependencies dependencies))))

(defun elpreload-build--read-unibyte (file)
  "Read FILE verbatim as a unibyte string, or return nil on failure."
  (condition-case nil
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (buffer-string))
    (error nil)))

(defun elpreload-build--compile-one-to-cache (src cache-file &optional calls)
  "Compile SRC into CACHE-FILE atomically with dynamic docstrings disabled.
When CALLS is a hash table, add to it every function name that SRC calls
without a definition being known to this Emacs.
Returns `ok', `no-byte-compile', or `error'."
  (let ((tmp (format "%s.tmp.%d.%d" cache-file (emacs-pid) (random 100000000)))
        (disable-dyn (lambda ()
                       (setq-local byte-compile-dynamic-docstrings nil)))
        (note-call (lambda (form)
                     (let ((fn (car form)))
                       (when (and calls (symbolp fn) (not (fboundp fn)))
                         (puthash (bare-symbol fn) t calls))))))
    ;; Every ordinary function call goes through this compiler function,
    ;; including calls to macros that are unknown here.
    (advice-add 'byte-compile-normal-call :before note-call)
    (unwind-protect
        (condition-case err
            (let ((byte-compile-dynamic-docstrings nil)
                  (byte-compile-warnings nil)
                  (byte-compile-dest-file-function (lambda (_f) tmp))
                  (hack-local-variables-hook (cons disable-dyn hack-local-variables-hook)))
              (let ((res (byte-compile-file src)))
                (cond
                 ((eq res 'no-byte-compile) 'no-byte-compile)
                 ((and (eq res t) (file-exists-p tmp))
                  (let ((raw (elpreload-build--read-unibyte tmp)))
                    (if (and raw
                             (elpreload--valid-elc-magic-p raw)
                             (not (elpreload-build--elc-has-dynamic-docstrings-p raw)))
                        (progn
                          (elpreload--rename-with-retry tmp cache-file)
                          'ok)
                      (elpreload--log "Invalid or dynamic-docstring compiled output for %s" src)
                      'error)))
                 (t
                  (elpreload--log "byte-compile-file returned %S for %s" res src)
                  'error))))
          (error
           (elpreload--log "Compile error for %s: %S" src err)
           'error))
      (advice-remove 'byte-compile-normal-call note-call)
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun elpreload-build--gc-cache (cache-dir active-files)
  "Delete unreferenced `.elc' and orphaned `.tmp.*' files in CACHE-DIR."
  (when (file-directory-p cache-dir)
    (dolist (f (directory-files cache-dir t "\\.\\(?:elc\\|tmp\\.[0-9]+\\(?:\\.[0-9]+\\)?\\)\\'"))
      (when (and (file-regular-p f)
                 (not (gethash (elpreload--normalize-path f) active-files)))
        (ignore-errors (delete-file f))))))

(defun elpreload-build--cleanup-orphan-temps (dir)
  "Remove orphaned `*.tmp.*' regular non-symlink files older than timeout in DIR."
  (let ((now (float-time))
        (timeout (elpreload--validated-positive-number
                  elpreload-build-timeout-seconds 300
                  "elpreload-build-timeout-seconds")))
    (when (file-directory-p dir)
      (dolist (f (directory-files dir t "\\.tmp\\.[0-9]+"))
        (when (and (file-regular-p f) (not (file-symlink-p f)))
          (let ((st (elpreload-build--file-stat f)))
            (when (and st (> (- now (plist-get st :mtime)) timeout))
              (ignore-errors (delete-file f)))))))))

(defun elpreload-build--insert-encoded (str)
  "Insert Lisp form STR into a unibyte `.elc' buffer using `utf-8-emacs'.
Prevents multibyte (e.g., Japanese Windows path) truncation in unibyte buffers."
  (insert (encode-coding-string str 'utf-8-emacs)))

(defun elpreload-build--detect-lexical-binding (src-path)
  "Return non-nil if SRC-PATH enables `lexical-binding: t'.
Checks the file-local `-*- ... -*-' header line (first 2 lines for `.el' /
`.el.gz', or comment header for source-less `.elc')."
  (when (and (stringp src-path) (file-readable-p src-path))
    (let ((is-elc (string-suffix-p ".elc" (downcase src-path))))
      (ignore-errors
        (with-temp-buffer
          (insert-file-contents src-path nil 0 (if is-elc 1024 512))
          (goto-char (point-min))
          (let ((limit (if is-elc
                           (point-max)
                         (save-excursion (forward-line 2) (point)))))
            (when (re-search-forward
                   "-\\*-.*lexical-binding:[ \t]*\\([^; \t\n]+\\)" limit t)
              (not (string= (match-string 1) "nil")))))))))

(defun elpreload-build--extract-features-from-source (src-path)
  "Fallback extraction of `(provide \\='SYM)' symbols from source SRC-PATH."
  (when (and (stringp src-path)
             (not (string-suffix-p ".elc" (downcase src-path)))
             (file-readable-p src-path))
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents src-path)
        (goto-char (point-min))
        (let ((feats nil))
          (while (re-search-forward
                  "^[ \t]*(provide[ \t]+'\\([^ \t\n()\"';]+\\)" nil t)
            (push (intern (match-string 1)) feats))
          (delete-dups (nreverse feats)))))))

(defun elpreload-build--split-top-level-forms (body loaded-path)
  "Split unibyte `.elc' BODY into raw top-level S-expression slices.
Used for modules containing `#N=' circular read labels so each top-level
form preserves its own isolated `read' label namespace."
  (let ((slices nil))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert body)
      (goto-char (point-min))
      (let ((read-circle t)
            (load-file-name loaded-path))
        (condition-case nil
            (while t
              (skip-chars-forward " \t\n\r\f")
              (while (looking-at ";")
                (forward-line 1)
                (skip-chars-forward " \t\n\r\f"))
              (when (eobp) (signal 'end-of-file nil))
              (let ((p0 (point)))
                (read (current-buffer))
                (push (buffer-substring-no-properties p0 (point)) slices)))
          (end-of-file nil))))
    (nreverse slices)))

(defun elpreload-build--basename-stem (path)
  "Return normalized library stem (basename without Lisp suffix) for PATH."
  (when (stringp path)
    (let* ((base (file-name-nondirectory path))
           (stem (elpreload--strip-elisp-suffix base)))
      (when (and (stringp stem) (not (string-empty-p stem)))
        (if (eq system-type 'windows-nt) (downcase stem) stem)))))

(defun elpreload-build--cached-truename (path cache)
  "Return `file-truename' for PATH (falling back to PATH) using hash CACHE."
  (or (and (hash-table-p cache) (gethash path cache))
      (let ((res (or (ignore-errors (file-truename path)) path)))
        (when (hash-table-p cache)
          (puthash path res cache))
        res)))

(defun elpreload-build--collect-handler-paths (compiled-entries &optional truename-cache)
  "Collect exact `.elc' paths for C-level `autoload' `file-name-handler-alist'.
Only `.elc' paths are matched because `openp' probes `.elc' first in
`load-suffixes', keeping `.el' source file operations completely untouched.
TRUENAME-CACHE is an optional hash table memoizing `file-truename' lookups."
  (let ((paths nil)
        (is-win (eq system-type 'windows-nt)))
    (dolist (entry compiled-entries)
      (let* ((src (plist-get entry :source))
             (loaded (or (plist-get entry :loaded) src))
             (true-loaded (elpreload-build--cached-truename loaded truename-cache))
             (cands (delq nil (list loaded true-loaded src)))
             (all-cands nil))
        (dolist (p cands)
          (let* ((exp (expand-file-name p))
                 (sans (elpreload--strip-elisp-suffix exp)))
            (when sans
              (push (concat sans ".elc") all-cands))))
        (dolist (p all-cands)
          (push p paths)
          ;; Include both drive-letter cases on Windows for exact regexp match.
          (when (and is-win (>= (length p) 2) (eq (aref p 1) ?:))
            (push (concat (upcase (substring p 0 1)) (substring p 1)) paths)
            (push (concat (downcase (substring p 0 1)) (substring p 1)) paths)))))
    (delete-dups paths)))

(defun elpreload-build--emit-bundle (bundle-tmp compiled-entries manifest)
  "Write merged lazy-thunk `preload.elc' to BUNDLE-TMP from COMPILED-ENTRIES."
  (let* ((first-raw (plist-get (car compiled-entries) :raw))
         (header (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert first-raw)
                   (goto-char (point-min))
                   (forward-line 1)
                   (while (and (not (eobp))
                               (or (looking-at ";")
                                   (looking-at "[ \t\r]*\n")))
                     (forward-line 1))
                   (buffer-substring-no-properties (point-min) (point))))
         (mhash (plist-get manifest :manifest-hash))
         (ctx (or (plist-get manifest :context) (elpreload--current-context)))
         (mod-count (length compiled-entries))
         ;; Memoize `file-truename' across handler path collection and module emit.
         (truename-cache (make-hash-table :test #'equal :size (max 64 (* 2 mod-count))))
         ;; Count basename occurrences so only unambiguous stems register.
         (stem-counts (make-hash-table :test #'equal :size (max 32 mod-count)))
         (handler-paths (elpreload-build--collect-handler-paths
                         compiled-entries truename-cache))
         (handler-rx (when handler-paths
                       (concat "\\`" (regexp-opt handler-paths) "\\'")))
         (print-length nil)
         (print-level nil)
         (print-circle nil)
         (coding-system-for-write 'no-conversion))
    (dolist (entry compiled-entries)
      (let ((stem (elpreload-build--basename-stem
                   (or (plist-get entry :loaded) (plist-get entry :source)))))
        (when stem
          (puthash stem (1+ (or (gethash stem stem-counts) 0)) stem-counts))))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert header)
      ;; Strict format & Emacs version verification.
      (elpreload-build--insert-encoded
       (format
        "(unless (and (boundp 'elpreload-format-version) (eql elpreload-format-version %d) (string= emacs-version %S))\n  (signal 'elpreload-incompatible-error (list \"Incompatible bundle\" %d %S)))\n"
        elpreload-format-version emacs-version
        elpreload-format-version emacs-version))
      ;; Execution context check (OS + GUI/TTY) before registering modules.
      (elpreload-build--insert-encoded
       (format
        "(unless (equal (elpreload--current-context) '%S)\n  (signal 'elpreload-context-mismatch-error (list \"Execution context mismatch\" (elpreload--current-context) '%S)))\n"
        ctx ctx))
      ;; Guard against JIT native-comp trying to compile the merged bundle.
      (elpreload-build--insert-encoded
       "(when (and (boundp 'comp--no-native-compile) (hash-table-p comp--no-native-compile))\n  (puthash load-file-name t comp--no-native-compile))\n")
      ;; Initialize in-memory lazy-thunk dispatch registry.
      (elpreload-build--insert-encoded
       (format "(elpreload--init-registry %S %d)\n" mhash mod-count))
      (when handler-rx
        (elpreload-build--insert-encoded
         (format "(setq elpreload--handler-regexp %S)\n" handler-rx)))
      ;; Emit each compiled module as a lazy-thunk registration (never executed
      ;; eagerly during `elpreload-boot'; executed at exact `require'/`load'/`autoload'
      ;; call site to preserve full Category A-E equivalence).
      (dolist (entry compiled-entries)
        (let* ((src (plist-get entry :source))
               (loaded (or (plist-get entry :loaded) src))
               (true-loaded (elpreload-build--cached-truename loaded truename-cache))
               (true-src (elpreload-build--cached-truename src truename-cache))
               (body (elpreload-build--strip-elc-header (plist-get entry :raw)))
               (empty-body (string-match-p "\\`[ \t\n\r\f]*\\'" body))
               (norm-src (elpreload--normalize-path src))
               (norm-loaded (elpreload--normalize-path loaded))
               (norm-true-src (elpreload--normalize-path true-src))
               (norm-true-loaded (elpreload--normalize-path true-loaded))
               (norm-no-gz (and norm-src (string-suffix-p ".gz" norm-src)
                                (substring norm-src 0 -3)))
               (aliases (plist-get entry :aliases))
               (alias-norms (delq nil (mapcar #'elpreload--normalize-path aliases)))
               (alias-sans (delq nil (mapcar #'elpreload--strip-elisp-suffix alias-norms)))
               (exact-keys (delete-dups
                            (append (delq nil (list norm-src norm-loaded
                                                    norm-true-src norm-true-loaded
                                                    norm-no-gz))
                                    alias-norms)))
               (sans-keys (delete-dups
                           (append
                            (delq nil
                                  (list (and norm-src (elpreload--strip-elisp-suffix norm-src))
                                        (and norm-loaded (elpreload--strip-elisp-suffix norm-loaded))
                                        (and norm-true-src (elpreload--strip-elisp-suffix norm-true-src))
                                        (and norm-true-loaded (elpreload--strip-elisp-suffix norm-true-loaded))))
                            alias-sans)))
               (stem (elpreload-build--basename-stem loaded))
               (uniq-stem (and stem (eql (gethash stem stem-counts) 1) stem))
               (feats (or (plist-get entry :features)
                          (elpreload-build--extract-features-from-source src)))
               (lex (not (null (elpreload-build--detect-lexical-binding src))))
               (has-lfn-token (string-match-p "#\\$" body))
               (slices (when (and (not empty-body) (string-match-p "#[0-9]+=" body))
                         (elpreload-build--split-top-level-forms body loaded)))
               ;; Only split via `elpreload--rf' when 2+ top-level forms define `#N='
               ;; labels (single-form `#1=' cannot collide inside one quoted list).
               (need-split (and slices
                                (>= (cl-count-if (lambda (s) (string-match-p "#[0-9]+=" s))
                                                 slices)
                                    2))))
          ;; Bind `load-file-name' BEFORE reading forms only when `#\$' tokens appear.
          (when has-lfn-token
            (elpreload-build--insert-encoded
             (format "(setq load-file-name %S load-true-file-name %S)\n"
                     loaded true-loaded)))
          (cond
           (empty-body
            (elpreload-build--insert-encoded
             (format "(elpreload--reg %S %S '%S '%S %S '%S %S nil t)\n"
                     loaded true-loaded exact-keys sans-keys
                     uniq-stem feats lex)))
           ((not need-split)
            (elpreload-build--insert-encoded
             (format "(elpreload--reg %S %S '%S '%S %S '%S %S '(\n"
                     loaded true-loaded exact-keys sans-keys
                     uniq-stem feats lex))
            (insert body)
            (unless (bolp) (insert "\n"))
            (insert "))\n"))
           (t
            (elpreload-build--insert-encoded
             (format "(elpreload--reg %S %S '%S '%S %S '%S %S nil)\n"
                     loaded true-loaded exact-keys sans-keys
                     uniq-stem feats lex))
            (dolist (slice slices)
              (insert "(elpreload--rf '")
              (insert slice)
              (insert ")\n"))
            (insert "(elpreload--rf-done)\n")))))
      (write-region (point-min) (point-max) bundle-tmp nil 'silent nil 'excl))))

(defun elpreload-build--execute-build ()
  "Execute cache compilation and bundle merge for `elpreload-directory'.
Signals `elpreload-build-error' on failure; returns summary plist on success."
  (elpreload--assert-safe-directory)
  (let* ((manifest-file (elpreload--path "manifest.eld"))
         (bundle-file (elpreload--path "preload.elc"))
         (cache-dir (elpreload--cache-dir))
         (meta-file (expand-file-name "meta.eld" cache-dir))
         (manifest (elpreload--read-sexp-file manifest-file)))
    (unless (and (listp manifest)
                 (eql (plist-get manifest :format-version) elpreload-format-version)
                 (listp (plist-get manifest :modules)))
      (signal 'elpreload-build-error (list "Missing or invalid manifest.eld")))
    (let* ((max-files (elpreload--validated-positive-number
                       elpreload-max-files 500 "elpreload-max-files"))
           (max-bytes (elpreload--validated-positive-number
                       elpreload-max-file-bytes (* 10 1024 1024)
                       "elpreload-max-file-bytes"))
           (raw-modules (plist-get manifest :modules))
           (modules (if (> (length raw-modules) max-files)
                        (progn
                          (elpreload--log "Truncating manifest modules to %d" max-files)
                          (seq-take raw-modules max-files))
                      raw-modules)))
      (when (null modules)
        (signal 'elpreload-build-error (list "No modules in manifest")))
      (when (listp (plist-get manifest :load-path))
        (dolist (d (reverse (plist-get manifest :load-path)))
          (when (and (stringp d) (not (member d load-path)))
            (push d load-path))))
      (make-directory cache-dir t)
      (let* ((meta (elpreload-build--read-meta meta-file))
             (meta-ht (car meta))
             (dependency-ht (cdr meta))
             ;; Whatever the compiler loads can shape its output.  The
             ;; first status seen is kept, so a library edited during the
             ;; build is noticed by the next one.
             (after-load-functions
              (cons (lambda (file)
                      (unless (gethash file dependency-ht)
                        (puthash file (elpreload-build--file-stat file)
                                 dependency-ht)))
                    after-load-functions))
             (active-cache (make-hash-table :test #'equal))
             (compiled nil)
             (updated-modules nil)
             (attempts 0)
             (errors 0)
             (nobc 0)
             (macro-set (make-hash-table :test #'eq))
             (macro-excluded nil)
             (stale-during-build nil))
        (dolist (sym (plist-get manifest :macros))
          (puthash sym t macro-set))
        (dolist (m modules)
          (let* ((src (plist-get m :source))
                 (norm (elpreload--normalize-path src))
                 (st (and src (elpreload-build--file-stat src))))
            (cond
             ((or (null src) (null st) (not (file-readable-p src)))
              (setq attempts (1+ attempts)
                    errors (1+ errors))
              (elpreload--log "Skipping missing/unreadable source: %S" src))
             ((> (plist-get st :size) max-bytes)
              (elpreload--log "Skipping oversized source (%d bytes): %s"
                             (plist-get st :size) src))
             ;; Existing .elc without source file.
             ((string-suffix-p ".elc" (downcase src))
              (let ((raw (elpreload-build--read-unibyte src)))
                (if (and raw
                         (elpreload--valid-elc-magic-p raw)
                         (not (elpreload-build--elc-has-dynamic-docstrings-p raw)))
                    (progn
                      (setq attempts (1+ attempts))
                      (push (list :source src :loaded (or (plist-get m :loaded) src)
                                  :aliases (plist-get m :aliases)
                                  :features (plist-get m :features)
                                  :raw raw)
                            compiled)
                      (push (list :source src :loaded (plist-get m :loaded)
                                  :aliases (plist-get m :aliases)
                                  :features (plist-get m :features)
                                  :mtime (plist-get st :mtime)
                                  :size (plist-get st :size))
                            updated-modules))
                  (elpreload--log "Skipping source-less .elc (dynamic docstrings or bad header): %s"
                                 src))))
             (t
              (let* ((meta-entry (gethash norm meta-ht))
                     (meta-match (and meta-entry
                                      (equal (plist-get meta-entry :mtime)
                                             (plist-get st :mtime))
                                      (equal (plist-get meta-entry :size)
                                             (plist-get st :size))))
                     (cache-file (expand-file-name (concat (sha1 norm) ".elc")
                                                   cache-dir)))
                (if (and meta-match
                         (eq (plist-get meta-entry :status) 'no-byte-compile))
                    (setq nobc (1+ nobc))
                  (setq attempts (1+ attempts))
                  (let* ((calls (make-hash-table :test #'eq))
                         ;; A cache without recorded calls cannot be checked
                         ;; for macros, so it is compiled again.
                         (cache-fresh-p
                          (and (file-exists-p cache-file)
                               meta-match
                               (eq (plist-get meta-entry :status) 'ok)
                               (plist-member meta-entry :unresolved)))
                         (cached-raw
                          (when cache-fresh-p
                            (let ((r (elpreload-build--read-unibyte cache-file)))
                              (when (and r (elpreload--valid-elc-magic-p r)) r))))
                         (res (if cached-raw 'cached
                                (elpreload-build--compile-one-to-cache
                                 src cache-file calls)))
                         unresolved macro-calls)
                    ;; TOCTOU check: if source changed mid-compile, retry once.
                    (when (eq res 'ok)
                      (let ((st-after (elpreload-build--file-stat src)))
                        (when (and st-after
                                   (or (not (equal (plist-get st-after :mtime)
                                                   (plist-get st :mtime)))
                                       (not (equal (plist-get st-after :size)
                                                   (plist-get st :size)))))
                          (clrhash calls)
                          (setq st st-after
                                res (elpreload-build--compile-one-to-cache
                                     src cache-file calls))
                          (let ((st-final (elpreload-build--file-stat src)))
                            (when (and st-final
                                       (not (equal (plist-get st-final :mtime)
                                                   (plist-get st :mtime))))
                              (setq stale-during-build t))))))
                    (if cached-raw
                        (setq unresolved (plist-get meta-entry :unresolved))
                      (maphash (lambda (sym _) (push sym unresolved)) calls)
                      (setq unresolved (sort unresolved #'string<)))
                    (dolist (sym unresolved)
                      (when (gethash sym macro-set)
                        (push sym macro-calls)))
                    (setq macro-calls (nreverse macro-calls))
                    (cond
                     ;; Compiled without a macro it needs (or failed because
                     ;; of it): leave the file out so it loads as usual.
                     ((and macro-calls (not (eq res 'no-byte-compile)))
                      (setq attempts (1- attempts))
                      (push (format "%s %S" src macro-calls) macro-excluded)
                      (if (eq res 'error)
                          (remhash norm meta-ht)
                        (puthash (elpreload--normalize-path cache-file)
                                 t active-cache)
                        (puthash norm (list :mtime (plist-get st :mtime)
                                            :size (plist-get st :size)
                                            :status 'ok
                                            :unresolved unresolved)
                                 meta-ht))
                      (push (list :source src :loaded (plist-get m :loaded)
                                  :aliases (plist-get m :aliases)
                                  :features (plist-get m :features)
                                  :mtime (plist-get st :mtime)
                                  :size (plist-get st :size)
                                  :excluded 'macro)
                            updated-modules))
                     ((eq res 'no-byte-compile)
                      ;; Exclude no-byte-compile from failure-rate denominator.
                      (setq attempts (1- attempts)
                            nobc (1+ nobc))
                      (puthash norm (list :mtime (plist-get st :mtime)
                                          :size (plist-get st :size)
                                          :status 'no-byte-compile)
                               meta-ht))
                     ((memq res '(ok cached))
                      (let ((raw (or cached-raw
                                     (elpreload-build--read-unibyte cache-file))))
                        (if (and raw (elpreload--valid-elc-magic-p raw))
                            (progn
                              (puthash (elpreload--normalize-path cache-file) t active-cache)
                              (puthash norm (list :mtime (plist-get st :mtime)
                                                  :size (plist-get st :size)
                                                  :status 'ok
                                                  :unresolved unresolved)
                                       meta-ht)
                              (push (list :source src :loaded (or (plist-get m :loaded) src)
                                          :aliases (plist-get m :aliases)
                                          :features (plist-get m :features)
                                          :raw raw)
                                    compiled)
                              (push (list :source src :loaded (plist-get m :loaded)
                                          :aliases (plist-get m :aliases)
                                          :features (plist-get m :features)
                                          :mtime (plist-get st :mtime)
                                          :size (plist-get st :size))
                                    updated-modules))
                          (setq errors (1+ errors)))))
                     (t
                      (setq errors (1+ errors)))))))))))
        (let ((verdict (elpreload--evaluate-failure-rate errors attempts)))
          (when (eq verdict 'zero-targets)
            (signal 'elpreload-build-error (list "Zero compilable targets")))
          (when (eq verdict 'exceeded)
            (signal 'elpreload-build-error
                    (list (format "Compile failure ratio exceeded (%d/%d)"
                                  errors attempts)))))
        (setq compiled (nreverse compiled)
              updated-modules (nreverse updated-modules))
        (when (null compiled)
          (signal 'elpreload-build-error (list "No compiled entries produced")))
        (let* ((ctx (or (plist-get manifest :context) (elpreload--current-context)))
               (cfg-stats (plist-get manifest :config-stats))
               (new-hash (elpreload-build--compute-manifest-hash updated-modules))
               (new-manifest (list :format-version elpreload-format-version
                                   :emacs-version emacs-version
                                   :context ctx
                                   :config-stats cfg-stats
                                   :manifest-hash new-hash
                                   :load-path (plist-get manifest :load-path)
                                   :macros (plist-get manifest :macros)
                                   :modules updated-modules))
               (bundle-tmp (format "%s.tmp.%d.%d"
                                   bundle-file (emacs-pid) (random 1000000))))
          (unwind-protect
              (progn
                (elpreload-build--emit-bundle bundle-tmp compiled new-manifest)
                (let ((check-raw (elpreload-build--read-unibyte bundle-tmp)))
                  (unless (and check-raw
                               (> (length check-raw) 64)
                               (elpreload--valid-elc-magic-p check-raw))
                    (signal 'elpreload-build-error
                            (list "Generated preload.elc failed verification"))))
                (elpreload--rename-with-retry bundle-tmp bundle-file)
                (elpreload--write-sexp-atomic manifest-file new-manifest)
                (elpreload-build--write-meta meta-file meta-ht dependency-ht)
                (elpreload--write-state
                 (if stale-during-build 'stale 'valid)
                 (list :manifest-hash new-hash
                       :config-stats cfg-stats
                       :auto-rebuild-attempts 0))
                (elpreload-build--gc-cache cache-dir active-cache)
                (elpreload-build--cleanup-orphan-temps (elpreload--path "."))
                (list :bundled (length compiled)
                      :nobc nobc
                      :errors errors
                      :macro-excluded (nreverse macro-excluded)
                      :manifest-hash new-hash
                      :stale stale-during-build))
            (when (file-exists-p bundle-tmp)
              (ignore-errors (delete-file bundle-tmp)))))))))

(defun elpreload-build--worker-main ()
  "Batch subprocess entry point invoked via `emacs -Q --batch'."
  (let ((dir (getenv "ELPRELOAD_DIR")))
    (when (and (stringp dir) (not (string-empty-p dir)))
      (setq elpreload-directory dir)))
  (let ((max-files-env (getenv "ELPRELOAD_MAX_FILES"))
        (max-bytes-env (getenv "ELPRELOAD_MAX_FILE_BYTES"))
        (ratio-env (getenv "ELPRELOAD_MAX_FAILURE_RATIO"))
        (num-rx "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'"))
    (when (and max-files-env (string-match-p num-rx max-files-env))
      (setq elpreload-max-files (string-to-number max-files-env)))
    (when (and max-bytes-env (string-match-p num-rx max-bytes-env))
      (setq elpreload-max-file-bytes (string-to-number max-bytes-env)))
    (when (and ratio-env (string-match-p num-rx ratio-env))
      (setq elpreload-max-failure-ratio (string-to-number ratio-env))))
  (condition-case err
      (let ((res (elpreload-build--execute-build)))
        (princ (format "ELPRELOAD_OK %S\n" res))
        (kill-emacs 0))
    (error
     (princ (format "ELPRELOAD_ERR %S\n" err) #'external-debugging-output)
     (kill-emacs 1))))

;;;; Subprocess orchestration (sync & async)

(defun elpreload-build--preloaded-stems ()
  "Return a hash set of `preloaded-file-list' entries without Lisp suffixes."
  (let ((stems (make-hash-table :test #'equal)))
    (dolist (f (bound-and-true-p preloaded-file-list) stems)
      (puthash (elpreload--strip-elisp-suffix f) t stems))))

(defun elpreload-build--preloaded-file-p (file &optional stems)
  "Return non-nil if FILE is one of the libraries dumped into Emacs.
Those are already in memory at startup and never loaded again.  STEMS is
the set from `elpreload-build--preloaded-stems', computed when nil."
  (and (stringp lisp-directory)
       (file-in-directory-p file lisp-directory)
       (gethash (elpreload--strip-elisp-suffix
                 (file-relative-name file lisp-directory))
                (or stems (elpreload-build--preloaded-stems)))))

(defun elpreload-build--ensure-manifest ()
  "Ensure `manifest.eld' exists, synthesizing from `load-history' if absent."
  (let ((mf (elpreload--path "manifest.eld")))
    (unless (elpreload--read-sexp-file mf)
      (let* ((stems (elpreload-build--preloaded-stems))
             (loaded (delq nil
                           (mapcar (lambda (e)
                                     (and (consp e) (stringp (car e))
                                          (not (elpreload-build--preloaded-file-p
                                                (car e) stems))
                                          (car e)))
                                   (reverse load-history))))
             (manifest (elpreload-build--build-manifest-from-paths loaded)))
        (elpreload--write-sexp-atomic mf manifest)))))

(defun elpreload-build--build-command ()
  "Construct batch Emacs command line to run `elpreload-build--worker-main'."
  (let* ((emacs-bin (expand-file-name invocation-name invocation-directory))
         ;; Prefer the file that defined the running code over whatever
         ;; `load-path' finds first, so the worker uses the same version.
         (lib-file (or (symbol-file 'elpreload-boot 'defun)
                       (locate-library "elpreload")))
         (lib-dir (and lib-file (file-name-directory lib-file))))
    (unless lib-dir
      (signal 'elpreload-build-error (list "Cannot locate elpreload library directory")))
    (list emacs-bin "-Q" "--batch"
          "-L" lib-dir
          "-l" "elpreload-build"
          "-f" "elpreload-build--worker-main")))

(defun elpreload-build--auto-rebuild-attempts (mhash)
  "Return failed automatic build attempts recorded for manifest hash MHASH.
Attempts recorded against a different hash count as zero, so a changed
startup configuration gets a fresh set of automatic retries."
  (let ((persisted (elpreload--read-state)))
    (if (equal (plist-get persisted :manifest-hash) mhash)
        (or (plist-get persisted :auto-rebuild-attempts) 0)
      0)))

(defun elpreload-build--record-failure (prev-state reason &optional auto-p)
  "Restore PREV-STATE after build failure and increment attempts if AUTO-P.
REASON is stored as `:last-error'.  Attempts are counted per manifest hash."
  (let* ((persisted (elpreload--read-state))
         (mhash (or (plist-get (elpreload--read-sexp-file
                                (elpreload--path "manifest.eld"))
                               :manifest-hash)
                    (plist-get persisted :manifest-hash)))
         (attempts (elpreload-build--auto-rebuild-attempts mhash))
         (next-attempts (if auto-p (1+ attempts) attempts)))
    (elpreload--write-state (if (memq prev-state '(missing stale retrace broken valid))
                               prev-state
                             'stale)
                           (list :manifest-hash mhash
                                 :auto-rebuild-attempts next-attempts
                                 :last-error reason))
    (elpreload--log "Build failed (%s); restored state=%s" reason prev-state)))

(defun elpreload-build--kill-process-safely (proc)
  "Terminate PROC cleanly, escalating to SIGKILL if needed."
  (when (and proc (process-live-p proc))
    (ignore-errors (interrupt-process proc))
    (ignore-errors (kill-process proc))))

(defun elpreload-build--run-sync (cmd env timeout prev-state)
  "Run batch build CMD synchronously with ENV and TIMEOUT.
Returns non-nil on success, nil on failure."
  (let* ((process-environment env)
         (out-buf (generate-new-buffer " *elpreload-sync-out*"))
         (proc nil)
         (deadline (+ (float-time) timeout))
         (timed-out nil)
         (succeeded nil))
    (unwind-protect
        (condition-case err
            (progn
              (setq proc (make-process :name "elpreload-build-sync"
                                       :buffer out-buf
                                       :command cmd
                                       :connection-type 'pipe
                                       :noquery t))
              (while (and (process-live-p proc) (< (float-time) deadline))
                (accept-process-output proc 0.1))
              (when (process-live-p proc)
                (setq timed-out t)
                (elpreload-build--kill-process-safely proc))
              (let ((code (process-exit-status proc))
                    (output (with-current-buffer out-buf
                              (buffer-substring-no-properties
                               (point-min) (min (point-max) 4000)))))
                (if (and (not timed-out) (eql code 0))
                    (progn
                      (setq succeeded t
                            elpreload--state
                            (or (plist-get (elpreload--read-state) :state) 'valid))
                      (elpreload--log "Sync build succeeded: %s" (string-trim output)))
                  (elpreload-build--record-failure
                   prev-state
                   (if timed-out
                       (format "timeout after %ss" timeout)
                     (format "exit=%S output=%s" code (string-trim output)))))))
          (error
           (elpreload-build--record-failure prev-state (format "%S" err)))
          (quit
           ;; Restore the state so later rebuilds and cleans are not refused
           ;; as "already building", then let the user's C-g abort the command.
           (elpreload-build--record-failure prev-state "interrupted by quit")
           (signal (car err) (cdr err))))
      (elpreload-build--kill-process-safely proc)
      (when (buffer-live-p out-buf) (kill-buffer out-buf))
      (elpreload-build--release-lock))
    succeeded))

(defun elpreload-build--run-async (cmd env timeout prev-state auto-p)
  "Run batch build CMD asynchronously with ENV, TIMEOUT, and AUTO-P flag."
  (let* ((process-environment env)
         (out-buf (generate-new-buffer " *elpreload-async-out*"))
         (proc nil))
    (condition-case err
        (progn
          (setq proc
                (make-process
                 :name "elpreload-build"
                 :buffer out-buf
                 :command cmd
                 :connection-type 'pipe
                 :noquery t
                 :sentinel
                 (lambda (p _event)
                   (unless (process-live-p p)
                     (when (timerp elpreload-build--timeout-timer)
                       (cancel-timer elpreload-build--timeout-timer)
                       (setq elpreload-build--timeout-timer nil))
                     (setq elpreload--build-process nil)
                     (let ((code (process-exit-status p))
                           (output (if (buffer-live-p out-buf)
                                       (with-current-buffer out-buf
                                         (buffer-substring-no-properties
                                          (point-min) (min (point-max) 4000)))
                                     "")))
                       (when (buffer-live-p out-buf) (kill-buffer out-buf))
                       (elpreload-build--release-lock)
                       (if (eql code 0)
                           (progn
                             (setq elpreload--state
                                   (or (plist-get (elpreload--read-state) :state)
                                       'valid))
                             (elpreload--log "Async build succeeded: %s"
                                            (string-trim output))
                             (message "elpreload: rebuild complete"))
                         (elpreload-build--record-failure
                          prev-state
                          (format "async exit=%S output=%s" code (string-trim output))
                          auto-p)
                         (message "elpreload: rebuild failed (see *elpreload-log*)"))
                       (when elpreload-build--stale-during-build
                         (setq elpreload-build--stale-during-build nil)
                         (elpreload-build--mark-stale "saved during build")))))))
          (setq elpreload--build-process proc)
          (setq elpreload-build--timeout-timer
                (run-with-timer
                 timeout nil
                 (lambda ()
                   (when (and proc (process-live-p proc))
                     (elpreload--log "Async build timed out after %ss" timeout)
                     (elpreload-build--kill-process-safely proc)))))
          t)
      (error
       (when (buffer-live-p out-buf) (kill-buffer out-buf))
       (elpreload-build--release-lock)
       (elpreload-build--record-failure prev-state (format "spawn error: %S" err) auto-p)
       nil))))

;;;###autoload
(defun elpreload-rebuild (&optional sync auto-p)
  "Rebuild `preload.elc' from `manifest.eld' (or `load-history').
When SYNC is non-nil, run synchronously and return non-nil on success or nil
on failure.  AUTO-P is internal and tracks automatic rebuild retry limits."
  (interactive "P")
  (if (or (eq elpreload--state 'building)
          (and elpreload--build-process (process-live-p elpreload--build-process)))
      (progn
        (elpreload--log "Rebuild rejected: another build is already in progress")
        (message "elpreload: build already in progress")
        nil)
    (let ((prev-state elpreload--state)
          (lock-acquired nil))
      (condition-case err
          (progn
            (elpreload--assert-safe-directory)
            (elpreload-build--ensure-manifest)
            (elpreload-build--acquire-lock)
            (setq lock-acquired t
                  elpreload--state 'building)
            (let* ((timeout (elpreload--validated-positive-number
                             elpreload-build-timeout-seconds 300
                             "elpreload-build-timeout-seconds"))
                   (max-files (elpreload--validated-positive-number
                               elpreload-max-files 500 "elpreload-max-files"))
                   (max-bytes (elpreload--validated-positive-number
                               elpreload-max-file-bytes (* 10 1024 1024)
                               "elpreload-max-file-bytes"))
                   (ratio (elpreload--validated-failure-ratio))
                   (cmd (elpreload-build--build-command))
                   (env (append
                         (list (format "ELPRELOAD_DIR=%s"
                                       (expand-file-name elpreload-directory))
                               (format "ELPRELOAD_MAX_FILES=%d" max-files)
                               (format "ELPRELOAD_MAX_FILE_BYTES=%d" max-bytes)
                               (format "ELPRELOAD_MAX_FAILURE_RATIO=%s" ratio))
                         process-environment)))
              (if sync
                  (elpreload-build--run-sync cmd env timeout prev-state)
                (elpreload-build--run-async cmd env timeout prev-state auto-p))))
        (error
         (when lock-acquired
           (elpreload-build--release-lock))
         (elpreload-build--record-failure prev-state (format "%S" err) auto-p)
         (message "elpreload: rebuild failed (see *elpreload-log*)")
         nil)))))

;;;; Freshness checks & stale handling

(defun elpreload-build--manifest-sources-stale-p ()
  "Check all manifest sources against recorded mtime/size using `while-no-input'.
Returns `stale', `fresh', or `interrupted'."
  (let ((manifest (elpreload--read-sexp-file (elpreload--path "manifest.eld"))))
    (if (not (and (listp manifest) (listp (plist-get manifest :modules))))
        'stale
      (let ((res
             (while-no-input
               (let ((found-stale nil))
                 (dolist (m (plist-get manifest :modules))
                   (unless found-stale
                     (let* ((src (plist-get m :source))
                            (st (elpreload-build--file-stat src)))
                       (when (or (null st)
                                 (not (equal (plist-get st :mtime)
                                             (plist-get m :mtime)))
                                 (not (equal (plist-get st :size)
                                             (plist-get m :size))))
                         (setq found-stale t)))))
                 (if found-stale 'stale 'fresh)))))
        (if (memq res '(stale fresh)) res 'interrupted)))))

;;;###autoload
(defun elpreload-build--schedule-debounced-rebuild ()
  "Schedule an automatic rebuild after debounce, respecting max attempts."
  (let* ((persisted (elpreload--read-state))
         (attempts (or (plist-get persisted :auto-rebuild-attempts) 0)))
    (if (>= attempts elpreload-max-auto-rebuild-attempts)
        (elpreload--log "Auto-rebuild suppressed: reached max attempts (%d)" attempts)
      (when (timerp elpreload--debounce-timer)
        (cancel-timer elpreload--debounce-timer))
      (setq elpreload--debounce-timer
            (run-with-timer
             elpreload-rebuild-debounce-seconds nil
             (lambda ()
               (setq elpreload--debounce-timer nil)
               (unless (or noninteractive (eq elpreload--state 'building))
                 (elpreload-rebuild nil t))))))))

;;;###autoload
(defun elpreload-build--mark-stale (&optional reason)
  "Persist `stale' state (with optional REASON) and schedule rebuild if enabled.
While an asynchronous build runs, only remember the request: the running
build may already have read the old source and will write `valid' when it
finishes, so the sentinel marks the bundle stale again afterwards."
  (if (and elpreload--build-process (process-live-p elpreload--build-process))
      (progn
        (elpreload--log "Bundle changed during build (%s); rebuilding afterwards"
                        (or reason "unspecified"))
        (setq elpreload-build--stale-during-build t))
    (elpreload--log "Marked bundle stale (%s)" (or reason "unspecified"))
    (elpreload--write-state 'stale)
    (when (and elpreload-auto-rebuild-on-stale (not noninteractive))
      (elpreload-build--schedule-debounced-rebuild))))

;;;###autoload
(defun elpreload-build--schedule-idle-check ()
  "Schedule `idle-strict' freshness verification."
  (let ((delay (elpreload--validated-positive-number
                elpreload-idle-check-delay 10 "elpreload-idle-check-delay")))
    (when (timerp elpreload--idle-timer)
      (cancel-timer elpreload--idle-timer))
    (setq elpreload--idle-timer
          (run-with-idle-timer
           delay nil
           (lambda ()
             (setq elpreload--idle-timer nil)
             (condition-case err
                 (when (eq (elpreload-build--manifest-sources-stale-p) 'stale)
                   (elpreload-build--mark-stale "idle-strict"))
               (error
                (elpreload--log "Idle freshness check error: %S" err))))))))

;;;; Safe clean

;;;###autoload
(defun elpreload-clean ()
  "Remove all elpreload artifacts inside `elpreload-directory' safely.
Refuses to run while a build is active or if `elpreload-directory' is unsafe."
  (interactive)
  (when (or (eq elpreload--state 'building)
            (and elpreload--build-process (process-live-p elpreload--build-process)))
    (signal 'elpreload-lock-error
            (list "Cannot clean while elpreload build is active")))
  (let* ((dir (elpreload--assert-safe-directory))
         (true-root (file-name-as-directory (file-truename dir)))
         (lock (elpreload-build--lock-file))
         (timeout (elpreload--validated-positive-number
                   elpreload-build-timeout-seconds 300
                   "elpreload-build-timeout-seconds")))
    ;; Refuse clean if another live process currently holds build.lock.
    (when (and (file-exists-p lock) (not (file-symlink-p lock)))
      (let ((data (elpreload--read-sexp-file lock)))
        (unless (elpreload--lock-stale-p data (float-time) timeout 'query)
          (signal 'elpreload-lock-error
                  (list "Cannot clean while another elpreload build holds build.lock"
                        (plist-get data :pid))))))
    (dolist (name '("preload.elc" "preload.elc.broken"
                    "manifest.eld" "state.eld" "build.lock"))
      (let ((p (expand-file-name name dir)))
        (when (and (file-exists-p p)
                   (not (file-symlink-p p))
                   (string-prefix-p true-root (file-truename p)))
          (delete-file p))))
    (let ((cache (expand-file-name "cache" dir)))
      (when (and (file-directory-p cache)
                 (not (file-symlink-p cache))
                 (string-prefix-p true-root (file-truename cache)))
        (delete-directory cache t)))
    (elpreload-build--cleanup-orphan-temps dir)
    ;; A pending rebuild or idle check would recreate files after cleaning.
    (dolist (timer (list elpreload--debounce-timer elpreload--idle-timer))
      (when (timerp timer) (cancel-timer timer)))
    (setq elpreload--debounce-timer nil
          elpreload--idle-timer nil)
    (setq elpreload--state 'missing
          elpreload--loaded-files nil
          elpreload--bundle-manifest-hash nil
          elpreload--bundle-file-count 0
          elpreload--load-time nil)
    (elpreload--remove-short-circuit)
    (elpreload--log "Cleaned elpreload artifacts under %s" dir)
    (message "elpreload: cleaned")
    t))

(provide 'elpreload-build)
;;; elpreload-build.el ends here
