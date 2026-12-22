# DISPATCH-042 per-PC switch window. One state sentence and a handover.
[CmdletBinding()]
param([switch]$SelfTest)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PipelineSwitchCommon.ps1')
$script:PipelineSwitchWindowHome = $PSScriptRoot
$script:FaceDetailsOpen = $false

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:FaceClientWidth = 430
$script:FacePad = 12
$script:FaceInnerWidth = 406
$script:FaceInk = [System.Drawing.Color]::FromArgb(32, 36, 40)
$script:FaceMuted = [System.Drawing.Color]::FromArgb(110, 116, 128)
$script:FaceLine = [System.Drawing.Color]::FromArgb(210, 214, 220)
$script:FaceFont = New-Object System.Drawing.Font('Segoe UI', 9)
$script:FaceHeaderFont = New-Object System.Drawing.Font('Segoe UI', 14)
$script:FaceNameFont = New-Object System.Drawing.Font('Segoe UI', 10)

function Write-SwitchLog([string]$Line) {
    if ($null -eq $script:SwitchLog) { return }
    [void]$script:SwitchLog.AppendText(($Line + [Environment]::NewLine))
}

function Show-SwitchConfirm([string]$Title, [string]$Body) {
    $r = [System.Windows.Forms.MessageBox]::Show($Body, $Title, [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Show-SwitchOverrideDialog {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Shutdown flag is set'
    $form.Width = 480; $form.Height = 220; $form.StartPosition = 'CenterParent'
    $form.BackColor = [System.Drawing.Color]::White
    $form.Font = $script:FaceFont
    $label = New-Object System.Windows.Forms.Label
    $label.Text = 'Guarded start returned NOOP_SHUTDOWN_SET. Check the box to start anyway.'
    $label.SetBounds(12, 12, 440, 48)
    $label.BackColor = [System.Drawing.Color]::White
    $label.ForeColor = $script:FaceInk
    $box = New-Object System.Windows.Forms.CheckBox
    $box.Text = 'I understand the shutdown flag is set. Start anyway.'
    $box.SetBounds(12, 70, 440, 28)
    $box.BackColor = [System.Drawing.Color]::White
    $box.ForeColor = $script:FaceInk
    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Start'; $ok.SetBounds(260, 130, 90, 28); $ok.DialogResult = 'OK'; $ok.Enabled = $false
    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Decline'; $cancel.SetBounds(360, 130, 80, 28); $cancel.DialogResult = 'Cancel'
    Set-SwitchFlatButton $ok
    Set-SwitchFlatButton $cancel
    $box.Add_CheckedChanged({ $ok.Enabled = $box.Checked })
    $form.Controls.AddRange(@($label, $box, $ok, $cancel)); $form.AcceptButton = $ok; $form.CancelButton = $cancel
    return ($form.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK)
}

function Get-PipelineSwitchProjectName([string]$Repo) {
    if ([string]::IsNullOrWhiteSpace($Repo)) { return '' }
    $parts = @($Repo -split '/')
    return [string]$parts[-1]
}

function Convert-PipelineSwitchReasonSentence([string]$Reason) {
    switch ($Reason) {
        'CLONE_MISSING' { return 'The clone path does not exist' }
        'WRONG_BRANCH' { return 'The branch is not main' }
        'TREE_DIRTY' { return 'The work tree has uncommitted changes' }
        'BINDING_MISSING' { return 'The repo binding file is missing' }
        'BINDING_REPO_MISMATCH' { return 'The binding repo does not match the registry' }
        'BINDING_UNREADABLE' { return 'The binding file cannot be read' }
        'BINDING_REPO_EMPTY' { return 'The binding repo is empty' }
        'MECHANISM_MISSING' { return 'The start mechanism files are missing' }
        'INSTALL_RECORD_UNREADABLE' { return 'The installation record commit cannot be read' }
        'WORKSPACE_NOT_TRUSTED' { return 'This folder is not trusted by Cursor' }
        'NO_IDENTITY' { return 'This installation has no name' }
        'AGENT_UNREACHABLE' { return 'The Cursor agent cannot be found' }
        'SWITCH_BLOCKED_SEAT_HELD' { return 'The other PC is in use' }
        'SWITCH_SEAT_UNREADABLE' { return 'The seat cannot be read' }
        'SWITCH_ABORTED_STOP' { return 'Stop did not finish' }
        'SWITCH_ABORTED_WATCHDOG' { return 'The watchdog could not be retargeted. No dispatcher is running now' }
        'SWITCH_VERIFY_FAILED' { return 'The switch could not be verified. The previous installation can be started from its row' }
        'ALREADY_LIVE' { return 'This installation is already active' }
        'SWITCH_SAME_REPO' { return 'Two rows are registered for the same repo' }
        'NOOP_SHUTDOWN_SET' { return 'The shutdown flag is set' }
        'TARGET_NOT_REGISTERED' { return 'That installation is not registered' }
        'REGISTRY_UNREADABLE' { return 'The registry cannot be read' }
        default {
            if ([string]::IsNullOrWhiteSpace($Reason) -or $Reason -eq 'READY' -or $Reason -eq 'SWITCH_OK') { return '' }
            return $Reason
        }
    }
}

function Get-PipelineSwitchHeaderSentence($State) {
    if ($null -eq $State -or $State.State -eq 'STOPPED') { return 'Stopped' }
    if ($State.State -eq 'ACTIVE') { return 'This PC is active' }
    if ($State.State -eq 'ATTENTION') { return 'The facts disagree' }
    if ($State.SeatEnabled -and $null -ne $State.Holder -and -not $State.HolderIsSelf) {
        return 'Waiting (the other PC is active)'
    }
    return 'Waiting'
}

function Get-PipelineSwitchHeaderColor($State) {
    if ($null -ne $State -and $State.State -eq 'ACTIVE') { return [System.Drawing.Color]::SeaGreen }
    if ($null -ne $State -and $State.State -eq 'ATTENTION') { return [System.Drawing.Color]::Firebrick }
    return [System.Drawing.Color]::Gray
}

function Get-SwitchTextHeight([string]$Text, $Font, [int]$Width) {
    if ([string]::IsNullOrEmpty($Text) -or $Width -le 0) { return 0 }
    $flags = [System.Windows.Forms.TextFormatFlags]::WordBreak -bor [System.Windows.Forms.TextFormatFlags]::TextBoxControl
    $proposed = New-Object System.Drawing.Size($Width, 4000)
    $size = [System.Windows.Forms.TextRenderer]::MeasureText($Text, $Font, $proposed, $flags)
    $height = [int]$size.Height + 2
    if ($height -lt ($Font.Height + 2)) { $height = $Font.Height + 2 }
    return $height
}

function Set-SwitchFlatButton($Button) {
    $Button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $Button.FlatAppearance.BorderSize = 1
    $Button.FlatAppearance.BorderColor = $script:FaceLine
    $Button.BackColor = [System.Drawing.Color]::White
    $Button.ForeColor = $script:FaceInk
    $Button.Font = $script:FaceFont
    $Button.UseVisualStyleBackColor = $false
}

function Set-PipelineSwitchDetailList {
    param($Entries, $States, $Ready)
    $list = $script:DetailList
    while ($list.Controls.Count -gt 0) { $list.Controls[0].Dispose() }
    $innerW = [int]$script:FaceInnerWidth
    $list.Width = $innerW
    $keyW = 118
    $valW = $innerW - $keyW
    $y = 0
    $font = $script:FaceFont
    foreach ($row in @($Entries)) {
        $clone = Get-PipelineSwitchEntryClone $row
        $key = (Get-PipelineSwitchNormalizedPath $clone).ToLowerInvariant()
        $readyText = 'READY'
        if ($Ready.ContainsKey($key) -and [string]$Ready[$key] -ne 'READY') { $readyText = [string]$Ready[$key] }
        $holder = 'vacant'
        if ($States.ContainsKey($key) -and $null -ne $States[$key].Holder) { $holder = [string]$States[$key].Holder }
        $pairs = @(
            , @('Project', [string](Get-PipelineSwitchEntryRepo $row))
            , @('Installation', [string](Get-PipelineSwitchEntryId $row))
            , @('Clone', [string]$clone)
            , @("Product's Hash", [string](Get-PipelineSwitchCanonicalRef -ClonePath $clone))
            , @('Seat', ("holder={0}" -f $holder))
            , @('Readiness', [string]$readyText)
        )
        foreach ($pair in $pairs) {
            $name = [string]$pair[0]
            $value = [string]$pair[1]
            $valH = Get-SwitchTextHeight $value $font $valW
            if ($valH -lt 18) { $valH = 18 }
            $k = New-Object System.Windows.Forms.Label
            $k.Text = $name
            $k.Font = $font
            $k.ForeColor = $script:FaceMuted
            $k.BackColor = [System.Drawing.Color]::White
            $k.AutoSize = $false
            $k.AutoEllipsis = $false
            $k.SetBounds(0, $y, $keyW, $valH)
            $v = New-Object System.Windows.Forms.Label
            $v.Text = $value
            $v.Font = $font
            $v.ForeColor = $script:FaceInk
            $v.BackColor = [System.Drawing.Color]::White
            $v.AutoSize = $false
            $v.AutoEllipsis = $false
            $v.SetBounds($keyW, $y, $valW, $valH)
            [void]$list.Controls.Add($k)
            [void]$list.Controls.Add($v)
            $y += $valH + 2
        }
        $y += 6
    }
    $wsPairs = @(, @('Workspaces', 'none'))
    try {
        $ws = Read-PipelineSwitchWorkspaces -SwitchHome $script:PipelineSwitchWindowHome
        if (-not $ws.Ok) { $wsPairs = @(, @('Workspaces', 'invalid')) }
        elseif ($ws.Absent -or @($ws.Entries).Count -eq 0) { $wsPairs = @(, @('Workspaces', 'none')) }
        else {
            $built = New-Object System.Collections.Generic.List[object]
            [void]$built.Add(@('Workspaces', [string]@($ws.Entries).Count))
            foreach ($entry in @($ws.Entries)) { [void]$built.Add(@([string]$entry.Name, [string]$entry.Root)) }
            $wsPairs = $built.ToArray()
        }
    }
    catch { $wsPairs = @(, @('Workspaces', 'invalid')) }
    foreach ($pair in @($wsPairs)) {
        $name = [string]$pair[0]
        $value = [string]$pair[1]
        $valH = Get-SwitchTextHeight $value $font $valW
        if ($valH -lt 18) { $valH = 18 }
        $k = New-Object System.Windows.Forms.Label
        $k.Text = $name
        $k.Font = $font
        $k.ForeColor = $script:FaceMuted
        $k.BackColor = [System.Drawing.Color]::White
        $k.AutoSize = $false
        $k.AutoEllipsis = $false
        $k.SetBounds(0, $y, $keyW, $valH)
        $v = New-Object System.Windows.Forms.Label
        $v.Text = $value
        $v.Font = $font
        $v.ForeColor = $script:FaceInk
        $v.BackColor = [System.Drawing.Color]::White
        $v.AutoSize = $false
        $v.AutoEllipsis = $false
        $v.SetBounds($keyW, $y, $valW, $valH)
        [void]$list.Controls.Add($k)
        [void]$list.Controls.Add($v)
        $y += $valH + 2
    }
    if ($y -lt 4) { $y = 4 }
    $list.Height = $y
}

function Get-FaceButtonTexts($Control) {
    $texts = New-Object System.Collections.Generic.List[string]
    foreach ($child in @($Control.Controls)) {
        if ($child -is [System.Windows.Forms.Button]) { [void]$texts.Add([string]$child.Text) }
        foreach ($nested in @(Get-FaceButtonTexts $child)) { [void]$texts.Add([string]$nested) }
    }
    return @($texts)
}

function Select-PipelineSwitchServingRow($Entries, $States) {
    $attention = $null; $active = $null; $standby = $null
    foreach ($row in @($Entries)) {
        $key = (Get-PipelineSwitchNormalizedPath (Get-PipelineSwitchEntryClone $row)).ToLowerInvariant()
        if (-not $States.ContainsKey($key)) { continue }
        $state = [string]$States[$key].State
        if ($state -eq 'ATTENTION' -and $null -eq $attention) { $attention = $row }
        elseif ($state -eq 'ACTIVE' -and $null -eq $active) { $active = $row }
        elseif ($state -eq 'STANDBY' -and $null -eq $standby) { $standby = $row }
    }
    if ($null -ne $attention) { return $attention }
    if ($null -ne $active) { return $active }
    if ($null -ne $standby) { return $standby }
    $list = @($Entries)
    if ($list.Count -ge 1) { return $list[0] }
    return $null
}

function Update-PipelineSwitchFace {
    param($Entries, $States, $Ready)
    $script:FaceEntries = @($Entries)
    $script:FaceStates = $States
    $script:ServingRow = Select-PipelineSwitchServingRow -Entries $script:FaceEntries -States $States
    $servingState = $null
    $readyReason = ''
    if ($null -ne $script:ServingRow) {
        $key = (Get-PipelineSwitchNormalizedPath (Get-PipelineSwitchEntryClone $script:ServingRow)).ToLowerInvariant()
        if ($States.ContainsKey($key)) { $servingState = $States[$key] }
        if ($Ready.ContainsKey($key)) { $readyReason = [string]$Ready[$key] }
        $script:ProjectName.Text = Get-PipelineSwitchProjectName (Get-PipelineSwitchEntryRepo $script:ServingRow)
    }
    else { $script:ProjectName.Text = '' }
    $script:Circle.Tag = Get-PipelineSwitchHeaderColor $servingState
    $script:Circle.Invalidate()
    $script:HeaderSentence.Text = Get-PipelineSwitchHeaderSentence $servingState
    if ($null -ne $servingState -and $servingState.State -eq 'ATTENTION') { $script:HeaderDetail.Text = [string]$servingState.Detail }
    else { $script:HeaderDetail.Text = '' }
    $blocker = ''
    if (-not [string]::IsNullOrWhiteSpace($readyReason) -and $readyReason -ne 'READY') { $blocker = Convert-PipelineSwitchReasonSentence $readyReason }
    $script:HeaderBlocker.Text = $blocker
    $hasServing = $null -ne $script:ServingRow
    $script:BtnHandover.Enabled = ($hasServing -and $null -ne $servingState -and $servingState.State -eq 'ACTIVE')
    $script:BtnStart.Enabled = $hasServing
    $script:BtnStop.Enabled = $hasServing
    $existing = @($script:FaceForm.Controls) | Where-Object { $_.Name -eq 'ProjectSwitch' }
    if (@($script:FaceEntries).Count -ge 2) {
        if (@($existing).Count -eq 0) { [void]$script:FaceForm.Controls.Add($script:ProjectSwitch) }
        $script:ProjectList.Items.Clear()
        $script:ProjectRows = New-Object System.Collections.Generic.List[object]
        foreach ($row in @($script:FaceEntries)) {
            $key = (Get-PipelineSwitchNormalizedPath (Get-PipelineSwitchEntryClone $row)).ToLowerInvariant()
            $mark = ''
            if ($States.ContainsKey($key) -and $States[$key].State -eq 'ACTIVE') { $mark = '* ' }
            [void]$script:ProjectList.Items.Add($mark + (Get-PipelineSwitchProjectName (Get-PipelineSwitchEntryRepo $row)))
            [void]$script:ProjectRows.Add($row)
        }
    }
    elseif (@($existing).Count -gt 0) {
        $script:FaceForm.Controls.Remove($script:ProjectSwitch)
    }
    Set-PipelineSwitchDetailList -Entries $script:FaceEntries -States $States -Ready $Ready
    Update-PipelineSwitchFaceBounds
}

function Invoke-GuardedOnRow($Row, [string]$Action, [switch]$Override, [string]$Handover) {
    $clone = Get-PipelineSwitchEntryClone $Row
    $result = Invoke-PipelineSwitchGuarded -ClonePath $clone -Action $Action -OverrideShutdown:$Override -HandoverTo $Handover
    Write-SwitchLog $result.Text
    if ($Action -eq 'start' -and $result.ShutdownSet -and -not $Override) {
        if (Show-SwitchOverrideDialog) {
            $again = Invoke-PipelineSwitchGuarded -ClonePath $clone -Action start -OverrideShutdown
            Write-SwitchLog $again.Text
        }
        else {
            Write-SwitchLog 'NOOP_SHUTDOWN_SET declined'
            $script:HeaderBlocker.Text = (Convert-PipelineSwitchReasonSentence 'NOOP_SHUTDOWN_SET')
        }
    }
    return $result
}

function Update-PipelineSwitchFaceBounds {
    $form = $script:FaceForm
    $pad = [int]$script:FacePad
    $clientW = [int]$script:FaceClientWidth
    $innerW = $clientW - (2 * $pad)
    if (-not $form.IsHandleCreated) { [void]$form.Handle }
    $y = $pad
    $sentenceX = $pad + 14 + 8
    $sentenceW = $clientW - $sentenceX - $pad
    $sentenceH = Get-SwitchTextHeight $script:HeaderSentence.Text $script:HeaderSentence.Font $sentenceW
    if ($sentenceH -lt 22) { $sentenceH = 22 }
    $script:HeaderSentence.SetBounds($sentenceX, $y, $sentenceW, $sentenceH)
    $dotTop = $y + [Math]::Max(0, [int](($sentenceH - 14) / 2))
    $script:Circle.SetBounds($pad, $dotTop, 14, 14)
    $y = [Math]::Max($script:Circle.Bottom, $script:HeaderSentence.Bottom) + 4
    foreach ($label in @($script:HeaderDetail, $script:HeaderBlocker)) {
        $h = Get-SwitchTextHeight $label.Text $label.Font $innerW
        $label.SetBounds($pad, $y, $innerW, $h)
        if ($h -gt 0) { $y = $label.Bottom + 2 }
    }
    $nameH = 0
    if (-not [string]::IsNullOrWhiteSpace($script:ProjectName.Text)) {
        $nameH = Get-SwitchTextHeight $script:ProjectName.Text $script:ProjectName.Font $innerW
        if ($nameH -lt 16) { $nameH = 16 }
    }
    $script:ProjectName.SetBounds($pad, $y, $innerW, $nameH)
    if ($nameH -gt 0) { $y = $script:ProjectName.Bottom + 10 } else { $y += 8 }
    $btnH = 28
    $gap = 8
    $btnW = [int][Math]::Floor(($innerW - (3 * $gap)) / 4)
    $x = $pad
    foreach ($button in @($script:BtnHandover, $script:BtnStart, $script:BtnStop, $script:BtnRefresh)) {
        $button.SetBounds($x, $y, $btnW, $btnH)
        $x += $btnW + $gap
    }
    $y = $script:BtnRefresh.Bottom + 8
    $switchOn = $form.Controls.Contains($script:ProjectSwitch)
    if ($switchOn) {
        $script:ProjectSwitch.SetBounds($pad, $y, $innerW, 96)
        $script:ProjectSwitchLabel.SetBounds(0, 0, $innerW, 20)
        $script:ProjectList.SetBounds(0, 22, ($innerW - 96), 68)
        $script:BtnSwitch.SetBounds(($innerW - 88), 22, 88, 28)
        $y = $script:ProjectSwitch.Bottom + 8
    }
    $script:BtnDetails.SetBounds($pad, $y, 112, 22)
    $y = $script:BtnDetails.Bottom + 8
    $listH = [int]$script:DetailList.Height
    if ($listH -lt 4) { $listH = 4 }
    $logH = 56
    $script:DetailList.SetBounds(0, 0, $innerW, $listH)
    $script:SwitchLog.SetBounds(0, ($listH + 6), $innerW, $logH)
    $detailsH = $listH + 6 + $logH
    $script:Details.SetBounds($pad, $y, $innerW, $detailsH)
    if ($null -eq $script:FaceDetailsOpen) { $script:FaceDetailsOpen = $false }
    $smallH = $script:BtnDetails.Bottom + $pad
    $fullH = $script:Details.Bottom + $pad
    $chromeW = $form.Width - $form.ClientSize.Width
    $chromeH = $form.Height - $form.ClientSize.Height
    if ($chromeW -lt 0) { $chromeW = 0 }
    if ($chromeH -lt 0) { $chromeH = 0 }
    $targetH = $(if ($script:FaceDetailsOpen) { $fullH } else { $smallH })
    $form.ClientSize = New-Object System.Drawing.Size($clientW, $targetH)
    $form.MinimumSize = New-Object System.Drawing.Size(($clientW + $chromeW), ($smallH + $chromeH))
    $script:FaceSmallHeight = $smallH
    $script:FaceFullHeight = $fullH
}

function Switch-PipelineSwitchDetails {
    if ($null -eq $script:FaceDetailsOpen) { $script:FaceDetailsOpen = $false }
    $script:FaceDetailsOpen = -not $script:FaceDetailsOpen
    $script:Details.Visible = [bool]$script:FaceDetailsOpen
    if ($script:FaceDetailsOpen) { $script:BtnDetails.Text = 'Hide details' } else { $script:BtnDetails.Text = 'Show details' }
    Update-PipelineSwitchFaceBounds
}
function New-PipelineSwitchFace {
    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Pipeline switch'
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.StartPosition = 'CenterScreen'
    $form.BackColor = [System.Drawing.Color]::White
    $form.Font = $script:FaceFont
    $script:FaceForm = $form
    $script:Circle = New-Object System.Windows.Forms.Panel
    $script:Circle.Name = 'StateCircle'
    $script:Circle.BackColor = [System.Drawing.Color]::White
    $script:Circle.Tag = [System.Drawing.Color]::Gray
    $script:Circle.SetBounds(12, 16, 14, 14)
    $script:Circle.Add_Paint({
        $g = $_.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $color = [System.Drawing.Color]::Gray
        if ($null -ne $script:Circle.Tag) { $color = [System.Drawing.Color]$script:Circle.Tag }
        $brush = New-Object System.Drawing.SolidBrush($color)
        try { $g.FillEllipse($brush, 0, 0, ($script:Circle.Width - 1), ($script:Circle.Height - 1)) }
        finally { $brush.Dispose() }
    })
    $script:HeaderSentence = New-Object System.Windows.Forms.Label
    $script:HeaderSentence.Name = 'HeaderSentence'
    $script:HeaderSentence.Font = $script:FaceHeaderFont
    $script:HeaderSentence.ForeColor = $script:FaceInk
    $script:HeaderSentence.BackColor = [System.Drawing.Color]::White
    $script:HeaderSentence.AutoSize = $false
    $script:HeaderSentence.AutoEllipsis = $false
    $script:HeaderDetail = New-Object System.Windows.Forms.Label
    $script:HeaderDetail.Name = 'HeaderDetail'
    $script:HeaderDetail.Font = $script:FaceFont
    $script:HeaderDetail.ForeColor = $script:FaceInk
    $script:HeaderDetail.BackColor = [System.Drawing.Color]::White
    $script:HeaderDetail.AutoSize = $false
    $script:HeaderDetail.AutoEllipsis = $false
    $script:HeaderBlocker = New-Object System.Windows.Forms.Label
    $script:HeaderBlocker.Name = 'HeaderBlocker'
    $script:HeaderBlocker.Font = $script:FaceFont
    $script:HeaderBlocker.ForeColor = $script:FaceInk
    $script:HeaderBlocker.BackColor = [System.Drawing.Color]::White
    $script:HeaderBlocker.AutoSize = $false
    $script:HeaderBlocker.AutoEllipsis = $false
    $script:ProjectName = New-Object System.Windows.Forms.Label
    $script:ProjectName.Name = 'ProjectName'
    $script:ProjectName.Font = $script:FaceNameFont
    $script:ProjectName.ForeColor = $script:FaceMuted
    $script:ProjectName.BackColor = [System.Drawing.Color]::White
    $script:ProjectName.AutoSize = $false
    $script:ProjectName.AutoEllipsis = $false
    $script:BtnHandover = New-Object System.Windows.Forms.Button
    $script:BtnHandover.Name = 'BtnHandover'
    $script:BtnHandover.Text = 'Hand over'
    $script:BtnStart = New-Object System.Windows.Forms.Button
    $script:BtnStart.Name = 'BtnStart'
    $script:BtnStart.Text = 'Start'
    $script:BtnStop = New-Object System.Windows.Forms.Button
    $script:BtnStop.Name = 'BtnStop'
    $script:BtnStop.Text = 'Stop'
    $script:BtnRefresh = New-Object System.Windows.Forms.Button
    $script:BtnRefresh.Name = 'BtnRefresh'
    $script:BtnRefresh.Text = 'Refresh'
    foreach ($button in @($script:BtnHandover, $script:BtnStart, $script:BtnStop, $script:BtnRefresh)) { Set-SwitchFlatButton $button }
    $script:ProjectSwitch = New-Object System.Windows.Forms.Panel
    $script:ProjectSwitch.Name = 'ProjectSwitch'
    $script:ProjectSwitch.BackColor = [System.Drawing.Color]::White
    $script:ProjectSwitchLabel = New-Object System.Windows.Forms.Label
    $script:ProjectSwitchLabel.Text = 'Switch project'
    $script:ProjectSwitchLabel.Font = $script:FaceFont
    $script:ProjectSwitchLabel.ForeColor = $script:FaceMuted
    $script:ProjectSwitchLabel.BackColor = [System.Drawing.Color]::White
    $script:ProjectList = New-Object System.Windows.Forms.ListBox
    $script:ProjectList.IntegralHeight = $false
    $script:ProjectList.BorderStyle = 'FixedSingle'
    $script:ProjectList.BackColor = [System.Drawing.Color]::White
    $script:ProjectList.Font = $script:FaceFont
    $script:BtnSwitch = New-Object System.Windows.Forms.Button
    $script:BtnSwitch.Name = 'BtnSwitch'
    $script:BtnSwitch.Text = 'Switch'
    Set-SwitchFlatButton $script:BtnSwitch
    $script:ProjectSwitch.Controls.AddRange(@($script:ProjectSwitchLabel, $script:ProjectList, $script:BtnSwitch))
    $script:BtnDetails = New-Object System.Windows.Forms.Button
    $script:BtnDetails.Name = 'DetailsToggle'
    $script:BtnDetails.Text = 'Show details'
    Set-SwitchFlatButton $script:BtnDetails
    $script:Details = New-Object System.Windows.Forms.Panel
    $script:Details.Name = 'Details'
    $script:Details.Visible = $false
    $script:Details.BackColor = [System.Drawing.Color]::White
    $script:DetailList = New-Object System.Windows.Forms.Panel
    $script:DetailList.Name = 'DetailList'
    $script:DetailList.BackColor = [System.Drawing.Color]::White
    $script:DetailList.Height = 4
    $script:SwitchLog = New-Object System.Windows.Forms.TextBox
    $script:SwitchLog.Multiline = $true; $script:SwitchLog.ScrollBars = 'Vertical'; $script:SwitchLog.ReadOnly = $true
    $script:SwitchLog.WordWrap = $true
    $script:SwitchLog.BorderStyle = 'FixedSingle'
    $script:SwitchLog.BackColor = [System.Drawing.Color]::White
    $script:SwitchLog.ForeColor = $script:FaceInk
    $script:SwitchLog.Font = $script:FaceFont
    $script:Details.Controls.AddRange(@($script:DetailList, $script:SwitchLog))
    $form.Controls.AddRange(@($script:Circle, $script:HeaderSentence, $script:HeaderDetail, $script:HeaderBlocker, $script:ProjectName, $script:BtnHandover, $script:BtnStart, $script:BtnStop, $script:BtnRefresh, $script:BtnDetails, $script:Details))
    $script:BtnDetails.Add_Click({ Switch-PipelineSwitchDetails })
    $script:BtnRefresh.Add_Click({ Update-PipelineSwitchFaceFromRegistry })
    $script:BtnHandover.Add_Click({
        $row = $script:ServingRow
        if ($null -eq $row) { return }
        $peer = ''
        if ($null -ne $row.PSObject.Properties['peer_installation_id']) { $peer = [string]$row.peer_installation_id }
        $who = $(if ([string]::IsNullOrWhiteSpace($peer)) { 'the other PC' } else { $peer })
        if (-not (Show-SwitchConfirm 'Hand over' ("Hand the seat to {0}?" -f $who))) { Write-SwitchLog 'HANDOVER_DECLINED'; return }
        [void](Invoke-GuardedOnRow -Row $row -Action 'stop' -Handover $peer)
        Update-PipelineSwitchFaceFromRegistry
    })
    $script:BtnStart.Add_Click({
        if ($null -eq $script:ServingRow) { return }
        [void](Invoke-GuardedOnRow -Row $script:ServingRow -Action 'start')
        Update-PipelineSwitchFaceFromRegistry
    })
    $script:BtnStop.Add_Click({
        if ($null -eq $script:ServingRow) { return }
        [void](Invoke-GuardedOnRow -Row $script:ServingRow -Action 'stop')
        Update-PipelineSwitchFaceFromRegistry
    })
    $script:BtnSwitch.Add_Click({
        if ($null -eq $script:ProjectList -or $script:ProjectList.SelectedIndex -lt 0) { return }
        $row = $script:ProjectRows[$script:ProjectList.SelectedIndex]
        $key = (Get-PipelineSwitchNormalizedPath (Get-PipelineSwitchEntryClone $row)).ToLowerInvariant()
        if ($script:FaceStates.ContainsKey($key) -and $script:FaceStates[$key].State -eq 'ACTIVE') { return }
        $current = 'none'
        if ($null -ne $script:ServingRow) { $current = Get-PipelineSwitchProjectName (Get-PipelineSwitchEntryRepo $script:ServingRow) }
        $target = Get-PipelineSwitchProjectName (Get-PipelineSwitchEntryRepo $row)
        if (-not (Show-SwitchConfirm 'Switch' ("Showing {0}. Switch to {1}?" -f $current, $target))) { Write-SwitchLog 'SWITCH_DECLINED'; return }
        $result = Invoke-PipelineSwitchMakeLive -SwitchHome $script:PipelineSwitchWindowHome -TargetClonePath (Get-PipelineSwitchEntryClone $row) -ResolveShutdownOverride { Show-SwitchOverrideDialog }
        Write-SwitchLog ("{0} {1}" -f $result.Reason, $result.Detail)
        $script:HeaderBlocker.Text = (Convert-PipelineSwitchReasonSentence ([string]$result.Reason))
        Update-PipelineSwitchFaceFromRegistry
    })
    Update-PipelineSwitchFaceBounds
    return $form
}

function Update-PipelineSwitchFaceFromRegistry {
    $reg = Read-PipelineSwitchRegistry -SwitchHome $script:PipelineSwitchWindowHome
    $entries = @()
    if ($reg.Ok) { $entries = @($reg.Entries) } else { Write-SwitchLog 'REGISTRY_UNREADABLE' }
    $states = @{}
    $ready = @{}
    foreach ($row in @($entries)) {
        $clone = Get-PipelineSwitchEntryClone $row
        $key = (Get-PipelineSwitchNormalizedPath $clone).ToLowerInvariant()
        $states[$key] = Get-PipelineSwitchRowState -ClonePath $clone
        $check = Test-PipelineSwitchReadiness -ClonePath $clone -RegistryRepo (Get-PipelineSwitchEntryRepo $row)
        $ready[$key] = [string]$check.Reason
    }
    Update-PipelineSwitchFace -Entries $entries -States $states -Ready $ready
}

function New-FaceState([string]$Name, [string]$Holder, [bool]$Self) {
    return [pscustomobject]@{
        State = $Name; Detail = 'watch=True watchdog=False'; Watch = $true; Watchdog = $false
        SeatEnabled = $true; Holder = $Holder; HolderIsSelf = $Self; InstallationId = 'inst'
    }
}

function Invoke-PipelineSwitchFaceSelfTest {
    $script:FaceFail = 0
    function Write-Face([string]$Name, [bool]$Ok, [string]$Detail) {
        if ($Ok) { Write-Output ($Name + '=PASS') } else { $script:FaceFail++; Write-Output ($Name + '=FAIL ' + $Detail) }
    }
    $one = @([pscustomobject]@{ clone_path = 'C:\face-one'; repo = 'example/served-repo'; installation_id = 'sub-pc'; peer_installation_id = 'main-pc' })
    $states = @{ 'c:\face-one' = (New-FaceState 'ACTIVE' 'sub-pc' $true) }
    $ready = @{ 'c:\face-one' = 'READY' }
    $form = New-PipelineSwitchFace
    Update-PipelineSwitchFace -Entries $one -States $states -Ready $ready
    $oneProject = @($form.Controls | Where-Object { $_.Name -eq 'ProjectSwitch' }).Count
    Write-Face 'VAL_SWITCH_FACE_ONE' ($oneProject -eq 0) ("project_controls=" + $oneProject)
    $texts = @(Get-FaceButtonTexts $form)
    $removed = @($texts | Where-Object { $_ -match 'Add installation|Force claim|Make live' })
    $detailsCollapsed = (-not $script:Details.Visible) -and ($script:BtnDetails.Text -eq 'Show details')
    Write-Face 'VAL_SWITCH_FACE_REMOVED' ($removed.Count -eq 0) (($texts -join ','))
    Write-Face 'VAL_SWITCH_FACE_DETAILS' ([bool]$detailsCollapsed) ("visible=" + $script:Details.Visible + " toggle=" + $script:BtnDetails.Text)
    function Test-FaceInside {
        $bad = New-Object System.Collections.Generic.List[string]
        foreach ($control in @($form.Controls)) {
            if ($control -eq $script:Details -and -not $script:FaceDetailsOpen) { continue }
            if ($control.Left -lt 0 -or $control.Top -lt 0 -or $control.Right -gt $form.ClientSize.Width -or $control.Bottom -gt $form.ClientSize.Height) {
                [void]$bad.Add($control.Name)
            }
        }
        return @($bad)
    }
    function Get-DetailLabelTexts {
        $texts = New-Object System.Collections.Generic.List[string]
        foreach ($child in @($script:DetailList.Controls)) { [void]$texts.Add([string]$child.Text) }
        return @($texts)
    }
    function Test-DetailValuesFit {
        foreach ($child in @($script:DetailList.Controls)) {
            if ($child.AutoEllipsis) { return $false }
            if ($child.Left -lt 0 -or $child.Top -lt 0 -or $child.Right -gt $script:DetailList.Width -or $child.Bottom -gt $script:DetailList.Height) { return $false }
        }
        if ($script:DetailList.Right -gt $script:Details.Width) { return $false }
        if ($script:SwitchLog.Right -gt $script:Details.Width) { return $false }
        if ($script:SwitchLog.Bottom -gt $script:Details.Height) { return $false }
        return $true
    }
    $simpleW = $form.ClientSize.Width
    $simpleH = $form.ClientSize.Height
    $dotOk = ($script:Circle.Width -ge 12 -and $script:Circle.Width -le 14 -and $script:Circle.Height -ge 12 -and $script:Circle.Height -le 14)
    $btnOk = ($script:BtnHandover.Height -ge 28 -and $script:BtnHandover.Height -le 30 -and $script:BtnStart.Height -ge 28 -and $script:BtnStart.Height -le 30 -and $script:BtnStop.Height -ge 28 -and $script:BtnStop.Height -le 30 -and $script:BtnRefresh.Height -ge 28 -and $script:BtnRefresh.Height -le 30)
    $oneRow = ($script:BtnHandover.Top -eq $script:BtnStart.Top) -and ($script:BtnStart.Top -eq $script:BtnStop.Top) -and ($script:BtnStop.Top -eq $script:BtnRefresh.Top)
    $toggleUnder = ($script:BtnDetails.Top -ge $script:BtnHandover.Bottom) -and ($script:BtnDetails.Height -ge 18) -and ($script:BtnDetails.Height -le 24)
    $headerPt = [Math]::Abs($script:HeaderSentence.Font.Size - 14) -lt 0.1
    $muted = $script:ProjectName.ForeColor.ToArgb() -eq $script:FaceMuted.ToArgb()
    $white = $form.BackColor.ToArgb() -eq [System.Drawing.Color]::White.ToArgb()
    $simpleFit = ([Math]::Abs($simpleW - 430) -le 4) -and ([Math]::Abs($simpleH - ($script:BtnDetails.Bottom + $script:FacePad)) -le 4) -and ($simpleH -lt 280) -and ($simpleH -gt 60) -and $dotOk -and $btnOk -and $oneRow -and $toggleUnder -and $headerPt -and $muted -and $white
    $simpleClip = @(Test-FaceInside)
    $minBefore = $form.MinimumSize
    $h0 = $form.ClientSize.Height
    Switch-PipelineSwitchDetails
    $h1 = $form.ClientSize.Height
    $openClip = @(Test-FaceInside)
    $openWidth = [Math]::Abs($form.ClientSize.Width - 430) -le 4
    $logShort = ($script:SwitchLog.Height -le 64) -and ($script:SwitchLog.Height -ge 40)
    $oneLabels = @(Get-DetailLabelTexts)
    $oneRows = (@($oneLabels) -contains "Product's Hash") -and (@($oneLabels) -contains 'C:\face-one') -and (@($oneLabels) -contains 'sub-pc') -and (@($oneLabels) -contains 'holder=sub-pc') -and (@($oneLabels) -contains 'READY') -and (@($oneLabels) -contains 'example/served-repo') -and (@($oneLabels) -contains 'Project') -and (@($oneLabels) -contains 'Installation') -and (@($oneLabels) -contains 'Clone') -and (@($oneLabels) -contains 'Seat') -and (@($oneLabels) -contains 'Readiness') -and (-not (@($oneLabels) -contains 'State')) -and (-not (@($oneLabels) -contains 'Mechanism'))
    $openValues = Test-DetailValuesFit
    $openDelta = [Math]::Abs($h1 - ($script:Details.Bottom + $script:FacePad))
    $openShown = $script:FaceDetailsOpen -and ($script:BtnDetails.Text -eq 'Hide details')
    $openFit = $openWidth -and ($h1 -gt $h0) -and ($openDelta -le 4) -and $openShown -and $logShort -and $oneRows -and $openValues
    $minHeld = ($form.MinimumSize.Width -eq $minBefore.Width) -and ($form.MinimumSize.Height -eq $minBefore.Height)
    $form.Size = New-Object System.Drawing.Size(20, 20)
    $clamped = ($form.Width -ge $minBefore.Width) -and ($form.Height -ge $minBefore.Height)
    Switch-PipelineSwitchDetails
    $restored = ([Math]::Abs($form.ClientSize.Height - $h0) -le 4) -and (-not $script:FaceDetailsOpen) -and ($script:BtnDetails.Text -eq 'Show details')
    $closedClip = @(Test-FaceInside)
    $twoForSize = @(
        [pscustomobject]@{ clone_path = 'C:\face-a'; repo = 'example/served-repo'; installation_id = 'main-pc'; peer_installation_id = 'sub-pc' },
        [pscustomobject]@{ clone_path = 'C:\face-b'; repo = 'example/Other'; installation_id = 'sub-pc'; peer_installation_id = 'main-pc' }
    )
    $statesForSize = @{
        'c:\face-a' = (New-FaceState 'ACTIVE' 'main-pc' $true)
        'c:\face-b' = (New-FaceState 'STANDBY' 'main-pc' $false)
    }
    $readyForSize = @{ 'c:\face-a' = 'READY'; 'c:\face-b' = 'READY' }
    Update-PipelineSwitchFace -Entries $twoForSize -States $statesForSize -Ready $readyForSize
    $switchW = $form.ClientSize.Width
    $switchH = $form.ClientSize.Height
    $switchKids = $true
    foreach ($child in @($script:ProjectSwitch.Controls)) {
        if ($child.Left -lt 0 -or $child.Top -lt 0 -or $child.Right -gt $script:ProjectSwitch.Width -or $child.Bottom -gt $script:ProjectSwitch.Height) { $switchKids = $false }
    }
    $switchFit = ([Math]::Abs($switchW - 430) -le 4) -and ($switchH -gt $h0) -and ([Math]::Abs($switchH - ($script:BtnDetails.Bottom + $script:FacePad)) -le 4) -and ($form.Controls.Contains($script:ProjectSwitch)) -and $switchKids
    $switchClip = @(Test-FaceInside)
    $twoLabels = @(Get-DetailLabelTexts)
    $bothRows = (@($twoLabels) -contains 'C:\face-a') -and (@($twoLabels) -contains 'C:\face-b') -and ((@($twoLabels | Where-Object { $_ -eq "Product's Hash" })).Count -eq 2) -and (@($twoLabels) -contains 'main-pc') -and (@($twoLabels) -contains 'sub-pc') -and (-not (@($twoLabels) -contains 'State')) -and (-not (@($twoLabels) -contains 'Mechanism'))
    $valuesFit = Test-DetailValuesFit
    $sizeOk = $simpleFit -and ($simpleClip.Count -eq 0) -and $openFit -and ($openClip.Count -eq 0) -and $minHeld -and $clamped -and $restored -and ($closedClip.Count -eq 0) -and $switchFit -and ($switchClip.Count -eq 0) -and $bothRows -and $valuesFit
    $sizeDetail = "simple=" + $simpleW + "x" + $simpleH + " open=" + $h1 + " switch=" + $switchW + "x" + $switchH + " dot=" + $script:Circle.Width + " btn=" + $script:BtnHandover.Height + " clip=" + (($simpleClip + $openClip + $closedClip + $switchClip) -join ',')
    if ($sizeOk) { Write-Output ("VAL_SWITCH_FACE_SIZE=PASS " + $sizeDetail) } else { Write-Face 'VAL_SWITCH_FACE_SIZE' $false $sizeDetail }
    # Property lock: the second face computation shows the new facts. This passes
    # on the current update path. It does not record a fix for the live Refresh
    # observation, and the Refresh handler is unchanged.
    $standby = @{ 'c:\face-one' = (New-FaceState 'STANDBY' 'sub-pc' $false) }
    Update-PipelineSwitchFace -Entries $one -States $standby -Ready $ready
    $beforeSentence = [string]$script:HeaderSentence.Text
    $beforeColor = $script:Circle.Tag.ToArgb()
    $active = @{ 'c:\face-one' = (New-FaceState 'ACTIVE' 'main-pc' $true) }
    Update-PipelineSwitchFace -Entries $one -States $active -Ready $ready
    $dotName = 'other'
    if ($script:Circle.Tag.ToArgb() -eq [System.Drawing.Color]::SeaGreen.ToArgb()) { $dotName = 'SeaGreen' }
    $refreshOk = ($beforeSentence -eq 'Waiting (the other PC is active)') -and ($script:HeaderSentence.Text -eq 'This PC is active') -and $script:BtnHandover.Enabled -and ($beforeColor -eq [System.Drawing.Color]::Gray.ToArgb()) -and ($dotName -eq 'SeaGreen') -and ($script:ProjectName.Text -eq 'served-repo')
    $refreshDetail = "before=" + $beforeSentence + " after=" + $script:HeaderSentence.Text + " handover=" + $script:BtnHandover.Enabled + " dot=" + $dotName
    if ($refreshOk) { Write-Output ("VAL_SWITCH_FACE_REFRESH=PASS " + $refreshDetail) } else { Write-Face 'VAL_SWITCH_FACE_REFRESH' $false $refreshDetail }
    $two = @(
        [pscustomobject]@{ clone_path = 'C:\face-a'; repo = 'example/served-repo'; installation_id = 'main-pc'; peer_installation_id = 'sub-pc' },
        [pscustomobject]@{ clone_path = 'C:\face-b'; repo = 'example/Other'; installation_id = 'sub-pc'; peer_installation_id = 'main-pc' }
    )
    $states2 = @{
        'c:\face-a' = (New-FaceState 'ACTIVE' 'main-pc' $true)
        'c:\face-b' = (New-FaceState 'STANDBY' 'main-pc' $false)
    }
    $ready2 = @{ 'c:\face-a' = 'READY'; 'c:\face-b' = 'READY' }
    Update-PipelineSwitchFace -Entries $two -States $states2 -Ready $ready2
    $twoProject = @($form.Controls | Where-Object { $_.Name -eq 'ProjectSwitch' }).Count
    $texts2 = @(Get-FaceButtonTexts $form)
    Write-Face 'VAL_SWITCH_FACE_TWO' (($twoProject -eq 1) -and (@($texts2) -contains 'Switch')) ("project_controls=" + $twoProject)
    $savedHome = $script:PipelineSwitchWindowHome
    $wsHome = Join-Path $env:TEMP ('p077-face-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $wsHome | Out-Null
    $script:PipelineSwitchWindowHome = $wsHome
    Update-PipelineSwitchFace -Entries $one -States $states -Ready $ready
    $noneLabels = @(Get-DetailLabelTexts)
    $noneOk = (@($noneLabels) -contains 'none')
    $utf8Face = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText((Join-Path $wsHome 'workspaces.json'), "{`n", $utf8Face)
    Update-PipelineSwitchFace -Entries $one -States $states -Ready $ready
    $badLabels = @(Get-DetailLabelTexts)
    $badOk = (@($badLabels) -contains 'invalid') -and (-not (@($badLabels) -contains 'State'))
    $script:PipelineSwitchWindowHome = $savedHome
    Write-Face 'VAL_SWITCH_FACE_WORKSPACES' ($noneOk -and $badOk) ("none=" + $noneOk + " invalid=" + $badOk)
    $form.Dispose()
    Write-Output ("PIPELINE_SWITCH_FACE_SELFTEST_RESULT fail=" + $script:FaceFail)
    if ($script:FaceFail -ne 0) { exit 1 }
    exit 0
}

if ($SelfTest) { Invoke-PipelineSwitchFaceSelfTest }
$form = New-PipelineSwitchFace
Update-PipelineSwitchFaceFromRegistry
[void]$form.ShowDialog()