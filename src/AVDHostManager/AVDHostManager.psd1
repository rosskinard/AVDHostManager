@{
    RootModule           = 'AVDHostManager.psm1'
    ModuleVersion        = '0.8.0'
    GUID                 = '6f3b7d2e-8a41-4c55-9b0e-2d7c1f4a9e63'
    Author               = 'AVD Host Manager contributors'
    Description          = 'Health checks and remediation for personal (single-session, persistent) Azure Virtual Desktop host pools.'
    PowerShellVersion    = '7.4'
    CompatiblePSEditions = @('Core')
    FunctionsToExport    = @(
        'Invoke-AhmDeepCheck'
        'Invoke-AhmDeepScan'
        'Read-AhmDeepCache'
        'Add-AhmDeepResult'
        'Get-AhmDeepFinding'
        'Invoke-AhmUserLookup'
        'Export-AhmReport'
        'Get-AhmAgentUpdate'
        'Set-AhmAgentUpdate'
        'Get-AhmIntuneDevice'
        'Connect-AhmIntuneGraph'
        'Get-AhmPoolWorkspace'
        'Get-AhmConnectionActivity'
        'New-AhmHtmlReport'
        'Find-AhmDirectoryUser'
        'Get-AhmUserPoolAccess'
        'Show-AhmMainWindow'
        'New-AhmMainWindow'
        'Connect-AhmAzure'
        'Get-AhmTenant'
        'Set-AhmTenant'
        'Get-AhmSubscription'
        'Get-AhmHostPool'
        'Get-AhmPoolSnapshot'
        'Get-AhmLatestAgentVersion'
        'Get-AhmQuickFinding'
        'Get-AhmPowerActions'
        'New-AhmHostRows'
        'Get-AhmSettings'
        'Save-AhmSettings'
        'New-AhmDemoSnapshot'
        'Get-AhmDemoHostPool'
        'Get-AhmAccess'
        'Set-AhmRowAccess'
        'Invoke-AhmRemediation'
        'Invoke-AhmRemediationBatch'
        'New-AhmFixPlan'
        'Get-AhmWavePlan'
        'Split-AhmPlanIntoBatches'
        'Get-AhmAuditEntry'
        'Get-AhmAuditFolder'
        'Get-AhmCredential'
        'Get-AhmPortalUrl'
        'Format-AhmDuration'
        'Get-AhmMachineSummaryText'
        'Get-AhmOperationsTargetText'
        'Get-AhmAuditActionName'
        'Get-AhmOperationsHistory'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{
        PSData = @{
            Tags = @('AVD', 'AzureVirtualDesktop', 'WVD', 'Azure', 'WPF')
        }
    }
}
