$case = [string]$env:OP045_CASE
$witness = $args[0]
$argsFile = $args[1]
$resultFile = $args[2]
[System.IO.File]::WriteAllText($witness, [System.Environment]::CommandLine)
function Write-Obj($Path, $Obj) {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 6 -Compress), $utf8)
}
if ($case -eq 'missing') { exit 0 }
if ($case -eq 'badjson') {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($resultFile, 'NOT-JSON', $utf8)
    exit 0
}
if ($case -eq 'undeclared') { Write-Obj $resultFile @{ status = 'ok'; fields = @{ extra = 'x' } }; exit 0 }
if ($case -eq 'wrongtype') { Write-Obj $resultFile @{ status = 'ok'; fields = @{ note = 1 } }; exit 0 }
if ($case -eq 'longmsg') { Write-Obj $resultFile @{ status = 'ok'; message = ('m' * 501); fields = @{ note = 'seen' } }; exit 0 }
if ($case -eq 'big') {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($resultFile, ('x' * 17000), $utf8)
    exit 0
}
if ($case -eq 'sleep') { Start-Sleep -Seconds 30; exit 0 }
if ($case -eq 'tree-sleep' -or $case -eq 'tree-grace') {
    $sleeper = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $child = Start-Process -FilePath $sleeper -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 180') -WindowStyle Hidden -PassThru
    $pidPath = [string]$env:OP066_CHILD_PID
    if (-not [string]::IsNullOrWhiteSpace($pidPath)) {
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($pidPath, [string]$child.Id, $utf8)
    }
    if ($case -eq 'tree-grace') { Write-Obj $resultFile @{ status = 'ok'; message = 'done'; fields = @{ note = 'seen' } } }
    Start-Sleep -Seconds 180
    exit 0
}
if ($case -eq 'failed') { Write-Obj $resultFile @{ status = 'failed'; message = 'fixture failed'; fields = @{} }; exit 0 }
Write-Obj $resultFile @{ status = 'ok'; message = 'done'; fields = @{ note = 'seen' } }
exit 0