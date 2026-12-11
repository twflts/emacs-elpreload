# Startup Bottleneck of GNU Emacs on Windows and the Acceleration Principle of `elpreload`

English | [日本語](./windows-startup-bottleneck_ja.md)


## Overview

The main cause of slow startup of GNU Emacs on Windows is that the single-threaded Lisp evaluation loop of Emacs searches, opens, and loads hundreds of individual files (`elpa/` packages and personal libraries) __sequentially__ at startup.
Emacs 27.1 and later ship with the Portable Dumper (`emacs.pdmp`) by default, but it contains only the standard Lisp libraries built in at build time. [^1]
Packages installed in the user environment are loaded individually from disk at every startup, and the load of the Windows file system filter layer and of synchronous real-time antivirus scanning accumulates serially in proportion to the number of files.

`elpreload` pre-aggregates the Emacs Lisp libraries loaded at startup into a single byte-compiled file (`preload.elc`).
At the next startup, it reads `preload.elc` from disk only once and registers the thunks of all modules in memory. It then switches the subsequent `require`, `load`, and `autoload` calls to in-memory evaluation without disk I/O, which greatly reduces the number of file opens, filter passes, and synchronous scans.


## Comparison of the Processing Sequence Between Normal Startup and Startup with `elpreload`

The evaluation of `init.el` in Emacs proceeds single-threaded and synchronously, so Emacs cannot move to the next process until the file search, open, scan, load, and evaluation of a given `require` / `load` / `autoload` complete.
Therefore, the I/O delay per file is not parallelized, and it adds serially to the total startup time (elapsed real time) in proportion to the number N of loads at startup.


### Processing Sequence of Normal Startup (Without `elpreload`)

```mermaid
sequenceDiagram
    autonumber
    participant Init as init.el
    participant Emacs as Emacs Lisp/C
    participant Flt as Windows FltMgr.sys
    participant Def as Microsoft Defender
    participant Disk as NTFS / Win32

    Note over Init,Disk: Single-threaded: hundreds of libraries are loaded one by one, sequentially
    loop N startup-load modules (for example, 200 to 300 or more) processed serially
        Init->>Emacs: require / load / autoload
        loop each load-path directory x suffix candidates .elc / .elc.gz / .el / .el.gz
            Emacs->>Flt: File existence check / open request
            Flt->>Disk: Directory scan / file search
            Disk-->>Emacs: If not found, go to the next candidate
        end
        Emacs->>Flt: Open request for the matching .elc / .el
        Flt->>Def: Pre-operation callback (synchronous real-time protection)
        Def->>Def: Run synchronous scan (Open now, scan now)
        Def-->>Flt: Scan complete
        Flt->>Disk: Read the actual file from NTFS
        Disk-->>Flt: File data
        Flt-->>Emacs: Post-operation callback complete, return data
        opt Native Compilation enabled and the .eln exists
            Emacs->>Flt: Open the corresponding .eln DLL individually with LoadLibraryW
            Flt->>Def: Run synchronous scan
            Def-->>Flt: Scan complete
            Flt->>Disk: Map the DLL
            Disk-->>Emacs: Return the module handle
        end
        Emacs->>Emacs: Evaluate forms and register provide
        Emacs-->>Init: After completion, proceed to the next module
    end
```


### Processing Sequence With `elpreload` (Second and Later Startups)

```mermaid
sequenceDiagram
    autonumber
    participant Init as init.el
    participant Emacs as Emacs Lisp/C
    participant Flt as Windows FltMgr.sys
    participant Def as Microsoft Defender
    participant Disk as NTFS / Win32

    Note over Init,Disk: The single bundled file preload.elc is read only once, and the rest completes in memory
    Init->>Emacs: (elpreload-boot)
    Emacs->>Flt: Open request for preload.elc, only once
    Flt->>Def: Pre-operation callback (synchronous scan, only once)
    Def-->>Flt: Scan complete
    Flt->>Disk: Read preload.elc from NTFS in one pass
    Disk-->>Emacs: Single-file read complete
    Emacs->>Emacs: Register the thunks of all modules in the in-memory hash table (unevaluated)
    Emacs-->>Init: Install the startup-only dispatch and return

    loop all subsequent require / load / autoload (original evaluation order preserved)
        Init->>Emacs: require / load / autoload
        Emacs->>Emacs: Look up the thunk in the in-memory hash table and evaluate it immediately (zero disk I/O)
        Emacs-->>Init: Complete
    end

    Note over Init,Emacs: emacs-startup-hook fully releases the dispatch and the thunk table
```


### Key Points of the Structural Comparison

| Aspect                      | Normal startup (without `elpreload`)     | With `elpreload` (bundled modules)        |
|-----------------------------|------------------------------------------|-------------------------------------------|
| Load unit                   | Individual file per module (N times)     | Single file `preload.elc` (once)          |
| Path and suffix search      | `load-path` × suffix scan at every load | `O(1)` lookup in the in-memory hash table |
| Filter / AV pass            | N times serially, once per file open     | Only once, when `preload.elc` is opened   |
| Evaluation timing           | At the original call point               | Same as the original call point           |
| Resident load after startup | None                                     | Startup dispatch fully released (※)      |


※ By default, an `after-save-hook` for automatic tracking and an advice on the package managers remain. Setting `elpreload-watch-after-save` and `elpreload-hook-package-managers` to `nil` removes them.


## Three Factors That Make Individual File Loading a Bottleneck on Windows

### 1. Scope of `emacs.pdmp` and the Multiplicative Search of `load-path` × Suffix Candidates

In GNU Emacs 27.1 and later, the Portable Dumper (`emacs.pdmp`) dumps the standard Lisp libraries built in by `loadup.el` at build time and restores them quickly at startup. [^1]
However, packages that the user installed in `elpa/` and personal libraries are not included in `emacs.pdmp`, so they are loaded individually through the normal Lisp load path at every startup.

The `require`, `autoload`, and `load` of Emacs internally call the common `load` function, which searches for a relative library name in each directory of `load-path` from the beginning. [^2] [^3]
In each directory, the specification is to try the suffix candidates returned by `get-load-suffixes` in order. The default candidates when Auto Compression mode is enabled are `(".elc" ".elc.gz" ".el" ".el.gz")` (and, if `must-suffix` is `nil`, also `""` and `".gz"`). [^4]
When `load-prefer-newer` is non-`nil`, the search does not stop at the first match, but checks all suffix candidates and selects the newest file. [^4]

`package.el` adds a separate directory to `load-path` for each installed package under `elpa/`, so as the number of packages grows, both "the number of files loaded at startup" and "the number of `load-path` scans and existence checks per load" increase multiplicatively.


### 2. Minifilter Stack and Synchronous Real-Time Scanning on NTFS in Windows

On Windows, the file I/O requests of an application do not reach the file system driver (NTFS and others) directly.
The kernel-mode Filter Manager (`FltMgr.sys`) attaches to the file system I/O stack of the target volume and calls the registered minifilter drivers (antivirus, backup, encryption, cloud sync, and others) in order of altitude. [^5]
Specifically, for each file I/O, `FltMgr.sys` calls the preoperation callbacks of the registered minifilters from high altitude to low altitude before forwarding the request to the lower drivers. On completion, it calls the postoperation callbacks in reverse order (from low altitude to high altitude). [^5]

Furthermore, among the antivirus filters (the `FSFilter Anti-Virus` altitude range `320000-329999`), Microsoft Defender Antivirus, which is standard in Windows, operates in __synchronous real-time protection mode ("Open now, scan now")__ on regular NTFS volumes (such as the system drive `C:` and `D:`). [^6] [^7]
The official Microsoft documentation states that synchronous real-time protection runs the scan synchronously while the file open operation is being processed, and that this affects performance. [^6]

In fact, Microsoft introduced the ReFS-based __Dev Drive__ to reduce the I/O delay of developer workloads that handle many small files. [^7]
A Dev Drive disables the non-antivirus filters by default, and only on a trusted Dev Drive does it switch Microsoft Defender to the asynchronous performance mode ("Open now, scan later": the scan is deferred until after the file open completes). [^6] [^7]
On the other hand, the documentation explicitly states that regular NTFS volumes are outside the scope of the Defender performance mode. [^6]

Therefore, when Emacs opens hundreds of `.el`, `.elc`, and `.eln` files sequentially at startup in a standard Windows NTFS environment, the minifilter callbacks through `FltMgr.sys` and the delay of synchronous real-time scanning accumulate for each file.


### 3. Per-Module DLL Loading That Native Compilation (`.eln`) Does Not Eliminate

Enabling Native Compilation (conversion to native code with `libgccjit`) does not automatically eliminate the bottleneck caused by the number of file opens at startup.

First, with Native Compilation enabled, `load` finds the `.elc` file on `load-path` and then searches for and loads the corresponding `.eln` file. [^2]
Next, each `.eln` file is a platform-specific shared library (equivalent to a `.dll` on Windows), and the files are not combined into a single archive. [^8]
In the C implementation of GNU Emacs, `src/comp.c` calls `dynlib_open_for_eln` in `src/dynlib.c`, which loads each `.eln` file individually per module with the Win32 `LoadLibraryW` API on Windows. [^9] [^10]

Native compilation usually improves the CPU execution speed of Lisp functions by 2.5 to 5 times compared with byte code. [^8] However, in a configuration that opens many `.eln` files as individual DLLs at startup, the file opens, DLL mappings, and security checks still occur once per module.


## Acceleration Mechanism of `elpreload` and Measurement Results

### Why Single Aggregation (Lazy-Thunk Bundling) Is Effective

`elpreload` does not rebuild the heap dump of the Emacs C layer (`emacs.pdmp`). Instead, in the Lisp layer, it aggregates the byte code (equivalent to `.elc`) of the modules actually loaded at startup into a single `preload.elc`.
Unlike the usual concatenation that `eval`s all files at the beginning, it registers the compiled forms of each module as unevaluated thunks in an in-memory hash table. It evaluates them in memory at the moment that the later `init.el` or `after-init-hook` calls `require`, `load`, or `autoload` in the original order (Lazy-Thunk Bundling).

This method achieves the following two points at the same time.

1. __Compressing the number of I/O operations across the OS boundary from N to 1__: One open of `preload.elc` brings all bundled modules into memory, so the `FltMgr.sys` pass, the Defender synchronous scan, and the NTFS read that accompany the file opens of the bundled modules are consolidated into one per startup. `require` and `load` from Lisp also skip the `load-path` search. For a load through `autoload` in the C implementation, `openp` searches the directories that precede the matching one in `load-path`, and supplies the content from memory once the `.elc` path matches the handler.
2. __Preserving the same evaluation order as vanilla__: It accelerates startup without breaking a configuration that sets a variable in the middle of `init.el` before loading a package, or a setting that depends on the hook registration order. For the detailed binary structure and dispatch specification, see the [Technical Specification](./technical-specification.md).


### Controlled Experiment Results on a Real Windows Machine

On a Windows GNU Emacs 31.1 GUI environment (Native Compilation enabled, `package-quickstart` enabled), an overlay controlled experiment that does not modify the production `init.el` (vanilla with 0 lines versus `elpreload` with 3 added lines, 1 warm-up run and 5 measured runs per condition, measured on 2026-12-09) gave the following results.

| Metric                                         | Vanilla    | With `elpreload` | Change             |
|------------------------------------------------|------------|------------------|--------------------|
| Actual disk reads                              | 271        | 25               | -246 (-90.8%)      |
| `init.el` execution time (median)              | 1,175.8 ms | 748.8 ms         | -427.0 ms (-36.3%) |
| Total startup time (elapsed real time, median) | 1,554.3 ms | 1,115.9 ms       | -438.4 ms (-28.2%) |

The number of actual disk reads after installation remains at 25 instead of 0 because the loads of `early-init.el` and `package-quickstart`, which run before the `(elpreload-boot)` call, and the loads during Emacs core initialization still occur. In addition, the modules excluded from the bundle (features that should keep running from `.eln`, data files, and others) continue to be loaded as usual.
This measurement does not tally the breakdown of each file.

What `elpreload` shortens is the time spent reading files. Of the total startup time of 1,115.9 ms after installation, the `init.el` execution time accounts for 748.8 ms (including 167.2 ms for loading `preload.elc`). The remainder is process startup, GUI frame creation, `after-init-hook`, and similar steps, and it does not change with or without installation.
For the measurement procedure and the details of the full `obarray` equivalence verification, see [Testing and Equivalence Evaluation](./testing-and-equivalence.md).


## References

[^1]: Free Software Foundation, "Building Emacs — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Building-Emacs.html> (accessed: 2026-12-06, checked against the original `doc/lispref/internals.texi` on the emacs-30 branch)
[^2]: Free Software Foundation, "How Programs Do Loading — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/How-Programs-Do-Loading.html> (accessed: 2026-12-06, checked against the original `doc/lispref/loading.texi` on the emacs-30 branch)
[^3]: Free Software Foundation, "Library Search — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Library-Search.html> (accessed: 2026-12-06, checked against the original `doc/lispref/loading.texi` on the emacs-30 branch)
[^4]: Free Software Foundation, "Load Suffixes — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Load-Suffixes.html> (accessed: 2026-12-06, checked against the original `doc/lispref/loading.texi` on the emacs-30 branch)
[^5]: Microsoft Learn, "Filter Manager Concepts", <https://learn.microsoft.com/en-us/windows-hardware/drivers/ifs/filter-manager-concepts> (accessed: 2026-12-06)
[^6]: Microsoft Learn, "Protect Dev Drive using performance mode", <https://learn.microsoft.com/en-us/defender-endpoint/microsoft-defender-endpoint-antivirus-performance-mode> (accessed: 2026-12-06)
[^7]: Microsoft Learn, "Set up a Dev Drive on Windows 11", <https://learn.microsoft.com/en-us/windows/dev-drive/> (accessed: 2026-12-06)
[^8]: Free Software Foundation, "Native Compilation — GNU Emacs Lisp Reference Manual", <https://www.gnu.org/software/emacs/manual/html_node/elisp/Native-Compilation.html> (accessed: 2026-12-06, checked against the original `doc/lispref/compile.texi` on the emacs-30 branch)
[^9]: Free Software Foundation, GNU Emacs `src/dynlib.c` (`dynlib_open` / `dynlib_open_for_eln`), <https://github.com/emacs-mirror/emacs/blob/emacs-30/src/dynlib.c> (accessed: 2026-12-06)
[^10]: Microsoft Learn, "LoadLibraryW function (libloaderapi.h)", <https://learn.microsoft.com/en-us/windows/win32/api/libloaderapi/nf-libloaderapi-loadlibraryw> (accessed: 2026-12-06)
