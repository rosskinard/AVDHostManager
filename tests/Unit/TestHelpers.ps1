# Builders for normalized records used by the quick-tier tests. All names are fake.

$ModulePath = Join-Path $PSScriptRoot '../../src/AVDHostManager/AVDHostManager.psd1'

function New-TestPool {
    param([bool] $StartVMOnConnect = $true)
    [pscustomobject]@{
        Id = '/subscriptions/sub-1/resourceGroups/rg-pool/providers/Microsoft.DesktopVirtualization/hostPools/hp-test'
        Name = 'hp-test'; ResourceGroup = 'rg-pool'; SubscriptionId = 'sub-1'; StartVMOnConnect = $StartVMOnConnect; IsPersonal = $true
    }
}

function New-TestHost {
    param([hashtable] $Override = @{})
    $h = [ordered]@{
        Id = 'sh-1'; HostName = 'vm-001.corp.example'; VmName = 'vm-001'; HostPoolName = 'hp-test'
        Status = 'Available'; AllowNewSession = $true; AssignedUser = 'alice@contoso.example'
        AgentVersion = '1.0.100.1'; LastHeartBeat = $null; StatusTimestamp = [datetime]::UtcNow.AddDays(-1)
        UpdateState = 'Succeeded'; UpdateErrorMessage = ''
        ResourceId = '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-001'
        SessionCount = 0; HealthChecks = @()
    }
    foreach ($key in $Override.Keys) { $h[$key] = $Override[$key] }
    [pscustomobject]$h
}

function New-TestVm {
    param([string] $PowerState = 'running', [string] $ProvisioningState = 'Succeeded', [string] $Name = 'vm-001', [switch] $IsHibernated)
    [pscustomobject]@{
        Id = "/subscriptions/sub-1/resourcegroups/rg-vms/providers/microsoft.compute/virtualmachines/$Name"
        Name = $Name; PowerState = $PowerState; ProvisioningState = $ProvisioningState; VmSize = 'Standard_D4as_v5'
        IsHibernated = [bool]$IsHibernated
    }
}

function New-TestSession {
    param([string] $User = 'alice@contoso.example', [string] $State = 'Active', [string] $HostName = 'vm-001.corp.example')
    [pscustomobject]@{ Id = "s-$User-$State"; HostName = $HostName; SessionId = '1'; User = $User; State = $State; CreateTime = [datetime]::UtcNow; Display = "$User — $State" }
}

function New-TestCheck {
    param([string] $Name, [string] $Result = 'HealthCheckFailed', [string] $Message = 'failed')
    [pscustomobject]@{ Name = $Name; Result = $Result; Message = $Message; ErrorCode = 1; Display = $Name }
}
