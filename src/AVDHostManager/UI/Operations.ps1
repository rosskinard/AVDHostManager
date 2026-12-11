# A persistent, non-modal window listing every fix and deep-check run currently queued or in
# progress. "Several operations run at once" (round 4's design change, MainWindow.ps1's
# $ui.FixRuns/$ui.DeepRuns) still shares one background queue, so Azure calls themselves stay
# sequential; this window is the one place to see everything that is going on at once, since the
# status bar only ever shows whichever single job is actively running on that queue. One window,
# not one per run: it refreshes itself while open and the person decides when to look at it, same as
# the existing "Find user" window.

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

function Get-AhmOperationsList {
    <#
    .SYNOPSIS
    Every fix/deep-check run currently queued or in progress, worst-waiting-longest first, for the
    Operations window.
    #>
    [CmdletBinding()]
    param([datetime] $Now = [datetime]::UtcNow)
    $ui = $script:Ui
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($run in @($ui.FixRuns.Values)) {
        $progress = if ($run.Progress) { "$($run.Progress.Done) of $($run.Progress.Total) in this batch" } else { 'Starting…' }
        $verb = if ($run.Options.DryRun) { 'Dry run' } else { 'Fix' }
        $items.Add([pscustomobject]@{
                Kind         = 'Fix'
                Description  = "$verb — $($run.HostPool.Name) ($($run.TotalHosts) host$(if ($run.TotalHosts -ne 1) { 's' }))"
                ProgressText = $progress
                Elapsed      = Format-AhmDuration ($Now - $run.StartedAt)
                StartedAt    = $run.StartedAt
            })
    }
    foreach ($run in @($ui.DeepRuns.Values)) {
        $progress = if ($run.Progress) { "$($run.Progress.Done) of $($run.Progress.Total) hosts" } else { 'Starting…' }
        $items.Add([pscustomobject]@{
                Kind         = 'Deep check'
                Description  = "Deep check ($($run.Progress.Total) host$(if ($run.Progress.Total -ne 1) { 's' }))"
                ProgressText = $progress
                Elapsed      = Format-AhmDuration ($Now - $run.StartedAt)
                StartedAt    = $run.StartedAt
            })
    }
    @($items | Sort-Object StartedAt)
}

function Update-AhmOperationsWindow {
    $ui = $script:Ui
    $op = $ui.Operations
    if (-not $op -or -not $op.Window.IsVisible) { return }
    $items = @(Get-AhmOperationsList)
    $op.Grid.ItemsSource = $items
    $op.EmptyText.Visibility = if ($items.Count) { 'Collapsed' } else { 'Visible' }
    $op.Window.Title = if ($items.Count) { "Operations ($($items.Count) running)" } else { 'Operations' }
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
        Title="Operations" Width="640" Height="360" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="CanResizeWithGrip">
  <DockPanel Margin="14">
    <TextBlock DockPanel.Dock="Top" TextWrapping="Wrap" Foreground="#374151" Margin="0,0,0,8"
               Text="Every fix and deep check currently queued or running. Azure calls still go out one at a time, in the order they were started; this just shows all of them, not only whichever one is active right now."/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="CloseButton" Content="Close" Padding="14,4"/>
    </StackPanel>
    <TextBlock x:Name="EmptyText" Text="Nothing is running or queued." Foreground="#6B7280" Margin="0,20,0,0" HorizontalAlignment="Center"/>
    <DataGrid x:Name="OperationsGrid" AutoGenerateColumns="False" IsReadOnly="True" HeadersVisibility="Column"
              GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#EEF0F3" CanUserAddRows="False" Background="White">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Kind" Binding="{Binding Kind}" Width="90"/>
        <DataGridTextColumn Header="What" Binding="{Binding Description}" Width="*" MinWidth="220"/>
        <DataGridTextColumn Header="Progress" Binding="{Binding ProgressText}" Width="170"/>
        <DataGridTextColumn Header="Elapsed" Binding="{Binding Elapsed}" Width="70"/>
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
