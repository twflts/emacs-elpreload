;;; elpreload.el --- Single .elc startup bundler for fast Emacs boot -*- lexical-binding: t; -*-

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

;; Drop-in startup accelerator that consolidates startup-loaded Emacs Lisp
;; libraries into a single byte-compiled file (`preload.elc`) without modifying
;; original package directories or user configuration structure.
;;
;; Typical usage in `init.el' (recommended after OS/coding setup and
;; `package-initialize', before heavy package configuration):
;;
;;   (add-to-list 'load-path "/path/to/elpreload")
;;   (require 'elpreload)
;;   (elpreload-boot)
;;
;; Removing those lines immediately restores ordinary Emacs startup.

;;; Code:

(eval-when-compile
  (require 'subr-x))

(defvar native-comp-enable-subr-trampolines)

;;;; Error hierarchy

(define-error 'elpreload-error "elpreload error")
(define-error 'elpreload-incompatible-error
  "Incompatible elpreload artifact" 'elpreload-error)
(define-error 'elpreload-context-mismatch-error
  "Execution context mismatch for elpreload" 'elpreload-error)
(define-error 'elpreload-unsafe-directory-error
  "Unsafe elpreload directory" 'elpreload-error)
(define-error 'elpreload-lock-error
  "elpreload build lock error" 'elpreload-error)
(define-error 'elpreload-build-error
  "elpreload build failed" 'elpreload-error)

;;;; Single source of truth: constants and customization

(defconst elpreload-format-version 2
  "Artifact format version for `preload.elc' and metadata files.")

(defconst elpreload-valid-states
  '(missing valid stale retrace building broken)
  "Valid bundle lifecycle states.")

(defconst elpreload-valid-freshness-modes
  '(manual watch-dirs idle-strict)
  "Allowed values for `elpreload-freshness-mode'.")

(defconst elpreload-max-exclude-entries 64
  "Maximum number of entries honored in exclude lists.")

(defconst elpreload-max-watch-paths 8
  "Maximum number of paths checked in `watch-dirs' freshness mode.")

(defconst elpreload-max-config-files 8
  "Maximum number of config files tracked for automatic retrace.")

(defconst elpreload-rename-retry-count 3
  "Maximum retries for `rename-file' when Windows holds a file lock.")

(defconst elpreload-rename-retry-interval 0.2
  "Seconds to wait between `rename-file' retries.")

(defconst elpreload-max-auto-rebuild-attempts 3
  "Maximum automatic rebuild attempts for the same manifest hash.")

(defconst elpreload-rebuild-debounce-seconds 2.0
  "Seconds to wait after a stale mark before an automatic rebuild starts.")

(defconst elpreload-startup-cleanup-hook-depth 90
  "Hook depth on `emacs-startup-hook' for removing startup load advice.")

(defconst elpreload-max-recursive-thunk-depth 4
  "Maximum per-module recursive nesting depth for in-memory thunk execution.
Allows legitimate mutual `require' cycles (such as `skk-vars' <-> `skk') to
complete in memory while bounding runaway recursion.")

(defconst elpreload-lock-future-skew-seconds 60
  "Seconds of future clock skew beyond which a lock timestamp is treated stale.")

(defconst elpreload-log-buffer-name "*elpreload-log*"
  "Name of the detailed diagnostic log buffer.")

(defconst elpreload-log-max-lines 2000
  "Maximum number of lines retained in `elpreload-log-buffer-name'.")

(defconst elpreload-default-exclude-regexps
  '("/package-quickstart\\.elc?\\'"
    "-autoloads\\.elc?\\(?:\\.gz\\)?\\'"
    "-pkg\\.el\\(?:\\.gz\\)?\\'"
    "-theme\\.elc?\\(?:\\.gz\\)?\\'"
    "/\\(?:early-init\\|init\\)\\.elc?\\'"
    "/per-init\\(?:-after\\)?\\.elc?\\'"
    "/\\(?:subdirs\\|site-start\\)\\.elc?\\'"
    "/elpreload\\(?:-build\\|-diag\\)?\\.elc?\\'"
    "/eval-\\(?:probe\\|harness\\)\\.elc?\\'"
    "/init-\\(?:vanilla\\|bundled\\)\\.elc?\\'"
    "\\.\\(?:so\\|dll\\|dylib\\)\\'"
    "/term/[^/]+-win\\.elc?\\(?:\\.gz\\)?\\'")
  "Default path regexps excluded from bundling.")

(defgroup elpreload nil
  "Single .elc startup bundler for fast Emacs startup."
  :group 'initialization
  :prefix "elpreload-")

(defcustom elpreload-directory (locate-user-emacs-file "elpreload/")
  "Directory storing `preload.elc', manifests, caches, and lock files."
  :type 'directory
  :group 'elpreload)

(defcustom elpreload-freshness-mode 'manual
  "How `elpreload' checks whether `preload.elc' is stale.
- `manual': no source checks; rebuild via command or hooks.
- `watch-dirs': check mtimes of `elpreload-watch-paths' at startup.
- `idle-strict': verify all sources once Emacs is idle after startup.
Config files are checked at startup in every mode while
`elpreload-auto-retrace-on-config-change' is non-nil."
  :type '(choice (const :tag "Manual (no source checks)" manual)
                 (const :tag "Watch representative paths" watch-dirs)
                 (const :tag "Verify all sources when idle" idle-strict))
  :group 'elpreload)

(defcustom elpreload-watch-paths nil
  "Representative files or directories checked in `watch-dirs' mode.
A directory mtime changes only when entries are added, removed, or
renamed, so list files to detect edits in place.  Only the first
`elpreload-max-watch-paths' entries are checked."
  :type '(repeat string)
  :group 'elpreload)

(defcustom elpreload-idle-check-delay 10
  "Idle seconds after startup before `idle-strict' freshness verification runs."
  :type 'number
  :group 'elpreload)

(defcustom elpreload-max-files 500
  "Maximum number of libraries included in a single `preload.elc'."
  :type 'integer
  :group 'elpreload)

(defcustom elpreload-max-file-bytes (* 10 1024 1024)
  "Maximum source file size in bytes eligible for bundling."
  :type 'integer
  :group 'elpreload)

(defcustom elpreload-build-timeout-seconds 300
  "Timeout in seconds for a batch build subprocess."
  :type 'number
  :group 'elpreload)

(defcustom elpreload-max-failure-ratio 0.10
  "Maximum allowed compile-failure ratio before aborting a build."
  :type 'float
  :group 'elpreload)

(defcustom elpreload-exclude-features nil
  "Feature symbols excluded from bundling (e.g., to keep native `.eln' speed)."
  :type '(repeat symbol)
  :group 'elpreload)

(defcustom elpreload-exclude-regexp-list nil
  "Additional path regexps excluded from bundling."
  :type '(repeat regexp)
  :group 'elpreload)

(defcustom elpreload-bypass-predicate nil
  "Optional zero-argument function returning non-nil to bypass bundling."
  :type '(choice (const :tag "None" nil) function)
  :group 'elpreload)

(defcustom elpreload-auto-build-on-trace t
  "When non-nil, start an asynchronous build after initial trace collection."
  :type 'boolean
  :group 'elpreload)

(defcustom elpreload-auto-rebuild-on-stale t
  "When non-nil, schedule an asynchronous rebuild when bundle becomes stale."
  :type 'boolean
  :group 'elpreload)

(defcustom elpreload-auto-retrace-on-config-change t
  "When non-nil, retrace automatically if tracked config files changed."
  :type 'boolean
  :group 'elpreload)

(defcustom elpreload-config-files nil
  "Optional explicit list of config files monitored for automatic retrace.
When nil, automatically tracks `early-init.el', `user-init-file'/`init.el',
`custom-file', `per-init.el', and `per-init-after.el'."
  :type '(repeat string)
  :group 'elpreload)

(defcustom elpreload-watch-after-save t
  "When non-nil, mark bundle stale when saving a file included in `preload.elc'."
  :type 'boolean
  :group 'elpreload)

(defcustom elpreload-hook-package-managers t
  "When non-nil, attach update hooks to `package.el' and `el-get'."
  :type 'boolean
  :group 'elpreload)

;;;; Runtime state variables

(defvar elpreload--state 'missing
  "Current lifecycle state in this Emacs session.")

(defvar elpreload--loaded-files nil
  "Hash table of normalized exact source/loaded paths included in `preload.elc'.")

(defvar elpreload--feature-thunks nil
  "Startup-only `eq' hash table mapping provided features to thunk records.")

(defvar elpreload--path-thunks nil
  "Startup-only `equal' hash table mapping exact paths to thunk records.")

(defvar elpreload--sans-thunks nil
  "Startup-only `equal' hash table mapping sans-ext paths to thunk records.")

(defvar elpreload--basename-thunks nil
  "Startup-only `equal' hash table mapping unique basenames to thunk records.")

(defvar elpreload--handler-regexp nil
  "Precomputed `regexp-opt' pattern for C `autoload' interception.")

(defvar elpreload--handler-entry nil
  "Active cons cell inserted into `file-name-handler-alist' during startup.")

(defvar elpreload--reg-current nil
  "Current thunk record being populated by `elpreload--rf' during bundle load.")

(defvar elpreload--in-progress nil
  "Stack of canonical module paths currently executing via `elpreload--exec-thunk'.")

(defvar elpreload--current-mem-load nil
  "Canonical path currently firing `do-after-load-evaluation' from memory.")

(defvar elpreload--in-after-init-hook nil
  "Non-nil while `after-init-hook' is executing during startup.
Allows lazy-thunk dispatch to serve modules loaded in `after-init-hook'
\(e.g., `skk-preload') even though Emacs sets `after-init-time' right before
running `after-init-hook'.")

(defvar elpreload--bundle-manifest-hash nil
  "Manifest hash embedded in the loaded `preload.elc'.")

(defvar elpreload--bundle-file-count 0
  "Number of modules embedded in the loaded `preload.elc'.")

(defvar elpreload--load-time nil
  "Elapsed seconds spent loading `preload.elc' in this session.")

(defvar elpreload--short-circuit-count 0
  "Number of bundled modules executed from memory during startup.")

(defvar elpreload--skipped-count 0
  "Number of skipped files recorded during the latest trace or load.")

(defvar elpreload--booted nil
  "Non-nil once `elpreload-boot' has executed in this session.")

(defvar elpreload--loading-bundle nil
  "Non-nil while `preload.elc' itself is being evaluated by `elpreload-boot'.")

(defvar elpreload--short-circuit-active nil
  "Non-nil while the startup-only direct `load' short-circuit advice is active.")

(defvar elpreload--package-hooks-installed nil
  "Non-nil once package manager update hooks have been registered.")

(defvar elpreload--after-save-hook-installed nil
  "Non-nil once `after-save-hook' watcher has been registered.")

(defvar elpreload--build-process nil
  "Currently running asynchronous batch build process, or nil.")

(defvar elpreload--debounce-timer nil
  "Active debounce timer for automatic rebuilds.")

(defvar elpreload--idle-timer nil
  "Active idle timer for `idle-strict' freshness checks.")

(defvar elpreload--trace-paths nil
  "Loaded paths in reverse completion (post-order) recorded during tracing.")

(defvar elpreload--tracing nil
  "Non-nil from `elpreload--start-trace' until the manifest is written.")

;;;; Autoloads for build/trace/clean module

(autoload 'elpreload-rebuild "elpreload-build"
  "Rebuild `preload.elc' from manifest or `load-history'." t)
(autoload 'elpreload-clean "elpreload-build"
  "Remove all elpreload artifacts and caches safely." t)
(autoload 'elpreload-build--finish-trace "elpreload-build"
  "Stop tracing, write `manifest.eld', and optionally start a build.")
(autoload 'elpreload-build--remove-trace-hooks "elpreload-build"
  "Remove every hook function installed by `elpreload--start-trace'.")
(autoload 'elpreload-build--schedule-idle-check "elpreload-build"
  "Schedule `idle-strict' freshness verification.")
(autoload 'elpreload-build--mark-stale "elpreload-build"
  "Mark persistent state as `stale' and optionally schedule rebuild.")
(autoload 'elpreload-build--schedule-debounced-rebuild "elpreload-build"
  "Schedule an automatic rebuild after debounce with attempt limit.")
(autoload 'elpreload-diag-inspect-bundle "elpreload-diag"
  "Display `preload.elc' metadata and module list in a buffer." t)
(autoload 'elpreload-diag-capture-snapshot "elpreload-diag"
  "Capture equivalence and timing snapshot of current Emacs session." t)
(autoload 'elpreload-diag-write-snapshot "elpreload-diag"
  "Capture snapshot and save it to FILE for `elpreload-diag-compare-files'." t)
(autoload 'elpreload-diag-compare-files "elpreload-diag"
  "Compare baseline and bundled snapshot files." t)
(autoload 'elpreload-diag-runtime-bench "elpreload-diag"
  "Run deterministic runtime micro-benchmarks." t)
(autoload 'elpreload-diag-enable-startup-profiler "elpreload-diag"
  "Enable lightweight startup `load' profiler.")

;;;; Pure helpers (path normalization, validation, safety, parsing)

(defun elpreload--log (fmt &rest args)
  "Append formatted message (FMT with ARGS) to `elpreload-log-buffer-name'."
  (let ((msg (apply #'format fmt args))
        (stamp (format-time-string "%Y-%m-%d %H:%M:%S")))
    (with-current-buffer (get-buffer-create elpreload-log-buffer-name)
      (goto-char (point-max))
      (insert "[" stamp "] " msg "\n")
      (let ((excess (- (count-lines (point-min) (point-max))
                       elpreload-log-max-lines)))
        (when (> excess 0)
          (goto-char (point-min))
          (forward-line excess)
          (delete-region (point-min) (point)))))))

(defun elpreload--normalize-path (path &optional windows-p)
  "Normalize PATH to an expanded canonical form without touching disk.
When WINDOWS-P is non-nil (defaults to `(eq system-type \\='windows-nt)'),
convert backslashes to slashes and lowercase the path."
  (when (and (stringp path) (not (string-empty-p path)))
    (let* ((is-win (if (null windows-p)
                       (eq system-type 'windows-nt)
                     (not (eq windows-p 'posix))))
           (s (if is-win
                  (subst-char-in-string ?\\ ?/ path)
                path))
           (expanded (expand-file-name s)))
      (if is-win (downcase expanded) expanded))))

(defun elpreload--strip-elisp-suffix (path)
  "Strip `.elc', `.el.gz', or `.el' suffix from PATH if present."
  (cond
   ((not (stringp path)) nil)
   ((string-suffix-p ".el.gz" path) (substring path 0 -6))
   ((string-suffix-p ".elc" path) (substring path 0 -4))
   ((string-suffix-p ".el" path) (substring path 0 -3))
   (t path)))

(defun elpreload--finite-number-p (val)
  "Return non-nil if VAL is a finite number (not NaN or infinity)."
  (or (integerp val)
      (and (floatp val)
           (not (isnan val))
           (not (= val 1.0e+INF))
           (not (= val -1.0e+INF)))))

(defun elpreload--validated-freshness-mode ()
  "Return validated `elpreload-freshness-mode', falling back to `manual'."
  (if (memq elpreload-freshness-mode elpreload-valid-freshness-modes)
      elpreload-freshness-mode
    (elpreload--log "Invalid elpreload-freshness-mode %S; using manual"
                   elpreload-freshness-mode)
    'manual))

(defun elpreload--validated-positive-number (val default name &optional max-val)
  "Validate VAL as a finite positive number (<= MAX-VAL if given).
Log and return DEFAULT if invalid.  NAME is used for diagnostics."
  (if (and (elpreload--finite-number-p val)
           (> val 0)
           (or (null max-val) (<= val max-val)))
      val
    (elpreload--log "Invalid %s (%S); using default %S" name val default)
    default))

(defun elpreload--validated-failure-ratio ()
  "Return validated failure ratio in [0.0, 1.0], falling back to 0.10."
  (if (and (elpreload--finite-number-p elpreload-max-failure-ratio)
           (>= elpreload-max-failure-ratio 0.0)
           (<= elpreload-max-failure-ratio 1.0))
      (float elpreload-max-failure-ratio)
    (elpreload--log "Invalid elpreload-max-failure-ratio (%S); using 0.10"
                   elpreload-max-failure-ratio)
    0.10))

(defun elpreload--bypass-p (&optional env-val pred)
  "Return non-nil if bundling should be bypassed.
ENV-VAL defaults to `(getenv \"EMACS_NO_PRELOAD\")'.
PRED defaults to `elpreload-bypass-predicate'."
  (let ((ev (if (eq env-val 'unset) nil
              (or env-val (getenv "EMACS_NO_PRELOAD"))))
        (fn (or pred elpreload-bypass-predicate)))
    (or (and (stringp ev)
             (not (string-empty-p ev))
             (not (string= ev "0")))
        (and (functionp fn)
             (condition-case err
                 (not (null (funcall fn)))
               (error
                ;; Fail-safe: bypass bundling if user predicate errors.
                (elpreload--log "Bypass predicate errored (%S); bypassing" err)
                t))))))

(defun elpreload--safe-directory-p (dir &optional home-dir emacs-dir)
  "Return non-nil if DIR is a safe dedicated directory for elpreload artifacts.
Rejects root paths, UNC roots, HOME-DIR, EMACS-DIR itself, and symlinks."
  (condition-case nil
      (when (and (stringp dir) (not (string-empty-p dir)))
        (let* ((expanded (directory-file-name (expand-file-name dir)))
               (is-win (eq system-type 'windows-nt))
               (norm (lambda (p)
                       (let ((s (directory-file-name
                                 (file-truename (expand-file-name p)))))
                         (if is-win (downcase s) s))))
               (true-dir (funcall norm expanded))
               (raw-home (or home-dir (getenv "HOME")))
               (home (funcall norm (if (and (stringp raw-home)
                                            (not (string-empty-p raw-home)))
                                       raw-home
                                     "~")))
               (ued (funcall norm (or emacs-dir user-emacs-directory))))
          (and
           ;; Reject symlinks at target path itself.
           (not (file-symlink-p expanded))
           ;; Reject if existing path is not a directory.
           (or (not (file-exists-p expanded))
               (file-directory-p expanded))
           ;; Reject filesystem root ("/", "c:/", "c:", or Windows UNC share root).
           (not (string= true-dir "/"))
           (not (string-match-p "\\`[a-zA-Z]:/?\\'" true-dir))
           (not (string-match-p "\\`//[^/]+\\(?:/[^/]+\\)?/?\\'" true-dir))
           ;; Reject HOME and user-emacs-directory itself.
           (not (string= true-dir home))
           (not (string= true-dir ued))
           ;; If directory exists, require writable permission.
           (or (not (file-exists-p expanded))
               (file-writable-p expanded))
           ;; Reject an existing directory owned by another user (for
           ;; example under /tmp): its `preload.elc' would be loaded.
           ;; Windows reports no meaningful owner id, so skip it there.
           (or is-win
               (not (file-exists-p expanded))
               (eql (file-attribute-user-id (file-attributes expanded 'integer))
                    (user-uid))))))
    (error nil)))

(defun elpreload--assert-safe-directory (&optional dir)
  "Validate DIR (default `elpreload-directory') and return expanded dir path.
Signals `elpreload-unsafe-directory-error' on failure."
  (let ((target (or dir elpreload-directory)))
    (unless (elpreload--safe-directory-p target)
      (signal 'elpreload-unsafe-directory-error
              (list "Unsafe elpreload-directory" target)))
    (file-name-as-directory (expand-file-name target))))

(defun elpreload--valid-elc-magic-p (raw-bytes &optional expected-major)
  "Return non-nil if unibyte string RAW-BYTES has a valid `;ELC' header.
EXPECTED-MAJOR defaults to `emacs-major-version'."
  (let ((major (or expected-major emacs-major-version)))
    (and (stringp raw-bytes)
         (>= (length raw-bytes) 8)
         (string-prefix-p ";ELC" raw-bytes)
         (let ((ver (aref raw-bytes 4)))
           (or (= ver major)
               ;; Emacs development snapshots (.0.xx) write major-1 in bytecomp.el.
               (and (zerop emacs-minor-version)
                    (= ver (1- major)))))
         (= (aref raw-bytes 5) 0)
         (= (aref raw-bytes 6) 0)
         (= (aref raw-bytes 7) 0))))

(defun elpreload--evaluate-failure-rate (errors attempts &optional max-ratio)
  "Classify compile result for ERRORS out of ATTEMPTS against MAX-RATIO.
Returns `zero-targets', `exceeded', or `ok'."
  (let ((limit (if max-ratio max-ratio (elpreload--validated-failure-ratio))))
    (cond
     ((<= attempts 0) 'zero-targets)
     ((> (/ (float errors) (float attempts)) limit) 'exceeded)
     (t 'ok))))

(defun elpreload--lock-stale-p (lock-data now timeout-sec &optional live-pids)
  "Return non-nil if LOCK-DATA represents a stale or malformed build lock.
NOW is current epoch time, TIMEOUT-SEC is max age, LIVE-PIDS is an optional
list of active integer PIDs (defaults to `(list-system-processes)')."
  (cond
   ((or (null lock-data) (not (listp lock-data))) t)
   (t
    (let ((pid (plist-get lock-data :pid))
          (created (plist-get lock-data :created-at))
          (lock-host (plist-get lock-data :host)))
      (cond
       ((not (and (integerp pid) (> pid 0))) t)
       ((not (elpreload--finite-number-p created)) t)
       ;; Reject timestamps implausibly far in the future.
       ((> (- created now) elpreload-lock-future-skew-seconds) t)
       ;; Reject timestamps older than timeout.
       ((> (- now created) timeout-sec) t)
       ;; On a shared filesystem, do not probe local PIDs for a remote host lock.
       ((and (stringp lock-host)
             (not (string-empty-p lock-host))
             (not (string= lock-host (system-name)))
             (not (listp live-pids)))
        nil)
       ;; Check PID liveness when supported by OS.
       (t
        (let ((pids (if (eq live-pids 'query)
                        (ignore-errors (list-system-processes))
                      (or live-pids (ignore-errors (list-system-processes))))))
          (and (listp pids)
               (not (null pids))
               (not (memq pid pids))))))))))

(defun elpreload--excluded-path-p (path &optional extra-regexps)
  "Return non-nil if PATH matches default or EXTRA-REGEXPS exclusions."
  (when (stringp path)
    (let* ((norm (elpreload--normalize-path path))
           (custom-raw (or extra-regexps elpreload-exclude-regexp-list))
           (custom (if (> (length custom-raw) elpreload-max-exclude-entries)
                       (progn
                         (elpreload--log "Truncating exclude regexps to %d entries"
                                        elpreload-max-exclude-entries)
                         (seq-take custom-raw elpreload-max-exclude-entries))
                     custom-raw))
           (all-regexps (append elpreload-default-exclude-regexps custom))
           ;; `elpreload--normalize-path' already downcases on Windows;
           ;; elsewhere `Init.el' is not `init.el'.
           (case-fold-search nil)
           (matched nil))
      (dolist (rx all-regexps matched)
        (when (and (not matched) (stringp rx))
          (condition-case err
              (when (string-match-p rx norm)
                (setq matched t))
            (invalid-regexp
             (elpreload--log "Ignoring invalid exclude regexp %S: %S" rx err))))))))

(defun elpreload--short-circuit-key (file _nosuffix must-suffix &optional windows-p)
  "Return normalized lookup key if direct `load' of FILE may short-circuit.
Only explicit absolute or `~/' paths are eligible so relative library names
never collide across `load-path' directories."
  (let ((is-win (if (null windows-p)
                    (eq system-type 'windows-nt)
                  (not (eq windows-p 'posix)))))
    (when (and (stringp file)
               (not (string-empty-p file))
               (or (file-name-absolute-p file)
                   (string-prefix-p "~/" file)
                   (and is-win
                        (string-match-p "\\`[a-zA-Z]:[/\\\\]" file))))
      (let* ((norm (elpreload--normalize-path file windows-p))
             (has-el-suffix (string-match-p "\\.elc?\\(?:\\.gz\\)?\\'" norm)))
        ;; Respect must-suffix when caller passes a path without a Lisp suffix.
        (unless (and must-suffix (not has-el-suffix))
          norm)))))

(defun elpreload--current-context ()
  "Return current execution context tag as `(SYSTEM-TYPE MODE)'.
MODE is `gui' when `window-system' is non-nil, otherwise `tty'."
  (list system-type (if window-system 'gui 'tty)))

(defun elpreload--resolve-config-files (&optional config-files ued init-file cust-file)
  "Return deduplicated list of config file paths monitored for auto-retrace.
CONFIG-FILES overrides auto-detection when non-nil (capped at
`elpreload-max-config-files').  UED, INIT-FILE, and CUST-FILE default to
`user-emacs-directory', `user-init-file', and `custom-file'."
  (let* ((dir (file-name-as-directory
               (expand-file-name (or ued user-emacs-directory))))
         (explicit (or config-files elpreload-config-files))
         (raw (if explicit
                  (if (> (length explicit) elpreload-max-config-files)
                      (seq-take explicit elpreload-max-config-files)
                    explicit)
                (let ((uif (or init-file (and (stringp user-init-file) user-init-file)))
                      (cf (or cust-file (and (boundp 'custom-file)
                                             (stringp custom-file)
                                             custom-file))))
                  (delq nil
                        (list (expand-file-name "early-init.el" dir)
                              (if (and (stringp uif) (not (string-empty-p uif)))
                                  uif
                                (expand-file-name "init.el" dir))
                              cf
                              (expand-file-name "per-init.el" dir)
                              (expand-file-name "per-init-after.el" dir))))))
         (seen (make-hash-table :test #'equal))
         (result nil))
    (dolist (p raw)
      (when (and (stringp p) (not (string-empty-p p)))
        (let* ((exp (expand-file-name p))
               (norm (elpreload--normalize-path exp)))
          (unless (gethash norm seen)
            (puthash norm t seen)
            (push exp result)))))
    (nreverse result)))

(defun elpreload--stat-entry (path)
  "Return stat plist (:path PATH :exists BOOL :mtime FLOAT :size INT) for PATH.
Follows symlinks via `file-truename' so edits to symlink targets are detected
and dangling symlinks are reported as non-existent."
  (let* ((exists (and (stringp path) (file-exists-p path)))
         (target (and exists (or (ignore-errors (file-truename path)) path)))
         (attrs (and target (ignore-errors (file-attributes target)))))
    (list :path path
          :exists (not (null attrs))
          :mtime (and attrs (float-time (file-attribute-modification-time attrs)))
          :size (and attrs (file-attribute-size attrs)))))

(defun elpreload--capture-config-stats (&optional paths)
  "Capture current stat metadata for PATHS (defaults to tracked config files)."
  (mapcar #'elpreload--stat-entry (or paths (elpreload--resolve-config-files))))

(defun elpreload--config-stats-changed-p (recorded-stats &optional stat-fn)
  "Return non-nil if any entry in RECORDED-STATS differs from current disk state.
STAT-FN defaults to `elpreload--stat-entry'.  Returns nil when RECORDED-STATS
is empty or not a list."
  (when (and (listp recorded-stats) (not (null recorded-stats)))
    (let ((fn (or stat-fn #'elpreload--stat-entry))
          (changed nil))
      (dolist (entry recorded-stats changed)
        (when (and (not changed) (listp entry) (stringp (plist-get entry :path)))
          (let ((cur (funcall fn (plist-get entry :path))))
            (when (or (not (equal (plist-get entry :mtime) (plist-get cur :mtime)))
                      (not (equal (plist-get entry :size) (plist-get cur :size))))
              (setq changed t))))))))

;;;; Artifact path accessors & safe S-expression I/O

(defun elpreload--path (name)
  "Return absolute path for artifact NAME inside `elpreload-directory'."
  (expand-file-name name (file-name-as-directory
                          (expand-file-name elpreload-directory))))

(defun elpreload--cache-dir ()
  "Return Emacs-version-scoped cache directory path."
  (file-name-as-directory
   (expand-file-name emacs-version (elpreload--path "cache"))))

(defun elpreload--read-sexp-file (file)
  "Safely read a single S-expression from FILE without evaluation.
Rejects symlinks and files over 10 MiB.  Return nil if absent or malformed."
  (when (and (stringp file)
             (file-readable-p file)
             (not (file-symlink-p file)))
    (let ((attrs (ignore-errors (file-attributes file))))
      (when (and attrs (<= (or (file-attribute-size attrs) 0) (* 10 1024 1024)))
        (condition-case err
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8-emacs))
                (insert-file-contents file))
              (goto-char (point-min))
              (unless (eobp)
                (let ((read-circle nil))
                  (read (current-buffer)))))
          (error
           (elpreload--log "Failed reading S-expression file %s: %S" file err)
           nil))))))

(defun elpreload--rename-with-retry (src dst)
  "Atomically rename SRC to DST, retrying briefly on Windows file lock errors."
  (let ((attempts 0)
        (done nil)
        (last-err nil))
    (while (and (not done) (<= attempts elpreload-rename-retry-count))
      (condition-case err
          (progn
            (rename-file src dst t)
            (setq done t))
        (file-error
         (setq last-err err
               attempts (1+ attempts))
         (when (<= attempts elpreload-rename-retry-count)
           (sleep-for elpreload-rename-retry-interval)))))
    (unless done
      (ignore-errors (when (file-exists-p src) (delete-file src)))
      (signal (car last-err) (cdr last-err)))))

(defun elpreload--write-sexp-atomic (file data)
  "Write DATA as an S-expression to FILE via exclusive temp file and atomic rename."
  (let* ((file (expand-file-name file))
         (dir (file-name-directory file))
         (tmp (format "%s.tmp.%d.%d" file (emacs-pid) (random 100000000))))
    (when dir (make-directory dir t))
    (unwind-protect
        (progn
          (with-temp-buffer
            (let ((print-length nil)
                  (print-level nil)
                  (print-circle nil)
                  (coding-system-for-write 'utf-8-emacs-unix))
              (prin1 data (current-buffer))
              (insert "\n")
              (write-region (point-min) (point-max) tmp nil 'silent nil 'excl)))
          (elpreload--rename-with-retry tmp file))
      (when (file-exists-p tmp)
        (ignore-errors (delete-file tmp))))))

(defun elpreload--read-state ()
  "Read persisted `state.eld' plist, or nil if absent/invalid."
  (let ((data (elpreload--read-sexp-file (elpreload--path "state.eld"))))
    (when (and (listp data)
               (eql (plist-get data :format-version) elpreload-format-version)
               (memq (plist-get data :state) elpreload-valid-states))
      data)))

(defun elpreload--write-state (state &optional extra-plist)
  "Persist STATE and optional EXTRA-PLIST into `state.eld'."
  (setq elpreload--state state)
  (when (elpreload--safe-directory-p elpreload-directory)
    (let* ((existing (unless (and (plist-member extra-plist :config-stats)
                                  (plist-member extra-plist :auto-rebuild-attempts)
                                  (plist-member extra-plist :manifest-hash))
                       (elpreload--read-state)))
           (config-stats (if (plist-member extra-plist :config-stats)
                             (plist-get extra-plist :config-stats)
                           (plist-get existing :config-stats)))
           (attempts (if (plist-member extra-plist :auto-rebuild-attempts)
                         (plist-get extra-plist :auto-rebuild-attempts)
                       (or (plist-get existing :auto-rebuild-attempts) 0)))
           (payload (list :format-version elpreload-format-version
                          :state state
                          :updated-at (float-time)
                          :manifest-hash (or (plist-get extra-plist :manifest-hash)
                                             ;; A build in this session may
                                             ;; have written a newer hash.
                                             (plist-get existing :manifest-hash)
                                             elpreload--bundle-manifest-hash)
                          :config-stats config-stats
                          :auto-rebuild-attempts attempts
                          :last-error (plist-get extra-plist :last-error))))
      (condition-case err
          (elpreload--write-sexp-atomic (elpreload--path "state.eld") payload)
        (error
         (elpreload--log "Could not persist state.eld: %S" err))))))

;;;; Compiled runtime helpers invoked by `preload.elc' (lazy-thunk registry)

(defun elpreload--init-registry (mhash mod-count)
  "Initialize in-memory lazy-thunk dispatch tables for MOD-COUNT modules."
  (let ((n (max 16 mod-count)))
    (setq elpreload--bundle-manifest-hash mhash
          elpreload--bundle-file-count mod-count
          elpreload--loaded-files (make-hash-table :test #'equal :size (* 3 n))
          elpreload--feature-thunks (make-hash-table :test #'eq :size (* 2 n))
          elpreload--path-thunks (make-hash-table :test #'equal :size (* 3 n))
          elpreload--sans-thunks (make-hash-table :test #'equal :size (* 2 n))
          elpreload--basename-thunks (make-hash-table :test #'equal :size (* 2 n))
          elpreload--handler-regexp nil
          elpreload--reg-current nil
          elpreload--in-progress nil)))

(defun elpreload--reg
    (loaded true-loaded exact-keys sans-keys basename feats lex forms &optional empty-p)
  "Register a bundled module thunk for lazy execution at load/require time.
LOADED is `load-file-name'; TRUE-LOADED is `load-true-file-name'.
EXACT-KEYS and SANS-KEYS are normalized path lookup keys; BASENAME is an
unambiguous library stem (or nil).  FEATS is the list of features provided
by this module; LEX is its lexical-binding flag; FORMS is its list of
already byte-compiled top-level forms (or nil when filled via `elpreload--rf',
unless EMPTY-P is non-nil to indicate a module with zero top-level forms)."
  (let ((rec (vector loaded true-loaded lex forms nil)))
    (setq elpreload--reg-current (when (and (null forms) (not empty-p)) rec))
    (when (hash-table-p elpreload--loaded-files)
      (dolist (k exact-keys)
        (puthash k t elpreload--loaded-files)))
    (when (hash-table-p elpreload--path-thunks)
      (dolist (k exact-keys)
        (unless (gethash k elpreload--path-thunks)
          (puthash k rec elpreload--path-thunks))))
    (when (hash-table-p elpreload--sans-thunks)
      (dolist (k sans-keys)
        (unless (gethash k elpreload--sans-thunks)
          (puthash k rec elpreload--sans-thunks))))
    (when (and (stringp basename)
               (hash-table-p elpreload--basename-thunks)
               (not (gethash basename elpreload--basename-thunks)))
      (puthash basename rec elpreload--basename-thunks))
    (when (hash-table-p elpreload--feature-thunks)
      (dolist (feat feats)
        (when (and (symbolp feat)
                   (not (gethash feat elpreload--feature-thunks)))
          (puthash feat rec elpreload--feature-thunks))))
    rec))

(defun elpreload--rf (form)
  "Append one top-level FORM to the current `#1=' split thunk record."
  (when elpreload--reg-current
    (aset elpreload--reg-current 3 (cons form (aref elpreload--reg-current 3)))))

(defun elpreload--rf-done ()
  "Finalize top-level form order for the current `#1=' split thunk record."
  (when elpreload--reg-current
    (aset elpreload--reg-current 3 (nreverse (aref elpreload--reg-current 3)))
    (setq elpreload--reg-current nil)))

(defun elpreload--exec-thunk (rec)
  "Execute lazy module thunk REC in memory with exact Emacs `load' semantics.
Binds `load-file-name', `load-true-file-name', `load-in-progress', and
`current-load-list', evaluates compiled forms at the exact call site,
updates `load-history', and runs `do-after-load-evaluation'."
  (let* ((loaded (aref rec 0))
         (true-loaded (aref rec 1))
         (lex (aref rec 2))
         (forms (aref rec 3))
         (depth 0)
         (limit (if (and (boundp 'recursive-load-depth-limit)
                         (integerp recursive-load-depth-limit)
                         (> recursive-load-depth-limit 0))
                    (min elpreload-max-recursive-thunk-depth
                         recursive-load-depth-limit)
                  elpreload-max-recursive-thunk-depth)))
    (dolist (p elpreload--in-progress)
      (when (equal p loaded)
        (setq depth (1+ depth))))
    (when (< depth limit)
      (let ((elpreload--in-progress (cons loaded elpreload--in-progress))
            (hist nil))
        (let ((load-file-name loaded)
              (load-true-file-name true-loaded)
              (load-in-progress t)
              (current-load-list (list loaded)))
          (dolist (form forms)
            (eval form lex))
          (setq hist (nreverse current-load-list)))
        (push hist load-history)
        (aset rec 4 t)
        (setq elpreload--short-circuit-count (1+ elpreload--short-circuit-count))
        (let ((elpreload--current-mem-load loaded))
          (condition-case err
              (do-after-load-evaluation loaded)
            (error
             (elpreload--log "after-load hook error in %s: %S" loaded err))))
        t))))

(defun elpreload--lookup-thunk (file &optional nosuffix must-suffix)
  "Look up a registered lazy thunk record for `load' argument FILE.
Respects NOSUFFIX and MUST-SUFFIX semantics."
  (when (and (stringp file) (not (string-empty-p file)))
    (let ((abs-key (elpreload--short-circuit-key file nosuffix must-suffix)))
      (or
       ;; 1. Explicit absolute or ~/ path: exact match.
       (and abs-key
            (hash-table-p elpreload--path-thunks)
            (gethash abs-key elpreload--path-thunks))
       ;; 2. Explicit absolute or ~/ path when suffix search is allowed.
       (and abs-key
            (not nosuffix)
            (hash-table-p elpreload--sans-thunks)
            (let ((stripped (elpreload--strip-elisp-suffix abs-key)))
              (and stripped (gethash stripped elpreload--sans-thunks))))
       ;; 3. Bare library name (no directory separator): unambiguous basename match.
       (and (null abs-key)
            (not (string-match-p "[/\\\\]" file))
            (hash-table-p elpreload--basename-thunks)
            (let* ((raw (if (eq system-type 'windows-nt) (downcase file) file))
                   (has-suf (string-match-p "\\.elc?\\(?:\\.gz\\)?\\'" raw)))
              (unless (and nosuffix (not has-suf))
                (let ((base (elpreload--strip-elisp-suffix raw)))
                  (and base (gethash base elpreload--basename-thunks))))))))))

;;;; Startup-only lazy dispatch (`require', `load', and C `autoload' handler)

(defun elpreload--call-without-native-comp-loading (fn)
  "Call FN, which advises or unadvises primitives, without loading `comp'.
Emacs 30 and later install native-comp trampolines for advised primitives
only while `native-comp-enable-subr-trampolines' is non-nil, so binding it
to nil suffices there.  Emacs 29 `advice--add-function' instead runs
\(require \\='comp) whenever the `native-compile' feature is present, so
that feature is hidden while FN runs.  Either way, native-compiled callers
bypass the advice; the `.elc' file name handler still serves their loads."
  ;; `features' is not special by default (`make-var-non-special'), so
  ;; declare it locally to make the `let' below a dynamic binding.
  (with-suppressed-warnings ((lexical features))
    (defvar features))
  (let ((native-comp-enable-subr-trampolines nil))
    (if (and (< emacs-major-version 30) (featurep 'native-compile))
        (let ((features (remq 'native-compile features)))
          (funcall fn))
      (funcall fn))))

(defun elpreload--clear-thunk-tables ()
  "Release startup-only lazy thunk tables and form lists to free memory.
Keeps `elpreload--loaded-files' only when `elpreload-watch-after-save' is set."
  (setq elpreload--feature-thunks nil
        elpreload--path-thunks nil
        elpreload--sans-thunks nil
        elpreload--basename-thunks nil
        elpreload--handler-regexp nil
        elpreload--reg-current nil
        elpreload--in-progress nil)
  (unless elpreload-watch-after-save
    (setq elpreload--loaded-files nil)))

(defun elpreload--mark-after-init-start ()
  "Record entry into `after-init-hook' so lazy dispatch stays active."
  (setq elpreload--in-after-init-hook t))

(defun elpreload--mark-after-init-end ()
  "Record exit from `after-init-hook' so safety guard activates immediately."
  (setq elpreload--in-after-init-hook nil))

(defun elpreload--dispatch-expired-p ()
  "Return non-nil once startup (`init.el' + `after-init-hook') has finished."
  (and after-init-time (not elpreload--in-after-init-hook)))

(defun elpreload--remove-short-circuit ()
  "Deactivate startup-only lazy dispatch (`require', `load', `autoload' handler)."
  (setq elpreload--in-after-init-hook nil)
  (remove-hook 'after-init-hook #'elpreload--mark-after-init-start)
  (remove-hook 'after-init-hook #'elpreload--mark-after-init-end)
  (when elpreload--short-circuit-active
    (elpreload--call-without-native-comp-loading
     (lambda ()
       (advice-remove 'require #'elpreload--require-short-circuit-advice)
       (advice-remove 'load #'elpreload--load-short-circuit-advice)))
    (when elpreload--handler-entry
      (setq file-name-handler-alist
            (delq elpreload--handler-entry file-name-handler-alist)
            elpreload--handler-entry nil))
    (elpreload--clear-thunk-tables)
    (setq elpreload--short-circuit-active nil)))

(defun elpreload--require-short-circuit-advice
    (orig feature &optional filename noerror)
  "Serve bundled `require' calls in memory at their exact startup call site.
Self-disables immediately once startup (`init.el' + `after-init-hook') ends."
  (if (elpreload--dispatch-expired-p)
      (progn
        (elpreload--remove-short-circuit)
        (funcall orig feature filename noerror))
    (if (featurep feature)
        (progn
          (when (and load-in-progress current-load-list)
            (push (cons 'require feature) current-load-list))
          feature)
      (let ((rec (if filename
                     (elpreload--lookup-thunk filename nil nil)
                   (and (hash-table-p elpreload--feature-thunks)
                        (gethash feature elpreload--feature-thunks)))))
        (cond
         ((not (and rec (elpreload--exec-thunk rec)))
          (funcall orig feature filename noerror))
         ((featurep feature)
          (when (and load-in-progress current-load-list)
            (push (cons 'require feature) current-load-list))
          feature)
         ;; Same error as `require' after a load that did not provide the
         ;; feature; falling back to ORIG would evaluate the file twice.
         (t
          (error "Loading file %s failed to provide feature `%s'"
                 (aref rec 0) feature)))))))

(defun elpreload--load-short-circuit-advice
    (orig file &optional noerror nomessage nosuffix must-suffix)
  "Serve bundled `load' calls in memory at their exact startup call site.
Self-disables immediately once startup (`init.el' + `after-init-hook') ends."
  (if (elpreload--dispatch-expired-p)
      (progn
        (elpreload--remove-short-circuit)
        (funcall orig file noerror nomessage nosuffix must-suffix))
    (let ((rec (elpreload--lookup-thunk file nosuffix must-suffix)))
      (if (and rec (elpreload--exec-thunk rec))
          t
        (funcall orig file noerror nomessage nosuffix must-suffix)))))

(defun elpreload--autoload-file-handler (op &rest args)
  "Intercept C-level `autoload' -> `Fload' for bundled `.elc' paths during startup.
Active only between `elpreload-boot' and `emacs-startup-hook' on `.elc' paths,
leaving `.el' source file operations untouched."
  (if (elpreload--dispatch-expired-p)
      (progn
        (elpreload--remove-short-circuit)
        (apply op args))
    (let ((pass (lambda ()
                  ;; Remove our handler entry from `file-name-handler-alist'
                  ;; in addition to `inhibit-file-name-handlers' so compound
                  ;; operations like `load' (whose C `openp' invokes
                  ;; `file-readable-p') never get a virtual fd=-1 -> EINVAL.
                  (let ((file-name-handler-alist
                         (remq elpreload--handler-entry file-name-handler-alist))
                        (inhibit-file-name-handlers
                         (cons #'elpreload--autoload-file-handler
                               inhibit-file-name-handlers))
                        (inhibit-file-name-operation op))
                    (apply op args)))))
      (cond
       ((memq op '(file-readable-p file-exists-p))
        (let* ((f (car args))
               (sans (and (stringp f)
                          (elpreload--strip-elisp-suffix
                           (elpreload--normalize-path f)))))
          (if (and sans (hash-table-p elpreload--sans-thunks)
                   (gethash sans elpreload--sans-thunks))
              t
            (funcall pass))))
       ((eq op 'file-directory-p) nil)
       ((eq op 'file-newer-than-file-p)
        (let* ((f1 (car args))
               (f2 (cadr args))
               (s1 (and (stringp f1)
                        (elpreload--strip-elisp-suffix (elpreload--normalize-path f1))))
               (s2 (and (stringp f2)
                        (elpreload--strip-elisp-suffix (elpreload--normalize-path f2)))))
          (if (and s1 s2 (string= s1 s2)
                   (hash-table-p elpreload--sans-thunks)
                   (gethash s2 elpreload--sans-thunks))
              ;; Report .el as NOT newer than our verified bundled .elc so
              ;; `load-prefer-newer' selects the in-memory thunk cleanly.
              (string-suffix-p ".elc" (downcase f1))
            (funcall pass))))
       ((eq op 'load)
        (let* ((f (car args))
               (sans (and (stringp f)
                          (elpreload--strip-elisp-suffix
                           (elpreload--normalize-path f))))
               (rec (and sans (hash-table-p elpreload--sans-thunks)
                         (gethash sans elpreload--sans-thunks))))
          (if (and rec (elpreload--exec-thunk rec))
              t
            (funcall pass))))
       (t (funcall pass))))))

(defun elpreload--install-short-circuit ()
  "Install startup-only lazy dispatch (`require', `load', `autoload').
Safely cleans up any previous handler entry if invoked more than once."
  (when elpreload--handler-entry
    (setq file-name-handler-alist
          (delq elpreload--handler-entry file-name-handler-alist)
          elpreload--handler-entry nil))
  (when (and (hash-table-p elpreload--path-thunks)
             (> (hash-table-count elpreload--path-thunks) 0)
             (not after-init-time))
    (setq elpreload--short-circuit-active t)
    ;; Avoid loading the native compiler and compiling `.eln' trampolines
    ;; for temporary startup-only advices.  Depth -50 runs ahead of
    ;; `auto-compile' (0) while remaining inside external profilers (-100).
    (elpreload--call-without-native-comp-loading
     (lambda ()
       (advice-add 'require :around #'elpreload--require-short-circuit-advice
                   '((depth . -50)))
       (advice-add 'load :around #'elpreload--load-short-circuit-advice
                   '((depth . -50)))))
    (when (and (stringp elpreload--handler-regexp)
               (not (string-empty-p elpreload--handler-regexp)))
      (setq elpreload--handler-entry
            (cons elpreload--handler-regexp #'elpreload--autoload-file-handler))
      (push elpreload--handler-entry file-name-handler-alist))
    (add-hook 'after-init-hook #'elpreload--mark-after-init-start -100)
    (add-hook 'after-init-hook #'elpreload--mark-after-init-end 100)
    (add-hook 'emacs-startup-hook #'elpreload--remove-short-circuit
              elpreload-startup-cleanup-hook-depth)))

;;;; Package manager integration (lazy registration)

(defun elpreload--on-package-mutation-around (orig &rest args)
  "Schedule retrace on next boot when ORIG mutates `package-alist'.
Using `retrace' instead of `stale' avoids rebuilding against deleted old
versioned ELPA directory paths after `package-upgrade'."
  (let ((before (and (boundp 'package-alist) (copy-alist package-alist))))
    (prog1 (apply orig args)
      (when (and (boundp 'package-alist)
                 (not (equal before package-alist)))
        (elpreload--log "Package mutation detected; scheduling retrace on next startup")
        (elpreload--write-state 'retrace)))))

(defun elpreload--on-el-get-mutation (&rest _args)
  "Schedule retrace on next boot after a successful `el-get' operation."
  (elpreload--log "el-get mutation detected; scheduling retrace on next startup")
  (elpreload--write-state 'retrace))

(defun elpreload--attach-package-advice ()
  "Attach `retrace' advice to `package.el' mutation commands."
  (dolist (fn '(package-install package-upgrade package-delete
                                package-vc-install))
    (when (fboundp fn)
      (advice-add fn :around #'elpreload--on-package-mutation-around))))

(defun elpreload--attach-el-get-advice ()
  "Attach `retrace' advice to `el-get' mutation commands."
  (dolist (fn '(el-get-install el-get-update el-get-remove))
    (when (fboundp fn)
      (advice-add fn :after #'elpreload--on-el-get-mutation))))

(defun elpreload--install-package-hooks ()
  "Lazily attach retrace-marking advice to `package.el' and `el-get'."
  (when (and elpreload-hook-package-managers
             (not elpreload--package-hooks-installed))
    (setq elpreload--package-hooks-installed t)
    (eval-after-load 'package #'elpreload--attach-package-advice)
    (eval-after-load 'el-get #'elpreload--attach-el-get-advice)))

(defun elpreload--on-after-save ()
  "Mark bundle stale when saving a file included in the active `preload.elc'."
  (when (and elpreload-watch-after-save
             (stringp buffer-file-name)
             (hash-table-p elpreload--loaded-files))
    (let* ((norm (elpreload--normalize-path buffer-file-name))
           (true-p (ignore-errors (file-truename buffer-file-name)))
           (true-norm (and true-p (elpreload--normalize-path true-p))))
      (when (or (and norm (gethash norm elpreload--loaded-files))
                (and true-norm (gethash true-norm elpreload--loaded-files)))
        (elpreload-build--mark-stale "after-save")))))

(defun elpreload--install-after-save-hook ()
  "Attach `after-save-hook' watcher when `elpreload-watch-after-save' is non-nil."
  (when (and elpreload-watch-after-save
             (not elpreload--after-save-hook-installed))
    (setq elpreload--after-save-hook-installed t)
    (add-hook 'after-save-hook #'elpreload--on-after-save)))

;;;; Startup trace recording
;; Kept here rather than in `elpreload-build.el' so that starting a trace
;; does not load `bytecomp', `cl-lib', or `regexp-opt' before user code:
;; those must be recorded like any other startup load.

(defun elpreload--trace-recorder (abs-file)
  "Record ABS-FILE loaded during startup tracing."
  (when (and elpreload--tracing (stringp abs-file))
    (push abs-file elpreload--trace-paths)))

(defun elpreload--stop-recording ()
  "Stop recording loads at the end of `after-init-hook'.
Lazy dispatch also ends there, so later loads would never be served from
the bundle; `manifest.eld' is still written from `emacs-startup-hook'."
  (remove-hook 'after-load-functions #'elpreload--trace-recorder))

(defun elpreload--start-trace ()
  "Start recording startup loads until the end of `after-init-hook'.
The same window is served from memory on the next startup.  The manifest
is written and the build started from `emacs-startup-hook'."
  (unless elpreload--tracing
    (setq elpreload--trace-paths nil
          elpreload--tracing t)
    (add-hook 'after-load-functions #'elpreload--trace-recorder)
    (add-hook 'after-init-hook #'elpreload--stop-recording 100)
    (add-hook 'emacs-startup-hook #'elpreload-build--finish-trace
              elpreload-startup-cleanup-hook-depth)))

(defun elpreload--watch-paths-stale-p (bundle-file)
  "Return non-nil if any path in `elpreload-watch-paths' is newer than BUNDLE-FILE.
Only the first `elpreload-max-watch-paths' entries are checked."
  (let ((bmtime (plist-get (elpreload--stat-entry bundle-file) :mtime))
        (paths (seq-take elpreload-watch-paths elpreload-max-watch-paths))
        (stale nil))
    (when bmtime
      (dolist (p paths)
        (when (and (not stale) (stringp p))
          (let ((mtime (plist-get (elpreload--stat-entry (expand-file-name p))
                                  :mtime)))
            (when (and mtime (> mtime bmtime))
              (setq stale t))))))
    stale))

;;;; Quarantine and boot entry point

(defun elpreload--quarantine-broken-bundle (bundle-file err)
  "Move failing BUNDLE-FILE to `.broken', clear short-circuit table, record state."
  (let ((broken-file (concat bundle-file ".broken")))
    (setq elpreload--loaded-files nil
          elpreload--bundle-manifest-hash nil
          elpreload--bundle-file-count 0)
    (elpreload--clear-thunk-tables)
    (elpreload--remove-short-circuit)
    (when (file-exists-p bundle-file)
      (condition-case ren-err
          (elpreload--rename-with-retry bundle-file broken-file)
        (error
         (elpreload--log "Failed to quarantine broken bundle: %S" ren-err))))
    (elpreload--write-state 'broken (list :last-error (format "%S" err)))
    (elpreload--log "Quarantined broken bundle after error: %S" err)
    (display-warning
     'elpreload
     "Bundle load failed; falling back to normal startup (see *elpreload-log*)."
     :warning)))

;;;###autoload
(defun elpreload-boot ()
  "Initialize `elpreload' during `init.el' startup.
Loads `preload.elc' if valid; otherwise traces startup loads for building.
Returns non-nil if `preload.elc' was loaded successfully, nil otherwise.
Does nothing once startup has finished (`after-init-time' is set), for
example when `init.el' is reloaded: lazy dispatch cannot be installed
then, and a trace started then would never be completed."
  (if after-init-time
      (progn
        (elpreload--log "elpreload-boot ignored: startup has already finished")
        nil)
    (elpreload--boot)))

(defun elpreload--boot ()
  "Run the startup initialization of `elpreload-boot'."
  (let ((env-dir (getenv "ELPRELOAD_DIR")))
    (when (and (stringp env-dir) (not (string-empty-p env-dir)))
      (setq elpreload-directory env-dir)))
  (when (equal (getenv "ELPRELOAD_EVAL_BUILD") "1")
    (setq elpreload-auto-build-on-trace nil
          elpreload-auto-rebuild-on-stale nil))
  (setq elpreload--booted t
        elpreload--short-circuit-count 0
        elpreload--load-time nil)
  (when (equal (getenv "ELPRELOAD_DIAG_PROFILE") "1")
    (elpreload-diag-enable-startup-profiler))
  (elpreload--install-package-hooks)
  (cond
   ((elpreload--bypass-p)
    (elpreload--log "Bypassed via environment or predicate")
    nil)
   ((not (elpreload--safe-directory-p elpreload-directory))
    (elpreload--log "Refusing unsafe elpreload-directory: %S" elpreload-directory)
    (display-warning
     'elpreload
     "elpreload-directory failed safety validation; falling back to normal startup."
     :warning)
    nil)
   (t
    (let* ((bundle-file (elpreload--path "preload.elc"))
           (persisted (elpreload--read-state))
           (pstate (plist-get persisted :state))
           (mode (elpreload--validated-freshness-mode)))
      (cond
       ;; Missing, symlinked, previously quarantined, or scheduled for retrace.
       ((or (not (file-exists-p bundle-file))
            (file-symlink-p bundle-file)
            (eq pstate 'broken)
            (eq pstate 'retrace))
        (when (eq pstate 'retrace)
          (elpreload--log "Retrace scheduled; performing normal startup with trace"))
        (setq elpreload--state 'missing)
        (elpreload--start-trace)
        nil)
       ;; Tracked config files (init.el, custom-file, etc.) changed since build.
       ((and elpreload-auto-retrace-on-config-change
             (elpreload--config-stats-changed-p (plist-get persisted :config-stats)))
        (elpreload--log "Config file change detected; retracing during normal startup")
        (setq elpreload--state 'missing)
        (elpreload--start-trace)
        nil)
       ;; watch-dirs mode detected a newer representative path.
       ((and (eq mode 'watch-dirs)
             (elpreload--watch-paths-stale-p bundle-file))
        (elpreload--write-state 'stale)
        (elpreload--start-trace)
        nil)
       ;; Attempt fast boot from single preload.elc.
       (t
        (let ((t0 (float-time))
              (saved-lfn load-file-name)
              (saved-ltfn load-true-file-name)
              (saved-cll current-load-list)
              (gc-cons-threshold (max gc-cons-threshold (* 64 1024 1024)))
              (elpreload--loading-bundle t)
              (ok nil))
          (condition-case err
              (unwind-protect
                  (progn
                    ;; Do not mutate `file-name-handler-alist' here so modules
                    ;; reading compressed resources during load continue to work.
                    (load bundle-file nil t t)
                    (setq ok t))
                (setq load-file-name saved-lfn
                      load-true-file-name saved-ltfn
                      current-load-list saved-cll))
            (elpreload-context-mismatch-error
             ;; Non-destructive fallback: keep preload.elc and state intact.
             (setq elpreload--loaded-files nil
                   elpreload--bundle-manifest-hash nil
                   elpreload--bundle-file-count 0)
             (elpreload--clear-thunk-tables)
             (elpreload--log "Context mismatch (%S); falling back to normal startup" err))
            (error
             ;; Do NOT start tracing after partial load (already-provided
             ;; features would be missing from the new manifest).
             (elpreload--quarantine-broken-bundle bundle-file err)))
          (when ok
            (setq elpreload--load-time (- (float-time) t0))
            (setq elpreload--state (if (eq pstate 'stale) 'stale 'valid))
            (elpreload--install-short-circuit)
            (elpreload--install-after-save-hook)
            ;; Defer to the first idle moment so that `elpreload-build' is
            ;; not loaded during startup.
            (when (eq mode 'idle-strict)
              (setq elpreload--idle-timer
                    (run-with-idle-timer
                     0 nil #'elpreload-build--schedule-idle-check)))
            (when (and (eq pstate 'stale) elpreload-auto-rebuild-on-stale)
              (setq elpreload--debounce-timer
                    (run-with-idle-timer
                     0 nil #'elpreload-build--schedule-debounced-rebuild)))
            t))))))))

;;;###autoload
(defun elpreload-rebuild-on-next-boot ()
  "Schedule full retrace and rebuild of `preload.elc' on the next Emacs startup.
Keeps the existing `preload.elc' intact until the replacement build succeeds."
  (interactive)
  (elpreload--assert-safe-directory)
  (elpreload--write-state 'retrace)
  (elpreload--log "Scheduled retrace and rebuild on next startup")
  (message "elpreload: scheduled rebuild on next startup (state=retrace)")
  t)

;;;###autoload
(defun elpreload-status ()
  "Display current `elpreload' status summary in the echo area."
  (interactive)
  (let* ((bundle-file (elpreload--path "preload.elc"))
         (exists (file-exists-p bundle-file))
         (msg (format "elpreload: state=%s modules=%d load=%s short-circuit=%d skipped=%d file=%s"
                      elpreload--state
                      elpreload--bundle-file-count
                      (if elpreload--load-time
                          (format "%.3fs" elpreload--load-time)
                        "n/a")
                      elpreload--short-circuit-count
                      elpreload--skipped-count
                      (if exists "present" "absent"))))
    (message "%s" msg)
    msg))

(provide 'elpreload)
;;; elpreload.el ends here
