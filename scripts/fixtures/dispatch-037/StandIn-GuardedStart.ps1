<#
  DISPATCH-037 VAL_SWITCH_START_NO_HANG stand-in.
  Writes GUARDED_START_RESULT to -ResultPath, spawns a long-lived child that
  inherits stdio, then exits (mimics Guarded Start launching Watch).
#>
param(
    [string]$RepoRoot = '',
    [string]$ResultPath = '',
    [switch]$OverrideShutdown
)
$ErrorActionPreference = 'Stop'
$marker = Join-Path $PSScriptRoot 'child.alive'
$childPs1 = Join-Path $PSScriptRoot 'LongChild.ps1'
if (-not (Test-Path -LiteralPath $childPs1)) {
    [System.IO.File]::WriteAllText($childPs1, "Start-Sleep -Seconds 600`n")
}
$child = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
    -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $childPs1 + '"') `
    -PassThru -WindowStyle Hidden
[System.IO.File]::WriteAllText($marker, ([string]$child.Id))
if (-not [string]::IsNullOrWhiteSpace($ResultPath)) {
    $out = @(
        ('GUARDED_START_REPO=' + $RepoRoot)
        ('GUARDED_START_RESULT=STARTED pid=' + $child.Id + ' mode=Watch')
    )
    [System.IO.File]::WriteAllText($ResultPath, (($out -join [Environment]::NewLine) + [Environment]::NewLine))
}
exit 0
