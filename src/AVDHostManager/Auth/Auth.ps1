function Connect-AhmAzure {
    <#
    .SYNOPSIS
    Signs in to Azure. Browser sign-in by default, device code on request.
    #>
    [CmdletBinding()]
    param(
        [switch] $UseDeviceCode,
        [switch] $UseWam,
        [string] $TenantId
    )
    # Az.Accounts 3+ asks for a subscription in the console after sign-in; the GUI picks the
    # tenant itself, so turn that prompt off for this process.
    try { $null = Update-AzConfig -LoginExperienceV2 Off -Scope Process -ErrorAction Stop } catch { Write-Verbose "LoginExperienceV2 not supported: $_" }
    try { $null = Update-AzConfig -EnableLoginByWam ([bool]$UseWam) -Scope Process -ErrorAction Stop } catch { Write-Verbose "EnableLoginByWam not supported: $_" }

    $params = @{ ErrorAction = 'Stop' }
    if ($TenantId) { $params.TenantId = $TenantId }
    if ($UseDeviceCode) { $params.UseDeviceAuthentication = $true }
    $null = Connect-AzAccount @params
    Get-AzContext
}

function Get-AhmTenant {
    [CmdletBinding()]
    param()
    Get-AzTenant -ErrorAction Stop | ForEach-Object {
        $name = if ($_.Name) { $_.Name } else { $_.Id }
        [pscustomobject]@{
            TenantId      = [string]$_.Id
            Name          = [string]$name
            DefaultDomain = [string]$_.DefaultDomain
            Display       = if ($_.DefaultDomain) { "$name  ($($_.DefaultDomain))" } else { "$name  ($($_.Id))" }
        }
    } | Sort-Object Name
}

function Get-AhmSubscription {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $TenantId
    )
    @(Get-AzSubscription -TenantId $TenantId -ErrorAction Stop | Where-Object { $_.State -eq 'Enabled' })
}

function Set-AhmTenant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $TenantId
    )
    $subscription = Get-AhmSubscription -TenantId $TenantId | Select-Object -First 1
    if (-not $subscription) {
        throw "Your account has no enabled subscriptions in tenant $TenantId."
    }
    Set-AzContext -Tenant $TenantId -Subscription $subscription.Id -ErrorAction Stop
}
