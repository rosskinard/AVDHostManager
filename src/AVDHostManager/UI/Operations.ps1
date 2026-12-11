# A persistent, non-modal window listing every operation — a fix, a deep check, or anything else run
# through Invoke-AhmBackground/Invoke-AhmRemediation — queued, running, or already finished.
# "Several operations run at once" (round 4's design change, MainWindow.ps1's $ui.FixRuns/$ui.DeepRuns)
# still shares one background queue, so Azure calls themselves stay strictly sequential; this window is
# the one place to see everything going on (or waiting its turn), since the status bar only ever shows
# whichever single job is actively running on that queue right now. History survives the run itself:
# once a fix or deep check finishes, its FixRuns/DeepRuns entry is removed (Complete-AhmFixRun), so
# finished work comes from the audit log instead (Audit/Audit.ps1's local, persisted trail — already
# written once per host per operation; this window just reads it back) rather than disappearing the
# moment it is done. One window, not one per run: it refreshes itself while open and the person decides
# when to look at it, same as the existing "Find user" window.

function Format-AhmDuration {
    <#
    .SYNOPSIS
    A TimeSpan as "12s" or "3m 05s", for the Operations window and anywhere else that shows how long
    something has been running.
    #>
    param([timespan] $Duration)
    $seconds = [int][math]::Floor($Duration.TotalSeconds)
    if ($seconds -lt 0) { $seconds = 0 }
    if ($seconds -ge 60) { "{0}m {1:D2}s" -f [int][math]::Floor($seconds / 60), ($seconds % 60) } else { "${seconds}s" }
}

function Get-AhmOperationsTargetText {
    <#
    .SYNOPSIS
    VM names for the Operations window's "Target" column: all of them when there are few, otherwise
    the first three and a count, so one operation across 300 hosts doesn't make the column unreadable.
    #>
    param([string[]] $Names)
    $names = @($Names | Where-Object { $_ })
    if ($names.Count -le 3) { return ($names -join ', ') }
    "$($names[0..2] -join ', ') and $($names.Count - 3) more"
}

function Get-AhmAuditActionName {
    <#
    .SYNOPSIS
    A friendly name for an audit entry's action: most are remediation ids (Get-AhmRemediationDefinition
    has the catalogue name); a few things outside the remediation engine audit themselves too (a deep
    check, a host pool's agent update schedule). Falls back to the raw action id for anything else, so
    a new audited action elsewhere in the tool still shows as something rather than erroring here.
    #>
    param([string] $Action)
    switch ($Action) {
        'DeepCheck' { return 'Deep check' }
        'AgentUpdateWindow' { return 'Agent update schedule' }
    }
    try { (Get-AhmRemediationDefinition $Action).Name } catch { $Action }
}

function Get-AhmLiveOperationStatus {
    <#
    .SYNOPSIS
    "Running — 2 of 5" for whichever run Invoke-AhmBackground's queue is actually executing right now;
    "Queued" for every other FixRun/DeepRun, which exist (so Start-AhmFix/Start-AhmDeepScan could
    return immediately) but have not reached the front of that queue yet.
    #>
    param([Parameter(Mandatory)] [string] $Kind, [Parameter(Mandatory)] [string] $RunId, $Run)
    $ui = $script:Ui
    $isActive = $ui.Current -and $ui.Current.Kind -eq $Kind -and [string]$ui.Current.Tag -eq $RunId
    if (-not $isActive) { return 'Queued' }
    if ($Run.Progress) { return "Running — $($Run.Progress.Done) of $($Run.Progress.Total)" }
    'Running'
}

function Get-AhmLiveOperations {
    <#
    .SYNOPSIS
    Every FixRun/DeepRun that exists right now, queued or running — not yet in the audit log, since
    that is only written once each one finishes.
    #>
    [CmdletBinding()]
    param([datetime] $Now = [datetime]::UtcNow)
    $ui = $script:Ui
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $ui.FixRuns.GetEnumerator()) {
        $run = $entry.Value
        if ($run.Index -ge $run.Batches.Count) { continue }   # between its last batch finishing and Complete-AhmFixRun removing it
        $batch = $run.Batches[$run.Index]
        $target = Get-AhmOperationsTargetText -Names @($batch.Items | ForEach-Object { $_.Row.VmName })
        $waveText = if ($batch.WaveCount -gt 1) { " (wave $($batch.Wave) of $($batch.WaveCount))" } else { '' }
        $verb = if ($run.Options.DryRun) { "Dry run: $($batch.Name)" } else { $batch.Name }
        $items.Add([pscustomobject]@{
                Operation = "$verb$waveText"
                Target    = $target
                Status    = Get-AhmLiveOperationStatus -Kind 'Fix' -RunId $entry.Key -Run $run
                StartedAt = $run.StartedAt
                Started   = $run.StartedAt.ToLocalTime().ToString('T')
                Finished  = ''
                Result    = "Running $(Format-AhmDuration ($Now - $run.StartedAt))."
            })
    }
    foreach ($entry in $ui.DeepRuns.GetEnumerator()) {
        $run = $entry.Value
        $target = Get-AhmOperationsTargetText -Names @($run.VmNames)
        $items.Add([pscustomobject]@{
                Operation = 'Deep check'
                Target    = $target
                Status    = Get-AhmLiveOperationStatus -Kind 'DeepScan' -RunId $entry.Key -Run $run
                StartedAt = $run.StartedAt
                Started   = $run.StartedAt.ToLocalTime().ToString('T')
                Finished  = ''
                Result    = "Running $(Format-AhmDuration ($Now - $run.StartedAt))."
            })
    }
    $items
}

function Get-AhmOperationsHistory {
    <#
    .SYNOPSIS
    Finished operations, from the local audit log (Audit/Audit.ps1) — already written once per host
    per operation, so this is read-only here, not a second store to keep in sync.
    #>
    [CmdletBinding()]
    param([int] $Last = 150)
    foreach ($entry in @(Get-AhmAuditEntry -Last $Last)) {
        $finished = try { [datetime]$entry.time } catch { $null }
        $started = try { [datetime]$entry.startedAt } catch { $finished }   # entries written before this field existed
        [pscustomobject]@{
            Operation = Get-AhmAuditActionName -Action ([string]$entry.action)
            Target    = [string]$entry.target
            Status    = [string]$entry.outcome
            StartedAt = if ($started) { $started } else { [datetime]::MinValue }
            Started   = if ($started) { $started.ToLocalTime().ToString('T') } else { '' }
            Finished  = if ($finished) { $finished.ToLocalTime().ToString('T') } else { '' }
            Result    = [string]$entry.message
        }
    }
}

function Get-AhmOperationsList {
    <#
    .SYNOPSIS
    Every operation worth showing in the Operations window, newest-started first: everything currently
    queued or running, plus recent history from the local audit log.
    #>
    [CmdletBinding()]
    param([datetime] $Now = [datetime]::UtcNow, [int] $HistoryLast = 150)
    $items = @(Get-AhmLiveOperations -Now $Now) + @(Get-AhmOperationsHistory -Last $HistoryLast)
    @($items | Sort-Object StartedAt -Descending)
}

function Update-AhmOperationsWindow {
    $ui = $script:Ui
    $op = $ui.Operations
    if (-not $op -or -not $op.Window.IsVisible) { return }
    # History (the audit log) only changes when an operation finishes, and reading it means parsing
    # every line of however many months of local JSONL files exist — worth doing far less often than
    # the live rows, which are cheap (in-memory) and need the 500ms refresh to feel live at all.
    $op.Tick = ($op.Tick + 1) % 6
    if ($op.Tick -eq 0 -or -not $op.History) { $op.History = @(Get-AhmOperationsHistory) }
    $items = @(@(Get-AhmLiveOperations) + $op.History | Sort-Object StartedAt -Descending)
    $op.Grid.ItemsSource = $items
    $op.EmptyText.Visibility = if ($items.Count) { 'Collapsed' } else { 'Visible' }
    $running = @($items | Where-Object { $_.Status -like 'Running*' }).Count
    $op.Window.Title = if ($running) { "Operations ($running running)" } else { 'Operations' }
}

function Show-AhmOperationsWindow {
    <#
    .SYNOPSIS
    Opens the Operations window, or brings it to the front if it is already open. Not modal: stays
    open beside the grid and keeps itself current while visible.
    #>
    $ui = $script:Ui
    if ($ui.Operations -and $ui.Operations.Window.IsVisible) {
        $ui.Operations.Window.Activate()
        return
    }
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Operations" Width="860" Height="420" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="CanResizeWithGrip">
  <DockPanel Margin="14">
    <TextBlock DockPanel.Dock="Top" TextWrapping="Wrap" Foreground="#374151" Margin="0,0,0,8"
               Text="Every operation, queued, running or finished. Azure calls still go out one at a time, in the order they were started, even when several operations are tracked here at once; finished ones come from the local audit log, so they stay listed after this window (and the app) closes and reopens."/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="CloseButton" Content="Close" Padding="14,4"/>
    </StackPanel>
    <TextBlock x:Name="EmptyText" Text="Nothing is running, queued, or in the audit log yet." Foreground="#6B7280" Margin="0,20,0,0" HorizontalAlignment="Center"/>
    <DataGrid x:Name="OperationsGrid" AutoGenerateColumns="False" IsReadOnly="True" HeadersVisibility="Column"
              GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#EEF0F3" CanUserAddRows="False" Background="White">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Started" Binding="{Binding Started}" Width="80"/>
        <DataGridTextColumn Header="Target" Binding="{Binding Target}" Width="190"/>
        <DataGridTextColumn Header="Operation" Binding="{Binding Operation}" Width="170"/>
        <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="130"/>
        <DataGridTextColumn Header="Finished" Binding="{Binding Finished}" Width="80"/>
        <DataGridTextColumn Header="Result" Binding="{Binding Result}" Width="*" MinWidth="160"/>
      </DataGrid.Columns>
    </DataGrid>
  </DockPanel>
</Window>
'@
    $window = New-AhmDialog -Xaml $xaml -Owner $ui.Window
    $op = @{
        Window    = $window
        Grid      = $window.FindName('OperationsGrid')
        EmptyText = $window.FindName('EmptyText')
        Timer     = $null
        Tick      = 0
        History   = $null
    }
    $window.FindName('CloseButton').Add_Click({ [System.Windows.Window]::GetWindow($this).Close() })

    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds(500)
    $timer.Add_Tick({ Update-AhmOperationsWindow })
    $op.Timer = $timer
    $ui.Operations = $op
    $window.Add_Closed({
            if ($script:Ui.Operations) { $script:Ui.Operations.Timer.Stop() }
            $script:Ui.Operations = $null
        })

    $timer.Start()
    Update-AhmOperationsWindow
    $window.Show()
}
