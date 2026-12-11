#Requires -Version 7.4
<#
.SYNOPSIS
Opens the main window in demo mode off-screen, checks the grid and detail pane bind, then closes it.
Exit code 0 = pass. Optionally saves a PNG of the window.
#>
[CmdletBinding()]
param([string] $ScreenshotPath)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../src/AVDHostManager/AVDHostManager.psd1') -Force
$env:AHM_SETTINGS_PATH = Join-Path ([IO.Path]::GetTempPath()) "ahm-smoke-$([guid]::NewGuid()).json"
# Without this, Write-AhmAudit (the "parallel batch path" section below writes for real, offline)
# would land in the real, persistent $env:LOCALAPPDATA audit folder — and the Operations window
# reading that folder back (Get-AhmOperationsHistory) would then see whatever real history already
# happens to be on this machine, not just what this run itself wrote.
$env:AHM_AUDIT_PATH = Join-Path ([IO.Path]::GetTempPath()) "ahm-smoke-audit-$([guid]::NewGuid())"

$failures = [System.Collections.Generic.List[string]]::new()
function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { $failures.Add($Message) } }

$ui = New-AhmMainWindow -Demo
$window = $ui.Window
$window.WindowStartupLocation = 'Manual'
$window.Left = -20000
$window.Top = -20000
$window.ShowActivated = $false
$window.ShowInTaskbar = $false
$window.Show()
$window.UpdateLayout()

$rows = @($ui.Rows)
Assert ($rows.Count -ge 30) "Expected at least 30 demo rows, got $($rows.Count)."
Assert ($ui.HostGrid.Items.Count -eq $rows.Count) "Grid shows $($ui.HostGrid.Items.Count) items for $($rows.Count) rows."
Assert ($ui.TotalText.Text -match '\d+ session hosts') "Summary text is '$($ui.TotalText.Text)'."
Assert ($rows[0].State -eq 'Critical') 'Rows are not sorted worst-first.'

$ui.HostGrid.SelectedIndex = 0
$window.UpdateLayout()
Assert ($ui.DetailContent.Visibility -eq 'Visible') 'Detail pane did not appear after selecting a row.'
Assert ($ui.DetailContent.DataContext -eq $rows[0]) 'Detail pane is not bound to the selected row.'
Assert ($ui.OpenInPortalButton.IsEnabled) 'Open in Azure portal button should be enabled once a row is selected.'
# Not clicked here: a real click would launch a real browser. Get-AhmPortalUrl (what the click
# handler builds the URL with) has its own unit tests.
Assert ((Get-AhmPortalUrl -VmResourceId $rows[0].VmResourceId -TenantId 'x') -match [regex]::Escape($rows[0].VmResourceId)) "The portal link for the selected row's own VmResourceId should round-trip through Get-AhmPortalUrl."

$ui.StateFilterCombo.SelectedIndex = 2   # Critical
$visible = @($ui.View | ForEach-Object { $_ })
Assert ($visible.Count -gt 0 -and -not ($visible | Where-Object State -ne 'Critical')) 'Critical filter shows other states.'
$ui.StateFilterCombo.SelectedIndex = 0
$ui.SearchBox.Text = 'contractor7'
$visible = @($ui.View | ForEach-Object { $_ })
Assert ($visible.Count -eq 1) "Search for a user should find 1 host, found $($visible.Count)."
$ui.SearchBox.Text = ''

# Column filters: click a header's ▾, uncheck a value, Apply — the grid should filter to it, and the
# button should show its active glyph. This drives the real popup, not just the row data underneath.
$statusColumn = $ui.HostGrid.Columns | Where-Object { @($_.Header.Children | Where-Object { $_ -is [System.Windows.Controls.Button] -and $_.Tag -eq 'Status' }) } | Select-Object -First 1
$statusButton = @($statusColumn.Header.Children | Where-Object { $_ -is [System.Windows.Controls.Button] -and $_.Tag -eq 'Status' })[0]
Assert ($null -ne $statusButton) "Expected to find the AVD status column's filter button."
if ($statusButton) {
    $statusButton.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert ($ui.FilterPopup.IsOpen) 'Filter popup did not open.'
    $values = @($ui.FilterValueList.ItemsSource)
    Assert ($values.Count -gt 1) "Expected several distinct AVD status values in the popup, found $($values.Count)."
    $availableItem = $values | Where-Object Value -eq 'Available'
    Assert ($null -ne $availableItem) "Expected 'Available' among the AVD status values."
    if ($availableItem) { $availableItem.Checked = $false }
    $ui.FilterApplyButton.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    $window.UpdateLayout()
    Assert (-not $ui.FilterPopup.IsOpen) 'Apply should close the popup.'
    $filtered = @($ui.View | ForEach-Object { $_ })
    Assert (-not ($filtered | Where-Object Status -eq 'Available')) 'Unchecking Available should hide those rows.'
    Assert ($filtered.Count -lt $rows.Count) "Filtered view ($($filtered.Count)) should show fewer rows than the full set ($($rows.Count))."
    Assert ($statusButton.Content -eq '▾●') "Filter button should show its active glyph, shows '$($statusButton.Content)'."
    # Clear it so later assertions see every row again.
    $statusButton.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    $ui.FilterClearButton.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    $window.UpdateLayout()
    Assert (@($ui.View | ForEach-Object { $_ }).Count -eq $rows.Count) 'Clearing the filter should show every row again.'
    Assert ($statusButton.Content -eq '▾') "Filter button should drop its active glyph after clearing, shows '$($statusButton.Content)'."
}

$module = Get-Module AVDHostManager
# A column filter is named in the report header, and one left behind by new data is dropped instead
# of hiding every row.
& $module {
    $ui = $script:Ui
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $null = $set.Add('Available')
    $ui.ColumnFilters['Status'] = $set
}
$filterText = & $module { Get-AhmGridFilterText }
Assert ($filterText -eq 'AVD status: Available') "Report filter text for a column filter is '$filterText'."
& $module { Update-AhmColumnFilters }
Assert ($ui.ColumnFilters.ContainsKey('Status')) 'A column filter whose value is still in the grid should be kept.'
& $module {
    $ui = $script:Ui
    $ui.ColumnFilters.Clear()
    foreach ($entry in @{ DeepAge = @('9 days ago', ''); Status = @('NoSuchStatus') }.GetEnumerator()) {
        $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($value in $entry.Value) { $null = $set.Add($value) }
        $ui.ColumnFilters[$entry.Key] = $set
    }
    Update-AhmColumnFilters
    $ui.View.Refresh()
}
Assert ($ui.ColumnFilters.Count -eq 0) 'Column filters whose values are gone should be dropped.'
Assert (@($ui.View | ForEach-Object { $_ }).Count -eq $rows.Count) 'Dropping stale column filters should show every row again.'

# Sorting itself (CanUserSort=True, restored this round) is stock WPF DataGrid behavior, driven by
# DataGridColumnHeader's own low-level mouse handling rather than purely the Click routed event, so it
# cannot be reliably exercised by synthesizing a click here. What this smoke test can and should check
# is the thing actually at risk from this round's change: that clicking the filter ▾ button (which now
# marks its own click Handled so the header's class handler never treats it as a sort) does not itself
# leave a stray sort applied.
Assert ($ui.View.SortDescriptions.Count -eq 0) 'Clicking a column''s filter button should not itself sort the grid.'
Assert ($statusColumn.CanUserSort) 'AVD status should still allow header-click sorting alongside its filter button.'

# Operations window: lists every operation queued, running or finished, live, not just whichever one
# the status bar happens to be showing. Fake live entries, since the real jobs from the tests above
# have already finished and been removed by the time we get here (finished ones instead come from the
# audit log, covered separately by Get-AhmOperationsHistory's own unit tests in Operations.Tests.ps1 -
# this window's AHM_AUDIT_PATH, set at the top of this file, is empty at this point, so history adds
# nothing yet and the count below is exactly the two fake live entries).
& $module {
    $script:Ui.FixRuns['smoke-test-fix'] = @{
        Batches  = @([pscustomobject]@{
                RemediationId = 'EnableNewSessions'; Name = 'Turn off drain mode'; Wave = 1; WaveCount = 1
                Items         = @([pscustomobject]@{ Row = [pscustomobject]@{ VmName = 'vm-smoke-1' }; FindingId = 'DrainMode'; SessionIds = @() })
            })
        Index    = 0; Results = [System.Collections.Generic.List[object]]::new(); Options = @{ DryRun = $true }
        HostPool = [pscustomobject]@{ Name = 'hp-test' }; Stopped = $null; StartedAt = [datetime]::UtcNow; TotalHosts = 5
        Progress = @{ Done = 2; Total = 5 }
    }
    $script:Ui.DeepRuns['smoke-test-deep'] = @{
        Progress = @{ Done = 1; Total = 3 }; Quiet = $false; LastApply = [datetime]::MinValue; StartedAt = [datetime]::UtcNow
        VmNames  = @('vm-smoke-2', 'vm-smoke-3', 'vm-smoke-4')
    }
    # One "active" (what Invoke-AhmBackground's queue would actually be running) and one left
    # "queued", so both of Get-AhmLiveOperationStatus's branches get exercised.
    $script:Ui.Current = @{ Kind = 'Fix'; Tag = 'smoke-test-fix' }
}
& $module { Show-AhmOperationsWindow }
$opsWindow = $ui.Operations.Window
Assert ($null -ne $opsWindow -and $opsWindow.IsVisible) 'Operations window did not open.'
$opsWindow.WindowStartupLocation = 'Manual'; $opsWindow.Left = -20000; $opsWindow.Top = -20000
$opsWindow.UpdateLayout()
& $module { Update-AhmOperationsWindow }
$opsItems = @($ui.Operations.Grid.ItemsSource)
Assert ($opsItems.Count -eq 2) "Expected 2 operations listed (one fix, one deep check), found $($opsItems.Count)."
$fixItem = $opsItems | Where-Object { $_.Target -eq 'vm-smoke-1' }
Assert ($null -ne $fixItem -and $fixItem.Status -match 'Running.*2 of 5' -and $fixItem.Operation -eq 'Dry run: Turn off drain mode') "Fix operation was Status='$($fixItem.Status)' Operation='$($fixItem.Operation)'."
$deepItem = $opsItems | Where-Object { $_.Operation -eq 'Deep check' }
Assert ($null -ne $deepItem -and $deepItem.Status -eq 'Queued' -and $deepItem.Target -match 'vm-smoke-2') "Deep check operation was Status='$($deepItem.Status)' Target='$($deepItem.Target)'."
$opsWindow.FindName('CloseButton').RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
Assert (-not $opsWindow.IsVisible) 'Close button on the Operations window did not close it.'
Assert ($null -eq $ui.Operations) 'Closing the Operations window should clear its tracked state.'
& $module { $script:Ui.FixRuns.Remove('smoke-test-fix'); $script:Ui.DeepRuns.Remove('smoke-test-deep'); $script:Ui.Current = $null }

# Fix buttons are enabled from the row's access data, and greyed out where permission is missing.
$provisioning = $rows | Where-Object { $_.Findings.Id -contains 'VmProvisioningFailed' } | Select-Object -First 1
$redeploy = $provisioning.Findings.Remediations | Where-Object Id -eq 'RedeployVm'
Assert (-not $redeploy.Allowed) 'Demo redeploy should be shown without permission.'

# Demo fix run: plan, batches, results window (no Azure calls in demo mode).
$module = Get-Module AVDHostManager
$targets = @($rows | Where-Object { $_.Findings.Id -contains 'DrainMode' -or $_.Findings.Id -contains 'AgentUpgradeFailed' })
$startDemoRun = {
    param($Targets)
    $plan = New-AhmFixPlan -Rows $Targets -Recommended
    $batches = @(Split-AhmPlanIntoBatches -Plan $plan -Settings $script:Ui.Settings)
    $runId = [guid]::NewGuid().ToString()
    $script:Ui.FixRuns[$runId] = @{ Batches = $batches; Index = 0; Results = [System.Collections.Generic.List[object]]::new(); Options = @{ DryRun = $true }; HostPool = $script:Ui.HostPoolCombo.SelectedItem; Stopped = $null }
    Start-AhmNextFixBatch -RunId $runId
    $runId
}
$null = & $module $startDemoRun $targets
$owned = @($window.OwnedWindows)
Assert ($owned.Count -eq 1) "Expected the results window to open, found $($owned.Count) owned windows."
if ($owned.Count) {
    $resultsWindow = $owned[0]
    $grid = $resultsWindow.FindName('ResultGrid')
    Assert (@($grid.ItemsSource).Count -eq $targets.Count) "Results window shows $(@($grid.ItemsSource).Count) results for $($targets.Count) hosts."
    # Click the button rather than calling Window.Close() directly, so a Close button that silently
    # does nothing (IsCancel has no effect on a window shown with .Show(), not .ShowDialog()) is caught.
    $resultsWindow.FindName('CloseButton').RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert (-not $resultsWindow.IsVisible) 'The Close button on the fix results window did not close it.'
}

# Running more than one fix without waiting for the first: starting a second, separate run while the
# first's FixRuns entry is (in a real, non-demo run) still in flight must not touch the first's own
# state or its window — each run is keyed by its own id, not a single shared field.
$targetsA = @($rows | Where-Object { $_.Findings.Id -contains 'DrainMode' })
$targetsB = @($rows | Where-Object { $_.Findings.Id -contains 'VmProvisioningFailed' })
Assert ($targetsA.Count -gt 0 -and $targetsB.Count -gt 0 -and -not (@($targetsA.VmName) | Where-Object { $_ -in @($targetsB.VmName) })) 'Expected two non-overlapping demo targets for the concurrency check.'
$null = & $module $startDemoRun $targetsA
$null = & $module $startDemoRun $targetsB
$ownedPair = @($window.OwnedWindows)
Assert ($ownedPair.Count -eq 2) "Starting two fixes without closing the first should leave 2 results windows open, found $($ownedPair.Count)."
if ($ownedPair.Count -eq 2) {
    $counts = @($ownedPair | ForEach-Object { @($_.FindName('ResultGrid').ItemsSource).Count } | Sort-Object)
    $expected = @($targetsA.Count, $targetsB.Count) | Sort-Object
    Assert ($counts[0] -eq $expected[0] -and $counts[1] -eq $expected[1]) "Expected results windows for $($targetsA.Count) and $($targetsB.Count) hosts, found $($counts -join ', ')."
    foreach ($w in $ownedPair) { $w.FindName('CloseButton').RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)) }
}

# Parallel batch path: a dry run of a non-disruptive control-plane fix needs no Azure, so it exercises
# ForEach-Object -Parallel, module import per runspace, progress counting and audit writes offline.
$env:AHM_AUDIT_PATH = Join-Path ([IO.Path]::GetTempPath()) "ahm-smoke-audit-$([guid]::NewGuid())"
$drainRows = @($rows | Select-Object -First 6)
$items = @($drainRows | ForEach-Object { [pscustomobject]@{ Row = $_; FindingId = 'DrainMode'; SessionIds = @() } })
$progress = [hashtable]::Synchronized(@{})
$batch = @(Invoke-AhmRemediationBatch -Items $items -RemediationId EnableNewSessions -HostPool (Get-AhmDemoHostPool) -DryRun -ThrottleLimit 3 -Progress $progress)
Assert ($batch.Count -eq 6) "Parallel batch returned $($batch.Count) results for 6 items."
Assert (-not ($batch | Where-Object Outcome -ne 'DryRun')) "Parallel dry run outcomes: $(($batch.Outcome | Sort-Object -Unique) -join ', ')."
Assert ($progress.Done -eq 6) "Progress counted $($progress.Done) of 6."
Assert (@(Get-AhmAuditEntry -Last 50).Count -eq 6) 'Each parallel dry run should write one audit entry.'
Remove-Item $env:AHM_AUDIT_PATH -Recurse -Force -ErrorAction SilentlyContinue

# Deep checks: demo rows carry deep results, some hosts are Ready, and a demo deep check updates rows in place.
Assert (@($rows | Where-Object State -eq 'Ready').Count -gt 0) 'Expected some demo hosts to be Ready after their deep check.'
Assert ($ui.DeepCheckButton.IsEnabled) 'Deep check button should be enabled once rows are loaded.'
Assert ($ui.OkText.Text -match '\d+ ready') "OK badge should count ready hosts, shows '$($ui.OkText.Text)'."
$diskRow = $rows | Where-Object { $_.Findings.Id -contains 'DiskCritical' } | Select-Object -First 1
Assert ($null -ne $diskRow) 'Expected a demo host with a critical disk.'
$unchecked = @($rows | Where-Object { $_.State -eq 'QuickOK' -and $_.PowerState -eq 'running' -and -not $_.Deep })
Assert ($unchecked.Count -gt 0) 'Expected running demo hosts without a deep check.'
& $module { param($Targets) Start-AhmDeepScan -Rows $Targets } $unchecked
$window.UpdateLayout()
Assert (-not ($unchecked | Where-Object State -ne 'Ready')) "Demo deep check should make clean hosts Ready; states: $(($unchecked.State | Sort-Object -Unique) -join ', ')."
Assert ($ui.HostGrid.Items.Count -eq $rows.Count) 'Rows were lost while applying deep results.'
$ui.HostGrid.SelectedItem = $diskRow
$window.UpdateLayout()
Assert (@($ui.DetailContent.DataContext.DeepFields).Count -gt 5) 'Detail pane should list the deep check fields.'

# "Last checked": every row gets one from New-AhmHostRows regardless of whether it has a deep check,
# and a deep check (reading the VM itself) bumps it to the deep check's own, more current, time.
$lastCheckedField = @($diskRow.DetailFields | Where-Object Label -eq 'Last checked')[0]
Assert ($null -ne $lastCheckedField -and $lastCheckedField.Value) 'Expected a non-empty "Last checked" detail field.'
$deepChecked = $unchecked[0]
Assert ($null -ne $deepChecked.DeepCheckedAt) 'Expected the just-deep-scanned demo host to have a DeepCheckedAt.'
$deepCheckedField = @($deepChecked.DetailFields | Where-Object Label -eq 'Last checked')[0]
Assert ($deepCheckedField.Value -eq $deepChecked.DeepCheckedAt.ToLocalTime().ToString('g')) "Expected 'Last checked' to reflect the deep check's own time ($($deepChecked.DeepCheckedAt.ToLocalTime().ToString('g'))), saw '$($deepCheckedField.Value)'."

# Grid right-click: "Copy cell" reads the clicked cell's own rendered text (not the column's binding
# path, which a templated column like State doesn't have in the simple shape that would need), so it
# works the same for any column. Find a realized cell for the selected row and confirm the text comes
# back correctly, without touching the real clipboard (unreliable in a headless/CI run, same reason
# no other copy-to-clipboard feature in this suite asserts on clipboard content).
function Find-SmokeCells {
    param($Node)
    if (-not $Node) { return @() }
    $cells = [System.Collections.Generic.List[object]]::new()
    $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Node)
    for ($i = 0; $i -lt $count; $i++) {
        $child = [System.Windows.Media.VisualTreeHelper]::GetChild($Node, $i)
        if ($child -is [System.Windows.Controls.DataGridCell]) { $cells.Add($child) }
        $cells.AddRange(@(Find-SmokeCells $child))
    }
    $cells
}
$diskRowCells = @(Find-SmokeCells $ui.HostGrid | Where-Object DataContext -eq $diskRow)
Assert ($diskRowCells.Count -gt 0) 'Expected at least one realized grid cell for the selected row.'
$cellTexts = @($diskRowCells | ForEach-Object { & $module { param($Cell) Get-AhmDataGridCellText -Cell $Cell } $_ })
Assert ($cellTexts -contains $diskRow.VmName) "Expected one of the selected row's cells to show its VM name; saw: $($cellTexts -join ' | ')."
& $module { param($Cell) $script:Ui.RightClickedCell = $Cell; Copy-AhmCellToClipboard } $diskRowCells[0]
& $module { param($Row) Copy-AhmMachineSummaryToClipboard -Row $Row } $diskRow
Assert ($ui.CopyCellMenuItem.Header -eq 'Copy cell' -and $ui.CopySummaryMenuItem.Header -eq 'Copy machine summary' -and $ui.RefreshStatusMenuItem.Header -eq 'Refresh status') 'Grid context menu items should be wired with their expected labels.'

# The detail pane's Power buttons (Start/Stop/Restart VM) are rendered through a binding path
# ({Binding PowerActions}) that a typo would not throw on, so walk the real visual tree rather than
# trusting the row data alone: this is what actually reaches the screen and the generic click handler.
function Find-SmokeButtons {
    param($Node)
    if (-not $Node) { return @() }
    $buttons = [System.Collections.Generic.List[object]]::new()
    $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Node)
    for ($i = 0; $i -lt $count; $i++) {
        $child = [System.Windows.Media.VisualTreeHelper]::GetChild($Node, $i)
        if ($child -is [System.Windows.Controls.Button]) { $buttons.Add($child) }
        # @(...) guards against PowerShell collapsing a zero-item pipeline output to $null.
        $buttons.AddRange(@(Find-SmokeButtons $child))
    }
    $buttons
}
$powerButtons = @(Find-SmokeButtons $ui.DetailContent | Where-Object { $_.DataContext -and $_.DataContext.PSObject.Properties['Id'] -and $_.DataContext.Id -in 'StartVm', 'StopVm', 'RestartVm' })
Assert ($powerButtons.Count -eq 3) "Expected 3 rendered Power buttons, found $($powerButtons.Count)."
foreach ($button in $powerButtons) {
    $expected = [bool]$button.DataContext.Allowed
    Assert ($button.IsEnabled -eq $expected) "Power button '$($button.DataContext.Id)' IsEnabled is $($button.IsEnabled), row data says Allowed=$expected."
}
Assert (($powerButtons | Where-Object { $_.DataContext.Id -eq 'StartVm' }).IsEnabled -eq $false) 'Start VM should be disabled for a running demo host.'
Assert (($powerButtons | Where-Object { $_.DataContext.Id -eq 'RestartVm' }).IsEnabled -eq $true) 'Restart VM should be enabled for a running demo host.'

# User lookup: the window opens, a demo search diagnoses the user, candidates show for a shared first name,
# and "Show in grid" selects the host in the main window.
Assert ($ui.FindUserButton.IsEnabled) 'Find user button should be enabled in demo mode.'
& $module { Show-AhmUserLookupWindow }
$lookup = $ui.Lookup
Assert ($null -ne $lookup -and $lookup.Window.IsVisible) 'Find user window did not open.'
if ($lookup) {
    $lookup.Window.Left = -20000; $lookup.Window.Top = -20000
    & $module { Start-AhmUserLookup -Query 'user003@contoso.example' }
    $lookup.Window.UpdateLayout()
    Assert ($lookup.ResultPanel.Visibility -eq 'Visible') 'Lookup result panel did not appear.'
    Assert ($lookup.VerdictText.Text -match 'problem') "Lookup verdict is '$($lookup.VerdictText.Text)'."
    Assert (@($lookup.CheckList.ItemsSource)[0].Title -eq 'Not in the desktop application group') 'Lookup should flag the demo user who is not in the application group.'
    & $module { Start-AhmUserLookup -Query 'Anna' }
    Assert ($lookup.CandidatePanel.Visibility -eq 'Visible') 'Several matches should show the candidate list.'
    & $module { Start-AhmUserLookup -Query 'user002@contoso.example' }
    $lookupRows = @($lookup.HostList.ItemsSource)
    Assert ($lookupRows.Count -eq 2) "user002 should have 2 desktops, found $($lookupRows.Count)."
    $inPool = $lookupRows | Where-Object LookupPoolName -eq 'hp-demo-personal' | Select-Object -First 1
    & $module { param($Row) Show-AhmHostInGrid -Row $Row } $inPool
    Assert ($ui.HostGrid.SelectedItem.HostName -eq $inPool.HostName) 'Show in grid did not select the host.'
    Assert ((& $module { param($R) Format-AhmLookupText -Result $R } $lookup.Result) -match 'Assigned in more than one host pool') 'Copied lookup text is missing a check.'
    if ($ScreenshotPath) {
        $lookup.Window.UpdateLayout()
        $lookupShot = [IO.Path]::ChangeExtension($ScreenshotPath, $null).TrimEnd('.') + '-lookup.png'
        $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new([int]$lookup.Window.ActualWidth, [int]$lookup.Window.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
        $bitmap.Render($lookup.Window.Content)
        $encoder = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
        $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $stream = [IO.File]::Create($lookupShot)
        try { $encoder.Save($stream) } finally { $stream.Dispose() }
    }
    # Click the button rather than calling Window.Close() directly, so a Close button that silently
    # does nothing (IsCancel has no effect on a window shown with .Show(), not .ShowDialog()) is caught.
    $lookup.CloseButton.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    Assert ($null -eq $ui.Lookup) 'Closing the Find user window should clear its state.'
}

# Log Analytics and Intune: demo rows carry connection history and Intune status for the grid columns.
Assert (@($ui.Rows | Where-Object ConnectionText).Count -gt 0) 'No demo row shows a last connection.'
Assert (@($ui.Rows | Where-Object { @($_.Findings).Id -contains 'ConnectionFailing' }).Count -eq 2) 'Demo should show two hosts whose last connection failed.'
Assert (@($ui.Rows | Where-Object IntuneText).Count -eq $ui.Rows.Count) 'Every demo row should show an Intune status.'

# Hibernation: a hibernated VM is deallocated by design, so it shows as "hibernated" (not plain
# "deallocated") and is an Info finding only — never the Critical NoStartOnConnect problem.
$hibernatedRow = $rows | Where-Object IsHibernated | Select-Object -First 1
Assert ($null -ne $hibernatedRow) 'Expected a demo host that is hibernated.'
if ($hibernatedRow) {
    Assert ($hibernatedRow.PowerStateLabel -eq 'hibernated') "Hibernated row shows power '$($hibernatedRow.PowerStateLabel)'."
    Assert ($hibernatedRow.PowerState -eq 'deallocated') "Hibernated row's raw PowerState should stay 'deallocated', shows '$($hibernatedRow.PowerState)'."
    Assert (@($hibernatedRow.Findings).Id -contains 'VmHibernated') 'Hibernated row should carry the VmHibernated finding.'
    Assert ($hibernatedRow.State -notin 'Critical', 'Warning') "Hibernation alone should not make a host $($hibernatedRow.State)."
}

# Agent updates: the dialog shows the demo schedule, flags an invalid one, and saves in demo mode only.
Assert ($ui.AgentUpdateButton.IsEnabled) 'Agent updates button should be enabled once a pool is loaded.'
$ui.DemoAgentUpdate = & $module { Get-AhmDemoAgentUpdate }
$agentWindow = & $module { param($P, $S) Open-AhmAgentUpdateDialog -HostPool $P -Setting $S -NoShow } $ui.Snapshot.HostPool $ui.DemoAgentUpdate
$agent = $ui.AgentUpdate
$agentWindow.Left = -20000; $agentWindow.Top = -20000; $agentWindow.Show()
Assert ($agent.CurrentText.Text -match 'Saturday 02:00') "Agent update shows '$($agent.CurrentText.Text)'."
Assert (-not $agent.SaveButton.IsEnabled) 'Save should be disabled until something changes.'
if ($ScreenshotPath) {
    $agentWindow.UpdateLayout()
    $agentShot = [IO.Path]::ChangeExtension($ScreenshotPath, $null).TrimEnd('.') + '-agent.png'
    $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new([int]$agentWindow.ActualWidth, [int]$agentWindow.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($agentWindow.Content)
    $encoder = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($agentShot)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}
$agent.Day2Combo.SelectedItem = 'Saturday'
Assert (-not $agent.SaveButton.IsEnabled -and $agent.MessageText.Text -match 'are the same') 'Two identical windows should be refused.'
$agent.Window2Check.IsChecked = $false
Assert ($agent.SaveButton.IsEnabled) 'Save should be enabled after dropping the second window.'
$agent.DryRunCheck.IsChecked = $false
& $module { Save-AhmAgentUpdate -NoConfirm }
Assert (@($ui.DemoAgentUpdate.Windows).Count -eq 1 -and $agent.MessageText.Text -match 'Demo mode') 'Demo save did not keep the new schedule.'
$agentWindow.Close()
Assert ($null -eq $ui.AgentUpdate) 'Closing the dialog should clear its state.'

# Reports: Export is enabled, and the visible (filtered) rows export as HTML and CSV with no Azure calls.
Assert ($ui.ExportButton.IsEnabled) 'Export button should be enabled once rows are loaded.'
$ui.StateFilterCombo.SelectedIndex = 1   # Not ready
$visibleRows = @($ui.View | ForEach-Object { $_ })
$filterText = & $module { Get-AhmGridFilterText }
Assert ($filterText -eq 'shown: Not ready') "Filter text is '$filterText'."
$reportBase = Join-Path ([IO.Path]::GetTempPath()) "ahm-smoke-report-$([guid]::NewGuid())"
$htmlFile = Export-AhmReport -HostPool $ui.Snapshot.HostPool -Rows $visibleRows -AllRows @($ui.Rows) -Path "$reportBase.html" -FilterText $filterText -Operator 'demo mode' -SnapshotTime $ui.Snapshot.TakenAt -Settings $ui.Settings -NoAudit
$csvFile = Export-AhmReport -HostPool $ui.Snapshot.HostPool -Rows $visibleRows -Path "$reportBase.csv" -Settings $ui.Settings -NoAudit
Assert ((Get-Content -LiteralPath $htmlFile.FullName -Raw) -match "Hosts in this report: $($visibleRows.Count) of $($rows.Count)") 'HTML report does not describe the filtered rows.'
Assert (@(Import-Csv -LiteralPath $csvFile.FullName).Count -eq $visibleRows.Count) 'CSV row count does not match the visible rows.'
if ($ScreenshotPath) { Copy-Item -LiteralPath $htmlFile.FullName -Destination ([IO.Path]::ChangeExtension($ScreenshotPath, $null).TrimEnd('.') + '-report.html') }
Remove-Item "$reportBase.*" -ErrorAction SilentlyContinue
$ui.StateFilterCombo.SelectedIndex = 0

if ($ScreenshotPath) {
    $window.Left = 0; $window.Top = 0
    $window.UpdateLayout()
    $ui.HostGrid.SelectedItem = $diskRow
    $ui.HostGrid.ScrollIntoView($diskRow)
    $window.UpdateLayout()
    $width = [int]$window.ActualWidth; $height = [int]$window.ActualHeight
    $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($width, $height, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($window.Content)
    $encoder = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($ScreenshotPath)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}

# A post-fix re-check still waiting when the window closes must not fire later (finding 9).
& $module { param($Row) Start-AhmDelayedDeepScan -Rows @($Row) } $diskRow
$delayed = @($ui.DelayedDeepTimers)
Assert ($delayed.Count -eq 1 -and $delayed[0].IsEnabled) 'The delayed re-check timer was not tracked or not started.'

# Right-click "Refresh status": re-checks the selected host (last, since in demo mode it replaces
# every row with brand-new objects, which would make $diskRow stale for anything checked afterward).
$ui.HostGrid.SelectedItem = $diskRow
& $module { Start-AhmRefreshSelectedRow }
# A full pool refresh, then (since $diskRow already had a deep check) a fresh deep check of just this
# host, whose own finishing status overwrites the refresh's — either is fine, as long as one ran.
Assert ($ui.StatusText.Text -match 'Checked \d+ session hosts|Demo deep check of \d+ host') "Refresh status should have re-checked the pool; status text is '$($ui.StatusText.Text)'."

$window.Close()
Assert ($ui.Closed) 'Closing the main window did not mark it closed.'
Assert (-not $delayed[0].IsEnabled) 'The delayed re-check timer still runs after the main window closed.'
Assert ($ui.DelayedDeepTimers.Count -eq 0) 'Delayed re-check timers were not cleared when the window closed.'
Remove-Item $env:AHM_SETTINGS_PATH -ErrorAction SilentlyContinue
Remove-Item $env:AHM_AUDIT_PATH -Recurse -ErrorAction SilentlyContinue

if ($failures.Count) {
    $failures | ForEach-Object { Write-Host "FAIL: $_" -ForegroundColor Red }
    exit 1
}
Write-Host "UI smoke test passed ($($rows.Count) demo rows)." -ForegroundColor Green
exit 0
