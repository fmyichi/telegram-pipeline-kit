# DISPATCH-094. Pre-issuance check of one paper file. No GitHub access, no served-clone state.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$PaperPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$repo = (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
. (Join-Path $here 'RegisteredOperationCommon.ps1')

$script:PaperCheckFails = New-Object System.Collections.Generic.List[string]
function Add-PaperCheckFail([string]$Rule, [string]$Detail) {
    [void]$script:PaperCheckFails.Add(('PAPER_CHECK_FAIL rule={0} detail={1}' -f $Rule, $Detail))
}

if (-not (Test-Path -LiteralPath $PaperPath -PathType Leaf)) {
    Write-Output 'PAPER_CHECK_FAIL rule=PAPER_MISSING detail=file not found'
    exit 1
}
$full = (Resolve-Path -LiteralPath $PaperPath).Path
$bytes = [System.IO.File]::ReadAllBytes($full)
if ($bytes.Length -lt 3 -or $bytes[0] -ne 0x2D -or $bytes[1] -ne 0x2D -or $bytes[2] -ne 0x2D) {
    Add-PaperCheckFail 'FRONT_MATTER_FENCE' 'first bytes are not the opening --- fence'
}
$text = [System.IO.File]::ReadAllText($full)
$map = @{}
$parsed = $false
if ($text -match '(?s)\A---\r?\n(.*?)\r?\n---\r?\n?(.*)\z') {
    $parsed = $true
    foreach ($line in ($Matches[1] -split '\r?\n')) {
        if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.*?)\s*$') {
            $map[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
        }
    }
}
if (-not $parsed -or $map.Count -eq 0) {
    Add-PaperCheckFail 'FRONT_MATTER_PARSE' 'front matter did not parse'
}

$syncFields = @('job_id', 'created_at', 'created_by', 'target_agent', 'type')
foreach ($req in $syncFields) {
    if (-not $map.ContainsKey($req) -or [string]::IsNullOrWhiteSpace([string]$map[$req])) {
        Add-PaperCheckFail 'MISSING_FIELD' $req
    }
}

$residentTypes = @('implementation_poc', 'agent_task_poc', 'full_e2e_validation', 'fixed_operation_poc', 'external_workspace_poc', 'external_script_poc')
$type = ''
if ($map.ContainsKey('type')) { $type = [string]$map['type'] }
if (-not [string]::IsNullOrWhiteSpace($type) -and $residentTypes -notcontains $type) {
    Add-PaperCheckFail 'BAD_TYPE' $type
}

if ($map.ContainsKey('intake_preferred_adapter') -and -not [string]::IsNullOrWhiteSpace([string]$map['intake_preferred_adapter'])) {
    $pref = [string]$map['intake_preferred_adapter']
    if ($pref -cnotin @('fixture_v1', 'cursor_cli_v1')) {
        Add-PaperCheckFail 'BAD_PREFERRED_ADAPTER' $pref
    }
}

if ($type -eq 'external_workspace_poc') {
    $ten = @('job_id', 'created_at', 'created_by', 'target_agent', 'type', 'external_workspace', 'intake_allow_paths', 'external_allow_paths', 'intake_preferred_adapter', 'publication')
    foreach ($req in $ten) {
        if (-not $map.ContainsKey($req) -or [string]::IsNullOrWhiteSpace([string]$map[$req])) {
            Add-PaperCheckFail 'MISSING_FIELD' $req
        }
    }
    $cloneRaw = ''
    if ($map.ContainsKey('intake_allow_paths')) { $cloneRaw = [string]$map['intake_allow_paths'] }
    $cloneParts = @()
    if (-not [string]::IsNullOrWhiteSpace($cloneRaw)) {
        $cloneParts = @($cloneRaw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if (@($cloneParts).Count -ne 1) {
        Add-PaperCheckFail 'OP_ALLOW_PATH_COUNT' ('count=' + @($cloneParts).Count)
    }
    else {
        $rel = ([string]$cloneParts[0]).Replace('\', '/')
        if ($rel -notmatch '^docs/[A-Za-z0-9_./-]+\.md$' -or $rel.Contains('..') -or $rel.EndsWith('/')) {
            Add-PaperCheckFail 'OP_ALLOW_PATH_INVALID' $rel
        }
    }
    $extRaw = ''
    if ($map.ContainsKey('external_allow_paths')) { $extRaw = [string]$map['external_allow_paths'] }
    $extParts = @()
    if (-not [string]::IsNullOrWhiteSpace($extRaw)) {
        $extParts = @($extRaw -split ',' | ForEach-Object { $_.Trim() })
    }
    if (@($extParts).Count -lt 1 -or [string]::IsNullOrWhiteSpace($extRaw)) {
        Add-PaperCheckFail 'EXTERNAL_ALLOW_EMPTY' 'external_allow_paths'
    }
    else {
        foreach ($token in @($extParts)) {
            $t = ([string]$token).Trim().Replace('\', '/')
            if ([string]::IsNullOrWhiteSpace($t)) {
                Add-PaperCheckFail 'EXTERNAL_ALLOW_EMPTY' 'empty entry'
                continue
            }
            if ($t.EndsWith('/')) {
                Add-PaperCheckFail 'EXTERNAL_ALLOW_ESCAPE' $t
                continue
            }
            foreach ($part in @($t -split '/')) {
                if ([string]::IsNullOrWhiteSpace($part) -or $part -eq '.' -or $part -eq '..') {
                    Add-PaperCheckFail 'EXTERNAL_ALLOW_ESCAPE' $t
                    break
                }
            }
        }
    }
}

if ($type -eq 'external_script_poc') {
    if (-not $map.ContainsKey('script_rel_path') -or [string]::IsNullOrWhiteSpace([string]$map['script_rel_path'])) {
        Add-PaperCheckFail 'SCRIPT_PATH_MISSING' 'script_rel_path'
    }
    $sha = ''
    if ($map.ContainsKey('script_sha256')) { $sha = ([string]$map['script_sha256']).Trim() }
    if ($sha -cnotmatch '^[0-9a-f]{64}$') {
        Add-PaperCheckFail 'SCRIPT_SHA256_INVALID' $sha
    }
    if ($map.ContainsKey('script_args')) {
        $raw = [string]$map['script_args']
        $argReason = ''
        if ($raw.Contains([string][char]10) -or $raw.Contains([string][char]13)) { $argReason = 'OP_ARGS_NOT_OBJECT' }
        elseif ([System.Text.Encoding]::UTF8.GetByteCount($raw) -gt $script:FixedOperationArgsMaxBytes) { $argReason = 'OP_ARGS_TOO_LARGE' }
        else {
            $obj = $null
            try { $obj = $raw | ConvertFrom-Json } catch { $argReason = 'OP_ARGS_NOT_OBJECT' }
            if ([string]::IsNullOrWhiteSpace($argReason)) {
                if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { $argReason = 'OP_ARGS_NOT_OBJECT' }
                else {
                    foreach ($p in @($obj.PSObject.Properties)) {
                        $k = [string]$p.Name
                        $v = $p.Value
                        if (Test-FixedOperationForbiddenKey $k) { $argReason = 'OP_ARGS_FORBIDDEN_KEY'; break }
                        if ($k -cnotmatch $script:FixedOperationNamePattern) { $argReason = 'SCRIPT_ARGS_BAD_KEY'; break }
                        if ($null -eq $v) { $argReason = 'OP_WRONG_TYPE'; break }
                        $kind = Get-FixedOperationJsonNumberKind $v
                        if ($kind -eq 'string') {
                            $chk = Test-FixedOperationScalarValue -Value $v -Spec @{ type = 'string' } -Kind 'arg'
                            if (-not $chk.Ok) { $argReason = [string]$chk.Reason; break }
                        }
                        elseif ($kind -notin @('int', 'number', 'bool')) { $argReason = 'OP_WRONG_TYPE'; break }
                    }
                }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($argReason)) {
            Add-PaperCheckFail $argReason 'script_args'
        }
    }
}

if ($text -match '(?im)^## Base\s*$' -or $text -match '(?im)^Base:') {
    $baseTool = Join-Path $here 'Get-DispatchBaseCheck.ps1'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $baseOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $baseTool -Mode Verify -RepoRoot $repo -PaperPath $full 2>&1
    $baseCode = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $baseText = ((@($baseOut) | ForEach-Object { "$_" }) -join "`n")
    # Verify also hashes blobs. Those checks need git state, so only parse failures count here.
    $parseReasons = @('BASE_COMMIT_MISSING', 'NO_CLAIMS', 'PAPER_MISSING', 'BYTE_COUNT_UNREADABLE', 'COMMIT_MISSING')
    $reason = ''
    if ($baseText -match 'reason=([A-Z0-9_]+)') { $reason = $Matches[1] }
    if ($parseReasons -contains $reason) {
        Add-PaperCheckFail $reason 'Base section'
    }
    elseif ($baseCode -ne 0 -and $baseText -notmatch 'DISPATCH_BASE_CHECK=FAIL' -and $baseText -notmatch 'DISPATCH_BASE_CHECK_FAIL') {
        Add-PaperCheckFail 'BASE_CHECK_FAILED' 'Get-DispatchBaseCheck.ps1 did not return a parse result'
    }
}

if ($script:PaperCheckFails.Count -eq 0) {
    Write-Output 'PAPER_CHECK_OK'
    exit 0
}
foreach ($line in $script:PaperCheckFails) { Write-Output $line }
exit 1
