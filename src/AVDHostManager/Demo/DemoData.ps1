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
    $lastQuickHost = $hosts[$hosts.Count - 1]

    # Hosts the quick tier calls OK but the deep check does not (one per deep state).
    $deepProblems = [ordered]@{
        DiskCritical       = @{ Data = @{ disk = @{ sizeGB = 127.4; freeGB = 4.1 } } }
        DiskLow            = @{ Data = @{ disk = @{ sizeGB = 127.4; freeGB = 17.6 } } }
        PendingReboot      = @{ Data = @{ reboot = @{ pending = $true; reasons = @('Windows Update', 'Component servicing') } } }
        UpdatesFailing     = @{ Data = @{ updates = @{ lastInstallUtc = $Now.AddDays(-41).ToString('o'); failed = 2; failures = @('2026-11 Cumulative Update for Windows 11 (0x80070643)', 'Microsoft Edge Update (0x80240022)') } } }
        OsBuildBehind      = @{ Data = @{ os = @{ version = '10.0.26100.4061' } } }
        IntuneNotEnrolled  = @{ Data = @{ intune = @{ enrolled = $false; ime = 'Missing' } } }
        IntuneAgentStopped = @{ Data = @{ intune = @{ enrolled = $true; ime = 'Stopped' } } }
        AgentServiceDown   = @{ Data = @{ agent = @{ agent = 'Stopped' } } }
        AgentNotRegistered = @{ Data = @{ agent = @{ registered = $false } } }
        AgentInstallErrors = @{ Data = @{ agent = @{ msiFailures = 3; msiLast = 'Product: Remote Desktop Services Infrastructure Agent -- Installation failed.' } } }
        VmAgentNotReady    = @{ Outcome = 'Failed'; VmAgent = 'Not Ready'; VmAgentMessage = 'VM status blob is found but not yet populated.'; Message = 'The Azure VM agent reports ''Not Ready'', so Run Command cannot reach the VM.' }
        ExtensionFailed    = @{ ExtensionErrors = @('Microsoft.Compute.CustomScriptExtension: Command execution finished, but failed because it returned a non-zero exit code of 1.') }
        DeepCheckFailed    = @{ Outcome = 'Failed'; Message = 'The deep check failed: Timed out after 600 seconds waiting for Azure to finish the operation.' }
    }
    $deepHostNames = @{}
    foreach ($id in $deepProblems.Keys) {
        & $newHost (++$n)
        $deepHostNames[$hosts[$hosts.Count - 1].HostName] = $deepProblems[$id]
    }

    $noStartPool = $pool.PSObject.Copy()
    $rows = @(New-AhmHostRows -HostPool $pool -SessionHosts $hosts.ToArray() -Sessions $sessions.ToArray() -Vms $vms.ToArray() -Settings $Settings -Now $Now)
    # The last host demonstrates "VM off, Start VM on Connect off" by evaluating it against a pool copy with it disabled.
    $noStartPool.StartVMOnConnect = $false
    $last = $lastQuickHost
    $lastRow = @(New-AhmHostRows -HostPool $noStartPool -SessionHosts @($last) -Vms $vms.ToArray() -Settings $Settings -Now $Now)[0]
    $rows = @($rows | Where-Object { $_.HostName -ne $last.HostName }) + $lastRow | Sort-Object StateRank, VmName

    # Show what a fix the operator lacks permission for looks like.
    foreach ($remediation in @($rows | Where-Object VmName -eq ('avd-demo-{0:d3}' -f ($HealthyCount + 16)) | ForEach-Object { $_.Findings } | ForEach-Object { $_.Remediations } | Where-Object Id -eq 'RedeployVm')) {
        $remediation.Allowed = $false
        $remediation.Reason = "You don't have permission: Microsoft.Compute/virtualMachines/redeploy/action."
    }

    # Deep results: most healthy hosts were checked (running ones just now, deallocated ones earlier today),
    # a few were never checked, and each deep-problem host shows its problem.
    $deep = @{}
    for ($i = 1; $i -le $HealthyCount; $i++) {
        if ($i % 4 -eq 1) { continue }
        $row = $rows | Where-Object VmName -eq ('avd-demo-{0:d3}' -f $i) | Select-Object -First 1
        $result = New-AhmDemoDeepResult -Row $row -Now $Now -AsIfRunning
        if ($row.PowerState -ne 'running') { $result.CheckedAt = $Now.AddHours(-6) }
        $deep[$row.HostName.ToLowerInvariant()] = $result
    }
    foreach ($hostName in $deepHostNames.Keys) {
        $row = $rows | Where-Object HostName -eq $hostName | Select-Object -First 1
        $deep[$hostName.ToLowerInvariant()] = New-AhmDemoDeepResult -Row $row -Now $Now -Override $deepHostNames[$hostName]
    }
    Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $Settings -Now $Now
    $rows = @($rows | Sort-Object StateRank, VmName)

    [pscustomobject]@{
        HostPool    = $pool
        Rows        = @($rows)
        TakenAt     = $Now
        Errors      = @()
        DeepResults = $deep
        Access      = $null
    }
}

function New-AhmDemoDeepResult {
    <#
    .SYNOPSIS
    A sample deep check result for a demo row. A row that already has demo deep data keeps it (re-stamped);
    otherwise the result is clean. -Override changes parts of the data or the result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Row,
        [hashtable] $Override = @{},
        [datetime] $Now = [datetime]::UtcNow,
        # Build a result as if the VM had been running when it was checked.
        [switch] $AsIfRunning
    )
    $result = [pscustomobject]@{
        HostName = $Row.HostName; VmName = $Row.VmName; CheckedAt = $Now; Outcome = 'Checked'; Message = 'Deep check finished.'
        PowerState = $Row.PowerState; VmAgent = 'Ready'; VmAgentMessage = 'Guest Agent is running'; ExtensionErrors = @(); Data = $null
    }
    if ($Row.PowerState -ne 'running' -and -not $AsIfRunning) {
        $result.Outcome = 'Skipped'
        $result.Message = "The VM is $($Row.PowerState); the deep check only runs on running VMs."
        $result.VmAgent = $null
        return $result
    }
    if ($Row.Deep -and $Row.Deep.Data) {
        $result.Data = $Row.Deep.Data
        $result.ExtensionErrors = @($Row.Deep.ExtensionErrors)
        return $result
    }
    $data = @{
        v       = 1
        disk    = @{ sizeGB = 127.4; freeGB = 58.3 }
        os      = @{ version = '10.0.26100.4652'; name = 'Windows 11 Enterprise'; bootUtc = $Now.AddDays(-3).ToString('o') }
        reboot  = @{ pending = $false; reasons = @() }
        updates = @{ lastInstallUtc = $Now.AddDays(-9).ToString('o'); failed = 0; failures = @() }
        intune  = @{ enrolled = $true; ime = 'Running' }
        agent   = @{ bootLoader = 'Running'; agent = 'Running'; registered = $true; msiFailures = 0; msiLast = ''; errors24h = 0; lastError = '' }
        sxs     = @{ listening = $true }
        logons  = @($Row.Sessions | ForEach-Object { @{ user = ($_.User -split '@')[0]; id = [int]$_.SessionId; state = if ($_.State -eq 'Active') { 'Active' } else { 'Disc' }; idle = 'none'; logon = $Now.AddHours(-3).ToLocalTime().ToString('g') } })
        join    = @{ entra = $true; domain = $true; name = 'corp.example'; secureChannel = $true }
        errors  = @()
    }
    if ($Override.Data) {
        foreach ($part in $Override.Data.Keys) {
            foreach ($key in $Override.Data[$part].Keys) { $data[$part][$key] = $Override.Data[$part][$key] }
        }
    }
    foreach ($key in 'Outcome', 'Message', 'VmAgent', 'VmAgentMessage', 'ExtensionErrors') {
        if ($Override.ContainsKey($key)) { $result.$key = $Override[$key] }
    }
    # Round-trip through JSON so demo data has the same shape as a real Run Command result.
    if ($result.Outcome -eq 'Checked') { $result.Data = $data | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json }
    $result
}
