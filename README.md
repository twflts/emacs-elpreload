# elpreload

English | [日本語](./README_ja.md)

__elpreload__ is an Emacs Lisp package that makes Emacs start faster.

It consolidates Emacs Lisp libraries loaded during startup into a single byte-compiled file (`preload.elc`) to reduce the number of file opens and the startup time. Because it cuts a large number of file loads in a short time, it speeds up startup especially on Windows.

You enable it by adding three lines to `init.el`, and removing those three lines returns to a normal startup from the next launch. It does not modify your existing packages or `.el` / `.elc` files, affects nothing but startup speed, and leaves no other trace in your environment.


## Requirements

- GNU Emacs 29.1 or later (evaluated on Windows with GNU Emacs 31.1 GUI; ERT suites pass on Linux with GNU Emacs 29.3, 30.2, and 31.1)
- Zero external dependencies (built-in Emacs libraries only)


## Startup Challenges on Windows and How elpreload Speeds Them Up

Emacs's standard Portable Dumper (`emacs.pdmp`) contains only the core libraries built at build time, not packages under `elpa/` or personal libraries. A normal startup therefore has Emacs's single thread search for, open, and read hundreds of files __sequentially, one at a time__.

On Windows, three factors combine and make this per-file loading a major startup bottleneck:

- __`load-path` × suffix probing__: Each `require` / `load` scans `load-path` directories across multiple suffixes (`.elc`, `.elc.gz`, `.el`, `.el.gz`).
- __Windows minifilter stack and synchronous AV scanning__: Every file open on a standard NTFS volume passes through `FltMgr.sys` minifilters and synchronous Microsoft Defender real-time scanning ("Open now, scan now").
- __Per-file `.eln` DLL loading__: Even with Native Compilation, `.eln` units are loaded individually as Windows DLLs (`LoadLibraryW`).

`elpreload` bundles the libraries loaded at startup into a single `preload.elc` in advance, reduces the disk read to one, and then switches the following `require`, `load`, and `autoload` calls to in-memory evaluation of each module's thunk at its original call site (zero extra disk I/O).

```mermaid
sequenceDiagram
    participant Init as init.el
    participant Emacs as Emacs Lisp/C
    participant Win as Windows FltMgr / Defender
    participant Disk as NTFS Disk

    rect rgba(220, 80, 80, 0.08)
        Note over Init,Disk: Without elpreload — hundreds of files loaded sequentially from disk
        loop For each startup library (N files, sequentially)
            Init->>Emacs: require / load / autoload
            Emacs->>Win: Probe load-path x suffixes & open .elc / .el / .eln
            Win->>Win: Minifilter callbacks + sync AV scan (per file)
            Win->>Disk: Read individual file / LoadLibraryW (.eln)
            Disk-->>Emacs: File contents
            Emacs-->>Init: Evaluate forms & proceed to next
        end
    end

    rect rgba(60, 180, 100, 0.08)
        Note over Init,Disk: With elpreload — single bundled preload.elc read once + in-memory evaluation
        Init->>Emacs: (elpreload-boot)
        Emacs->>Win: Open single preload.elc (once)
        Win->>Win: Minifilter + sync AV scan (once)
        Win->>Disk: Read preload.elc (once)
        Disk-->>Emacs: Register all module thunks in RAM
        loop For each startup library (original order, zero disk I/O)
            Init->>Emacs: require / load / autoload
            Emacs->>Emacs: Evaluate preloaded thunk in RAM
            Emacs-->>Init: Return immediately
        end
    end
```

For the full technical breakdown and detailed sequence diagrams, see [docs/windows-startup-bottleneck.md](./docs/windows-startup-bottleneck.md).


## Benchmark Sample

Controlled A/B benchmark results on a real Windows GUI configuration comparing Vanilla (unmodified `init.el`, 0 lines added) against `elpreload` (3 drop-in lines added via an isolated `%TEMP%` overlay using `scripts/eval-windows.ps1`).


### Measurement Conditions

- __Environment__: Windows, GNU Emacs 31.1 GUI (Native Compilation enabled, `package-quickstart` ON)
- __Configuration scale__: 104 `load-path` entries (including 73 `elpa/` package directories such as `leaf`, `el-get`, `ddskk`, `treemacs`, `magit`, `consult`, and `markdown-mode`, plus personal libraries)
- __Bundle__: `preload.elc` 8.46 MB (233 bundled modules: 106 Emacs stdlib, 77 `elpa/`, 50 personal libraries)
- __Runs__: 1 warmup + 5 pure timing launches per condition (warm 2nd+ startups after `preload.elc` build), measured on 2026-12-09


### Results

| Metric                          |    Vanilla (0 lines) |                   elpreload (3 lines) |             Change |
|---------------------------------|---------------------:|--------------------------------------:|-------------------:|
| Total startup (elapsed, median) |           1,554.3 ms |                            1,115.9 ms | -438.4 ms (-28.2%) |
| Total startup (min / max)       | 1,550.0 / 1,571.4 ms |                  1,103.4 / 1,140.5 ms |                  - |
| `emacs-init-time` median        |           1,284.4 ms |                              857.4 ms | -427.0 ms (-33.2%) |
| `init.el` phase median          |           1,175.8 ms | 748.8 ms (incl. 167.2 ms bundle load) | -427.0 ms (-36.3%) |
| Real disk loads (`after-load`)  |                  271 |              25 (245 short-circuited) |      -246 (-90.8%) |
| Startup GC count / elapsed      |          2 / 0.017 s |                           2 / 0.017 s |                  0 |


### Prerequisites and Notes

- __Applies to 2nd+ startups__: The first startup boots normally while tracing and building `preload.elc` in the background; the speedup takes effect from the next launch.
- __Effect depends on environment and config size__: Gains are largest on Windows with many packages loaded between `(elpreload-boot)` and the end of `after-init-hook`. See the next section for cases with little gain or a slower startup.
- __Short-circuit count__: The number of times a module was executed from memory. A repeated `load` of the same file executes it again, and modules not requested during startup are never executed, so it differs from the bundled module count (233).
- __Remaining disk loads (25)__: Loads occurring before `(elpreload-boot)` (`early-init.el`, Emacs core initialization, loading `package-quickstart`) and intentionally excluded files remain normal disk reads. This measurement has `package-quickstart` ON. With it OFF, the `elpa/` autoload reads are added, so `(setq package-quickstart t)` in `early-init.el` reduces those as well.
- __Post-startup runtime speed__: Core micro-benchmarks remained essentially unchanged (ON / Vanilla ratios: 0.95–1.07× for `list-map`, `regexp-match`, `hash-lookup`, `path-expand`, and `s-replace`). The `dash` filter is 1.27×, because the bundled code runs as byte code instead of `.eln`. Libraries that rely heavily on `.eln` native code for hot runtime loops can be kept out of `preload.elc` via `elpreload-exclude-features`.


### When It Does Not Help, or Makes Startup Slower

`elpreload` shortens only the time spent reading files between `(elpreload-boot)` and the end of `after-init-hook`. In the cases below the gain is small, and startup can even become slower than without it.

- __Few files are loaded at startup__: The work of `elpreload` outweighs the saving, so startup gets slower.
- __Startup time is mostly not file reading__: Screen drawing, computation in `init.el`, and waits on processes or the network stay.
- __Loads fall outside the window__: `early-init.el`, package activation, lines before `(elpreload-boot)`, and loads after `after-init-hook` stay.
- __File reading is already fast__: Gains are small on Linux or macOS; the faster the plain startup, the smaller the gain.
- __Poor position in `init.el`__: A late call covers less; placed before code that clears `file-name-handler-alist`, fewer loads are short-circuited.
- __Startups that are not accelerated__: The first startup, retracing after a configuration change, and switching between GUI and TTY run at normal speed.
- __Bundled code computes a lot__: It runs as byte code instead of `.eln`, so it is slower during and after startup.


#### Measured Examples

Windows, GNU Emacs 31.1 GUI, medians of 5 runs on 2026-12-09.

| Configuration                         |   Without | With `elpreload` | Change |
|---------------------------------------|----------:|-----------------:|-------:|
| 233 modules                           | 1554.3 ms |        1115.9 ms | -28.2% |
| 7 modules (minimal, no user settings) |  420.8 ms |         451.2 ms |  +7.2% |

- In the minimal configuration, garbage collections rose from 9 to 12 (about 26 ms), and loading `elpreload` itself was added (about 12 ms, not byte-compiled).
- The 233-module configuration once spent about 280 ms drawing the screen at the end of startup, with or without `elpreload`. The cause was the first use of a font by a symbol character in `init.el`, which `elpreload` does not cover.
- In that configuration, a `dash` benchmark after startup took 1.27 times as long. Libraries that compute a lot can be excluded with `elpreload-exclude-features`.

Measure your own configuration with `scripts/eval-windows.ps1` (see the diagnostics section). If startup does not get shorter, remove the lines added to `init.el`.


## Installation

### 1. Place the Files

Place `elpreload.el`, `elpreload-build.el`, and `elpreload-diag.el` in a __dedicated directory__ (for example, `~/.emacs.d/site-lisp/elpreload/`).

Do not place them directly inside a directory that your `init.el` bulk-loads at startup (such as via `file-expand-wildcards`); doing so eagerly loads the lazily autoloaded `elpreload-build.el` and `elpreload-diag.el` on every launch and reduces the speedup. (Package managers such as MELPA install packages into dedicated directories automatically.)

To update, replace the files in the directory that `load-path` in `init.el` points to, and delete any old `elpreload*.elc` there. Extra copies elsewhere can make an old version win by `load-path` order, or get loaded twice by a bulk load.


### 2. Add Three Lines to `init.el` (Required)

Add the following lines to __`init.el`__ (not `early-init.el`):

```elisp
;; init.el
;; 1. Basic setup (user-emacs-directory, OS/coding settings, package-archives)
;;    If your init.el calls (package-initialize), keep it above this block.

;; 2. Activate elpreload RIGHT HERE (before package declarations and personal loads)
(add-to-list 'load-path (expand-file-name "site-lisp/elpreload" user-emacs-directory))
(require 'elpreload)
;; Set any `elpreload-*' customization options before `(elpreload-boot)'.
(elpreload-boot)

;; 3. Package declarations (leaf / use-package) and personal libraries
;;    Loads from here until the end of `after-init-hook' are accelerated.
```

Where to place this block in `init.el`:

- __If your `init.el` calls `(package-initialize)` (or bootstraps a package manager)__: Place the three lines __immediately after__ package initialization and __immediately before__ your `leaf` / `use-package` declarations and personal library loads.
- __If your `init.el` has no `(package-initialize)`__: Emacs 27.1+ initializes `package.el` automatically before `init.el` (unless `package-enable-at-startup` is `nil`), so place the three lines __near the top of `init.el`__, right after basic OS/coding/path setup and right before package declarations or `require` / `load` calls.
- __Why not `early-init.el`?__ `early-init.el` runs before GUI frame creation and `package-activate-all`; calling `(elpreload-boot)` there can disturb initialization order and runs before `package.el` populates `load-path`.
- __What if it is placed later in `init.el`?__ `elpreload` serves libraries from memory only for loads _between_ `(elpreload-boot)` and the end of `after-init-hook`, and traces the same window. Placing it later is safe, but fewer libraries will be bundled and the speedup will be smaller.
- __If `init.el` temporarily sets `file-name-handler-alist` to `nil`__: Place the lines __after__ the code that saves and clears it. Placed before, the `elpreload` handler is disabled (fewer short circuits) and also stays in the saved variable.


### 3. Combine with `package-quickstart` in `early-init.el` (Optional, Recommended)

To also consolidate `elpa/` package autoloads into a single file, add the following line to __`early-init.el`__ (a separate file from `init.el`):

```elisp
;; early-init.el
(setq package-quickstart t)
```

After adding this line, run `M-x package-quickstart-refresh` once. Without `package-quickstart.el`, Emacs loads `package.el` and its dependencies before `init.el`, where `elpreload` cannot accelerate them. The generated file contains absolute paths, so do not share it between machines.

A `(package-initialize)` call in `init.el` is normally unnecessary on Emacs 27 and later, because packages are already activated at startup; calling it reads every package description and the archive lists again. Guarding it with `(unless (bound-and-true-p package--initialized) ...)` does not skip it: activation at startup does not set that variable.


### 4. First Launch and Verification

1. __Launch Emacs once__: Emacs boots normally while recording startup-loaded libraries, then starts building `preload.elc` in the background when startup completes (`emacs-startup-hook`). `M-x elpreload-rebuild` is refused while that build runs; failures are logged to `*elpreload-log*`.
2. __Restart Emacs__: From the second launch onward, `elpreload` reads `preload.elc` once into memory and evaluates each module's thunk at its original `require`, `load`, or `autoload` call site (Lazy-Thunk Bundling), preserving mid-`init.el` variable settings and hook order identically to a vanilla startup.
3. __Verify status__: Run `M-x elpreload-status` and confirm that the state is `valid` with a non-zero bundled module count and short-circuit count.


### Special Configuration Note (`eval-and-compile`)

If you byte-compile `init.el` and place the setup inside an `(eval-and-compile ...)` block, wrap it with `(unless (bound-and-true-p byte-compile-current-file) ...)` or move it outside the block so `elpreload-boot` does not run during byte-compilation:

```elisp
(unless (bound-and-true-p byte-compile-current-file)
  (add-to-list 'load-path (expand-file-name "site-lisp/elpreload" user-emacs-directory))
  (require 'elpreload)
  (elpreload-boot))
```

The evaluation script `scripts/eval-windows.ps1` recognizes a setup, at any nesting depth, when `(require 'elpreload)` and `(elpreload-boot)` are written literally as above. It does not recognize loading through `:require` of `leaf` or `use-package`; elpreload then gets loaded in the vanilla run as well.


## Uninstall and Emergency Bypass

Uninstalling `elpreload` and bypassing it to restore a vanilla startup use __the exact same minimal step__: delete or comment out the three lines added to `init.el`. Because original `.el` / `.elc` files and package directories are never modified, Emacs returns immediately to normal startup on the next launch.

- __Uninstall or disable (standard procedure)__: Delete or comment out the three lines in `init.el`.
- __Also remove generated cache files__: Run `M-x elpreload-clean` before removing the three lines, then delete the now-empty `elpreload-directory` (default `~/.emacs.d/elpreload/`) manually. `elpreload-clean` removes `preload.elc`, `preload.elc.broken`, `manifest.eld`, `state.eld`, `build.lock`, `cache/`, and temporary files older than the build timeout; it keeps files such as `snapshot.eld` written by `elpreload-diag-write-snapshot`. Unless you change the snapshot destination, every file `elpreload` writes stays inside that directory.
- __One-shot bypass without editing `init.el`__: Launch Emacs with the environment variable `EMACS_NO_PRELOAD=1`. Package-manager update advice is still registered while bypassed.


## Automatic Rebuild and Configuration Tracking

- __Config file change detection__: At startup, lightweight `stat` checks detect updates to `init.el`, `early-init.el`, `custom-file`, `per-init.el`, and `per-init-after.el` (such as package additions, removals, or configuration edits) and automatically switch to a normal startup with retrace and rebuild (`elpreload-auto-retrace-on-config-change`, default `t`). Setting `elpreload-config-files` replaces (does not extend) this list. Saving `custom-file` via Customize also triggers a retrace on the next startup.
- __Edited `.el` file detection__: Saving a bundled `.el` file (such as `mylisps/*.el`) inside Emacs marks the bundle `stale` via `after-save-hook` and schedules a debounced rebuild (`elpreload-watch-after-save`, default `t`). Only saves in a session that loaded `preload.elc` are detected; edits outside Emacs (such as `git pull`) are not detected in the default `manual` mode, so run `M-x elpreload-rebuild` or use `idle-strict`.
- __Explicit rebuild on next boot__: Run __`M-x elpreload-rebuild-on-next-boot`__ to schedule a full retrace and rebuild on the next startup while keeping the current `preload.elc` intact until the replacement succeeds.
- __GUI / TTY context protection__: If a bundle built in GUI mode is opened in TTY mode (`emacs -nw`) or on another OS, `elpreload` detects the mismatch before evaluating modules and falls back non-destructively to a normal startup without quarantining `.broken` files or overwriting `manifest.eld`.


## Key Commands and Options

### Build and Cache Management Commands

- `M-x elpreload-rebuild`: Rebuild `preload.elc` __immediately__ using the existing `manifest.eld` (runs asynchronously in the background; pass prefix argument `C-u` to run synchronously). Use this when you edited an already-bundled `.el` file or when an automatic build failed or is disabled.
- `M-x elpreload-rebuild-on-next-boot`: Schedule a __full retrace and rebuild on the next Emacs startup__ (`state=retrace`), while keeping the existing `preload.elc` intact until the replacement succeeds. Use this when the set or load order of startup libraries changed (for example, adding/removing packages, changing `init.el` load order, or updating `elpreload-exclude-features`).
- `M-x elpreload-clean`: Remove generated bundles, caches, and state files under `elpreload-directory` (default `~/.emacs.d/elpreload/`); the directory itself and snapshots remain. Refused while a build is running or another process holds the lock. Use this when uninstalling or resetting caches from scratch.


### Status and Inspection Commands

- `M-x elpreload-status`: Display current session state (`valid`, `stale`, `retrace`, etc.), bundled module count, `preload.elc` load time, short-circuit count, and bundle file presence in the echo area.
- `M-x elpreload-diag-inspect-bundle`: Display `preload.elc` size and all bundled modules (in load order) in the `*elpreload-inspect*` buffer. (See [Diagnostics, Debugging, and Equivalence Verification](#diagnostics-debugging-and-equivalence-verification) for runtime benchmarks and OFF vs. ON diff tools.)


### Key Configuration Options

- `elpreload-freshness-mode`: Freshness check strategy (`manual` default, `watch-dirs`, or `idle-strict`).
- `elpreload-watch-paths`: Files or directories whose mtimes `watch-dirs` checks at startup (first 8 entries, default `nil`). A directory mtime changes only when entries are added, removed, or renamed, so list files to detect in-place edits.
- `elpreload-auto-retrace-on-config-change` / `elpreload-config-files`: Automatic retrace settings when configuration files change.
- `elpreload-watch-after-save` / `elpreload-hook-package-managers`: Toggle post-startup update hooks (setting both to `nil` leaves zero resident post-startup hooks).
- `elpreload-exclude-features`: Features excluded from bundling to preserve native compilation (`.eln`) execution or specific load semantics.
- `elpreload-exclude-regexp-list`: Additional path regular expressions to exclude from bundling.


## Known Limitations

- __Macros from libraries that are not `require`d__: The build compiles under `emacs -Q`, so a file that calls, without a definition, a name that was a macro when the traced startup finished is left out of the bundle and loaded from disk as usual. Such files are listed in `*elpreload-log*` (`:macro-excluded` in the build result) and by `M-x elpreload-diag-inspect-bundle`. Adding the `require` to the library brings it back on the next rebuild. After updating elpreload from a version without this check, run `M-x elpreload-rebuild-on-next-boot` so the startup is traced again.
- __Macros loaded only after startup__: A macro whose library is not loaded by the end of startup cannot be detected; using it inside a function without `require` makes that function fail with `invalid-function`. Add the `require`, or add the library to `elpreload-exclude-features` and run `M-x elpreload-rebuild-on-next-boot`.
- __Changed libraries and recompilation__: When any library the compiler loaded changes (including the one defining a macro, or a function the macro calls), the next rebuild compiles every file again. A change to a library that is used only at compile time, and not loaded during startup, is not detected by itself; run `M-x elpreload-rebuild`.
- __Accelerated window__: Only loads from `(elpreload-boot)` to the end of `after-init-hook` are served from memory. Later loads (command-line file visits, `emacs-startup-hook`) are not traced and read from disk as usual.
- __`elpreload-boot` after startup__: Calling it once startup has finished (for example when reloading `init.el`) does nothing; configuration changes take effect on the next startup.
- __Native-compiled callers__: `require` / `load` calls made by `.eln` code bypass the startup advice; loads not caught by the `.elc` file-name handler read from disk.
- __Shared GUI / TTY use__: Starting in a different context from the one that built the bundle (GUI vs. `emacs -nw`, another OS) gives a normal startup without retracing.
- __Emacs upgrades__: When `emacs-version` changes, the old `preload.elc` is moved to `preload.elc.broken` with a warning; the next startup retraces and the one after is accelerated.
- __Module limit__: Modules beyond `elpreload-max-files` (default 500) are not bundled; this is logged.
- __Exclusion changes__: Changes to `elpreload-exclude-features` / `elpreload-exclude-regexp-list` take effect after a retrace (`M-x elpreload-rebuild-on-next-boot`).


## Diagnostics, Debugging, and Equivalence Verification

`elpreload-diag.el` provides tools for bundle inspection, runtime benchmarking, and OFF vs. ON functional equivalence comparison:

- `M-x elpreload-diag-inspect-bundle`: Display `preload.elc` size and bundled modules (in load order) in the `*elpreload-inspect*` buffer.
- `M-x elpreload-diag-runtime-bench`: Measure runtime performance (list mapping, regexp matching, hash lookup, path expansion, and package functions) and print results to the echo area (`*Messages*`).
- `M-x elpreload-diag-capture-snapshot`: Capture current session state (`features`, `auto-mode-alist`, hooks, minor modes, key variables, keybindings, advice, `find-function`, full `obarray`, `*Warnings*`, and runtime benchmarks) and display a summary in the `*elpreload-snapshot*` buffer (returns the plist in memory without writing a file).
- `M-x elpreload-diag-write-snapshot`: Write the session snapshot to a `.eld` file (default `~/.emacs.d/elpreload/snapshot.eld`).
- `M-x elpreload-diag-compare-files`: Compare two `.eld` snapshots (OFF vs. ON) saved with `elpreload-diag-write-snapshot` and display diffs and runtime ratios in the `*elpreload-diff*` buffer.


### Windows Controlled Evaluation (PowerShell, Zero Edits to Production `init.el`)

Run a controlled A/B benchmark on Windows comparing Control (elpreload not loaded) against Treatment (the elpreload under `-ElpreloadDir` booted) without editing a single character of your production `~/.emacs.d/`; bundle and history writes go to a temporary directory (unless something such as a Customize save runs during measurement). If `init.el` already sets elpreload up, the calls are replaced in a copy and the boot happens at the same position; otherwise the lines are added after `(package-initialize)`, or at the top. The script creates an isolated overlay under `%TEMP%\elpreload-eval-<timestamp>\` and generates `report.md` covering every startup phase, exclusive/inclusive Top 20 `load`/`require` timings, category breakdown, full `obarray` equivalence, and runtime benchmark ratios.

```powershell
# Run 5 GUI launches each for Control vs. Treatment and generate report.md
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -Runs 5 -Mode gui

# Explicitly specify emacs.exe path and enable strict hook-order checks
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -EmacsPath "C:\emacs\bin\emacs.exe" -Runs 5 -StrictHookOrder
```

Results are written by default to `%TEMP%\elpreload-eval-<timestamp>\` (`report.md`, `summary.json`, `diff.json`, and captured snapshots).

The main arguments are listed below (details: `Get-Help .\scripts\eval-windows.ps1 -Detailed`).

| Argument                | Default                              | Meaning                                              |
|-------------------------|--------------------------------------|------------------------------------------------------|
| `-EmacsPath`            | `emacs.exe`                          | The `emacs.exe` to measure                           |
| `-InitDir`              | Emacs's `user-emacs-directory`       | Configuration directory to measure (only read)       |
| `-ElpreloadDir`         | Parent of the script                 | The `elpreload` directory to evaluate                |
| `-OutputDir`            | `%TEMP%\elpreload-eval-<timestamp>\` | Where generated files go                             |
| `-Mode`                 | `gui`                                | `gui` (a real GUI startup) or `batch`                |
| `-Runs` / `-WarmupRuns` | 5 / 1                                | Measured and warm-up runs per condition              |
| `-TimeoutSeconds`       | 120                                  | Time limit of one startup                            |
| `-StrictHookOrder`      | off                                  | Treat a difference in hook order as a mismatch       |
| `-DisableLines`         | none                                 | Comment out lines of `init.el` in the copies (below) |
| `-ProbeChars`           | none                                 | Time the font lookup of characters (below)           |


#### Finding the Form That Makes the Startup Drawing Slow

If row 7a of `report.md` (the startup echo area message) is long, run `scripts/find-slow-draw.ps1` to find the form that causes it. It runs only the first N top-level forms of `init.el` and narrows N down by binary search. `elpreload` is not loaded, and your live `~/.emacs.d/` is only read, with the same isolation as the evaluation script. The result is written to `slow-draw.md` in the output directory.

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\find-slow-draw.ps1 -EmacsPath "C:\emacs\bin\emacs.exe"
```

- One search starts Emacs about 30 times, and a window opens briefly each time (`-Runs` changes the runs per step).
- It shows the line and the beginning of the form after which the time grows, and the times before and after it.
- A cause inside one large form (such as a whole `(eval-and-compile ...)` block) is located only as far as that form. When several forms add up, it shows the point where half of the rise is reached.


#### Measuring Without Some Lines

`-DisableLines` of `eval-windows.ps1` and `find-slow-draw.ps1` comments out the given lines of `init.el` in the copies and measures them. `init.el` itself is not edited. Use it to find out which statement is slow, one line at a time.

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -Runs 1 -Mode gui -DisableLines 345,353 -EmacsPath "C:\emacs\bin\emacs.exe"
```

- Give the line numbers of `init.el`, separated by commas. Each line gets `;; ` in front of it in both copies (without and with `elpreload`).
- A line must hold code, must not start inside a string, and the parentheses must still balance without it. Otherwise the run stops before any measurement, with the reason and the line number.
- A line whose parentheses do not balance (such as the first line of a multi-line form) must be given together with all the other lines of that form.
- The disabled lines are listed on screen and in `report.md` (`slow-draw.md`).
- At the end, the evaluation script shows the value of row 7a (without and with `elpreload`) in GUI mode.


#### Timing the Font Lookup of Characters

`-ProbeChars` (hexadecimal code points separated by commas) times the font lookup of each character and shows the family of the font found. At the end of `init.el`, before the first redisplay, it looks each one up once, in the given order (`internal-char-font`, the same lookup as drawing). A character that none of the configured fonts has can make Emacs search all fonts, which can take long. It works in GUI mode only.

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\eval-windows.ps1 -Runs 1 -Mode gui -ProbeChars 25B8,25B2 -EmacsPath "C:\emacs\bin\emacs.exe"
```

- The result is on screen as `Char lookup` lines and in a table in `report.md`.
- The lookups move earlier, so row 7a gets shorter and `after-init-hook` gets longer. The total stays the same.
- The time may belong to the first use of a font rather than to the character: a second character shown by the same font is fast. Measure twice in a different order to tell the two apart.


## Running Tests

```sh
make check             # Strict byte-compilation + full ERT test suite
make test-unit         # Unit, abnormal-case, and security ERT tests (~7s)
make test-dotfiles     # Drop-in install and clean-uninstall test on a sandboxed dotfiles copy
make test-equivalence  # OFF vs. ON full obarray equivalence and counterexample ERT tests
make test-scale        # 100-package use-package/leaf scale, zero-pollution, evaluation probe and script tests
```

To check how well the tests detect faults, use the mutation testing script `scripts/mutation-test.py` (Python 3.12, POSIX); see [docs/testing-and-equivalence.md](./docs/testing-and-equivalence.md).

Some `test-dotfiles`, `test-equivalence`, and `test-scale` tests need a copy of a real `.emacs.d`. Point the environment variable `ELPRELOAD_TEST_DOTFILES` at it (it is only read; tests copy it to a temporary directory). Those tests are skipped when the directory does not exist. The 3 tests that run the evaluation script are skipped without PowerShell 7 (`pwsh`; `bash scripts/setup-pwsh.sh` installs it).


## Design and Documentation

- Windows startup bottleneck analysis and speedup mechanism: [docs/windows-startup-bottleneck.md](./docs/windows-startup-bottleneck.md)
- Technical specification: [docs/technical-specification.md](./docs/technical-specification.md)
- Testing and equivalence evaluation details: [docs/testing-and-equivalence.md](./docs/testing-and-equivalence.md)


## License and AI Assistance Disclosure

- __License__: GNU General Public License v3.0 or later (`GPL-3.0-or-later`). See [LICENSE](./LICENSE) for the full text.
- __AI Assistance__: Portions of this project were developed with assistance from Antigravity (`Gemini 4 Neon`) and Claude (`claude-opus-5-5`).
