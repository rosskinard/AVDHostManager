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
    # Hibernated: deallocated by design, Info only, not the NoStartOnConnect problem above.
    & $newHost (++$n) @{ Status = 'Shutdown' } @{ PowerState = 'deallocated'; IsHibernated = $true; HibernationEnabled = $true; PowerStateDisplay = 'VM deallocated (Hibernated)' }

    # Hosts the quick tier calls OK but the deep check does not (one per deep state).
    $deepProblems = [ordered]@{
        DiskCritical       = @{ Data = @{ disk = @{ sizeGB = 127.4; freeGB = 4.1 } } }
        DiskLow            = @{ Data = @{ disk = @{ sizeGB = 127.4; freeGB = 17.6 } } }
        PendingReboot      = @{ Data = @{ reboot = @{ pending = $true; reasons = @('Windows Update', 'Component servicing') } } }
        UpdatesFailing     = @{ Data = @{ updates = @{ lastInstallUtc = $Now.AddDays(-41).ToString('o'); failed = 2; failures = @(
                    @{ kb = 'KB5012599'; name = '2026-11 Cumulative Update for Windows 11'; hresult = '0x80070643'; description = 'Windows Update encountered an unknown error.' }
                    @{ kb = ''; name = 'Microsoft Edge Update'; hresult = '0x80240022'; description = 'Operation did not complete because there is no logon session.' }
                ) } } }
        UpdatesPending     = @{ Data = @{ updates = @{ pending = 3 } } }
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
    $deepHostIds = @{}
    foreach ($id in $deepProblems.Keys) {
        & $newHost (++$n)
        $deepHostNames[$hosts[$hosts.Count - 1].HostName] = $deepProblems[$id]
        $deepHostIds[$id] = $hosts[$hosts.Count - 1].HostName
    }

    # Hosts whose only problem comes from Intune (read through Graph).
    $intuneProblems = [ordered]@{}
    foreach ($id in 'IntuneNoncompliant', 'IntuneSyncStale', 'IntuneNotFound') {
        & $newHost (++$n)
        $intuneProblems[$id] = $hosts[$hosts.Count - 1].HostName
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

    # Intune: every VM compliant and checked in recently (running ones within hours, deallocated ones a day
    # ago), except the Intune-problem hosts, the deep "not enrolled" host, one duplicate and one primary user.
    $intune = @{}
    $index = 0
    foreach ($row in $rows) {
        $index++
        $name = Get-AhmComputerName $row.HostName
        $sync = if ($row.PowerState -eq 'running') { $Now.AddHours(-(1 + $index % 5)) } else { $Now.AddDays(-1).AddHours(-($index % 7)) }
        $intune[$name] = [pscustomobject]@{
            Name = $name; Status = 'Found'; DeviceId = '00000000-0000-0000-0000-{0:d12}' -f $index; Compliance = 'compliant'; LastSync = $sync
            PrimaryUser = $row.AssignedUser; OsVersion = '10.0.26100.4652'; Ownership = 'company'; EnrolledAt = $Now.AddDays(-200); Count = 1; Message = ''
        }
    }
    $special = {
        param([string]$HostName, [hashtable]$Change)
        $record = $intune[(Get-AhmComputerName $HostName)]
        foreach ($key in $Change.Keys) { $record.$key = $Change[$key] }
    }
    & $special $intuneProblems.IntuneNoncompliant @{ Compliance = 'noncompliant' }
    & $special $intuneProblems.IntuneSyncStale @{ LastSync = $Now.AddDays(-23) }
    & $special $intuneProblems.IntuneNotFound @{ Status = 'NotFound'; DeviceId = ''; Compliance = ''; LastSync = $null; PrimaryUser = ''; Count = 0 }
    & $special $deepHostIds.IntuneNotEnrolled @{ Status = 'NotFound'; DeviceId = ''; Compliance = ''; LastSync = $null; PrimaryUser = ''; Count = 0 }
    & $special ('avd-demo-002.corp.example') @{ Count = 2 }
    & $special ('avd-demo-007.corp.example') @{ PrimaryUser = 'user099@contoso.example' }
    Add-AhmIntuneResult -Rows $rows -Intune $intune -Settings $Settings -Now $Now

    # Connection history from a sample Log Analytics workspace.
    $connections = New-AhmDemoConnectionActivity -Rows $rows -Settings $Settings -Now $Now -FailedToStartHost $lastQuickHost.HostName -UnavailableHost ('avd-demo-{0:d3}.corp.example' -f ($HealthyCount + 2))
    Add-AhmConnectionResult -Rows $rows -Activity $connections -Settings $Settings -Now $Now
    $rows = @($rows | Sort-Object StateRank, VmName)

    [pscustomobject]@{
        HostPool    = $pool
        Rows        = @($rows)
        TakenAt     = $Now
        Errors      = @()
        DeepResults = $deep
        Access      = $null
        Intune      = $intune
        Connections = $connections
    }
}

function New-AhmDemoConnectionActivity {
    <#
    .SYNOPSIS
    Sample WVDErrors / WVDConnections results: users with sessions connected a few hours ago, one VM that
    could not be started, one unavailable host, and one recovered client disconnect. No real data.
    #>
    [CmdletBinding()]
    param([object[]] $Rows, [hashtable] $Settings, [datetime] $Now, [string] $FailedToStartHost, [string] $UnavailableHost)
    $hours = if ($Settings.LogAnalytics.Hours) { [int]$Settings.LogAnalytics.Hours } else { 24 }
    $connected = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($row in $Rows) {
        $index++
        if (-not $row.AssignedUser) { continue }
        $when = if (@($row.Sessions).Count) { $Now.AddHours(-3) } elseif ($row.PowerState -eq 'running' -and $index % 2) { $Now.AddHours(-20) } else { $null }
        if ($when) { $connected.Add([pscustomobject]@{ SessionHostName = $row.HostName.ToLowerInvariant(); UserName = $row.AssignedUser.ToLowerInvariant(); LastConnected = $when }) }
    }
    $newError = {
        param($Row, [string]$Code, [string]$Message, [datetime]$Time, [bool]$WithHost)
        [pscustomobject]@{
            TimeGenerated = $Time; UserName = $Row.AssignedUser; SessionHostName = if ($WithHost) { $Row.HostName } else { '' }; ActivityType = 'Connection'
            CodeSymbolic = $Code; Message = $Message; ServiceError = $false; Source = 'RDBroker'; CorrelationId = '00000000-0000-0000-0000-{0:d12}' -f ($errors.Count + 1)
        }
    }
    $failed = $Rows | Where-Object HostName -eq $FailedToStartHost | Select-Object -First 1
    if ($failed) { $errors.Add((& $newError $failed 'ConnectionFailedPersonalDesktopFailedToBeStarted' 'The personal desktop could not be started for the user.' $Now.AddMinutes(-40) $false)) }
    $unavailable = $Rows | Where-Object HostName -eq $UnavailableHost | Select-Object -First 1
    if ($unavailable) {
        foreach ($minutes in 95, 30) { $errors.Add((& $newError $unavailable 'ConnectionFailedNoHealthyRdshAvailable' 'The session host is not available to accept the connection.' $Now.AddMinutes(-$minutes) $true)) }
    }
    $recovered = $Rows | Where-Object VmName -eq 'avd-demo-004' | Select-Object -First 1
    if ($recovered) {
        foreach ($minutes in 330, 300) { $errors.Add((& $newError $recovered 'ConnectionFailedClientDisconnect' 'The client disconnected before the connection completed.' $Now.AddMinutes(-$minutes) $true)) }
    }
    [pscustomobject]@{
        Status    = 'Found'
        Workspace = [pscustomobject]@{ Status = 'Found'; WorkspaceId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-demo-monitor/providers/Microsoft.OperationalInsights/workspaces/law-demo-avd'; Name = 'law-demo-avd'; Categories = @('Connection', 'Error'); Message = '' }
        Message   = ''
        Hours     = $hours
        Errors    = @($errors | Sort-Object TimeGenerated -Descending)
        Connected = $connected.ToArray()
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

# --- Demo user lookup ---------------------------------------------------------------------------------

function Get-AhmDemoLookupData {
    <#
    .SYNOPSIS
    Sample directory, second (image-test) host pool and access data for the demo user lookup. No real data.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Snapshot, [hashtable] $Settings = (Get-AhmDefaultSettings))
    $main = $Snapshot.HostPool
    $test = [pscustomobject]@{
        Id               = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-demo-avd-test/providers/Microsoft.DesktopVirtualization/hostPools/hp-demo-imagetest'
        Name             = 'hp-demo-imagetest'
        ResourceGroup    = 'rg-demo-avd-test'
        SubscriptionId   = '00000000-0000-0000-0000-000000000000'
        SubscriptionName = 'Demo subscription'
        Location         = 'eastus'
        HostPoolType     = 'Personal'
        AssignmentType   = 'Direct'
        MaxSessionLimit  = 1
        StartVMOnConnect = $true
        AgentUpdateType  = 'Scheduled'
        IsPersonal       = $true
        Display          = 'hp-demo-imagetest   ·   rg-demo-avd-test   ·   Demo subscription   (sample data)'
    }
    $now = [datetime]::UtcNow
    $testHosts = foreach ($spec in @(@{ Name = 'avd-test-001'; User = 'user002@contoso.example' }, @{ Name = 'avd-test-002'; User = '' })) {
        $vmId = "/subscriptions/$($test.SubscriptionId)/resourceGroups/rg-demo-avd-test/providers/Microsoft.Compute/virtualMachines/$($spec.Name)"
        [pscustomobject]@{
            Id = "$($test.Id)/sessionHosts/$($spec.Name).corp.example"; HostName = "$($spec.Name).corp.example"; VmName = $spec.Name; HostPoolName = $test.Name
            Status = 'Available'; AllowNewSession = $true; AssignedUser = $spec.User; AgentVersion = '1.0.10583.1300'; SxSStackVersion = 'rdp-sxs250825001'
            OSVersion = '10.0.26100.4652'; LastHeartBeat = $now.AddSeconds(-30); StatusTimestamp = $now.AddDays(-1); UpdateState = 'Succeeded'; UpdateErrorMessage = ''
            ResourceId = $vmId; SessionCount = 0; HealthChecks = @()
        }
    }
    $testVms = foreach ($sh in $testHosts) {
        [pscustomobject]@{ Id = $sh.ResourceId.ToLowerInvariant(); Name = $sh.VmName; PowerState = 'running'; ProvisioningState = 'Succeeded'; VmSize = 'Standard_D4as_v5' }
    }

    $items = @($Snapshot.Rows | ForEach-Object { [pscustomobject]@{ HostPool = $main; SessionHost = $_ } }) +
    @($testHosts | ForEach-Object { [pscustomobject]@{ HostPool = $test; SessionHost = $_ } })

    $first = 'Anna', 'Ben', 'Carla', 'David', 'Emma', 'Farid', 'Grace', 'Hugo', 'Ines', 'Jamal', 'Kira', 'Liam'
    $last = 'Smith', 'Jones', 'Garcia', 'Chen', 'Novak', 'Okafor', 'Rossi', 'Berg', 'Moreau'
    $departments = 'Finance', 'Engineering', 'Sales', 'HR'
    $upns = @($items | ForEach-Object { $_.SessionHost.AssignedUser } | Where-Object { $_ } | Sort-Object -Unique) + 'newhire@contoso.example'
    $directory = foreach ($upn in $upns) {
        $number = if ($upn -match '(\d+)@') { [int]$Matches[1] } else { 0 }
        $name = switch -Wildcard ($upn) {
            'contractor7@*' { 'Casey Contractor' }
            'newhire@*' { 'Nora Newhire' }
            default { "$($first[$number % $first.Count]) $($last[$number % $last.Count])" }
        }
        [pscustomobject]@{
            Id = "demo-$($upn.Split('@')[0])"; DisplayName = $name; Upn = $upn; Mail = $upn; Department = $departments[$number % $departments.Count]
            JobTitle = ''; Enabled = $true; Display = "$name   ·   $upn   ·   $($departments[$number % $departments.Count])"
        }
    }

    [pscustomobject]@{
        Pools     = @($main, $test)
        Items     = $items
        TestPool  = $test
        TestHosts = @($testHosts)
        TestVms   = @($testVms)
        Directory = @($directory)
    }
}

function Invoke-AhmDemoUserLookup {
    <#
    .SYNOPSIS
    The user lookup against demo data: same flow and diagnosis as the real one, nothing sent to Azure.
    In the demo, user003 is not in the application group, user002 also has a desktop in the image-test
    pool and newhire@contoso.example has no desktop yet.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Query,
        [Parameter(Mandatory)] $Snapshot,
        [hashtable] $Settings = (Get-AhmDefaultSettings),
        $User
    )
    $data = Get-AhmDemoLookupData -Snapshot $Snapshot -Settings $Settings
    $directory = {
        param($Text)
        $text = $Text.Trim()
        $words = @(($text -replace ',', ' ') -split '\s+' | Where-Object { $_ })
        $users = @($data.Directory | Where-Object {
                if ($text -like '*@*') { return $_.Upn -eq $text -or $_.Mail -eq $text }
                $given, $surname = $_.DisplayName -split ' ', 2
                ($_.DisplayName -like "$text*") -or ($_.Upn -like "$text*") -or
                ($words.Count -eq 2 -and (($given -like "$($words[0])*" -and $surname -like "$($words[1])*") -or ($given -like "$($words[1])*" -and $surname -like "$($words[0])*")))
            } | Sort-Object DisplayName)
        [pscustomobject]@{ Status = if ($users) { 'Found' } else { 'NotFound' }; Users = $users; Message = '' }
    }.GetNewClosure()
    $hostIndex = { param($Pools) [pscustomobject]@{ Items = $data.Items; Errors = @() } }.GetNewClosure()
    $rowProvider = {
        param($Pool, $SessionHosts, $Settings)
        if ($Pool.Id -eq $data.TestPool.Id) { return @(New-AhmHostRows -HostPool $Pool -SessionHosts $SessionHosts -Vms $data.TestVms -Settings $Settings) }
        $names = @($SessionHosts.HostName)
        @($Snapshot.Rows | Where-Object { $_.HostName -in $names })
    }.GetNewClosure()
    $accessProvider = {
        param($Pool, $User)
        $upn = if ($User) { $User.Upn } else { '' }
        $groups = if ($Pool.Id -eq $data.TestPool.Id) { @('hp-demo-imagetest-DAG') } else { @('hp-demo-personal-DAG') }
        $status = if (-not $User) { 'Unknown' }
        elseif ($Pool.Id -eq $data.TestPool.Id) { if ($upn -eq 'user002@contoso.example') { 'Direct' } else { 'None' } }
        elseif ($upn -eq 'user003@contoso.example') { 'None' }
        else { 'Group' }
        $message = switch ($status) {
            'Direct' { "Assigned directly to $($groups -join ', ')." }
            'Group' { "Assigned to $($groups -join ', ') through a group." }
            'None' { "Not assigned to $($groups -join ', '), directly or through any of its 1 group(s)." }
            default { 'The user could not be found in Entra ID, so application group access was not checked.' }
        }
        [pscustomobject]@{ HostPoolId = $Pool.Id; Status = $status; AppGroups = $groups; NoWorkspace = @(); Message = $message }
    }.GetNewClosure()
    $connectionProvider = {
        param($Pool, $Upn, $HostNames, $Hours)
        if ($Pool.Id -eq $data.TestPool.Id) {
            return [pscustomobject]@{ Status = 'None'; Message = "$($Pool.Name) sends no diagnostics to a Log Analytics workspace, so connection errors can't be read."; Hours = $Hours; Errors = @(); Connected = @() }
        }
        $Snapshot.Connections
    }.GetNewClosure()
    $params = @{
        Query = $Query; HostPools = $data.Pools; Settings = $Settings
        DirectorySearch = $directory; HostIndexProvider = $hostIndex; RowProvider = $rowProvider; AccessProvider = $accessProvider
        ConnectionProvider = $connectionProvider
    }
    if ($User) { $params.User = $User }
    Invoke-AhmUserLookup @params
}
