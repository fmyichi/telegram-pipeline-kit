Set-StrictMode -Version Latest
$script:FixedOperationNamePattern = '^[a-z][a-z0-9._-]{0,63}$'
$script:FixedOperationArgsMaxBytes = 2048
$script:FixedOperationResultMaxBytes = 16384
$script:FixedOperationMessageMaxChars = 500
# DISPATCH-060: reserved entry. It holds the script interpreter only and is never a fixed operation.
$script:FixedOperationScriptRunnerName = 'script.runner'
function Get-FixedOperationCatalogPath([string]$RepoRoot) { return (Join-Path $RepoRoot '.pipeline-local\operations\catalog.json') }
function Get-FixedOperationWorkDir([string]$RepoRoot) { return (Join-Path $RepoRoot '.pipeline-local\operations\work') }
function Get-FixedOperationForbiddenKeys {
    return @(
        'command','shell','powershell','bash','cmd','script','iex','invoke_expression','argv','executable',
        'executable_path','exepath','cwd_override','script_path','scriptpath','cursor_api_key','finalize_apply',
        'git_push','bot_token','api_token','password','secret','telegram_bot_token','commit','push','force_push',
        'agent_path','cursor_path','cli_flags','flags','working_directory','api_key','auth_token','model',
        'model_override','permission_bypass','yolo','force_flag','raw_prompt','prompt_override'
    )
}
function Test-FixedOperationForbiddenKey([string]$Name) {
    $kl = $Name.ToLowerInvariant(); $flat = $kl -replace '_',''
    foreach ($bad in (Get-FixedOperationForbiddenKeys)) { if ($kl -eq $bad -or $flat -eq ($bad -replace '_','')) { return $true } }
    return $false
}
function Get-FixedOperationList($Value) {
    $out = New-Object System.Collections.Generic.List[object]
    if ($null -ne $Value) {
        if ($Value -is [string] -or $Value -is [bool] -or $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) {
            [void]$out.Add($Value)
        }
        elseif ($Value -is [System.Array]) {
            foreach ($i in $Value) { if ($null -ne $i) { [void]$out.Add($i) } }
        }
        elseif ($Value -is [System.Collections.IEnumerable] -and -not ($Value -is [hashtable]) -and -not ($Value -is [System.Collections.IDictionary])) {
            foreach ($i in $Value) { if ($null -ne $i) { [void]$out.Add($i) } }
        }
        else { [void]$out.Add($Value) }
    }
    return ,([object[]]$out.ToArray())
}

function ConvertTo-FixedOperationHashtable($Node) {
    if ($null -eq $Node) { return $null }
    if ($Node -is [hashtable]) { return $Node }
    if ($Node -is [System.Collections.IDictionary]) {
        $h = @{}; foreach ($k in @($Node.Keys)) { $h[[string]$k] = (ConvertTo-FixedOperationHashtable $Node[$k]) }; return $h
    }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}; foreach ($p in $Node.PSObject.Properties) { $h[$p.Name] = (ConvertTo-FixedOperationHashtable $p.Value) }; return $h
    }
    if (($Node -is [System.Array]) -or (($Node -is [System.Collections.IEnumerable]) -and -not ($Node -is [string]))) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Node) { [void]$list.Add((ConvertTo-FixedOperationHashtable $item)) }
        return @($list.ToArray())
    }
    return $Node
}
function Test-FixedOperationKeyTree($Node) {
    if ($null -eq $Node) { return [pscustomobject]@{ Ok = $true; Reason = '' } }
    if ($Node -is [hashtable] -or $Node -is [System.Collections.IDictionary]) {
        foreach ($k in @($Node.Keys)) {
            if (Test-FixedOperationForbiddenKey ([string]$k)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_FORBIDDEN_KEY'; Key = [string]$k } }
            $sub = Test-FixedOperationKeyTree $Node[$k]
            if (-not $sub.Ok) { return $sub }
        }
        return [pscustomobject]@{ Ok = $true; Reason = '' }
    }
    if (($Node -is [System.Array]) -or (($Node -is [System.Collections.IEnumerable]) -and -not ($Node -is [string]))) {
        foreach ($item in $Node) { $sub = Test-FixedOperationKeyTree $item; if (-not $sub.Ok) { return $sub } }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}
function Get-FixedOperationJsonNumberKind($Value) {
    if ($Value -is [bool]) { return 'bool' }
    if ($Value -is [int] -or $Value -is [long]) { return 'int' }
    if ($Value -is [double] -or $Value -is [decimal] -or $Value -is [float]) {
        $d = [double]$Value
        if ($d -eq [math]::Truncate($d) -and $d -ge [int]::MinValue -and $d -le [int]::MaxValue) { return 'int' }
        return 'number'
    }
    if ($Value -is [string]) { return 'string' }
    return 'other'
}
function Test-FixedOperationScalarValue {
    param($Value, [hashtable]$Spec, [string]$Kind)
    $type = [string]$Spec['type']
    switch ($type) {
        'string' {
            if ($Value -isnot [string]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_WRONG_TYPE' } }
            $cap = $(if ($Kind -eq 'result') { 512 } else { 256 })
            if ($Spec.ContainsKey('max_length') -and $null -ne $Spec['max_length']) { $cap = [int]$Spec['max_length'] }
            if ($Value.Length -gt $cap) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_STRING_TOO_LONG' } }
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        'int' {
            if ((Get-FixedOperationJsonNumberKind $Value) -ne 'int') { return [pscustomobject]@{ Ok = $false; Reason = 'OP_WRONG_TYPE' } }
            $n = [double]$Value
            if ($Spec.ContainsKey('min') -and $null -ne $Spec['min'] -and $n -lt [double]$Spec['min']) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_NUMBER_OUT_OF_RANGE' } }
            if ($Spec.ContainsKey('max') -and $null -ne $Spec['max'] -and $n -gt [double]$Spec['max']) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_NUMBER_OUT_OF_RANGE' } }
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        'number' {
            $nk = Get-FixedOperationJsonNumberKind $Value
            if ($nk -ne 'int' -and $nk -ne 'number') { return [pscustomobject]@{ Ok = $false; Reason = 'OP_WRONG_TYPE' } }
            $n = [double]$Value
            if ($Spec.ContainsKey('min') -and $null -ne $Spec['min'] -and $n -lt [double]$Spec['min']) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_NUMBER_OUT_OF_RANGE' } }
            if ($Spec.ContainsKey('max') -and $null -ne $Spec['max'] -and $n -gt [double]$Spec['max']) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_NUMBER_OUT_OF_RANGE' } }
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        'bool' { if ($Value -isnot [bool]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_WRONG_TYPE' } }; return [pscustomobject]@{ Ok = $true; Reason = '' } }
        'enum' {
            if ($Value -isnot [string]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_WRONG_TYPE' } }
            foreach ($v in (Get-FixedOperationList $Spec['values'])) { if ([string]$v -eq $Value) { return [pscustomobject]@{ Ok = $true; Reason = '' } } }
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_ENUM_VIOLATION' }
        }
        default { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    }
}
function Test-FixedOperationParameterSpec([hashtable]$Spec, [string]$Kind) {
    $name = [string]$Spec['name']
    if ($name -cnotmatch $script:FixedOperationNamePattern -or (Test-FixedOperationForbiddenKey $name)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    $type = [string]$Spec['type']
    if ($type -notin @('string','int','number','bool','enum')) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    $maxCeiling = $(if ($Kind -eq 'result') { 2048 } else { 1024 })
    if ($type -eq 'string' -and $Spec.ContainsKey('max_length') -and $null -ne $Spec['max_length']) {
        $ml = 0
        if (-not [int]::TryParse([string]$Spec['max_length'], [ref]$ml) -or $ml -lt 1 -or $ml -gt $maxCeiling) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    }
    if ($type -eq 'enum') {
        $vals = Get-FixedOperationList $Spec['values']
        if ($vals.Count -lt 1) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
        foreach ($v in $vals) { if ($v -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$v)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } } }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}
function Test-FixedOperationArgvShape($Argv) {
    $list = Get-FixedOperationList $Argv
    if ($list.Count -lt 1 -or ($list.Count -eq 1 -and $null -eq $list[0])) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    $argsHits = 0; $resultHits = 0
    foreach ($el in $list) {
        if ($el -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$el)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
        $s = [string]$el
        if ($s -eq '{args_file}') { $argsHits++; continue }
        if ($s -eq '{result_file}') { $resultHits++; continue }
        if ($s.Contains('{') -or $s.Contains('}')) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    }
    if ($argsHits -ne 1 -or $resultHits -ne 1) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID' } }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}
function Read-FixedOperationCatalog {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $path = Get-FixedOperationCatalogPath $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_NOT_REGISTERED'; Entries = @{}; Path = $path } }
    try { $raw = [System.IO.File]::ReadAllText($path); $parsed = $raw | ConvertFrom-Json } catch { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path } }
    $root = ConvertTo-FixedOperationHashtable $parsed
    if ($root -isnot [hashtable] -or [string]$root['version'] -ne '1' -or -not $root.ContainsKey('operations')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
    }
    $entries = @{}
    $runner = $null
    foreach ($one in @($root['operations'])) {
        if ($null -eq $one) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path } }
        $h = ConvertTo-FixedOperationHashtable $one
        if ($h -isnot [hashtable]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path } }
        $name = [string]$h['name']
        if ($name -ceq $script:FixedOperationScriptRunnerName) {
            if ($null -ne $runner -or [string]::IsNullOrWhiteSpace([string]$h['description'])) {
                return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
            }
            $runnerArgv = @(Get-FixedOperationList $h['argv'])
            $exe = $(if ($runnerArgv.Count -eq 1) { $runnerArgv[0] } else { $null })
            if ($exe -isnot [string] -or [string]::IsNullOrWhiteSpace($exe) -or $exe.Contains('{') -or $exe.Contains('}') -or -not [System.IO.Path]::IsPathRooted($exe)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
            }
            if ((Get-FixedOperationList $h['parameters']).Count -gt 0 -or (Get-FixedOperationList $h['result_fields']).Count -gt 0) {
                return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
            }
            $runner = @{ name = $name; description = [string]$h['description']; argv = @([string]$exe) }
            continue
        }
        if ($name -cnotmatch $script:FixedOperationNamePattern -or $entries.ContainsKey($name) -or [string]::IsNullOrWhiteSpace([string]$h['description'])) {
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
        }
        $argv = @(); foreach ($a in (Get-FixedOperationList $h['argv'])) { if ($null -ne $a) { $argv += $a } }
        if (-not (Test-FixedOperationArgvShape $argv).Ok) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path } }
        $timeout = 0
        if (-not [int]::TryParse([string]$h['timeout_sec'], [ref]$timeout) -or $timeout -lt 10 -or $timeout -gt 10800) {
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
        }
        $params = @{}; $paramOrder = New-Object System.Collections.Generic.List[string]
        foreach ($p in (Get-FixedOperationList $h['parameters'])) {
            if ($null -eq $p) { continue }
            $pspec = ConvertTo-FixedOperationHashtable $p
            if ($pspec -isnot [hashtable] -or -not (Test-FixedOperationParameterSpec -Spec $pspec -Kind 'arg').Ok) {
                return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
            }
            $pn = [string]$pspec['name']
            if ($params.ContainsKey($pn)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path } }
            $params[$pn] = $pspec; [void]$paramOrder.Add($pn)
        }
        $fields = New-Object System.Collections.Generic.List[object]; $fieldNames = @{}
        foreach ($f in (Get-FixedOperationList $h['result_fields'])) {
            if ($null -eq $f) { continue }
            $fspec = ConvertTo-FixedOperationHashtable $f
            if ($fspec -isnot [hashtable] -or -not (Test-FixedOperationParameterSpec -Spec $fspec -Kind 'result').Ok) {
                return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path }
            }
            $fn = [string]$fspec['name']
            if ($fieldNames.ContainsKey($fn)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_INVALID'; Entries = @{}; Path = $path } }
            $fieldNames[$fn] = $true; [void]$fields.Add($fspec)
        }
        $entries[$name] = @{ name = $name; description = [string]$h['description']; argv = $argv; parameters = $params; param_order = @($paramOrder.ToArray()); timeout_sec = $timeout; result_fields = @($fields.ToArray()) }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Entries = $entries; Path = $path; ScriptRunner = $runner }
}
function Get-FixedOperationScriptRunner {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $cat = Read-FixedOperationCatalog -RepoRoot $RepoRoot
    if (-not $cat.Ok) {
        $why = $(if ([string]$cat.Reason -eq 'OP_NOT_REGISTERED') { 'SCRIPT_RUNNER_NOT_REGISTERED' } else { [string]$cat.Reason })
        return [pscustomobject]@{ Ok = $false; Reason = $why; Executable = ''; Description = '' }
    }
    if ($null -eq $cat.ScriptRunner) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCRIPT_RUNNER_NOT_REGISTERED'; Executable = ''; Description = '' }
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Executable = [string]$cat.ScriptRunner['argv'][0]
        Description = [string]$cat.ScriptRunner['description']
    }
}
function Test-FixedOperationArgsObject {
    param([hashtable]$ArgMap, [hashtable]$Entry)
    if ($null -eq $ArgMap) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_NOT_OBJECT' } }
    $keys = Test-FixedOperationKeyTree $ArgMap
    if (-not $keys.Ok) { return $keys }
    $params = $Entry['parameters']
    foreach ($k in @($ArgMap.Keys)) { if (-not $params.ContainsKey([string]$k)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_UNKNOWN_PARAMETER'; Key = [string]$k } } }
    foreach ($pn in (Get-FixedOperationList $Entry['param_order'])) {
        $spec = $params[$pn]
        $required = ($spec.ContainsKey('required') -and ($spec['required'] -eq $true -or [string]$spec['required'] -eq 'True'))
        if (-not $ArgMap.ContainsKey($pn)) { if ($required) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_MISSING_REQUIRED'; Key = $pn } }; continue }
        $chk = Test-FixedOperationScalarValue -Value $ArgMap[$pn] -Spec $spec -Kind 'arg'
        if (-not $chk.Ok) { return $chk }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}
function Test-FixedOperationReportPath {
    param([string]$RepoRoot, [string[]]$Paths)
    if (@($Paths).Count -ne 1) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ALLOW_PATH_COUNT' } }
    $rel = ([string]$Paths[0]).Trim().Replace('\','/')
    if ($rel -notmatch '^docs/[A-Za-z0-9_./-]+\.md$' -or $rel.Contains('..')) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ALLOW_PATH_INVALID' } }
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $full = Join-Path $RepoRoot ($rel -replace '/','\')
        if (Test-Path -LiteralPath $full) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_REPORT_EXISTS'; Path = $rel } }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $rel }
}
function Test-FixedOperationPaperFields {
    param([hashtable]$Map, [string]$RepoRoot = '')
    if ($Map.ContainsKey('intake_model')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Eligible = $false }
    }
    if (-not $Map.ContainsKey('intake_preferred_adapter') -or [string]::IsNullOrWhiteSpace([string]$Map['intake_preferred_adapter'])) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_PREFERRED_ADAPTER'; Eligible = $false }
    }
    $pref = [string]$Map['intake_preferred_adapter']
    if ($pref -notin @('fixture_v1','cursor_cli_v1')) { return [pscustomobject]@{ Ok = $false; Reason = 'BAD_PREFERRED_ADAPTER'; Eligible = $false } }
    if (-not $Map.ContainsKey('operation') -or [string]::IsNullOrWhiteSpace([string]$Map['operation'])) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OP_MISSING_OPERATION'; Eligible = $false }
    }
    $opName = [string]$Map['operation']
    if ($opName -cnotmatch $script:FixedOperationNamePattern) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_BAD_OPERATION_NAME'; Eligible = $false } }
    if (-not $Map.ContainsKey('operation_args')) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_NOT_OBJECT'; Eligible = $false } }
    $argsRaw = [string]$Map['operation_args']
    if ($argsRaw.Contains([string][char]10) -or $argsRaw.Contains([string][char]13)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_NOT_OBJECT'; Eligible = $false } }
    if ([System.Text.Encoding]::UTF8.GetByteCount($argsRaw) -gt $script:FixedOperationArgsMaxBytes) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_TOO_LARGE'; Eligible = $false } }
    try { $argsObj = $argsRaw | ConvertFrom-Json } catch { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_NOT_OBJECT'; Eligible = $false } }
    $argMap = ConvertTo-FixedOperationHashtable $argsObj
    if ($argMap -isnot [hashtable]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_ARGS_NOT_OBJECT'; Eligible = $false } }
    $keys = Test-FixedOperationKeyTree $argMap
    if (-not $keys.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$keys.Reason; Eligible = $false } }
    $paths = @()
    if ($Map.ContainsKey('intake_allow_paths') -and -not [string]::IsNullOrWhiteSpace([string]$Map['intake_allow_paths'])) {
        $paths = @(([string]$Map['intake_allow_paths'] -split ',') | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    $pathChk = Test-FixedOperationReportPath -RepoRoot $RepoRoot -Paths $paths
    if (-not $pathChk.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$pathChk.Reason; Eligible = $false } }
    $publicationAuto = $true
    if ($Map.ContainsKey('publication')) {
        $pubValue = [string]$Map['publication']
        if ($pubValue -ceq 'hold') {
            $publicationAuto = $false
        }
        elseif ($pubValue -cne 'auto') {
            return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_FLAG_INVALID'; Eligible = $false }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Eligible = $true; Operation = $opName; OperationArgsRaw = $argsRaw; Args = $argMap; AllowPaths = ,[string]$pathChk.Path; PreferredAdapter = $pref; PublicationAuto = $publicationAuto }
}
function Test-FixedOperationIntake {
    param([hashtable]$Map, [string]$RepoRoot)
    $paper = Test-FixedOperationPaperFields -Map $Map -RepoRoot $RepoRoot
    if (-not $paper.Ok) { return $paper }
    $cat = Read-FixedOperationCatalog -RepoRoot $RepoRoot
    if (-not $cat.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$cat.Reason; Eligible = $false } }
    if (-not $cat.Entries.ContainsKey([string]$paper.Operation)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_NOT_REGISTERED'; Eligible = $false } }
    $entry = $cat.Entries[[string]$paper.Operation]
    $argChk = Test-FixedOperationArgsObject -ArgMap $paper.Args -Entry $entry
    if (-not $argChk.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$argChk.Reason; Eligible = $false } }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Eligible = $true; Operation = [string]$paper.Operation; OperationArgsRaw = [string]$paper.OperationArgsRaw; Args = $paper.Args; AllowPaths = [string[]](Get-FixedOperationList $paper.AllowPaths); PreferredAdapter = [string]$paper.PreferredAdapter; Description = [string]$entry['description']; TimeoutSec = [int]$entry['timeout_sec']; PublicationAuto = [bool]$paper.PublicationAuto }
}
function Build-FixedOperationApprovalSummary {
    param([string]$RepoRoot, [string]$PaperText, [string]$JobId)
    if (-not (Get-Command Get-JobIntakeFrontMatterMap -ErrorAction SilentlyContinue)) { return [pscustomobject]@{ Ok = $false; Reason = 'INTAKE_HELPERS_MISSING'; Summary = '' } }
    $fm = Get-JobIntakeFrontMatterMap $PaperText
    $map = @{}; foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $paper = Test-FixedOperationIntake -Map $map -RepoRoot $RepoRoot
    if (-not $paper.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$paper.Reason; Summary = '' } }
    $argsShown = [string]$paper.OperationArgsRaw
    if ($argsShown.Length -gt 400) { $argsShown = $argsShown.Substring(0, 400) + [string][char]0x2026 }
    $summary = @(
        ('Run {0} now?' -f $JobId),
        ('operation: {0}' -f [string]$paper.Operation),
        ('description: {0}' -f [string]$paper.Description),
        ('args: {0}' -f $argsShown),
        ('report: {0}' -f [string]((Get-FixedOperationList $paper.AllowPaths)[0])),
        $(if ([bool]$paper.PublicationAuto) { 'Publication is automatic; this approval covers it.' } else { 'Results are parked for a local publish decision.' })
    ) -join "`n"
    return [pscustomobject]@{ Ok = $true; Reason = ''; Summary = $summary }
}
function Format-FixedOperationScalar([object]$Value) {
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [double] -or $Value -is [float] -or $Value -is [decimal]) { return ([double]$Value).ToString([System.Globalization.CultureInfo]::InvariantCulture) }
    return [string]$Value
}
function New-FixedOperationReportText {
    param([string]$JobId, [string]$Operation, [string]$ArgsRaw, [string]$ExecutedAt, [string]$Status, [hashtable]$Entry, [hashtable]$Fields, [string]$Message, [bool]$KilledAfterResult = $false, [int]$GraceSec = 0, $ExitCode = $null, [int[]]$KilledProcessIds = @())
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('# Fixed operation report')
    [void]$lines.Add('job_id: ' + $JobId)
    [void]$lines.Add('operation: ' + $Operation)
    [void]$lines.Add('args: ' + $ArgsRaw)
    [void]$lines.Add('executed_at: ' + $ExecutedAt)
    [void]$lines.Add('status: ' + $Status)
    foreach ($spec in (Get-FixedOperationList $Entry['result_fields'])) {
        $n = [string]$spec['name']
        if ($null -ne $Fields -and $Fields.ContainsKey($n)) { [void]$lines.Add(('{0}: {1}' -f $n, (Format-FixedOperationScalar $Fields[$n]))) }
    }
    if (-not [string]::IsNullOrWhiteSpace($Message)) { [void]$lines.Add('message: ' + $Message) }
    if ($KilledAfterResult) {
        [void]$lines.Add('process_killed_after_result=true')
        [void]$lines.Add('process_killed_after_result_grace_sec: ' + [string]$GraceSec)
        if (@($KilledProcessIds).Count -gt 0) {
            $rendered = New-Object System.Collections.Generic.List[string]
            foreach ($one in @($KilledProcessIds)) { [void]$rendered.Add([string][int]$one) }
            [void]$lines.Add('killed_process_ids: ' + ($rendered.ToArray() -join ','))
        }
        if ($null -ne $ExitCode) { [void]$lines.Add('exit_code: ' + [string]$ExitCode) }
    }
    [void]$lines.Add('measurement_source=registered_operation')
    [void]$lines.Add('operation=' + $Operation)
    return (($lines -join "`n") + "`n")
}
function Test-FixedOperationResultDocument {
    param([string]$Path, [hashtable]$Entry)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
    if ((Get-Item -LiteralPath $Path).Length -gt $script:FixedOperationResultMaxBytes) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_TOO_LARGE' } }
    try { $raw = [System.IO.File]::ReadAllText($Path); $obj = $raw | ConvertFrom-Json } catch { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
    $doc = ConvertTo-FixedOperationHashtable $obj
    if ($doc -isnot [hashtable]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
    $status = [string]$doc['status']
    if ($status -ne 'ok' -and $status -ne 'failed') { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
    $message = ''
    if ($doc.ContainsKey('message') -and $null -ne $doc['message']) {
        if ($doc['message'] -isnot [string]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
        $message = [string]$doc['message']
        if ($message.Length -gt $script:FixedOperationMessageMaxChars) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
    }
    $fieldsIn = @{}
    if ($doc.ContainsKey('fields') -and $null -ne $doc['fields']) {
        $fieldsIn = ConvertTo-FixedOperationHashtable $doc['fields']
        if ($fieldsIn -isnot [hashtable]) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
    }
    $declared = @{}
    foreach ($spec in (Get-FixedOperationList $Entry['result_fields'])) { $declared[[string]$spec['name']] = $spec }
    $clean = @{}
    foreach ($k in @($fieldsIn.Keys)) {
        if (-not $declared.ContainsKey([string]$k)) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
        $chk = Test-FixedOperationScalarValue -Value $fieldsIn[$k] -Spec $declared[[string]$k] -Kind 'result'
        if (-not $chk.Ok) { return [pscustomobject]@{ Ok = $false; Reason = 'OP_RESULT_INVALID' } }
        $clean[[string]$k] = $fieldsIn[$k]
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Status = $status; Message = $message; Fields = $clean }
}
function Invoke-FixedOperationProcess {
    param([string]$RepoRoot, [hashtable]$Entry, [hashtable]$ArgMap, [string]$RequestId)
    $argv0 = [string]$Entry['argv'][0]
    if (-not [System.IO.Path]::IsPathRooted($argv0) -or -not (Test-Path -LiteralPath $argv0 -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Status = 'REJECTED'; Reason = 'OP_EXECUTABLE_MISSING' }
    }
    $work = Get-FixedOperationWorkDir $RepoRoot
    if (-not (Test-Path -LiteralPath $work)) { New-Item -ItemType Directory -Force -Path $work | Out-Null }
    $safeId = ($RequestId -replace '[^A-Za-z0-9._-]','')
    if ([string]::IsNullOrWhiteSpace($safeId)) { $safeId = [guid]::NewGuid().ToString('n') }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $argsPath = Join-Path $work ($safeId + '.args.json')
    $resultPath = Join-Path $work ($safeId + '.result.json')
    $stdoutPath = Join-Path $work ($safeId + '.stdout.txt')
    $stderrPath = Join-Path $work ($safeId + '.stderr.txt')
    [System.IO.File]::WriteAllText($argsPath, ($ArgMap | ConvertTo-Json -Depth 6 -Compress), $utf8)
    if (Test-Path -LiteralPath $resultPath) { Remove-Item -LiteralPath $resultPath -Force }
    $built = New-Object System.Collections.Generic.List[string]
    foreach ($el in (Get-FixedOperationList $Entry['argv'])) {
        $s = [string]$el
        if ($s -eq '{args_file}') { [void]$built.Add($argsPath); continue }
        if ($s -eq '{result_file}') { [void]$built.Add($resultPath); continue }
        [void]$built.Add($s)
    }
    $argText = ''
    for ($i = 1; $i -lt $built.Count; $i++) {
        $one = [string]$built[$i]
        if ($one -match '[\s"]') { $one = '"' + ($one -replace '"','\"') + '"' }
        if ($argText.Length -gt 0) { $argText += ' ' }
        $argText += $one
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = [string]$built[0]
    $psi.Arguments = $argText
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $work
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    # DISPATCH-064. Same poll-and-grace as a script job: a valid result document completes the wait.
    $pollMs = 5000
    $graceSec = 120
    $deadline = [datetime]::UtcNow.AddSeconds([int]$Entry['timeout_sec'])
    $graceDeadline = $null
    $timedOut = $false
    $killedAfterResult = $false
    while ($true) {
        $exitedNow = $false
        try { $exitedNow = $proc.WaitForExit(0) } catch { $exitedNow = $false }
        if ($exitedNow) { break }
        $now = [datetime]::UtcNow
        if ($null -eq $graceDeadline) {
            $parsed = Test-FixedOperationResultDocument -Path $resultPath -Entry $Entry
            if ($parsed.Ok) {
                $graceDeadline = $now.AddSeconds($graceSec)
                continue
            }
            if ($now -ge $deadline) { $timedOut = $true; break }
        }
        elseif ($now -ge $graceDeadline) {
            $killedAfterResult = $true
            break
        }
        $limit = $deadline
        if ($null -ne $graceDeadline) { $limit = $graceDeadline }
        $remainMs = [int][Math]::Floor(($limit - [datetime]::UtcNow).TotalMilliseconds)
        if ($remainMs -lt 1) { continue }
        try { [void]$proc.WaitForExit([Math]::Min($pollMs, $remainMs)) } catch { }
    }
    $killedIds = [int[]]@()
    if ($timedOut) {
        $killedIds = [int[]]@(Stop-StartedProcessTree -Process $proc)
        try { [void]$proc.WaitForExit(5000) } catch { }
        return [pscustomobject]@{ Ok = $false; Status = 'FAILED'; Reason = 'OP_TIMEOUT'; ProcessGone = [bool]$proc.HasExited; ArgsPath = $argsPath; KilledProcessIds = $killedIds }
    }
    $killCode = $null
    if ($killedAfterResult) {
        $killedIds = [int[]]@(Stop-StartedProcessTree -Process $proc)
        $gone = $false
        try { $gone = $proc.WaitForExit(5000) } catch { }
        try { if ($proc.HasExited) { $killCode = [int]$proc.ExitCode } } catch { }
        $killedGone = [bool]$gone
    }
    try {
        [System.IO.File]::WriteAllText($stdoutPath, [string]$outTask.Result, $utf8)
        [System.IO.File]::WriteAllText($stderrPath, [string]$errTask.Result, $utf8)
    } catch { }
    if ($killedAfterResult) {
        $doc = Test-FixedOperationResultDocument -Path $resultPath -Entry $Entry
        if (-not $doc.Ok) {
            return [pscustomobject]@{
                Ok = $false; Status = 'FAILED'; Reason = [string]$doc.Reason; ResultPath = $resultPath
                ProcessKilledAfterResult = $true; ResultGraceSec = $graceSec; ExitCode = $killCode; ProcessGone = $killedGone
                KilledProcessIds = $killedIds
            }
        }
        return [pscustomobject]@{
            Ok = $true; Status = 'SUCCEEDED'; Reason = ''; OperationStatus = [string]$doc.Status
            Message = [string]$doc.Message; Fields = $doc.Fields; ArgsPath = $argsPath; ResultPath = $resultPath
            StdoutPath = $stdoutPath; ExecutedAt = [datetime]::UtcNow.ToString('o')
            ProcessKilledAfterResult = $true; ResultGraceSec = $graceSec; ExitCode = $killCode; ProcessGone = $killedGone
            KilledProcessIds = $killedIds
        }
    }
    $doc = Test-FixedOperationResultDocument -Path $resultPath -Entry $Entry
    if (-not $doc.Ok) { return [pscustomobject]@{ Ok = $false; Status = 'FAILED'; Reason = [string]$doc.Reason; ResultPath = $resultPath } }
    return [pscustomobject]@{
        Ok = $true; Status = 'SUCCEEDED'; Reason = ''; OperationStatus = [string]$doc.Status
        Message = [string]$doc.Message; Fields = $doc.Fields; ArgsPath = $argsPath; ResultPath = $resultPath
        StdoutPath = $stdoutPath; ExecutedAt = [datetime]::UtcNow.ToString('o')
    }
}
function Invoke-FixedOperationRegistered {
    param([string]$RepoRoot, [hashtable]$Params, [string]$RequestId)
    $cat = Read-FixedOperationCatalog -RepoRoot $RepoRoot
    if (-not $cat.Ok) { return [pscustomobject]@{ Status = 'REJECTED'; Reason = [string]$cat.Reason; Result = @{} } }
    $name = ''
    if ($null -ne $Params -and $Params.ContainsKey('operation_name')) { $name = [string]$Params['operation_name'] }
    if (-not $cat.Entries.ContainsKey($name)) { return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'OP_NOT_REGISTERED'; Result = @{} } }
    $entry = $cat.Entries[$name]
    $argMap = @{}
    if ($null -ne $Params -and $Params.ContainsKey('args') -and $null -ne $Params['args']) {
        $argMap = ConvertTo-FixedOperationHashtable $Params['args']
        if ($argMap -isnot [hashtable]) { return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'OP_ARGS_NOT_OBJECT'; Result = @{} } }
    }
    $argChk = Test-FixedOperationArgsObject -ArgMap $argMap -Entry $entry
    if (-not $argChk.Ok) { return [pscustomobject]@{ Status = 'REJECTED'; Reason = [string]$argChk.Reason; Result = @{} } }
    $ran = Invoke-FixedOperationProcess -RepoRoot $RepoRoot -Entry $entry -ArgMap $argMap -RequestId $RequestId
    $killedIds = [int[]]@()
    if ($ran.PSObject.Properties['KilledProcessIds']) { $killedIds = [int[]]@(ConvertTo-KilledProcessIdList $ran.KilledProcessIds) }
    if (-not $ran.Ok) {
        $failed = @{ process_gone = $(if ($ran.PSObject.Properties['ProcessGone']) { [bool]$ran.ProcessGone } else { $true }) }
        if ($killedIds.Count -gt 0) { $failed['killed_process_ids'] = $killedIds }
        return [pscustomobject]@{ Status = [string]$ran.Status; Reason = [string]$ran.Reason; Result = $failed }
    }
    $result = @{
        operation_name = $name; operation_status = [string]$ran.OperationStatus
        message = [string]$ran.Message; fields = $ran.Fields; executed_at = [string]$ran.ExecutedAt
    }
    if ($ran.PSObject.Properties['ProcessKilledAfterResult'] -and ($ran.ProcessKilledAfterResult -eq $true)) {
        $result['process_killed_after_result'] = $true
        $result['process_killed_after_result_grace_sec'] = [int]$ran.ResultGraceSec
        if ($null -ne $ran.ExitCode) { $result['exit_code'] = [int]$ran.ExitCode }
    }
    if ($killedIds.Count -gt 0) { $result['killed_process_ids'] = $killedIds }
    return [pscustomobject]@{ Status = 'SUCCEEDED'; Reason = ''; Result = $result }
}