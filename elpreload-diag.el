;;; elpreload-diag.el --- Equivalence, profiling, and debug tools for elpreload -*- lexical-binding: t; -*-

;; Copyright (C) 2026 twofaults

;; Author: twofaults <twofaults@example.invalid>
;; Assisted-by: Antigravity:gemini-4-neon
;; Assisted-by: Claude:claude-opus-5-5
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: convenience, lisp, maint, tools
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

;; Diagnostic, startup profiling, runtime micro-benchmarking, and OFF-vs-ON
;; equivalence verification helpers for `elpreload'.
;;
;; Interactive commands:
;;   - `elpreload-diag-inspect-bundle': inspect `preload.elc' contents and sizes.
;;   - `elpreload-diag-capture-snapshot': capture & display current session snapshot.
;;   - `elpreload-diag-write-snapshot': capture and save snapshot to a `.eld' file.
;;   - `elpreload-diag-compare-files': diff two snapshot files (OFF vs ON).
;;   - `elpreload-diag-runtime-bench': measure runtime micro-benchmarks.
;;
;; Batch / PowerShell entry points:
;;   - `elpreload-diag-enable-startup-profiler'
;;   - `elpreload-diag-write-snapshot'
;;   - `elpreload-diag-compare-cli'

;;; Code:

(require 'elpreload)
(require 'elpreload-build)
(require 'cl-lib)
(require 'find-func)
(require 'json)
(require 'nadvice)

(defvar native-comp-enable-subr-trampolines)
(defvar elpreload-probe--disk-loads)
(defvar elpreload-probe--t-early-start)
(defvar elpreload-probe--events)
(defvar elpreload-probe--profiling)
(declare-function elpreload-probe--phases-plist "eval-probe")
(declare-function elpreload-probe-profile-summary "eval-probe")

(defconst elpreload-diag-snapshot-version 1
  "Schema version for equivalence snapshots.")

(defconst elpreload-diag-allowed-extra-features
  '(elpreload elpreload-build elpreload-diag elpreload-eval-probe elpreload-eval-harness)
  "Features expected to be present only when `elpreload' or eval probes are loaded.")

(defconst elpreload-diag-allowed-loader-infra-features
  '(jka-compr comp comp-common comp-cstr comp-run derived easy-mmode inline)
  "Emacs internal disk-loader, JIT-compiler, or macro-expander features.
When present in Baseline (from reading `.el.gz', JIT-compiling disk `.elc',
or macro-expanding uncompiled `.el' files) and absent in Bundled ON (because
`preload.elc' pre-compiled them), they remain autoloadable on demand and are
reported as non-breaking advisories rather than regressions.")

(defconst elpreload-diag-loader-infra-symbol-regexps
  '("\\`jka-compr-" "\\`comp-" "\\`derived-mode-" "\\`easy-mmode-"
    ;; `inline' (expander of `define-inline'); `define-inline' itself is
    ;; autoloaded, so it stays fbound in both sessions.
    "\\`inline-\\(?:-\\|quote\\'\\|const-p\\'\\|const-val\\'\\|error\\'\\|letevals\\'\\)")
  "Symbol name regexps belonging to `elpreload-diag-allowed-loader-infra-features'.")

(defconst elpreload-diag-monitored-hooks
  '(after-init-hook
    emacs-startup-hook
    find-file-hook
    prog-mode-hook
    text-mode-hook
    kill-emacs-hook
    after-change-major-mode-hook
    after-make-frame-functions)
  "Hooks compared between baseline (OFF) and bundled (ON) sessions.")

(defconst elpreload-diag-monitored-minor-modes
  '(delete-selection-mode
    column-number-mode
    global-auto-revert-mode
    show-paren-mode
    global-display-line-numbers-mode
    window-divider-mode
    gcmh-mode
    recentf-mode
    global-so-long-mode
    global-undo-tree-mode
    font-size-beauty-mode
    vertico-mode
    marginalia-mode
    auto-compile-on-load-mode
    auto-compile-on-save-mode)
  "Global minor mode variables compared for ON/OFF equivalence.")

(defconst elpreload-diag-monitored-variables
  '(indent-tabs-mode
    tab-width
    c-basic-offset
    default-major-mode
    initial-major-mode
    make-backup-files
    auto-save-default
    create-lockfiles
    buffer-file-coding-system
    completion-styles
    gc-cons-threshold
    custom-file
    ring-bell-function
    use-short-answers
    load-prefer-newer
    vc-handled-backends)
  "Configuration variables compared for value equivalence.")

(defconst elpreload-diag-monitored-keys
  '("C-k" "M-w" "C-v" "C-z" "C-x o" "M-o" "C-x C-b" "C-s" "C-." "C-j")
  "Global key sequences checked via `key-binding'.")

(defconst elpreload-diag-monitored-advised-functions
  '(load
    undo-auto--last-boundary-amalgamating-number
    ibuffer-update
    ibuffer-insert-filter-group
    vertico-exit)
  "Functions whose installed advice names are compared.")

(defconst elpreload-diag-obarray-ignore-var-regexps
  '("\\`elpreload-"
    ;; Timing, PID, GC & allocation statistics.
    "\\`\\(?:before\\|after\\)-init-time\\'"
    "\\`gc\\(?:s-done\\|-elapsed\\)\\'"
    "\\`\\(?:cons-cells\\|floats\\|intervals\\|string-chars\\|strings\\|symbols\\|vector-cells\\)-consed\\'"
    "\\`emacs-pid\\'"
    ;; Pure storage consumed; differs when one run loads `.eln' files.
    "\\`pure-bytes-used\\'"
    "\\`undo-tree-gc-flag\\'"
    ;; The symbol table itself: an Emacs 29 vector whose bucket order
    ;; depends on interning order.  Its symbols are compared per section.
    "\\`obarray\\'"
    ;; Dynamic loader & CLI environment state.
    "\\`current-load-list\\'"
    "\\`load-history\\'"
    "\\`load-file-name\\'"
    "\\`load-true-file-name\\'"
    "\\`load-in-progress\\'"
    "\\`early-init-file\\'"
    "\\`command-line-args\\(?:-left\\)?\\'"
    "\\`process-environment\\'"
    "\\`initial-environment\\'"
    "\\`auto-save-list-file-name\\'"
    ;; Session timers, ephemeral undo boundary & input state.
    "\\`timer-\\(?:list\\|idle-list\\)\\'"
    "\\`recentf-auto-save-timer\\'"
    "\\`gcmh-idle-timer\\'"
    "\\`undo-auto--undoably-changed-buffers\\'"
    "\\`undo-auto--this-command-amalgamating\\'"
    "\\`undo-auto-current-boundary-timer\\'"
    "\\`\\(?:last\\|this\\)-\\(?:command\\|input\\|event\\|nonmenu\\)"
    ;; Lazy caches, macro-expansion counters & load-order-only internal alists.
    "\\`gensym-counter\\'"
    "\\`pcase--memoize\\'"
    ;; `cl-labels' / `cl-flet' expansion cache, set only when uncompiled
    ;; `.el' code is macro-expanded at load time (OFF loads raw `.el' files).
    "\\`cl--labels-convert-cache\\'"
    "\\`cl--generic-combined-method-memoization\\'"
    "\\`redisplay--mode-lines-cause\\'"
    "\\`char-code-property-alist\\'"
    "\\`custom-current-group-alist\\'"
    "\\`easy-menu-item-count\\'"
    ;; Compiler / diagnostic / disk-loader infrastructure internal states.
    "\\`comp-"
    "\\`cl-struct-comp-"
    "\\`native-comp-"
    "\\`native-compile-"
    "\\`no-native-compile\\'"
    "\\`jka-compr-"
    "\\`easy-mmode--"
    "\\`byte-compile-"
    "\\`json-"
    ;; Separately compared in dedicated sections (set/digest/order-aware).
    "\\`features\\'"
    "\\`load-path\\'"
    "\\`global-minor-modes\\'"
    "\\`.*-hooks?\\'"
    "\\`.*-functions\\'"
    "\\`.*-map\\'")
  "Explicit whitelist of non-deterministic, internal, or separately-checked
variables excluded from full `obarray' bound-variable value comparison.")

(defconst elpreload-diag-obarray-unordered-registry-vars
  '(abbrev-table-name-list
    minor-mode-list
    minor-mode-alist
    minor-mode-map-alist)
  "Registry list variables whose element set and values must match identically,
independent of file load registration order.")

(defvar elpreload-diag--prof-events nil
  "Startup profiling events recorded during load profiling.")

(defvar elpreload-diag--prof-active nil
  "Non-nil while startup load profiler is installed.")

(defvar elpreload-diag--prof-load-count 0
  "Number of real `load' calls observed by profiler (outside bundle eval).")

(defvar elpreload-diag--prof-start-time nil
  "Timestamp when startup profiling started.")

;;;; Startup load profiler

(defun elpreload-diag--categorize-path (path)
  "Classify PATH into elpa/mylisps/el-get/stdlib/elpreload/other."
  (let ((norm (and (stringp path) (elpreload--normalize-path path))))
    (cond
     ((null norm) "unknown")
     ((string-match-p "/elpreload\\(?:/\\|\\.elc?\\'\\)" norm) "elpreload")
     ((string-match-p "/elpa/" norm) "elpa")
     ((string-match-p "/mylisps/" norm) "mylisps")
     ((string-match-p "/el-get/" norm) "el-get")
     ((and (boundp 'lisp-directory)
           (stringp lisp-directory)
           (string-prefix-p (elpreload--normalize-path lisp-directory) norm))
      "stdlib")
     (t "other"))))

(defun elpreload-diag--prof-load-advice
    (orig file &optional noerror nomessage nosuffix must-suffix)
  "Measure elapsed time of each `load' call when profiling is active."
  (let ((t0 (float-time))
        (in-bundle (bound-and-true-p elpreload--loading-bundle))
        (before-sc (and (boundp 'elpreload--short-circuit-count)
                        elpreload--short-circuit-count)))
    (unless in-bundle
      (setq elpreload-diag--prof-load-count (1+ elpreload-diag--prof-load-count)))
    (let* ((res (funcall orig file noerror nomessage nosuffix must-suffix))
           (elapsed (- (float-time) t0))
           (after-sc (and (boundp 'elpreload--short-circuit-count)
                          elpreload--short-circuit-count))
           (was-sc (and before-sc after-sc (> after-sc before-sc))))
      (when (and res (not in-bundle))
        (let* ((resolved (or (and (stringp file) (file-exists-p file) file)
                             (and (consp (car load-history))
                                  (stringp (caar load-history))
                                  (caar load-history))
                             (format "%s" file))))
          (push (list :file resolved
                      :arg (format "%s" file)
                      :category (elpreload-diag--categorize-path resolved)
                      :elapsed-ms (* elapsed 1000.0)
                      :short-circuited (not (null was-sc)))
                elpreload-diag--prof-events)))
      res)))

;;;###autoload
(defun elpreload-diag-enable-startup-profiler ()
  "Enable lightweight startup `load' profiler for timing breakdown."
  (unless elpreload-diag--prof-active
    (setq elpreload-diag--prof-active t
          elpreload-diag--prof-events nil
          elpreload-diag--prof-load-count 0
          elpreload-diag--prof-start-time (float-time))
    ;; Place profiler outermost (depth -90) so it sees both real and
    ;; short-circuited loads cleanly without spawning native-comp trampolines.
    (elpreload--call-without-native-comp-loading
     (lambda ()
       (advice-add 'load :around #'elpreload-diag--prof-load-advice
                   '((depth . -90)))))))

(defun elpreload-diag-disable-startup-profiler ()
  "Disable startup `load' profiler."
  (when elpreload-diag--prof-active
    (elpreload--call-without-native-comp-loading
     (lambda () (advice-remove 'load #'elpreload-diag--prof-load-advice)))
    (setq elpreload-diag--prof-active nil)))

(defun elpreload-diag-profile-summary (&optional top-n)
  "Return profiling summary plist with TOP-N slowest loads (default 20)."
  (let* ((n (or top-n 20))
         (events (reverse elpreload-diag--prof-events))
         (by-cat (make-hash-table :test #'equal))
         (real-events nil)
         (sc-count 0)
         (total-load-ms 0.0))
    (dolist (ev events)
      (if (plist-get ev :short-circuited)
          (setq sc-count (1+ sc-count))
        (push ev real-events)
        (let* ((cat (plist-get ev :category))
               (ms (plist-get ev :elapsed-ms))
               (cur (or (gethash cat by-cat) (cons 0 0.0))))
          (setq total-load-ms (+ total-load-ms ms))
          (puthash cat (cons (1+ (car cur)) (+ (cdr cur) ms)) by-cat))))
    (let* ((sorted (sort (copy-sequence real-events)
                         (lambda (a b)
                           (> (plist-get a :elapsed-ms)
                              (plist-get b :elapsed-ms)))))
           (top (seq-take sorted n))
           (cat-alist nil))
      (maphash (lambda (k v)
                 (push (list :category k :count (car v)
                             :elapsed-ms (/ (round (* (cdr v) 100.0)) 100.0))
                       cat-alist))
               by-cat)
      (setq cat-alist (sort cat-alist
                            (lambda (a b)
                              (> (plist-get a :elapsed-ms)
                                 (plist-get b :elapsed-ms)))))
      (list :real-load-calls (length real-events)
            :short-circuited-calls sc-count
            :total-load-ms (/ (round (* total-load-ms 100.0)) 100.0)
            :by-category cat-alist
            :top-loads (mapcar (lambda (ev)
                                 (list :file (plist-get ev :file)
                                       :category (plist-get ev :category)
                                       :elapsed-ms (/ (round (* (plist-get ev :elapsed-ms) 100.0)) 100.0)))
                               top)))))

;;;; Runtime micro-benchmarks & native-comp inspection

(defun elpreload-diag--time-fn (iterations fn)
  "Execute zero-arg FN ITERATIONS times and return elapsed milliseconds."
  (let ((t0 (float-time)))
    (dotimes (_ iterations)
      (funcall fn))
    (/ (round (* (- (float-time) t0) 100000.0)) 100.0)))

(defun elpreload-diag--count-native-and-bytecode-functions ()
  "Count bound functions by implementation kind across `obarray'."
  (let ((native 0) (bytecode 0) (interpreted 0) (autoloaded 0))
    (mapatoms
     (lambda (sym)
       (when (fboundp sym)
         (let ((fn (symbol-function sym)))
           (cond
            ((autoloadp fn) (setq autoloaded (1+ autoloaded)))
            ((and (fboundp 'subr-native-elisp-p) (subr-native-elisp-p fn))
             (setq native (1+ native)))
            ((byte-code-function-p fn) (setq bytecode (1+ bytecode)))
            ((and (consp fn) (eq (car fn) 'lambda))
             (setq interpreted (1+ interpreted))))))))
    (list :native native
          :bytecode bytecode
          :interpreted interpreted
          :autoload autoloaded)))

;;;###autoload
(defun elpreload-diag-runtime-bench (&optional scale)
  "Run deterministic runtime micro-benchmarks (SCALE defaults to 1).
Returns plist of benchmark names to elapsed milliseconds."
  (interactive)
  (let* ((s (max 1 (or scale 1)))
         (sample-list (number-sequence 1 200))
         (sample-str "alpha-123/beta-456/gamma-789.el.gz")
         (results
          (list
           :list-map-ms
           (elpreload-diag--time-fn
            (* 300 s)
            (lambda ()
              (cl-remove-if #'cl-evenp sample-list)))
           :regexp-match-ms
           (elpreload-diag--time-fn
            (* 3000 s)
            (lambda ()
              (string-match-p "\\`[a-z]+-[0-9]+/.*\\.el\\.gz\\'" sample-str)))
           :hash-lookup-ms
           (let ((ht (make-hash-table :test #'equal)))
             (dotimes (i 200) (puthash (format "key-%d" i) i ht))
             (elpreload-diag--time-fn
              (* 5000 s)
              (lambda () (gethash "key-123" ht))))
           :path-expand-ms
           (elpreload-diag--time-fn
            (* 1000 s)
            (lambda () (expand-file-name "sub/file.el" "/tmp/base"))))))
    ;; Exercise real user/package functions if loaded.
    (when (fboundp '-filter)
      (setq results
            (plist-put results :dash-filter-ms
                       (elpreload-diag--time-fn
                        (* 300 s)
                        (lambda () (funcall '-filter #'cl-oddp sample-list))))))
    (when (fboundp 's-replace)
      (setq results
            (plist-put results :s-replace-ms
                       (elpreload-diag--time-fn
                        (* 1500 s)
                        (lambda () (funcall 's-replace "-" "_" sample-str))))))
    (when (called-interactively-p 'any)
      (message "elpreload-diag bench: %S" results))
    results))

;;;; Snapshot capture (equivalence state)

(defun elpreload-diag--normalize-hook-entry (entry)
  "Convert hook ENTRY into a stable comparable representation."
  (cond
   ((symbolp entry) (symbol-name entry))
   ((functionp entry) "<lambda>")
   (t (format "%S" entry))))

(defun elpreload-diag--capture-hooks ()
  "Capture normalized hook entries for `elpreload-diag-monitored-hooks'."
  (mapcar
   (lambda (h)
     (let ((val (and (boundp h) (symbol-value h))))
       (cons h
             (cond
              ((null val) nil)
              ((proper-list-p val) (mapcar #'elpreload-diag--normalize-hook-entry val))
              (t (list (elpreload-diag--normalize-hook-entry val)))))))
   elpreload-diag-monitored-hooks))

(defun elpreload-diag--capture-minor-modes ()
  "Capture boolean enabled state for `elpreload-diag-monitored-minor-modes'."
  (mapcar (lambda (m)
            (cons m (and (boundp m) (not (null (symbol-value m))))))
          elpreload-diag-monitored-minor-modes))

(defun elpreload-diag--serialize-value (val &optional depth)
  "Convert Lisp VAL into a stable printable comparison value with bounded DEPTH."
  (let ((d (or depth 12)))
    (cond
     ((<= d 0) "<depth>")
     ((or (null val) (eq val t) (numberp val) (stringp val) (symbolp val)) val)
     ((listp val)
      (if (proper-list-p val)
          (mapcar (lambda (x) (elpreload-diag--serialize-value x (1- d))) val)
        (cons (elpreload-diag--serialize-value (car val) (1- d))
              (elpreload-diag--serialize-value (cdr val) (1- d)))))
     (t (format "%S" val)))))

(defun elpreload-diag--capture-variables ()
  "Capture values for `elpreload-diag-monitored-variables'."
  (mapcar (lambda (v)
            (cons v (if (boundp v)
                        (elpreload-diag--serialize-value (default-value v))
                      '__unbound__)))
          elpreload-diag-monitored-variables))

(defun elpreload-diag--capture-keybindings ()
  "Capture key binding targets for `elpreload-diag-monitored-keys'."
  (let ((res (mapcar (lambda (k)
                       (let ((b (key-binding (kbd k))))
                         (cons k (if (symbolp b) (symbol-name b)
                                   (format "%S" b)))))
                     elpreload-diag-monitored-keys)))
    ;; Also check C-h translation.
    (let ((tr (lookup-key key-translation-map (kbd "C-h"))))
      (push (cons "translate:C-h" (format "%S" tr)) res))
    (nreverse res)))

(defun elpreload-diag--function-advice-names (sym)
  "Return sorted list of advice names currently installed on SYM."
  (let (names)
    (when (fboundp sym)
      (advice-mapc
       (lambda (fn props)
         (push (or (let ((n (alist-get 'name props)))
                     (and n (format "%s" n)))
                   (if (symbolp fn) (symbol-name fn) "<lambda>"))
               names))
       sym))
    (sort names #'string-lessp)))

(defun elpreload-diag--capture-advices ()
  "Capture active advice names for `elpreload-diag-monitored-advised-functions'."
  (mapcar (lambda (fn)
            (cons fn (elpreload-diag--function-advice-names fn)))
          elpreload-diag-monitored-advised-functions))

(defun elpreload-diag--capture-warnings ()
  "Capture warning lines from `*Warnings*' buffer if present."
  (let ((buf (get-buffer "*Warnings*")))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        ;; Drop text properties: Emacs 31 warning buttons carry closures over
        ;; buffers, which print as unreadable `#<killed buffer>' objects.
        (let ((txt (string-trim (buffer-substring-no-properties
                                 (point-min) (point-max)))))
          (unless (string-empty-p txt)
            (split-string txt "\n" t)))))))

(defun elpreload-diag--capture-find-fn-samples ()
  "Resolve defining library paths for representative loaded functions."
  (let ((candidates '(leaf bt3l abytgs-list consult-line gcmh-mode
                           font-size-beauty-mode ace-window))
        (res nil))
    (dolist (fn candidates (nreverse res))
      (when (fboundp fn)
        (let ((lib (ignore-errors (cdr (find-function-library fn)))))
          (push (cons fn (and (stringp lib)
                              (elpreload--strip-elisp-suffix
                               (elpreload--normalize-path lib))))
                res))))))

(defun elpreload-diag--obarray-ignore-var-p (name)
  "Return non-nil if variable NAME is whitelisted from full `obarray' diff."
  (cl-some (lambda (rx) (string-match-p rx name))
           elpreload-diag-obarray-ignore-var-regexps))

(defun elpreload-diag--anonymous-fn-p (val)
  "Return non-nil if VAL is an anonymous function (interpreted/bytecode/native).
Used so equivalent lambdas compiled differently (interpreted `.el', `.elc'
bytecode, or native `.eln' anonymous_lambda subr) compare equal as `<fn>'."
  (or (byte-code-function-p val)
      (eq (type-of val) 'interpreted-function)
      (and (consp val) (memq (car val) '(lambda closure)))
      (and (subrp val)
           (let ((sn (ignore-errors (subr-name val))))
             (and (stringp sn)
                  (string-match-p "anonymous_lambda" sn))))))

(defun elpreload-diag--canonicalize-obarray-val (val depth)
  "Convert Lisp VAL into a bounded deterministic comparison string at DEPTH."
  (cond
   ((<= depth 0) "<depth>")
   ((null val) "nil")
   ((eq val t) "t")
   ((numberp val) (prin1-to-string val))
   ((stringp val)
    (let ((clean (substring-no-properties val)))
      (cond
       ;; Non-ASCII unibyte strings or Emacs internal raw-byte/surrogate chars.
       ((or (and (not (multibyte-string-p clean))
                 (cl-some (lambda (ch) (>= ch #x80)) clean))
            (cl-some (lambda (ch) (or (>= ch #x110000)
                                      (and (>= ch #xd800) (<= ch #xdfff))))
                     clean))
        (format "<raw-str:%d:%s>" (length clean)
                (sha1 (encode-coding-string clean 'utf-8-emacs))))
       ((> (length clean) 256)
        (format "<str:%d:%s>" (length clean)
                (sha1 (encode-coding-string (string-to-multibyte clean) 'utf-8))))
       (t (prin1-to-string (string-to-multibyte clean))))))
   ((symbolp val)
    (let ((sname (symbol-name val)))
      (if (eq (intern-soft sname) val)
          sname
        "<gensym>")))
   ((keymapp val) "<keymap>")
   ((bufferp val) "<buffer>")
   ((windowp val) "<window>")
   ((framep val) "<frame>")
   ((processp val) "<process>")
   ((markerp val) "<marker>")
   ((overlayp val) "<overlay>")
   ((hash-table-p val) (format "<hash:%d>" (hash-table-count val)))
   ((char-table-p val) "<char-table>")
   ((bool-vector-p val) "<bool-vector>")
   ((elpreload-diag--anonymous-fn-p val) "<fn>")
   ((subrp val) (format "<subr:%s>" (or (ignore-errors (subr-name val)) "")))
   ;; `timerp' only checks the vector length, so also check the slots.
   ((and (timerp val) (booleanp (aref val 0)) (functionp (aref val 5)))
    "<timer>")
   ((vectorp val)
    (let ((len (length val))
          (items nil))
      (dotimes (i (min len 64))
        (push (elpreload-diag--canonicalize-obarray-val (aref val i) (1- depth))
              items))
      (concat "[" (mapconcat #'identity (nreverse items) " ")
              (if (> len 64) (format " ...+%d]" (- len 64)) "]"))))
   ((consp val)
    (let ((cur val)
          (count 0)
          (items nil)
          (tail nil))
      (while (and (consp cur) (< count 64))
        (push (elpreload-diag--canonicalize-obarray-val (car cur) (1- depth))
              items)
        (setq cur (cdr cur)
              count (1+ count)))
      (cond
       ((null cur) nil)
       ;; Include the length so lists differing only past 64 still differ.
       ((>= count 64) (setq tail (format "...+%d" (length cur))))
       (t (setq tail (concat ". " (elpreload-diag--canonicalize-obarray-val
                                   cur (1- depth))))))
      (concat "(" (mapconcat #'identity (nreverse items) " ")
              (if tail (concat " " tail) "") ")")))
   (t (format "<%s>" (type-of val)))))

(defun elpreload-diag--keymap-digest (km)
  "Compute deterministic count + SHA-1 digest of top-level bindings in KM."
  (let ((entries nil))
    (ignore-errors
      (map-keymap
       (lambda (ev binding)
         (let ((ev-s (format "%S" ev))
               (b-s (cond
                     ((symbolp binding) (symbol-name binding))
                     ((keymapp binding) "<keymap>")
                     ((elpreload-diag--anonymous-fn-p binding) "<fn>")
                     ((functionp binding) "<fn>")
                     (t (elpreload-diag--canonicalize-obarray-val binding 2)))))
           (push (concat ev-s "=" b-s) entries)))
       km))
    (setq entries (sort entries #'string-lessp))
    (format "%d:%s" (length entries)
            (sha1 (mapconcat #'identity entries "\n")))))

(defun elpreload-diag--elpreload-after-load-fn-p (fn)
  "Return non-nil if `after-load-alist' callback FN belongs to `elpreload'."
  (or (and (symbolp fn)
           (elpreload-diag--allowed-elpreload-symbol-p (symbol-name fn)))
      (and (byte-code-function-p fn)
           (let ((consts (ignore-errors (aref fn 2))))
             (and (vectorp consts)
                  (> (length consts) 0)
                  (symbolp (aref consts 0))
                  (elpreload-diag--allowed-elpreload-symbol-p
                   (symbol-name (aref consts 0))))))))

(defun elpreload-diag--capture-obarray ()
  "Capture full `obarray' observational state across functions, hooks, maps, vars."
  (let ((fbound nil)
        (all-hooks nil)
        (all-keymaps nil)
        (bound-vars nil))
    (mapatoms
     (lambda (sym)
       (let ((name (symbol-name sym)))
         (unless (elpreload-diag--allowed-elpreload-symbol-p name)
           (when (fboundp sym)
             (push name fbound))
           (when (default-boundp sym)
             (let ((val (default-value sym)))
               (cond
                ((or (string-suffix-p "-hook" name)
                     (string-suffix-p "-hooks" name)
                     (string-suffix-p "-functions" name))
                 (let ((norm (cond
                              ((null val) nil)
                              ((proper-list-p val)
                               (mapcar #'elpreload-diag--normalize-hook-entry val))
                              (t (list (elpreload-diag--normalize-hook-entry val))))))
                   (push (cons name norm) all-hooks)))
                ((and (string-suffix-p "-map" name) (keymapp val))
                 (push (cons name (elpreload-diag--keymap-digest val))
                       all-keymaps))
                ((not (elpreload-diag--obarray-ignore-var-p name))
                 (let ((repr
                        (cond
                         ((and (eq sym 'after-load-alist) (proper-list-p val))
                          ;; Strip only named `elpreload-*' entries from `after-load-alist'
                          ;; so true-vanilla (0-line) vs bundled comparisons stay exact.
                          (let ((filtered nil))
                            (dolist (entry val)
                              (when (consp entry)
                                (let ((fns (cl-remove-if
                                            #'elpreload-diag--elpreload-after-load-fn-p
                                            (cdr entry))))
                                  (when fns
                                    (push (cons (car entry) fns) filtered)))))
                            (elpreload-diag--canonicalize-obarray-val
                             (nreverse filtered) 5)))
                         ((and (memq sym elpreload-diag-obarray-unordered-registry-vars)
                               (proper-list-p val))
                          (concat "<set:"
                                  (mapconcat
                                   #'identity
                                   (sort (mapcar
                                          (lambda (el)
                                            (elpreload-diag--canonicalize-obarray-val el 4))
                                          val)
                                         #'string-lessp)
                                   "|")
                                  ">"))
                         (t (elpreload-diag--canonicalize-obarray-val val 5)))))
                   (push (cons name repr) bound-vars))))))))))
    (list :fbound-symbols (sort fbound #'string-lessp)
          :global-minor-modes (sort (mapcar #'symbol-name
                                            (and (boundp 'global-minor-modes)
                                                 (listp global-minor-modes)
                                                 global-minor-modes))
                                    #'string-lessp)
          :all-hooks (sort all-hooks (lambda (a b) (string-lessp (car a) (car b))))
          :all-keymaps (sort all-keymaps (lambda (a b) (string-lessp (car a) (car b))))
          :bound-vars (sort bound-vars (lambda (a b) (string-lessp (car a) (car b)))))))

(defun elpreload-diag-capture-snapshot (&optional include-bench no-obarray)
  "Capture comprehensive equivalence & timing snapshot of current Emacs session.
When INCLUDE-BENCH is non-nil (default t when called interactively), also run
`elpreload-diag-runtime-bench'.  Unless NO-OBARRAY is non-nil, include full
`obarray' brute-force comparison data."
  (interactive (list t))
  (let* ((init-sec (when (and (boundp 'before-init-time) before-init-time
                              (boundp 'after-init-time) after-init-time)
                     (float-time (time-subtract after-init-time before-init-time))))
         (snap
          (list
           :snapshot-version elpreload-diag-snapshot-version
           :emacs-version emacs-version
           :system-type system-type
           :native-comp-available (and (fboundp 'native-comp-available-p)
                                       (native-comp-available-p))
           :package-quickstart (and (boundp 'package-quickstart)
                                    (not (null package-quickstart)))
           :elpreload (list :booted (bound-and-true-p elpreload--booted)
                           :state (and (boundp 'elpreload--state) elpreload--state)
                           :modules (or (and (boundp 'elpreload--bundle-file-count)
                                             elpreload--bundle-file-count) 0)
                           :load-time (and (boundp 'elpreload--load-time)
                                           elpreload--load-time)
                           :short-circuit-count
                           (or (and (boundp 'elpreload--short-circuit-count)
                                    elpreload--short-circuit-count) 0)
                           :short-circuit-active
                           (bound-and-true-p elpreload--short-circuit-active))
           :timing (list :init-sec init-sec
                         :gcs-done gcs-done
                         :gc-elapsed gc-elapsed
                         :disk-load-count (and (boundp 'elpreload-probe--disk-loads)
                                               elpreload-probe--disk-loads)
                         :phases (when (and (fboundp 'elpreload-probe--phases-plist)
                                            (bound-and-true-p elpreload-probe--t-early-start))
                                   (elpreload-probe--phases-plist))
                         :profile (cond
                                   ((and (fboundp 'elpreload-probe-profile-summary)
                                         (or (bound-and-true-p elpreload-probe--events)
                                             (bound-and-true-p elpreload-probe--profiling)))
                                    (elpreload-probe-profile-summary 20))
                                   ((or elpreload-diag--prof-events
                                        elpreload-diag--prof-active)
                                    (elpreload-diag-profile-summary 20))))
           :features (sort (mapcar #'symbol-name features) #'string-lessp)
           :auto-mode-alist (mapcar (lambda (e) (cons (car e) (format "%S" (cdr e))))
                                    auto-mode-alist)
           :interpreter-mode-alist (mapcar (lambda (e) (cons (car e) (format "%S" (cdr e))))
                                           interpreter-mode-alist)
           :hooks (elpreload-diag--capture-hooks)
           :minor-modes (elpreload-diag--capture-minor-modes)
           :variables (elpreload-diag--capture-variables)
           :keybindings (elpreload-diag--capture-keybindings)
           :advices (elpreload-diag--capture-advices)
           :file-name-handler-count (length file-name-handler-alist)
           :load-path (mapcar #'elpreload--normalize-path load-path)
           :find-fn-samples (elpreload-diag--capture-find-fn-samples)
           :function-kinds (elpreload-diag--count-native-and-bytecode-functions)
           :obarray (unless no-obarray (elpreload-diag--capture-obarray))
           :warnings (elpreload-diag--capture-warnings)
           :runtime-bench (when include-bench (elpreload-diag-runtime-bench 1)))))
    (when (called-interactively-p 'any)
      (let ((buf (get-buffer-create "*elpreload-snapshot*"))
            (eb (plist-get snap :elpreload))
            (tm (plist-get snap :timing))
            (fk (plist-get snap :function-kinds)))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert "=== elpreload session snapshot ===\n")
            (insert (format "Emacs            : %s (%s)\n"
                            (plist-get snap :emacs-version)
                            (plist-get snap :system-type)))
            (insert (format "elpreload        : booted=%S state=%S modules=%d short-circuit=%d\n"
                            (plist-get eb :booted)
                            (plist-get eb :state)
                            (plist-get eb :modules)
                            (plist-get eb :short-circuit-count)))
            (insert (format "init-sec / GC    : %s / %d (%.3fs)\n"
                            (if (numberp (plist-get tm :init-sec))
                                (format "%.3fs" (plist-get tm :init-sec))
                              "n/a")
                            (plist-get tm :gcs-done)
                            (plist-get tm :gc-elapsed)))
            (insert (format "features         : %d\n" (length (plist-get snap :features))))
            (insert (format "function kinds   : %S\n" fk))
            (insert (format "runtime bench    : %S\n" (plist-get snap :runtime-bench)))
            (insert "\nTip: Use `M-x elpreload-diag-write-snapshot' to save a `.eld' file\n")
            (insert "     for comparison with `M-x elpreload-diag-compare-files'.\n")
            (goto-char (point-min)))
          (special-mode))
        (display-buffer buf))
      (message "elpreload-diag: captured snapshot (%d features; see *elpreload-snapshot*)"
               (length (plist-get snap :features))))
    snap))

;;;###autoload
(defun elpreload-diag-write-snapshot (file &optional include-bench json-file no-obarray)
  "Capture snapshot and write S-expression to FILE (and JSON to JSON-FILE if set).
When called interactively, prompts for destination FILE and saves the `.eld'
snapshot so it can be compared with `elpreload-diag-compare-files'.
When NO-OBARRAY is non-nil, skip full `obarray' capture for low-overhead timing."
  (interactive
   (list (read-file-name "Write elpreload snapshot (.eld): "
                         (file-name-as-directory
                          (expand-file-name elpreload-directory))
                         nil nil "snapshot.eld")
         t))
  (let ((target (expand-file-name file)))
    (when (file-directory-p target)
      (user-error "Destination path is a directory: %s" target))
    (let ((snap (elpreload-diag-capture-snapshot include-bench no-obarray)))
      (elpreload--write-sexp-atomic target snap)
      (when (and (stringp json-file) (not (string-empty-p json-file)))
        (let ((json-encoding-pretty-print t)
              (coding-system-for-write 'utf-8-unix)
              (dir (file-name-directory json-file)))
          (when dir (make-directory dir t))
          (with-temp-file json-file
            (insert (json-encode (elpreload-diag--plist-to-jsonable snap)))
            (insert "\n"))))
      (when (called-interactively-p 'any)
        (message "elpreload-diag: wrote snapshot to %s (%d features)"
                 target (length (plist-get snap :features))))
      snap)))

(defun elpreload-diag--json-safe-alist-p (obj)
  "Return non-nil if OBJ is an alist safe to encode as a JSON object.
Checks that every element is a cons with a string/symbol key and that keys are
unique case-insensitively (required by PowerShell `ConvertFrom-Json')."
  (when (and (consp obj) (proper-list-p obj))
    (let ((seen (make-hash-table :test #'equal :size (length obj)))
          (ok t))
      (dolist (el obj ok)
        (if (and ok (consp el)
                 (or (symbolp (car el)) (stringp (car el)))
                 (not (proper-list-p el)))
            (let* ((k (if (symbolp (car el)) (symbol-name (car el)) (car el)))
                   (kl (downcase k)))
              (if (gethash kl seen)
                  (setq ok nil)
                (puthash kl t seen)))
          (setq ok nil))))))

(defun elpreload-diag--plist-to-jsonable (obj)
  "Convert snapshot Lisp OBJ (plists/alists/symbols) into JSON-encodable form.
Alists with duplicate or case-colliding keys (e.g. `auto-mode-alist',
`:bound-vars') are encoded as JSON arrays of `{key, value}' objects so
case-insensitive parsers such as PowerShell `ConvertFrom-Json' never fail."
  (cond
   ((null obj) :json-false)
   ((eq obj t) t)
   ((or (numberp obj) (stringp obj)) obj)
   ((symbolp obj) (symbol-name obj))
   ((and (consp obj) (keywordp (car obj)))
    (let (alist)
      (while obj
        (let ((k (substring (symbol-name (car obj)) 1))
              (v (cadr obj)))
          (push (cons k (elpreload-diag--plist-to-jsonable v)) alist))
        (setq obj (cddr obj)))
      (nreverse alist)))
   ((elpreload-diag--json-safe-alist-p obj)
    (mapcar (lambda (pair)
              (cons (if (symbolp (car pair)) (symbol-name (car pair)) (car pair))
                    (elpreload-diag--plist-to-jsonable (cdr pair))))
            obj))
   ((and (consp obj) (proper-list-p obj)
         (cl-every (lambda (el)
                     (and (consp el)
                          (or (symbolp (car el)) (stringp (car el)))
                          (not (proper-list-p el))))
                   obj))
    ;; Alist with duplicate or case-colliding keys: encode safely as array.
    (vconcat
     (mapcar (lambda (pair)
               (list (cons "key" (if (symbolp (car pair))
                                     (symbol-name (car pair))
                                   (car pair)))
                     (cons "value" (elpreload-diag--plist-to-jsonable (cdr pair)))))
             obj)))
   ((proper-list-p obj)
    (vconcat (mapcar #'elpreload-diag--plist-to-jsonable obj)))
   ((consp obj)
    (vector (elpreload-diag--plist-to-jsonable (car obj))
            (elpreload-diag--plist-to-jsonable (cdr obj))))
   (t (format "%S" obj))))

;;;; Pure snapshot diff & equivalence verdict

(defun elpreload-diag--allowed-feature-p (name)
  "Return non-nil if feature NAME string is an expected `elpreload' feature."
  (member name (mapcar #'symbol-name elpreload-diag-allowed-extra-features)))

(defun elpreload-diag--loader-infra-feature-p (name)
  "Return non-nil if feature NAME is an internal disk-loader/JIT feature."
  (member name (mapcar #'symbol-name elpreload-diag-allowed-loader-infra-features)))

(defun elpreload-diag--loader-infra-symbol-p (name)
  "Return non-nil if symbol NAME belongs to an internal disk-loader/JIT feature."
  (and (stringp name)
       (cl-some (lambda (rx) (string-match-p rx name))
                elpreload-diag-loader-infra-symbol-regexps)))

(defun elpreload-diag--allowed-elpreload-symbol-p (name)
  "Return non-nil if hook/advice NAME belongs to `elpreload' internals."
  (and (stringp name)
       (or (string-prefix-p "elpreload-" name)
           (string-prefix-p "elpreload--" name))))

(defun elpreload-diag--filter-hooks (hooks-alist)
  "Remove expected `elpreload-*' entries from HOOKS-ALIST."
  (mapcar (lambda (pair)
            (cons (car pair)
                  (cl-remove-if #'elpreload-diag--allowed-elpreload-symbol-p
                                (cdr pair))))
          hooks-alist))

(defun elpreload-diag--filter-advices (advices-alist)
  "Remove expected `elpreload-*' advice entries from ADVICES-ALIST.
Note: `load' advice must NEVER remain after startup, so `load' is NOT filtered."
  (mapcar (lambda (pair)
            (if (eq (car pair) 'load)
                pair
              (cons (car pair)
                    (cl-remove-if #'elpreload-diag--allowed-elpreload-symbol-p
                                  (cdr pair)))))
          advices-alist))

(defun elpreload-diag--set-diff (list-a list-b)
  "Return elements in LIST-A not present in LIST-B in O(N+M) time."
  (let ((in-b (make-hash-table :test #'equal :size (max 16 (length list-b))))
        (res nil))
    (dolist (x list-b)
      (puthash x t in-b))
    (dolist (x list-a (nreverse res))
      (unless (gethash x in-b)
        (push x res)))))

(defun elpreload-diag--alist-to-hash (alist)
  "Index ALIST into an `equal' hash table in O(N) time (first key wins)."
  (let ((ht (make-hash-table :test #'equal :size (max 16 (length alist)))))
    (dolist (pair alist ht)
      (when (consp pair)
        (unless (gethash (car pair) ht)
          (puthash (car pair) (cons t (cdr pair)) ht))))))

(defun elpreload-diag--diff-alist (label base-alist target-alist)
  "Compare two alists BASE-ALIST and TARGET-ALIST in O(N) time."
  (let ((b-ht (elpreload-diag--alist-to-hash base-alist))
        (t-ht (elpreload-diag--alist-to-hash target-alist))
        (seen (make-hash-table :test #'equal
                               :size (max 16 (+ (length base-alist)
                                                (length target-alist)))))
        (diffs nil))
    (dolist (pair (append base-alist target-alist) (nreverse diffs))
      (when (consp pair)
        (let ((k (car pair)))
          (unless (gethash k seen)
            (puthash k t seen)
            (let ((b (gethash k b-ht))
                  (tval (gethash k t-ht)))
              (unless (equal (cdr b) (cdr tval))
                (push (list :section label :key k
                            :baseline (cdr b) :bundled (cdr tval))
                      diffs)))))))))

(defun elpreload-diag--diff-hooks (base-hooks bundled-hooks &optional strict-order section-prefix)
  "Compare BASE-HOOKS and BUNDLED-HOOKS in O(N) time after filtering `elpreload-*'.
Returns cons (DIFFS . ORDER-ADVISORIES).  Member additions/removals are always
diffs; same-set order changes are advisories unless STRICT-ORDER is non-nil.
SECTION-PREFIX defaults to `hooks'."
  (let* ((sec (or section-prefix 'hooks))
         (ord-sec (intern (format "%s-order" sec)))
         (bf (elpreload-diag--filter-hooks base-hooks))
         (tf (elpreload-diag--filter-hooks bundled-hooks))
         (b-ht (elpreload-diag--alist-to-hash bf))
         (t-ht (elpreload-diag--alist-to-hash tf))
         (seen (make-hash-table :test #'equal
                                :size (max 16 (+ (length bf) (length tf)))))
         (diffs nil)
         (advisories nil))
    (dolist (pair (append bf tf) (cons (nreverse diffs) (nreverse advisories)))
      (when (consp pair)
        (let ((k (car pair)))
          (unless (gethash k seen)
            (puthash k t seen)
            (let* ((bv (cdr (gethash k b-ht)))
                   (tv (cdr (gethash k t-ht)))
                   (bs (sort (copy-sequence bv) #'string-lessp))
                   (ts (sort (copy-sequence tv) #'string-lessp)))
              (cond
               ((not (equal bs ts))
                (push (list :section sec :key k :baseline bv :bundled tv) diffs))
               ((not (equal bv tv))
                (let ((item (list :section ord-sec :key k :baseline bv :bundled tv)))
                  (if strict-order
                      (push item diffs)
                    (push item advisories))))))))))))

(defun elpreload-diag--diff-obarray (base-ob bundled-ob &optional strict-hook-order)
  "Compare full `obarray' snapshots BASE-OB and BUNDLED-OB in O(N) time.
Returns cons (DIFFS . ADVISORIES)."
  (let ((diffs nil)
        (advisories nil))
    (when (and (listp base-ob) (listp bundled-ob)
               (not (null base-ob)) (not (null bundled-ob)))
      ;; 1. All fbound symbols.
      (let* ((bf (cl-remove-if #'elpreload-diag--allowed-elpreload-symbol-p
                               (plist-get base-ob :fbound-symbols)))
             (tf (cl-remove-if #'elpreload-diag--allowed-elpreload-symbol-p
                               (plist-get bundled-ob :fbound-symbols)))
             (raw-missing (elpreload-diag--set-diff bf tf))
             (infra-missing (cl-remove-if-not #'elpreload-diag--loader-infra-symbol-p
                                              raw-missing))
             (missing (cl-remove-if #'elpreload-diag--loader-infra-symbol-p
                                    raw-missing))
             (extra (elpreload-diag--set-diff tf bf)))
        (when infra-missing
          (push (list :section 'loader-infra-avoided :key 'obarray-fbound
                      :baseline (length infra-missing) :bundled 0)
                advisories))
        (when missing
          (push (list :section 'obarray-fbound :key 'missing
                      :baseline missing :bundled nil)
                diffs))
        (when extra
          (push (list :section 'obarray-fbound :key 'extra
                      :baseline nil :bundled extra)
                diffs)))
      ;; 1b. All active global minor modes (set equality).
      (let* ((bg (plist-get base-ob :global-minor-modes))
             (tg (plist-get bundled-ob :global-minor-modes))
             (missing-g (elpreload-diag--set-diff bg tg))
             (extra-g (elpreload-diag--set-diff tg bg)))
        (when missing-g
          (push (list :section 'obarray-global-minor-modes :key 'missing
                      :baseline missing-g :bundled nil)
                diffs))
        (when extra-g
          (push (list :section 'obarray-global-minor-modes :key 'extra
                      :baseline nil :bundled extra-g)
                diffs)))
      ;; 2. All *-hook and *-functions variables.
      (let ((hres (elpreload-diag--diff-hooks
                   (plist-get base-ob :all-hooks)
                   (plist-get bundled-ob :all-hooks)
                   strict-hook-order
                   'obarray-hooks)))
        (setq diffs (append diffs (car hres))
              advisories (append advisories (cdr hres))))
      ;; 3. All *-map keymaps.
      (setq diffs
            (append diffs
                    (elpreload-diag--diff-alist
                     'obarray-keymaps
                     (plist-get base-ob :all-keymaps)
                     (plist-get bundled-ob :all-keymaps))))
      ;; 4. All non-whitelisted bound variables.
      (setq diffs
            (append diffs
                    (elpreload-diag--diff-alist
                     'obarray-vars
                     (plist-get base-ob :bound-vars)
                     (plist-get bundled-ob :bound-vars)))))
    (cons diffs advisories)))

(defun elpreload-diag--diff-snapshots (base bundled &optional strict-hook-order)
  "Compare BASE (elpreload OFF) and BUNDLED (elpreload ON) snapshots.
When STRICT-HOOK-ORDER is non-nil, same-set hook order differences fail too.
Returns plist with :equivalent, :diff-count, :diffs, and :advisories."
  (let ((diffs nil)
        (advisories nil))
    ;; 1. Features set difference (ignoring expected elpreload features).
    (let* ((bf (cl-remove-if #'elpreload-diag--allowed-feature-p
                             (plist-get base :features)))
           (tf (cl-remove-if #'elpreload-diag--allowed-feature-p
                             (plist-get bundled :features)))
           (raw-missing (elpreload-diag--set-diff bf tf))
           (infra-missing (cl-remove-if-not #'elpreload-diag--loader-infra-feature-p
                                            raw-missing))
           (missing (cl-remove-if #'elpreload-diag--loader-infra-feature-p
                                  raw-missing))
           (extra (elpreload-diag--set-diff tf bf)))
      (when infra-missing
        (push (list :section 'loader-infra-avoided :key 'features
                    :baseline infra-missing :bundled nil)
              advisories))
      (when missing
        (push (list :section 'features :key 'missing :baseline missing :bundled nil)
              diffs))
      (when extra
        (push (list :section 'features :key 'extra :baseline nil :bundled extra)
              diffs)))

    ;; 2. auto-mode-alist and interpreter-mode-alist.
    (unless (equal (plist-get base :auto-mode-alist)
                   (plist-get bundled :auto-mode-alist))
      (push (list :section 'auto-mode-alist :key 'alist
                  :baseline (length (plist-get base :auto-mode-alist))
                  :bundled (length (plist-get bundled :auto-mode-alist)))
            diffs))
    (unless (equal (plist-get base :interpreter-mode-alist)
                   (plist-get bundled :interpreter-mode-alist))
      (push (list :section 'interpreter-mode-alist :key 'alist
                  :baseline (length (plist-get base :interpreter-mode-alist))
                  :bundled (length (plist-get bundled :interpreter-mode-alist)))
            diffs))

    ;; 3. Hooks (member diffs vs order advisories), minor modes, vars, keys, advices.
    (let ((hook-res (elpreload-diag--diff-hooks
                     (plist-get base :hooks)
                     (plist-get bundled :hooks)
                     strict-hook-order)))
      (setq diffs (append diffs (car hook-res))
            advisories (append advisories (cdr hook-res))))
    (setq diffs
          (append diffs
                  (elpreload-diag--diff-alist
                   'minor-modes
                   (plist-get base :minor-modes)
                   (plist-get bundled :minor-modes))
                  (elpreload-diag--diff-alist
                   'variables
                   (plist-get base :variables)
                   (plist-get bundled :variables))
                  (elpreload-diag--diff-alist
                   'keybindings
                   (plist-get base :keybindings)
                   (plist-get bundled :keybindings))
                  (elpreload-diag--diff-alist
                   'advices
                   (elpreload-diag--filter-advices (plist-get base :advices))
                   (elpreload-diag--filter-advices (plist-get bundled :advices)))
                  (elpreload-diag--diff-alist
                   'find-fn-samples
                   (plist-get base :find-fn-samples)
                   (plist-get bundled :find-fn-samples))))

    ;; 4. file-name-handler-alist restoration count.
    (unless (equal (plist-get base :file-name-handler-count)
                   (plist-get bundled :file-name-handler-count))
      (push (list :section 'file-name-handler-alist :key 'count
                  :baseline (plist-get base :file-name-handler-count)
                  :bundled (plist-get bundled :file-name-handler-count))
            diffs))

    ;; 5. Short-circuit advice must NOT remain active after startup.
    (when (plist-get (plist-get bundled :elpreload) :short-circuit-active)
      (push (list :section 'elpreload :key 'short-circuit-leaked
                  :baseline nil :bundled t)
            diffs))

    ;; 6. load-path: every baseline entry must still exist in bundled load-path.
    (let* ((blp (plist-get base :load-path))
           (tlp (plist-get bundled :load-path))
           (missing-lp (elpreload-diag--set-diff blp tlp)))
      (when missing-lp
        (push (list :section 'load-path :key 'missing
                    :baseline missing-lp :bundled nil)
              diffs)))

    ;; 7. Warnings: bundled must not introduce new warnings beyond baseline.
    (let* ((bw (plist-get base :warnings))
           (tw (plist-get bundled :warnings))
           (new-w (elpreload-diag--set-diff tw bw)))
      (when new-w
        (push (list :section 'warnings :key 'new-warnings
                    :baseline nil :bundled new-w)
              diffs)))

    ;; 8. Full obarray brute-force observational equivalence (when captured).
    ;; Capturing it on one side only means the runs are not comparable.
    (unless (eq (null (plist-get base :obarray))
                (null (plist-get bundled :obarray)))
      (push (list :section 'obarray :key 'captured
                  :baseline (not (null (plist-get base :obarray)))
                  :bundled (not (null (plist-get bundled :obarray))))
            diffs))
    (let ((ob-res (elpreload-diag--diff-obarray
                   (plist-get base :obarray)
                   (plist-get bundled :obarray)
                   strict-hook-order)))
      (setq diffs (append diffs (car ob-res))
            advisories (append advisories (cdr ob-res))))

    ;; 9. Runtime benchmark ratios (bundled / baseline).
    (let ((b-bench (plist-get base :runtime-bench))
          (t-bench (plist-get bundled :runtime-bench))
          (ratios nil))
      (when (and (listp b-bench) (listp t-bench))
        (let ((p b-bench))
          (while p
            (let* ((k (car p))
                   (bv (cadr p))
                   (tv (plist-get t-bench k)))
              (when (and (numberp bv) (numberp tv) (> bv 0.0))
                (push (cons k (/ (round (* (/ (float tv) (float bv)) 100.0)) 100.0))
                      ratios)))
            (setq p (cddr p)))))
      (list :equivalent (null diffs)
            :diff-count (length diffs)
            :diffs diffs
            :advisory-count (length advisories)
            :advisories advisories
            :runtime-ratios (nreverse ratios)
            :function-kinds (list :baseline (plist-get base :function-kinds)
                                  :bundled (plist-get bundled :function-kinds))))))

;;;###autoload
(defun elpreload-diag-find-old-elcs (&optional root-dir)
  "Find existing `.elc' files under ROOT-DIR built with a different Emacs major.
Reads only the first 8 header bytes of each `.elc' file."
  (let* ((dir (expand-file-name (or root-dir user-emacs-directory)))
         (old nil))
    (when (file-directory-p dir)
      (dolist (f (directory-files-recursively dir "\\.elc\\'"))
        (let ((raw (condition-case nil
                       (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally f nil 0 8)
                         (buffer-string))
                     (error nil))))
          (when (and raw
                     (>= (length raw) 8)
                     (string-prefix-p ";ELC" raw)
                     (not (elpreload--valid-elc-magic-p raw)))
            (push (cons f (aref raw 4)) old)))))
    (nreverse old)))

;;;; Interactive inspection & CLI diff entry points

;;;###autoload
(defun elpreload-diag-inspect-bundle ()
  "Display `preload.elc' metadata, module list, and size breakdown in a buffer."
  (interactive)
  (let* ((bundle-file (elpreload--path "preload.elc"))
         (manifest (elpreload--read-sexp-file (elpreload--path "manifest.eld")))
         (state (elpreload--read-state))
         (excluded (cl-remove-if-not (lambda (m) (plist-get m :excluded))
                                     (plist-get manifest :modules)))
         (modules (cl-remove-if (lambda (m) (plist-get m :excluded))
                                (plist-get manifest :modules)))
         (bstat (elpreload-build--file-stat bundle-file))
         (buf (get-buffer-create "*elpreload-inspect*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "=== elpreload inspection ===\n")
        (insert (format "Directory       : %s\n" (expand-file-name elpreload-directory)))
        (insert (format "Session state   : %s\n" elpreload--state))
        (insert (format "Persisted state : %S\n" (plist-get state :state)))
        (insert (format "Bundle file     : %s (%s)\n"
                        bundle-file
                        (if bstat (format "%d bytes" (plist-get bstat :size)) "missing")))
        (insert (format "Manifest hash   : %s\n" (or (plist-get manifest :manifest-hash) "n/a")))
        (insert (format "Module count    : %d\n\n" (length modules)))
        (insert "--- Bundled modules (load order) ---\n")
        (let ((idx 0))
          (dolist (m modules)
            (setq idx (1+ idx))
            (insert (format "%3d. %7d B  %s\n"
                            idx
                            (or (plist-get m :size) 0)
                            (plist-get m :source)))))
        (when excluded
          (insert "\n--- Loaded from disk"
                  " (use a macro they do not require) ---\n")
          (dolist (m excluded)
            (insert (format "     %s\n" (plist-get m :source)))))
        (goto-char (point-min)))
      (special-mode))
    (display-buffer buf)
    buf))

;;;###autoload
(defun elpreload-diag-compare-files (base-file bundled-file &optional out-json strict-hook-order)
  "Compare snapshot files BASE-FILE and BUNDLED-FILE and report differences.
When OUT-JSON is non-nil, write JSON diff report to OUT-JSON.
When STRICT-HOOK-ORDER is non-nil, hook order changes count as diffs."
  (interactive "fBaseline snapshot (.eld): \nfBundled snapshot (.eld): ")
  (let* ((base (elpreload--read-sexp-file base-file))
         (bundled (elpreload--read-sexp-file bundled-file)))
    (unless (and base bundled)
      (error "Could not read snapshot files (%s, %s)" base-file bundled-file))
    (let ((diff (elpreload-diag--diff-snapshots base bundled strict-hook-order)))
      (when (and (stringp out-json) (not (string-empty-p out-json)))
        (let ((json-encoding-pretty-print t)
              (coding-system-for-write 'utf-8-unix)
              (dir (file-name-directory out-json)))
          (when dir (make-directory dir t))
          (with-temp-file out-json
            (insert (json-encode (elpreload-diag--plist-to-jsonable diff)))
            (insert "\n"))))
      (when (called-interactively-p 'any)
        (let ((buf (get-buffer-create "*elpreload-diff*")))
          (with-current-buffer buf
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert (format "Equivalent: %s (diffs: %d)\n\n"
                              (if (plist-get diff :equivalent) "PASS" "FAIL")
                              (plist-get diff :diff-count)))
              (dolist (d (plist-get diff :diffs))
                (insert (format "- [%s / %s]\n  baseline: %S\n  bundled : %S\n"
                                (plist-get d :section) (plist-get d :key)
                                (plist-get d :baseline) (plist-get d :bundled))))
              (insert (format "\nRuntime ratios (bundled/base): %S\n"
                              (plist-get diff :runtime-ratios)))
              (goto-char (point-min)))
            (special-mode))
          (display-buffer buf)))
      diff)))

(defun elpreload-diag-compare-cli ()
  "Batch entry point for PowerShell/CLI snapshot comparison.
Uses `ELPRELOAD_BASE_SNAP', `ELPRELOAD_BUNDLED_SNAP', `ELPRELOAD_DIFF_JSON',
and optional `ELPRELOAD_STRICT_HOOK_ORDER'."
  (let* ((base-file (getenv "ELPRELOAD_BASE_SNAP"))
         (bundled-file (getenv "ELPRELOAD_BUNDLED_SNAP"))
         (out-json (getenv "ELPRELOAD_DIFF_JSON"))
         (strict (equal (getenv "ELPRELOAD_STRICT_HOOK_ORDER") "1"))
         (diff (elpreload-diag-compare-files base-file bundled-file out-json strict)))
    (princ (format "ELPRELOAD_EQUIVALENCE %s diffs=%d advisories=%d\n"
                   (if (plist-get diff :equivalent) "PASS" "FAIL")
                   (plist-get diff :diff-count)
                   (or (plist-get diff :advisory-count) 0)))
    (dolist (d (plist-get diff :diffs))
      (princ (format "  DIFF [%s/%s] base=%S bundled=%S\n"
                     (plist-get d :section) (plist-get d :key)
                     (plist-get d :baseline) (plist-get d :bundled))))
    (dolist (a (plist-get diff :advisories))
      (princ (format "  ADVISORY [%s/%s] base=%S bundled=%S\n"
                     (plist-get a :section) (plist-get a :key)
                     (plist-get a :baseline) (plist-get a :bundled))))
    (kill-emacs (if (plist-get diff :equivalent) 0 1))))

(provide 'elpreload-diag)
;;; elpreload-diag.el ends here
