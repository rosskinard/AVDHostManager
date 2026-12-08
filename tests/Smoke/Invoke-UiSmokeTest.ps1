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

$ui.StateFilterCombo.SelectedIndex = 2   # Critical
$visible = @($ui.View | ForEach-Object { $_ })
Assert ($visible.Count -gt 0 -and -not ($visible | Where-Object State -ne 'Critical')) 'Critical filter shows other states.'
$ui.StateFilterCombo.SelectedIndex = 0
$ui.SearchBox.Text = 'contractor7'
$visible = @($ui.View | ForEach-Object { $_ })
Assert ($visible.Count -eq 1) "Search for a user should find 1 host, found $($visible.Count)."
$ui.SearchBox.Text = ''

if ($ScreenshotPath) {
    $window.Left = 0; $window.Top = 0
    $window.UpdateLayout()
    $ui.HostGrid.SelectedIndex = 0
    $window.UpdateLayout()
    $width = [int]$window.ActualWidth; $height = [int]$window.ActualHeight
    $bitmap = [System.Windows.Media.Imaging.RenderTargetBitmap]::new($width, $height, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $bitmap.Render($window.Content)
    $encoder = [System.Windows.Media.Imaging.PngBitmapEncoder]::new()
    $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
    $stream = [IO.File]::Create($ScreenshotPath)
    try { $encoder.Save($stream) } finally { $stream.Dispose() }
}

$window.Close()
Remove-Item $env:AHM_SETTINGS_PATH -ErrorAction SilentlyContinue

if ($failures.Count) {
    $failures | ForEach-Object { Write-Host "FAIL: $_" -ForegroundColor Red }
    exit 1
}
Write-Host "UI smoke test passed ($($rows.Count) demo rows)." -ForegroundColor Green
exit 0
