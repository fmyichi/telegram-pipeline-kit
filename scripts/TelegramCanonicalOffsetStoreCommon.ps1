<#
.SYNOPSIS
  Canonical Telegram poll offset store (P2c.4c-2); dot-source only.

.DESCRIPTION
  Read / validate / locked compare-and-save / snapshot for
  .pipeline-local/telegram-callback-poll.json

  Responsibility boundary (NOT this Common):
    - Resolve-TelegramCanonicalOffsetDisposition (4c-1) candidate logic
    - Disposition justification / batch order / gap proof
    - store Initialize / migration Apply (separate GO)
    - family Decision / GPA / Job / Elevated state mutation
    - live Telegram / Host / Task / git / GitHub Consume-push

  ShouldCommit=true from 4c-1 is NOT accepted as a save permit.
  Family Decision and canonical offset save are separate transactions.

  Dot-source defines functions only — no I/O at load time.
  Public APIs perform I/O only when invoked.

  Crash / residue limits:
    - lock FileShare.None handle released by OS on process death
    - sibling .tmp / .bak may remain after failed replace; cleanup only
      deletes paths verified under ControlRoot next to the store
    - never delete ownership-unknown files
#>

Set-StrictMode -Version Latest

$script:TelegramCanonicalOffsetStoreSchemaVersion = 1
$script:TelegramCanonicalOffsetStoreFileName = 'telegram-callback-poll.json'
$script:TelegramCanonicalOffsetStoreLockFileName = 'telegram-callback-poll.lock'
$script:TelegramCanonicalOffsetStoreBotFpPattern = '^[a-f0-9]{64}$'
# 'K' round-trip kind: trailing Z is UTC designator (Offset=Zero), not a literal char.
# Literal 'Z' formats previously parsed as local-offset DateTimeOffset on non-UTC hosts.
$script:TelegramCanonicalOffsetStoreUpdatedAtExactFormats = @(
    "yyyy-MM-dd'T'HH:mm:ssK"
    "yyyy-MM-dd'T'HH:mm:ss.fK"
    "yyyy-MM-dd'T'HH:mm:ss.ffK"
    "yyyy-MM-dd'T'HH:mm:ss.fffK"
    "yyyy-MM-dd'T'HH:mm:ss.ffffK"
    "yyyy-MM-dd'T'HH:mm:ss.fffffK"
    "yyyy-MM-dd'T'HH:mm:ss.ffffffK"
    "yyyy-MM-dd'T'HH:mm:ss.fffffffK"
)

# -----------------------------------------------------------------------------
# Private path / reparse helpers (GPA-pattern inspired; no GPA dependency)
# -----------------------------------------------------------------------------

function Get-TelegramCanonicalOffsetStoreNormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/')
    }
    catch {
        return ($Path.Trim().TrimEnd('\', '/'))
    }
}

function Resolve-TelegramCanonicalOffsetStoreControlRoot([string]$RepoHint) {
    if ([string]::IsNullOrWhiteSpace($RepoHint)) { return '' }
    $p = Get-TelegramCanonicalOffsetStoreNormalizedPath $RepoHint
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    $marker = '\.pipeline-local\job-worktrees\'
    $idx = $p.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase)
    if ($idx -lt 0) { return $p }
    return $p.Substring(0, $idx)
}

function Test-TelegramCanonicalOffsetStorePathUnderRoot {
    param([string]$Root, [string]$Path)
    $r = Get-TelegramCanonicalOffsetStoreNormalizedPath $Root
    $p = Get-TelegramCanonicalOffsetStoreNormalizedPath $Path
    if ([string]::IsNullOrWhiteSpace($r) -or [string]::IsNullOrWhiteSpace($p)) { return $false }
    if ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    $prefix = $r + [System.IO.Path]::DirectorySeparatorChar
    return $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

function Test-TelegramCanonicalOffsetStoreIsReparseItem([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $item = Get-Item -LiteralPath $Path -Force
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
        if (-not [string]::IsNullOrWhiteSpace([string]$item.LinkType)) { return $true }
    }
    catch {
        throw 'PATH_REPARSE_CHECK_FAILED'
    }
    return $false
}

function Assert-TelegramCanonicalOffsetStoreNoReparseInChain {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$StopAtRoot
    )
    $stop = Get-TelegramCanonicalOffsetStoreNormalizedPath $StopAtRoot
    $current = Get-TelegramCanonicalOffsetStoreNormalizedPath $Path
    if ([string]::IsNullOrWhiteSpace($stop) -or [string]::IsNullOrWhiteSpace($current)) {
        throw 'PATH_REPARSE_CHECK_FAILED'
    }
    if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $stop -Path $current)) {
        throw 'PATH_OUTSIDE_REPARSE_STOP_ROOT'
    }
    while ($true) {
        if (Test-TelegramCanonicalOffsetStoreIsReparseItem -Path $current) {
            throw 'PATH_REPARSE_BLOCKED'
        }
        if ($current.Equals($stop, [StringComparison]::OrdinalIgnoreCase)) { break }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrWhiteSpace($parent)) { throw 'PATH_REPARSE_CHECK_FAILED' }
        $parentNorm = Get-TelegramCanonicalOffsetStoreNormalizedPath $parent
        if ([string]::IsNullOrWhiteSpace($parentNorm) -or $parentNorm.Equals($current, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'PATH_REPARSE_CHECK_FAILED'
        }
        if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $stop -Path $parentNorm)) { break }
        $current = $parentNorm
    }
}

function Get-TelegramCanonicalOffsetStorePath([string]$ControlRootHint) {
    $ctrl = Resolve-TelegramCanonicalOffsetStoreControlRoot $ControlRootHint
    if ([string]::IsNullOrWhiteSpace($ctrl)) { throw 'CONTROL_ROOT_EMPTY' }
    return (Join-Path (Join-Path $ctrl '.pipeline-local') $script:TelegramCanonicalOffsetStoreFileName)
}

function Get-TelegramCanonicalOffsetStoreLockPath([string]$ControlRootHint) {
    $ctrl = Resolve-TelegramCanonicalOffsetStoreControlRoot $ControlRootHint
    if ([string]::IsNullOrWhiteSpace($ctrl)) { throw 'CONTROL_ROOT_EMPTY' }
    return (Join-Path (Join-Path $ctrl '.pipeline-local') $script:TelegramCanonicalOffsetStoreLockFileName)
}

function Assert-TelegramCanonicalOffsetStorePathsSafe {
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][string]$StorePath,
        [Parameter(Mandatory = $true)][string]$LockPath,
        [string]$TmpPath = '',
        [string]$BakPath = ''
    )
    $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ControlRoot
    Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $ctrl -StopAtRoot $ctrl
    Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $StorePath -StopAtRoot $ctrl
    Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $LockPath -StopAtRoot $ctrl
    if (-not [string]::IsNullOrWhiteSpace($TmpPath)) {
        Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $TmpPath -StopAtRoot $ctrl
    }
    if (-not [string]::IsNullOrWhiteSpace($BakPath)) {
        Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $BakPath -StopAtRoot $ctrl
    }
    if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $StorePath)) {
        throw 'STORE_PATH_OUTSIDE_CONTROL_ROOT'
    }
    if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $LockPath)) {
        throw 'LOCK_PATH_OUTSIDE_CONTROL_ROOT'
    }
    $expectedStore = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStorePath -ControlRootHint $ctrl)
    $expectedLock = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStoreLockPath -ControlRootHint $ctrl)
    $fullStore = Get-TelegramCanonicalOffsetStoreNormalizedPath $StorePath
    $fullLock = Get-TelegramCanonicalOffsetStoreNormalizedPath $LockPath
    if (-not $fullStore.Equals($expectedStore, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'STORE_PATH_NOT_CANONICAL'
    }
    if (-not $fullLock.Equals($expectedLock, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'LOCK_PATH_NOT_CANONICAL'
    }
    if (-not [string]::IsNullOrWhiteSpace($TmpPath)) {
        $fullTmp = Get-TelegramCanonicalOffsetStoreNormalizedPath $TmpPath
        if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $fullTmp)) {
            throw 'TMP_PATH_OUTSIDE_CONTROL_ROOT'
        }
        if (-not $fullTmp.Equals($expectedStore + '.tmp', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'TMP_PATH_NOT_SIBLING'
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($BakPath)) {
        $fullBak = Get-TelegramCanonicalOffsetStoreNormalizedPath $BakPath
        if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $fullBak)) {
            throw 'BAK_PATH_OUTSIDE_CONTROL_ROOT'
        }
        if (-not $fullBak.Equals($expectedStore + '.bak', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'BAK_PATH_NOT_SIBLING'
        }
    }
}

function Assert-TelegramCanonicalOffsetStoreInitTmpPathSafe {
    <#
      Initialize-only unique tmp path validation (no create / no delete).
      Reuses PathsSafe for ControlRoot/store/lock (TmpPath/BakPath omitted).
      Accepts only {storeFileName}.init.{guid32}.tmp in the store parent directory.
      Rejects fixed store.tmp / store.bak siblings.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][string]$StorePath,
        [Parameter(Mandatory = $true)][string]$LockPath,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][string]$InitTmpPath,
        [string]$OwnedRootGate = ''
    )

    Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ControlRoot -StorePath $StorePath -LockPath $LockPath

    if ($null -eq $InitTmpPath -or [string]::IsNullOrWhiteSpace([string]$InitTmpPath)) {
        throw 'INIT_TMP_PATH_EMPTY'
    }

    $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ControlRoot
    $fullStore = Get-TelegramCanonicalOffsetStoreNormalizedPath $StorePath
    $fullInit = Get-TelegramCanonicalOffsetStoreNormalizedPath $InitTmpPath
    if ([string]::IsNullOrWhiteSpace($ctrl) -or [string]::IsNullOrWhiteSpace($fullStore)) {
        throw 'CONTROL_ROOT_EMPTY'
    }
    if ([string]::IsNullOrWhiteSpace($fullInit)) {
        throw 'INIT_TMP_PATH_EMPTY'
    }

    $fixedTmp = $fullStore + '.tmp'
    $fixedBak = $fullStore + '.bak'
    if ($fullInit.Equals($fixedTmp, [StringComparison]::OrdinalIgnoreCase) -or
        $fullInit.Equals($fixedBak, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'INIT_TMP_FIXED_SIBLING_FORBIDDEN'
    }

    $storeParent = Split-Path -Parent $fullStore
    $initParent = Split-Path -Parent $fullInit
    if ([string]::IsNullOrWhiteSpace($storeParent) -or [string]::IsNullOrWhiteSpace($initParent)) {
        throw 'INIT_TMP_PARENT_MISMATCH'
    }
    $storeParentNorm = Get-TelegramCanonicalOffsetStoreNormalizedPath $storeParent
    $initParentNorm = Get-TelegramCanonicalOffsetStoreNormalizedPath $initParent
    if ([string]::IsNullOrWhiteSpace($storeParentNorm) -or [string]::IsNullOrWhiteSpace($initParentNorm) -or
        (-not $initParentNorm.Equals($storeParentNorm, [StringComparison]::OrdinalIgnoreCase))) {
        throw 'INIT_TMP_PARENT_MISMATCH'
    }

    $storeFileName = Split-Path -Leaf $fullStore
    $initFileName = Split-Path -Leaf $fullInit
    if ([string]::IsNullOrWhiteSpace($storeFileName) -or [string]::IsNullOrWhiteSpace($initFileName)) {
        throw 'INIT_TMP_NAME_INVALID'
    }
    $prefix = $storeFileName + '.init.'
    $suffix = '.tmp'
    $minLen = $prefix.Length + 32 + $suffix.Length
    if ($initFileName.Length -ne $minLen) {
        throw 'INIT_TMP_NAME_INVALID'
    }
    if (-not $initFileName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'INIT_TMP_NAME_INVALID'
    }
    if (-not $initFileName.EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'INIT_TMP_NAME_INVALID'
    }
    $guidPart = $initFileName.Substring($prefix.Length, 32)
    if ($guidPart -notmatch '^[0-9a-fA-F]{32}$') {
        throw 'INIT_TMP_NAME_INVALID'
    }

    if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $fullInit)) {
        throw 'TMP_PATH_OUTSIDE_CONTROL_ROOT'
    }

    if (-not [string]::IsNullOrWhiteSpace($OwnedRootGate)) {
        if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $fullInit)) {
            throw 'INIT_TMP_PATH_OUTSIDE_OWNED_ROOT'
        }
    }

    Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $fullInit -StopAtRoot $ctrl
}

# -----------------------------------------------------------------------------
# Private type / schema helpers (no I/O)
# -----------------------------------------------------------------------------

function Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) {
        return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_NULL' }
    }
    if ($Value -is [System.Array]) {
        return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_TYPE' }
    }

    $t = $Value.GetType()
    if ($t -eq [string] -or $t -eq [bool] -or $t -eq [double] -or $t -eq [float] `
            -or $t -eq [decimal] -or $t -eq [datetime] -or $t -eq [guid]) {
        return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_TYPE' }
    }

    try {
        $n = [int64]0
        if ($Value -is [int64]) {
            $n = [int64]$Value
        }
        elseif ($Value -is [int32] -or $Value -is [int16] -or $Value -is [sbyte] -or $Value -is [byte] `
                -or $Value -is [uint16] -or $Value -is [uint32]) {
            $n = [int64]$Value
        }
        elseif ($Value -is [uint64]) {
            $u = [uint64]$Value
            if ($u -gt [uint64][int64]::MaxValue) {
                return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_OVERFLOW' }
            }
            $n = [int64]$u
        }
        else {
            return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_TYPE' }
        }

        if ($n -lt [int64]0) {
            return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_NEGATIVE' }
        }
        return [pscustomobject]@{ Ok = $true; Value = $n; Reason = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Value = [int64]0; Reason = 'VALUE_TYPE' }
    }
}

function Test-TelegramCanonicalOffsetStoreIsSchemaVersion1 {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_VERSION_NULL' }
    }
    if ($Value -is [System.Array]) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_VERSION_TYPE' }
    }
    $t = $Value.GetType()
    if ($t -eq [string] -or $t -eq [bool] -or $t -eq [double] -or $t -eq [float] `
            -or $t -eq [decimal] -or $t -eq [datetime] -or $t -eq [guid] -or $t -eq [uint64]) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_VERSION_TYPE' }
    }
    try {
        if ($Value -is [int32]) {
            if ([int32]$Value -ne [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion) {
                return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_MISMATCH' }
            }
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        if ($Value -is [int64] -or $Value -is [int16] -or $Value -is [sbyte] -or $Value -is [byte] `
                -or $Value -is [uint16] -or $Value -is [uint32]) {
            $n = [int64]$Value
            if ($n -ne [int64]$script:TelegramCanonicalOffsetStoreSchemaVersion) {
                return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_MISMATCH' }
            }
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_VERSION_TYPE' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCHEMA_VERSION_TYPE' }
    }
}

function Test-TelegramCanonicalOffsetStoreUpdatedAtFormat([AllowNull()][object]$Value) {
    if ($null -eq $Value) {
        return [pscustomobject]@{ Ok = $false; Reason = 'UPDATED_AT_NULL' }
    }
    if ($Value -isnot [string]) {
        return [pscustomobject]@{ Ok = $false; Reason = 'UPDATED_AT_TYPE' }
    }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'UPDATED_AT_EMPTY' }
    }
    # Strict contract: explicit trailing UTC designator 'Z' only (reject +00:00 / bare local).
    if (-not $s.EndsWith('Z', [StringComparison]::Ordinal)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'UPDATED_AT_FORMAT' }
    }
    $styles = [System.Globalization.DateTimeStyles]::RoundtripKind
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    foreach ($fmt in $script:TelegramCanonicalOffsetStoreUpdatedAtExactFormats) {
        $dto = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParseExact($s, $fmt, $culture, $styles, [ref]$dto)) {
            # K interprets Z as UTC; still require Offset==Zero (reject non-UTC offsets).
            # Do not rewrite / coerce non-UTC inputs into UTC.
            if ($dto.Offset -ne [TimeSpan]::Zero) {
                return [pscustomobject]@{ Ok = $false; Reason = 'UPDATED_AT_NOT_UTC' }
            }
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'UPDATED_AT_FORMAT' }
}

function Test-TelegramCanonicalOffsetStoreBotFingerprintFormat([AllowNull()][object]$Value) {
    if ($null -eq $Value) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BOT_FINGERPRINT_NULL' }
    }
    if ($Value -isnot [string]) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BOT_FINGERPRINT_TYPE' }
    }
    $s = [string]$Value
    if ($s -cnotmatch $script:TelegramCanonicalOffsetStoreBotFpPattern) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BOT_FINGERPRINT_FORMAT' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Get-TelegramCanonicalOffsetStoreProp($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) {
        if ($Obj.ContainsKey($Name)) { return $Obj[$Name] }
        return $null
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Test-TelegramCanonicalOffsetStoreHasProp($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [hashtable]) { return $Obj.ContainsKey($Name) }
    return ($null -ne $Obj.PSObject.Properties[$Name])
}

function Get-TelegramCanonicalOffsetStorePropertyNames($Obj) {
    $names = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Obj) { return @() }
    if ($Obj -is [hashtable]) {
        foreach ($k in $Obj.Keys) { [void]$names.Add([string]$k) }
        return @($names.ToArray())
    }
    foreach ($p in $Obj.PSObject.Properties) { [void]$names.Add([string]$p.Name) }
    return @($names.ToArray())
}

function New-TelegramCanonicalOffsetStoreUtcNowString {
    # Emit explicit trailing UTC designator 'Z' (not +00:00). Validators parse via format 'K'.
    # Note: DateTimeOffset.ToString(...K) may emit +00:00 on some runtimes; that fails EndsWith('Z').
    $utc = [DateTimeOffset]::UtcNow.UtcDateTime
    return $utc.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff", [System.Globalization.CultureInfo]::InvariantCulture) + 'Z'
}

function New-TelegramCanonicalOffsetStoreResult {
    param(
        [bool]$Ok,
        [string]$Reason,
        [AllowNull()]$Store = $null,
        [bool]$Saved = $false,
        [Nullable[int64]]$Revision = $null,
        [Nullable[int64]]$NextOffset = $null,
        [AllowNull()]$LastCommittedUpdateId = $null,
        [string]$BotTokenFingerprint = '',
        [string]$UpdatedAt = '',
        [bool]$HadRaceWindow = $false
    )
    return [pscustomobject]@{
        Ok                   = $Ok
        Reason               = $Reason
        Store                = $Store
        Saved                = $Saved
        Revision             = $Revision
        NextOffset           = $NextOffset
        LastCommittedUpdateId = $LastCommittedUpdateId
        BotTokenFingerprint  = $BotTokenFingerprint
        UpdatedAt            = $UpdatedAt
        HadRaceWindow        = $HadRaceWindow
    }
}

function ConvertTo-TelegramCanonicalOffsetStoreHashtable($Obj) {
    <#
      Normalize a validated store object into a strict hashtable.
      Caller must have already passed Test-TelegramCanonicalOffsetStore.
    #>
    $schema = Get-TelegramCanonicalOffsetStoreProp $Obj 'schema_version'
    $next = Get-TelegramCanonicalOffsetStoreProp $Obj 'next_offset'
    $last = Get-TelegramCanonicalOffsetStoreProp $Obj 'last_committed_update_id'
    $rev = Get-TelegramCanonicalOffsetStoreProp $Obj 'revision'
    $fp = Get-TelegramCanonicalOffsetStoreProp $Obj 'bot_token_fingerprint'
    $uat = Get-TelegramCanonicalOffsetStoreProp $Obj 'updated_at'

    $nextV = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $next
    $revV = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $rev
    $lastOut = $null
    if ($null -ne $last) {
        $lastV = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $last
        $lastOut = $lastV.Value
    }

    return @{
        schema_version            = [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion
        next_offset               = [int64]$nextV.Value
        last_committed_update_id  = $lastOut
        revision                  = [int64]$revV.Value
        bot_token_fingerprint     = [string]$fp
        updated_at                = [string]$uat
    }
}

function ConvertTo-TelegramCanonicalOffsetStoreJsonPayload([hashtable]$Store) {
    $last = $Store['last_committed_update_id']
    $out = [ordered]@{
        schema_version           = [int32]$Store['schema_version']
        next_offset              = [int64]$Store['next_offset']
        last_committed_update_id = $last
        revision                 = [int64]$Store['revision']
        bot_token_fingerprint    = [string]$Store['bot_token_fingerprint']
        updated_at               = [string]$Store['updated_at']
    }
    return ($out | ConvertTo-Json -Compress -Depth 5)
}

function Enter-TelegramCanonicalOffsetStoreLock {
    param(
        [Parameter(Mandatory = $true)][string]$LockPath,
        [int]$TimeoutMs = 3000
    )
    if ($TimeoutMs -lt 1) { throw 'LOCK_TIMEOUT' }
    $dir = Split-Path -Parent $LockPath
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        # Never mkdir here (no auto-init of .pipeline-local).
        throw 'LOCK_DIR_MISSING'
    }
    # Side effect: OpenOrCreate may create the lock *file* when the parent dir exists.
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        try {
            $fs = [System.IO.File]::Open(
                $LockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
            return $fs
        }
        catch {
            Start-Sleep -Milliseconds 40
        }
    }
    throw 'LOCK_TIMEOUT'
}

function Exit-TelegramCanonicalOffsetStoreLock($FileStream) {
    if ($null -ne $FileStream) {
        try { $FileStream.Close() } catch { }
        try { $FileStream.Dispose() } catch { }
    }
}

function Remove-TelegramCanonicalOffsetStoreOwnedSibling {
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('tmp', 'bak')][string]$Kind
    )
    $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ControlRoot
    $full = Get-TelegramCanonicalOffsetStoreNormalizedPath $Path
    $expectedStore = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStorePath -ControlRootHint $ctrl)
    $expected = if ($Kind -eq 'tmp') { $expectedStore + '.tmp' } else { $expectedStore + '.bak' }
    if (-not $full.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) { return }
    if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $full)) { return }
    if (-not (Test-Path -LiteralPath $full)) { return }
    try {
        Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $full -StopAtRoot $ctrl
        Remove-Item -LiteralPath $full -Force -ErrorAction Stop
    }
    catch {
        # Ownership-unknown or reparse: leave residue; never broaden cleanup.
    }
}

function Save-TelegramCanonicalOffsetStoreAtomicReplaceExisting {
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][string]$StorePath,
        [Parameter(Mandatory = $true)][string]$JsonText
    )
    $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ControlRoot
    $full = Get-TelegramCanonicalOffsetStoreNormalizedPath $StorePath
    if (-not (Test-Path -LiteralPath $full)) {
        throw 'STORE_MISSING'
    }
    $tmp = $full + '.tmp'
    $bak = $full + '.bak'
    Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $full -LockPath (Get-TelegramCanonicalOffsetStoreLockPath -ControlRootHint $ctrl) `
        -TmpPath $tmp -BakPath $bak

    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    try {
        [System.IO.File]::WriteAllText($tmp, $JsonText, $utf8NoBom)
    }
    catch {
        throw 'STORE_WRITE_FAILED'
    }

    $fsFlush = $null
    try {
        $fsFlush = [System.IO.File]::Open($tmp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $fsFlush.Flush($true)
    }
    catch {
        throw 'STORE_FLUSH_FAILED'
    }
    finally {
        if ($null -ne $fsFlush) {
            try { $fsFlush.Close() } catch { }
            try { $fsFlush.Dispose() } catch { }
        }
    }

    # Existing store only: File.Replace. No delete-then-move. No File.Move init branch.
    try {
        if (Test-Path -LiteralPath $bak) {
            Remove-TelegramCanonicalOffsetStoreOwnedSibling -ControlRoot $ctrl -Path $bak -Kind bak
        }
        [System.IO.File]::Replace($tmp, $full, $bak)
    }
    catch {
        throw 'ATOMIC_REPLACE_UNAVAILABLE'
    }
    finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-TelegramCanonicalOffsetStoreOwnedSibling -ControlRoot $ctrl -Path $tmp -Kind tmp
        }
    }
    if (Test-Path -LiteralPath $bak) {
        Remove-TelegramCanonicalOffsetStoreOwnedSibling -ControlRoot $ctrl -Path $bak -Kind bak
    }
}

function Save-TelegramCanonicalOffsetStoreAtomicCreateOnce {
    <#
      Initialize-only create-once publish. Caller MUST already hold the store lock.
      Does not acquire/release lock. Does not call File.Replace.
      Unique tmp: {storeFileName}.init.{guid32}.tmp via FileMode.CreateNew,
      UTF-8 write, Flush(true), then same-directory non-overwrite File.Move.
      Cleanup is limited to the tmp this call successfully CreateNew'd.
      Does not delete fixed .tmp/.bak, foreign tmps, or an existing final store.
      Final existence/content/idempotency checks belong to Initialize (not here).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][string]$StorePath,
        [Parameter(Mandatory = $true)][string]$LockPath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Payload,
        [string]$OwnedRootGate = ''
    )

    Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ControlRoot -StorePath $StorePath -LockPath $LockPath

    $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ControlRoot
    $fullStore = Get-TelegramCanonicalOffsetStoreNormalizedPath $StorePath
    $storeParent = Split-Path -Parent $fullStore
    $storeFileName = Split-Path -Leaf $fullStore
    if ([string]::IsNullOrWhiteSpace($storeParent) -or [string]::IsNullOrWhiteSpace($storeFileName)) {
        throw 'STORE_PATH_NOT_CANONICAL'
    }

    $guid32 = [guid]::NewGuid().ToString('N')
    $initTmpPath = Join-Path $storeParent ($storeFileName + '.init.' + $guid32 + '.tmp')

    if ([string]::IsNullOrWhiteSpace($OwnedRootGate)) {
        Assert-TelegramCanonicalOffsetStoreInitTmpPathSafe -ControlRoot $ControlRoot -StorePath $StorePath `
            -LockPath $LockPath -InitTmpPath $initTmpPath
    }
    else {
        Assert-TelegramCanonicalOffsetStoreInitTmpPathSafe -ControlRoot $ControlRoot -StorePath $StorePath `
            -LockPath $LockPath -InitTmpPath $initTmpPath -OwnedRootGate $OwnedRootGate
    }

    $fullInit = Get-TelegramCanonicalOffsetStoreNormalizedPath $initTmpPath
    $ownedTmp = $false
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $fs = $null

    try {
        try {
            $fs = [System.IO.File]::Open(
                $fullInit,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
        }
        catch {
            throw 'STORE_WRITE_FAILED'
        }
        $ownedTmp = $true

        try {
            Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $fullInit -StopAtRoot $ctrl
        }
        catch {
            # Path may no longer be a safe owned target; leave residue.
            $ownedTmp = $false
            throw
        }

        try {
            $bytes = $utf8NoBom.GetBytes([string]$Payload)
            $fs.Write($bytes, 0, $bytes.Length)
        }
        catch {
            throw 'STORE_WRITE_FAILED'
        }

        try {
            $fs.Flush($true)
        }
        catch {
            throw 'STORE_FLUSH_FAILED'
        }
        finally {
            if ($null -ne $fs) {
                try { $fs.Close() } catch { }
                try { $fs.Dispose() } catch { }
                $fs = $null
            }
        }

        try {
            Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $fullInit -StopAtRoot $ctrl
        }
        catch {
            $ownedTmp = $false
            throw
        }

        # Non-overwrite publish. Dest-exists fails Move and must leave existing store intact.
        try {
            [System.IO.File]::Move($fullInit, $fullStore)
        }
        catch {
            throw 'INIT_PUBLISH_FAILED'
        }

        # Move succeeded: tmp path no longer ours to delete.
        $ownedTmp = $false
        return [pscustomobject]@{ Published = $true }
    }
    finally {
        if ($null -ne $fs) {
            try { $fs.Close() } catch { }
            try { $fs.Dispose() } catch { }
            $fs = $null
        }
        if ($ownedTmp) {
            try {
                $candidate = Get-TelegramCanonicalOffsetStoreNormalizedPath $fullInit
                if ([string]::IsNullOrWhiteSpace($candidate)) { throw 'SKIP_CLEANUP' }
                if (-not $candidate.Equals($fullInit, [StringComparison]::OrdinalIgnoreCase)) { throw 'SKIP_CLEANUP' }
                if ($candidate.Equals($fullStore, [StringComparison]::OrdinalIgnoreCase)) { throw 'SKIP_CLEANUP' }
                $fixedTmp = $fullStore + '.tmp'
                $fixedBak = $fullStore + '.bak'
                if ($candidate.Equals($fixedTmp, [StringComparison]::OrdinalIgnoreCase) -or
                    $candidate.Equals($fixedBak, [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'SKIP_CLEANUP'
                }
                if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $ctrl -Path $candidate)) {
                    throw 'SKIP_CLEANUP'
                }
                Assert-TelegramCanonicalOffsetStoreNoReparseInChain -Path $candidate -StopAtRoot $ctrl
                if (Test-Path -LiteralPath $candidate) {
                    Remove-Item -LiteralPath $candidate -Force -ErrorAction Stop
                }
            }
            catch {
                # Ownership-unknown or reparse: leave residue; never broaden cleanup.
            }
        }
    }
}

function Assert-TelegramCanonicalOffsetStoreJsonNoDuplicateKeys {
    <#
      Token/state scan of raw JSON BEFORE ConvertFrom-Json.
      Rejects duplicate property names within the same object (decoded key equality,
      including Unicode escapes). Does not treat string-contents as structural keys.
      Nested objects each have their own key set. Throws fixed Reason codes only:
        JSON_DUPLICATE_KEY | STORE_CORRUPT
      Never appends JSON body, tokens, or exception text to Reason.
    #>
    param([Parameter(Mandatory = $true)][AllowNull()][string]$Raw)

    if ($null -eq $Raw) { throw 'STORE_CORRUPT' }
    $s = [string]$Raw
    $n = $s.Length
    if ($n -lt 1) { throw 'STORE_CORRUPT' }

    $script:__TgCosJsonIdx = 0

    function script:Get-TgCosJsonPeek {
        if ($script:__TgCosJsonIdx -ge $n) { return [char]0 }
        return $s[$script:__TgCosJsonIdx]
    }

    function script:Invoke-TgCosJsonSkipWs {
        while ($script:__TgCosJsonIdx -lt $n) {
            $c = $s[$script:__TgCosJsonIdx]
            if ($c -eq [char]0xFEFF) { $script:__TgCosJsonIdx++; continue }
            if ([char]::IsWhiteSpace($c)) { $script:__TgCosJsonIdx++; continue }
            break
        }
    }

    function script:Read-TgCosJsonStringDecoded {
        if ((Get-TgCosJsonPeek) -ne [char]0x22) { throw 'STORE_CORRUPT' }
        $script:__TgCosJsonIdx++
        $sb = New-Object System.Text.StringBuilder
        while ($script:__TgCosJsonIdx -lt $n) {
            $c = $s[$script:__TgCosJsonIdx]
            $script:__TgCosJsonIdx++
            if ($c -eq [char]0x22) {
                return $sb.ToString()
            }
            if ($c -eq [char]0x5C) {
                if ($script:__TgCosJsonIdx -ge $n) { throw 'STORE_CORRUPT' }
                $e = $s[$script:__TgCosJsonIdx]
                $script:__TgCosJsonIdx++
                switch ($e) {
                    ([char]0x22) { [void]$sb.Append([char]0x22) }
                    ([char]0x5C) { [void]$sb.Append([char]0x5C) }
                    ([char]0x2F) { [void]$sb.Append([char]0x2F) }
                    'b' { [void]$sb.Append([char]0x08) }
                    'f' { [void]$sb.Append([char]0x0C) }
                    'n' { [void]$sb.Append([char]0x0A) }
                    'r' { [void]$sb.Append([char]0x0D) }
                    't' { [void]$sb.Append([char]0x09) }
                    'u' {
                        if (($script:__TgCosJsonIdx + 4) -gt $n) { throw 'STORE_CORRUPT' }
                        $hex = $s.Substring($script:__TgCosJsonIdx, 4)
                        $script:__TgCosJsonIdx += 4
                        if ($hex -notmatch '^[0-9A-Fa-f]{4}$') { throw 'STORE_CORRUPT' }
                        $code = [Convert]::ToInt32($hex, 16)
                        [void]$sb.Append([char]$code)
                    }
                    default { throw 'STORE_CORRUPT' }
                }
                continue
            }
            # Unescaped control chars are invalid in JSON strings.
            if ([int][char]$c -lt 0x20) { throw 'STORE_CORRUPT' }
            [void]$sb.Append($c)
        }
        throw 'STORE_CORRUPT'
    }

    function script:Skip-TgCosJsonNumber {
        $start = $script:__TgCosJsonIdx
        $c = Get-TgCosJsonPeek
        if ($c -eq '-') { $script:__TgCosJsonIdx++; $c = Get-TgCosJsonPeek }
        if ($c -eq '0') {
            $script:__TgCosJsonIdx++
        }
        elseif ($c -ge '1' -and $c -le '9') {
            while ($script:__TgCosJsonIdx -lt $n) {
                $d = $s[$script:__TgCosJsonIdx]
                if ($d -ge '0' -and $d -le '9') { $script:__TgCosJsonIdx++; continue }
                break
            }
        }
        else {
            throw 'STORE_CORRUPT'
        }
        if ((Get-TgCosJsonPeek) -eq '.') {
            $script:__TgCosJsonIdx++
            $digit = $false
            while ($script:__TgCosJsonIdx -lt $n) {
                $d = $s[$script:__TgCosJsonIdx]
                if ($d -ge '0' -and $d -le '9') { $digit = $true; $script:__TgCosJsonIdx++; continue }
                break
            }
            if (-not $digit) { throw 'STORE_CORRUPT' }
        }
        $exp = Get-TgCosJsonPeek
        if ($exp -eq 'e' -or $exp -eq 'E') {
            $script:__TgCosJsonIdx++
            $sign = Get-TgCosJsonPeek
            if ($sign -eq '+' -or $sign -eq '-') { $script:__TgCosJsonIdx++ }
            $digit = $false
            while ($script:__TgCosJsonIdx -lt $n) {
                $d = $s[$script:__TgCosJsonIdx]
                if ($d -ge '0' -and $d -le '9') { $digit = $true; $script:__TgCosJsonIdx++; continue }
                break
            }
            if (-not $digit) { throw 'STORE_CORRUPT' }
        }
        if ($script:__TgCosJsonIdx -le $start) { throw 'STORE_CORRUPT' }
    }

    function script:Skip-TgCosJsonLiteral([string]$Lit) {
        $len = $Lit.Length
        if (($script:__TgCosJsonIdx + $len) -gt $n) { throw 'STORE_CORRUPT' }
        if (-not $s.Substring($script:__TgCosJsonIdx, $len).Equals($Lit, [StringComparison]::Ordinal)) {
            throw 'STORE_CORRUPT'
        }
        $script:__TgCosJsonIdx += $len
    }

    function script:Invoke-TgCosJsonParseValue {
        Invoke-TgCosJsonSkipWs
        if ($script:__TgCosJsonIdx -ge $n) { throw 'STORE_CORRUPT' }
        $c = Get-TgCosJsonPeek
        if ($c -eq '{') {
            Invoke-TgCosJsonParseObject
            return
        }
        if ($c -eq '[') {
            Invoke-TgCosJsonParseArray
            return
        }
        if ($c -eq [char]0x22) {
            $null = Read-TgCosJsonStringDecoded
            return
        }
        if ($c -eq '-' -or ($c -ge '0' -and $c -le '9')) {
            Skip-TgCosJsonNumber
            return
        }
        if ($c -eq 't') { Skip-TgCosJsonLiteral 'true'; return }
        if ($c -eq 'f') { Skip-TgCosJsonLiteral 'false'; return }
        if ($c -eq 'n') { Skip-TgCosJsonLiteral 'null'; return }
        throw 'STORE_CORRUPT'
    }

    function script:Invoke-TgCosJsonParseObject {
        if ((Get-TgCosJsonPeek) -ne '{') { throw 'STORE_CORRUPT' }
        $script:__TgCosJsonIdx++
        $keys = New-Object -TypeName 'System.Collections.Generic.HashSet[string]' -ArgumentList @([StringComparer]::Ordinal)
        Invoke-TgCosJsonSkipWs
        if ((Get-TgCosJsonPeek) -eq '}') {
            $script:__TgCosJsonIdx++
            return
        }
        while ($true) {
            Invoke-TgCosJsonSkipWs
            if ((Get-TgCosJsonPeek) -ne [char]0x22) { throw 'STORE_CORRUPT' }
            $key = Read-TgCosJsonStringDecoded
            if (-not $keys.Add($key)) {
                throw 'JSON_DUPLICATE_KEY'
            }
            Invoke-TgCosJsonSkipWs
            if ((Get-TgCosJsonPeek) -ne ':') { throw 'STORE_CORRUPT' }
            $script:__TgCosJsonIdx++
            Invoke-TgCosJsonParseValue
            Invoke-TgCosJsonSkipWs
            $sep = Get-TgCosJsonPeek
            if ($sep -eq '}') {
                $script:__TgCosJsonIdx++
                return
            }
            if ($sep -eq ',') {
                $script:__TgCosJsonIdx++
                continue
            }
            throw 'STORE_CORRUPT'
        }
    }

    function script:Invoke-TgCosJsonParseArray {
        if ((Get-TgCosJsonPeek) -ne '[') { throw 'STORE_CORRUPT' }
        $script:__TgCosJsonIdx++
        Invoke-TgCosJsonSkipWs
        if ((Get-TgCosJsonPeek) -eq ']') {
            $script:__TgCosJsonIdx++
            return
        }
        while ($true) {
            Invoke-TgCosJsonParseValue
            Invoke-TgCosJsonSkipWs
            $sep = Get-TgCosJsonPeek
            if ($sep -eq ']') {
                $script:__TgCosJsonIdx++
                return
            }
            if ($sep -eq ',') {
                $script:__TgCosJsonIdx++
                continue
            }
            throw 'STORE_CORRUPT'
        }
    }

    try {
        Invoke-TgCosJsonSkipWs
        Invoke-TgCosJsonParseValue
        Invoke-TgCosJsonSkipWs
        if ($script:__TgCosJsonIdx -lt $n) { throw 'STORE_CORRUPT' }
    }
    catch {
        $code = [string]$_.Exception.Message
        if ($code -eq 'JSON_DUPLICATE_KEY' -or $code -eq 'STORE_CORRUPT') { throw $code }
        throw 'STORE_CORRUPT'
    }
}

function Read-TelegramCanonicalOffsetStoreRawObject {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw 'STORE_MISSING'
    }
    $raw = $null
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    }
    catch {
        throw 'STORE_CORRUPT'
    }
    if ([string]::IsNullOrWhiteSpace($raw)) { throw 'STORE_CORRUPT' }
    # Duplicate-key / structural scan MUST run before ConvertFrom-Json (last-wins otherwise).
    Assert-TelegramCanonicalOffsetStoreJsonNoDuplicateKeys -Raw $raw
    $obj = $null
    try {
        $obj = $raw | ConvertFrom-Json
    }
    catch {
        throw 'STORE_CORRUPT'
    }
    if ($null -eq $obj) { throw 'STORE_CORRUPT' }
    return $obj
}

# -----------------------------------------------------------------------------
# Public API 2: VALIDATE_STORE (pure; no I/O)
# -----------------------------------------------------------------------------

function Test-TelegramCanonicalOffsetStore {
    <#
      Pure schema / type / invariant validation. No I/O.
      Reason codes are fixed; never concatenate inputs or exception text.
    #>
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$Store,
        [string]$ExpectedBotTokenFingerprint = ''
    )

    if ($null -eq $Store) {
        return [pscustomobject]@{ Ok = $false; Reason = 'STORE_NULL' }
    }

    $allowed = @(
        'schema_version'
        'next_offset'
        'last_committed_update_id'
        'revision'
        'bot_token_fingerprint'
        'updated_at'
    )
    $names = @(Get-TelegramCanonicalOffsetStorePropertyNames $Store)
    if ($names.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'STORE_CORRUPT' }
    }
    foreach ($n in $names) {
        if ($allowed -notcontains $n) {
            return [pscustomobject]@{ Ok = $false; Reason = 'STORE_EXTRA_PROPERTY' }
        }
    }
    foreach ($req in $allowed) {
        if (-not (Test-TelegramCanonicalOffsetStoreHasProp -Obj $Store -Name $req)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'STORE_MISSING_PROPERTY' }
        }
    }

    $sv = Test-TelegramCanonicalOffsetStoreIsSchemaVersion1 (Get-TelegramCanonicalOffsetStoreProp $Store 'schema_version')
    if (-not $sv.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$sv.Reason }
    }

    $nextV = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 (Get-TelegramCanonicalOffsetStoreProp $Store 'next_offset')
    if (-not $nextV.Ok) {
        $map = @{
            VALUE_NULL     = 'NEXT_OFFSET_NULL'
            VALUE_TYPE     = 'NEXT_OFFSET_TYPE'
            VALUE_OVERFLOW = 'NEXT_OFFSET_OVERFLOW'
            VALUE_NEGATIVE = 'NEXT_OFFSET_NEGATIVE'
        }
        $r = [string]$nextV.Reason
        if ($map.ContainsKey($r)) { $r = $map[$r] }
        return [pscustomobject]@{ Ok = $false; Reason = $r }
    }

    $revV = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 (Get-TelegramCanonicalOffsetStoreProp $Store 'revision')
    if (-not $revV.Ok) {
        $map = @{
            VALUE_NULL     = 'REVISION_NULL'
            VALUE_TYPE     = 'REVISION_TYPE'
            VALUE_OVERFLOW = 'REVISION_OVERFLOW'
            VALUE_NEGATIVE = 'REVISION_NEGATIVE'
        }
        $r = [string]$revV.Reason
        if ($map.ContainsKey($r)) { $r = $map[$r] }
        return [pscustomobject]@{ Ok = $false; Reason = $r }
    }

    $lastRaw = Get-TelegramCanonicalOffsetStoreProp $Store 'last_committed_update_id'
    $lastValue = $null
    if ($null -eq $lastRaw) {
        $lastValue = $null
    }
    else {
        $lastV = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $lastRaw
        if (-not $lastV.Ok) {
            $map = @{
                VALUE_NULL     = 'LAST_COMMITTED_NULL'
                VALUE_TYPE     = 'LAST_COMMITTED_TYPE'
                VALUE_OVERFLOW = 'LAST_COMMITTED_OVERFLOW'
                VALUE_NEGATIVE = 'LAST_COMMITTED_NEGATIVE'
            }
            $r = [string]$lastV.Reason
            if ($map.ContainsKey($r)) { $r = $map[$r] }
            return [pscustomobject]@{ Ok = $false; Reason = $r }
        }
        $lastValue = [int64]$lastV.Value
    }

    $next = [int64]$nextV.Value
    if ($next -eq [int64]0) {
        if ($null -ne $lastValue) {
            return [pscustomobject]@{ Ok = $false; Reason = 'INVARIANT_ZERO_OFFSET_REQUIRES_NULL_LAST' }
        }
    }
    else {
        if ($null -eq $lastValue) {
            return [pscustomobject]@{ Ok = $false; Reason = 'INVARIANT_NONZERO_OFFSET_REQUIRES_LAST' }
        }
        if ([int64]$lastValue -eq [int64]::MaxValue) {
            return [pscustomobject]@{ Ok = $false; Reason = 'LAST_COMMITTED_OVERFLOW' }
        }
        $expectedNext = [int64]$lastValue + [int64]1
        if ($expectedNext -ne $next) {
            return [pscustomobject]@{ Ok = $false; Reason = 'INVARIANT_NEXT_OFFSET_LAST_COMMITTED' }
        }
    }

    $fpV = Test-TelegramCanonicalOffsetStoreBotFingerprintFormat (Get-TelegramCanonicalOffsetStoreProp $Store 'bot_token_fingerprint')
    if (-not $fpV.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$fpV.Reason }
    }

    $uatV = Test-TelegramCanonicalOffsetStoreUpdatedAtFormat (Get-TelegramCanonicalOffsetStoreProp $Store 'updated_at')
    if (-not $uatV.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$uatV.Reason }
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedBotTokenFingerprint)) {
        $expV = Test-TelegramCanonicalOffsetStoreBotFingerprintFormat $ExpectedBotTokenFingerprint
        if (-not $expV.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXPECTED_BOT_FINGERPRINT_FORMAT' }
        }
        $diskFp = [string](Get-TelegramCanonicalOffsetStoreProp $Store 'bot_token_fingerprint')
        if (-not [string]::Equals($diskFp, [string]$ExpectedBotTokenFingerprint, [StringComparison]::Ordinal)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BOT_FINGERPRINT_MISMATCH' }
        }
    }

    return [pscustomobject]@{
        Ok                    = $true
        Reason                = ''
        SchemaVersion         = [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion
        NextOffset            = $next
        LastCommittedUpdateId = $lastValue
        Revision              = [int64]$revV.Value
        BotTokenFingerprint   = [string](Get-TelegramCanonicalOffsetStoreProp $Store 'bot_token_fingerprint')
        UpdatedAt             = [string](Get-TelegramCanonicalOffsetStoreProp $Store 'updated_at')
    }
}

# -----------------------------------------------------------------------------
# Public API 1: READ_ONLY_LOAD
# -----------------------------------------------------------------------------

function Read-TelegramCanonicalOffsetStore {
    <#
      Read existing store only. No auto-init, no mkdir, no lock create, no rewrite.
      Concurrent writers may race; HadRaceWindow=true documents that possibility.
      Missing file => STORE_MISSING (distinct from STORE_CORRUPT).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [string]$OwnedRootGate = ''
    )

    try {
        $ctrl = Resolve-TelegramCanonicalOffsetStoreControlRoot $ControlRoot
        if ([string]::IsNullOrWhiteSpace($ctrl)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_EMPTY' -HadRaceWindow $true)
        }
        $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ctrl
        $storePath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStorePath -ControlRootHint $ctrl)
        $lockPath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStoreLockPath -ControlRootHint $ctrl)

        if (-not [string]::IsNullOrWhiteSpace($OwnedRootGate)) {
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $ctrl)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_OUTSIDE_OWNED_ROOT' -HadRaceWindow $true)
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $storePath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_PATH_OUTSIDE_OWNED_ROOT' -HadRaceWindow $true)
            }
        }

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath

        if (-not (Test-Path -LiteralPath $storePath)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_MISSING' -HadRaceWindow $true)
        }

        $obj = Read-TelegramCanonicalOffsetStoreRawObject -Path $storePath
        $tested = Test-TelegramCanonicalOffsetStore -Store $obj
        if (-not $tested.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$tested.Reason) -HadRaceWindow $true)
        }

        $store = ConvertTo-TelegramCanonicalOffsetStoreHashtable $obj
        return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason '' -Store $store `
                -Revision ([int64]$store.revision) -NextOffset ([int64]$store.next_offset) `
                -LastCommittedUpdateId $store.last_committed_update_id `
                -BotTokenFingerprint ([string]$store.bot_token_fingerprint) `
                -UpdatedAt ([string]$store.updated_at) -HadRaceWindow $true)
    }
    catch {
        $code = [string]$_.Exception.Message
        $allowedThrow = @(
            'CONTROL_ROOT_EMPTY'
            'PATH_REPARSE_BLOCKED'
            'PATH_REPARSE_CHECK_FAILED'
            'PATH_OUTSIDE_REPARSE_STOP_ROOT'
            'STORE_PATH_OUTSIDE_CONTROL_ROOT'
            'LOCK_PATH_OUTSIDE_CONTROL_ROOT'
            'STORE_PATH_NOT_CANONICAL'
            'LOCK_PATH_NOT_CANONICAL'
            'STORE_MISSING'
            'STORE_CORRUPT'
            'JSON_DUPLICATE_KEY'
        )
        if ($allowedThrow -contains $code) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason $code -HadRaceWindow $true)
        }
        return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_CORRUPT' -HadRaceWindow $true)
    }
}

# -----------------------------------------------------------------------------
# Public API 3: LOCKED_COMPARE_AND_SAVE
# -----------------------------------------------------------------------------

function Save-TelegramCanonicalOffsetStoreLocked {
    <#
      Locked compare-and-save. Store MUST already exist (no Initialize / no File.Move create).
      Accepts BotTokenFingerprint only (never persists raw token).
      No-op when ProposedNextOffset equals disk next_offset (Saved=false, no rev bump, no write).
      Does not max-merge stale revisions. Does not mutate GPA/Job/Elevated state.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][int64]$ExpectedRevision,
        [Parameter(Mandatory = $true)][int64]$ExpectedNextOffset,
        [Parameter(Mandatory = $true)][int64]$ProposedNextOffset,
        [AllowNull()][object]$LastCommittedUpdateId = $null,
        [Parameter(Mandatory = $true)][string]$BotTokenFingerprint,
        [string]$OwnedRootGate = '',
        [int]$TimeoutMs = 3000
    )

    $fs = $null
    try {
        if ($ExpectedRevision -lt [int64]0 -or $ExpectedNextOffset -lt [int64]0 -or $ProposedNextOffset -lt [int64]0) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'OFFSET_OR_REVISION_NEGATIVE')
        }

        $fpCheck = Test-TelegramCanonicalOffsetStoreBotFingerprintFormat $BotTokenFingerprint
        if (-not $fpCheck.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$fpCheck.Reason))
        }

        $proposedLast = $null
        if ($null -eq $LastCommittedUpdateId) {
            $proposedLast = $null
        }
        else {
            $pl = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $LastCommittedUpdateId
            if (-not $pl.Ok) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'LAST_COMMITTED_TYPE')
            }
            $proposedLast = [int64]$pl.Value
        }

        if ($ProposedNextOffset -eq [int64]0) {
            if ($null -ne $proposedLast) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INVARIANT_ZERO_OFFSET_REQUIRES_NULL_LAST')
            }
        }
        else {
            if ($null -eq $proposedLast) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INVARIANT_NONZERO_OFFSET_REQUIRES_LAST')
            }
            if ([int64]$proposedLast -eq [int64]::MaxValue) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'LAST_COMMITTED_OVERFLOW')
            }
            if (([int64]$proposedLast + [int64]1) -ne $ProposedNextOffset) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INVARIANT_NEXT_OFFSET_LAST_COMMITTED')
            }
        }

        $ctrl = Resolve-TelegramCanonicalOffsetStoreControlRoot $ControlRoot
        if ([string]::IsNullOrWhiteSpace($ctrl)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_EMPTY')
        }
        $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ctrl
        $storePath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStorePath -ControlRootHint $ctrl)
        $lockPath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStoreLockPath -ControlRootHint $ctrl)
        $tmpPath = $storePath + '.tmp'
        $bakPath = $storePath + '.bak'

        if (-not [string]::IsNullOrWhiteSpace($OwnedRootGate)) {
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $ctrl)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_OUTSIDE_OWNED_ROOT')
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $storePath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_PATH_OUTSIDE_OWNED_ROOT')
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $lockPath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'LOCK_PATH_OUTSIDE_OWNED_ROOT')
            }
        }

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath `
            -TmpPath $tmpPath -BakPath $bakPath

        if (-not (Test-Path -LiteralPath $storePath)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_MISSING')
        }

        $fs = Enter-TelegramCanonicalOffsetStoreLock -LockPath $lockPath -TimeoutMs $TimeoutMs

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath `
            -TmpPath $tmpPath -BakPath $bakPath

        if (-not (Test-Path -LiteralPath $storePath)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_MISSING')
        }

        $obj = Read-TelegramCanonicalOffsetStoreRawObject -Path $storePath
        $tested = Test-TelegramCanonicalOffsetStore -Store $obj -ExpectedBotTokenFingerprint $BotTokenFingerprint
        if (-not $tested.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$tested.Reason))
        }

        $disk = ConvertTo-TelegramCanonicalOffsetStoreHashtable $obj
        $diskRev = [int64]$disk.revision
        $diskNext = [int64]$disk.next_offset

        if ($diskRev -ne $ExpectedRevision) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'REVISION_CONFLICT' `
                    -Revision $diskRev -NextOffset $diskNext -LastCommittedUpdateId $disk.last_committed_update_id `
                    -BotTokenFingerprint ([string]$disk.bot_token_fingerprint) -UpdatedAt ([string]$disk.updated_at) `
                    -Store $disk)
        }
        if ($diskNext -ne $ExpectedNextOffset) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'OFFSET_STALE_EXPECTED' `
                    -Revision $diskRev -NextOffset $diskNext -LastCommittedUpdateId $disk.last_committed_update_id `
                    -BotTokenFingerprint ([string]$disk.bot_token_fingerprint) -UpdatedAt ([string]$disk.updated_at) `
                    -Store $disk)
        }
        if ($ProposedNextOffset -lt $diskNext) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'OFFSET_REGRESSION' `
                    -Revision $diskRev -NextOffset $diskNext -LastCommittedUpdateId $disk.last_committed_update_id `
                    -BotTokenFingerprint ([string]$disk.bot_token_fingerprint) -UpdatedAt ([string]$disk.updated_at) `
                    -Store $disk)
        }

        # No-op: equal offset — no write, no revision bump.
        if ($ProposedNextOffset -eq $diskNext) {
            $diskLast = $disk.last_committed_update_id
            $lastMatch = $false
            if ($null -eq $proposedLast -and $null -eq $diskLast) { $lastMatch = $true }
            elseif ($null -ne $proposedLast -and $null -ne $diskLast -and ([int64]$proposedLast -eq [int64]$diskLast)) {
                $lastMatch = $true
            }
            if (-not $lastMatch) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'NOOP_LAST_COMMITTED_MISMATCH' `
                        -Revision $diskRev -NextOffset $diskNext -LastCommittedUpdateId $diskLast `
                        -BotTokenFingerprint ([string]$disk.bot_token_fingerprint) -UpdatedAt ([string]$disk.updated_at) `
                        -Store $disk)
            }
            return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason 'OFFSET_UNCHANGED' -Saved $false `
                    -Revision $diskRev -NextOffset $diskNext -LastCommittedUpdateId $diskLast `
                    -BotTokenFingerprint ([string]$disk.bot_token_fingerprint) -UpdatedAt ([string]$disk.updated_at) `
                    -Store $disk)
        }

        if ($diskRev -eq [int64]::MaxValue) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'REVISION_OVERFLOW' `
                    -Revision $diskRev -NextOffset $diskNext -Store $disk)
        }

        $newStore = @{
            schema_version           = [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion
            next_offset              = [int64]$ProposedNextOffset
            last_committed_update_id = $proposedLast
            revision                 = [int64]($diskRev + [int64]1)
            bot_token_fingerprint    = [string]$BotTokenFingerprint
            updated_at               = New-TelegramCanonicalOffsetStoreUtcNowString
        }

        $retest = Test-TelegramCanonicalOffsetStore -Store $newStore -ExpectedBotTokenFingerprint $BotTokenFingerprint
        if (-not $retest.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$retest.Reason))
        }

        $json = ConvertTo-TelegramCanonicalOffsetStoreJsonPayload -Store $newStore
        Save-TelegramCanonicalOffsetStoreAtomicReplaceExisting -ControlRoot $ctrl -StorePath $storePath -JsonText $json

        return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason '' -Saved $true -Store $newStore `
                -Revision ([int64]$newStore.revision) -NextOffset ([int64]$newStore.next_offset) `
                -LastCommittedUpdateId $newStore.last_committed_update_id `
                -BotTokenFingerprint ([string]$newStore.bot_token_fingerprint) `
                -UpdatedAt ([string]$newStore.updated_at))
    }
    catch {
        $code = [string]$_.Exception.Message
        $allowedThrow = @(
            'CONTROL_ROOT_EMPTY'
            'PATH_REPARSE_BLOCKED'
            'PATH_REPARSE_CHECK_FAILED'
            'PATH_OUTSIDE_REPARSE_STOP_ROOT'
            'STORE_PATH_OUTSIDE_CONTROL_ROOT'
            'LOCK_PATH_OUTSIDE_CONTROL_ROOT'
            'STORE_PATH_NOT_CANONICAL'
            'LOCK_PATH_NOT_CANONICAL'
            'TMP_PATH_OUTSIDE_CONTROL_ROOT'
            'TMP_PATH_NOT_SIBLING'
            'BAK_PATH_OUTSIDE_CONTROL_ROOT'
            'BAK_PATH_NOT_SIBLING'
            'STORE_MISSING'
            'STORE_CORRUPT'
            'JSON_DUPLICATE_KEY'
            'LOCK_TIMEOUT'
            'LOCK_DIR_MISSING'
            'STORE_WRITE_FAILED'
            'STORE_FLUSH_FAILED'
            'ATOMIC_REPLACE_UNAVAILABLE'
        )
        if ($allowedThrow -contains $code) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason $code)
        }
        return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_SAVE_FAILED')
    }
    finally {
        Exit-TelegramCanonicalOffsetStoreLock $fs
    }
}

# -----------------------------------------------------------------------------
# Public API 4: SNAPSHOT_READ
# -----------------------------------------------------------------------------

function Get-TelegramCanonicalOffsetSnapshotUnderLock {
    <#
      Lock -> reparse re-check -> read -> validate. No save / no init / no mkdir.
      Side effect: OpenOrCreate may create the lock *file* when the parent directory
      already exists. Parent directory missing => LOCK_DIR_MISSING (fail-closed).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [string]$OwnedRootGate = '',
        [int]$TimeoutMs = 3000
    )

    $fs = $null
    try {
        $ctrl = Resolve-TelegramCanonicalOffsetStoreControlRoot $ControlRoot
        if ([string]::IsNullOrWhiteSpace($ctrl)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_EMPTY')
        }
        $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ctrl
        $storePath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStorePath -ControlRootHint $ctrl)
        $lockPath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStoreLockPath -ControlRootHint $ctrl)
        $lockDir = Split-Path -Parent $lockPath

        if (-not [string]::IsNullOrWhiteSpace($OwnedRootGate)) {
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $ctrl)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_OUTSIDE_OWNED_ROOT')
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $storePath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_PATH_OUTSIDE_OWNED_ROOT')
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $lockPath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'LOCK_PATH_OUTSIDE_OWNED_ROOT')
            }
        }

        if (-not (Test-Path -LiteralPath $lockDir -PathType Container)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'LOCK_DIR_MISSING')
        }

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath

        $fs = Enter-TelegramCanonicalOffsetStoreLock -LockPath $lockPath -TimeoutMs $TimeoutMs

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath

        if (-not (Test-Path -LiteralPath $storePath)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_MISSING')
        }

        $obj = Read-TelegramCanonicalOffsetStoreRawObject -Path $storePath
        $tested = Test-TelegramCanonicalOffsetStore -Store $obj
        if (-not $tested.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$tested.Reason))
        }

        $store = ConvertTo-TelegramCanonicalOffsetStoreHashtable $obj
        return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason '' -Store $store `
                -Revision ([int64]$store.revision) -NextOffset ([int64]$store.next_offset) `
                -LastCommittedUpdateId $store.last_committed_update_id `
                -BotTokenFingerprint ([string]$store.bot_token_fingerprint) `
                -UpdatedAt ([string]$store.updated_at))
    }
    catch {
        $code = [string]$_.Exception.Message
        $allowedThrow = @(
            'CONTROL_ROOT_EMPTY'
            'PATH_REPARSE_BLOCKED'
            'PATH_REPARSE_CHECK_FAILED'
            'PATH_OUTSIDE_REPARSE_STOP_ROOT'
            'STORE_PATH_OUTSIDE_CONTROL_ROOT'
            'LOCK_PATH_OUTSIDE_CONTROL_ROOT'
            'STORE_PATH_NOT_CANONICAL'
            'LOCK_PATH_NOT_CANONICAL'
            'STORE_MISSING'
            'STORE_CORRUPT'
            'JSON_DUPLICATE_KEY'
            'LOCK_TIMEOUT'
            'LOCK_DIR_MISSING'
        )
        if ($allowedThrow -contains $code) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason $code)
        }
        return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_CORRUPT')
    }
    finally {
        Exit-TelegramCanonicalOffsetStoreLock $fs
    }
}

# -----------------------------------------------------------------------------
# Public API 5: EXPLICIT_INITIALIZE (create-once; no auto-init from other APIs)
# -----------------------------------------------------------------------------

function Initialize-TelegramCanonicalOffsetStore {
    <#
      Explicit Initialize only. Never called from Read/SaveLocked/Snapshot.
      This phase accepts ProvenanceToken=EXPLICIT_ZERO only (next=0, last=null).
      Idempotency excludes updated_at; revision must remain 0.
      New publish goes only through Save-TelegramCanonicalOffsetStoreAtomicCreateOnce.
      Does not delete existing store / fixed tmp-bak / foreign tmp. No Migration.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ControlRoot,
        [Parameter(Mandatory = $true)][string]$BotTokenFingerprint,
        [Parameter(Mandatory = $true)][int64]$InitialNextOffset,
        [AllowNull()][object]$LastCommittedUpdateId = $null,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ProvenanceToken,
        [string]$OwnedRootGate = '',
        [int]$TimeoutMs = 3000
    )

    $fs = $null
    try {
        if ([string]::IsNullOrWhiteSpace($ProvenanceToken) -or
            (-not [string]::Equals($ProvenanceToken, 'EXPLICIT_ZERO', [StringComparison]::Ordinal))) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INIT_PROVENANCE_INVALID')
        }

        if ($InitialNextOffset -ne [int64]0) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INIT_PROVENANCE_INVALID')
        }
        if ($null -ne $LastCommittedUpdateId) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INVARIANT_ZERO_OFFSET_REQUIRES_NULL_LAST')
        }

        $fpCheck = Test-TelegramCanonicalOffsetStoreBotFingerprintFormat $BotTokenFingerprint
        if (-not $fpCheck.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$fpCheck.Reason))
        }

        $ctrl = Resolve-TelegramCanonicalOffsetStoreControlRoot $ControlRoot
        if ([string]::IsNullOrWhiteSpace($ctrl)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_EMPTY')
        }
        $ctrl = Get-TelegramCanonicalOffsetStoreNormalizedPath $ctrl
        $storePath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStorePath -ControlRootHint $ctrl)
        $lockPath = Get-TelegramCanonicalOffsetStoreNormalizedPath (Get-TelegramCanonicalOffsetStoreLockPath -ControlRootHint $ctrl)

        if (-not [string]::IsNullOrWhiteSpace($OwnedRootGate)) {
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $ctrl)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'CONTROL_ROOT_OUTSIDE_OWNED_ROOT')
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $storePath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_PATH_OUTSIDE_OWNED_ROOT')
            }
            if (-not (Test-TelegramCanonicalOffsetStorePathUnderRoot -Root $OwnedRootGate -Path $lockPath)) {
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'LOCK_PATH_OUTSIDE_OWNED_ROOT')
            }
        }

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath

        $fs = Enter-TelegramCanonicalOffsetStoreLock -LockPath $lockPath -TimeoutMs $TimeoutMs

        Assert-TelegramCanonicalOffsetStorePathsSafe -ControlRoot $ctrl -StorePath $storePath -LockPath $lockPath

        $expectedFp = [string]$BotTokenFingerprint

        if (Test-Path -LiteralPath $storePath) {
            try {
                $existingObj = Read-TelegramCanonicalOffsetStoreRawObject -Path $storePath
                $existingTest = Test-TelegramCanonicalOffsetStore -Store $existingObj
                if (-not $existingTest.Ok) {
                    return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_CORRUPT')
                }
                $disk = ConvertTo-TelegramCanonicalOffsetStoreHashtable $existingObj
                $diskRev = [int64]$disk.revision
                $diskNext = [int64]$disk.next_offset
                $diskLast = $disk.last_committed_update_id
                $diskFp = [string]$disk.bot_token_fingerprint
                $schemaOk = ([int32]$disk.schema_version -eq [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion)
                $idempotent = $schemaOk -and ($diskRev -eq [int64]0) -and ($diskNext -eq [int64]0) `
                    -and ($null -eq $diskLast) `
                    -and [string]::Equals($diskFp, $expectedFp, [StringComparison]::Ordinal)
                if ($idempotent) {
                    return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason 'ALREADY_INITIALIZED' -Saved $false `
                            -Store $disk -Revision $diskRev -NextOffset $diskNext `
                            -LastCommittedUpdateId $diskLast `
                            -BotTokenFingerprint $diskFp -UpdatedAt ([string]$disk.updated_at))
                }
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_EXISTS_CONFLICT' `
                        -Store $disk -Revision $diskRev -NextOffset $diskNext `
                        -LastCommittedUpdateId $diskLast `
                        -BotTokenFingerprint $diskFp -UpdatedAt ([string]$disk.updated_at))
            }
            catch {
                $ecode = [string]$_.Exception.Message
                if ($ecode -eq 'STORE_CORRUPT' -or $ecode -eq 'JSON_DUPLICATE_KEY' -or $ecode -eq 'STORE_MISSING') {
                    return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_CORRUPT')
                }
                throw
            }
        }

        $newStore = @{
            schema_version           = [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion
            next_offset              = [int64]0
            last_committed_update_id = $null
            revision                 = [int64]0
            bot_token_fingerprint    = $expectedFp
            updated_at               = New-TelegramCanonicalOffsetStoreUtcNowString
        }
        $payloadTest = Test-TelegramCanonicalOffsetStore -Store $newStore -ExpectedBotTokenFingerprint $expectedFp
        if (-not $payloadTest.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$payloadTest.Reason))
        }
        $json = ConvertTo-TelegramCanonicalOffsetStoreJsonPayload -Store $newStore

        try {
            # Absorb Published=true so it does not leak into Initialize's success output stream.
            $createOnceParams = @{
                ControlRoot = $ctrl
                StorePath   = $storePath
                LockPath    = $lockPath
                Payload     = $json
            }
            if (-not [string]::IsNullOrWhiteSpace($OwnedRootGate)) {
                $createOnceParams['OwnedRootGate'] = $OwnedRootGate
            }
            $null = Save-TelegramCanonicalOffsetStoreAtomicCreateOnce @createOnceParams
        }
        catch {
            $pubCode = [string]$_.Exception.Message
            if ($pubCode -eq 'INIT_PUBLISH_FAILED') {
                if (Test-Path -LiteralPath $storePath) {
                    try {
                        $raceObj = Read-TelegramCanonicalOffsetStoreRawObject -Path $storePath
                        $raceTest = Test-TelegramCanonicalOffsetStore -Store $raceObj
                        if (-not $raceTest.Ok) {
                            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_CORRUPT')
                        }
                        $raceDisk = ConvertTo-TelegramCanonicalOffsetStoreHashtable $raceObj
                        $raceRev = [int64]$raceDisk.revision
                        $raceNext = [int64]$raceDisk.next_offset
                        $raceLast = $raceDisk.last_committed_update_id
                        $raceFp = [string]$raceDisk.bot_token_fingerprint
                        $raceSchemaOk = ([int32]$raceDisk.schema_version -eq [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion)
                        $raceIdempotent = $raceSchemaOk -and ($raceRev -eq [int64]0) -and ($raceNext -eq [int64]0) `
                            -and ($null -eq $raceLast) `
                            -and [string]::Equals($raceFp, $expectedFp, [StringComparison]::Ordinal)
                        if ($raceIdempotent) {
                            return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason 'ALREADY_INITIALIZED' -Saved $false `
                                    -Store $raceDisk -Revision $raceRev -NextOffset $raceNext `
                                    -LastCommittedUpdateId $raceLast `
                                    -BotTokenFingerprint $raceFp -UpdatedAt ([string]$raceDisk.updated_at))
                        }
                        return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_EXISTS_CONFLICT' `
                                -Store $raceDisk -Revision $raceRev -NextOffset $raceNext `
                                -LastCommittedUpdateId $raceLast `
                                -BotTokenFingerprint $raceFp -UpdatedAt ([string]$raceDisk.updated_at))
                    }
                    catch {
                        return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_CORRUPT')
                    }
                }
                return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INIT_PUBLISH_FAILED')
            }
            throw
        }

        if (-not (Test-Path -LiteralPath $storePath)) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'INIT_PUBLISH_FAILED')
        }
        $publishedObj = Read-TelegramCanonicalOffsetStoreRawObject -Path $storePath
        $publishedTest = Test-TelegramCanonicalOffsetStore -Store $publishedObj -ExpectedBotTokenFingerprint $expectedFp
        if (-not $publishedTest.Ok) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason ([string]$publishedTest.Reason))
        }
        $published = ConvertTo-TelegramCanonicalOffsetStoreHashtable $publishedObj
        $pubRev = [int64]$published.revision
        $pubNext = [int64]$published.next_offset
        $pubLast = $published.last_committed_update_id
        $pubFp = [string]$published.bot_token_fingerprint
        $pubSchemaOk = ([int32]$published.schema_version -eq [int32]$script:TelegramCanonicalOffsetStoreSchemaVersion)
        $pubMatch = $pubSchemaOk -and ($pubRev -eq [int64]0) -and ($pubNext -eq [int64]0) `
            -and ($null -eq $pubLast) `
            -and [string]::Equals($pubFp, $expectedFp, [StringComparison]::Ordinal)
        if (-not $pubMatch) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_EXISTS_CONFLICT' `
                    -Store $published -Revision $pubRev -NextOffset $pubNext `
                    -LastCommittedUpdateId $pubLast `
                    -BotTokenFingerprint $pubFp -UpdatedAt ([string]$published.updated_at))
        }

        return (New-TelegramCanonicalOffsetStoreResult -Ok $true -Reason '' -Saved $true -Store $published `
                -Revision $pubRev -NextOffset $pubNext -LastCommittedUpdateId $pubLast `
                -BotTokenFingerprint $pubFp -UpdatedAt ([string]$published.updated_at))
    }
    catch {
        $code = [string]$_.Exception.Message
        $allowedThrow = @(
            'CONTROL_ROOT_EMPTY'
            'PATH_REPARSE_BLOCKED'
            'PATH_REPARSE_CHECK_FAILED'
            'PATH_OUTSIDE_REPARSE_STOP_ROOT'
            'STORE_PATH_OUTSIDE_CONTROL_ROOT'
            'LOCK_PATH_OUTSIDE_CONTROL_ROOT'
            'STORE_PATH_NOT_CANONICAL'
            'LOCK_PATH_NOT_CANONICAL'
            'TMP_PATH_OUTSIDE_CONTROL_ROOT'
            'INIT_TMP_PATH_EMPTY'
            'INIT_TMP_FIXED_SIBLING_FORBIDDEN'
            'INIT_TMP_PARENT_MISMATCH'
            'INIT_TMP_NAME_INVALID'
            'INIT_TMP_PATH_OUTSIDE_OWNED_ROOT'
            'STORE_MISSING'
            'STORE_CORRUPT'
            'JSON_DUPLICATE_KEY'
            'LOCK_TIMEOUT'
            'LOCK_DIR_MISSING'
            'STORE_WRITE_FAILED'
            'STORE_FLUSH_FAILED'
            'INIT_PUBLISH_FAILED'
            'INIT_PROVENANCE_INVALID'
            'STORE_EXISTS_CONFLICT'
        )
        if ($allowedThrow -contains $code) {
            return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason $code)
        }
        return (New-TelegramCanonicalOffsetStoreResult -Ok $false -Reason 'STORE_SAVE_FAILED')
    }
    finally {
        Exit-TelegramCanonicalOffsetStoreLock $fs
    }
}

function Test-TelegramCanonicalOffsetMigrationProofBundle {
    <#
      Structural-only Migration Proof Bundle V1 checker.
      Does NOT prove authenticity, quiescence durability, Decision durability,
      or permit production migrate/publish. Never returns Approved / PROVEN /
      MIGRATION_ALLOWED. No file I/O, lock, create-once, or Telegram I/O.
      bundle_hash format may be checked; canonical serialization is UNDEFINED
      so cryptographic binding is never claimed. Operator attestation signature
      verification is NOT implemented — OPERATOR_ATTESTED_DRAINED is structure-only.
      Value reads use local Exists/RawValue slots (no shared Get/Has/PropertyNames).
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ControlRoot,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$BotTokenFingerprint,
        [Parameter(Mandatory = $true)][AllowNull()][object]$ProposedNextOffset,
        [AllowNull()][object]$LastCommittedUpdateId = $null,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ProvenanceToken,
        [AllowNull()][object]$ProofBundle = $null
    )

    $unproven = 'UNPROVEN'
    $cryptoUndef = 'CANONICAL_SERIALIZATION_UNDEFINED'
    $fixedStatement = 'NO_UNPROCESSED_CALLBACK_BELOW_PROPOSED_NEXT'
    $absentToken = 'ABSENT'

    $fail = {
        param(
            [string]$Reason,
            [string]$OperatorAttestationStatus = 'UNPROVEN'
        )
        return [pscustomobject]@{
            Ok                         = $false
            Reason                     = $Reason
            StructureValid             = $false
            AuthenticityStatus         = $unproven
            QuiescenceStatus           = $unproven
            DecisionDurabilityStatus   = $unproven
            CryptographicBindingStatus = $cryptoUndef
            OperatorAttestationStatus  = $OperatorAttestationStatus
        }
    }

    $testExactHex64 = {
        param([AllowNull()][object]$Value)
        if ($null -eq $Value) { return $false }
        if ($Value -is [System.Array]) { return $false }
        if ($Value -isnot [string]) { return $false }
        $s = $Value
        if ($s.Length -ne 64) { return $false }
        return [bool]($s -cmatch '^[a-f0-9]{64}$')
    }

    $validateContainer = {
        param(
            [AllowNull()][object]$Obj,
            [Parameter(Mandatory = $true)][string[]]$Allowlist
        )
        if ($null -eq $Obj) { return $false }
        $runtimeType = [object].GetMethod('GetType').Invoke($Obj, $null)
        if ($null -eq $runtimeType) { return $false }
        $isHt = $runtimeType -eq [hashtable]
        $isPsc = $runtimeType -eq [System.Management.Automation.PSCustomObject]
        if (-not ($isHt -or $isPsc)) { return $false }

        $names = New-Object System.Collections.Generic.List[string]
        if ($isHt) {
            foreach ($k in $Obj.Keys) {
                if ($k -isnot [string]) { return $false }
                [void]$names.Add([string]$k)
            }
        }
        else {
            foreach ($p in $Obj.PSObject.Properties) {
                if ($p.MemberType -ne [System.Management.Automation.PSMemberTypes]::NoteProperty) {
                    return $false
                }
                [void]$names.Add([string]$p.Name)
            }
        }

        $seenLower = @{}
        foreach ($n in $names) {
            $lk = $n.ToLowerInvariant()
            if ($seenLower.ContainsKey($lk)) { return $false }
            $seenLower[$lk] = $true
            $allowed = $false
            foreach ($a in $Allowlist) {
                if ([string]::Equals($n, $a, [StringComparison]::Ordinal)) {
                    $allowed = $true
                    break
                }
            }
            if (-not $allowed) { return $false }
        }
        return $true
    }

    $getSlot = {
        param(
            [Parameter(Mandatory = $true)]$Container,
            [Parameter(Mandatory = $true)][string]$ExactName
        )
        if ($Container -is [hashtable]) {
            if (-not $Container.ContainsKey($ExactName)) {
                return [pscustomobject]@{ Exists = $false; RawValue = $null }
            }
            $rv = $Container[$ExactName]
            return [pscustomobject]@{ Exists = $true; RawValue = $rv }
        }
        foreach ($p in $Container.PSObject.Properties) {
            if (-not [string]::Equals([string]$p.Name, $ExactName, [StringComparison]::Ordinal)) {
                continue
            }
            if ($p.MemberType -ne [System.Management.Automation.PSMemberTypes]::NoteProperty) {
                return [pscustomobject]@{ Exists = $false; RawValue = $null }
            }
            $rv = $p.Value
            return [pscustomobject]@{ Exists = $true; RawValue = $rv }
        }
        return [pscustomobject]@{ Exists = $false; RawValue = $null }
    }

    if ([string]::IsNullOrWhiteSpace($ProvenanceToken) -or
        (-not [string]::Equals($ProvenanceToken, 'LEGACY_MIGRATE_V1', [StringComparison]::Ordinal))) {
        return (& $fail -Reason 'MIGRATION_PROVENANCE_INVALID')
    }

    $bundleAllow = @(
        'schema'
        'control_root'
        'bot_token_fingerprint'
        'proposed_next_offset'
        'last_committed_update_id'
        'job_legacy_state_sha256'
        'elevated_legacy_state_sha256'
        'declared_job_offset'
        'declared_elevated_offset'
        'decision_history_proof'
        'quiescence'
        'bundle_hash'
        'attestation'
    )
    $attAllow = @(
        'attestor_id'
        'issued_at_utc'
        'expires_at_utc'
        'scope'
        'statement'
        'statement_hash'
    )
    $scopeAllow = @(
        'control_root'
        'bot_token_fingerprint'
        'machine_id'
    )
    $quiAllow = @(
        'host_process_count'
        'task_state'
        'job_receive_process_count'
        'elevated_receive_process_count'
        'ownership_lease_held'
        'cross_controlroot'
        'observed_at_utc'
    )

    if ($null -eq $ProofBundle) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }
    if (-not (& $validateContainer -Obj $ProofBundle -Allowlist $bundleAllow)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $requiredBundle = @(
        'schema'
        'control_root'
        'bot_token_fingerprint'
        'proposed_next_offset'
        'last_committed_update_id'
        'job_legacy_state_sha256'
        'elevated_legacy_state_sha256'
        'declared_job_offset'
        'declared_elevated_offset'
        'decision_history_proof'
        'quiescence'
        'bundle_hash'
    )
    foreach ($rk in $requiredBundle) {
        $slot = & $getSlot -Container $ProofBundle -ExactName $rk
        if (-not [bool]$slot.Exists) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
    }
    $schemaSlot = & $getSlot -Container $ProofBundle -ExactName 'schema'
    $schemaRaw = $schemaSlot.RawValue
    if ($schemaRaw -is [System.Array] -or $schemaRaw -isnot [string] -or
        (-not [string]::Equals($schemaRaw, 'MIGRATION_PROOF_BUNDLE_V1', [StringComparison]::Ordinal))) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    if ([string]::IsNullOrWhiteSpace($ControlRoot)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    if (-not (& $testExactHex64 -Value $BotTokenFingerprint)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $nextArgCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $ProposedNextOffset
    if (-not $nextArgCheck.Ok) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }
    $proposedNext = [int64]$nextArgCheck.Value

    $proposedLast = $null
    if ($null -ne $LastCommittedUpdateId) {
        $lastArgCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $LastCommittedUpdateId
        if (-not $lastArgCheck.Ok) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        $proposedLast = [int64]$lastArgCheck.Value
    }

    if ($proposedNext -eq [int64]0) {
        if ($null -ne $proposedLast) {
            return (& $fail -Reason 'INVARIANT_ZERO_OFFSET_REQUIRES_NULL_LAST')
        }
    }
    else {
        if ($null -eq $proposedLast) {
            return (& $fail -Reason 'INVARIANT_NONZERO_OFFSET_REQUIRES_LAST')
        }
        if ($proposedLast -eq [int64]::MaxValue) {
            return (& $fail -Reason 'LAST_COMMITTED_OVERFLOW')
        }
        if (($proposedLast + [int64]1) -ne $proposedNext) {
            return (& $fail -Reason 'INVARIANT_NEXT_OFFSET_LAST_COMMITTED')
        }
    }


    $rootSlot = & $getSlot -Container $ProofBundle -ExactName 'control_root'
    $bRoot = $rootSlot.RawValue
    if ($bRoot -is [System.Array] -or $bRoot -isnot [string] -or [string]::IsNullOrWhiteSpace($bRoot) -or
        (-not [string]::Equals($bRoot, $ControlRoot, [StringComparison]::Ordinal))) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $fpSlot = & $getSlot -Container $ProofBundle -ExactName 'bot_token_fingerprint'
    $bFp = $fpSlot.RawValue
    if ($bFp -is [System.Array] -or -not (& $testExactHex64 -Value $bFp) -or
        (-not [string]::Equals($bFp, $BotTokenFingerprint, [StringComparison]::Ordinal))) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $nextSlot = & $getSlot -Container $ProofBundle -ExactName 'proposed_next_offset'
    $bNextRaw = $nextSlot.RawValue
    if ($bNextRaw -is [System.Array]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }
    $bNextCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $bNextRaw
    if (-not $bNextCheck.Ok -or ([int64]$bNextCheck.Value -ne $proposedNext)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $lastSlot = & $getSlot -Container $ProofBundle -ExactName 'last_committed_update_id'
    $bLastRaw = $lastSlot.RawValue
    if ($bLastRaw -is [System.Array]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }
    if ($null -eq $proposedLast) {
        if ($null -ne $bLastRaw) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
    }
    else {
        $bLastCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $bLastRaw
        if (-not $bLastCheck.Ok -or ([int64]$bLastCheck.Value -ne $proposedLast)) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
    }

    $legacyPairs = @(
        @{ ShaKey = 'job_legacy_state_sha256'; DeclKey = 'declared_job_offset' }
        @{ ShaKey = 'elevated_legacy_state_sha256'; DeclKey = 'declared_elevated_offset' }
    )
    foreach ($pair in $legacyPairs) {
        $shaSlot = & $getSlot -Container $ProofBundle -ExactName $pair.ShaKey
        $declSlot = & $getSlot -Container $ProofBundle -ExactName $pair.DeclKey
        $shaRaw = $shaSlot.RawValue
        $declRaw = $declSlot.RawValue
        if ($shaRaw -is [System.Array] -or $declRaw -is [System.Array]) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        if ($shaRaw -isnot [string]) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        $shaIsAbsent = [string]::Equals($shaRaw, $absentToken, [StringComparison]::Ordinal)
        $shaIsHash = (& $testExactHex64 -Value $shaRaw)
        if (-not ($shaIsAbsent -or $shaIsHash)) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        if ($shaIsAbsent) {
            if ($declRaw -isnot [string] -or
                (-not [string]::Equals($declRaw, $absentToken, [StringComparison]::Ordinal))) {
                return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
            }
        }
        else {
            if ($null -eq $declRaw -or ($declRaw -is [string])) {
                return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
            }
            $dCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $declRaw
            if (-not $dCheck.Ok) {
                return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
            }
        }
    }

    $histSlot = & $getSlot -Container $ProofBundle -ExactName 'decision_history_proof'
    $histRaw = $histSlot.RawValue
    if ($histRaw -is [System.Array] -or $histRaw -isnot [string]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }
    $histNone = [string]::Equals($histRaw, 'NONE', [StringComparison]::Ordinal)
    $histDrained = [string]::Equals($histRaw, 'OPERATOR_ATTESTED_DRAINED', [StringComparison]::Ordinal)
    if (-not ($histNone -or $histDrained)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }
    if ($histNone -and ($proposedNext -ne [int64]0)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $bhSlot = & $getSlot -Container $ProofBundle -ExactName 'bundle_hash'
    $bhRaw = $bhSlot.RawValue
    if (-not (& $testExactHex64 -Value $bhRaw)) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
    }

    $attestationStatus = 'NOT_APPLICABLE'
    $attSlot = & $getSlot -Container $ProofBundle -ExactName 'attestation'
    if ($histNone) {
        if ([bool]$attSlot.Exists -and ($null -ne $attSlot.RawValue)) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
    }
    else {
        if (-not [bool]$attSlot.Exists) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        $att = $attSlot.RawValue
        if ($att -is [System.Array] -or
            (-not (& $validateContainer -Obj $att -Allowlist $attAllow))) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        foreach ($ak in $attAllow) {
            $aSlot = & $getSlot -Container $att -ExactName $ak
            if (-not [bool]$aSlot.Exists) {
                return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
            }
        }

        $attestorSlot = & $getSlot -Container $att -ExactName 'attestor_id'
        $attestor = $attestorSlot.RawValue
        if ($attestor -is [System.Array] -or $attestor -isnot [string] -or
            [string]::IsNullOrWhiteSpace($attestor)) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }

        $issuedSlot = & $getSlot -Container $att -ExactName 'issued_at_utc'
        $expiresSlot = & $getSlot -Container $att -ExactName 'expires_at_utc'
        $issuedRaw = $issuedSlot.RawValue
        $expiresRaw = $expiresSlot.RawValue
        if ($issuedRaw -is [System.Array] -or $expiresRaw -is [System.Array]) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        $issuedFmt = Test-TelegramCanonicalOffsetStoreUpdatedAtFormat $issuedRaw
        $expiresFmt = Test-TelegramCanonicalOffsetStoreUpdatedAtFormat $expiresRaw
        if (-not $issuedFmt.Ok -or -not $expiresFmt.Ok) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }

        $styles = [System.Globalization.DateTimeStyles]::RoundtripKind
        $culture = [System.Globalization.CultureInfo]::InvariantCulture
        $issuedDto = [DateTimeOffset]::MinValue
        $expiresDto = [DateTimeOffset]::MinValue
        $issuedOk = $false
        $expiresOk = $false
        foreach ($fmt in $script:TelegramCanonicalOffsetStoreUpdatedAtExactFormats) {
            if (-not $issuedOk) {
                $tmpI = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParseExact([string]$issuedRaw, $fmt, $culture, $styles, [ref]$tmpI)) {
                    $issuedDto = $tmpI
                    $issuedOk = $true
                }
            }
            if (-not $expiresOk) {
                $tmpE = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParseExact([string]$expiresRaw, $fmt, $culture, $styles, [ref]$tmpE)) {
                    $expiresDto = $tmpE
                    $expiresOk = $true
                }
            }
        }
        if (-not $issuedOk -or -not $expiresOk) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        if ($issuedDto -ge $expiresDto) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        if ($expiresDto -le [DateTimeOffset]::UtcNow) {
            return (& $fail -Reason 'MIGRATION_QUIESCENCE_UNPROVEN' -OperatorAttestationStatus 'STRUCTURE_EXPIRED_UNVERIFIED')
        }

        $scopeSlot = & $getSlot -Container $att -ExactName 'scope'
        $scope = $scopeSlot.RawValue
        if ($scope -is [System.Array] -or
            (-not (& $validateContainer -Obj $scope -Allowlist $scopeAllow))) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        foreach ($sk in $scopeAllow) {
            $sSlot = & $getSlot -Container $scope -ExactName $sk
            if (-not [bool]$sSlot.Exists) {
                return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
            }
        }

        $sRootSlot = & $getSlot -Container $scope -ExactName 'control_root'
        $sFpSlot = & $getSlot -Container $scope -ExactName 'bot_token_fingerprint'
        $sMachineSlot = & $getSlot -Container $scope -ExactName 'machine_id'
        $sRoot = $sRootSlot.RawValue
        $sFp = $sFpSlot.RawValue
        $sMachine = $sMachineSlot.RawValue
        if ($sRoot -is [System.Array] -or $sRoot -isnot [string] -or
            (-not [string]::Equals($sRoot, $ControlRoot, [StringComparison]::Ordinal))) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        if ($sFp -is [System.Array] -or $sFp -isnot [string] -or
            (-not (& $testExactHex64 -Value $sFp)) -or
            (-not [string]::Equals($sFp, $BotTokenFingerprint, [StringComparison]::Ordinal))) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        if ($sMachine -is [System.Array] -or $sMachine -isnot [string] -or
            [string]::IsNullOrWhiteSpace($sMachine)) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }

        $stmtSlot = & $getSlot -Container $att -ExactName 'statement'
        $stmt = $stmtSlot.RawValue
        if ($stmt -is [System.Array] -or $stmt -isnot [string] -or
            (-not [string]::Equals($stmt, $fixedStatement, [StringComparison]::Ordinal))) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }
        $stmtHashSlot = & $getSlot -Container $att -ExactName 'statement_hash'
        $stmtHash = $stmtHashSlot.RawValue
        if (-not (& $testExactHex64 -Value $stmtHash)) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT')
        }

        $attestationStatus = 'STRUCTURE_ONLY_UNVERIFIED'
    }

    $quiSlot = & $getSlot -Container $ProofBundle -ExactName 'quiescence'
    $qui = $quiSlot.RawValue
    if ($qui -is [System.Array] -or
        (-not (& $validateContainer -Obj $qui -Allowlist $quiAllow))) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    foreach ($qk in $quiAllow) {
        $qSlot = & $getSlot -Container $qui -ExactName $qk
        if (-not [bool]$qSlot.Exists) {
            return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
        }
    }

    $hostSlot = & $getSlot -Container $qui -ExactName 'host_process_count'
    $jobSlot = & $getSlot -Container $qui -ExactName 'job_receive_process_count'
    $elevSlot = & $getSlot -Container $qui -ExactName 'elevated_receive_process_count'
    if ($hostSlot.RawValue -is [System.Array] -or $jobSlot.RawValue -is [System.Array] -or
        $elevSlot.RawValue -is [System.Array]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    $hostCountCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $hostSlot.RawValue
    $jobCountCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $jobSlot.RawValue
    $elevCountCheck = Test-TelegramCanonicalOffsetStoreIsNonNegativeInt64 $elevSlot.RawValue
    if (-not $hostCountCheck.Ok -or -not $jobCountCheck.Ok -or -not $elevCountCheck.Ok) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    if (([int64]$hostCountCheck.Value -ne [int64]0) -or
        ([int64]$jobCountCheck.Value -ne [int64]0) -or
        ([int64]$elevCountCheck.Value -ne [int64]0)) {
        return (& $fail -Reason 'MIGRATION_QUIESCENCE_UNPROVEN' -OperatorAttestationStatus $attestationStatus)
    }

    $taskSlot = & $getSlot -Container $qui -ExactName 'task_state'
    $taskState = $taskSlot.RawValue
    if ($taskState -is [System.Array] -or $taskState -isnot [string]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    if (-not [string]::Equals($taskState, 'Disabled', [StringComparison]::Ordinal)) {
        return (& $fail -Reason 'MIGRATION_QUIESCENCE_UNPROVEN' -OperatorAttestationStatus $attestationStatus)
    }

    $leaseSlot = & $getSlot -Container $qui -ExactName 'ownership_lease_held'
    $leaseHeld = $leaseSlot.RawValue
    if ($leaseHeld -is [System.Array] -or $leaseHeld -isnot [bool]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    if ([bool]$leaseHeld -ne $false) {
        return (& $fail -Reason 'MIGRATION_QUIESCENCE_UNPROVEN' -OperatorAttestationStatus $attestationStatus)
    }

    $obsSlot = & $getSlot -Container $qui -ExactName 'observed_at_utc'
    $obsAt = $obsSlot.RawValue
    if ($obsAt -is [System.Array]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    $obsFmt = Test-TelegramCanonicalOffsetStoreUpdatedAtFormat $obsAt
    if (-not $obsFmt.Ok) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }

    $crossSlot = & $getSlot -Container $qui -ExactName 'cross_controlroot'
    $cross = $crossSlot.RawValue
    if ($cross -is [System.Array] -or $cross -isnot [string]) {
        return (& $fail -Reason 'MIGRATION_PROOF_INSUFFICIENT' -OperatorAttestationStatus $attestationStatus)
    }
    if ([string]::Equals($cross, 'UNKNOWN', [StringComparison]::Ordinal)) {
        return (& $fail -Reason 'MIGRATION_CROSS_CONTROLROOT_UNKNOWN' -OperatorAttestationStatus $attestationStatus)
    }
    if (-not [string]::Equals($cross, 'OPERATOR_ATTESTED_EXCLUDED', [StringComparison]::Ordinal)) {
        return (& $fail -Reason 'MIGRATION_QUIESCENCE_UNPROVEN' -OperatorAttestationStatus $attestationStatus)
    }

    return [pscustomobject]@{
        Ok                         = $true
        Reason                     = ''
        StructureValid             = $true
        AuthenticityStatus         = $unproven
        QuiescenceStatus           = $unproven
        DecisionDurabilityStatus   = $unproven
        CryptographicBindingStatus = $cryptoUndef
        OperatorAttestationStatus  = $attestationStatus
    }
}
