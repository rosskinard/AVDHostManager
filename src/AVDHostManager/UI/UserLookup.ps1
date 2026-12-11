# "Find user" window: search for a person or VM, pick from several matches, see why the desktop may be
# unavailable, and jump to a desktop in the main grid. One window at a time; it stays open beside the grid.

function Show-AhmUserLookupWindow {
    $ui = $script:Ui
    if ($ui.Lookup -and $ui.Lookup.Window.IsVisible) {
        $ui.Lookup.Window.Activate()
        $null = $ui.Lookup.QueryBox.Focus()   # Focus() returns bool; not suppressing it leaks to output
        return
    }
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Find user" Width="820" Height="700" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" ResizeMode="CanResizeWithGrip" Background="#F4F5F7">
  <Window.Resources>
    <Style x:Key="SeverityBadge" TargetType="Border">
      <Setter Property="CornerRadius" Value="3"/>
      <Setter Property="Padding" Value="6,0"/>
      <Setter Property="Background" Value="#E5E7EB"/>
      <Style.Triggers>
        <DataTrigger Binding="{Binding Severity}" Value="Critical"><Setter Property="Background" Value="#F8D3D7"/></DataTrigger>
        <DataTrigger Binding="{Binding Severity}" Value="Warning"><Setter Property="Background" Value="#FCEBB6"/></DataTrigger>
        <DataTrigger Binding="{Binding Severity}" Value="Info"><Setter Property="Background" Value="#DCE7F7"/></DataTrigger>
        <DataTrigger Binding="{Binding Severity}" Value="OK"><Setter Property="Background" Value="#D3ECDD"/></DataTrigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="StateBadge" TargetType="Border">
      <Setter Property="CornerRadius" Value="3"/>
      <Setter Property="Padding" Value="7,1"/>
      <Setter Property="Background" Value="#E5E7EB"/>
      <Style.Triggers>
        <DataTrigger Binding="{Binding State}" Value="Critical"><Setter Property="Background" Value="#F8D3D7"/></DataTrigger>
        <DataTrigger Binding="{Binding State}" Value="Warning"><Setter Property="Background" Value="#FCEBB6"/></DataTrigger>
        <DataTrigger Binding="{Binding State}" Value="QuickOK"><Setter Property="Background" Value="#D3ECDD"/></DataTrigger>
        <DataTrigger Binding="{Binding State}" Value="Ready"><Setter Property="Background" Value="#B5DEC5"/></DataTrigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="SectionHeader" TargetType="TextBlock">
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,14,0,6"/>
    </Style>
  </Window.Resources>
  <DockPanel Margin="14">
    <StackPanel DockPanel.Dock="Top">
      <TextBlock TextWrapping="Wrap" Foreground="#374151" Margin="0,0,0,8"
                 Text="Type a full name, an email address or a VM name. Every personal host pool is searched, and the usual reasons a desktop is not available are checked. Nothing is changed."/>
      <DockPanel>
        <Button x:Name="SearchButton" DockPanel.Dock="Right" Content="Search" IsDefault="True" Padding="14,3" Margin="8,0,0,0"/>
        <TextBox x:Name="QueryBox" Height="26" VerticalContentAlignment="Center"/>
      </DockPanel>
      <TextBlock x:Name="LookupStatus" Foreground="#6B7280" TextWrapping="Wrap" Margin="0,6,0,0"/>
    </StackPanel>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,10,0,0">
      <Button x:Name="CopyButton" Content="Copy as text" Padding="14,4" Margin="0,0,8,0" IsEnabled="False"/>
      <Button x:Name="CloseButton" Content="Close" Padding="14,4"/>
    </StackPanel>
    <Grid Margin="0,10,0,0">
      <DockPanel x:Name="CandidatePanel" Visibility="Collapsed">
        <TextBlock DockPanel.Dock="Top" Text="More than one person matches. Choose one:" Margin="0,0,0,6"/>
        <Button x:Name="PickButton" DockPanel.Dock="Bottom" Content="Check this person" HorizontalAlignment="Left" Padding="14,3" Margin="0,8,0,0"/>
        <ListBox x:Name="CandidateList" DisplayMemberPath="Display"/>
      </DockPanel>
      <Border x:Name="ResultPanel" Visibility="Collapsed" Background="White" BorderBrush="#DDE1E6" BorderThickness="1">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel Margin="16,14">
            <TextBlock x:Name="WhoText" FontSize="19" FontWeight="SemiBold"/>
            <TextBlock x:Name="WhoDetail" Foreground="#6B7280" TextWrapping="Wrap"/>
            <Border x:Name="VerdictBorder" CornerRadius="4" Padding="10,7" Margin="0,10,0,0">
              <TextBlock x:Name="VerdictText" TextWrapping="Wrap" FontWeight="SemiBold"/>
            </Border>
            <TextBlock Text="What was checked" Style="{StaticResource SectionHeader}"/>
            <ItemsControl x:Name="CheckList">
              <ItemsControl.ItemTemplate>
                <DataTemplate>
                  <Border BorderBrush="#E5E7EB" BorderThickness="1" CornerRadius="4" Padding="10,7" Margin="0,0,0,6">
                    <StackPanel>
                      <StackPanel Orientation="Horizontal">
                        <Border Style="{StaticResource SeverityBadge}" VerticalAlignment="Center">
                          <TextBlock Text="{Binding Severity}" FontSize="11"/>
                        </Border>
                        <TextBlock Text="{Binding Title}" FontWeight="SemiBold" Margin="8,0,0,0" VerticalAlignment="Center"/>
                        <TextBlock Text="{Binding Target}" Foreground="#6B7280" Margin="8,0,0,0" VerticalAlignment="Center"/>
                      </StackPanel>
                      <TextBlock Text="{Binding Detail}" TextWrapping="Wrap" Margin="0,4,0,0" Foreground="#374151"/>
                    </StackPanel>
                  </Border>
                </DataTemplate>
              </ItemsControl.ItemTemplate>
            </ItemsControl>
            <TextBlock Text="Desktops" Style="{StaticResource SectionHeader}"/>
            <TextBlock x:Name="NoHostText" Text="None." Foreground="#6B7280" Visibility="Collapsed"/>
            <ItemsControl x:Name="HostList">
              <ItemsControl.ItemTemplate>
                <DataTemplate>
                  <Border BorderBrush="#E5E7EB" BorderThickness="1" CornerRadius="4" Padding="10,7" Margin="0,0,0,6">
                    <DockPanel>
                      <Button DockPanel.Dock="Right" Content="Show in grid" Padding="10,2" VerticalAlignment="Center"
                              ToolTip="Select this host in the main window, where its fixes are"/>
                      <StackPanel>
                        <StackPanel Orientation="Horizontal">
                          <Border Style="{StaticResource StateBadge}" VerticalAlignment="Center">
                            <TextBlock Text="{Binding StateLabel}" FontSize="12"/>
                          </Border>
                          <TextBlock Text="{Binding VmName}" FontWeight="SemiBold" Margin="8,0,0,0" VerticalAlignment="Center"/>
                          <TextBlock Text="{Binding LookupPoolName}" Foreground="#6B7280" Margin="8,0,0,0" VerticalAlignment="Center"/>
                        </StackPanel>
                        <TextBlock Margin="0,4,0,0" Foreground="#374151" TextWrapping="Wrap">
                          <Run Text="Power:"/> <Run Text="{Binding PowerStateLabel, Mode=OneWay}"/>
                          <Run Text="   AVD status:"/> <Run Text="{Binding Status, Mode=OneWay}"/>
                          <Run Text="   Sessions:"/> <Run Text="{Binding SessionSummary, Mode=OneWay}"/>
                        </TextBlock>
                      </StackPanel>
                    </DockPanel>
                  </Border>
                </DataTemplate>
              </ItemsControl.ItemTemplate>
            </ItemsControl>
          </StackPanel>
        </ScrollViewer>
      </Border>
    </Grid>
  </DockPanel>
</Window>
'@
    $window = New-AhmDialog -Xaml $xaml -Owner $ui.Window
    $lookup = @{ Window = $window; Result = $null }
    foreach ($name in 'QueryBox', 'SearchButton', 'LookupStatus', 'CopyButton', 'CandidatePanel', 'PickButton', 'CandidateList', 'ResultPanel',
        'WhoText', 'WhoDetail', 'VerdictBorder', 'VerdictText', 'CheckList', 'NoHostText', 'HostList') {
        $lookup[$name] = $window.FindName($name)
    }
    $ui.Lookup = $lookup
    $lookup.SearchButton.Add_Click({ Start-AhmUserLookup -Query $script:Ui.Lookup.QueryBox.Text })
    $pick = {
        $choice = $script:Ui.Lookup.CandidateList.SelectedItem
        if ($choice) { Start-AhmUserLookup -Query $script:Ui.Lookup.QueryBox.Text -User $choice }
    }
    $lookup.PickButton.Add_Click($pick)
    $lookup.CandidateList.Add_MouseDoubleClick($pick)
    $lookup.CopyButton.Add_Click({ if ($script:Ui.Lookup.Result) { Set-Clipboard -Value (Format-AhmLookupText -Result $script:Ui.Lookup.Result) } })
    # Not IsCancel: this window is non-modal (.Show()), where IsCancel's DialogResult-on-click does nothing.
    $lookup.CloseButton = $window.FindName('CloseButton')
    $lookup.CloseButton.Add_Click({ [System.Windows.Window]::GetWindow($this).Close() })
    $lookup.HostList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler] {
            param($sender, $e)
            $row = $e.OriginalSource.DataContext
            if ($row) { Show-AhmHostInGrid -Row $row }
        })
    $window.Add_Closed({ $script:Ui.Lookup = $null })
    $window.Show()
    $null = $lookup.QueryBox.Focus()   # Focus() returns bool; not suppressing it leaks to output
}

function Start-AhmUserLookup {
    param([string] $Query, $User)
    $ui = $script:Ui
    $lookup = $ui.Lookup
    if (-not $lookup) { return }
    if ([string]::IsNullOrWhiteSpace($Query) -and -not $User) { $lookup.LookupStatus.Text = 'Type a name, an email address or a VM name.'; return }
    if ($ui.Demo) {
        try { Set-AhmLookupResult -Result (Invoke-AhmDemoUserLookup -Query $Query -Snapshot $ui.Snapshot -Settings $ui.Settings -User $User) }
        catch { $lookup.LookupStatus.Text = $_.Exception.Message }
        return
    }
    if (Test-AhmJobPending -Kind 'Lookup') { $lookup.LookupStatus.Text = 'A search is already running.'; return }
    $lookup.SearchButton.IsEnabled = $false
    $lookup.LookupStatus.Text = 'Searching…'
    $parameters = @{ Query = $Query; HostPools = @($ui.AllHostPools | Where-Object IsPersonal); Settings = $ui.Settings }
    if ($User) { $parameters.User = $User }
    Invoke-AhmBackground -Kind 'Lookup' -Status "Looking up $(if ($User) { $User.DisplayName } else { $Query.Trim() })…" -Parameters $parameters -ScriptBlock {
        param([string]$Query, $HostPools, [hashtable]$Settings, $User)
        $params = @{ Query = $Query; HostPools = $HostPools; Settings = $Settings }
        if ($User) { $params.User = $User }
        Invoke-AhmUserLookup @params
    } -OnComplete {
        param($output, $failure, $errors)
        $ui = $script:Ui
        $ui.StatusText.Text = 'User lookup finished.'
        if (-not $ui.Lookup) { return }
        $ui.Lookup.SearchButton.IsEnabled = $true
        if ($failure) { $ui.Lookup.LookupStatus.Text = "The search failed: $($failure.Message)"; return }
        Set-AhmLookupResult -Result ($output | Where-Object { $_ -and $_.PSObject.Properties['Kind'] } | Select-Object -First 1)
    }
}

function Set-AhmLookupResult {
    param([Parameter(Mandatory)] $Result)
    $lookup = $script:Ui.Lookup
    if (-not $lookup) { return }
    $lookup.Result = $Result
    $lookup.CandidatePanel.Visibility = 'Collapsed'
    $lookup.ResultPanel.Visibility = 'Collapsed'
    $lookup.CopyButton.IsEnabled = $false
    $notes = @(@($Result.DirectoryMessage) + @($Result.Errors) | Where-Object { $_ })
    switch ($Result.Kind) {
        'Candidates' {
            $lookup.CandidateList.ItemsSource = @($Result.Candidates)
            $lookup.CandidateList.SelectedIndex = 0
            $lookup.CandidatePanel.Visibility = 'Visible'
            $lookup.LookupStatus.Text = (@("$(@($Result.Candidates).Count) people match '$($Result.Query)'.") + $notes) -join ' '
        }
        'NotFound' {
            $lookup.LookupStatus.Text = (@("Nobody and no VM matches '$($Result.Query)'.") + $notes) -join ' '
        }
        default {
            $user = $Result.User
            $lookup.WhoText.Text = $Result.Who
            $parts = [System.Collections.Generic.List[string]]::new()
            if ($Result.Upn) { $parts.Add($Result.Upn) }
            if ($user -and $user.Department) { $parts.Add($user.Department) }
            if ($user -and $user.JobTitle) { $parts.Add($user.JobTitle) }
            if ($user -and -not $user.Enabled) { $parts.Add('ACCOUNT DISABLED in Entra ID') }
            if ($Result.Upn -and -not ($user -and $user.Id)) { $parts.Add('not found in Entra ID') }
            $lookup.WhoDetail.Text = $parts -join '   ·   '
            $lookup.VerdictText.Text = $Result.Verdict.Text
            $color = switch ($Result.Verdict.Severity) { 'Critical' { '#F8D3D7' } 'Warning' { '#FCEBB6' } default { '#D3ECDD' } }
            $lookup.VerdictBorder.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString($color)
            $lookup.CheckList.ItemsSource = @($Result.Checks)
            $lookup.HostList.ItemsSource = @($Result.Rows)
            $lookup.NoHostText.Visibility = if (@($Result.Rows).Count) { 'Collapsed' } else { 'Visible' }
            $lookup.ResultPanel.Visibility = 'Visible'
            $lookup.CopyButton.IsEnabled = $true
            $lookup.LookupStatus.Text = ($notes -join ' ')
        }
    }
}

function Format-AhmLookupText {
    param([Parameter(Mandatory)] $Result)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("$($Result.Who) $(if ($Result.Upn) { "($($Result.Upn))" })".Trim())
    $lines.Add($Result.Verdict.Text)
    $lines.Add('')
    foreach ($check in $Result.Checks) {
        $target = if ($check.Target) { " [$($check.Target)]" } else { '' }
        $lines.Add("$($check.Severity): $($check.Title)$target")
        if ($check.Detail) { $lines.Add("    $($check.Detail)") }
    }
    if (@($Result.Rows).Count) {
        $lines.Add('')
        foreach ($row in $Result.Rows) { $lines.Add("$($row.VmName) ($($row.LookupPoolName)): $($row.StateLabel), $($row.PowerStateLabel), $($row.Status)") }
    }
    $lines -join "`n"
}

function Show-AhmHostInGrid {
    <#
    .SYNOPSIS
    Selects a host in the main grid, switching host pool first if it is in another one.
    #>
    param([Parameter(Mandatory)] $Row)
    $ui = $script:Ui
    $ui.SearchBox.Text = ''
    $ui.StateFilterCombo.SelectedIndex = 0
    $pool = $Row.LookupPool
    $current = $ui.HostPoolCombo.SelectedItem
    if ($current -and $pool -and $current.Id -ne $pool.Id) {
        $target = @($ui.HostPoolCombo.ItemsSource) | Where-Object Id -eq $pool.Id | Select-Object -First 1
        if (-not $target) {
            $ui.StatusText.Text = "$($pool.Name) is not in the host pool list (in demo mode only the sample pool is)."
            return
        }
        $ui.PendingSelect = $Row.HostName
        $ui.HostPoolCombo.SelectedItem = $target
        $ui.Window.Activate()
        return
    }
    $match = $ui.Rows | Where-Object HostName -eq $Row.HostName | Select-Object -First 1
    if ($match) {
        $ui.HostGrid.SelectedItem = $match
        $ui.HostGrid.ScrollIntoView($match)
        $ui.Window.Activate()
    }
    else { $ui.StatusText.Text = "$($Row.VmName) is not in the grid yet; refresh the host pool." }
}
