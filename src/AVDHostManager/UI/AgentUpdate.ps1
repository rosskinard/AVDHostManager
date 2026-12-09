# "Agent updates" dialog: shows the host pool's scheduled agent update setting and lets the operator
# change it (design Q26). The setting is read live when the dialog opens; saving asks for confirmation,
# supports a dry run, and is audited. Pooled pools and operators without hostpools/write only see it.

function Get-AhmDemoAgentUpdate {
    [CmdletBinding()]
    param()
    New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'Eastern Standard Time' -Windows @(
        @{ DayOfWeek = 'Saturday'; Hour = 2 }, @{ DayOfWeek = 'Sunday'; Hour = 2 })
}

function Show-AhmAgentUpdateWindow {
    $ui = $script:Ui
    $pool = if ($ui.Snapshot) { $ui.Snapshot.HostPool } else { $ui.HostPoolCombo.SelectedItem }
    if (-not $pool) { return }
    if ($ui.Demo) {
        if (-not $ui.DemoAgentUpdate) { $ui.DemoAgentUpdate = Get-AhmDemoAgentUpdate }
        Open-AhmAgentUpdateDialog -HostPool $pool -Setting $ui.DemoAgentUpdate
        return
    }
    if (Test-AhmJobPending -Kind 'AgentUpdate') { return }
    $ui.AgentUpdatePool = $pool
    Invoke-AhmBackground -Kind 'AgentUpdate' -Status "Reading the agent update setting of $($pool.Name)…" -Parameters @{ HostPool = $pool } -ScriptBlock {
        param($HostPool)
        Get-AhmAgentUpdate -HostPool $HostPool
    } -OnComplete {
        param($output, $failure, $errors)
        if ($failure) { Show-AhmError "The agent update setting could not be read: $($failure.Message)"; return }
        $setting = $output | Where-Object { $_ -and $_.PSObject.Properties['Type'] } | Select-Object -First 1
        if (-not $setting) { Show-AhmError 'The agent update setting could not be read: Azure returned nothing.'; return }
        $script:Ui.StatusText.Text = 'Agent update setting read.'
        Open-AhmAgentUpdateDialog -HostPool $script:Ui.AgentUpdatePool -Setting $setting
    }
}

function Open-AhmAgentUpdateDialog {
    <#
    .SYNOPSIS
    Builds and shows the dialog. Returns the window (shown modelessly unless -NoShow, which the smoke test uses).
    #>
    param([Parameter(Mandatory)] $HostPool, [Parameter(Mandatory)] $Setting, [switch] $NoShow)
    $ui = $script:Ui
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Agent updates" Width="640" SizeToContent="Height" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="NoResize">
  <StackPanel Margin="18">
    <TextBlock x:Name="HeadingText" FontSize="17" FontWeight="SemiBold"/>
    <TextBlock Text="When Azure may update the AVD agent, the side-by-side stack and the monitoring agent on this host pool's VMs." TextWrapping="Wrap" Foreground="#374151" Margin="0,4,0,8"/>
    <Border Background="#F4F5F7" CornerRadius="4" Padding="10,6" Margin="0,0,0,12">
      <TextBlock x:Name="CurrentText" TextWrapping="Wrap"/>
    </Border>
    <RadioButton x:Name="DefaultRadio" GroupName="Type" Content="No schedule: Azure updates the agent whenever a new version is rolled out" Margin="0,0,0,6"/>
    <RadioButton x:Name="ScheduledRadio" GroupName="Type" Content="Only in these maintenance windows (2 hours each)"/>
    <StackPanel x:Name="SchedulePanel" Margin="22,10,0,0">
      <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
        <TextBlock Text="Window 1" Width="90" VerticalAlignment="Center"/>
        <ComboBox x:Name="Day1Combo" Width="130"/>
        <TextBlock Text="from" VerticalAlignment="Center" Margin="10,0,6,0"/>
        <ComboBox x:Name="Hour1Combo" Width="80"/>
      </StackPanel>
      <StackPanel Orientation="Horizontal" Margin="0,0,0,8">
        <CheckBox x:Name="Window2Check" Content="Window 2" Width="90" VerticalAlignment="Center"/>
        <ComboBox x:Name="Day2Combo" Width="130"/>
        <TextBlock Text="from" VerticalAlignment="Center" Margin="10,0,6,0"/>
        <ComboBox x:Name="Hour2Combo" Width="80"/>
      </StackPanel>
      <CheckBox x:Name="LocalTimeCheck" Content="Use each VM's own time zone" Margin="0,4,0,6"/>
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="Time zone" Width="90" VerticalAlignment="Center"/>
        <ComboBox x:Name="ZoneCombo" Width="440" DisplayMemberPath="DisplayName" SelectedValuePath="Id"/>
      </StackPanel>
    </StackPanel>
    <ItemsControl x:Name="NotesList" Margin="0,14,0,0">
      <ItemsControl.ItemTemplate>
        <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap" Margin="0,0,0,4" Foreground="#6B7280"/></DataTemplate>
      </ItemsControl.ItemTemplate>
    </ItemsControl>
    <TextBlock x:Name="MessageText" TextWrapping="Wrap" Margin="0,8,0,0" Foreground="#B91C1C"/>
    <DockPanel Margin="0,14,0,0" LastChildFill="False">
      <CheckBox x:Name="DryRunCheck" Content="Dry run (change nothing, just log what would change)" DockPanel.Dock="Left" VerticalAlignment="Center"/>
      <Button x:Name="CloseButton" Content="Close" Padding="14,3" DockPanel.Dock="Right" IsCancel="True" Margin="8,0,0,0"/>
      <Button x:Name="SaveButton" Content="Save…" Padding="14,3" DockPanel.Dock="Right" ToolTipService.ShowOnDisabled="True"/>
    </DockPanel>
  </StackPanel>
</Window>
'@
    $window = New-AhmDialog -Xaml $xaml -Owner $ui.Window
    $dialog = @{ Window = $window; HostPool = $HostPool; Setting = $Setting }
    foreach ($name in 'HeadingText', 'CurrentText', 'DefaultRadio', 'ScheduledRadio', 'SchedulePanel', 'Day1Combo', 'Hour1Combo', 'Window2Check',
        'Day2Combo', 'Hour2Combo', 'LocalTimeCheck', 'ZoneCombo', 'NotesList', 'MessageText', 'DryRunCheck', 'SaveButton', 'CloseButton') {
        $dialog[$name] = $window.FindName($name)
    }
    $ui.AgentUpdate = $dialog

    $hours = 0..23 | ForEach-Object { '{0:00}:00' -f $_ }
    foreach ($combo in $dialog.Day1Combo, $dialog.Day2Combo) { $combo.ItemsSource = $script:AhmWeekDays }
    foreach ($combo in $dialog.Hour1Combo, $dialog.Hour2Combo) { $combo.ItemsSource = $hours }
    $dialog.ZoneCombo.ItemsSource = [System.TimeZoneInfo]::GetSystemTimeZones()
    $dialog.HeadingText.Text = "Agent updates — $($HostPool.Name)"
    $dialog.DryRunCheck.IsChecked = $ui.Demo

    $access = Get-AhmAgentUpdateAccess -HostPool $HostPool -Access $ui.Access
    $dialog.Access = $access
    Set-AhmAgentUpdateForm -Setting $Setting
    if (-not $access.Allowed) {
        foreach ($name in 'DefaultRadio', 'ScheduledRadio', 'SchedulePanel', 'DryRunCheck', 'SaveButton') { $dialog[$name].IsEnabled = $false }
        $dialog.SaveButton.ToolTip = $access.Reason
        $dialog.MessageText.Text = $access.Reason
    }

    $refresh = { Update-AhmAgentUpdateForm }
    foreach ($name in 'DefaultRadio', 'ScheduledRadio', 'Window2Check', 'LocalTimeCheck') {
        $dialog[$name].Add_Checked($refresh); $dialog[$name].Add_Unchecked($refresh)
    }
    foreach ($name in 'Day1Combo', 'Hour1Combo', 'Day2Combo', 'Hour2Combo', 'ZoneCombo') { $dialog[$name].Add_SelectionChanged($refresh) }
    $dialog.SaveButton.Add_Click({ Save-AhmAgentUpdate })
    $dialog.CloseButton.Add_Click({ $script:Ui.AgentUpdate.Window.Close() })
    $window.Add_Closed({ $script:Ui.AgentUpdate = $null })
    Update-AhmAgentUpdateForm
    if (-not $NoShow) { $null = $window.ShowDialog() }
    $window
}

function Set-AhmAgentUpdateForm {
    param([Parameter(Mandatory)] $Setting)
    $dialog = $script:Ui.AgentUpdate
    $dialog.Setting = $Setting
    $dialog.CurrentText.Text = "Now: $(Format-AhmAgentUpdate $Setting)"
    $windows = @($Setting.Windows)
    $dialog.Loading = $true
    $dialog.ScheduledRadio.IsChecked = $Setting.Type -eq 'Scheduled'
    $dialog.DefaultRadio.IsChecked = $Setting.Type -ne 'Scheduled'
    $first = if ($windows.Count -ge 1) { $windows[0] } else { [pscustomobject]@{ DayOfWeek = 'Saturday'; Hour = 2 } }
    $second = if ($windows.Count -ge 2) { $windows[1] } else { [pscustomobject]@{ DayOfWeek = 'Sunday'; Hour = $first.Hour } }
    $dialog.Day1Combo.SelectedItem = $first.DayOfWeek; $dialog.Hour1Combo.SelectedIndex = $first.Hour
    $dialog.Day2Combo.SelectedItem = $second.DayOfWeek; $dialog.Hour2Combo.SelectedIndex = $second.Hour
    $dialog.Window2Check.IsChecked = $windows.Count -ge 2
    $dialog.LocalTimeCheck.IsChecked = [bool]$Setting.UseSessionHostLocalTime
    $zone = if ($Setting.TimeZone) { $Setting.TimeZone } else { [System.TimeZoneInfo]::Local.Id }
    $dialog.ZoneCombo.SelectedValue = $zone
    $dialog.Loading = $false
}

function Get-AhmAgentUpdateFormSetting {
    <#
    .SYNOPSIS
    The setting as the form now describes it.
    #>
    $dialog = $script:Ui.AgentUpdate
    if (-not $dialog.ScheduledRadio.IsChecked) { return New-AhmAgentUpdateSetting -Type Default }
    $windows = @(@{ DayOfWeek = [string]$dialog.Day1Combo.SelectedItem; Hour = $dialog.Hour1Combo.SelectedIndex })
    if ($dialog.Window2Check.IsChecked) { $windows += @{ DayOfWeek = [string]$dialog.Day2Combo.SelectedItem; Hour = $dialog.Hour2Combo.SelectedIndex } }
    $local = [bool]$dialog.LocalTimeCheck.IsChecked
    New-AhmAgentUpdateSetting -Type Scheduled -UseSessionHostLocalTime $local -TimeZone $(if ($local) { '' } else { [string]$dialog.ZoneCombo.SelectedValue }) -Windows $windows
}

function Update-AhmAgentUpdateForm {
    $ui = $script:Ui
    $dialog = $ui.AgentUpdate
    if (-not $dialog -or $dialog.Loading) { return }
    $scheduled = [bool]$dialog.ScheduledRadio.IsChecked
    $allowed = $dialog.Access.Allowed
    $dialog.SchedulePanel.IsEnabled = $scheduled -and $allowed
    $dialog.Day2Combo.IsEnabled = [bool]$dialog.Window2Check.IsChecked
    $dialog.Hour2Combo.IsEnabled = [bool]$dialog.Window2Check.IsChecked
    $dialog.ZoneCombo.IsEnabled = -not $dialog.LocalTimeCheck.IsChecked
    $setting = Get-AhmAgentUpdateFormSetting
    $rows = if ($ui.Snapshot -and $ui.Snapshot.HostPool.Id -eq $dialog.HostPool.Id) { @($ui.Rows) } else { @() }
    $dialog.NotesList.ItemsSource = @(Get-AhmAgentUpdateNote -Setting $setting -Rows $rows)
    if (-not $allowed) { return }
    $problems = @(Test-AhmAgentUpdateSetting $setting)
    $changed = -not (Test-AhmAgentUpdateEqual $dialog.Setting $setting)
    $dialog.MessageText.Text = $problems -join ' '
    $dialog.SaveButton.IsEnabled = $changed -and -not $problems
    $dialog.SaveButton.ToolTip = if ($problems) { $problems -join ' ' } elseif (-not $changed) { 'Nothing has changed.' } else { "Save: $(Format-AhmAgentUpdate $setting)" }
}

function Save-AhmAgentUpdate {
    param([switch] $NoConfirm)
    $ui = $script:Ui
    $dialog = $ui.AgentUpdate
    if (-not $dialog) { return }
    $setting = Get-AhmAgentUpdateFormSetting
    $dryRun = [bool]$dialog.DryRunCheck.IsChecked
    $pool = $dialog.HostPool
    if (-not $NoConfirm) {
        $verb = if ($dryRun) { 'Dry run — log what would change' } else { 'Change' }
        $text = "$verb the agent update setting of $($pool.Name)?`n`nNow:  $(Format-AhmAgentUpdate $dialog.Setting)`nNew:  $(Format-AhmAgentUpdate $setting)`n`nIt applies to every session host in the pool."
        if ([System.Windows.MessageBox]::Show($dialog.Window, $text, 'Agent updates', 'YesNo', 'Question') -ne 'Yes') { return }
    }
    if ($ui.Demo) {
        $outcome = if ($dryRun) { "Dry run: would change $(Format-AhmAgentUpdate $dialog.Setting) → $(Format-AhmAgentUpdate $setting)" } else { "Demo mode: saved here only, nothing sent to Azure." }
        if (-not $dryRun) { $ui.DemoAgentUpdate = $setting; Set-AhmAgentUpdateForm -Setting $setting; Update-AhmAgentUpdateForm }
        $dialog.MessageText.Text = $outcome
        $ui.StatusText.Text = $outcome
        return
    }
    if (Test-AhmJobPending -Kind 'AgentUpdate') { return }
    $dialog.SaveButton.IsEnabled = $false
    Invoke-AhmBackground -Kind 'AgentUpdate' -Status "Saving the agent update setting of $($pool.Name)…" -Parameters @{ HostPool = $pool; Setting = $setting; Current = $dialog.Setting; DryRun = $dryRun } -ScriptBlock {
        param($HostPool, $Setting, $Current, [bool]$DryRun)
        Set-AhmAgentUpdate -HostPool $HostPool -Setting $Setting -Current $Current -DryRun:$DryRun
    } -OnComplete {
        param($output, $failure, $errors)
        $ui = $script:Ui
        $result = $output | Where-Object { $_ -and $_.PSObject.Properties['Outcome'] } | Select-Object -First 1
        $message = if ($failure) { "The setting was not changed: $($failure.Message)" } elseif ($result) { $result.Message } else { 'No result came back.' }
        $ui.StatusText.Text = $message
        if ($result -and $result.Outcome -eq 'Succeeded' -and $result.Setting -and $ui.Snapshot) {
            $ui.Snapshot.HostPool.AgentUpdateType = $result.Setting.Type
        }
        $dialog = $ui.AgentUpdate
        if (-not $dialog) { return }
        if ($result -and $result.Setting) { Set-AhmAgentUpdateForm -Setting $result.Setting }
        Update-AhmAgentUpdateForm
        $dialog.MessageText.Text = $message
    }
}
