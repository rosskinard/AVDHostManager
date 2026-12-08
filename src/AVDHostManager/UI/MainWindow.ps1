# Main window. All window state lives in $script:Ui so event handlers (which run later, on the UI
# thread, outside the function that created them) can reach it.

$script:AhmControlNames = @(
    'AccountText', 'DeviceCodeCheck', 'SignInButton', 'TenantButton',
    'HostPoolCombo', 'ShowPooledCheck', 'RefreshButton', 'AutoRefreshCheck', 'SearchBox', 'StateFilterCombo',
    'TotalText', 'CriticalText', 'WarningText', 'OkText', 'SnapshotText',
    'HostGrid', 'DetailEmptyText', 'DetailContent', 'BusyBar', 'StatusText'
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
    $ui.HostGrid.Add_SelectionChanged({ Update-AhmDetail })
    $window.Add_Closed({ Close-AhmMainWindow })

    if ($ui.Demo) { Initialize-AhmDemoMode }
    $ui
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
    $ui.JobTimer.Stop()
    $ui.RefreshTimer.Stop()
    if (-not $ui.Demo) {
        try { Save-AhmSettings -Settings $ui.Settings } catch { Write-Warning "Settings were not saved: $_" }
    }
    if ($ui.Current) { try { $ui.Current.PowerShell.Stop() } catch { } }
    if ($ui.Runspace) { $ui.Runspace.Dispose() }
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
        [scriptblock] $OnWarning
    )
    $script:Ui.Queue.Enqueue(@{
            Kind = $Kind; ScriptBlock = $ScriptBlock; Parameters = $Parameters; Status = $Status
            OnComplete = $OnComplete; OnWarning = $OnWarning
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
        try { & $job.OnComplete $output $failure $errors }
        catch { Show-AhmError "Something went wrong while showing the result: $($_.Exception.Message)" }
    }
    Start-AhmNextJob
    if (-not $ui.Current) { $ui.JobTimer.Stop() }
}

function Set-AhmBusy {
    param([bool] $Busy, [string] $Message)
    $ui = $script:Ui
    $ui.BusyBar.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    if ($Message) { $ui.StatusText.Text = $Message }
    $ui.SignInButton.IsEnabled = -not $Busy -and -not $ui.Demo
    $ui.RefreshButton.IsEnabled = -not $Busy -and $null -ne $ui.HostPoolCombo.SelectedItem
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
    Invoke-AhmBackground -Kind 'Refresh' -Status "Checking $($pool.Name)…" -Parameters @{ HostPool = $pool; Settings = $ui.Settings } -ScriptBlock {
        param($HostPool, [hashtable]$Settings)
        Get-AhmPoolSnapshot -HostPool $HostPool -Settings $Settings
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
    $ui.Rows.Clear()
    foreach ($row in $Snapshot.Rows) { $ui.Rows.Add($row) }
    if ($selectedName) {
        $again = $ui.Rows | Where-Object HostName -eq $selectedName | Select-Object -First 1
        if ($again) { $ui.HostGrid.SelectedItem = $again }
    }
    Update-AhmSummary
    Update-AhmDetail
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
    $text = $ui.SearchBox.Text
    if ([string]::IsNullOrWhiteSpace($text)) { return $true }
    $pattern = "*$($text.Trim())*"
    ($Row.VmName -like $pattern) -or ($Row.HostName -like $pattern) -or ($Row.AssignedUser -like $pattern) -or ($Row.IssueSummary -like $pattern) -or ($Row.Status -like $pattern) -or ($Row.SessionUsers -like $pattern)
}

function Update-AhmSummary {
    $ui = $script:Ui
    $rows = @($ui.Rows)
    $visible = @($ui.View | ForEach-Object { $_ }).Count
    $ui.TotalText.Text = if ($rows.Count -eq $visible) { "$($rows.Count) session hosts" } else { "$visible of $($rows.Count) session hosts" }
    $ui.CriticalText.Text = "$(@($rows | Where-Object State -eq 'Critical').Count) critical"
    $ui.WarningText.Text = "$(@($rows | Where-Object State -eq 'Warning').Count) warning"
    $ui.OkText.Text = "$(@($rows | Where-Object State -in 'QuickOK', 'Ready').Count) OK"
    $ui.SnapshotText.Text = if ($ui.Snapshot) { "Quick check at $($ui.Snapshot.TakenAt.ToLocalTime().ToString('T'))" } else { '' }
}

function Update-AhmDetail {
    $ui = $script:Ui
    $row = $ui.HostGrid.SelectedItem
    $ui.DetailContent.DataContext = $row
    $ui.DetailContent.Visibility = if ($row) { 'Visible' } else { 'Collapsed' }
    $ui.DetailEmptyText.Visibility = if ($row) { 'Collapsed' } else { 'Visible' }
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
