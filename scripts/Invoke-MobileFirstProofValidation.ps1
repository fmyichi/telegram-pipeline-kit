<#
.SYNOPSIS
  Fixed read-only validator for mobile-first Telegram E2E fixtures (011 / 012).

.DESCRIPTION
  Pipeline-owned suites `mobile_first_telegram_e2e_011` and `mobile_first_telegram_e2e_012`.
  Checks exact fixture path, UTF-8/LF encoding, and content for the selected SuiteId.
  Optional LocalValidation matrix uses owned fixtures under .pipeline-local only
  (never operational stores). No arbitrary Job path/suite fallback.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [ValidateSet('mobile_first_telegram_e2e_011', 'mobile_first_telegram_e2e_012')]
    [string]$SuiteId = 'mobile_first_telegram_e2e_011',
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

# Explicit fixed profiles only (011 + 012). No caller-supplied fixture path.
$script:MobileFirstProofProfiles = @{
    'mobile_first_telegram_e2e_011' = @{
        FixtureRel   = 'docs/fixtures/mobile-first/telegram-e2e-011.md'
        FixtureText  = "# Telegram E2E 011`nmode: single-job-proof`n"
        FixtureSha256 = '2C896CC1C70E44A4024A9833BF92ABDF248D1789BE96DD722D07BB808EBADC04'
        LeafName     = 'telegram-e2e-011.md'
    }
    'mobile_first_telegram_e2e_012' = @{
        FixtureRel   = 'docs/fixtures/mobile-first/telegram-e2e-012.md'
        FixtureText  = "# Telegram E2E 012`nmode: delayed-approval-proof`n"
        FixtureSha256 = '220801A19E33D10B610089E5CC68A908C3CC7BF14D668E6BEAB312EC0096464E'
        LeafName     = 'telegram-e2e-012.md'
    }
}

function Get-MobileFirstProofProfile([string]$Id) {
    if (-not $script:MobileFirstProofProfiles.ContainsKey($Id)) {
        throw ("UNKNOWN_PROOF_SUITE:" + $Id)
    }
    return $script:MobileFirstProofProfiles[$Id]
}

function Get-MobileFirstProofExpectedBytes([hashtable]$Profile) {
    return [Text.Encoding]::UTF8.GetBytes([string]$Profile['FixtureText'])
}

function Test-MobileFirstProofFixtureBytes {
    param([byte[]]$Bytes, [hashtable]$Profile)
    if ($null -eq $Bytes) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_MISSING' }
    }
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 239 -and $Bytes[1] -eq 187 -and $Bytes[2] -eq 191) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_HAS_BOM' }
    }
    $text = [Text.Encoding]::UTF8.GetString($Bytes)
    if ($text.IndexOf([char]13) -ge 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_HAS_CR' }
    }
    $expected = Get-MobileFirstProofExpectedBytes -Profile $Profile
    $sha = ([BitConverter]::ToString(
            [Security.Cryptography.SHA256]::Create().ComputeHash($expected)
        )).Replace('-', '')
    if ($sha -cne [string]$Profile['FixtureSha256']) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_SHA_CONST_DRIFT' }
    }
    if ($Bytes.Length -ne $expected.Length) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_LENGTH_MISMATCH' }
    }
    for ($i = 0; $i -lt $Bytes.Length; $i++) {
        if ($Bytes[$i] -ne $expected[$i]) {
            return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_CONTENT_MISMATCH' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Test-MobileFirstProofWorkspace {
    param([string]$Root, [hashtable]$Profile)
    $rel = [string]$Profile['FixtureRel']
    $full = Join-Path $Root ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_MISSING'; Rel = $rel }
    }
    $item = Get-Item -LiteralPath $full -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_UNSAFE'; Rel = $rel }
    }
    $bytes = [IO.File]::ReadAllBytes($full)
    $chk = Test-MobileFirstProofFixtureBytes -Bytes $bytes -Profile $Profile
    if (-not $chk.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $chk.Reason; Rel = $rel }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Rel = $rel }
}

function Invoke-MobileFirstProofLocalMatrix {
    param([string]$MainRoot, [string]$SuiteKey, [hashtable]$Profile)
    $tag = if ($SuiteKey -eq 'mobile_first_telegram_e2e_012') { '012' } else { '011' }
    $fxRoot = Join-Path $MainRoot ('.pipeline-local\fixtures\mf-proof-val-' + $tag + '-' +
        [guid]::NewGuid().ToString('n').Substring(0, 12))
    $fxDir = Join-Path $fxRoot 'docs\fixtures\mobile-first'
    New-Item -ItemType Directory -Force -Path $fxDir | Out-Null
    $localFail = 0
    try {
        $expectedBytes = Get-MobileFirstProofExpectedBytes -Profile $Profile
        $good = Test-MobileFirstProofFixtureBytes -Bytes $expectedBytes -Profile $Profile
        if ($good.Ok) { Write-Val ("VAL_{0}_EXPECTED_BYTES=PASS" -f $tag) }
        else { Write-Val ("VAL_{0}_EXPECTED_BYTES=FAIL" -f $tag); $localFail++ }

        $badMissing = Test-MobileFirstProofWorkspace -Root $fxRoot -Profile $Profile
        if (-not $badMissing.Ok -and $badMissing.Reason -eq 'FIXTURE_MISSING') {
            Write-Val ("VAL_{0}_MISSING_FIXTURE_REJECT=PASS" -f $tag)
        }
        else { Write-Val ("VAL_{0}_MISSING_FIXTURE_REJECT=FAIL" -f $tag); $localFail++ }

        $goodPath = Join-Path $fxDir ([string]$Profile['LeafName'])
        [IO.File]::WriteAllBytes($goodPath, $expectedBytes)
        $ok = Test-MobileFirstProofWorkspace -Root $fxRoot -Profile $Profile
        if ($ok.Ok) { Write-Val ("VAL_{0}_CORRECT_FIXTURE_PASS=PASS" -f $tag) }
        else { Write-Val ("VAL_{0}_CORRECT_FIXTURE_PASS=FAIL" -f $tag); $localFail++ }

        [IO.File]::WriteAllText($goodPath, "# Telegram E2E wrong`r`nmode: wrong`r`n", [Text.UTF8Encoding]::new($false))
        $bad = Test-MobileFirstProofWorkspace -Root $fxRoot -Profile $Profile
        if (-not $bad.Ok) { Write-Val ("VAL_{0}_WRONG_CONTENT_REJECT=PASS" -f $tag) }
        else { Write-Val ("VAL_{0}_WRONG_CONTENT_REJECT=FAIL" -f $tag); $localFail++ }

        $bom = New-Object Collections.Generic.List[byte]
        [void]$bom.Add(239); [void]$bom.Add(187); [void]$bom.Add(191)
        foreach ($b in $expectedBytes) { [void]$bom.Add($b) }
        [IO.File]::WriteAllBytes($goodPath, $bom.ToArray())
        $bomChk = Test-MobileFirstProofWorkspace -Root $fxRoot -Profile $Profile
        if (-not $bomChk.Ok -and $bomChk.Reason -eq 'FIXTURE_HAS_BOM') {
            Write-Val ("VAL_{0}_BOM_REJECT=PASS" -f $tag)
        }
        else { Write-Val ("VAL_{0}_BOM_REJECT=FAIL" -f $tag); $localFail++ }
    }
    finally {
        if (Test-Path -LiteralPath $fxRoot) {
            Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    return $localFail
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
$profile = Get-MobileFirstProofProfile -Id $SuiteId
Write-Val 'MOBILE_FIRST_PROOF_VALIDATION=START'
Write-Val ("REPO_BOUND={0}" -f (-not [string]::IsNullOrWhiteSpace($main)))
Write-Val ("SUITE_ID={0}" -f $SuiteId)
Write-Val ("EXPECTED_FIXTURE_REL={0}" -f [string]$profile['FixtureRel'])
Write-Val ("EXPECTED_FIXTURE_SHA256={0}" -f [string]$profile['FixtureSha256'])

if ($LocalValidation) {
    # One LocalValidation invocation covers both fixed suites (011 compatibility + 012).
    foreach ($sid in @('mobile_first_telegram_e2e_011', 'mobile_first_telegram_e2e_012')) {
        $p = Get-MobileFirstProofProfile -Id $sid
        $fail += (Invoke-MobileFirstProofLocalMatrix -MainRoot $main -SuiteKey $sid -Profile $p)
    }
    # DISPATCH-009: actionable Project line is mandatory even when -Project is omitted.
    $actArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', (Join-Path $main 'scripts\Send-TelegramActionableNotification.ps1'),
        '-Type', 'JOB_RECEIVED', '-Agent', 'gamma', '-JobId', 'JOB-FMT-MOBILE-ACT',
        '-Summary', 'Mobile format fixture.', '-NextAction', 'No action needed.',
        '-RepoRoot', $main, '-DryRun'
    )
    $prevAct = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $actOut = & powershell.exe @actArgs 2>&1
    $actCode = $LASTEXITCODE
    $ErrorActionPreference = $prevAct
    $actText = (($actOut | ForEach-Object { "$_" }) -join "`n")
    if ($actCode -eq 0 -and $actText -match 'Project:' -and $actText -match 'Job received') {
        Write-Val 'VAL_FMT_ACTIONABLE_PROJECT=PASS'
    }
    else {
        Write-Val 'VAL_FMT_ACTIONABLE_PROJECT=FAIL'
        $fail++
    }
    if ($fail -eq 0) {
        Write-Val 'MOBILE_FIRST_PROOF_VALIDATION=PASS'
        Write-Val 'FINAL_VERDICT=LOCAL_VALIDATION_PASS'
        exit 0
    }
    Write-Val 'MOBILE_FIRST_PROOF_VALIDATION=FAIL'
    Write-Val 'FINAL_VERDICT=LOCAL_VALIDATION_FAIL'
    exit 1
}

$live = Test-MobileFirstProofWorkspace -Root $main -Profile $profile
Write-Val ("FIXTURE_REL={0}" -f [string]$profile['FixtureRel'])
if ($live.Ok) {
    Write-Val 'FIXTURE_CHECK=PASS'
    Write-Val 'MOBILE_FIRST_PROOF_VALIDATION=PASS'
    Write-Val 'FINAL_VERDICT=PROOF_FIXTURE_OK'
    exit 0
}
Write-Val ("FIXTURE_CHECK=FAIL reason={0}" -f $live.Reason)
Write-Val 'MOBILE_FIRST_PROOF_VALIDATION=FAIL'
Write-Val ('FINAL_VERDICT=' + $live.Reason)
exit 1
