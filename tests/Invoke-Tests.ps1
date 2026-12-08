#Requires -Version 7.4
<#
.SYNOPSIS
Runs the mocked unit tests, then the WPF smoke test. Needs Windows for the smoke test.
#>
[CmdletBinding()]
param([switch] $SkipSmoke, [string] $ScreenshotPath)

Import-Module Pester -MinimumVersion 5.5 -ErrorAction Stop
$config = New-PesterConfiguration
$config.Run.Path = Join-Path $PSScriptRoot 'Unit'
$config.Run.Exit = $false
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
$result = Invoke-Pester -Configuration $config
$failed = $result.FailedCount -gt 0

if (-not $SkipSmoke -and $IsWindows) {
    $smokeArgs = @('-NoProfile', '-STA', '-File', (Join-Path $PSScriptRoot 'Smoke/Invoke-UiSmokeTest.ps1'))
    if ($ScreenshotPath) { $smokeArgs += @('-ScreenshotPath', $ScreenshotPath) }
    & (Join-Path $PSHOME 'pwsh.exe') @smokeArgs
    if ($LASTEXITCODE -ne 0) { $failed = $true }
}

if ($failed) { exit 1 }
exit 0
