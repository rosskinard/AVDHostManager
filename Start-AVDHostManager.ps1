#Requires -Version 7.4
<#
.SYNOPSIS
Starts AVD Host Manager.

.PARAMETER Demo
Opens the window with sample data, without signing in to Azure.

.PARAMETER SkipModuleCheck
Does not check for the Az modules before starting.
#>
[CmdletBinding()]
param(
    [switch] $Demo,
    [switch] $SkipModuleCheck
)

$ErrorActionPreference = 'Stop'

if (-not $IsWindows) {
    Write-Error 'AVD Host Manager needs Windows: its window is built with WPF.'
    return
}

# WPF needs a single-threaded apartment. pwsh is STA by default, but a host can change that.
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $arguments = @('-NoProfile', '-STA', '-File', $PSCommandPath)
    if ($Demo) { $arguments += '-Demo' }
    if ($SkipModuleCheck) { $arguments += '-SkipModuleCheck' }
    & (Join-Path $PSHOME 'pwsh.exe') @arguments
    return
}

$requiredModules = @('Az.Accounts', 'Az.Resources', 'Az.DesktopVirtualization', 'Az.ResourceGraph')
if (-not $Demo -and -not $SkipModuleCheck) {
    $missing = @($requiredModules | Where-Object { -not (Get-Module -ListAvailable -Name $_) })
    if ($missing) {
        Write-Host "AVD Host Manager needs these PowerShell modules: $($missing -join ', ')" -ForegroundColor Yellow
        $answer = Read-Host 'Install them now for your user account only? (Y/N)'
        if ($answer -notmatch '^(y|yes)$') {
            Write-Host 'Not installed. Install them with:' -ForegroundColor Yellow
            Write-Host "  Install-Module $($missing -join ', ') -Scope CurrentUser"
            return
        }
        Install-Module -Name $missing -Scope CurrentUser -Repository PSGallery -Force
    }
}

Import-Module (Join-Path $PSScriptRoot 'src/AVDHostManager/AVDHostManager.psd1') -Force
Show-AhmMainWindow -Demo:$Demo
