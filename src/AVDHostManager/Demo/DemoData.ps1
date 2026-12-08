function Get-AhmDemoHostPool {
    [CmdletBinding()]
    param()
    [pscustomobject]@{
        Id               = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-demo-avd/providers/Microsoft.DesktopVirtualization/hostPools/hp-demo-personal'
        Name             = 'hp-demo-personal'
        ResourceGroup    = 'rg-demo-avd'
        SubscriptionId   = '00000000-0000-0000-0000-000000000000'
        SubscriptionName = 'Demo subscription'
        Location         = 'eastus'
        HostPoolType     = 'Personal'
        AssignmentType   = 'Automatic'
        MaxSessionLimit  = 1
        StartVMOnConnect = $true
        AgentUpdateType  = 'Scheduled'
        IsPersonal       = $true
        Display          = 'hp-demo-personal   ·   rg-demo-avd   ·   Demo subscription   (sample data)'
    }
}

function New-AhmDemoSnapshot {
    <#
    .SYNOPSIS
    Sample snapshot with one host per health state, for demo mode and UI tests. No real data.
    #>
    [CmdletBinding()]
    param(
        [hashtable] $Settings = (Get-AhmDefaultSettings),
        [int] $HealthyCount = 20,
        [datetime] $Now = [datetime]::UtcNow
    )
    $pool = Get-AhmDemoHostPool
    $hosts = [System.Collections.Generic.List[object]]::new()
    $sessions = [System.Collections.Generic.List[object]]::new()
    $vms = [System.Collections.Generic.List[object]]::new()

    $newHost = {
        param([int]$Index, [hashtable]$HostOverride = @{}, [hashtable]$VmOverride = @{}, [object[]]$SessionStates = @(), [string]$SessionUser)
        $vmName = 'avd-demo-{0:d3}' -f $Index
        $fqdn = "$vmName.corp.example"
        $user = 'user{0:d3}@contoso.example' -f $Index
        $vmId = "/subscriptions/$($pool.SubscriptionId)/resourceGroups/rg-demo-avd-vms/providers/Microsoft.Compute/virtualMachines/$vmName"
        $sh = [ordered]@{
            Id                 = "$($pool.Id)/sessionHosts/$fqdn"
            HostName           = $fqdn
            VmName             = $vmName
            HostPoolName       = $pool.Name
            Status             = 'Available'
            AllowNewSession    = $true
            AssignedUser       = $user
            AgentVersion       = '1.0.10583.1300'
            SxSStackVersion    = 'rdp-sxs250825001'
            OSVersion          = '10.0.26100.4652'
            LastHeartBeat      = $Now.AddSeconds(-40)
            StatusTimestamp    = $Now.AddDays(-2)
            UpdateState        = 'Succeeded'
            UpdateErrorMessage = ''
            ResourceId         = $vmId
            SessionCount       = 0
            HealthChecks       = @(
                [pscustomobject]@{ Name = 'DomainJoinedCheck'; Result = 'HealthCheckSucceeded'; Message = ''; ErrorCode = 0; Display = 'DomainJoinedCheck — HealthCheckSucceeded' }
                [pscustomobject]@{ Name = 'SxSStackListenerCheck'; Result = 'HealthCheckSucceeded'; Message = ''; ErrorCode = 0; Display = 'SxSStackListenerCheck — HealthCheckSucceeded' }
            )
        }
        foreach ($key in $HostOverride.Keys) { $sh[$key] = $HostOverride[$key] }
        $vm = [ordered]@{ Id = $vmId.ToLowerInvariant(); Name = $vmName; PowerState = 'running'; ProvisioningState = 'Succeeded'; VmSize = 'Standard_D4as_v5' }
        foreach ($key in $VmOverride.Keys) { $vm[$key] = $VmOverride[$key] }
        $i = 0
        foreach ($state in $SessionStates) {
            $i++
            $who = if ($SessionUser) { $SessionUser } else { $sh.AssignedUser }
            if (-not $who) { $who = 'someone@contoso.example' }
            $sessions.Add([pscustomobject]@{
                    Id = "$($sh.Id)/userSessions/$i"; HostName = $fqdn; SessionId = "$i"; User = $who; State = $state
                    CreateTime = $Now.AddHours(-3 * $i); ApplicationType = 'Desktop'; Display = "$who — $state"
                })
        }
        $sh.SessionCount = @($SessionStates).Count
        $hosts.Add([pscustomobject]$sh)
        if (-not $VmOverride.ContainsKey('Missing')) { $vms.Add([pscustomobject]$vm) }
    }

    for ($i = 1; $i -le $HealthyCount; $i++) {
        $power = if ($i % 3 -eq 0) { 'deallocated' } else { 'running' }
        $states = if ($power -eq 'running' -and $i % 2 -eq 0) { @('Active') } elseif ($power -eq 'running' -and $i % 5 -eq 0) { @('Disconnected') } else { @() }
        $hostStatus = if ($power -eq 'deallocated') { 'Shutdown' } else { 'Available' }
        & $newHost $i @{ Status = $hostStatus } @{ PowerState = $power } $states
    }
    $n = $HealthyCount
    & $newHost (++$n) @{ Status = 'UpgradeFailed'; UpdateState = 'Failed'; UpdateErrorMessage = 'MSI installation failed with exit code 1603.' }
    & $newHost (++$n) @{ Status = 'Unavailable'; LastHeartBeat = $Now.AddHours(-6) }
    & $newHost (++$n) @{ Status = 'SxSStackListenerNotReady'; HealthChecks = @([pscustomobject]@{ Name = 'SxSStackListenerCheck'; Result = 'HealthCheckFailed'; Message = 'The SxS stack listener is not ready.'; ErrorCode = -2147467259; Display = 'SxSStackListenerCheck — HealthCheckFailed — The SxS stack listener is not ready.' }) }
    & $newHost (++$n) @{ Status = 'DomainTrustRelationshipLost' }
    & $newHost (++$n) @{} @{} @('Active', 'Disconnected')
    & $newHost (++$n) @{ Status = 'Shutdown' } @{ PowerState = 'deallocated' } @('Disconnected')
    & $newHost (++$n) @{} @{} @('Active') 'contractor7@contoso.example'
    & $newHost (++$n) @{ AllowNewSession = $false }
    & $newHost (++$n) @{ AssignedUser = '' }
    & $newHost (++$n) @{ Status = 'Unavailable' } @{ Missing = $true }
    & $newHost (++$n) @{ Status = 'Shutdown' } @{ PowerState = 'stopped' }
    & $newHost (++$n) @{ Status = 'Upgrading'; UpdateState = 'Started'; StatusTimestamp = $Now.AddHours(-5) }
    & $newHost (++$n) @{ AgentVersion = '1.0.9742.2100' }
    & $newHost (++$n) @{ HealthChecks = @([pscustomobject]@{ Name = 'UrlsAccessibleCheck'; Result = 'HealthCheckFailed'; Message = 'Required URLs are not reachable.'; ErrorCode = 0; Display = 'UrlsAccessibleCheck — HealthCheckFailed — Required URLs are not reachable.' }) }
    & $newHost (++$n) @{ Status = 'NeedsAssistance' }
    & $newHost (++$n) @{} @{ ProvisioningState = 'Failed' }
    & $newHost (++$n) @{ Status = 'Shutdown' } @{ PowerState = 'deallocated' }

    $noStartPool = $pool.PSObject.Copy()
    $rows = @(New-AhmHostRows -HostPool $pool -SessionHosts $hosts.ToArray() -Sessions $sessions.ToArray() -Vms $vms.ToArray() -Settings $Settings -Now $Now)
    # The last host demonstrates "VM off, Start VM on Connect off" by evaluating it against a pool copy with it disabled.
    $noStartPool.StartVMOnConnect = $false
    $last = $hosts[$hosts.Count - 1]
    $lastRow = @(New-AhmHostRows -HostPool $noStartPool -SessionHosts @($last) -Vms $vms.ToArray() -Settings $Settings -Now $Now)[0]
    $rows = @($rows | Where-Object { $_.HostName -ne $last.HostName }) + $lastRow | Sort-Object StateRank, VmName

    # Show what a fix the operator lacks permission for looks like.
    foreach ($remediation in @($rows | Where-Object VmName -eq ('avd-demo-{0:d3}' -f ($HealthyCount + 16)) | ForEach-Object { $_.Findings } | ForEach-Object { $_.Remediations } | Where-Object Id -eq 'RedeployVm')) {
        $remediation.Allowed = $false
        $remediation.Reason = "You don't have permission: Microsoft.Compute/virtualMachines/redeploy/action."
    }

    [pscustomobject]@{
        HostPool = $pool
        Rows     = @($rows)
        TakenAt  = $Now
        Errors   = @()
    }
}
