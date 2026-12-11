# Main window. All window state lives in $script:Ui so event handlers (which run later, on the UI
# thread, outside the function that created them) can reach it.

$script:AhmControlNames = @(
    'AccountText', 'DeviceCodeCheck', 'SignInButton', 'TenantButton',
    'HostPoolCombo', 'ShowPooledCheck', 'RefreshButton', 'AutoRefreshCheck', 'SearchBox', 'StateFilterCombo', 'FindUserButton', 'DeepCheckButton', 'FixButton', 'ExportButton', 'AgentUpdateButton', 'IntuneButton', 'AuditButton', 'OperationsButton',
    'TotalText', 'CriticalText', 'WarningText', 'OkText', 'SnapshotText',
    'HostGrid', 'DetailEmptyText', 'DetailContent', 'BusyBar', 'StatusText', 'ElapsedText',
    'FilterPopup', 'FilterTitleText', 'FilterClearButton', 'FilterApplyButton', 'FilterSelectAllCheck', 'FilterValueList',
    'OpenInPortalButton', 'CopyCellMenuItem', 'CopySummaryMenuItem', 'RefreshStatusMenuItem'
)

function Initialize-AhmWpf {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
}

function New-AhmMainWindow {
    <#
    .SYNOPSIS
    Builds the main window and wires its events without showing it. Returns the UI state table.
    #>
    [CmdletBinding()]
    param([switch] $Demo)
    Initialize-AhmWpf
    $xaml = Get-Content -LiteralPath (Join-Path $script:ModuleRoot 'UI/MainWindow.xaml') -Raw
    $window = [System.Windows.Markup.XamlReader]::Parse($xaml)

    $ui = @{
        Window       = $window
        Demo         = [bool]$Demo
        Settings     = Get-AhmSettings
        Rows         = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
        Queue        = [System.Collections.Generic.Queue[hashtable]]::new()
        Current      = $null
        Runspace     = $null
        Tenants      = @()
        AllHostPools = @()
        Snapshot     = $null
        DeepResults  = @{}
        Access       = $null
        Lookup       = $null
        Operations   = $null
        PendingSelect = $null
        AgentUpdate  = $null
        AgentUpdatePool = $null
        DemoAgentUpdate = $null
        ColumnFilters = @{}   # row-property name -> HashSet of values to show; absent = no filter
        FilterProperty = $null   # which column the open filter popup is editing
        FilterButton   = $null   # that column's header button, so its glyph can show active/not
        LatestAgentVersion   = $null   # Microsoft's current Production release, once Start-AhmAgentVersionCheck finds it
        AgentVersionCheckJob = $null
        AgentVersionCheckTimer = $null
        # 30 s post-fix re-check timers still waiting; Close-AhmMainWindow stops them so none fires
        # (and starts Run Command on Azure) after the window is gone.
        DelayedDeepTimers = [System.Collections.Generic.List[object]]::new()
        Closed = $false
        # Keyed by a run id (not a single field): several fixes/deep checks can be started without
        # waiting for an earlier one to finish. The shared background runspace still runs one Azure
        # call at a time regardless (Invoke-AhmBackground's own queue), in the order they were started;
        # this only lets the operator queue the next one instead of being blocked from starting it.
        FixRuns  = [System.Collections.Generic.Dictionary[string, hashtable]]::new()
        DeepRuns = [System.Collections.Generic.Dictionary[string, hashtable]]::new()
        # The DataGridCell under the cursor when the grid's context menu was opened; right-clicking
        # does not move the grid's own current cell, so "Copy cell" has nothing else to go on.
        RightClickedCell = $null
    }
    foreach ($name in $script:AhmControlNames) {
        $control = $window.FindName($name)
        if (-not $control) { throw "MainWindow.xaml has no control named '$name'." }
        $ui[$name] = $control
    }
    $script:Ui = $ui

    $ui.HostGrid.ItemsSource = $ui.Rows
    $ui.View = [System.Windows.Data.CollectionViewSource]::GetDefaultView($ui.Rows)
    $ui.View.Filter = [Predicate[object]] { param($row) Test-AhmRowVisible -Row $row }

    $ui.DeviceCodeCheck.IsChecked = [bool]$ui.Settings.SignIn.UseDeviceCode
    $ui.ShowPooledCheck.IsChecked = [bool]$ui.Settings.ShowPooledHostPools
    $ui.AutoRefreshCheck.IsChecked = [bool]$ui.Settings.AutoRefreshEnabled
    $ui.AutoRefreshCheck.Content = "Auto-refresh every $($ui.Settings.AutoRefreshMinutes) min"

    $ui.JobTimer = [System.Windows.Threading.DispatcherTimer]::new()
    $ui.JobTimer.Interval = [timespan]::FromMilliseconds(200)
    $ui.JobTimer.Add_Tick({ Update-AhmBackgroundJob })

    $ui.RefreshTimer = [System.Windows.Threading.DispatcherTimer]::new()
    $ui.RefreshTimer.Interval = [timespan]::FromMinutes([math]::Max(1, [int]$ui.Settings.AutoRefreshMinutes))
    $ui.RefreshTimer.Add_Tick({ if (-not $script:Ui.Current) { Start-AhmRefresh } })

    $ui.SignInButton.Add_Click({ Start-AhmSignIn })
    $ui.TenantButton.Add_Click({ Select-AhmTenantInteractive })
    $ui.HostPoolCombo.Add_SelectionChanged({ Select-AhmHostPool })
    $ui.ShowPooledCheck.Add_Click({
            $script:Ui.Settings.ShowPooledHostPools = [bool]$script:Ui.ShowPooledCheck.IsChecked
            Update-AhmHostPoolList
        })
    $ui.RefreshButton.Add_Click({ Start-AhmRefresh })
    $ui.AutoRefreshCheck.Add_Click({
            $script:Ui.Settings.AutoRefreshEnabled = [bool]$script:Ui.AutoRefreshCheck.IsChecked
            Update-AhmAutoRefresh
        })
    $ui.SearchBox.Add_TextChanged({ $script:Ui.View.Refresh(); Update-AhmSummary })
    $ui.StateFilterCombo.Add_SelectionChanged({ if ($script:Ui.View) { $script:Ui.View.Refresh(); Update-AhmSummary } })
    $ui.HostGrid.Add_SelectionChanged({ Update-AhmDetail; Update-AhmFixButton })
    $ui.FixButton.Add_Click({ Start-AhmFixSelected })
    $ui.DeepCheckButton.Add_Click({ Start-AhmDeepCheckSelected })
    $ui.AuditButton.Add_Click({ Open-AhmAuditFolder })
    $ui.OperationsButton.Add_Click({ Show-AhmOperationsWindow })
    $ui.OpenInPortalButton.Add_Click({ Open-AhmVmInPortal -Row $script:Ui.HostGrid.SelectedItem })
    # Right-click doesn't move the grid's own selection or current cell on its own; without this, the
    # context menu's "Copy cell" would act on whatever was already selected (or nothing), not the cell
    # actually under the cursor.
    $ui.HostGrid.AddHandler([System.Windows.Controls.DataGrid]::PreviewMouseRightButtonDownEvent, [System.Windows.Input.MouseButtonEventHandler] {
            param($sender, $e)
            $element = $e.OriginalSource -as [System.Windows.DependencyObject]
            while ($element -and -not ($element -is [System.Windows.Controls.DataGridCell])) { $element = [System.Windows.Media.VisualTreeHelper]::GetParent($element) }
            $script:Ui.RightClickedCell = $element
            if ($element -and $element.DataContext) { $sender.SelectedItem = $element.DataContext }
        })
    $ui.CopyCellMenuItem.Add_Click({ Copy-AhmCellToClipboard })
    $ui.CopySummaryMenuItem.Add_Click({ Copy-AhmMachineSummaryToClipboard -Row $script:Ui.HostGrid.SelectedItem })
    $ui.RefreshStatusMenuItem.Add_Click({ Start-AhmRefreshSelectedRow })
    $ui.FindUserButton.Add_Click({ Show-AhmUserLookupWindow })
    $ui.ExportButton.Add_Click({ Save-AhmReportInteractive })
    $ui.AgentUpdateButton.Add_Click({ Show-AhmAgentUpdateWindow })
    $ui.IntuneButton.Add_Click({ Start-AhmIntuneSignIn })
    # Fix buttons inside the detail pane are generated by a template; catch their clicks here.
    $ui.DetailContent.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($sender, $e)
            $remediation = $e.OriginalSource.DataContext
            $row = $script:Ui.HostGrid.SelectedItem
            if ($row -and $remediation -and $remediation.PSObject.Properties['FindingId']) {
                Start-AhmFix -Rows @($row) -RemediationId $remediation.Id
            }
        })
    # Column filter ▾ buttons live in the static column headers (not a per-row template), tagged with
    # the row property they filter on. Wired directly on each button, not caught via AddHandler on an
    # ancestor: DataGridColumnHeader is itself a ButtonBase, and sorting is restored on these columns
    # (CanUserSort=True) now that filtering works alongside it, so a click on the ▾ button must mark
    # the event Handled here, at the button itself — the first point in the bubble route — or the
    # header's own class handler (closer to the button than any ancestor-level handler could intercept
    # it) would also treat the same click as "sort this column".
    foreach ($column in $ui.HostGrid.Columns) {
        $filterButton = @($column.Header.Children | Where-Object { $_ -is [System.Windows.Controls.Button] -and $_.Tag })[0]
        if (-not $filterButton) { continue }
        $filterButton.Add_Click({
                param($sender, $e)
                $e.Handled = $true
                Show-AhmColumnFilterPopup -Property ([string]$sender.Tag) -Button $sender
            })
    }
    $ui.FilterApplyButton.Add_Click({ Confirm-AhmColumnFilter })
    $ui.FilterClearButton.Add_Click({ Clear-AhmColumnFilter })
    $ui.FilterSelectAllCheck.Add_Click({
            $ui = $script:Ui
            $state = [bool]$ui.FilterSelectAllCheck.IsChecked
            foreach ($item in @($ui.FilterValueList.ItemsSource)) { $item.Checked = $state }
            $ui.FilterValueList.Items.Refresh()
        })
    $window.Add_Closed({ Close-AhmMainWindow })

    if ($ui.Demo) { Initialize-AhmDemoMode }
    else { Start-AhmAgentVersionCheck }
    $ui
}

function Start-AhmAgentVersionCheck {
    <#
    .SYNOPSIS
    Once per launch, not per refresh: reads Microsoft's current Production agent version in the
    background, so later refreshes can offer "Upgrade agent" instead of the pool-relative check.
    Silent on failure (no internet from this machine, the docs page changed, or turned off in
    settings) — rows just keep showing the pool-relative AgentVersionBehind check instead.

    Deliberately NOT routed through Invoke-AhmBackground/the shared job queue: that queue runs one job
    at a time and Set-AhmBusy disables Sign in and Refresh while a job runs, which would make this
    unrelated, best-effort startup check able to delay the one thing the operator actually wants to do
    first. This gets its own runspace and a short-lived timer instead, touching no shared UI state
    until (if ever) it succeeds.
    #>
    $ui = $script:Ui
    if (-not $ui.Settings.AgentDownload.VersionCheckEnabled) { return }
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $iss.ImportPSModule((Join-Path $script:ModuleRoot 'AVDHostManager.psd1'))
    $runspace = [runspacefactory]::CreateRunspace($iss)
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    $null = $ps.AddScript('param($Url) Get-AhmLatestAgentVersion -Url $Url').AddParameter('Url', $ui.Settings.AgentDownload.VersionCheckUrl)
    $ui.AgentVersionCheckJob = @{ PowerShell = $ps; Runspace = $runspace; Handle = $ps.BeginInvoke() }
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds(500)
    $timer.Add_Tick({ Update-AhmAgentVersionCheck })
    $ui.AgentVersionCheckTimer = $timer
    $timer.Start()
}

function Update-AhmAgentVersionCheck {
    $ui = $script:Ui
    $job = $ui.AgentVersionCheckJob
    if (-not $job -or -not $job.Handle.IsCompleted) { return }
    $ui.AgentVersionCheckTimer.Stop()
    try {
        $output = @($job.PowerShell.EndInvoke($job.Handle))
        $version = $output | Select-Object -First 1
        if ($version) { $ui.LatestAgentVersion = [version] $version }
    }
    catch { }   # best effort: the pool-relative check stays the fallback
    finally {
        $job.PowerShell.Dispose()
        $job.Runspace.Dispose()
        $ui.AgentVersionCheckJob = $null
    }
}

function Show-AhmMainWindow {
    <#
    .SYNOPSIS
    Opens AVD Host Manager. -Demo shows sample data without signing in.
    #>
    [CmdletBinding()]
    param([switch] $Demo)
    $ui = New-AhmMainWindow -Demo:$Demo
    $null = $ui.Window.ShowDialog()
}

function Close-AhmMainWindow {
    $ui = $script:Ui
    if (-not $ui) { return }
    $ui.Closed = $true
    foreach ($delayed in @($ui.DelayedDeepTimers)) { $delayed.Stop() }
    $ui.DelayedDeepTimers.Clear()
    if ($ui.Operations) { $ui.Operations.Timer.Stop() }
    $ui.JobTimer.Stop()
    $ui.RefreshTimer.Stop()
    if (-not $ui.Demo) {
        try { Save-AhmSettings -Settings $ui.Settings } catch { Write-Warning "Settings were not saved: $_" }
    }
    if ($ui.Current) { try { $ui.Current.PowerShell.Stop() } catch { } }
    if ($ui.Runspace) { $ui.Runspace.Dispose() }
    if ($ui.AgentVersionCheckTimer) { $ui.AgentVersionCheckTimer.Stop() }
    if ($ui.AgentVersionCheckJob) {
        try { $ui.AgentVersionCheckJob.PowerShell.Stop() } catch { }
        try { $ui.AgentVersionCheckJob.Runspace.Dispose() } catch { }
    }
}

# --- Background work ---------------------------------------------------------------------------
# Azure calls run one at a time on a single background runspace that has this module loaded.
# A DispatcherTimer polls for completion so results are handled on the UI thread.

function Start-AhmBackgroundRunspace {
    $ui = $script:Ui
    if ($ui.Runspace) { return }
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $iss.ImportPSModule((Join-Path $script:ModuleRoot 'AVDHostManager.psd1'))
    $runspace = [runspacefactory]::CreateRunspace($iss)
    $runspace.Open()
    $ui.Runspace = $runspace
}

function Invoke-AhmBackground {
    param(
        [Parameter(Mandatory)] [string] $Kind,
        [Parameter(Mandatory)] [scriptblock] $ScriptBlock,
        [hashtable] $Parameters = @{},
        [string] $Status = 'Working…',
        [scriptblock] $OnComplete,
        [scriptblock] $OnWarning,
        [scriptblock] $OnTick,
        # Passed back as OnTick/OnComplete's own last argument (see Update-AhmBackgroundJob) — a run
        # id for callers that need to know which of several concurrent runs this job belongs to,
        # without the handler scriptblock needing to capture anything from its defining function.
        $Tag
    )
    $script:Ui.Queue.Enqueue(@{
            Kind = $Kind; ScriptBlock = $ScriptBlock; Parameters = $Parameters; Status = $Status
            OnComplete = $OnComplete; OnWarning = $OnWarning; OnTick = $OnTick; Tag = $Tag
        })
    Start-AhmNextJob
}

function Test-AhmJobPending {
    param([Parameter(Mandatory)] [string] $Kind)
    $ui = $script:Ui
    if ($ui.Current -and $ui.Current.Kind -eq $Kind) { return $true }
    foreach ($job in $ui.Queue) { if ($job.Kind -eq $Kind) { return $true } }
    $false
}

function Start-AhmNextJob {
    $ui = $script:Ui
    if ($ui.Current -or $ui.Queue.Count -eq 0) { return }
    try { Start-AhmBackgroundRunspace }
    catch {
        $ui.Queue.Clear()
        Show-AhmError "The background worker could not start: $($_.Exception.Message)"
        return
    }
    $job = $ui.Queue.Dequeue()
    $ps = [powershell]::Create()
    $ps.Runspace = $ui.Runspace
    $null = $ps.AddScript($job.ScriptBlock.ToString())
    if ($job.Parameters.Count) { $null = $ps.AddParameters($job.Parameters) }
    $job.PowerShell = $ps
    $job.WarningsSeen = 0
    $job.Handle = $ps.BeginInvoke()
    $job.StartedAt = [datetime]::UtcNow
    $ui.Current = $job
    Set-AhmBusy -Busy $true -Message $job.Status
    $ui.JobTimer.Start()
}

function Update-AhmBackgroundJob {
    $ui = $script:Ui
    $job = $ui.Current
    if (-not $job) { $ui.JobTimer.Stop(); return }
    $ps = $job.PowerShell
    while ($job.WarningsSeen -lt $ps.Streams.Warning.Count) {
        $message = $ps.Streams.Warning[$job.WarningsSeen].Message
        $job.WarningsSeen++
        if ($job.OnWarning) { & $job.OnWarning $message }
    }
    if ($job.OnTick) { try { & $job.OnTick $job.Tag } catch { } }
    $seconds = [int][math]::Floor(([datetime]::UtcNow - $job.StartedAt).TotalSeconds)
    $ui.ElapsedText.Text = if ($seconds -ge 60) { "{0}m {1:D2}s" -f [int][math]::Floor($seconds / 60), ($seconds % 60) } else { "${seconds}s" }
    if (-not $job.Handle.IsCompleted) { return }

    $output = @()
    $failure = $null
    try { $output = @($ps.EndInvoke($job.Handle)) }
    catch {
        $failure = $_.Exception
        while ($failure.InnerException -and $failure -is [System.Management.Automation.MethodInvocationException]) { $failure = $failure.InnerException }
    }
    $errors = @($ps.Streams.Error | ForEach-Object { $_.Exception.Message })
    $ps.Dispose()
    $ui.Current = $null
    Set-AhmBusy -Busy $false

    if ($job.OnComplete) {
        try { & $job.OnComplete $output $failure $errors $job.Tag }
        catch { Show-AhmError "Something went wrong while showing the result: $($_.Exception.Message)" }
    }
    Start-AhmNextJob
    if (-not $ui.Current) { $ui.JobTimer.Stop() }
}

function Set-AhmBusy {
    param([bool] $Busy, [string] $Message)
    $ui = $script:Ui
    $ui.BusyBar.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    $ui.ElapsedText.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    if (-not $Busy) { $ui.ElapsedText.Text = '' }
    if ($Message) { $ui.StatusText.Text = $Message }
    $ui.SignInButton.IsEnabled = -not $Busy -and -not $ui.Demo
    $ui.RefreshButton.IsEnabled = -not $Busy -and $null -ne $ui.HostPoolCombo.SelectedItem
    Update-AhmFixButton
}

function Show-AhmError {
    param([Parameter(Mandatory)] [string] $Message)
    $ui = $script:Ui
    $ui.StatusText.Text = $Message
    $null = [System.Windows.MessageBox]::Show($ui.Window, $Message, 'AVD Host Manager', 'OK', 'Warning')
}

# --- Sign-in and tenant -----------------------------------------------------------------------

function Start-AhmSignIn {
    $ui = $script:Ui
    $useDeviceCode = [bool]$ui.DeviceCodeCheck.IsChecked
    $ui.Settings.SignIn.UseDeviceCode = $useDeviceCode
    $status = if ($useDeviceCode) { 'Signing in with a device code…' } else { 'Signing in — finish in the browser window that opened…' }
    Invoke-AhmBackground -Kind 'SignIn' -Status $status -Parameters @{
        UseDeviceCode = $useDeviceCode
        UseWam        = [bool]$ui.Settings.SignIn.UseWam
    } -ScriptBlock {
        param([bool]$UseDeviceCode, [bool]$UseWam)
        $context = Connect-AhmAzure -UseDeviceCode:$UseDeviceCode -UseWam:$UseWam
        [pscustomobject]@{
            Account = [string]$context.Account.Id
            Tenants = @(Get-AhmTenant)
        }
    } -OnWarning {
        param($message)
        if ($message -match 'code\s+([A-Z0-9]{6,})') {
            $code = $Matches[1]
            try { Set-Clipboard -Value $code } catch { }
            $script:Ui.StatusText.Text = "Device code $code (copied). Open https://microsoft.com/devicelogin and enter it."
            $null = [System.Windows.MessageBox]::Show($script:Ui.Window, "$message`n`nThe code $code is on the clipboard.", 'Device code sign-in', 'OK', 'Information')
        }
    } -OnComplete {
        param($output, $failure, $errors)
        if ($failure) { Show-AhmError "Sign-in failed: $($failure.Message)"; return }
        $result = $output | Select-Object -First 1
        $ui = $script:Ui
        $ui.Tenants = @($result.Tenants)
        $ui.AccountText.Text = $result.Account
        $ui.TenantButton.IsEnabled = $ui.Tenants.Count -gt 1
        if ($ui.Tenants.Count -eq 0) { Show-AhmError 'Your account cannot see any Entra ID tenants.'; return }
        if ($ui.Tenants.Count -eq 1) { Set-AhmActiveTenant -Tenant $ui.Tenants[0]; return }
        Select-AhmTenantInteractive
    }
}

function Select-AhmTenantInteractive {
    $ui = $script:Ui
    if (-not $ui.Tenants) { return }
    $tenant = Show-AhmTenantPicker -Tenants $ui.Tenants -Owner $ui.Window -PreselectId $ui.Settings.LastTenantId
    if ($tenant) { Set-AhmActiveTenant -Tenant $tenant }
}

function Show-AhmTenantPicker {
    param(
        [Parameter(Mandatory)] [object[]] $Tenants,
        $Owner,
        [string] $PreselectId
    )
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Choose a tenant" Width="500" Height="380" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" FontFamily="Segoe UI" FontSize="13">
  <DockPanel Margin="14">
    <TextBlock DockPanel.Dock="Top" TextWrapping="Wrap" Margin="0,0,0,10"
               Text="Your account can see more than one Entra ID tenant. Choose the one with the host pools you want to manage."/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="OkButton" Content="Use this tenant" IsDefault="True" Padding="12,4" Margin="0,0,8,0"/>
      <Button Content="Cancel" IsCancel="True" Padding="12,4"/>
    </StackPanel>
    <ListBox x:Name="TenantList" DisplayMemberPath="Display"/>
  </DockPanel>
</Window>
'@
    $dialog = [System.Windows.Markup.XamlReader]::Parse($xaml)
    if ($Owner) { $dialog.Owner = $Owner }
    $list = $dialog.FindName('TenantList')
    $list.ItemsSource = $Tenants
    $list.SelectedItem = ($Tenants | Where-Object TenantId -eq $PreselectId | Select-Object -First 1)
    if (-not $list.SelectedItem) { $list.SelectedIndex = 0 }
    $accept = { $w = [System.Windows.Window]::GetWindow($this); if ($w.FindName('TenantList').SelectedItem) { $w.DialogResult = $true } }
    $dialog.FindName('OkButton').Add_Click($accept)
    $list.Add_MouseDoubleClick($accept)
    if ($dialog.ShowDialog()) { return $list.SelectedItem }
    $null
}

function Start-AhmIntuneSignIn {
    <#
    .SYNOPSIS
    Signs in to Microsoft Graph for Intune (read and sync), then refreshes the pool.
    #>
    $ui = $script:Ui
    $tenantId = $ui.Settings.LastTenantId
    if (-not $tenantId) { return }
    if (-not (Test-AhmMgGraphAvailable)) {
        Show-AhmError 'Intune sign-in needs the Microsoft.Graph.Authentication module. Install it in PowerShell 7 with: Install-PSResource Microsoft.Graph.Authentication -Scope CurrentUser, then restart AVD Host Manager.'
        return
    }
    $useDeviceCode = [bool]$ui.DeviceCodeCheck.IsChecked
    $status = if ($useDeviceCode) { 'Intune sign-in with a device code…' } else { 'Intune sign-in — finish in the browser window that opened…' }
    Invoke-AhmBackground -Kind 'IntuneSignIn' -Status $status -Parameters @{ TenantId = $tenantId; UseDeviceCode = $useDeviceCode } -ScriptBlock {
        param([string]$TenantId, [bool]$UseDeviceCode)
        Connect-AhmIntuneGraph -TenantId $TenantId -UseDeviceCode:$UseDeviceCode
    } -OnWarning {
        param($message)
        if ($message -match 'code\s+([A-Z0-9]{6,})') {
            $code = $Matches[1]
            try { Set-Clipboard -Value $code } catch { }
            $null = [System.Windows.MessageBox]::Show($script:Ui.Window, "$message`n`nThe code $code is on the clipboard.", 'Intune sign-in', 'OK', 'Information')
        }
    } -OnComplete {
        param($output, $failure, $errors)
        $ui = $script:Ui
        if ($failure) { Show-AhmError "Intune sign-in failed: $($failure.Message)"; return }
        $result = $output | Where-Object { $_ -and $_.PSObject.Properties['Account'] } | Select-Object -First 1
        $ui.IntuneButton.Content = 'Intune connected'
        $ui.IntuneButton.ToolTip = "Signed in to Microsoft Graph as $($result.Account) with: $(@($result.Scopes) -join ', ')"
        $ui.StatusText.Text = 'Signed in to Microsoft Graph for Intune.'
        if ($ui.HostPoolCombo.SelectedItem) { Start-AhmRefresh }
    }
}

function Set-AhmActiveTenant {
    param([Parameter(Mandatory)] $Tenant)
    $ui = $script:Ui
    $ui.Settings.LastTenantId = $Tenant.TenantId
    $ui.HostPoolCombo.IsEnabled = $false
    Invoke-AhmBackground -Kind 'HostPools' -Status "Finding host pools in $($Tenant.Name)…" -Parameters @{ TenantId = $Tenant.TenantId } -ScriptBlock {
        param([string]$TenantId)
        $null = Set-AhmTenant -TenantId $TenantId
        Get-AhmHostPool -TenantId $TenantId -IncludePooled
    } -OnComplete {
        param($output, $failure, $errors)
        if ($failure) { Show-AhmError "Host pools could not be listed: $($failure.Message)"; return }
        $script:Ui.AllHostPools = @($output)
        Update-AhmHostPoolList
    }
}

# --- Host pools and refresh --------------------------------------------------------------------

function Update-AhmHostPoolList {
    $ui = $script:Ui
    $pools = @($ui.AllHostPools | Where-Object { $_.IsPersonal -or $ui.Settings.ShowPooledHostPools })
    $previous = $ui.HostPoolCombo.SelectedItem
    $ui.HostPoolCombo.ItemsSource = $pools
    $ui.HostPoolCombo.IsEnabled = $pools.Count -gt 0
    if ($pools.Count -eq 0) {
        $ui.StatusText.Text = if ($ui.AllHostPools.Count) { 'No personal host pools found. Tick "Show pooled host pools" to see the pooled ones.' } else { 'No host pools found in this tenant that your account can read.' }
        Clear-AhmRows
        return
    }
    $wantedId = if ($previous) { $previous.Id } else { $ui.Settings.LastHostPoolId }
    $match = $pools | Where-Object Id -eq $wantedId | Select-Object -First 1
    $ui.HostPoolCombo.SelectedItem = if ($match) { $match } else { $pools[0] }
}

function Select-AhmHostPool {
    $ui = $script:Ui
    $pool = $ui.HostPoolCombo.SelectedItem
    if (-not $pool) { return }
    if ($ui.Snapshot -and $ui.Snapshot.HostPool.Id -eq $pool.Id) { return }
    if (-not $ui.Demo) { $ui.Settings.LastHostPoolId = $pool.Id }
    Clear-AhmRows
    Start-AhmRefresh
    Update-AhmAutoRefresh
}

function Update-AhmAutoRefresh {
    $ui = $script:Ui
    if ($ui.AutoRefreshCheck.IsChecked -and $ui.HostPoolCombo.SelectedItem -and -not $ui.Demo) { $ui.RefreshTimer.Start() }
    else { $ui.RefreshTimer.Stop() }
}

function Start-AhmRefresh {
    $ui = $script:Ui
    $pool = $ui.HostPoolCombo.SelectedItem
    if (-not $pool) { return }
    if ($ui.Demo) { Set-AhmSnapshot -Snapshot (New-AhmDemoSnapshot -Settings $ui.Settings); return }
    if (Test-AhmJobPending -Kind 'Refresh') { return }
    Invoke-AhmBackground -Kind 'Refresh' -Status "Checking $($pool.Name)…" -Parameters @{ HostPool = $pool; Settings = $ui.Settings; LatestAgentVersion = $ui.LatestAgentVersion } -ScriptBlock {
        param($HostPool, [hashtable]$Settings, [version]$LatestAgentVersion)
        $snapshot = Get-AhmPoolSnapshot -HostPool $HostPool -Settings $Settings -LatestAgentVersion $LatestAgentVersion
        # Intune first, so the fixes its findings offer get the same permission check as the rest.
        Update-AhmSnapshotIntune -Snapshot $snapshot -Settings $Settings
        Update-AhmSnapshotConnections -Snapshot $snapshot -Settings $Settings
        try {
            $access = Get-AhmAccess -HostPool $HostPool -VmResourceId @($snapshot.Rows | ForEach-Object VmResourceId)
            Set-AhmRowAccess -Rows $snapshot.Rows -Access $access -HostPool $HostPool
            $snapshot.Access = $access
        }
        catch {
            Set-AhmRowAccess -Rows $snapshot.Rows -HostPool $HostPool -AccessUnknown
            $snapshot.Errors = @($snapshot.Errors) + "Your permissions could not be checked: $($_.Exception.Message)"
        }
        $snapshot
    } -OnComplete {
        param($output, $failure, $errors)
        if ($failure) { Show-AhmError "The host pool could not be checked: $($failure.Message)"; return }
        $snapshot = $output | Select-Object -First 1
        # Ignore a late result for a pool that is no longer selected.
        $selected = $script:Ui.HostPoolCombo.SelectedItem
        if ($selected -and $snapshot.HostPool.Id -ne $selected.Id) { return }
        Set-AhmSnapshot -Snapshot $snapshot
    }
}

# --- Grid, filter, summary and details ------------------------------------------------------------

function Clear-AhmRows {
    $ui = $script:Ui
    $ui.Snapshot = $null
    $ui.Rows.Clear()
    Update-AhmSummary
    Update-AhmDetail
}

function Set-AhmSnapshot {
    param([Parameter(Mandatory)] $Snapshot)
    $ui = $script:Ui
    $selectedName = if ($ui.HostGrid.SelectedItem) { $ui.HostGrid.SelectedItem.HostName } else { $null }
    $ui.Snapshot = $Snapshot
    $ui.DeepResults = if ($Snapshot.PSObject.Properties['DeepResults'] -and $Snapshot.DeepResults) { $Snapshot.DeepResults } else { @{} }
    $ui.Access = if ($Snapshot.PSObject.Properties['Access']) { $Snapshot.Access } else { $null }
    $ui.Rows.Clear()
    foreach ($row in $Snapshot.Rows) { $ui.Rows.Add($row) }
    Update-AhmColumnFilters
    if ($ui.PendingSelect) { $selectedName = $ui.PendingSelect; $ui.PendingSelect = $null }
    if ($selectedName) {
        $again = $ui.Rows | Where-Object HostName -eq $selectedName | Select-Object -First 1
        if ($again) { $ui.HostGrid.SelectedItem = $again; $ui.HostGrid.ScrollIntoView($again) }
    }
    Update-AhmSummary
    Update-AhmDetail
    Update-AhmFixButton
    $taken = $Snapshot.TakenAt.ToLocalTime().ToString('T')
    $readOnly = if (-not $Snapshot.HostPool.IsPersonal) { ' This is a pooled host pool, shown read-only.' } else { '' }
    $ui.StatusText.Text = if ($Snapshot.Errors.Count) { "Checked at $taken with problems: $($Snapshot.Errors -join ' ')$readOnly" } else { "Checked $($Snapshot.Rows.Count) session hosts at $taken.$readOnly" }
}

function Test-AhmRowVisible {
    param($Row)
    $ui = $script:Ui
    $show = switch ($ui.StateFilterCombo.SelectedIndex) {
        1 { $Row.State -in 'Critical', 'Warning' }
        2 { $Row.State -eq 'Critical' }
        3 { $Row.State -eq 'Warning' }
        4 { $Row.State -in 'QuickOK', 'Ready' }
        default { $true }
    }
    if (-not $show) { return $false }
    foreach ($entry in $ui.ColumnFilters.GetEnumerator()) {
        $value = [string]$Row.($entry.Key)
        if (-not $entry.Value.Contains($value)) { return $false }
    }
    $text = $ui.SearchBox.Text
    if ([string]::IsNullOrWhiteSpace($text)) { return $true }
    $pattern = "*$($text.Trim())*"
    ($Row.VmName -like $pattern) -or ($Row.HostName -like $pattern) -or ($Row.AssignedUser -like $pattern) -or ($Row.IssueSummary -like $pattern) -or ($Row.Status -like $pattern) -or ($Row.SessionUsers -like $pattern)
}

# --- Column filters (per-column "pick the values to show", like Excel's AutoFilter) ------------------

function Show-AhmColumnFilterPopup {
    <#
    .SYNOPSIS
    Opens the shared filter popup for one grid column, listing every distinct value currently in the
    grid for that row property, checked according to the column's current filter (or all, if none).
    #>
    param([Parameter(Mandatory)] [string] $Property, [Parameter(Mandatory)] $Button)
    $ui = $script:Ui
    $ui.FilterProperty = $Property
    $ui.FilterButton = $Button
    $active = $ui.ColumnFilters[$Property]
    $items = @($ui.Rows | ForEach-Object { [string]$_.$Property } | Sort-Object -Unique | ForEach-Object {
            [pscustomobject]@{
                Value   = $_
                Display = if ([string]::IsNullOrEmpty($_)) { '(blank)' } else { $_ }
                Checked = (-not $active) -or $active.Contains($_)
            }
        })
    $ui.FilterValueList.ItemsSource = $items
    $ui.FilterTitleText.Text = "Filter: $(Get-AhmColumnDisplayName $Property)"
    $ui.FilterSelectAllCheck.IsChecked = -not ($items | Where-Object { -not $_.Checked })
    $ui.FilterPopup.PlacementTarget = $Button
    $ui.FilterPopup.IsOpen = $true
}

function Get-AhmColumnDisplayName {
    param([string] $Property)
    $names = @{
        VmName = 'VM'; IssueSummary = 'Issues'; AssignedUser = 'Assigned user'; Status = 'AVD status'
        PowerStateLabel = 'Power'; SessionSummary = 'Sessions'; Drain = 'Drain'; DiskText = 'C: free'
        DeepAge = 'Deep check'; IntuneText = 'Intune'; ConnectionText = 'Last connection'; AgentVersion = 'Agent'
    }
    if ($names.ContainsKey($Property)) { $names[$Property] } else { $Property }
}

function Set-AhmFilterButtonGlyph {
    <#
    .SYNOPSIS
    Shows a dot on a column's filter button while that column has an active filter.
    #>
    param($Button, [bool] $Active)
    if (-not $Button) { return }
    $Button.Content = if ($Active) { '▾●' } else { '▾' }
}

function Update-AhmColumnFilters {
    <#
    .SYNOPSIS
    Drops column filters that the grid's new values have left behind, so a filter can never quietly
    hide every row. Filters hold the display text that was ticked. Age columns ("3 h ago") change
    their text over time, so such a filter is dropped as soon as one of its ticked values is gone;
    any other filter is dropped when none of its ticked values is left.
    #>
    $ui = $script:Ui
    if (-not $ui.ColumnFilters.Count) { return }
    $changing = 'DeepAge', 'UptimeText', 'ConnectionText'
    foreach ($property in @($ui.ColumnFilters.Keys)) {
        $present = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($row in $ui.Rows) { $null = $present.Add([string]$row.$property) }
        $ticked = @($ui.ColumnFilters[$property])
        $left = @($ticked | Where-Object { $present.Contains($_) })
        $stale = if ($property -in $changing) { $left.Count -lt $ticked.Count } else { $left.Count -eq 0 }
        if (-not $stale) { continue }
        $null = $ui.ColumnFilters.Remove($property)
        foreach ($column in $ui.HostGrid.Columns) {
            if ($column.Header -is [string]) { continue }
            $button = @($column.Header.Children | Where-Object { $_ -is [System.Windows.Controls.Button] -and $_.Tag -eq $property })[0]
            if ($button) { Set-AhmFilterButtonGlyph -Button $button -Active $false }
        }
    }
}

function Confirm-AhmColumnFilter {
    $ui = $script:Ui
    $property = $ui.FilterProperty
    if (-not $property) { return }
    $items = @($ui.FilterValueList.ItemsSource)
    $checked = @($items | Where-Object Checked | ForEach-Object Value)
    if ($checked.Count -ge $items.Count) {
        # Everything is ticked: that is the same as no filter, so drop it rather than keep a no-op set.
        $ui.ColumnFilters.Remove($property)
        Set-AhmFilterButtonGlyph -Button $ui.FilterButton -Active $false
    }
    else {
        $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($value in $checked) { $null = $set.Add($value) }
        $ui.ColumnFilters[$property] = $set
        Set-AhmFilterButtonGlyph -Button $ui.FilterButton -Active $true
    }
    $ui.FilterPopup.IsOpen = $false
    $ui.View.Refresh()
    Update-AhmSummary
}

function Clear-AhmColumnFilter {
    $ui = $script:Ui
    if ($ui.FilterProperty) {
        $ui.ColumnFilters.Remove($ui.FilterProperty)
        Set-AhmFilterButtonGlyph -Button $ui.FilterButton -Active $false
    }
    $ui.FilterPopup.IsOpen = $false
    $ui.View.Refresh()
    Update-AhmSummary
}

function Update-AhmSummary {
    $ui = $script:Ui
    $rows = @($ui.Rows)
    $visible = @($ui.View | ForEach-Object { $_ }).Count
    $ui.TotalText.Text = if ($rows.Count -eq $visible) { "$($rows.Count) session hosts" } else { "$visible of $($rows.Count) session hosts" }
    $ui.CriticalText.Text = "$(@($rows | Where-Object State -eq 'Critical').Count) critical"
    $ui.WarningText.Text = "$(@($rows | Where-Object State -eq 'Warning').Count) warning"
    $ready = @($rows | Where-Object State -eq 'Ready').Count
    $quickOk = @($rows | Where-Object State -eq 'QuickOK').Count
    $ui.OkText.Text = if ($ready) { "$ready ready, $quickOk OK (quick)" } else { "$quickOk OK" }
    $ui.SnapshotText.Text = if ($ui.Snapshot) { "Quick check at $($ui.Snapshot.TakenAt.ToLocalTime().ToString('T'))" } else { '' }
}

function Update-AhmDetail {
    $ui = $script:Ui
    $row = $ui.HostGrid.SelectedItem
    $ui.DetailContent.DataContext = $row
    $ui.DetailContent.Visibility = if ($row) { 'Visible' } else { 'Collapsed' }
    $ui.DetailEmptyText.Visibility = if ($row) { 'Collapsed' } else { 'Visible' }
}

# --- Fixes -------------------------------------------------------------------------------------------

function Update-AhmFixButton {
    $ui = $script:Ui
    # Fix and Deep check no longer wait for an earlier one to finish: starting one just adds it to the
    # same background queue, behind whatever is already running or queued (Invoke-AhmBackground still
    # runs one Azure call at a time; this only affects whether the operator can queue the next one).
    $ui.FixButton.IsEnabled = ($ui.HostGrid.SelectedItems.Count -gt 0)
    $ui.FindUserButton.IsEnabled = @($ui.AllHostPools | Where-Object IsPersonal).Count -gt 0
    $ui.ExportButton.IsEnabled = [bool]$ui.Snapshot -and $ui.Rows.Count -gt 0
    $ui.AgentUpdateButton.IsEnabled = [bool]$ui.Snapshot -and -not $ui.Current
    $ui.IntuneButton.IsEnabled = -not $ui.Demo -and -not $ui.Current -and [bool]$ui.Settings.LastTenantId -and $ui.AccountText.Text -ne 'Not signed in'
    $ui.DeepCheckButton.IsEnabled = ($ui.Rows.Count -gt 0) -and $ui.Snapshot -and $ui.Snapshot.HostPool.IsPersonal
}

function Open-AhmAuditFolder {
    $folder = Get-AhmAuditFolder
    if (-not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    Invoke-Item -LiteralPath $folder
}

function Get-AhmPortalUrl {
    <#
    .SYNOPSIS
    The Azure portal's Overview page for a VM resource id. $null if there is no resource id to link to.
    #>
    param([string] $VmResourceId, [string] $TenantId)
    if (-not $VmResourceId) { return $null }
    # The portal's own deep-link shape: #@<tenant>/resource<resourceId>/overview. The tenant segment
    # is only there to land in the right tenant when the signed-in account has more than one; the
    # resource id alone is enough once the portal is already open in the right tenant.
    $fragment = if ($TenantId) { "@$TenantId/resource$VmResourceId/overview" } else { "resource$VmResourceId/overview" }
    "https://portal.azure.com/#$fragment"
}

function Open-AhmVmInPortal {
    <#
    .SYNOPSIS
    Opens the selected host's VM Overview page in the Azure portal, in the default browser.
    #>
    param($Row)
    if (-not $Row) { return }
    $url = Get-AhmPortalUrl -VmResourceId $Row.VmResourceId -TenantId $script:Ui.Settings.LastTenantId
    if (-not $url) { return }
    try { Start-Process $url }
    catch { Show-AhmError "The Azure portal could not be opened: $($_.Exception.Message)" }
}

# --- Grid right-click: copy cell, copy a machine summary, refresh one host -------------------------

function Get-AhmDataGridCellText {
    <#
    .SYNOPSIS
    The text actually shown in a DataGridCell, read from its own visual tree. Works the same for a
    plain DataGridTextColumn and a templated one (e.g. the State column), unlike reading the column's
    Binding, which a templated cell doesn't have in the simple "one property" shape that would need.
    #>
    param([System.Windows.Controls.DataGridCell] $Cell)
    if (-not $Cell) { return '' }
    $queue = [System.Collections.Generic.Queue[System.Windows.DependencyObject]]::new()
    $queue.Enqueue($Cell)
    while ($queue.Count) {
        $current = $queue.Dequeue()
        if ($current -is [System.Windows.Controls.TextBlock]) { return $current.Text }
        $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($current)
        for ($i = 0; $i -lt $count; $i++) { $queue.Enqueue([System.Windows.Media.VisualTreeHelper]::GetChild($current, $i)) }
    }
    ''
}

function Copy-AhmCellToClipboard {
    <#
    .SYNOPSIS
    Copies the text of the grid cell that was right-clicked (tracked by the DataGrid's own
    PreviewMouseRightButtonDown handler in New-AhmMainWindow, since right-clicking does not otherwise
    move DataGrid's current cell) to the clipboard.
    #>
    $text = Get-AhmDataGridCellText -Cell $script:Ui.RightClickedCell
    if ($text) { try { Set-Clipboard -Value $text } catch { } }
}

function Get-AhmMachineSummaryText {
    <#
    .SYNOPSIS
    A short plain-text summary of one row, for pasting into a chat or ticket: name, issues, user,
    status, power, sessions and agent version.
    #>
    param($Row)
    if (-not $Row) { return '' }
    $issues = if ($Row.IssueSummary) { $Row.IssueSummary } elseif ($Row.NoIssueText) { $Row.NoIssueText } else { '(none)' }
    $user = if ($Row.AssignedUser) { $Row.AssignedUser } else { '(none)' }
    @(
        "VM: $($Row.VmName) ($($Row.HostName))"
        "Issues: $issues"
        "User: $user"
        "Status: $($Row.Status)"
        "Power: $($Row.PowerStateLabel)"
        "Sessions: $($Row.SessionSummary)"
        "Agent: $($Row.AgentVersion)"
    ) -join [Environment]::NewLine
}

function Copy-AhmMachineSummaryToClipboard {
    param($Row)
    $text = Get-AhmMachineSummaryText -Row $Row
    if ($text) { try { Set-Clipboard -Value $text } catch { } }
}

function Start-AhmRefreshSelectedRow {
    <#
    .SYNOPSIS
    Re-checks the selected host: status, power and sessions come from a pool-wide discovery call, so
    there is no cheaper way to re-read just one host from Azure than a full refresh — plus a fresh
    deep check of just this host if it already had one. Useful right after an operation finishes,
    instead of waiting for the next auto-refresh or guessing whether it is done yet.
    #>
    $ui = $script:Ui
    $row = $ui.HostGrid.SelectedItem
    if (-not $row) { return }
    Start-AhmRefresh
    if ($row.Deep) { Start-AhmDeepScan -Rows @($row) -Quiet }
}

function Start-AhmFixSelected {
    $ui = $script:Ui
    $rows = @($ui.HostGrid.SelectedItems)
    if (-not $rows) { return }
    $choice = Show-AhmActionPicker -Rows $rows -Owner $ui.Window
    if (-not $choice) { return }
    if ($choice.Recommended) { Start-AhmFix -Rows $rows -Recommended }
    else { Start-AhmFix -Rows $rows -RemediationId $choice.RemediationId }
}

function Start-AhmFix {
    param(
        [Parameter(Mandatory)] [object[]] $Rows,
        [string] $RemediationId,
        [switch] $Recommended
    )
    $ui = $script:Ui
    $pool = $ui.HostPoolCombo.SelectedItem
    $plan = if ($Recommended) { New-AhmFixPlan -Rows $Rows -Recommended } else { New-AhmFixPlan -Rows $Rows -RemediationId $RemediationId }
    if (-not $plan.Groups) {
        Show-AhmError 'None of the selected hosts offers that fix, or you do not have permission to run it.'
        return
    }
    $batches = @(Split-AhmPlanIntoBatches -Plan $plan -Settings $ui.Settings)
    $options = Show-AhmConfirmDialog -Plan $plan -Batches $batches -Settings $ui.Settings -Owner $ui.Window -Demo:$ui.Demo
    if (-not $options) { return }
    # A fresh id, not a single shared field: this run does not wait for any earlier fix or deep check
    # to finish, so more than one can be in flight (each with its own Results window) at once.
    $runId = [guid]::NewGuid().ToString()
    $ui.FixRuns[$runId] = @{
        Batches   = $batches
        Index     = 0
        Results   = [System.Collections.Generic.List[object]]::new()
        Options   = $options
        HostPool  = $pool
        Stopped   = $null
        StartedAt = [datetime]::UtcNow   # for the Operations window
        TotalHosts = ($batches | ForEach-Object { @($_.Items).Count } | Measure-Object -Sum).Sum
    }
    Start-AhmNextFixBatch -RunId $runId
}

function Start-AhmNextFixBatch {
    param([Parameter(Mandatory)] [string] $RunId)
    $ui = $script:Ui
    $run = $ui.FixRuns[$RunId]
    if (-not $run) { return }
    if ($run.Index -ge $run.Batches.Count) { Complete-AhmFixRun -RunId $RunId; return }
    $batch = $run.Batches[$run.Index]
    $waveText = if ($batch.WaveCount -gt 1) { " (wave $($batch.Wave) of $($batch.WaveCount))" } else { '' }

    if ($ui.Demo) {
        foreach ($item in $batch.Items) {
            $run.Results.Add([pscustomobject]@{
                    Time = [datetime]::UtcNow; VmName = $item.Row.VmName; HostName = $item.Row.HostName; Action = $batch.Name
                    RemediationId = $batch.RemediationId; Outcome = 'DryRun'; Message = 'Demo mode: nothing was sent to Azure.'
                    Steps = @("Would: $($batch.Name) on $($item.Row.VmName)$waveText"); StepsText = "Would: $($batch.Name) on $($item.Row.VmName)$waveText"
                    Output = $null; DryRun = $true
                })
        }
        $run.Index++
        Start-AhmNextFixBatch -RunId $RunId
        return
    }

    $progress = [hashtable]::Synchronized(@{ Total = $batch.Items.Count; Done = 0 })
    $run.Progress = $progress
    $verb = if ($run.Options.DryRun) { 'Dry run of' } else { 'Running' }
    $run.StatusPrefix = "$verb $($batch.Name)$waveText"
    # -Tag $RunId, read back as OnTick/OnComplete's own last argument (Update-AhmBackgroundJob passes
    # $job.Tag to them): these run later, outside this function's own call, so $RunId has to arrive as
    # an actual argument, not a variable the scriptblock closes over. The previous version of this used
    # .GetNewClosure() to capture $RunId instead; a real fix run hit "Start-AhmNextFixBatch is not
    # recognized" from inside that OnComplete closure — repeated isolated tests of .GetNewClosure()
    # against a module-private function, including through a background runspace and a real
    # DispatcherTimer tick, never reproduced it, so the exact mechanism is unconfirmed, but this path
    # is completely untested by Invoke-Tests.ps1 (demo-mode fixes never reach Invoke-AhmBackground at
    # all) and the error is squarely in the closure's own territory. Passing the job's own Tag needs no
    # closure semantics to reason about, so it sidesteps the question rather than resolving it.
    Invoke-AhmBackground -Kind 'Fix' -Tag $RunId -Status "$($run.StatusPrefix): starting…" -Parameters @{
        Items         = $batch.Items
        RemediationId = $batch.RemediationId
        HostPool      = $run.HostPool
        Force         = [bool]$run.Options.Force
        DryRun        = [bool]$run.Options.DryRun
        Credential    = $run.Options.Credential
        AssignUser    = $run.Options.AssignUser
        ThrottleLimit = [int]$ui.Settings.Batch.ThrottleLimit
        Settings      = $ui.Settings
        Progress      = $progress
    } -ScriptBlock {
        param($Items, [string]$RemediationId, $HostPool, [bool]$Force, [bool]$DryRun, $Credential, [string]$AssignUser, [int]$ThrottleLimit, [hashtable]$Settings, [hashtable]$Progress)
        $params = @{
            Items = $Items; RemediationId = $RemediationId; HostPool = $HostPool; Force = $Force; DryRun = $DryRun
            AssignUser = $AssignUser; ThrottleLimit = $ThrottleLimit; Settings = $Settings; Progress = $Progress
        }
        if ($Credential) { $params.Credential = $Credential }
        Invoke-AhmRemediationBatch @params
    } -OnTick {
        param($RunId)
        $run = $script:Ui.FixRuns[$RunId]
        if ($run -and $run.Progress) { $script:Ui.StatusText.Text = "$($run.StatusPrefix): $($run.Progress.Done) of $($run.Progress.Total) hosts done…" }
    } -OnComplete {
        param($output, $failure, $errors, $RunId)
        $ui = $script:Ui
        $run = $ui.FixRuns[$RunId]
        if (-not $run) { return }
        $batch = $run.Batches[$run.Index]
        if ($failure) {
            foreach ($item in $batch.Items) {
                $run.Results.Add([pscustomobject]@{
                        Time = [datetime]::UtcNow; VmName = $item.Row.VmName; HostName = $item.Row.HostName; Action = $batch.Name
                        RemediationId = $batch.RemediationId; Outcome = 'Failed'; Message = $failure.Message; Steps = @(); StepsText = ''; Output = $null; DryRun = $run.Options.DryRun
                    })
            }
        }
        $results = @($output | Where-Object { $_ -and $_.PSObject.Properties['Outcome'] })
        foreach ($result in $results) { $run.Results.Add($result) }
        $run.Index++

        # Between waves: stop on too many failures, otherwise ask before the next wave.
        $next = if ($run.Index -lt $run.Batches.Count) { $run.Batches[$run.Index] } else { $null }
        if ($next -and $next.RemediationId -eq $batch.RemediationId -and $next.Wave -gt 1) {
            $failed = @($results | Where-Object Outcome -eq 'Failed').Count
            $percent = if ($batch.Items.Count) { [math]::Round(100 * $failed / $batch.Items.Count) } else { 0 }
            if ($failure -or $percent -gt $ui.Settings.Batch.StopFailurePercent) {
                $run.Stopped = "Stopped after wave $($batch.Wave): $failed of $($batch.Items.Count) hosts failed ($percent%)."
                Complete-AhmFixRun -RunId $RunId
                return
            }
            $summary = ($results | Group-Object Outcome | ForEach-Object { "$($_.Count) $($_.Name.ToLowerInvariant())" }) -join ', '
            $answer = [System.Windows.MessageBox]::Show($ui.Window,
                "Wave $($batch.Wave) of $($batch.Name) finished: $summary.`n`nGo ahead with wave $($next.Wave): $($next.Items.Count) more hosts?",
                'Next wave', 'YesNo', 'Question')
            if ($answer -ne 'Yes') {
                $run.Stopped = "Stopped after wave $($batch.Wave) at your request."
                Complete-AhmFixRun -RunId $RunId
                return
            }
        }
        Start-AhmNextFixBatch -RunId $RunId
    }
}

function Complete-AhmFixRun {
    param([Parameter(Mandatory)] [string] $RunId)
    $ui = $script:Ui
    $run = $ui.FixRuns[$RunId]
    $ui.FixRuns.Remove($RunId)
    Update-AhmFixButton
    if (-not $run) { return }
    $kind = if ($run.Options.DryRun) { 'Dry run' } else { 'Fix results' }
    $title = if ($run.Stopped) { "$kind — $($run.Stopped)" } else { $kind }
    $ui.StatusText.Text = if ($run.Stopped) { $run.Stopped } else { "$kind finished for $($run.Results.Count) host(s)." }
    if ($run.Results.Count) { $null = Show-AhmResultsWindow -Results $run.Results.ToArray() -Title $title -Owner $ui.Window }
    if (-not $run.Options.DryRun -and -not $ui.Demo) {
        Start-AhmRefresh
        # Check the fixed hosts again from the inside so their deep findings are not left stale.
        $fixed = @($run.Results | Where-Object Outcome -eq 'Succeeded' | ForEach-Object HostName | Sort-Object -Unique)
        $again = @($ui.Rows | Where-Object { $_.HostName -in $fixed -and $_.Deep })
        if ($again) {
            # A reboot (agent reinstall/upgrade, remove-and-re-register, or a plain VM restart) needs
            # several minutes before the agent is back up and Azure's own status catches up with it,
            # not the 30 seconds that's plenty for an in-place change like turning off drain mode.
            $rebooted = @($run.Results | Where-Object { $_.Outcome -eq 'Succeeded' -and $_.RemediationId -in $script:AhmVmRebootRemediationIds })
            $delaySeconds = if ($rebooted) { 180 } else { 30 }
            Start-AhmDelayedDeepScan -Rows $again -DelaySeconds $delaySeconds
        }
    }
}

function Start-AhmDelayedDeepScan {
    <#
    .SYNOPSIS
    Re-checks hosts a little after a real fix, not immediately: a VM that was just restarted or had
    its agent reinstalled needs time before Run Command and the AVD agent can answer, so an immediate
    re-check would likely just report "not ready" rather than the real result. -DelaySeconds defaults
    to 30 for an in-place change; Complete-AhmFixRun passes a longer one when the fix rebooted the VM.
    #>
    param([Parameter(Mandatory)] [object[]] $Rows, [int] $DelaySeconds = 30)
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromSeconds($DelaySeconds)
    $timer.Tag = $Rows   # not a captured local variable: the Tag survives independently of PowerShell scope
    $timer.Add_Tick({
            $this.Stop()
            $ui = $script:Ui
            if ($ui) { $null = $ui.DelayedDeepTimers.Remove($this) }
            if (-not $ui -or $ui.Closed) { return }   # the window closed: no Azure work for it
            Start-AhmDeepScan -Rows @($this.Tag) -Quiet
        })
    $script:Ui.DelayedDeepTimers.Add($timer)
    $timer.Start()
}

# --- Deep checks -------------------------------------------------------------------------------------

function Start-AhmDeepCheckSelected {
    $ui = $script:Ui
    $rows = Show-AhmDeepScanPicker -AllRows @($ui.Rows) -SelectedRows @($ui.HostGrid.SelectedItems) -Settings $ui.Settings -Owner $ui.Window
    if ($rows) { Start-AhmDeepScan -Rows $rows }
}

function Update-AhmDeepRows {
    <#
    .SYNOPSIS
    Applies $ui.DeepResults to every row, re-applies permissions to the new findings and redraws.
    #>
    $ui = $script:Ui
    if (-not $ui.Snapshot) { return }
    $rows = @($ui.Rows)
    Add-AhmDeepResult -Rows $rows -DeepResults $ui.DeepResults -Settings $ui.Settings
    if ($ui.Access) { Set-AhmRowAccess -Rows $rows -Access $ui.Access -HostPool $ui.Snapshot.HostPool }
    elseif (-not $ui.Demo) { Set-AhmRowAccess -Rows $rows -HostPool $ui.Snapshot.HostPool -AccessUnknown }
    Update-AhmColumnFilters
    $ui.View.Refresh()
    $selected = $ui.HostGrid.SelectedItem
    $ui.DetailContent.DataContext = $null
    $ui.DetailContent.DataContext = $selected
    Update-AhmSummary
}

function Start-AhmDeepScan {
    param(
        [Parameter(Mandatory)] [object[]] $Rows,
        # Started by the tool itself (after a fix): no message box at the end.
        [switch] $Quiet
    )
    $ui = $script:Ui
    $pool = $ui.Snapshot.HostPool
    if ($ui.Demo) {
        $null = Merge-AhmDeepResult -Map $ui.DeepResults -Results @($Rows | ForEach-Object { New-AhmDemoDeepResult -Row $_ })
        Update-AhmDeepRows
        $ui.StatusText.Text = "Demo deep check of $($Rows.Count) host(s) finished. Nothing was sent to Azure."
        return
    }
    # A fresh id, not a single shared field: lets several deep checks (or a deep check alongside a
    # fix) run without waiting for an earlier one to finish — see Start-AhmFix for the same change.
    $runId = [guid]::NewGuid().ToString()
    $progress = [hashtable]::Synchronized(@{ Total = $Rows.Count; Done = 0; Results = [System.Collections.Concurrent.ConcurrentQueue[object]]::new() })
    # VmNames: for the Operations window's "Target" column, same reason Start-AhmFix doesn't need to
    # (it reads its own current batch's items directly) — a deep scan has no "batches" to read back.
    $ui.DeepRuns[$runId] = @{
        Progress = $progress; Quiet = [bool]$Quiet; LastApply = [datetime]::MinValue; StartedAt = [datetime]::UtcNow
        VmNames  = @($Rows | ForEach-Object VmName)
    }
    # -Tag $runId, not .GetNewClosure() — see the matching comment in Start-AhmNextFixBatch.
    Invoke-AhmBackground -Kind 'DeepScan' -Tag $runId -Status "Deep check of $($Rows.Count) host(s): starting…" -Parameters @{
        Rows          = $Rows
        HostPool      = $pool
        Settings      = $ui.Settings
        ThrottleLimit = [int]$ui.Settings.Concurrency.DeepScan
        Progress      = $progress
    } -ScriptBlock {
        param($Rows, $HostPool, [hashtable]$Settings, [int]$ThrottleLimit, [hashtable]$Progress)
        Invoke-AhmDeepScan -Rows $Rows -HostPool $HostPool -Settings $Settings -ThrottleLimit $ThrottleLimit -Progress $Progress
    } -OnTick {
        param($RunId)
        $run = $script:Ui.DeepRuns[$RunId]
        if (-not $run) { return }
        $script:Ui.StatusText.Text = "Deep check: $($run.Progress.Done) of $($run.Progress.Total) hosts done…"
        # Show results as hosts finish, at most once a second.
        if (([datetime]::UtcNow - $run.LastApply).TotalSeconds -ge 1 -and -not $run.Progress.Results.IsEmpty) {
            $run.LastApply = [datetime]::UtcNow
            $batch = [System.Collections.Generic.List[object]]::new()
            $item = $null
            while ($run.Progress.Results.TryDequeue([ref]$item)) { $batch.Add($item) }
            $null = Merge-AhmDeepResult -Map $script:Ui.DeepResults -Results $batch.ToArray()
            Update-AhmDeepRows
        }
    } -OnComplete {
        param($output, $failure, $errors, $RunId)
        $ui = $script:Ui
        $run = $ui.DeepRuns[$RunId]
        $ui.DeepRuns.Remove($RunId)
        if ($failure) { Show-AhmError "The deep check failed: $($failure.Message)"; return }
        $results = @($output | Where-Object { $_ -and $_.PSObject.Properties['Outcome'] })
        $null = Merge-AhmDeepResult -Map $ui.DeepResults -Results $results
        Update-AhmDeepRows
        $summary = ($results | Group-Object Outcome | Sort-Object Name | ForEach-Object {
                $word = switch ($_.Name) { 'Checked' { 'checked' } 'Skipped' { 'skipped (VM off)' } 'NoPermission' { 'not allowed' } default { 'failed' } }
                "$($_.Count) $word"
            }) -join ', '
        $ui.StatusText.Text = "Deep check finished: $summary."
        $noPermission = @($results | Where-Object Outcome -eq 'NoPermission')
        if ($noPermission -and $run -and -not $run.Quiet) {
            Show-AhmError "You are not allowed to run the deep check on $($noPermission.Count) host(s). It needs Microsoft.Compute/virtualMachines/runCommand/action on the VMs."
        }
    }
}

# --- Demo mode ------------------------------------------------------------------------------------

function Initialize-AhmDemoMode {
    $ui = $script:Ui
    $ui.Window.Title = 'AVD Host Manager — demo (sample data)'
    $ui.AccountText.Text = 'Demo mode: sample data, not signed in'
    $ui.SignInButton.IsEnabled = $false
    $ui.DeviceCodeCheck.IsEnabled = $false
    $ui.AllHostPools = @(Get-AhmDemoHostPool)
    Update-AhmHostPoolList
    $ui.RefreshButton.IsEnabled = $true
}
