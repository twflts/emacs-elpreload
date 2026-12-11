# Test Design and Functional Equivalence Evaluation Policy

English | [日本語](./testing-and-equivalence_ja.md)

This document defines the test strategy of `elpreload`, how it defines, guarantees, and verifies functional equivalence between the state before installation (OFF) and the state after installation (ON), and the non-pollution design of the Windows evaluation script.


## Functional Equivalence Guarantee Model

### Limits of a General Mathematical Proof and the Definition of Functional Equivalence

Emacs Lisp is Turing-complete and has dynamic evaluation (`eval`, `load`, dynamic binding, and top-level side effects). By Rice's theorem, it is therefore theoretically impossible to prove or decide in general that, for an arbitrary user configuration, the internal state after startup completes is completely isomorphic before and after installing `elpreload`.

The target that `elpreload` guarantees in its design and verification is __functional equivalence__: every observable functional state other than startup time and the number of disk reads (all defined functions, commands, macros, global minor modes, variables, keymaps, the set of hooks, `features`, `load-history`, and `load-path`) matches the state before installation, and the runtime processing speed matches within the scope of type D. All places where strict isomorphism can break for unavoidable reasons in the specification are classified into 6 types. For each type, a defense mechanism in the specification and an automatic detection means are provided.


### Fundamental Resolution by the Lazy-Thunk Execution Model (Lazy-Thunk Bundling)

In the `elpreload` v2 format, `preload.elc` is expanded into memory with a single disk read. The top-level evaluation of each module is __not executed at the time of `(elpreload-boot)`__. It is executed as an in-memory thunk at the moment execution reaches the `require`, `load`, or C-level `autoload` call site in the original `init.el` (Lazy-Thunk Bundling).

- __Keeping a single disk read__: The compiled top-level forms of all modules are consolidated into a single `preload.elc`, so startup performs only 1 disk read. A module that contains a `#1=` circular reference label is registered split into top-level S-expression units (`elpreload--rf` / `elpreload--rf-done`). Only a module that contains the `#$` token is reproduced strictly by setting `load-file-name` immediately before loading.
- __Execution in exactly the same order at the call sites__: Only from `(elpreload-boot)` to the end of `after-init-hook`, modules are supplied from memory by the `:around` advice on `require` / `load` (depth `-50`) and by a `file-name-handler-alist` handler limited to `.elc` (it captures the C-level `Fautoload_do_load` and does not interfere with `file-truename` and the like on `.el` sources). Collection (trace) runs in the same window. At `emacs-startup-hook`, the advice, the handler, and the thunk table are released.
- __Safety of branches that are not executed__: A module that the next startup does not request because of a conditional branch (such as `when`) is not evaluated, and it is discarded from memory after startup completes.


### Types Where Equivalence Can Break (Evaluation Order and Execution Environment)

1. __Type A: Load-time dependence on variables set midway through `init.el` (`skk-user-directory` of `ddskk`, `treemacs-follow-mode`, and the like)__
   - Earlier problem: With the bulk up-front evaluation method, a library that references at load time a variable that is `setq`'d or set by `:custom` after `(elpreload-boot)` gets a shifted initial value.
   - Guarantee in the specification: __Resolved essentially by Lazy-Thunk Bundling, with no exception list__. Each library is evaluated for the first time at its original `require` / `load` / `autoload` call site, so a preceding `setq` and the `:custom` of `leaf` / `use-package` take effect as they are.
   - Residual boundary: None (loads through ordinary `require` / `load` / `autoload` are evaluated at the same timing as vanilla).
2. __Type B: Registration order of hooks, advice, and registries at the same depth__
   - Earlier problem: With bulk up-front evaluation, the hooks on the bundle side are registered before the hooks on the `init.el` side, so the execution order at the same depth can be swapped.
   - Guarantee in the specification: __With Lazy-Thunk Bundling, the registration order of hooks, `auto-mode-alist`, and `after-load-alist` also matches vanilla__. The diagnostic engine monitors both an increase or decrease in the member set (strict NG) and an order difference within the same set (advisory; it can be made a strict NG with `-StrictHookOrder`).
   - Residual boundary: None (the evaluation order is preserved, so an order difference is also 0 with the same configuration).
3. __Type C: Execution-context branches (GUI / TTY, OS)__
   - Logical cause: When a `preload.elc` collected at a GUI startup is loaded in a TTY (`emacs -nw`) or on another OS (such as a shared home directory), the set of target files and the platform-specific binaries can differ.
   - Guarantee in the specification: The execution context `(system-type gui|tty)` is embedded at the head of `manifest.eld` and `preload.elc`. On a mismatch, before registering any module, a non-destructive fallback is made with `elpreload-context-mismatch-error` (it moves to a normal startup without moving files to `.broken`, overwriting `state.eld` / `manifest.eld`, or performing a wrong trace).
   - Residual boundary: When a user-specific arbitrary branch, such as one on an environment variable, adds libraries, the libraries not bundled are loaded from disk as usual, and the unnecessary bundled ones are not evaluated. When a complete switch is required, specify it explicitly with `elpreload-bypass-predicate`.


### Types Where Equivalence Can Break (Performance, Compiled Version, Resident Hooks)

4. __Type D: Runtime performance difference from Native Compilation (`.eln`)__
   - Logical cause: The combined `preload.elc` is protected with `comp--no-native-compile` to prevent runaway JIT Native Compilation, so it runs as byte code.
   - Guarantee in the specification: A package with heavy computation for which `.eln` speed is preferred can be excluded with `elpreload-exclude-features`. The performance ratio is audited quantitatively with `elpreload-diag-runtime-bench` and the measurement of the number of native / bytecode functions.
   - Residual boundary: Heavy computation in pure Emacs Lisp that has been bundled can show a difference compared with `.eln`.
5. __Type E: Macro-expansion difference between an `.elc` of an old Emacs version and a recompilation by the current Emacs__
   - Logical cause: The standard macro expansion can differ between an `.elc` generated by an old Emacs that remains in the original environment and the cache generated from the `.el` by the current Emacs.
   - Guarantee in the specification: The result of the recompilation by the current Emacs is the correct behavior. The cause is isolated by listing the old `.elc` files on the original-environment side with `elpreload-diag-find-old-elcs` (it reads only the first 8 bytes of each `.elc`).
   - Residual boundary: The results match when the original environment is byte-compiled again with the current Emacs.
6. __Type F: Resident update-detection hooks after startup__
   - Logical cause: For automatic tracking, by default the advice on `package.el` / `el-get` (reserving a `retrace`) and `after-save-hook` remain after startup (the direct `load` short-circuit advice is removed twice, at `emacs-startup-hook` and at `after-init-time`, so it is zero after startup. The advice is added and removed inside `elpreload--call-without-native-comp-loading`, which suppresses the implicit loading of `comp` and the generation of `.eln`, including on Emacs 29).
   - Guarantee in the specification: Setting both `elpreload-hook-package-managers` and `elpreload-watch-after-save` to `nil` makes the resident hooks after startup strictly zero.
   - Residual boundary: When choosing a completely zero-resident setup, run `M-x elpreload-rebuild-on-next-boot` manually after changing the setting.


## Evaluation Design for Full `obarray` Observation Equivalence

### Comparison Layers and the `O(N)` Comparison Algorithm

In addition to representative monitored items (`features`, `auto-mode-alist`, `interpreter-mode-alist`, major hooks, minor modes, major variables, key bindings, advice, `find-function-library`, the length of `file-name-handler-alist`, `load-path`, `*Warnings*`, and the runtime benchmark), `elpreload-diag.el` performs an exhaustive comparison that scans the entire `obarray` in a single pass.

| Section                      | Comparison target                                | Criterion                             |
|------------------------------|--------------------------------------------------|---------------------------------------|
| `obarray-fbound`             | All `fboundp` symbols (not `elpreload-*`)        | Exact set match (missing/extra: NG)   |
| `obarray-global-minor-modes` | All elements of `global-minor-modes`             | Exact set match (order may differ)    |
| `obarray-hooks`              | All `*-hook` / `*-functions` (not `elpreload-*`) | Set match (order: advisory or strict) |
| `obarray-keymaps`            | All `*-map` keymaps                              | Match of count and SHA-1 digest       |
| `obarray-vars`               | `default-boundp` variables outside the whitelist | Exact match of normalized string form |

So that the comparison completes quickly even in a large environment (tens of thousands of symbols), the set difference (`elpreload-diag--set-diff`) and the association-list comparison (`elpreload-diag--diff-alist` / `elpreload-diag--diff-hooks`) are all implemented with hash-table-based `O(N)` algorithms.


### Value Normalization, Registration-Order-Independent Registries, and Whitelist Transparency

- __Bounded, deterministic value normalization__: `elpreload-diag--canonicalize-obarray-val` and `elpreload-diag--keymap-digest` set limits of depth 5 and 64 elements so that they do not hang on circular structures or huge data. They convert session-specific objects (buffers, timers, hash tables, and the like), uninterned gensyms, and anonymous functions (`<interpreted-function>`, `<bytecode>`, and `anonymous_lambda` of Native Comp are uniformly normalized to `<fn>`) into deterministic type tags. A pure-ASCII unibyte string is treated as equal to a multibyte one, and only a non-ASCII raw byte is turned into a SHA-1 digest.
- __Registration-order-independent registries (strict match by set and value)__: The 4 variables `abbrev-table-name-list`, `minor-mode-list`, `minor-mode-alist`, and `minor-mode-map-alist` are not excluded by the whitelist. Each element is normalized and sorted, and an exact match of the set and the values is verified. Old hook aliases (`*-hooks`) are also verified as hook sets.
- __Avoidance of loader / macro-expansion infrastructure features (non-destructive advisory)__: Through Lazy-Thunk conversion and the advance byte-compilation of `.el`, `.el.gz` decompression (`jka-compr`), JIT Native Comp of disk `.elc` (`comp` / `comp-run` and the like), and the compile-time macro libraries for uncompiled `.el` (`derived` / `easy-mmode` / `inline`) can become unnecessary during startup. In that case, the on-demand `autoload` is kept and the startup load decreases, so this is reported as the `loader-infra-avoided` advisory and not as a destructive difference.
- __Explicit whitelist (`elpreload-diag-obarray-ignore-var-regexps`)__: The whitelist is limited to the following, and it is exposed as constants in the source code so that it can be audited: startup time, PID, GC and storage statistics (`*-consed` / `pure-bytes-used` / `undo-tree-gc-flag`), loader internal state (`load-history` / `early-init-file` and the like), timers, macro-expansion / memoization counters (`gensym-counter` / `pcase--memoize` / `cl--labels-convert-cache` / `cl--generic-combined-method-memoization` / `redisplay--mode-lines-cause`), the symbol table itself (`obarray`; it is a vector on Emacs 29, and its storage order changes regardless of installation; the symbols are compared in each section), lazy caches (`char-code-property-alist`), the `defgroup` registration-order list (`custom-current-group-alist`), the menu internal serial number (`easy-menu-item-count`), and compiler / compressed-loader internal state.
- __PowerShell-compatible JSON output__: An alist that can contain duplicate keys or case-insensitive key collisions (which raise an exception in Windows PowerShell `ConvertFrom-Json`), such as `auto-mode-alist` and `:bound-vars`, is automatically output in the array form `[{"key": "...", "value": ...}]`.


## Multi-Layer Test Architecture

After strict byte-compilation (`byte-compile-error-on-warn t`, 0 warnings), `make check` automatically runs the following 4 ERT suites.

| Suite                                | Count | Main verification targets                                                   |
|--------------------------------------|-------|-----------------------------------------------------------------------------|
| `test/elpreload-test.el`             | 139   | Pure logic; lazy thunks; mutual `require`; C autoload; `#1=`; optimizations |
| `test/elpreload-dotfiles-test.el`    | 2     | Drop-in startup on a real-config copy; SHA-256 restoration                  |
| `test/elpreload-equivalence-test.el` | 9     | Full `obarray` equivalence; type A preservation; normalization              |
| `test/elpreload-scale-test.el`       | 20    | 100-extension `use-package`/`leaf`; all phases; non-pollution; script       |

All tests are confirmed to pass on GNU Emacs 29.3, 30.2, and 31.1 (all with native compilation enabled, on Linux).
The tests that use a copy of a real configuration read the directory pointed to by the environment variable `ELPRELOAD_TEST_DOTFILES` as read-only, copy it to a temporary directory, and then run. They are skipped in an environment without the directory.


The tests that use a real configuration create a working copy with `test/elpreload-fixture.el`. The installed `elpreload*` files in `mylisps/` are removed from the copy, to prevent them from being loaded before the evaluation target.


### Unit and Abnormal-Case Tests (`test/elpreload-test.el`)

- Combination semantics: mixed `lexical-binding: t` / `nil`, closures and dynamic binding, `#1=` circular structures, multibyte docstrings, forced suppression of the `byte-compile-dynamic-docstrings: t` file-local variable, `.el.gz` compressed sources, and non-ASCII Japanese paths (`utf-8-emacs` encoding).
- `load-history` and short-circuit boundaries: prevention of the `current-load-list` leak of the last module (`symbol-file` points to the original file and not to `preload.elc`), non-short-circuit when `nosuffix=t`, `after-save-hook` detection through a symlink, and rejection of a symlinked `preload.elc`.
- Tracking of configuration changes and recovery: automatic retrace on a change of `init.el` / `custom-file` (prevention of ghost loads of deleted packages), `elpreload-rebuild-on-next-boot`, the `retrace` transition and retention of the retry count on a `package-alist` change, automatic detection of updates to the real `.el` / `init.el` behind a symlink with de-duplication and protection against broken links, non-destructive fallback on a GUI / TTY context mismatch, quarantine of a corrupted `preload.elc`, protection of a `build.lock` from another host, and refusal of `elpreload-clean` during `building` or with a live lock.


### Large-Scale `use-package` / `leaf` Configuration, Counterexample, and Restoration Tests

- __100-extension mixed `use-package` + `leaf` test (`test/elpreload-scale-test.el`)__: It generates 100 extensions with immediate loading (`:demand t` / `:require t` + diamond dependencies + a mix of `.el` / `.elc` / `.el.gz`), deferred loading (`:defer t` + `:commands`), `:bind` / `:hook` / `:custom`, `:after` chains (both immediate and deferred), and `:init` / `:config`. It verifies a full `obarray` `diffs=0` for OFF vs. ON, a matching result of the deferred loads after startup, the reduction of disk reads (less than one third of OFF; 95 reads to 13 reads in the author's environment), and PowerShell-compatible JSON (0 keys duplicated by case).
- __Type A automatic preservation test (`test/elpreload-equivalence-test.el`)__: For both a `require` module and a C-level `autoload` module that depend on a `setq` in the latter half of `init.el`, it automatically verifies that the full `obarray` gives `diffs=0` / `advisories=0` for OFF vs. ON with no exclusion specified.
- __Bit-level uninstall restoration test (`test/elpreload-dotfiles-test.el`)__: Before installation, it takes the SHA-256 fingerprints of all existing files under `.emacs.d/` (with a self-check that a single stray file causes a mismatch). After drop-in installation, build, fast startup, and then removal of 3 lines + `elpreload-clean` + deletion of the empty `elpreload/`, it confirms that the SHA-256 of all existing files matches exactly and that `elpreload/` is absent.


### Mutation Testing

`scripts/mutation-test.py` creates mutants, each with the source rewritten at one place, in a copy in a temporary directory, and checks whether the selected ERT tests fail (killed). It only reads the project files, and it compares hashes before and after the run. It requires Python 3.12 and POSIX, and it does not run on Windows.

```sh
# List the mutants (do not run)
python3 scripts/mutation-test.py --file elpreload.el --list
# Check only the changed lines with the unit tests
python3 scripts/mutation-test.py --file elpreload.el --diff OLD/elpreload.el \
    --load elpreload-test --tests 'elpreload-test-' --jobs 8
```

- `--defun`, `--lines`, and `--diff` narrow the target. Specify `--tests` as an Emacs regular expression (use `\|` for alternatives).
- Equivalent mutants and mutants that only change log output are recorded with reasons in `test/mutation-exclusions.txt`.
- It mutates code that deletes files, such as `elpreload-clean`, so run it inside an isolated environment (such as a container) that has its own working `HOME` and `TMPDIR`.
- The target is the logic of decision, conversion, and state transition. When the logic is changed, confirm 0 survived mutants for the changed lines.
- Running the whole files (`elpreload.el` and `elpreload-build.el`) with the unit tests (139 tests) gave the following result for 2,232 mutants: killed 2,011, timeout 29, survived 0, error 2, excluded 190 (about 35 minutes with `--jobs 8`). The 2 error mutants are the ones that remove the `defgroup` literal and the `let` of `elpreload--exec-thunk`; the tests do not run for them, so they are not counted as killed.
- The 190 excluded mutants are recorded with reasons in `test/mutation-exclusions.txt`. The breakdown is equivalent mutants (the initial size of a hash table, a deletion absorbed by `ignore-errors`, `print-length` of t behaving the same as nil, and a check that the callee repeats), branches that only a path with a Windows drive letter passes through, and values that only diagnostics read.
- Re-running with the equivalence, scale, and dotfiles tests included detected only about 3% additional mutants among those that the unit tests let survive (about 34 of 1,213). Mutation testing is performed with the unit tests only.
- Code that depends on the host, the Emacs version, or PowerShell (Windows branches and the case conversion by `system-type`) cannot be reproduced in the POSIX test environment. It is not included in the mutation testing target and is recorded as excluded.


## Design of the Windows Evaluation Script and the Non-Pollution Guarantee

### True Controlled Experiment and the Complete `%TEMP%` Isolation Architecture

`scripts/eval-windows.ps1` and the lightweight zero-dependency probe `scripts/eval-probe.el` run a strict controlled experiment, Control (does not load or boot `elpreload`) vs. Treatment (boots the `elpreload` in `-ElpreloadDir`), __without editing a single character__ of the user's production `init.el`. All generated files are isolated under `%TEMP%\elpreload-eval-<timestamp>\`.


### How the Copy of `init.el` Is Made

The copy of `init.el` is made as follows. Line breaks are normalized to LF.

- Common: `(require 'elpreload)` and the second and later `(elpreload-boot)` are replaced with `(ignore)`. No line is deleted, so the parenthesis balance is kept even when they are inside another expression.
- Insertion position: immediately after the first existing `(elpreload-boot)`; if there is none, immediately after `(package-initialize)`; if there is neither, at the top. Both groups are inserted at the same position.
- Control: only the addition of the evaluation target directory to `load-path` is inserted. The variable that copies `load-path` matches in both groups.
- Treatment: the addition to `load-path`, the `require`, and the boot are inserted.
- If `elpreload-boot` was not called in the preparation phase, the run is aborted.


### Verification on Linux and the Isolation Method

To check the flow of the script on Linux, run `bash scripts/setup-pwsh.sh`, which extracts PowerShell 7.7.0 (x86_64, hash pinned) to `/tmp/elpreload_pwsh`. The extraction destination can be changed with `ELPRELOAD_PWSH_DIR`. It does not reproduce the behavior of Windows PowerShell 5.1, `taskkill`, and GUI frames.

- __Lightweight overlay method (no copy, production unchanged)__: Under `%TEMP%`, it generates `overlay-vanilla/` and `overlay-bundled/` (3 files each: the wrappers `early-init.el` and `init.el`, and `init-vanilla.el` / `init-bundled.el`). At the top, it automatically restores `user-emacs-directory` to the original user environment, so it refers to the production `elpa/` and `mylisps/` as they are, read-only.
- __Handling of native code__: The isolated `eln-cache` is placed at the head of `native-comp-eln-load-path` (the write destination of new compilations), and the production `eln-cache` is added as the second search location. As a result, Control uses the same `.eln` as a normal startup, and Treatment runs the modules in the bundle as byte code (the difference of type D appears in the measurement as it is).
- __Complete isolation of the bundle and runtime state__: All write destinations are redirected to `ELPRELOAD_DIR=%TEMP%\...\elpreload` and `ELPRELOAD_EVAL_STATE_DIR=%TEMP%\...\emacs-state` (`auto-save-list`, `recentf`, `savehist`, `saveplace`, `bookmarks`, `tramp`). At exit, `(let ((kill-emacs-hook nil)) (kill-emacs 0))` suppresses overwriting the production history. Because `kill-emacs-hook` is not run, the desktop lock that the evaluation process acquired is released before exit. When lines are added at the head, the `lexical-binding` cookie on line 1 of the original `init.el` is kept, and the lines are inserted on the next line.
- __Remaining possibility of writes__: Because `user-init-file` is set to the production `init.el`, a Customize save or the like executed during measurement writes to the production `init.el` or `custom-file`. Ordinary startup processing does not execute it.
- __Symmetry guarantee by the zero-dependency probe__: `eval-probe.el` has zero top-level `require`, and in the pure-measurement runs of Control, neither `elpreload` nor `elpreload-diag` is loaded by even 1 byte. Even in the detailed comparison runs, `elpreload-diag` is loaded for the first time after startup completes and the hooks are removed, so the `obarray` is completely symmetric in both groups.
- __Verification of an `init.el` where it is already installed__: `elpreload-test-eval-script-existing-setup` runs the evaluation script with a description enclosed in `unless` and with CRLF line breaks.
- __Tests that use PowerShell__: 3 tests are skipped in an environment without PowerShell 7 (`pwsh` or `/tmp/elpreload_pwsh/pwsh`): `elpreload-test-eval-script-existing-setup`, `elpreload-test-eval-script-argument-errors` (invalid values of `-DisableLines` and `-ProbeChars`), and `elpreload-test-find-slow-draw-names-the-slow-form` (it substitutes a pseudo-terminal for the GUI startup and also requires the `script` command).
- __Automatic proof of non-pollution and full-phase measurement__: `elpreload-test-controlled-vanilla-vs-bundled-full-phases` in `test/elpreload-scale-test.el` automatically verifies the following for a vanilla `init.el` (0 lines + a symlinked `mylisps/` + `recentf-mode` / `savehist-mode`): a full `obarray` `diffs=0` for Control vs. Treatment, `elpreload.loaded=false` in Control, the measurement of each phase, the exclusive / inclusive time of `require` + `load`, and 0 bytes of pollution of the original `.emacs.d/`.


### Full Startup Phase Timeline and the Complete `load` / `require` Profile

The span from the end of `after-init-hook` to the start of `emacs-startup-hook` is shown in the table separately, split at the start and end of `command-line-1`. The names of the files loaded in this span and the presence of `package-quickstart.el` are also output to `report.md`. For the spans after `command-line-1`, the elapsed time and CPU time, the time of the echo area message at startup, the screen redisplay (the count and the phase where the first one occurred), and the CPU profile of the detailed run are also output. The redisplay count is counted by the calls of `pre-redisplay-function` (once per redisplay). The CPU time (`get-internal-run-time`) advances in steps of the system timer tick (about 15.6 ms on Windows), so it has no meaning for spans of several tens of ms.

A form whose drawing is slow is found with `scripts/find-slow-draw.ps1` (the actual implementation is `eval-windows.ps1 -FindSlowDraw`). The probe environment variable `ELPRELOAD_EVAL_MAX_FORMS` specifies the number of forms to run from the head of `init.el` (`elpreload-probe--keep-forms` deletes the remaining forms). 0 measures `early-init.el` only. With `-DisableLines`, the evaluation script puts `;; ` at the head of the specified lines of the copy of `init.el`. Before doing so, `elpreload-probe-check-disable-lines` (batch) checks that the line exists, that it contains code, that it is not in the middle of a string, and that the whole can be `read` after the change (the parenthesis balance). If these are not satisfied, the run stops before the measurement. With `-ProbeChars`, using the probe environment variable `ELPRELOAD_EVAL_PROBE_CHARS`, it looks up the font of each character with `internal-char-font` in `after-init-hook` (priority 99; after the ordinary hooks of `init.el` and before the first redisplay), and records the time and the family in `char-lookups` of the JSON. Without a graphical display, it records nothing. When the run is cut off, the probe sets `inhibit-startup-screen` so that the display of the startup screen does not change the path. The search starts from the measurements with the first 0 forms and with all forms, and finds by binary search the smallest number of forms that exceeds half of the increase.

To prevent the profiling load from mixing into the total startup time (actual elapsed time), the measurement is separated into 5 stages, and all phases from the start to the end of startup are output to `report.md`.

1. __Preparation (Step 1)__: It builds `preload.elc` synchronously in the `%TEMP%` isolation destination with `overlay-bundled`, and detects the old Emacs `.elc` files of the original environment.
2. __Pure startup measurement, Control (Step 2)__: With `overlay-vanilla` (`elpreload` not loaded, profiler disabled), it measures, for `Runs` runs, the total startup time (actual elapsed time), `init-time`, the 10 startup phases (process start → `early-init.el` → GUI frame / package initialization → `init.el` → `after-init-hook` → up to `command-line-1` (warnings, `*scratch*`) → `command-line-1` (of which the echo area message at startup) → up to `emacs-startup-hook` → `emacs-startup-hook` → `window-setup-hook`), and the exit overhead. The start time of `init.el` is recorded after the frame creation and immediately before the evaluation of `init.el`. If the `init.el` under measurement is interrupted by an error, the evaluation is stopped as a failure.
3. __Pure startup measurement, Treatment (Step 3)__: With `overlay-bundled` (`elpreload` ON), it measures each phase under the same conditions (including the breakdown of the `preload.elc` load time inside `init.el`).
4. __Detailed profile + full `obarray` collection (Step 4)__: With one dedicated run each, it measures from before the start of `early-init.el` the `load` and `require` (inclusive `total-ms` and net `self-ms`) and `after-load-functions` (the true total number of disk reads, including nested loads inside C), and collects the full `obarray` snapshot and `runtime-bench`.
5. __Equivalence decision and report generation (Step 5)__: After deleting the previous `diff.json`, it compares Vanilla vs. Bundled ON with `elpreload-diag-compare-cli` (an exit code other than 0 or 1 is a failure), and outputs the full-phase breakdown table, the per-category table, the top 20 slow `load` / `require`, and the equivalence decision to `report.md` / `summary.json` / `diff.json`.
