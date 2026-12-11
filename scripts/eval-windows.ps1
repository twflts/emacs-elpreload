<#
.SYNOPSIS
    Controlled experiment (True Vanilla vs elpreload ON) with full startup phase
    timeline, load/require profiling, and full obarray equivalence check on Windows.

.DESCRIPTION
    Performs a strict controlled experiment WITHOUT modifying your live ~/.emacs.d/:
      - Control   (Vanilla): runs a copy of your init.el that neither loads nor
        boots elpreload (its directory is still added to `load-path').
      - Treatment (Bundled): runs a copy of your init.el that boots the
        elpreload under -ElpreloadDir, where your init.el already calls
        (elpreload-boot), or else after (package-initialize) or at the top.

    An existing setup is recognized when it calls (require 'elpreload) and
    (elpreload-boot) literally, at any nesting depth.

    Both Control and Treatment read your real packages/config read-only while
    isolating ALL generated artifacts (preload.elc, cache, snapshots, JSON,
    reports, recentf/savehist/auto-save-list) under %TEMP%\elpreload-eval-<timestamp>\.
    `kill-emacs-hook' is disabled on exit so live user history is never touched.

    Pure timing runs measure wall-clock time and every startup phase with zero
    profiler overhead; a dedicated profile + full-obarray run captures load/require
    inclusive & self times, category breakdown, and functional equivalence.

.PARAMETER EmacsPath
    Path to emacs.exe (default: "emacs.exe" resolved from PATH).

.PARAMETER ElpreloadDir
    Path to the elpreload package directory (default: parent of this script).

.PARAMETER Mode
    "gui" (default, real GUI frame startup) or "batch" (-Q --batch simulation).

.PARAMETER Runs
    Number of measured pure timing runs per condition (Vanilla and ON). Default: 5.

.PARAMETER WarmupRuns
    Number of unmeasured warm-up runs per condition. Default: 1.

.PARAMETER TimeoutSeconds
    Maximum seconds per Emacs invocation before forced termination. Default: 120.

.PARAMETER InitDir
    Optional source .emacs.d directory (default: auto-resolved from Emacs itself).

.PARAMETER OutputDir
    Directory for isolated bundle, overlays, snapshots, and report.md.
    Defaults to %TEMP%\elpreload-eval-<timestamp>.

.PARAMETER FindSlowDraw
    Instead of the evaluation, find the init.el form that makes the drawing of
    the frame at the end of startup slow (see scripts/find-slow-draw.ps1).

.PARAMETER DisableLines
    Line numbers of your init.el, separated by commas (for example 345,353),
    to comment out in both copies, so that you can find which statement makes
    a phase slow without editing your own init.el.  Each line must hold code
    and not start inside a string, and the parentheses must still balance
    without it (all the lines of a form, or one complete statement in it).

.PARAMETER ProbeChars
    Code points in hexadecimal, separated by commas (for example 25B8,25B2),
    whose font lookup is timed at the end of init, before the first redisplay
    would do it.  Shows how long Emacs takes to find a font for a character
    that the fonts of your face lack, and which font it finds.  GUI mode only.

.PARAMETER StrictHookOrder
    Treat same-set hook order changes as equivalence failures.

.EXAMPLE
    .\scripts\eval-windows.ps1 -Runs 5 -Mode gui

.EXAMPLE
    .\scripts\eval-windows.ps1 -EmacsPath "C:\emacs\bin\emacs.exe" -Runs 5 -Mode gui
#>

[CmdletBinding()]
param(
    [string]$EmacsPath = "emacs.exe",
    [string]$ElpreloadDir = "",
    [ValidateSet("gui", "batch")]
    [string]$Mode = "gui",
    [ValidateRange(1, 50)]
    [int]$Runs = 5,
    [ValidateRange(0, 10)]
    [int]$WarmupRuns = 1,
    [ValidateRange(10, 600)]
    [int]$TimeoutSeconds = 120,
    [string]$InitDir = "",
    [string]$OutputDir = "",
    [switch]$StrictHookOrder,
    [switch]$FindSlowDraw,
    [string]$DisableLines = "",
    [string]$ProbeChars = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
    # Ignore when stdout is not attached to a console host.
}

if ([string]::IsNullOrWhiteSpace($ElpreloadDir)) {
    $ElpreloadDir = Split-Path -Parent $PSScriptRoot
}
$ElpreloadDir = (Resolve-Path $ElpreloadDir).Path
$ProbePath = Join-Path $ElpreloadDir "scripts\eval-probe.el"
if (-not (Test-Path $ProbePath)) {
    throw "eval-probe.el not found at: $ProbePath"
}

$EmacsCmd = Get-Command $EmacsPath -ErrorAction SilentlyContinue
if ($null -eq $EmacsCmd) {
    throw "Emacs executable not found: $EmacsPath. Pass -EmacsPath with full path."
}
$EmacsExe = $EmacsCmd.Source

function Get-EmacsPathArg {
    param([string]$WinPath)
    return ($WinPath -replace '\\', '/')
}

function Get-EpochSecondsString {
    $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, "{0:F3}", ($ms / 1000.0)))
}

# Resolve real user-emacs-directory (read-only) by asking Emacs directly if -InitDir omitted.
if ([string]::IsNullOrWhiteSpace($InitDir)) {
    $resolvedUed = (& $EmacsExe -Q --batch --eval "(princ (expand-file-name user-emacs-directory))" 2>$null)
    if ([string]::IsNullOrWhiteSpace($resolvedUed)) {
        throw "Could not resolve user-emacs-directory from Emacs. Pass -InitDir explicitly."
    }
    $SourceInitDir = ($resolvedUed.Trim() -replace '/', '\')
} else {
    $SourceInitDir = (Resolve-Path $InitDir).Path
}
if (-not (Test-Path $SourceInitDir)) {
    throw "Source Emacs init directory not found: $SourceInitDir"
}

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $Stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $OutputDir = Join-Path $env:TEMP "elpreload-eval-$Stamp"
}
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null

# Isolate ALL generated files under OutputDir (%TEMP%).
$IsolatedBundleDir = Join-Path $OutputDir "elpreload"
$IsolatedStateDir  = Join-Path $OutputDir "emacs-state"
$OverlayVanillaDir = Join-Path $OutputDir "overlay-vanilla"
$OverlayBundledDir = Join-Path $OutputDir "overlay-bundled"
foreach ($d in @($IsolatedBundleDir, $IsolatedStateDir, $OverlayVanillaDir, $OverlayBundledDir)) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}

function Escape-ElispString {
    param([string]$Text)
    return ($Text -replace '\\', '\\' -replace '"', '\"')
}

# Generate isolated overlay directories (2 tiny wrapper files each; live .emacs.d untouched).
$sourceUedUnix = Get-EmacsPathArg $SourceInitDir
$probeUnix     = Get-EmacsPathArg $ProbePath
$elDirUnix     = Get-EmacsPathArg $ElpreloadDir
$origInitPath  = Join-Path $SourceInitDir "init.el"
$origInitText  = ""
if (Test-Path $origInitPath) {
    $origInitText = [System.IO.File]::ReadAllText($origInitPath, [System.Text.Encoding]::UTF8)
}

# One kind of line ending, so that the injected lines do not mix with CRLF.
$origInitText = $origInitText -replace "`r`n", "`n"

$probeCharNumbers = @()
foreach ($token in ($ProbeChars -split '[,\s]+')) {
    if ($token -eq "") { continue }
    if ($token -notmatch '^[0-9A-Fa-f]{1,6}$' -or [Convert]::ToInt32($token, 16) -gt 0x10FFFF) {
        throw "-ProbeChars takes hexadecimal code points separated by commas, for example 25B8,25B2: '$token'"
    }
    $probeCharNumbers += $token.ToUpperInvariant()
}
$probeCharsValue = $probeCharNumbers -join ","

# Comment out the lines chosen with -DisableLines, in both copies.  Emacs checks
# them first: a line inside a string, or one that would leave the parentheses
# unbalanced, must not be edited silently.
$disableNumbers = @()
foreach ($token in ($DisableLines -split '[,\s]+')) {
    if ($token -eq "") { continue }
    if ($token -notmatch '^[1-9][0-9]{0,6}$') {
        throw "-DisableLines takes line numbers separated by commas, for example 345,353: '$token'"
    }
    $disableNumbers += [int]$token
}
$disableNumbers = @($disableNumbers | Sort-Object -Unique)
$disabledLines = @()
if ($disableNumbers.Count -gt 0) {
    $checkFile = Join-Path $OutputDir "init-original.el"
    [System.IO.File]::WriteAllText($checkFile, $origInitText, (New-Object System.Text.UTF8Encoding($false)))

    $checkPsi = New-Object System.Diagnostics.ProcessStartInfo
    $checkPsi.FileName = $EmacsExe
    $checkPsi.UseShellExecute = $false
    $checkPsi.RedirectStandardOutput = $true
    $checkPsi.RedirectStandardError = $true
    $checkPsi.CreateNoWindow = $true
    $checkPsi.Arguments = "-Q --batch -l `"$probeUnix`" -f elpreload-probe-check-disable-lines"
    $checkPsi.EnvironmentVariables["ELPRELOAD_EVAL_CHECK_FILE"] = (Get-EmacsPathArg $checkFile)
    $checkPsi.EnvironmentVariables["ELPRELOAD_EVAL_DISABLE_LINES"] = ($disableNumbers -join ",")
    $checkProc = New-Object System.Diagnostics.Process
    $checkProc.StartInfo = $checkPsi
    try {
        [void]$checkProc.Start()
        $checkOutTask = $checkProc.StandardOutput.ReadToEndAsync()
        $checkErrTask = $checkProc.StandardError.ReadToEndAsync()
        if (-not $checkProc.WaitForExit(60000)) {
            try { $checkProc.Kill() } catch {}
            throw "Emacs did not finish checking -DisableLines within 60 s."
        }
        $checkErr = $checkErrTask.GetAwaiter().GetResult()
        if ($checkProc.ExitCode -ne 0) {
            throw "-DisableLines cannot be used: $($checkErr.Trim())"
        }
    } finally {
        $checkProc.Dispose()
    }

    $initLines = $origInitText -split "`n"
    foreach ($number in $disableNumbers) {
        $lineText = $initLines[$number - 1]
        $shown = $lineText.Trim()
        if ($shown.Length -gt 80) { $shown = $shown.Substring(0, 80) }
        $disabledLines += "${number}: $shown"
        $initLines[$number - 1] = ";; " + $lineText
    }
    $origInitText = $initLines -join "`n"
}

# An existing elpreload setup may be nested in other forms (the README wraps it
# in `unless'), so replace the calls themselves and keep parentheses balanced.
$requirePattern = '(?m)^([^;\r\n]*?)\(require\s+''elpreload(?:\s+nil(?:\s+t)?)?\)'
$bootPattern    = '(?m)^([^;\r\n]*?)\(elpreload-boot\)'
$withoutRequire = [regex]::Replace($origInitText, $requirePattern, '$1(ignore)')

# Both copies get the same text at the same position: where the user's own
# init.el boots, else after (package-initialize), else at the top.  Text is
# inserted by position, so `$' in a path is never a replacement token.
$existingBoot = [regex]::Match($withoutRequire, $bootPattern)
$initCall = [regex]::Match($withoutRequire, '(?m)^[^;\r\n]*\(package-initialize\)')
$bootPlacement = if ($existingBoot.Success) { "at the existing (elpreload-boot) call" }
    elseif ($initCall.Success) { "injected after (package-initialize)" }
    else { "injected at the top" }

function New-InitText {
    param([string]$Payload)
    if ($existingBoot.Success) {
        # Later boot calls are dropped.
        $before = $withoutRequire.Substring(0, $existingBoot.Groups[1].Index + $existingBoot.Groups[1].Length)
        $after = $withoutRequire.Substring($existingBoot.Index + $existingBoot.Length)
        return $before + "(progn $Payload)" + [regex]::Replace($after, $bootPattern, '$1(ignore)')
    }
    if ($initCall.Success) {
        return $withoutRequire.Insert($initCall.Index + $initCall.Length, "`n$Payload`n")
    }
    # Emacs reads file-local variables (the lexical-binding cookie) only from
    # the first line, so keep a `-*- ... -*-' line first and inject after it.
    $firstNl = $withoutRequire.IndexOf("`n")
    $firstLine = if ($firstNl -ge 0) { $withoutRequire.Substring(0, $firstNl) } else { $withoutRequire }
    if ($firstLine -match '-\*-.*-\*-') {
        $rest = if ($firstNl -ge 0) { $withoutRequire.Substring($firstNl + 1) } else { "" }
        return "$firstLine`n$Payload`n$rest"
    }
    return "$Payload`n$withoutRequire"
}

# Control (Vanilla) neither loads nor boots elpreload, but gets its directory
# in `load-path' too: variables copied from `load-path' would differ otherwise.
$addPath = "(add-to-list 'load-path `"$(Escape-ElispString $elDirUnix)`")"
# The search for a slow form keeps init.el as it is, so that line and form
# numbers are the ones of your file.
$vanillaText = if ($FindSlowDraw) {
    [regex]::Replace($withoutRequire, $bootPattern, '$1(ignore)')
} else {
    New-InitText $addPath
}
$vanillaInitFile = Join-Path $OverlayVanillaDir "init-vanilla.el"
[System.IO.File]::WriteAllText($vanillaInitFile, $vanillaText, (New-Object System.Text.UTF8Encoding($false)))

# Treatment (Bundled): load the evaluated elpreload, not an installed copy.
$bundledText = New-InitText "$addPath (require 'elpreload) (elpreload-boot)"
$bundledInitFile = Join-Path $OverlayBundledDir "init-bundled.el"
[System.IO.File]::WriteAllText($bundledInitFile, $bundledText, (New-Object System.Text.UTF8Encoding($false)))

$earlyWrapper = ";;; -*- lexical-binding: t; -*-`n(load `"$(Escape-ElispString $probeUnix)`" nil t t)`n(elpreload-probe-begin-early `"$(Escape-ElispString $sourceUedUnix)`")`n"
[System.IO.File]::WriteAllText((Join-Path $OverlayVanillaDir "early-init.el"), $earlyWrapper, (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText((Join-Path $OverlayBundledDir "early-init.el"), $earlyWrapper, (New-Object System.Text.UTF8Encoding($false)))

$vanillaInitWrapper = ";;; -*- lexical-binding: t; -*-`n(elpreload-probe-run-init `"$(Escape-ElispString (Get-EmacsPathArg $vanillaInitFile))`")`n"
$bundledInitWrapper = ";;; -*- lexical-binding: t; -*-`n(elpreload-probe-run-init `"$(Escape-ElispString (Get-EmacsPathArg $bundledInitFile))`")`n"
[System.IO.File]::WriteAllText((Join-Path $OverlayVanillaDir "init.el"), $vanillaInitWrapper, (New-Object System.Text.UTF8Encoding($false)))
[System.IO.File]::WriteAllText((Join-Path $OverlayBundledDir "init.el"), $bundledInitWrapper, (New-Object System.Text.UTF8Encoding($false)))

function Stop-ProcessTreeSafe {
    param([System.Diagnostics.Process]$Process)
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            $pidVal = $Process.Id
            try {
                & taskkill /PID $pidVal /T /F 2>&1 | Out-Null
            } catch {
                try { $Process.Kill() } catch {}
            }
        }
    } catch {}
}

function Format-Change {
    # $GainPct is positive when ON is faster; print the signed change of the time.
    param([double]$GainPct)
    $change = 0.0 - $GainPct
    $sign = if ($change -gt 0) { "+" } else { "" }
    return "$sign$($change.ToString([System.Globalization.CultureInfo]::InvariantCulture))%"
}

function Get-Stats {
    param([double[]]$Values)
    if ($null -eq $Values -or $Values.Count -eq 0) {
        return [ordered]@{ count = 0; min = 0.0; median = 0.0; mean = 0.0; max = 0.0 }
    }
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    if (($n % 2) -eq 1) {
        $median = [double]$sorted[[int][math]::Floor($n / 2)]
    } else {
        $median = ([double]$sorted[($n / 2) - 1] + [double]$sorted[($n / 2)]) / 2.0
    }
    $sum = 0.0
    foreach ($v in $sorted) { $sum += [double]$v }
    return [ordered]@{
        count  = $n
        min    = [math]::Round([double]$sorted[0], 1)
        median = [math]::Round($median, 1)
        mean   = [math]::Round($sum / $n, 1)
        max    = [math]::Round([double]$sorted[$n - 1], 1)
    }
}

function Invoke-EmacsOverlay {
    param(
        [string]$OverlayDir,
        [string]$Label,
        [string]$SnapFile = "",
        [string]$JsonFile = "",
        [bool]$TimingOnly = $true,
        [bool]$Profile = $false,
        [bool]$RunBench = $false,
        [bool]$RunBuild = $false,
        [string]$CheckOldJson = "",
        [int]$InvokeTimeoutSec = 0,
        [int]$MaxForms = -1
    )

    $effectiveTimeout = if ($InvokeTimeoutSec -gt 0) { $InvokeTimeoutSec } else { $TimeoutSeconds }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $EmacsExe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = ($Mode -eq "batch")

    $ovUnix = Get-EmacsPathArg $OverlayDir
    $argList = New-Object System.Collections.Generic.List[string]
    if ($Mode -eq "batch") {
        $argList.Add("-Q")
        $argList.Add("--batch")
        $argList.Add("-l")
        $argList.Add("`"$probeUnix`"")
        $argList.Add("-f")
        $argList.Add("elpreload-probe-run-batch-overlay-env")
    } else {
        $argList.Add("--init-directory=`"$ovUnix`"")
    }
    $psi.Arguments = ($argList -join " ")

    $psi.EnvironmentVariables["ELPRELOAD_DIR"] = (Get-EmacsPathArg $IsolatedBundleDir)
    $psi.EnvironmentVariables["ELPRELOAD_LIB_DIR"] = $elDirUnix
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_MODE"] = $Mode
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_OVERLAY_DIR"] = $ovUnix
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_STATE_DIR"] = (Get-EmacsPathArg $IsolatedStateDir)
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_SUPPRESS_SERVER"] = "1"
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_TIMING_ONLY"] = $(if ($TimingOnly) { "1" } else { "0" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_PROFILE"] = $(if ($Profile) { "1" } else { "0" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_OUT_SNAP"] = $(if ($SnapFile) { Get-EmacsPathArg $SnapFile } else { "" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_OUT_JSON"] = $(if ($JsonFile) { Get-EmacsPathArg $JsonFile } else { "" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_NO_OBARRAY"] = $(if ($TimingOnly) { "1" } else { "0" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_BENCH"] = $(if ($RunBench) { "1" } else { "0" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_BUILD"] = $(if ($RunBuild) { "1" } else { "0" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_CHECK_OLD"] = $(if ($CheckOldJson) { Get-EmacsPathArg $CheckOldJson } else { "" })
    $psi.EnvironmentVariables["EMACS_NO_PRELOAD"] = "0"
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_PROBE_CHARS"] = $probeCharsValue
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_MAX_FORMS"] = $(if ($MaxForms -ge 0) { "$MaxForms" } else { "" })
    $psi.EnvironmentVariables["ELPRELOAD_EVAL_T0"] = (Get-EpochSecondsString)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $stdout = ""
    $stderr = ""
    $code = -1
    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        $exited = $proc.WaitForExit($effectiveTimeout * 1000)
        $sw.Stop()

        if (-not $exited) {
            Stop-ProcessTreeSafe -Process $proc
            $partialOut = ""
            $partialErr = ""
            try { $partialOut = $stdoutTask.GetAwaiter().GetResult() } catch {}
            try { $partialErr = $stderrTask.GetAwaiter().GetResult() } catch {}
            throw "Emacs timed out after ${effectiveTimeout}s (mode=$Mode, label=$Label, outputDir=$OutputDir).`nSTDERR:`n$partialErr`nSTDOUT:`n$partialOut"
        }

        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $code = $proc.ExitCode
    } finally {
        $proc.Dispose()
    }

    if ($code -ne 0) {
        throw "Emacs exited with code $code (mode=$Mode, label=$Label).`nSTDERR:`n$stderr`nSTDOUT:`n$stdout"
    }

    $snapObj = $null
    if (-not [string]::IsNullOrWhiteSpace($JsonFile) -and (Test-Path $JsonFile)) {
        $snapObj = Get-Content -Raw -Encoding UTF8 $JsonFile | ConvertFrom-Json
    }

    return [ordered]@{
        wallMs = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
        snap   = $snapObj
    }
}

Write-Host "=== elpreload Controlled Windows Evaluation (Vanilla vs Bundled ON) ===" -ForegroundColor Cyan
$emacsVerLine = (& $EmacsExe --version | Select-Object -First 1)
Write-Host "Emacs      : $EmacsExe ($emacsVerLine)"
Write-Host "Mode       : $Mode (warmup=$WarmupRuns, pure timing runs=$Runs)"
Write-Host "SourceDir  : $SourceInitDir (read-only; untouched)"
Write-Host "OutputDir  : $OutputDir (all generated files isolated here)"
foreach ($disabled in $disabledLines) { Write-Host "Disabled   : line $disabled" }
Write-Host ""

# Binary search over the number of init.el forms run, without elpreload, for
# the form after which drawing the frame at the end of startup gets slow.
if ($FindSlowDraw) {
    if ($Mode -ne "gui") { throw "-FindSlowDraw needs -Mode gui: batch runs never draw." }
    # Smaller rises than this are within the variation between runs.
    $minimumRiseMs = 30.0
    $measured = @{}
    $allForms = 1000000

    function Measure-Draw {
        param([int]$Count)
        if ($measured.ContainsKey($Count)) { return $measured[$Count] }
        $values = New-Object System.Collections.Generic.List[double]
        $snap = $null
        for ($i = 1; $i -le $Runs; $i++) {
            $json = Join-Path $OutputDir "forms-$Count-$i.json"
            $res = Invoke-EmacsOverlay -OverlayDir $OverlayVanillaDir -Label "forms-$Count" -JsonFile $json -MaxForms $Count
            $snap = $res.snap
            if ($null -eq $snap) { throw "No result with the first $Count forms." }
            if ($null -ne $snap.'init-error') { throw "init.el failed with the first $Count forms: $($snap.'init-error')" }
            $values.Add([double]$snap.timing.phases.'echo-message-ms')
        }
        $entry = [ordered]@{
            count = [math]::Min($Count, [int]$snap.'forms-total')
            total = [int]$snap.'forms-total'
            line  = $snap.'form-line'
            text  = $snap.'form-text'
            ms    = (Get-Stats $values.ToArray()).median
        }
        $measured[$Count] = $entry
        Write-Host ("      forms {0,4}/{1}: drawing {2} ms (line {3}: {4})" -f $entry.count, $entry.total, $entry.ms, $entry.line, $entry.text)
        return $entry
    }

    Write-Host "Searching init.el (median of $Runs runs per step; a window opens briefly each time)..."
    [void](Invoke-EmacsOverlay -OverlayDir $OverlayVanillaDir -Label "warmup" -JsonFile (Join-Path $OutputDir "warmup.json"))
    $none = Measure-Draw 0
    $full = Measure-Draw $allForms
    $rise = [math]::Round($full.ms - $none.ms, 1)
    $found = New-Object System.Collections.Generic.List[string]
    $found.Add("Without any init.el form (early-init.el and Emacs itself): $($none.ms) ms")
    $found.Add("With the whole init.el: $($full.ms) ms")
    if ($rise -lt $minimumRiseMs) {
        $found.Add("init.el adds only $rise ms, so the time comes from early-init.el or Emacs itself.")
    } else {
        $half = $none.ms + ($rise / 2.0)
        $low = 0
        $high = $full.total
        $lowEntry = $none
        $highEntry = $full
        while (($high - $low) -gt 1) {
            $middle = [int][math]::Floor(($low + $high) / 2)
            $entry = Measure-Draw $middle
            if ($entry.ms -gt $half) {
                $high = $middle
                $highEntry = $entry
            } else {
                $low = $middle
                $lowEntry = $entry
            }
        }
        $step = [math]::Round($highEntry.ms - $lowEntry.ms, 1)
        $found.Add("The time passes the half-way point at form $high of $($full.total), line $($highEntry.line): $($highEntry.text)")
        $found.Add("Before that form: $($lowEntry.ms) ms, with it: $($highEntry.ms) ms (+$step ms of the +$rise ms rise)")
        if ($step -lt ($rise / 2.0)) {
            $found.Add("That form explains less than half of the rise: other forms contribute as well.")
        }
    }

    $out = New-Object System.Collections.Generic.List[string]
    $out.Add("# Slow drawing at the end of startup")
    $out.Add("")
    $out.Add("- Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')")
    $out.Add("- Emacs: ``$EmacsExe``, $Runs run(s) per step, elpreload not loaded")
    if ($disabledLines.Count -gt 0) {
        $out.Add("- Commented out (-DisableLines):")
        foreach ($disabled in $disabledLines) { $out.Add("    - line $disabled") }
    }
    $out.Add("")
    foreach ($l in $found) { $out.Add("- $l") }
    $out.Add("")
    $out.Add("| forms run | line of the last one | drawing (ms) | beginning of that form |")
    $out.Add("|---:|---:|---:|---|")
    foreach ($e in ($measured.Values | Sort-Object { $_.count })) {
        $text = "$($e.text)".Replace("|", "\|")
        $out.Add(("| {0} | {1} | {2} | {3} |" -f $e.count, $e.line, $e.ms, $text))
    }
    $slowReport = Join-Path $OutputDir "slow-draw.md"
    [System.IO.File]::WriteAllLines($slowReport, $out, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ""
    foreach ($l in $found) { Write-Host $l }
    Write-Host "Report : $slowReport"
    exit 0
}

# Step 1: Build isolated preload.elc using Treatment overlay & scan old .elc files
$oldElcJson = Join-Path $OutputDir "old-elcs.json"
$prepTimeout = [math]::Max($TimeoutSeconds, 300)
Write-Host "[1/5] Building isolated preload.elc under %TEMP% (timeout=${prepTimeout}s)..."
$prepJson = Join-Path $OutputDir "prep.json"
$prep = Invoke-EmacsOverlay -OverlayDir $OverlayBundledDir -Label "prep-build" -JsonFile $prepJson -TimingOnly $false -Profile $false -RunBuild $true -CheckOldJson $oldElcJson -InvokeTimeoutSec $prepTimeout
Write-Host ("      Prep completed in {0} ms (elpreload booted={1})" -f $prep.wallMs, $prep.snap.elpreload.booted)

$oldElcs = @()
if (Test-Path $oldElcJson) {
    $parsedOld = Get-Content -Raw -Encoding UTF8 $oldElcJson | ConvertFrom-Json
    if ($null -ne $parsedOld) { $oldElcs = @($parsedOld) }
}

$phaseKeys = @(
    "spawn-to-early-ms",
    "early-init-ms",
    "pre-init-ms",
    "init-file-ms",
    "bundle-load-ms",
    "init-other-ms",
    "after-init-hook-ms",
    "before-command-line-ms",
    "command-line-ms",
    "echo-message-ms",
    "after-command-line-ms",
    "startup-cpu-ms",
    "emacs-startup-hook-ms",
    "window-setup-hook-ms",
    "total-emacs-ms",
    "total-from-spawn-ms"
)

function Measure-PureTimingSeries {
    param([string]$OverlayDir, [string]$Tag)
    for ($w = 1; $w -le $WarmupRuns; $w++) {
        $tmpJ = Join-Path $OutputDir "warmup-$Tag-$w.json"
        [void](Invoke-EmacsOverlay -OverlayDir $OverlayDir -Label "warmup-$Tag" -JsonFile $tmpJ -TimingOnly $true -Profile $false)
    }
    $walls = New-Object System.Collections.Generic.List[double]
    $inits = New-Object System.Collections.Generic.List[double]
    $phaseLists = @{}
    foreach ($k in $phaseKeys) { $phaseLists[$k] = New-Object System.Collections.Generic.List[double] }
    $lastRes = $null
    for ($i = 1; $i -le $Runs; $i++) {
        $jFile = Join-Path $OutputDir "timing-$Tag-$i.json"
        $res = Invoke-EmacsOverlay -OverlayDir $OverlayDir -Label "timing-$Tag-$i" -JsonFile $jFile -TimingOnly $true -Profile $false
        $walls.Add([double]$res.wallMs)
        if ($null -ne $res.snap -and $null -ne $res.snap.timing.'init-sec' -and $res.snap.timing.'init-sec' -ne $false) {
            $inits.Add([math]::Round([double]$res.snap.timing.'init-sec' * 1000.0, 1))
        }
        if ($null -ne $res.snap -and $null -ne $res.snap.timing.phases) {
            foreach ($k in $phaseKeys) {
                $prop = $res.snap.timing.phases.PSObject.Properties[$k]
                if ($null -ne $prop) {
                    $phaseLists[$k].Add([double]$prop.Value)
                }
            }
        }
        if ($null -ne $res.snap -and $null -ne $res.snap.'init-error') {
            throw "init.el failed during timing run $Tag $i (a failed init would look fast): $($res.snap.'init-error')"
        }
        $lastRes = $res
        Write-Host ("      {0,-7} run {1}/{2}: wall={3} ms (elpreload-loaded={4}, disk-loads={5})" -f `
            $Tag, $i, $Runs, $res.wallMs, $res.snap.elpreload.loaded, $res.snap.timing.'disk-load-count')
    }
    $phaseMedians = [ordered]@{}
    foreach ($k in $phaseKeys) {
        $phaseMedians[$k] = (Get-Stats $phaseLists[$k].ToArray()).median
    }
    return [ordered]@{
        wallStats    = (Get-Stats $walls.ToArray())
        initStats    = (Get-Stats $inits.ToArray())
        phaseMedians = $phaseMedians
        last         = $lastRes
    }
}

# Step 2: Pure timing runs for Control (True Vanilla: zero elpreload)
Write-Host "[2/5] Measuring Control (True Vanilla, zero elpreload)..."
$ctrl = Measure-PureTimingSeries -OverlayDir $OverlayVanillaDir -Tag "vanilla"

# Step 3: Pure timing runs for Treatment (elpreload ON)
Write-Host "[3/5] Measuring Treatment (elpreload ON)..."
$trt = Measure-PureTimingSeries -OverlayDir $OverlayBundledDir -Tag "bundled"

# Step 4: Dedicated full-profile (load + require) + full-obarray + runtime-bench runs
Write-Host "[4/5] Capturing full load/require profile, full obarray snapshots, and runtime bench..."
$ctrlSnapFile = Join-Path $OutputDir "snap-vanilla.eld"
$ctrlJsonFile = Join-Path $OutputDir "snap-vanilla.json"
$trtSnapFile  = Join-Path $OutputDir "snap-bundled.eld"
$trtJsonFile  = Join-Path $OutputDir "snap-bundled.json"
$ctrlFull = Invoke-EmacsOverlay -OverlayDir $OverlayVanillaDir -Label "full-vanilla" -SnapFile $ctrlSnapFile -JsonFile $ctrlJsonFile -TimingOnly $false -Profile $true -RunBench $true
$trtFull  = Invoke-EmacsOverlay -OverlayDir $OverlayBundledDir -Label "full-bundled" -SnapFile $trtSnapFile  -JsonFile $trtJsonFile  -TimingOnly $false -Profile $true -RunBench $true

# Step 5: Strict Vanilla vs Bundled full obarray equivalence check
Write-Host "[5/5] Running strict Vanilla-vs-Bundled full obarray equivalence check..."
$diffJsonFile = Join-Path $OutputDir "diff.json"
$diffPsi = New-Object System.Diagnostics.ProcessStartInfo
$diffPsi.FileName = $EmacsExe
$diffPsi.UseShellExecute = $false
$diffPsi.RedirectStandardOutput = $true
$diffPsi.RedirectStandardError = $true
$diffPsi.CreateNoWindow = $true
$diffPsi.Arguments = "-Q --batch -L `"$elDirUnix`" -l elpreload-diag -f elpreload-diag-compare-cli"
$diffPsi.EnvironmentVariables["ELPRELOAD_BASE_SNAP"] = (Get-EmacsPathArg $ctrlSnapFile)
$diffPsi.EnvironmentVariables["ELPRELOAD_BUNDLED_SNAP"] = (Get-EmacsPathArg $trtSnapFile)
$diffPsi.EnvironmentVariables["ELPRELOAD_DIFF_JSON"] = (Get-EmacsPathArg $diffJsonFile)
$diffPsi.EnvironmentVariables["ELPRELOAD_STRICT_HOOK_ORDER"] = $(if ($StrictHookOrder) { "1" } else { "0" })

# Never read a verdict left over from an earlier run in a reused -OutputDir.
if (Test-Path -LiteralPath $diffJsonFile) { Remove-Item -LiteralPath $diffJsonFile -Force }
$diffProc = New-Object System.Diagnostics.Process
$diffProc.StartInfo = $diffPsi
$diffErr = ""
$diffCode = $null
try {
    [void]$diffProc.Start()
    $diffOutTask = $diffProc.StandardOutput.ReadToEndAsync()
    $diffErrTask = $diffProc.StandardError.ReadToEndAsync()
    if (-not $diffProc.WaitForExit($TimeoutSeconds * 1000)) {
        Stop-ProcessTreeSafe -Process $diffProc
        throw "Equivalence diff process timed out after ${TimeoutSeconds}s."
    }
    [void]$diffOutTask.GetAwaiter().GetResult()
    $diffErr = $diffErrTask.GetAwaiter().GetResult()
    $diffCode = $diffProc.ExitCode
} finally {
    $diffProc.Dispose()
}
# elpreload-diag-compare-cli exits 0 (equivalent) or 1 (differences found).
if ($diffCode -ne 0 -and $diffCode -ne 1) {
    throw "Equivalence diff failed with exit code $diffCode.`nSTDERR:`n$diffErr"
}

if (-not (Test-Path $diffJsonFile)) {
    throw "Equivalence diff did not produce $diffJsonFile.`nSTDERR:`n$diffErr"
}
$diffObj = Get-Content -Raw -Encoding UTF8 $diffJsonFile | ConvertFrom-Json

$wallGainPct = if ($ctrl.wallStats.median -gt 0) {
    [math]::Round((($ctrl.wallStats.median - $trt.wallStats.median) / $ctrl.wallStats.median) * 100.0, 1)
} else { 0.0 }

$ctrlProf = $ctrlFull.snap.timing.profile
$trtProf  = $trtFull.snap.timing.profile

# Build comprehensive Markdown report
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("# elpreload Controlled Evaluation Report (Vanilla vs Bundled ON)")
$lines.Add("")
$lines.Add("- Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')")
$lines.Add("- Emacs: ``$EmacsExe`` ($emacsVerLine)")
$lines.Add("- Mode: ``$Mode`` (warmup=$WarmupRuns, pure timing runs=$Runs)")
$lines.Add("- Control (Vanilla): ``init.el`` neither loads nor boots elpreload (``elpreload.loaded=$($ctrl.last.snap.elpreload.loaded)``)")
$lines.Add("- Treatment (Bundled): isolated ``%TEMP%`` copy, boot $bootPlacement (``modules=$($trt.last.snap.elpreload.modules)``)")
$lines.Add("- Isolation: live ``$SourceInitDir`` read-only; all artifacts under ``$OutputDir``")
if ($disabledLines.Count -gt 0) {
    $lines.Add("- Commented out in both copies (-DisableLines):")
    foreach ($disabled in $disabledLines) { $lines.Add("    - line $disabled") }
}
$lines.Add("- Native Comp available: ``$($trtFull.snap.'native-comp-available')`` / package-quickstart: ``$($trtFull.snap.'package-quickstart')`` (file present: ``$($ctrl.last.snap.'package-quickstart-file-exists')``)")
$lines.Add("")

$lines.Add("## 1. Startup Performance Summary (Pure Timing Runs)")
$lines.Add("")
$lines.Add("| Metric | Control (Vanilla) | Treatment (elpreload ON) | Change |")
$lines.Add("|---|---:|---:|---:|")
$lines.Add(("| Wall-clock median (ms) | {0} | {1} | {2} |" -f $ctrl.wallStats.median, $trt.wallStats.median, (Format-Change $wallGainPct)))
$lines.Add(("| Wall-clock min / max (ms) | {0} / {1} | {2} / {3} | - |" -f $ctrl.wallStats.min, $ctrl.wallStats.max, $trt.wallStats.min, $trt.wallStats.max))
if ($ctrl.initStats.count -gt 0 -and $trt.initStats.count -gt 0) {
    $initGainPct = if ($ctrl.initStats.median -gt 0) {
        [math]::Round((($ctrl.initStats.median - $trt.initStats.median) / $ctrl.initStats.median) * 100.0, 1)
    } else { 0.0 }
    $lines.Add(("| Emacs init-time median (ms) | {0} | {1} | {2} |" -f $ctrl.initStats.median, $trt.initStats.median, (Format-Change $initGainPct)))
}
$lines.Add(("| Real disk loads (after-load) | {0} | {1} (short-circuited: {2}) | - |" -f `
    $ctrl.last.snap.timing.'disk-load-count', $trt.last.snap.timing.'disk-load-count', $trt.last.snap.elpreload.'short-circuit-count'))
$lines.Add(("| GC count / elapsed (s) | {0} / {1} | {2} / {3} | - |" -f `
    $ctrl.last.snap.timing.'gcs-done', [math]::Round([double]$ctrl.last.snap.timing.'gc-elapsed', 3),
    $trt.last.snap.timing.'gcs-done', [math]::Round([double]$trt.last.snap.timing.'gc-elapsed', 3)))
$lines.Add("")

$lines.Add("## 2. Full Startup Phase Breakdown (Median ms, All Startup Work)")
$lines.Add("")
$lines.Add("| Startup Phase | Vanilla (ms) | Bundled ON (ms) | Delta (ms) |")
$lines.Add("|---|---:|---:|---:|")
$phaseDisplay = @(
    @("1. Process spawn -> early-init.el (OS/pdmp/C init)", "spawn-to-early-ms"),
    @("2. early-init.el execution",                         "early-init-ms"),
    @("3. early-init.el -> init.el (GUI frame / packages)", "pre-init-ms"),
    @("4. init.el total",                                   "init-file-ms"),
    @("   - 4a. preload.elc load",                           "bundle-load-ms"),
    @("   - 4b. init.el other evaluation",                  "init-other-ms"),
    @("5. after-init-hook",                                 "after-init-hook-ms"),
    @("6. after-init-hook -> command-line-1 (warnings / *scratch*)", "before-command-line-ms"),
    @("7. command-line-1 (arguments / initial screen)",     "command-line-ms"),
    @("   - 7a. startup echo area message",                 "echo-message-ms"),
    @("8. command-line-1 end -> emacs-startup-hook",        "after-command-line-ms"),
    @("9. emacs-startup-hook",                              "emacs-startup-hook-ms"),
    @("10. window-setup-hook (GUI display ready)",          "window-setup-hook-ms"),
    @("Subtotal: spawn -> window-setup-hook",               "total-from-spawn-ms")
)
foreach ($row in $phaseDisplay) {
    $lbl = $row[0]
    $key = $row[1]
    $cv  = [double]$ctrl.phaseMedians[$key]
    $tv  = [double]$trt.phaseMedians[$key]
    $dlt = [math]::Round(($tv - $cv), 1)
    $sign = if ($dlt -gt 0) { "+$dlt" } else { "$dlt" }
    $lines.Add(("| {0} | {1} | {2} | {3} |" -f $lbl, $cv, $tv, $sign))
}
$ctrlExitOverhead = [math]::Round([math]::Max(0.0, ($ctrl.wallStats.median - [double]$ctrl.phaseMedians["total-from-spawn-ms"])), 1)
$trtExitOverhead  = [math]::Round([math]::Max(0.0, ($trt.wallStats.median  - [double]$trt.phaseMedians["total-from-spawn-ms"])), 1)
$lines.Add(("| 11. Probe finalize & process exit overhead | {0} | {1} | - |" -f $ctrlExitOverhead, $trtExitOverhead))
$lines.Add(("| **Total Wall-clock median** | **{0}** | **{1}** | **{2}** |" -f $ctrl.wallStats.median, $trt.wallStats.median, (Format-Change $wallGainPct)))
$lines.Add("")

if ($probeCharNumbers.Count -gt 0) {
    $lines.Add("Font lookups of -ProbeChars (Vanilla, last timing run; in this order, each once, before the first redisplay):")
    $lines.Add("")
    $lines.Add("| Character | Lookup (ms) | Font family |")
    $lines.Add("|---|---:|---|")
    foreach ($lookup in @($ctrl.last.snap.'char-lookups')) {
        if ($null -eq $lookup) { continue }
        $family = if ($null -eq $lookup.font) { "(none)" } else { $lookup.font }
        $lines.Add(("| U+{0:X4} | {1} | {2} |" -f $lookup.char, $lookup.ms, $family))
    }
    $lines.Add("")
}

$lines.Add("Files loaded between after-init-hook and emacs-startup-hook (last timing run; elpreload does not accelerate these):")
$lines.Add("")
foreach ($side in @(@("Vanilla", $ctrl), @("ON", $trt))) {
    $late = @($side[1].last.snap.'loads-after-init-hook')
    $names = ($late | ForEach-Object { Split-Path -Leaf $_ }) -join ", "
    if ($late.Count -eq 0) { $names = "(none)" }
    $lines.Add(("- {0}: {1} file(s): {2}" -f $side[0], $late.Count, $names))
}
$lines.Add("")

$lines.Add("Between command-line-1 and emacs-startup-hook (rows 7 and 8):")
$lines.Add("")
foreach ($side in @(@("Vanilla", $ctrl, "snap-vanilla.json"), @("ON", $trt, "snap-bundled.json"))) {
    $wall = [math]::Round([double]$side[1].phaseMedians["command-line-ms"] + [double]$side[1].phaseMedians["after-command-line-ms"], 1)
    $first = $side[1].last.snap.'first-redisplay'
    if ($null -eq $first) { $first = "(none seen)" }
    $lines.Add(("- {0}: wall {1} ms, processor {2} ms, redisplays {3}, first redisplay of the startup in: {4}" -f `
        $side[0], $wall, $side[1].phaseMedians["startup-cpu-ms"], $side[1].last.snap.'redisplays-before-startup-hook', $first))
}
$lines.Add("")
$lines.Add("Processor time advances in steps of the system timer (about 15.6 ms on Windows), so it means little for a stretch of a few tens of milliseconds.")
$lines.Add("")
foreach ($side in @(@("Vanilla", "snap-vanilla.json"), @("ON", "snap-bundled.json"))) {
    $profileFile = Join-Path $OutputDir "$($side[1]).cpu-profile.txt"
    if (Test-Path -LiteralPath $profileFile) {
        $lines.Add("Processor profile of that stretch, $($side[0]) (detailed run):")
        $lines.Add("")
        $lines.Add('```text')
        foreach ($l in (Get-Content -Encoding UTF8 -LiteralPath $profileFile)) { $lines.Add($l) }
        $lines.Add('```')
        $lines.Add("")
    }
}

$lines.Add("## 3. Functional Equivalence (Vanilla vs Bundled ON, Full obarray)")
$lines.Add("")
$eqVerdict = if ($diffObj.equivalent -eq $true) { "PASS" } else { "FAIL" }
$lines.Add("- Verdict: **$eqVerdict** (diffs=$($diffObj.'diff-count'), advisories=$($diffObj.'advisory-count'))")
if ($diffObj.'diff-count' -gt 0) {
    $lines.Add("")
    $lines.Add("### Differences")
    foreach ($d in $diffObj.diffs) {
        $lines.Add(("- [{0}/{1}] base={2} | bundled={3}" -f $d.section, $d.key, ($d.baseline | ConvertTo-Json -Compress), ($d.bundled | ConvertTo-Json -Compress)))
    }
}
if ($diffObj.'advisory-count' -gt 0) {
    $lines.Add("")
    $lines.Add("### Advisories (non-breaking)")
    foreach ($a in $diffObj.advisories) {
        if ($a.section -eq "loader-infra-avoided") {
            $detail = ($a.baseline | ConvertTo-Json -Compress)
            $lines.Add(("- [{0}/{1}] avoided startup loader/macro infrastructure: {2}" -f $a.section, $a.key, $detail))
        } else {
            $lines.Add(("- [{0}/{1}] hook order differed with identical member set" -f $a.section, $a.key))
        }
    }
}
$lines.Add("")

$lines.Add("## 4. Runtime Speed & Function Implementation")
$lines.Add("")
$lines.Add(("- Runtime benchmark ratios (ON / Vanilla): ``{0}``" -f ($diffObj.'runtime-ratios' | ConvertTo-Json -Compress)))
$lines.Add(("- Function kinds Vanilla: ``{0}``" -f ($diffObj.'function-kinds'.baseline | ConvertTo-Json -Compress)))
$lines.Add(("- Function kinds ON     : ``{0}``" -f ($diffObj.'function-kinds'.bundled | ConvertTo-Json -Compress)))
$lines.Add("")

$lines.Add("## 5. Complete Load & Require Profile (early-init.el through window-setup-hook)")
$lines.Add("")
if ($null -ne $ctrlProf -and $ctrlProf -ne $false -and $null -ne $trtProf -and $trtProf -ne $false) {
    $lines.Add(("- Vanilla : disk-loads={0}, load-calls={1}, require-calls={2}, sum(self-ms)={3} ms" -f `
        $ctrlProf.'disk-load-count', $ctrlProf.'profiled-load-calls', $ctrlProf.'profiled-require-calls', $ctrlProf.'total-self-ms'))
    $lines.Add(("- Bundled : disk-loads={0}, load-calls={1}, require-calls={2}, short-circuited={3}, sum(self-ms)={4} ms" -f `
        $trtProf.'disk-load-count', $trtProf.'profiled-load-calls', $trtProf.'profiled-require-calls', $trtProf.'short-circuited-calls', $trtProf.'total-self-ms'))
    $lines.Add("")
    $lines.Add("### By Category (Vanilla)")
    $lines.Add("")
    $lines.Add("| Category | Calls | Self Time (ms) |")
    $lines.Add("|---|---:|---:|")
    foreach ($c in $ctrlProf.'by-category') {
        $lines.Add(("| {0} | {1} | {2} |" -f $c.category, $c.count, $c.'self-ms'))
    }
    $lines.Add("")
    $lines.Add("### By Category (Bundled ON)")
    $lines.Add("")
    $lines.Add("| Category | Calls | Self Time (ms) |")
    $lines.Add("|---|---:|---:|")
    foreach ($c in $trtProf.'by-category') {
        $lines.Add(("| {0} | {1} | {2} |" -f $c.category, $c.count, $c.'self-ms'))
    }
    $lines.Add("")
    $lines.Add("### Slowest Load/Require Top 20 (Vanilla, by self-ms)")
    foreach ($t in ($ctrlProf.'top-loads' | Select-Object -First 20)) {
        $lines.Add(("- self={0,7} ms (total={1,7} ms) [{2}/{3}] ``{4}``" -f $t.'self-ms', $t.'total-ms', $t.kind, $t.category, $t.file))
    }
    $lines.Add("")
    $lines.Add("### Slowest Load/Require Top 20 (Bundled ON, by self-ms)")
    foreach ($t in ($trtProf.'top-loads' | Select-Object -First 20)) {
        $lines.Add(("- self={0,7} ms (total={1,7} ms) [{2}/{3}] ``{4}``" -f $t.'self-ms', $t.'total-ms', $t.kind, $t.category, $t.file))
    }
    $lines.Add("")
}

$lines.Add("## 6. Environment Hints")
$lines.Add("")
if ($trtFull.snap.'package-quickstart' -ne $true) {
    $lines.Add("- ``package-quickstart`` is disabled. Adding ``(setq package-quickstart t)`` to ``early-init.el`` and running ``M-x package-quickstart-refresh`` reduces Phase 3 (package activation) I/O.")
}
if ($oldElcs.Count -gt 0) {
    $lines.Add("- Found $($oldElcs.Count) ``.elc`` files compiled by a different Emacs major version under ``$SourceInitDir``. Recompiling them eliminates macro-expansion diffs between Vanilla and ON.")
}
$lines.Add("- On Windows, adding Emacs install directory and ``$SourceInitDir`` to Windows Defender exclusions further reduces Phase 1-4 file open latency.")

$reportPath = Join-Path $OutputDir "report.md"
[System.IO.File]::WriteAllLines($reportPath, $lines, (New-Object System.Text.UTF8Encoding($false)))

$summaryObj = [ordered]@{
    emacs         = $EmacsExe
    version       = $emacsVerLine
    mode          = $Mode
    runs          = $Runs
    sourceInitDir = $SourceInitDir
    isolated      = $true
    vanillaWall   = $ctrl.wallStats
    bundledWall   = $trt.wallStats
    vanillaInit   = $ctrl.initStats
    bundledInit   = $trt.initStats
    vanillaPhases = $ctrl.phaseMedians
    bundledPhases = $trt.phaseMedians
    wallGainPct   = $wallGainPct
    equivalent    = ($diffObj.equivalent -eq $true)
    diffCount     = $diffObj.'diff-count'
    advisoryCount = $diffObj.'advisory-count'
    oldElcCount   = $oldElcs.Count
}
$summaryPath = Join-Path $OutputDir "summary.json"
[System.IO.File]::WriteAllText($summaryPath, ($summaryObj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

Write-Host ""
Write-Host "=== Summary (True Vanilla vs Bundled ON) ===" -ForegroundColor Green
Write-Host ("Wall-clock median : Vanilla={0} ms -> ON={1} ms ({2})" -f $ctrl.wallStats.median, $trt.wallStats.median, (Format-Change $wallGainPct))
foreach ($lookup in @($ctrl.last.snap.'char-lookups')) {
    if ($null -eq $lookup) { continue }
    Write-Host ("Char lookup       : U+{0:X4} {1} ms, font: {2}" -f $lookup.char, $lookup.ms, $lookup.font)
}
if ($Mode -eq "gui") {
    Write-Host ("Startup message   : Vanilla={0} ms -> ON={1} ms" -f `
        $ctrl.phaseMedians["echo-message-ms"], $trt.phaseMedians["echo-message-ms"])
}
if ($ctrl.initStats.count -gt 0 -and $trt.initStats.count -gt 0) {
    Write-Host ("Emacs init median : Vanilla={0} ms -> ON={1} ms" -f $ctrl.initStats.median, $trt.initStats.median)
}
Write-Host ("Real disk loads   : Vanilla={0} -> ON={1} (short-circuit={2})" -f `
    $ctrl.last.snap.timing.'disk-load-count', $trt.last.snap.timing.'disk-load-count', $trt.last.snap.elpreload.'short-circuit-count')
Write-Host ("Equivalence       : {0} (diffs={1}, advisories={2})" -f $eqVerdict, $diffObj.'diff-count', $diffObj.'advisory-count')
if ($oldElcs.Count -gt 0) {
    Write-Host ("Notice            : {0} old-Emacs .elc files detected (see report.md)" -f $oldElcs.Count) -ForegroundColor Yellow
}
Write-Host "Report            : $reportPath"

if ($diffObj.equivalent -ne $true) {
    exit 1
}
exit 0
