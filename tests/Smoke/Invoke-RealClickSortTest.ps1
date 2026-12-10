#Requires -Version 7.4
<#
.SYNOPSIS
Checks column sorting with real mouse input: opens the main window in demo mode ON SCREEN, moves the
mouse and clicks every column header (away from its filter button), then clicks a filter button.
Needs an interactive Windows desktop; it takes over the mouse for a few seconds. Not part of
Invoke-Tests.ps1. Exit code 0 = pass. Prints one line per column.
#>
[CmdletBinding()]
param([string] $ScreenshotPath)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '../../src/AVDHostManager/AVDHostManager.psd1') -Force
$env:AHM_SETTINGS_PATH = Join-Path ([IO.Path]::GetTempPath()) "ahm-sort-$([guid]::NewGuid()).json"

Add-Type -Namespace AhmTest -Name Mouse -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, System.UIntPtr extra);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(System.IntPtr hwnd);
'@

$failures = [System.Collections.Generic.List[string]]::new()
function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { $failures.Add($Message); Write-Host "  FAIL: $Message" } }

function Wait-Ui([int] $Milliseconds = 250) {
    # Let WPF process input, layout and rendering for a while.
    $frame = [System.Windows.Threading.DispatcherFrame]::new()
    $timer = [System.Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [timespan]::FromMilliseconds($Milliseconds)
    $timer.Add_Tick({ $timer.Stop(); $frame.Continue = $false }.GetNewClosure())
    $timer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}

function Invoke-RealClick($Element, [double] $X, [double] $Y) {
    $point = $Element.PointToScreen([System.Windows.Point]::new($X, $Y))
    $null = [AhmTest.Mouse]::SetCursorPos([int]$point.X, [int]$point.Y)
    Wait-Ui 120
    [AhmTest.Mouse]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)   # left down
    Wait-Ui 60
    [AhmTest.Mouse]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)   # left up
    Wait-Ui 350
}

function Get-Descendant($Root, [type] $Type) {
    $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Root)
    for ($i = 0; $i -lt $count; $i++) {
        $child = [System.Windows.Media.VisualTreeHelper]::GetChild($Root, $i)
        if ($child -is $Type) { $child }
        Get-Descendant $child $Type
    }
}

function Get-Header($Grid, $Column) {
    Get-Descendant $Grid ([System.Windows.Controls.Primitives.DataGridColumnHeader]) | Where-Object { $_.Column -eq $Column -and $_.ActualWidth -gt 0 } | Select-Object -First 1
}

function Get-ColumnName($Column) {
    if ($Column.Header -is [string]) { return $Column.Header }
    $text = @($Column.Header.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })[0]
    if ($text) { $text.Text } else { '?' }
}

$ui = New-AhmMainWindow -Demo
$window = $ui.Window
$window.WindowStartupLocation = 'Manual'
$window.Left = 0; $window.Top = 0
$window.Topmost = $true
$window.Show()
$window.WindowState = 'Maximized'
$window.Activate() | Out-Null
$null = [AhmTest.Mouse]::SetForegroundWindow([System.Windows.Interop.WindowInteropHelper]::new($window).Handle)
Wait-Ui 800
$grid = $ui.HostGrid
$view = $ui.View
$total = @($view | ForEach-Object { $_ }).Count
Write-Host "Window $([int]$window.ActualWidth)x$([int]$window.ActualHeight), $total rows, $($grid.Columns.Count) columns."

$sorted = 0
foreach ($column in @($grid.Columns)) {
    $name = Get-ColumnName $column
    $grid.ScrollIntoView($grid.Items[0], $column)
    Wait-Ui 200
    $header = Get-Header $grid $column
    if (-not $header) { Assert $false "No header element found for column '$name'."; continue }
    $button = if ($column.Header -isnot [string]) { @($column.Header.Children | Where-Object { $_ -is [System.Windows.Controls.Button] })[0] } else { $null }
    # A point on the header that is not on the filter button and not on the resize grip at either edge.
    $x = [math]::Min(14, $header.ActualWidth / 3)
    if ($button) {
        $left = $button.TranslatePoint([System.Windows.Point]::new(0, 0), $header).X
        if ($left -lt 30) { $x = $header.ActualWidth - 14 }
    }
    $y = $header.ActualHeight / 2

    Invoke-RealClick $header $x $y
    $first = @($view.SortDescriptions)
    $direction1 = $column.SortDirection
    Invoke-RealClick $header $x $y
    $direction2 = $column.SortDirection
    $property = if ($first.Count) { $first[0].PropertyName } else { '' }
    $ok = $first.Count -eq 1 -and "$direction1" -eq 'Ascending' -and "$direction2" -eq 'Descending'
    if ($ok) {
        # The rows really are in that order.
        $values = @($view | ForEach-Object { $_.$property })
        $expected = @($values | Sort-Object -Descending)
        $ok = ($values -join '|') -eq ($expected -join '|')
        if (-not $ok) { Write-Host "  (rows are not in descending '$property' order)" }
    }
    $expectedProperty = @{ 'C: free' = 'DiskSort'; Uptime = 'UptimeSort'; 'Deep check' = 'DeepSort'; 'Last connection' = 'ConnectionSort'; Agent = 'AgentSort'; Sessions = 'SessionCount' }[$name]
    if ($expectedProperty -and $property -ne $expectedProperty) { $ok = $false; Write-Host "  (sorts by '$property', expected the numeric key '$expectedProperty')" }
    if ($ok) { $sorted++ }
    Write-Host ("{0,-16} click 1: {1,-10} click 2: {2,-10} by {3,-16} {4}" -f $name, $direction1, $direction2, $property, $(if ($ok) { 'OK' } else { 'NOT SORTED' }))
    Assert $ok "Clicking the '$name' header did not sort ascending then descending."
    Assert (@($view | ForEach-Object { $_ }).Count -eq $total) "Sorting '$name' changed the number of rows shown."
}

# A real click on a filter button opens the popup and leaves the sort alone.
$statusColumn = $grid.Columns | Where-Object { (Get-ColumnName $_) -eq 'AVD status' } | Select-Object -First 1
$vmColumn = $grid.Columns | Where-Object { (Get-ColumnName $_) -eq 'VM' } | Select-Object -First 1
$grid.ScrollIntoView($grid.Items[0], $vmColumn)
Wait-Ui 200
$vmHeader = Get-Header $grid $vmColumn
Invoke-RealClick $vmHeader ([math]::Min(14, $vmHeader.ActualWidth / 3)) ($vmHeader.ActualHeight / 2)
$before = "$(@($view.SortDescriptions)[0].PropertyName) $(@($view.SortDescriptions)[0].Direction)"
$grid.ScrollIntoView($grid.Items[0], $statusColumn)
Wait-Ui 200
$statusButton = @($statusColumn.Header.Children | Where-Object { $_ -is [System.Windows.Controls.Button] })[0]
Invoke-RealClick $statusButton ($statusButton.ActualWidth / 2) ($statusButton.ActualHeight / 2)
$after = "$(@($view.SortDescriptions)[0].PropertyName) $(@($view.SortDescriptions)[0].Direction)"
Write-Host "Filter button click: popup open = $($ui.FilterPopup.IsOpen); sort before '$before', after '$after'."
Assert ($ui.FilterPopup.IsOpen) 'A real click on the AVD status filter button did not open the filter popup.'
Assert ($before -eq $after -and $view.SortDescriptions.Count -eq 1) "Clicking a filter button changed the sort from '$before' to '$after'."

# Filter through the popup while sorted: still sorted, fewer rows.
if ($ui.FilterPopup.IsOpen) {
    $item = @($ui.FilterValueList.ItemsSource) | Where-Object Value -eq 'Available' | Select-Object -First 1
    if ($item) { $item.Checked = $false }
    $ui.FilterValueList.Items.Refresh()
    Wait-Ui 150
    Invoke-RealClick $ui.FilterApplyButton ($ui.FilterApplyButton.ActualWidth / 2) ($ui.FilterApplyButton.ActualHeight / 2)
    $shown = @($view | ForEach-Object { $_ })
    $names = @($shown | ForEach-Object VmName)
    $ordered = ($names -join '|') -eq (@($names | Sort-Object) -join '|') -or ($names -join '|') -eq (@($names | Sort-Object -Descending) -join '|')
    Write-Host "Sorted and filtered: $($shown.Count) of $total rows, still in VM order = $ordered, popup open = $($ui.FilterPopup.IsOpen)."
    Assert ($shown.Count -gt 0 -and $shown.Count -lt $total) 'Applying the column filter with a real click did not filter the rows.'
    Assert $ordered 'Rows lost their sort order after a column filter was applied.'
    Assert (-not ($shown | Where-Object Status -eq 'Available')) 'The filter left Available rows in view.'
}

if ($ScreenshotPath) {
    $window.UpdateLayout()
    $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new([int]$window.ActualWidth, [int]$window.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($window.Content)
    $encoder = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($ScreenshotPath)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}

$window.Close()
Remove-Item -LiteralPath $env:AHM_SETTINGS_PATH -ErrorAction SilentlyContinue
Write-Host "$sorted of $($grid.Columns.Count) columns sort with a real click."
if ($failures.Count) { Write-Host "Real-click sort test FAILED ($($failures.Count))."; exit 1 }
Write-Host 'Real-click sort test passed.'
exit 0
