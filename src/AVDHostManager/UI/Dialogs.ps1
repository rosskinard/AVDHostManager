# Dialogs for running fixes: choose an action, confirm it, see the results.

function New-AhmDialog {
    param([Parameter(Mandatory)] [string] $Xaml, $Owner)
    $window = [System.Windows.Markup.XamlReader]::Parse($Xaml)
    if ($Owner) { $window.Owner = $Owner }
    $window
}

function Show-AhmActionPicker {
    <#
    .SYNOPSIS
    Lets the operator pick one fix for the selected hosts, or the recommended fix for each.
    Returns @{ Recommended = $bool; RemediationId = id } or $null.
    #>
    param([Parameter(Mandatory)] [object[]] $Rows, $Owner)
    $choices = [System.Collections.Generic.List[object]]::new()
    $withIssues = @($Rows | Where-Object { @($_.Findings).Count -gt 0 })
    $choices.Add([pscustomobject]@{
            Recommended = $true; RemediationId = $null
            Display     = "Recommended fix for each host — the least disruptive fix you can run for its worst issue ($($withIssues.Count) of $($Rows.Count) hosts)"
        })
    $counts = [ordered]@{}
    foreach ($row in $Rows) {
        $ids = @($row.Findings | ForEach-Object { $_.Remediations } | Where-Object Allowed | ForEach-Object Id | Sort-Object -Unique)
        foreach ($id in $ids) { $counts[$id] = 1 + [int]$counts[$id] }
    }
    foreach ($id in $script:AhmRemediationCatalogue.Keys) {
        if (-not $counts.Contains($id)) { continue }
        $definition = $script:AhmRemediationCatalogue[$id]
        $choices.Add([pscustomobject]@{ Recommended = $false; RemediationId = $id; Display = "$($definition.Name) ($($counts[$id]) of $($Rows.Count) hosts)" })
    }
    if ($choices.Count -eq 1 -and $withIssues.Count -eq 0) {
        $null = [System.Windows.MessageBox]::Show($Owner, 'None of the selected hosts has an issue with a fix you are allowed to run.', 'AVD Host Manager', 'OK', 'Information')
        return $null
    }
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Fix selected hosts" Width="620" Height="420" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="CanResizeWithGrip">
  <DockPanel Margin="14">
    <TextBlock DockPanel.Dock="Top" TextWrapping="Wrap" Margin="0,0,0,10"
               Text="Choose what to do. Only fixes that apply to the selected hosts and that you have permission for are listed. You confirm the details on the next screen."/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="NextButton" Content="Next" IsDefault="True" Padding="14,4" Margin="0,0,8,0"/>
      <Button Content="Cancel" IsCancel="True" Padding="14,4"/>
    </StackPanel>
    <ListBox x:Name="ChoiceList" DisplayMemberPath="Display"/>
  </DockPanel>
</Window>
'@
    $dialog = New-AhmDialog -Xaml $xaml -Owner $Owner
    $list = $dialog.FindName('ChoiceList')
    $list.ItemsSource = $choices
    $list.SelectedIndex = 0
    $accept = { $w = [System.Windows.Window]::GetWindow($this); if ($w.FindName('ChoiceList').SelectedItem) { $w.DialogResult = $true } }
    $dialog.FindName('NextButton').Add_Click($accept)
    $list.Add_MouseDoubleClick($accept)
    if (-not $dialog.ShowDialog()) { return $null }
    $choice = $list.SelectedItem
    @{ Recommended = $choice.Recommended; RemediationId = $choice.RemediationId }
}

function Show-AhmConfirmDialog {
    <#
    .SYNOPSIS
    Shows exactly what will run on which hosts and collects the run options. Returns the options or $null.
    #>
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] [object[]] $Batches,
        [Parameter(Mandatory)] [hashtable] $Settings,
        $Owner,
        [switch] $Demo
    )
    $groups = @($Plan.Groups)
    $hostCount = ($groups | ForEach-Object { @($_.Items).Count } | Measure-Object -Sum).Sum
    $disruptive = @($groups | Where-Object { $_.Definition.Disruptive })
    $activeHosts = @($disruptive | ForEach-Object { $_.Items } | Where-Object { @($_.Row.Sessions | Where-Object State -eq 'Active').Count -gt 0 })
    $needsUser = @($groups | Where-Object { $_.Definition.NeedsUser }).Count -gt 0
    $needsCredential = @($groups | Where-Object { $_.Definition.NeedsCredential -eq 'DomainJoinRepair' }).Count -gt 0 -and
    (Get-AhmCredentialSetting -Purpose 'DomainJoinRepair' -Settings $Settings).Provider -eq 'Prompt'
    $waveGroups = @($Batches | Where-Object WaveCount -gt 1 | ForEach-Object Name | Sort-Object -Unique)

    $lines = foreach ($group in $groups) {
        foreach ($item in $group.Items) {
            $sessions = @($item.Row.Sessions)
            $sessionText = if ($sessions.Count) { ($sessions | ForEach-Object State) -join ', ' } else { 'no sessions' }
            $user = if ($item.Row.AssignedUser) { $item.Row.AssignedUser } else { 'unassigned' }
            "$($group.Name)  →  $($item.Row.VmName)   ($user; $sessionText)"
        }
    }
    $notes = [System.Collections.Generic.List[string]]::new()
    foreach ($group in $groups) { $notes.Add("$($group.Name): $($group.Definition.Description)") }
    if ($activeHosts.Count) { $notes.Add("$($activeHosts.Count) host(s) had an active session at the last check. Without Force they are skipped.") }
    if ($waveGroups) { $notes.Add("$($waveGroups -join ', ') goes out in waves: about $($Settings.Batch.FirstWavePercent)% of the hosts first, then you approve the rest. A wave stops if more than $($Settings.Batch.StopFailurePercent)% fail.") }
    if ($Plan.Skipped.Count) { $notes.Add("$($Plan.Skipped.Count) selected host(s) are left out: the fix doesn't apply to them or you don't have permission.") }
    if ($Demo) { $notes.Add('Demo mode: nothing is sent to Azure.') }

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Confirm fix" Width="760" Height="640" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="CanResizeWithGrip">
  <DockPanel Margin="16">
    <TextBlock x:Name="HeadingText" DockPanel.Dock="Top" FontSize="17" FontWeight="SemiBold" Margin="0,0,0,8"/>
    <ItemsControl x:Name="NotesList" DockPanel.Dock="Top" Margin="0,0,0,8">
      <ItemsControl.ItemTemplate>
        <DataTemplate><TextBlock Text="{Binding}" TextWrapping="Wrap" Margin="0,0,0,4" Foreground="#374151"/></DataTemplate>
      </ItemsControl.ItemTemplate>
    </ItemsControl>
    <StackPanel DockPanel.Dock="Bottom">
      <StackPanel x:Name="UserPanel" Orientation="Horizontal" Margin="0,8,0,0" Visibility="Collapsed">
        <TextBlock Text="User to assign (name@domain)" VerticalAlignment="Center" Width="230"/>
        <TextBox x:Name="UserBox" Width="320"/>
      </StackPanel>
      <StackPanel x:Name="CredentialPanel" Margin="0,8,0,0" Visibility="Collapsed">
        <TextBlock Text="Domain account, needed only for AD DS or hybrid joined VMs. It is used for this run and not stored." TextWrapping="Wrap" Foreground="#374151" Margin="0,0,0,4"/>
        <StackPanel Orientation="Horizontal">
          <TextBlock Text="User (DOMAIN\name)" VerticalAlignment="Center" Width="140"/>
          <TextBox x:Name="CredUserBox" Width="220" Margin="0,0,12,0"/>
          <TextBlock Text="Password" VerticalAlignment="Center" Width="70"/>
          <PasswordBox x:Name="CredPasswordBox" Width="200"/>
        </StackPanel>
      </StackPanel>
      <CheckBox x:Name="ForceCheck" Margin="0,6,0,0" Visibility="Collapsed"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
        <Button x:Name="DryRunButton" Content="Dry run" IsDefault="True" Padding="14,4" Margin="0,0,8,0"
                ToolTip="Checks live state and lists what would happen, without changing anything"/>
        <Button x:Name="RunButton" Padding="14,4" Margin="0,0,8,0"/>
        <Button Content="Cancel" IsCancel="True" Padding="14,4"/>
      </StackPanel>
    </StackPanel>
    <ListBox x:Name="TargetList"/>
  </DockPanel>
</Window>
'@
    $dialog = New-AhmDialog -Xaml $xaml -Owner $Owner
    $dialog.FindName('HeadingText').Text = "Fix $hostCount session host(s)"
    $dialog.FindName('NotesList').ItemsSource = $notes
    $dialog.FindName('TargetList').ItemsSource = @($lines)
    if ($needsUser) { $dialog.FindName('UserPanel').Visibility = 'Visible' }
    if ($needsCredential) { $dialog.FindName('CredentialPanel').Visibility = 'Visible' }
    $force = $dialog.FindName('ForceCheck')
    if ($disruptive.Count) {
        $force.Visibility = 'Visible'
        $force.Content = "Force: message users who have an active session, wait $($Settings.ForceWaitMinutes) minutes, then go ahead"
    }
    $dialog.FindName('RunButton').Content = "Run now — changes $hostCount host(s)"
    # Two buttons, not one button whose meaning depends on a checkbox someone could leave in either
    # state without noticing: each one carries its own DryRun value, so there's nothing to misread.
    $chosen = @{ DryRun = $null }
    $validate = {
        $w = [System.Windows.Window]::GetWindow($this)
        $panel = $w.FindName('UserPanel')
        if ($panel.Visibility -eq 'Visible' -and -not $w.FindName('UserBox').Text.Trim()) {
            $null = [System.Windows.MessageBox]::Show($w, 'Enter the user to assign.', 'AVD Host Manager', 'OK', 'Information')
            return $false
        }
        $true
    }
    $dialog.FindName('DryRunButton').Add_Click({ if (& $validate) { $chosen.DryRun = $true; [System.Windows.Window]::GetWindow($this).DialogResult = $true } })
    $dialog.FindName('RunButton').Add_Click({ if (& $validate) { $chosen.DryRun = $false; [System.Windows.Window]::GetWindow($this).DialogResult = $true } })
    if (-not $dialog.ShowDialog()) { return $null }

    $credential = $null
    $credUser = $dialog.FindName('CredUserBox').Text.Trim()
    $password = $dialog.FindName('CredPasswordBox').SecurePassword
    if ($needsCredential -and $credUser -and $password.Length) { $credential = [pscredential]::new($credUser, $password.Copy()) }
    @{
        DryRun     = [bool]$chosen.DryRun
        Force      = [bool]$force.IsChecked
        AssignUser = $dialog.FindName('UserBox').Text.Trim()
        Credential = $credential
    }
}

function Show-AhmResultsWindow {
    <#
    .SYNOPSIS
    Shows one row per host with the outcome; selecting a row shows every step taken.
    #>
    param(
        [Parameter(Mandatory)] [object[]] $Results,
        [Parameter(Mandatory)] [string] $Title,
        $Owner
    )
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1000" Height="600" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="CanResizeWithGrip">
  <Window.Resources>
    <Style x:Key="OutcomeBadge" TargetType="Border">
      <Setter Property="CornerRadius" Value="3"/>
      <Setter Property="Padding" Value="7,1"/>
      <Setter Property="Background" Value="#E5E7EB"/>
      <Style.Triggers>
        <DataTrigger Binding="{Binding Outcome}" Value="Succeeded"><Setter Property="Background" Value="#D3ECDD"/></DataTrigger>
        <DataTrigger Binding="{Binding Outcome}" Value="Failed"><Setter Property="Background" Value="#F8D3D7"/></DataTrigger>
        <DataTrigger Binding="{Binding Outcome}" Value="Skipped"><Setter Property="Background" Value="#FCEBB6"/></DataTrigger>
        <DataTrigger Binding="{Binding Outcome}" Value="DryRun"><Setter Property="Background" Value="#DCE7F7"/></DataTrigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>
  <DockPanel Margin="14">
    <TextBlock x:Name="SummaryText" DockPanel.Dock="Top" FontWeight="SemiBold" Margin="0,0,0,8"/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="CopyButton" Content="Copy as text" Padding="14,4" Margin="0,0,8,0"/>
      <Button x:Name="CloseButton" Content="Close" Padding="14,4"/>
    </StackPanel>
    <DataGrid x:Name="ResultGrid" AutoGenerateColumns="False" IsReadOnly="True" HeadersVisibility="Column"
              GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#EEF0F3" RowDetailsVisibilityMode="VisibleWhenSelected"
              CanUserAddRows="False" Background="White">
      <DataGrid.Columns>
        <DataGridTemplateColumn Header="Outcome" Width="100" SortMemberPath="Outcome">
          <DataGridTemplateColumn.CellTemplate>
            <DataTemplate>
              <Border Style="{StaticResource OutcomeBadge}" HorizontalAlignment="Left" Margin="4,2">
                <TextBlock Text="{Binding Outcome}" FontSize="12"/>
              </Border>
            </DataTemplate>
          </DataGridTemplateColumn.CellTemplate>
        </DataGridTemplateColumn>
        <DataGridTextColumn Header="VM" Binding="{Binding VmName}" Width="130"/>
        <DataGridTextColumn Header="Action" Binding="{Binding Action}" Width="170"/>
        <DataGridTemplateColumn Header="Message" Width="*">
          <DataGridTemplateColumn.CellTemplate>
            <DataTemplate><TextBlock Text="{Binding Message}" TextWrapping="Wrap" Margin="2"/></DataTemplate>
          </DataGridTemplateColumn.CellTemplate>
        </DataGridTemplateColumn>
      </DataGrid.Columns>
      <DataGrid.RowDetailsTemplate>
        <DataTemplate>
          <TextBlock Text="{Binding StepsText}" TextWrapping="Wrap" Margin="110,4,8,8" Foreground="#374151" FontFamily="Consolas" FontSize="12"/>
        </DataTemplate>
      </DataGrid.RowDetailsTemplate>
    </DataGrid>
  </DockPanel>
</Window>
'@
    $window = New-AhmDialog -Xaml $xaml -Owner $Owner
    $window.Title = $Title
    $grid = $window.FindName('ResultGrid')
    $grid.ItemsSource = $Results
    $counts = $Results | Group-Object Outcome | ForEach-Object { "$($_.Count) $($_.Name.ToLowerInvariant())" }
    $window.FindName('SummaryText').Text = "$($Results.Count) result(s): $($counts -join ', '). Select a row to see each step. Everything is in the audit log."
    $window.Tag = $Results
    $window.FindName('CopyButton').Add_Click({
            $w = [System.Windows.Window]::GetWindow($this)
            $text = ($w.Tag | ForEach-Object { "$($_.VmName)`t$($_.Action)`t$($_.Outcome)`t$($_.Message)`n`t" + ($_.Steps -join "`n`t") }) -join "`n"
            Set-Clipboard -Value $text
        })
    # Not IsCancel: this window is non-modal (.Show()), where IsCancel's DialogResult-on-click does nothing.
    $window.FindName('CloseButton').Add_Click({ [System.Windows.Window]::GetWindow($this).Close() })
    $window.Show()
    $window
}

function Get-AhmDeepScanScope {
    <#
    .SYNOPSIS
    The choices for a deep check: selected hosts, hosts with issues, or every host. Only running VMs can
    be checked, so each choice counts those.
    #>
    param([object[]] $AllRows = @(), [object[]] $SelectedRows = @())
    $running = { param($rows) @($rows | Where-Object PowerState -eq 'running') }
    @(
        [pscustomobject]@{ Key = 'Selected'; Rows = & $running $SelectedRows; Total = @($SelectedRows).Count; Label = 'The selected hosts' }
        [pscustomobject]@{ Key = 'Issues'; Rows = & $running @($AllRows | Where-Object State -in 'Critical', 'Warning'); Total = @($AllRows | Where-Object State -in 'Critical', 'Warning').Count; Label = 'Hosts with issues' }
        [pscustomobject]@{ Key = 'All'; Rows = & $running $AllRows; Total = @($AllRows).Count; Label = 'Every host in the pool' }
    ) | ForEach-Object {
        $_ | Add-Member -NotePropertyName Display -NotePropertyValue "$($_.Label): $($_.Rows.Count) running of $($_.Total)" -PassThru
    }
}

function Show-AhmDeepScanPicker {
    <#
    .SYNOPSIS
    Asks which hosts to deep-check. Returns the rows to check, or $null.
    #>
    param([object[]] $AllRows = @(), [object[]] $SelectedRows = @(), [hashtable] $Settings, $Owner)
    $scopes = @(Get-AhmDeepScanScope -AllRows $AllRows -SelectedRows $SelectedRows)
    $concurrency = if ($Settings.Concurrency.DeepScan) { $Settings.Concurrency.DeepScan } else { 20 }
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Deep check" Width="560" Height="340" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="NoResize">
  <DockPanel Margin="14">
    <TextBlock x:Name="IntroText" DockPanel.Dock="Top" TextWrapping="Wrap" Margin="0,0,0,10"/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="RunButton" Content="Run deep check" IsDefault="True" Padding="14,4" Margin="0,0,8,0"/>
      <Button Content="Cancel" IsCancel="True" Padding="14,4"/>
    </StackPanel>
    <ListBox x:Name="ScopeList" DisplayMemberPath="Display"/>
  </DockPanel>
</Window>
'@
    $dialog = New-AhmDialog -Xaml $xaml -Owner $Owner
    $dialog.FindName('IntroText').Text = "Runs a read-only script on each VM through Run Command: disk space, pending restart, Windows Update and Intune state, agent services and installer errors, the SxS listener, logons and the domain join. Nothing is changed. Each VM takes about a minute; $concurrency run at a time. VMs that are off are skipped, not started."
    $list = $dialog.FindName('ScopeList')
    $list.ItemsSource = $scopes
    $list.SelectedIndex = if ($scopes[0].Rows.Count) { 0 } elseif ($scopes[1].Rows.Count) { 1 } else { 2 }
    $accept = {
        $w = [System.Windows.Window]::GetWindow($this)
        $choice = $w.FindName('ScopeList').SelectedItem
        if ($choice -and $choice.Rows.Count) { $w.DialogResult = $true }
    }
    $dialog.FindName('RunButton').Add_Click($accept)
    $list.Add_MouseDoubleClick($accept)
    if (-not $dialog.ShowDialog()) { return $null }
    @($list.SelectedItem.Rows)
}

# --- Reports -----------------------------------------------------------------------------------------

function Get-AhmGridFilterText {
    <#
    .SYNOPSIS
    Describes the grid's current filter and search, for the report header. Empty when nothing is filtered.
    #>
    $ui = $script:Ui
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($ui.StateFilterCombo.SelectedIndex -gt 0) { $parts.Add("shown: $($ui.StateFilterCombo.SelectedItem.Content)") }
    if (-not [string]::IsNullOrWhiteSpace($ui.SearchBox.Text)) { $parts.Add("search: '$($ui.SearchBox.Text.Trim())'") }
    foreach ($property in @($ui.ColumnFilters.Keys | Sort-Object)) {
        $values = @($ui.ColumnFilters[$property] | Sort-Object | ForEach-Object { if ($_) { $_ } else { '(blank)' } })
        $shown = (@($values | Select-Object -First 4) -join ', ') + $(if ($values.Count -gt 4) { " and $($values.Count - 4) more" })
        $parts.Add("$(Get-AhmColumnDisplayName $property): $shown")
    }
    $parts -join ', '
}

function Get-AhmReportFileName {
    param([Parameter(Mandatory)] [string] $PoolName, [datetime] $Now = [datetime]::Now)
    $safe = $PoolName -replace '[^\w\-\.]', '_'
    "avd-$safe-$($Now.ToString('yyyyMMdd-HHmm'))"
}

function Save-AhmReportInteractive {
    <#
    .SYNOPSIS
    Asks where to save, then writes the hosts visible in the grid as HTML or CSV.
    #>
    $ui = $script:Ui
    if (-not $ui.Snapshot) { return }
    $rows = @($ui.View | ForEach-Object { $_ })
    if (-not $rows) { Show-AhmError 'No hosts are shown in the grid, so there is nothing to export. Clear the filter or search first.'; return }
    $dialog = [Microsoft.Win32.SaveFileDialog]::new()
    $dialog.Title = 'Export report'
    $dialog.Filter = 'HTML report (*.html)|*.html|CSV for Excel (*.csv)|*.csv'
    $dialog.FileName = Get-AhmReportFileName -PoolName $ui.Snapshot.HostPool.Name
    $dialog.AddExtension = $true
    $dialog.OverwritePrompt = $true
    $folder = $ui.Settings.Reports.LastFolder
    if ($folder -and (Test-Path -LiteralPath $folder)) { $dialog.InitialDirectory = $folder }
    if (-not $dialog.ShowDialog($ui.Window)) { return }
    try {
        $operator = if ($ui.Demo) { 'demo mode' } else { $ui.AccountText.Text }
        $file = Export-AhmReport -HostPool $ui.Snapshot.HostPool -Rows $rows -AllRows @($ui.Rows) -Path $dialog.FileName `
            -FilterText (Get-AhmGridFilterText) -Operator $operator -SnapshotTime $ui.Snapshot.TakenAt -Settings $ui.Settings -NoAudit:$ui.Demo
        $ui.Settings.Reports.LastFolder = Split-Path -Parent $file.FullName
        $ui.StatusText.Text = "Saved $($rows.Count) host(s) to $($file.FullName)."
        $answer = [System.Windows.MessageBox]::Show($ui.Window, "Saved $($rows.Count) host(s) to`n$($file.FullName)`n`nIt contains user and machine names from your organization. Open it now?", 'Report saved', 'YesNo', 'Information')
        if ($answer -eq 'Yes') { Invoke-Item -LiteralPath $file.FullName }
    }
    catch { Show-AhmError "The report could not be saved: $($_.Exception.Message)" }
}
