# `elpreload` Technical Specification

English | [日本語](./technical-specification_ja.md)


## Overview

`elpreload` is a package that consolidates the many Emacs Lisp files loaded at Emacs startup into a single byte-compiled file (`preload.elc`), reducing the number of file opens and the `load-path` search load, especially on Windows.
It adopts a non-invasive drop-in configuration: it is installed by adding 3 lines to `init.el`, and deleting those 3 lines restores the original normal startup from the next launch, without modifying the package directories or any existing `.el` or `.elc` files.
Its bundling and execution method is **Lazy-Thunk Bundling (format version 2)**, which provides a single disk read together with the same evaluation order and functional equivalence as a vanilla startup.


## Scope

### In Scope

- Supported Emacs: GNU Emacs 29.1 or later (no dependent packages; Emacs standard libraries only)
- Supported configurations: `package.el`, `leaf`, `use-package`, `el-get`, `auto-compile`, and user-written libraries (including direct `load` calls)
- Combination with the official `package-quickstart`: the consolidation of autoloads is left to `(setq package-quickstart t)` in `early-init.el`, and `elpreload` bundles the library bodies that are actually evaluated during startup
- Supported features: collection of startup loads, asynchronous or synchronous builds through individual caches, fast startup through lazy thunks, automatic tracking of configuration changes, saves, and package updates, abnormal-case fallbacks, and diagnostic and equivalence verification tools


### Out of Scope

- Generation and management of C-layer memory heap dumps (`dump-emacs-portable` / `.pdmp`)
- Calling `(elpreload-boot)` from `early-init.el` (to prevent running before GUI frame creation and before `package-activate-all`, which reverses the order)
- Embedding dynamic modules (`.dll`, `.so`, `.dylib`) and Native Compilation artifacts (`.eln`) into the single file
- Pre-evaluation of packages that are first lazily loaded after startup (`:defer`, unused `autoload`)
- Network communication and cloud synchronization (all processing completes on the local file system)


## Architecture and Module Structure

### File Structure and Separation of Responsibilities

To minimize the number of file opens at startup, the package is split into the following 3 files, and the startup path loads only `elpreload.el`.

- `elpreload.el`: the startup entry point (`elpreload-boot`), the single source of truth for state, constants, and error types, the lazy-thunk execution engine, the startup-only dispatch, the recording of startup loads (`elpreload--start-trace`), the `watch-dirs` check, `elpreload-rebuild-on-next-boot` and `elpreload-status`, and the `autoload` definitions for the other 2 files
- `elpreload-build.el`: generation of `manifest.eld` from the collection result, management of the individual byte-compile caches through batch subprocesses, generation of `preload.elc`, lock control, freshness verification, `elpreload-rebuild`, and `elpreload-clean` (`autoload`ed only when needed)
- `elpreload-diag.el`: bundle inspection, the startup load profiler, the runtime benchmark, and the capture, saving, and comparison of full `obarray` snapshots (`autoload`ed only when a diagnostic command runs)

The libraries loaded during startup are the 2 files `elpreload.el` (or `.elc`) and `preload.elc`. In addition, `elpreload` reads `state.eld` and calls `stat` on the configuration files (up to 8). `elpreload-build.el` is loaded when it becomes necessary after startup completes, such as at the end of collection, for a rebuild of a `stale` bundle, or for `idle-strict` verification.
`elpreload-build.el` is not loaded at the start of collection either. Loading it would remove its dependencies (`bytecomp`, `cl-lib`, `regexp-opt`) from the collection target, and the environment during collection would also differ from a normal startup.


### Overall Operation Flow

```mermaid
flowchart TD
    A["init.el calls (elpreload-boot)"] --> B{"Bypass specified, config changed,<br/>retrace, or preload.elc missing?"}
    B -- "No (VALID / STALE)" --> C["Load preload.elc once<br/>(register thunks of all modules in memory)"]
    C --> D["Attach startup-only require / load advice +<br/>.elc-only handler"]
    D --> E["Evaluate in memory at the original call site<br/>(continues until the end of after-init-hook)"]
    E --> F["Fully release advice, handler,<br/>and thunk tables at emacs-startup-hook"]
    B -- "Yes (normal startup + collection)" --> G["Record the load completion order until<br/>the end of after-init-hook with after-load-functions"]
    G --> H["Atomically save manifest.eld<br/>at emacs-startup-hook"]
    H --> I["Update individual caches in batch Emacs and<br/>atomically generate the single preload.elc"]
```


### Call Position and Invariants of the Collection Window

The call position of `(elpreload-boot)` is inside `init.el`, immediately after the OS and character-encoding settings and the package initialization, and before the heavy package settings.
Collection (registration on `after-load-functions`) starts at the time `(elpreload-boot)` is called and stops recording at the end of `after-init-hook` (depth `100`). The saving of `manifest.eld` and the start of the build take place at `emacs-startup-hook`.
The window in which the next fast startup serves modules from memory is also from `(elpreload-boot)` to the end of `after-init-hook`. Matching the collection window with the dispatch window keeps modules that would never be served out of the bundle. It also structurally prevents order reversals with environment initialization before the call point and with `package-quickstart`.
The design that extends dispatch to `emacs-startup-hook` was not adopted. It would extend the target to the processing that opens files given as command-line arguments, and the content of the bundle would change at every startup.


## Format Version 2 (Lazy-Thunk Bundling) and the `preload.elc` Structure

### Binary Top-Level Structure of `preload.elc`

`preload.elc` uses the standard `.elc` format that the C implementation of the Emacs bytecode loader can read directly, and is written from a unibyte buffer with `no-conversion`.
It consists of the following parts from the beginning of the file.

1. **`.elc` binary header**: the `;ELC<major-ver>\0\0\0\n` and the leading comment line extracted from the first cache `.elc`.
2. **Version and format verification**: it checks that `elpreload-format-version` (the integer `2`) and `emacs-version` match exactly, and signals `elpreload-incompatible-error` on a mismatch.
3. **Execution context verification**: it compares the `(system-type gui|tty)` at trace time with the current `(elpreload--current-context)`, and on a mismatch signals `elpreload-context-mismatch-error` without registering any module.
4. **Native Compilation guard**: it registers `load-file-name` in the `comp--no-native-compile` hash table to prevent runaway JIT Native Compilation of the combined `preload.elc`.
5. **Registry initialization**: it calls `(elpreload--init-registry <manifest-hash> <module-count>)` and allocates 5 in-memory hash tables (`elpreload--loaded-files`, `elpreload--feature-thunks`, `elpreload--path-thunks`, `elpreload--sans-thunks`, `elpreload--basename-thunks`).
6. **C-level `autoload` handler regular expression**: it sets a `regexp-opt` pattern, generated in advance from the set of `.elc` paths to bundle, into `elpreload--handler-regexp`.
7. **Per-module thunk registration blocks**: for each target module, it registers the compiled top-level forms as quoted data (only a module that contains `#$` sets `load-file-name` immediately before; see the next section). It does not evaluate the module body at the time of `(elpreload-boot)`.


### Handling of `#1=` Circular-Reference Labels and the `#$` Reader Token

A byte-compiled `.elc` contains circular-reference labels (`#1=` / `#1#`) for each top-level form and the `#$` token, which expands to the path of the file being read.

- **Exact resolution of `#$`**: only for a module whose body byte sequence contains the `#$` token, it emits `(setq load-file-name <loaded> load-true-file-name <true-loaded>)` immediately before registration. The Emacs reader also expands `#$` inside a quoted form to the `load-file-name` at read time, so the original path of each module is embedded exactly (the `setq` is omitted for a module that does not contain `#$`).
- **Separation of `#1=` circular references**: a module whose body byte sequence has at most 1 top-level S-expression containing `#[0-9]+=` has no namespace collision, so it is registered all at once with `(elpreload--reg ... '( <body...> ))` (an empty module with 0 top-level forms is registered with `(elpreload--reg ... nil t)`). Only a module with 2 or more top-level S-expressions containing `#[0-9]+=` is split by `elpreload-build--split-top-level-forms`; it emits `(elpreload--reg ... nil)`, followed by each S-expression as `(elpreload--rf '<slice>)` in an independent top-level read unit, and ends with `(elpreload--rf-done)`. This prevents reader namespace collisions even when multiple top-level forms reuse the same `#1=` number.


### In-Memory Thunk Structure and Startup-Only Dispatch

The thunk record of each module is represented as a 5-element vector `[loaded true-loaded lexical-p forms executed-p]`, and `elpreload--exec-thunk` evaluates it in the following order.

1. The `elpreload--in-progress` stack limits the recursion depth of the same module to the constant `elpreload-max-recursive-thunk-depth` (4, and at most `recursive-load-depth-limit`). This completes legitimate mutual `require`s such as `skk-vars` ↔ `skk` in memory while preventing infinite recursion.
2. It binds `load-file-name`, `load-true-file-name`, `load-in-progress` (`t`), and `current-load-list` (`(list loaded)`), and evaluates each element of `forms` in sequence with `(eval form lexical-p)`.
3. After the evaluation completes, it appends `(nreverse current-load-list)` to `load-history`, sets `executed-p` to `t`, and increments `elpreload--short-circuit-count`.
4. It binds `elpreload--current-mem-load` and runs `(do-after-load-evaluation loaded)`. Exceptions from user hooks are caught individually and recorded in `*elpreload-log*`, so they do not abort a normal startup.

During startup, dispatch intervenes at the original call site through the following 3 paths.

- **`require` advice (`:around`, depth `-50`)**: if the feature is already `featurep`, it records only `(require . feature)` in `current-load-list` and returns immediately. If the feature is not provided, it searches `filename` or `elpreload--feature-thunks`, runs the matching thunk, and, if the target feature is provided, performs no disk read. If the feature is not provided after running the thunk, it signals the same error as `require` (`Loading file ... failed to provide feature`) and does not re-evaluate the same file from disk.
- **`load` advice (`:around`, depth `-50`)**: `elpreload--lookup-thunk` searches in the order of exact match of an absolute path or a path starting with `~/`, extension-stripped match when `nosuffix=nil`, and unique basename match for names without a directory separator. A call that contradicts `nosuffix` or `must-suffix` is not short-circuited and is delegated to the normal `load`.
- **C-level `autoload` interception (`.elc`-only `file-name-handler-alist`)**: the C implementation `Fautoload_do_load` calls `Fload` directly without going through the Lisp `load` advice, so only `.elc` paths that match `elpreload--handler-regexp` are intercepted by `elpreload--autoload-file-handler`. The handler processes only 5 operations: `file-exists-p`, `file-readable-p`, `file-directory-p`, `file-newer-than-file-p` (so that a `.el` is not misjudged as too new when `load-prefer-newer` is enabled), and `load`. It never interferes with `file-truename` and similar operations on `.el` source files. When delegating on fallback, it temporarily removes its own entry from `file-name-handler-alist` to prevent an `fdopen` failure through the virtual `fd=-1` that `openp` produces.
- **Native-compiled callers**: `require` and `load` from functions in an `.eln` do not generate a trampoline (next section), so they do not go through either advice. Of those, only loads of paths that match the `.elc` handler regular expression are served from memory; all others are read from disk.


### Post-Startup Cleanup and Coexistence with Native Compilation

- **`after-init-hook` continuation and full release**: Emacs sets `after-init-time` immediately before running `after-init-hook`, so `elpreload--mark-after-init-start` (depth `-100`) and `elpreload--mark-after-init-end` (depth `100`) are placed in `after-init-hook`, and loads during that hook (such as `skk-preload`) are also served from thunks. `elpreload--remove-short-circuit` at `emacs-startup-hook` (depth `90`) removes and releases both advice, the `file-name-handler-alist` entry, the `after-init-hook` markers, and the thunk hash tables (if `elpreload-watch-after-save` is `nil`, it also releases `elpreload--loaded-files`). As a double guard against the hook being skipped, each advice and the handler head detect `(and after-init-time (not elpreload--in-after-init-hook))` and remove themselves.
When a function in `after-init-hook` signals an error, `elpreload--mark-after-init-end` does not run, but `normal-top-level` calls `command-line` within `unwind-protect`, so `emacs-startup-hook` still runs and `elpreload--remove-short-circuit` releases the resources.
- **Suppressing the loading of Native Compilation and trampolines**: `advice-add` / `advice-remove` of the startup-only advice runs inside `elpreload--call-without-native-comp-loading`. On Emacs 30 and later, binding `native-comp-enable-subr-trampolines` to `nil` prevents loading `comp` and generating `.eln` trampolines. On Emacs 29, `advice--add-function` runs `(require 'comp)` when adding advice to a primitive if the `native-compile` feature is present, regardless of this variable. Therefore, on Emacs 29, the value of `features` without `native-compile` is dynamically bound (the C side treats `features` as non-special, so a `defvar` is declared inside the function).


## Processing Specification by Phase

### Collection (Trace) Phase

When `elpreload-boot` enters collection mode, it registers a recording function on `after-load-functions` and removes it at the end of `after-init-hook`. At `emacs-startup-hook`, it loads `elpreload-build.el` and atomically saves `manifest.eld`.
The C implementation `Frequire` also eventually fires `after-load-functions`, so all loads after the call point are captured in the exact completion order (post-order).
From each load path, it resolves the real source (`.el` / `.el.gz`, or `.elc` if none), the provided `features`, and aliases including symbolic-link targets, and omits those that match an exclusion rule.

The exclusion rules are as follows. The matching against the constant `elpreload-default-exclude-regexps` is case-sensitive (on Windows, paths are normalized to lowercase before matching).

- Default regular expression: `package-quickstart.el` and `.elc`; `*-autoloads.el`, `.elc`, `.el.gz`, and `.elc.gz`; `*-pkg.el` and `.el.gz` (to avoid duplication with the official `package-quickstart`)
- Default regular expression: `early-init.el*`, `init.el*`, `per-init.el*`, `per-init-after.el*`, `subdirs.el*`, and `site-start.el*` (`.el` and `.elc`; to prevent recursion of configuration entries)
- Default regular expression: `elpreload.el*`, `elpreload-build.el*`, `elpreload-diag.el*`, `eval-probe.el*`, `eval-harness.el*`, `init-vanilla.el*`, and `init-bundled.el*` (to prevent self-bundling)
- Default regular expression: `*-theme.el*` (theme definitions), `*.so` / `*.dll` / `*.dylib` (dynamic modules), and `/term/*-win.el*` (terminal initialization)
- `custom-file`: excluded by matching the real path, not by a regular expression
- User specification: `elpreload-exclude-features` (provided features) and `elpreload-exclude-regexp-list` (path regular expressions). Both use only the first 64 entries. A change takes effect from the next retrace


### Build Phase

The parent process centrally manages the exclusive acquisition, timeout monitoring, and release of `build.lock`, and the child process (`emacs -Q --batch`) performs cache construction and combination.
To avoid the Windows command-line length limit, `load-path` is passed through `manifest.eld`, not as an argument.

1. It safely reads `manifest.eld` and `cache/<emacs-version>/meta.eld` (`read-circle` is `nil`). If `elpreload-rebuild` runs without a `manifest.eld`, it synthesizes one from `load-history`. In this case, it excludes the libraries preloaded (dumped) into Emacs (`preloaded-file-list`). Next, if the number of modules exceeds `elpreload-max-files` (default 500), it truncates to the first 500 and logs a warning.
2. For each module, it checks the negative cache (`no-byte-compile`), the freshness of the existing cache, and the `;ELC<major-ver>` magic, and runs `byte-compile-file` through a temporary file only when no cache exists.
   - It records the files loaded during compilation (`after-load-functions`) in `:dependencies` of `meta.eld`. If even one of them has a changed mtime or size, or has disappeared, it discards all caches and recompiles. The worker compiles sequentially in 1 process, and macros loaded earlier also take effect for later files, so dependencies are not tracked per file.
   - The record keeps the state at the first time, and changes during the build are detected by the next build. The records for the reused caches are carried over.
   - A `meta.eld` without `:dependencies`, and a cache record without `:unresolved` (both are build results of versions that do not hold this record), are recompiled without being reused. This is because dependencies and macro calls cannot be determined.
   - At compile time, it forces `byte-compile-dynamic-docstrings` to `nil`, preventing `#@` offset references from being generated even when a file-local variable specifies `t`.
   - If the mtime or size of the source changes before and after compilation (TOCTOU), it recompiles only once, and records `stale` if it changes again.
   - A module that has no source and only an existing `.elc` is adopted only when the `;ELC<major-ver>` match and the absence of `#@` dynamic docstrings can be confirmed.
3. **Exclusion of files that call undefined macros**: the worker runs with `emacs -Q`, so it compiles an unknown macro as a function call. It records the names, undefined in the worker, that pass through `byte-compile-normal-call` during compilation (`:unresolved` of `meta.eld`), and a file that has a name included in `:macros` of `manifest.eld` (the macro names of the session that was collected) is not put into the bundle. That file is loaded from disk as usual at startup, so it expands the same way as before installation. A compilation that itself fails because of a macro is treated the same way and is not counted in the failure ratio. An excluded module remains in `manifest.eld` as `:excluded macro` and is judged again at the next rebuild. `:macro-excluded` in the build result shows the file and names, and is recorded in `*elpreload-log*`.
   - A `manifest.eld` without `:macros` (the collection result of a version that does not have this judgment) is not excluded. The judgment becomes effective after a retrace (`elpreload-rebuild-on-next-boot`).
   - A module outside compilation (an `.elc` without a source) is not judged, because it is the same bytecode as before installation.
   - The method of matching against a list was adopted, and the method of making the worker load the defining libraries was not adopted. Loading the user's libraries involves side effects.
4. If the number of compilation targets is 0, or the failure ratio (the number of compilation errors ÷ the number of targets excluding exclusions and `no-byte-compile`) exceeds `elpreload-max-failure-ratio` (default 0.10), it aborts the build with `elpreload-build-error` and preserves the existing `preload.elc`.
5. It combines the valid caches into a temporary file in completion order, verifies the leading `;ELC<major-ver>` and non-emptiness, and then atomically replaces `preload.elc` → `manifest.eld` → `meta.eld` → `state.eld` in this order.
6. It cleans up the unreferenced old caches and orphaned temporary files, and always releases `build.lock` through `unwind-protect` / the sentinel of the parent process.


### Fast Boot Phase and Update Tracking

When `elpreload-boot` is called after startup has completed (`after-init-time` is already set), it records the call in `*elpreload-log*`, returns `nil`, and changes no state, counter, or hook. Re-reading `init.el` is an example. At this point dispatch cannot be attached, and collection would not complete even if it started.
During startup, it makes branch decisions in the following order.

1. If an emergency bypass applies (`EMACS_NO_PRELOAD` is non-empty and not `"0"`, or `elpreload-bypass-predicate` is non-`nil`), it immediately moves to a normal startup.
2. If the safety-boundary verification of `elpreload-directory` fails, it issues a warning and moves to a normal startup.
3. If `preload.elc` is missing or is a symbolic link; the persistent state is `broken` or `retrace`; a change in the mtime or size of a configuration file is detected while `elpreload-auto-retrace-on-config-change` is enabled; or, in `watch-dirs` mode, any of `elpreload-watch-paths` (the first 8) is newer than `preload.elc`, it enters normal startup + collection mode (when `watch-dirs` detects a change, it sets the state to `stale`). The mtime of a directory changes only when entries are added, removed, or renamed, so specify files to detect edits.
4. In all other cases, it temporarily raises `gc-cons-threshold` to at least 64 MiB, and runs `(load bundle-file nil t t)` while protecting `load-file-name`, `load-true-file-name`, and `current-load-list` with `unwind-protect` (it does not change `file-name-handler-alist`).
5. When the load succeeds, it attaches the startup dispatch and `after-save-hook`. The idle verification of `idle-strict` mode, and the debounced rebuild when the persistent state is `stale` and `elpreload-auto-rebuild-on-stale` is non-`nil`, are scheduled at the first idle time (because `elpreload-build.el` is not loaded during startup).

Update detection after startup consists of the following 2 mechanisms (setting both to `nil` reduces the resident post-startup hooks to zero).

- **Package manager integration (`elpreload-hook-package-managers`, default `t`)**: it attaches lazily with `eval-after-load`, and moves the persistent state to `retrace` on updates by `package.el` (only when `package-alist` changed before and after running `package-install`, `package-upgrade`, `package-delete`, or `package-vc-install`) and by `el-get` (`el-get-install`, `el-get-update`, `el-get-remove`). It uses `retrace`, not `stale`, to prevent an old manifest from sticking after versioned ELPA directories are replaced.
- **File save detection (`elpreload-watch-after-save`, default `t`)**: when the saved path (and its `file-truename`) is contained in `elpreload--loaded-files` at `after-save-hook`, it persists `stale` and schedules an asynchronous rebuild after a debounce (2.0 seconds). Only saves in a session that loaded `preload.elc` are detected, and edits outside Emacs are reflected by `idle-strict` or a manual rebuild. If a save occurs while an asynchronous build is running, it treats the state as `stale` after the build ends and schedules a rebuild (because the running build may have read an old source).
- **Limit on automatic build attempts**: failures of automatic builds (the build after collection and the debounced rebuild of `stale`) are counted per manifest hash, and stop at the constant `elpreload-max-auto-rebuild-attempts` (3 times) for the same hash. When the hash changes (the collection result changes, for example through a configuration change), the count restarts from 0, and a success resets it to 0. Failures of a manual `elpreload-rebuild` are not counted.


## Public Interface and Data Schema

### Error Types, States, and Freshness Modes

- **Error type hierarchy (`define-error`)**:
  - `elpreload-error` (base error)
  - `elpreload-incompatible-error`: format version or `emacs-version` mismatch
  - `elpreload-context-mismatch-error`: execution context (`system-type` or GUI / TTY) mismatch
  - `elpreload-unsafe-directory-error`: violation of the `elpreload-directory` safety boundary
  - `elpreload-lock-error`: failure to acquire `build.lock`, or a conflict
  - `elpreload-build-error`: build abort (0 targets, failure ratio exceeded, abnormal subprocess termination)
- **Bundle states (`elpreload-valid-states`)**: `missing`, `valid`, `stale`, `retrace`, `building`, `broken`
- **Freshness verification modes (`elpreload-valid-freshness-modes`)**: `manual` (default, no source inspection), `watch-dirs` (calls `stat` on the first 8 entries of `elpreload-watch-paths` at startup), and `idle-strict` (checks all sources with `while-no-input` after 10 seconds idle following startup). In every mode, if `elpreload-auto-retrace-on-config-change` is non-`nil`, it calls `stat` on the configuration files at startup


### Persistent File Structure and Schema

Generated files stay within `elpreload-directory` (default `(locate-user-emacs-file "elpreload/")`), and the original package directories and `init.el` are never modified (except when the destination of `elpreload-diag-write-snapshot` is changed).

- `preload.elc`: the combined single bytecode file (the corresponding `preload.el` is not generated, to prevent unnecessary firing of `auto-compile-on-load-mode`)
- `preload.elc.broken`: a corrupted bundle moved aside after a load failure
- `state.eld`: persistent state plist (`:format-version`, `:state`, `:updated-at`, `:manifest-hash`, `:config-stats`, `:auto-rebuild-attempts`, `:last-error`)
- `manifest.eld`: trace result plist (`:format-version`, `:emacs-version`, `:context`, `:config-stats`, `:manifest-hash`, `:load-path`, `:macros`, `:modules` (each element has `:source`, `:loaded`, `:aliases`, `:features`, `:mtime`, `:size`, and `:excluded` when excluded))
- `cache/<emacs-version>/<sha1>.elc`: an individual byte-compile cache separated by Emacs version (the file name is the 40-character SHA-1 of the normalized path)
- `cache/<emacs-version>/meta.eld`: build metadata and negative-cache plist (`:format-version`, `:emacs-version`, `:entries` (normalized path → `:mtime`, `:size`, `:status`, `:unresolved`), `:dependencies` (loaded file → `:mtime`, `:size`). An entry without `:unresolved`, and every entry of a `meta.eld` without `:dependencies`, are recompiled)
- `build.lock`: plist for exclusion between concurrent builds (`:pid`, `:created-at`, `:host`)
- `build.lock.stale.<pid>.<n>`: the name a stale lock is moved to when it is reclaimed (normally deleted immediately afterward)
- `*.tmp.<pid>.<n>`: temporary files for atomic replacement. They remain when a build child process is forcibly terminated, and are deleted by a build after the timeout (`elpreload-build-timeout-seconds`) has passed, or by `elpreload-clean`
- `snapshot.eld`: the default destination of `elpreload-diag-write-snapshot` (not deleted by `elpreload-clean`)


### Main Custom Variables, Constants, and Environment Variables

- **Custom variables (scale and time)**: `elpreload-directory`, `elpreload-max-files` (500), `elpreload-max-file-bytes` (10 MiB), `elpreload-build-timeout-seconds` (300 seconds), `elpreload-max-failure-ratio` (0.10), `elpreload-idle-check-delay` (10 seconds)
- **Custom variables (freshness, exclusion, automatic tracking, bypass)**: `elpreload-freshness-mode` (`manual`), `elpreload-watch-paths` (`nil`), `elpreload-exclude-features`, `elpreload-exclude-regexp-list`, `elpreload-bypass-predicate`, `elpreload-auto-build-on-trace` (`t`), `elpreload-auto-rebuild-on-stale` (`t`), `elpreload-auto-retrace-on-config-change` (`t`), `elpreload-config-files` (when set, replaces the automatically detected list), `elpreload-watch-after-save` (`t`), `elpreload-hook-package-managers` (`t`)
- **Constants (not customizable)**: `elpreload-max-exclude-entries` (64), `elpreload-max-watch-paths` (8), `elpreload-max-config-files` (8), `elpreload-log-max-lines` (2,000 lines, `*elpreload-log*`), `elpreload-rename-retry-count` (3 times), `elpreload-rename-retry-interval` (0.2 seconds), `elpreload-max-auto-rebuild-attempts` (3 times), `elpreload-rebuild-debounce-seconds` (2.0 seconds), `elpreload-lock-future-skew-seconds` (60 seconds), `elpreload-startup-cleanup-hook-depth` (90), `elpreload-max-recursive-thunk-depth` (4)
- **Environment variables**:
  - `EMACS_NO_PRELOAD`: a one-shot emergency bypass when non-empty and not `"0"`
  - `ELPRELOAD_DIR`: a temporary override of `elpreload-directory` (for the evaluation harness and tests)
  - `ELPRELOAD_EVAL_BUILD`: when `"1"`, suppresses the automatic asynchronous build at trace or stale time (for controlled experiments)
  - `ELPRELOAD_DIAG_PROFILE`: when `"1"`, automatically enables `elpreload-diag-enable-startup-profiler`
  - `ELPRELOAD_MAX_FILES`, `ELPRELOAD_MAX_FILE_BYTES`, `ELPRELOAD_MAX_FAILURE_RATIO`: the parent process passes the configured values to the build child process (users do not set them)
  - `ELPRELOAD_BASE_SNAP`, `ELPRELOAD_BUNDLED_SNAP`, `ELPRELOAD_DIFF_JSON`, `ELPRELOAD_STRICT_HOOK_ORDER`: the inputs, output, and judgment method of `elpreload-diag-compare-cli`
  - `ELPRELOAD_EVAL_*`, `ELPRELOAD_LIB_DIR`: `scripts/eval-windows.ps1` passes them to the child process for evaluation (`scripts/eval-probe.el` reads them)
  - `ELPRELOAD_TEST_DOTFILES`: the location of the test fixture that uses a copy of the real configuration
- The advice for update detection on package managers is registered before the `EMACS_NO_PRELOAD` check. Therefore, the scheduling of `retrace` on updates works even during a bypass


### Public Commands

- **Basic operation (`elpreload.el` / `elpreload-build.el`)**:
  - `elpreload-boot`: startup initialization entry point (non-interactive)
  - `M-x elpreload-rebuild-on-next-boot`: schedules a normal startup + retrace + rebuild at the next startup (`retrace`)
  - `M-x elpreload-rebuild`: rebuilds the bundle (the prefix argument `C-u` runs it synchronously)
  - `M-x elpreload-status`: displays the current state, module count, load time, short-circuit count, and skip count
  - `M-x elpreload-clean`: safely deletes the artifacts and caches under `elpreload-directory` (refused while `building` or while a live lock exists)
- **Diagnostics and equivalence verification (`elpreload-diag.el`)**:
  - `M-x elpreload-diag-inspect-bundle`: displays the bundle metadata and module list in `*elpreload-inspect*`
  - `M-x elpreload-diag-runtime-bench`: measures the runtime processing speed and displays it in the echo area
  - `M-x elpreload-diag-capture-snapshot`: captures the session state and displays a summary in `*elpreload-snapshot*` (the return value is a plist)
  - `M-x elpreload-diag-write-snapshot`: saves a snapshot to the specified path (default `~/.emacs.d/elpreload/snapshot.eld`)
  - `M-x elpreload-diag-compare-files`: compares 2 `.eld` snapshots and displays the differences and speed ratios in `*elpreload-diff*`


## State Transitions, Concurrency Control, and Abnormal-Case Specification

### Bundle State Transition Table

| Current state  | Event                                     | Next state             | Main side effects                                       |
|----------------|-------------------------------------------|------------------------|---------------------------------------------------------|
| `missing`      | Startup                                   | `missing` (collecting) | Start trace, save `manifest.eld`                        |
| `missing`      | Build start                               | `building`             | Create `build.lock`                                     |
| `valid`        | Startup (normal load)                     | `valid`                | Register thunks, attach startup dispatch                |
| `valid`        | Startup (context mismatch)                | `valid`                | Non-destructive fallback (no quarantine/collection)     |
| `valid`        | Startup (update detected by `watch-dirs`) | `stale` (collecting)   | Normal startup + retrace + automatic rebuild            |
| `valid`        | Startup (configuration change detected)   | `missing` (collecting) | Normal startup + retrace + automatic rebuild            |
| `valid`        | Startup (version mismatch / load error)   | `broken`               | Quarantine as `.broken`, no collection, normal startup  |
| `valid`        | Save detected, freshness mismatch         | `stale`                | Update `state.eld`, debounced rebuild                   |
| `valid`        | Next-boot rebuild request, package update | `retrace`              | Update `state.eld`, keep old `preload.elc`              |
| `retrace`      | Startup                                   | `missing` (collecting) | Normal startup + retrace + automatic rebuild            |
| `stale`        | Startup (`manual` / `idle-strict`)        | `stale`                | Load old `preload.elc`, schedule rebuild                |
| `broken`       | Startup                                   | `missing` (collecting) | Already quarantined: normal startup + retrace           |
| `building`     | Build succeeded                           | `valid`                | Replace canonical files, release `build.lock`           |
| `building`     | Build succeeded (source changed)          | `stale`                | Replace canonical files, schedule next rebuild          |
| `building`     | Save detected during async build          | `building`             | Mark `stale` after it ends and schedule rebuild         |
| `building`     | Failure, timeout, `C-g`                   | Previous state         | Delete temporary files and lock, keep old `preload.elc` |
| `building`     | `elpreload-rebuild` / `clean`             | `building`             | Refused (prevents duplicate runs and destruction)       |
| Not `building` | `elpreload-clean`                         | `missing`              | Delete canonical/quarantined files, caches; stop timers |

The states in the table are the values of `state.eld`. In a session that started normally because of a context mismatch, `state.eld` remains `valid`, and the in-session `elpreload--state` (shown by `elpreload-status`) is the initial value `missing`.


### Concurrency Control and Windows File-Lock Countermeasures

- **Exclusive lock and stale-lock reclamation**: `build.lock` is created in the exclusive mode (`excl`) of `write-region`. Acquisition is refused if the existing lock is on the same host, its PID is alive in `list-system-processes`, it is within the timeout (`elpreload-build-timeout-seconds`), and it is not a future time (more than the current time + 60 seconds). A lock from a different host is treated as stale only after the timeout has passed. A stale lock is atomically moved to a unique name with `rename-file` and then deleted, which prevents TOCTOU races.
- **Child process management and safe termination on `C-g`**: `process-query-on-exit-flag` of the batch child process is `nil`. On `C-g` or abnormal termination during a synchronous build, `unwind-protect` always stops the child process and releases the lock. `C-g` (`quit`) is caught, the previous state is restored in `state.eld` and recorded in `:last-error`, and then the quit is re-signaled. The temporary files of a forcibly terminated child process are deleted by a build after the timeout has passed or by `elpreload-clean`.
- **Windows file locks and path normalization**: when `rename-file` fails because another process is reading `preload.elc`, it retries at 0.2-second intervals up to 3 times (`elpreload--rename-with-retry`). Path comparison converts backslashes to `/` on Windows and lowercases the whole path (the `.elc` handler regular expression registers both uppercase and lowercase drive letters). Individual cache file names are 40-character SHA-1 values, which avoids exceeding the Windows `MAX_PATH`.


### Boundary Validation of External Input and Safety Boundaries

- **Safety boundary of `elpreload-directory`**: before reading, deleting, or writing, `elpreload--safe-directory-p` verifies it and rejects a root (`/`, a drive root), `$HOME`, `user-emacs-directory` itself, a symbolic link, a non-writable directory, and a directory owned by another user (except on Windows). A directory of another user (such as under `/tmp`) is rejected so that a `preload.elc` placed there is not loaded.
- **Boundary validation of setting values**: numeric limits, seconds, the failure ratio, and the freshness mode are validated for type, range, NaN, and infinity before use, and an invalid value falls back to the default with a warning. A syntax error in an exclusion regular expression (`invalid-regexp`) ignores only that entry, and when more than 64 entries are given, only the first 64 are applied.
- **Safe reading of data files**: `state.eld`, `manifest.eld`, `meta.eld`, `build.lock`, and snapshots are read with `read-circle` bound to `nil`, and empty, corrupted, or unexpected-type content is handled on the safe side.
- **User-facing error output**: the echo area and warnings show only a summary, and the details (paths, exception details, subprocess output) are collected in `*elpreload-log*` (up to 2,000 lines).


### Failure Classification and Abnormal-Case Behavior

- **Isolation (skip only the affected file and continue the build)**: a byte-compile error of an individual `.el`, `no-byte-compile: t`, exceeding 10 MiB, a missing or unreadable file, and an `.elc` that has no source and either contains `#@` or has a version mismatch.
- **Non-destructive fallback (no quarantine, no state change, no collection)**: `elpreload-context-mismatch-error` (starting a GUI-generated bundle in a TTY, or sharing across different OSes).
- **Destructive-isolation fallback (quarantine as `.broken` + suppress collection, then normal startup)**: `elpreload-incompatible-error` or any exception during the load of `preload.elc`. Collection is not started in that startup, so that an incorrect `manifest.eld` is not created from a partially loaded, incomplete environment.
- **Continue (log only)**: a failure of idle freshness verification, an exception from a user hook inside `do-after-load-evaluation`, and a lock conflict or timeout of an asynchronous build.
- **Build abort (preserve the old `preload.elc`)**: 0 targets, a failure ratio above 10%, insufficient disk space or write permission, a failure to start the child process or a non-zero exit, and a failure of temporary-file verification.


## Known Limitations

- **Macros loaded after startup completes**: `:macros` is the list at the time the collected startup completed. A file that uses, inside a function and without `require`, a macro whose defining library is not yet loaded at that time cannot be detected, and results in `invalid-function` at call time.
- **Changes to libraries used only at compile time**: the startup freshness check targets the modules of the bundle. A change to a library that is not loaded at startup (for example, one used only through `eval-when-compile`) is not detected automatically and is reflected at the next rebuild.
- **Modules in the bundle run as bytecode**: the combined `preload.elc` is excluded from JIT Native Compilation.


## Main Design Decisions and Alternatives Considered

### Main Design Decisions and Rationale

- **Lazy-Thunk Bundling (format version 2)**: it expands the bytecode of all modules with a single disk read while deferring evaluation to the original call site, which fundamentally eliminates dependence on variables set midway through `init.el` and deviations in hook registration order, without an exception list.
- **3-file structure (only `elpreload.el` is loaded at startup)**: it separates the build and diagnostic features through `autoload` to minimize disk I/O and memory use during a normal startup.
- **`.elc`-only `file-name-handler-alist` interception**: it reliably intercepts the C implementation `Fautoload_do_load` from the Lisp layer without breaking the standard behavior of `file-truename` and similar operations on `.el` sources.
- **`after-init-hook` continuation and full release at `emacs-startup-hook`**: it includes heavy libraries lazily loaded inside `after-init-hook` (such as `skk-preload`) in the accelerated targets, while leaving no advice, handler, or thunk table in the normal editing path after startup completes.
- **Non-destructive fallback on context mismatch**: it prevents a valid GUI bundle from being mistakenly quarantined as `.broken` in a user environment that uses both GUI and `emacs -nw` with the same home directory.


### Alternatives Considered and Reasons for Rejection

- **C-layer portable dump (`dump-emacs-portable` / `.pdmp`)**: startup is the fastest, but it is rejected because managing the Emacs executable and the `.pdmp` argument, keeping consistency with GUI resources and network state, and re-dumping for every package update are heavy, and it does not satisfy the non-invasive drop-in requirement.
- **Bulk eager evaluation (v1 format)**: the method of evaluating all modules immediately at the time of `(elpreload-boot)` is simple to implement, but it is replaced by the v2 lazy-thunk method because a manual exclusion list grows to cope with packages that depend on variables set late in `init.el` and with deviations in hook order.
- **Re-byte-compiling the single file after combining sources**: it is rejected because per-file `lexical-binding`, `eval-when-compile`, and file-local variables are mixed and break the semantics when combined, and the method of combining `.elc` files without conversion after individual cache compilation is adopted.
- **Directly rewriting the `.elc` in the original package directories**: it is rejected because restoring the original state at uninstall is difficult and it conflicts with package managers, and all artifacts are isolated under `elpreload-directory`.


## References

- Test design and evaluation policy for functional equivalence: [testing-and-equivalence.md](./testing-and-equivalence.md)
- Package overview and usage (English): [README.md](../README.md)
- Package overview and usage (Japanese): [README_ja.md](../README_ja.md)
