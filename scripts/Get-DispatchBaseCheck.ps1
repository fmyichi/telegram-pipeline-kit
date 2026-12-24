<#
.SYNOPSIS
  Emit or verify DISPATCH paper base-check lines from git blobs.

.DESCRIPTION
  Emit prints one base-check line per path, computed from the blob at the
  named commit. Verify reads the Base section of a paper, takes the commit
  named there, and checks every path, byte count, and SHA-256 claim against
  those blobs. A claim shorter than 64 hex characters is a prefix check.
  Byte counts must match exactly. Exit code is non-zero when any claim fails.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Emit', 'Verify')]
    [string]$Mode,

    [string]$RepoRoot = '',
    [string]$Commit = '',
    [string[]]$Path = @(),
    [string]$PaperPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-DispatchBaseCheckRepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
}

function Format-DispatchBaseCheckByteCount([int64]$Count) {
    $digits = [string]$Count
    $groups = New-Object System.Collections.Generic.List[string]
    while ($digits.Length -gt 3) {
        [void]$groups.Insert(0, $digits.Substring($digits.Length - 3))
        $digits = $digits.Substring(0, $digits.Length - 3)
    }
    [void]$groups.Insert(0, $digits)
    return ($groups -join ',')
}

function Get-DispatchBaseCheckBlob {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Rev,
        [Parameter(Mandatory = $true)][string]$RelPath
    )
    $spec = $Rev + ':' + ($RelPath -replace '\\', '/')
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'git'
        $psi.Arguments = ('-C "{0}" cat-file blob "{1}"' -f ($Repo -replace '"', ''), ($spec -replace '"', ''))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $out = [System.IO.File]::Create($tmp)
        try { $proc.StandardOutput.BaseStream.CopyTo($out) }
        finally { $out.Dispose() }
        $err = $proc.StandardError.ReadToEnd()
        [void]$proc.WaitForExit()
        if ($proc.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BLOB_MISSING'; Bytes = [int64]0; Sha256 = ''; Detail = $err.Trim() }
        }
        $len = (Get-Item -LiteralPath $tmp).Length
        $sha = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        return [pscustomobject]@{ Ok = $true; Reason = ''; Bytes = [int64]$len; Sha256 = $sha; Detail = '' }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Resolve-DispatchBaseCheckCommit([string]$Repo, [string]$Rev) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & git -C $Repo rev-parse --verify ($Rev + '^{commit}') 2>&1
    $code = [int]$LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0) { return '' }
    return (([string]$out).Trim().ToLowerInvariant())
}

$repo = Get-DispatchBaseCheckRepoRoot -Hint $RepoRoot

if ($Mode -eq 'Emit') {
    if ([string]::IsNullOrWhiteSpace($Commit) -or @($Path).Count -eq 0) {
        Write-Output 'DISPATCH_BASE_CHECK=FAIL reason=EMIT_ARGS'
        exit 2
    }
    $full = Resolve-DispatchBaseCheckCommit -Repo $repo -Rev $Commit
    if ([string]::IsNullOrWhiteSpace($full)) {
        Write-Output ('DISPATCH_BASE_CHECK=FAIL reason=COMMIT_MISSING commit=' + $Commit)
        exit 1
    }
    $fail = 0
    foreach ($rel in @($Path)) {
        $blob = Get-DispatchBaseCheckBlob -Repo $repo -Rev $full -RelPath $rel
        if (-not [bool]$blob.Ok) {
            Write-Output ('DISPATCH_BASE_CHECK_FAIL path=' + $rel + ' reason=BLOB_MISSING')
            $fail++
            continue
        }
        $shown = Format-DispatchBaseCheckByteCount -Count ([int64]$blob.Bytes)
        Write-Output ('- `{0}` — {1} bytes, SHA-256 `{2}`' -f ($rel -replace '\\', '/'), $shown, [string]$blob.Sha256)
    }
    if ($fail -ne 0) { exit 1 }
    exit 0
}

if ([string]::IsNullOrWhiteSpace($PaperPath) -or -not (Test-Path -LiteralPath $PaperPath -PathType Leaf)) {
    Write-Output 'DISPATCH_BASE_CHECK=FAIL reason=PAPER_MISSING'
    exit 2
}

$paperText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $PaperPath).Path)
$baseMatch = [regex]::Match($paperText, '(?im)^Base:\s*.*?@\s*([0-9a-fA-F]{7,40})\b')
if (-not $baseMatch.Success) {
    Write-Output 'DISPATCH_BASE_CHECK=FAIL reason=BASE_COMMIT_MISSING'
    exit 1
}
$paperCommit = $baseMatch.Groups[1].Value

$section = $paperText
$baseAt = [regex]::Match($paperText, '(?im)^Base:')
if ($baseAt.Success) {
    $rest = $paperText.Substring($baseAt.Index)
    $next = [regex]::Match($rest.Substring(1), '(?m)^## ')
    if ($next.Success) { $section = $rest.Substring(0, $next.Index + 1) }
    else { $section = $rest }
}

$claimRx = [regex]'`([^`]+)`\s+[—\-]\s+([0-9][0-9,]*)\s+bytes,\s+SHA-256\s+`([0-9a-fA-F]+)`'
$claims = @($claimRx.Matches($section))
if ($claims.Count -eq 0) {
    Write-Output 'DISPATCH_BASE_CHECK=FAIL reason=NO_CLAIMS'
    exit 1
}

$fullCommit = Resolve-DispatchBaseCheckCommit -Repo $repo -Rev $paperCommit
if ([string]::IsNullOrWhiteSpace($fullCommit)) {
    Write-Output ('DISPATCH_BASE_CHECK=FAIL reason=COMMIT_MISSING commit=' + $paperCommit)
    exit 1
}

$failCount = 0
foreach ($claim in $claims) {
    $rel = [string]$claim.Groups[1].Value
    $byteText = ([string]$claim.Groups[2].Value) -replace ',', ''
    $wantBytes = [int64]0
    if (-not [int64]::TryParse($byteText, [ref]$wantBytes)) {
        Write-Output ('DISPATCH_BASE_CHECK_FAIL path=' + $rel + ' reason=BYTE_COUNT_UNREADABLE claim=' + $claim.Value)
        $failCount++
        continue
    }
    $wantSha = ([string]$claim.Groups[3].Value).ToLowerInvariant()
    $blob = Get-DispatchBaseCheckBlob -Repo $repo -Rev $fullCommit -RelPath $rel
    if (-not [bool]$blob.Ok) {
        Write-Output ('DISPATCH_BASE_CHECK_FAIL path=' + $rel + ' reason=BLOB_MISSING bytes=' + $wantBytes + ' sha=' + $wantSha)
        $failCount++
        continue
    }
    $byteOk = ([int64]$blob.Bytes -eq $wantBytes)
    $shaOk = $false
    if ($wantSha.Length -eq 64) { $shaOk = ([string]$blob.Sha256 -eq $wantSha) }
    elseif ($wantSha.Length -gt 0 -and $wantSha.Length -lt 64) { $shaOk = ([string]$blob.Sha256).StartsWith($wantSha) }
    if (-not $byteOk -or -not $shaOk) {
        $why = @()
        if (-not $byteOk) { $why += ('bytes got=' + $blob.Bytes + ' claim=' + $wantBytes) }
        if (-not $shaOk) { $why += ('sha got=' + $blob.Sha256 + ' claim=' + $wantSha) }
        Write-Output ('DISPATCH_BASE_CHECK_FAIL path=' + $rel + ' reason=' + ($why -join ';'))
        $failCount++
        continue
    }
    Write-Output ('DISPATCH_BASE_CHECK_OK path=' + $rel + ' bytes=' + $blob.Bytes + ' sha256=' + $blob.Sha256)
}

if ($failCount -ne 0) {
    Write-Output ('DISPATCH_BASE_CHECK=FAIL count=' + $failCount + ' commit=' + $fullCommit)
    exit 1
}
Write-Output ('DISPATCH_BASE_CHECK=PASS count=' + $claims.Count + ' commit=' + $fullCommit)
exit 0
