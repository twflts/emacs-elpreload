<#
.SYNOPSIS
    Find the init.el form that makes the drawing at the end of startup slow.

.DESCRIPTION
    Starts Emacs with only the first N top-level forms of your init.el, times
    the startup echo area message (which draws the frame), and narrows N down
    by binary search.  elpreload is not loaded, and your live ~/.emacs.d/ is
    only read: the same isolation as scripts/eval-windows.ps1 applies.
    The result is written to slow-draw.md in the output directory.

    -DisableLines (line numbers separated by commas, as for eval-windows.ps1)
    comments lines out in the copy first, to look for a second slow form once
    the first is known.  The forms are then counted without those lines.

    A form that is slow only together with a later one, or a large form such as
    a whole (eval-and-compile ...) block, is located only as far as the form.

.EXAMPLE
    .\scripts\find-slow-draw.ps1 -EmacsPath "C:\emacs\bin\emacs.exe"
#>
[CmdletBinding()]
param(
    [string]$EmacsPath = "emacs.exe",
    [string]$InitDir = "",
    [string]$OutputDir = "",
    [ValidateRange(1, 20)]
    [int]$Runs = 3,
    [ValidateRange(10, 600)]
    [int]$TimeoutSeconds = 60,
    [string]$DisableLines = ""
)

& (Join-Path $PSScriptRoot "eval-windows.ps1") -FindSlowDraw -Mode gui -EmacsPath $EmacsPath `
    -InitDir $InitDir -OutputDir $OutputDir -Runs $Runs -TimeoutSeconds $TimeoutSeconds `
    -DisableLines $DisableLines
exit $LASTEXITCODE
