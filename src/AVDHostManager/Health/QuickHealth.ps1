function Get-AhmQuickFinding {
    <#
    .SYNOPSIS
    Quick-tier health rules for one session host (control-plane data only). Returns findings.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $SessionHost,
        [object[]] $Sessions = @(),
        $Vm,
        [Parameter(Mandatory)] $HostPool,
        [Parameter(Mandatory)] [hashtable] $Settings,
        [version] $PoolAgentVersion,
        # Microsoft's current Production release (Get-AhmLatestAgentVersion); $null if not known.
        [version] $LatestAgentVersion,
        [switch] $VmDataUnavailable,
        [datetime] $Now = [datetime]::UtcNow
    )
    $findings = [System.Collections.Generic.List[object]]::new()
    $add = {
        param([string]$Id, [string]$Detail)
        $existing = $null
        foreach ($f in $findings) { if ($f.Id -eq $Id) { $existing = $f; break } }
        if (-not $existing) { $findings.Add((New-AhmFinding -Id $Id -Detail $Detail)); return }
        if ($Detail -and -not ([string]$existing.Detail).Contains($Detail)) { $existing.Detail = "$($existing.Detail) $Detail".Trim() }
    }
    $thresholds = $Settings.Thresholds
    $sessions = @($Sessions | Where-Object { $null -ne $_ })

    # --- VM power and provisioning ------------------------------------------------------------
    $power = if ($Vm) { [string]$Vm.PowerState } else { $null }
    $hibernated = [bool]($Vm -and $Vm.IsHibernated)
    $vmKnown = -not $VmDataUnavailable
    $vmRunning = (-not $vmKnown) -or $power -eq 'running'
    $vmOff = $vmKnown -and $power -in 'deallocated', 'stopped'
    $offMessage = 'The VM is off and the host pool does not have Start VM on Connect turned on, so the user cannot connect.'

    if ($vmKnown -and -not $Vm) {
        & $add 'VmNotFound' "The session host points to a VM that was not found ($($SessionHost.ResourceId)). It may have been deleted."
    }
    elseif ($Vm) {
        if ($Vm.ProvisioningState -eq 'Failed') { & $add 'VmProvisioningFailed' 'Azure reports the VM provisioning state as Failed.' }
        if ($power -eq 'stopped') { & $add 'VmStoppedNotDeallocated' 'The VM is stopped but not deallocated, so its compute is still billed.' }
        # A hibernated VM is deallocated by design, whether or not Start VM on Connect is on: that is
        # the point of hibernation, so it is not the NoStartOnConnect problem.
        if ($hibernated) { & $add 'VmHibernated' 'The VM is hibernated (its session was saved to disk and it is deallocated by design).' }
        elseif ($vmOff -and -not $HostPool.StartVMOnConnect) { & $add 'NoStartOnConnect' $offMessage }
    }

    # --- AVD status and health checks (only meaningful while the VM is running) -----------------
    if ($vmRunning -and ($Vm -or -not $vmKnown)) {
        $status = [string]$SessionHost.Status
        switch ($status) {
            'Available' { }
            'Upgrading' {
                $since = $SessionHost.StatusTimestamp
                if ($since -and ($Now - $since).TotalMinutes -gt $thresholds.UpgradingStuckMinutes) {
                    & $add 'AgentUpgradeStuck' "The agent has been updating since $($since.ToString('u'))."
                }
            }
            'UpgradeFailed' {
                $message = if ($SessionHost.UpdateErrorMessage) { "The last agent update failed: $($SessionHost.UpdateErrorMessage)" } else { 'The last agent update failed.' }
                & $add 'AgentUpgradeFailed' $message
            }
            'SxSStackListenerNotReady' { & $add 'SxSListenerNotReady' 'AVD reports the SxS stack listener is not ready.' }
            { $_ -in 'NotJoinedToDomain', 'DomainTrustRelationshipLost' } { & $add 'DomainJoin' "AVD reports $status." }
            { $_ -in 'Unavailable', 'NoHeartbeat', 'Shutdown', 'Disconnected', 'Unknown', '' } {
                $shown = if ($status) { $status } else { 'no status' }
                & $add 'HeartbeatLost' "The VM is running but AVD reports $shown."
            }
            'NeedsAssistance' { & $add 'NeedsAssistance' 'AVD reports NeedsAssistance; see the failed health checks.' }
            default { & $add 'NeedsAssistance' "AVD reports an unexpected status: $status." }
        }

        $heartbeat = $SessionHost.LastHeartBeat
        if ($status -eq 'Available' -and $heartbeat -and ($Now - $heartbeat).TotalMinutes -gt $thresholds.HeartbeatStaleMinutes) {
            & $add 'HeartbeatStale' "The last agent heartbeat was at $($heartbeat.ToString('u'))."
        }

        foreach ($check in @($SessionHost.HealthChecks)) {
            if (-not $check -or $check.Result -ne 'HealthCheckFailed') { continue }
            $detail = if ($check.Message) { "$($check.Name) failed: $($check.Message)" } else { "$($check.Name) failed." }
            switch ($check.Name) {
                'SxSStackListenerCheck' { & $add 'SxSListenerNotReady' $detail }
                { $_ -in 'DomainJoinedCheck', 'DomainTrustCheck', 'DomainReachable' } { & $add 'DomainJoin' $detail }
                default { & $add 'HealthCheckFailed' $detail }
            }
        }

        # Microsoft's published current release (if it could be read, Get-AhmLatestAgentVersion) is
        # more informative than "behind the rest of this pool", so it replaces that check, not adds to
        # it. When it is not known (no internet from the GUI machine, the docs page changed, or the
        # check is off), the pool-relative comparison is the fallback, same as before.
        $version = $null
        if ([version]::TryParse([string]$SessionHost.AgentVersion, [ref]$version)) {
            if ($LatestAgentVersion -and $version -lt $LatestAgentVersion) {
                & $add 'AgentUpdateAvailable' "Agent $version; Microsoft's current Production release is $LatestAgentVersion."
            }
            elseif ($PoolAgentVersion -and $version -lt $PoolAgentVersion) {
                & $add 'AgentVersionBehind' "Agent $version; most hosts in this pool run $PoolAgentVersion."
            }
        }
    }

    # --- Sessions and assignment ------------------------------------------------------------------
    if ($sessions.Count -gt 1) {
        $list = ($sessions | ForEach-Object { "$($_.User) ($($_.State))" }) -join ', '
        & $add 'MultipleSessions' "$($sessions.Count) sessions on a single-session host: $list."
    }
    if ($sessions.Count -gt 0 -and $vmOff) {
        & $add 'StuckSession' "AVD still lists $($sessions.Count) session(s), but the VM is $power."
    }
    $assigned = [string]$SessionHost.AssignedUser
    if ($assigned) {
        foreach ($session in $sessions) {
            if ($session.User -and $session.User -ne $assigned) {
                & $add 'ForeignSession' "Session for $($session.User) ($($session.State)); the assigned user is $assigned."
            }
        }
    }
    else {
        & $add 'Unassigned' 'No user is assigned to this personal desktop.'
    }
    if ($SessionHost.AllowNewSession -eq $false) {
        & $add 'DrainMode' 'New sessions are turned off (drain mode), so the assigned user cannot sign in.'
    }

    $findings.ToArray()
}

function Get-AhmPoolAgentVersion {
    <#
    .SYNOPSIS
    The agent version most hosts in the pool run (highest wins a tie).
    #>
    [CmdletBinding()]
    param([object[]] $SessionHosts = @())
    $versions = foreach ($sh in $SessionHosts) {
        $v = $null
        if ([version]::TryParse([string]$sh.AgentVersion, [ref]$v)) { $v }
    }
    if (-not $versions) { return $null }
    $versions | Group-Object { $_.ToString() } |
        Sort-Object @{ Expression = 'Count'; Descending = $true }, @{ Expression = { [version]$_.Name }; Descending = $true } |
        Select-Object -First 1 | ForEach-Object { [version]$_.Name }
}

function Get-AhmPowerActions {
    <#
    .SYNOPSIS
    Start VM / Stop VM / Restart VM for the selected host, always offered (not tied to a finding),
    greyed out by current power state here and, once Set-AhmRowAccess runs, by permission too.
    #>
    [CmdletBinding()]
    param([string] $PowerState, [bool] $PowerKnown = $true)
    $running = $PowerKnown -and $PowerState -eq 'running'
    $off = $PowerKnown -and $PowerState -in 'deallocated', 'stopped'
    $stoppedOnly = $PowerKnown -and $PowerState -eq 'stopped'
    $unknownReason = 'The VM power state could not be read.'
    @(
        [pscustomobject]@{
            Id = 'StartVm'; Name = 'Start VM'; FindingId = $null
            Allowed = $off
            Reason  = if ($off) { $script:AhmRemediationCatalogue.StartVm.Description }
            elseif ($running) { 'The VM is already running.' } else { $unknownReason }
        }
        [pscustomobject]@{
            Id = 'RestartVm'; Name = 'Restart VM'; FindingId = $null
            Allowed = $running
            Reason  = if ($running) { $script:AhmRemediationCatalogue.RestartVm.Description }
            elseif ($off) { 'The VM is off. Use Start VM instead.' } else { $unknownReason }
        }
        [pscustomobject]@{
            # Also offered for a VM that is stopped but not deallocated: it is still billed until it is.
            Id = 'StopVm'; Name = 'Stop VM'; FindingId = $null
            Allowed = $running -or $stoppedOnly
            Reason  = if ($running -or $stoppedOnly) { $script:AhmRemediationCatalogue.StopVm.Description }
            elseif ($off) { 'The VM is already deallocated.' } else { $unknownReason }
        }
    )
}

function ConvertTo-AhmVersionSortKey {
    <#
    .SYNOPSIS
    A text key that sorts version numbers in numeric order (1.0.9 before 1.0.10).
    #>
    param([AllowNull()] [string] $Version)
    (@("$Version" -split '\.' | ForEach-Object { if ($_ -match '^\d+$') { $_.PadLeft(8, '0') } else { $_ } }) -join '.')
}

function New-AhmHostRows {
    <#
    .SYNOPSIS
    Joins session hosts, sessions and VMs and applies the quick-tier rules. One row per session host.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [object[]] $SessionHosts = @(),
        [object[]] $Sessions = @(),
        [object[]] $Vms = @(),
        [Parameter(Mandatory)] [hashtable] $Settings,
        [version] $LatestAgentVersion,
        [switch] $VmDataUnavailable,
        [datetime] $Now = [datetime]::UtcNow
    )
    $vmById = @{}
    foreach ($vm in $Vms) { if ($vm.Id) { $vmById[$vm.Id.ToLowerInvariant()] = $vm } }
    $sessionsByHost = @{}
    foreach ($session in $Sessions) {
        if (-not $session.HostName) { continue }
        $key = $session.HostName.ToLowerInvariant()
        if (-not $sessionsByHost.ContainsKey($key)) { $sessionsByHost[$key] = [System.Collections.Generic.List[object]]::new() }
        $sessionsByHost[$key].Add($session)
    }
    $poolVersion = Get-AhmPoolAgentVersion -SessionHosts $SessionHosts

    $rows = foreach ($sh in $SessionHosts) {
        $vm = if ($sh.ResourceId) { $vmById[$sh.ResourceId.ToLowerInvariant()] } else { $null }
        $hostKey = ([string]$sh.HostName).ToLowerInvariant()
        $hostSessions = if ($sessionsByHost.ContainsKey($hostKey)) { $sessionsByHost[$hostKey].ToArray() } else { @() }
        $findingParams = @{
            SessionHost       = $sh
            Sessions          = $hostSessions
            Vm                = $vm
            HostPool          = $HostPool
            Settings          = $Settings
            PoolAgentVersion  = $poolVersion
            LatestAgentVersion = $LatestAgentVersion
            VmDataUnavailable = $VmDataUnavailable
            Now               = $Now
        }
        $findings = @(Get-AhmQuickFinding @findingParams)
        $power = if ($vm) { $vm.PowerState } elseif ($VmDataUnavailable) { '?' } else { 'missing' }
        # PowerState keeps the raw Azure value ('deallocated', …) for everything that compares against
        # it; PowerStateLabel is what the UI shows, so a hibernated VM reads "hibernated" instead of the
        # generic "deallocated" (DESIGN.md Q12-adjacent, see HANDOFF.md Current state on hibernation).
        $isHibernated = [bool]($vm -and $vm.IsHibernated)
        $powerLabel = if ($isHibernated) { 'hibernated' } else { $power }
        $powerActions = @(Get-AhmPowerActions -PowerState $power -PowerKnown ([bool]$vm))
        # Always leads with the count (including 0), then each session's own state.
        $sessionSummary = if ($hostSessions.Count -eq 0) { '0' } else { "$($hostSessions.Count) (" + (($hostSessions | ForEach-Object State) -join ', ') + ')' }
        # For the grid's cell color: worst session state present, so the column reads at a glance.
        $worstSession = if ($hostSessions.State -contains 'Active') { 'Active' }
        elseif ($hostSessions.State -contains 'Disconnected') { 'Disconnected' }
        elseif ($hostSessions.Count) { $hostSessions[0].State } else { '' }
        $resourceGroup = if ($sh.ResourceId) { ($sh.ResourceId -split '/')[4] } else { '' }
        $row = [pscustomobject]@{
            State           = $null
            StateLabel      = $null
            StateRank       = $null
            VmName          = $sh.VmName
            HostName        = $sh.HostName
            HostPoolName    = $HostPool.Name
            AssignedUser    = $sh.AssignedUser
            Status          = $sh.Status
            # When this row's status, power, sessions etc. were last read from Azure (a quick refresh
            # of the whole pool; Add-AhmDeepResult bumps this again, to the deep check's own time, if
            # that is more recent). Shown in the detail pane so "is this what the VM looks like right
            # now, or from five minutes ago" has an answer other than "trust me".
            LastCheckedAt   = $Now
            PowerState      = $power
            PowerStateLabel = $powerLabel
            IsHibernated    = $isHibernated
            PowerActions    = $powerActions
            VmSize          = if ($vm) { $vm.VmSize } else { '' }
            SessionCount    = $hostSessions.Count
            SessionSummary  = $sessionSummary
            WorstSessionState = $worstSession
            SessionUsers    = ($hostSessions | ForEach-Object User | Sort-Object -Unique) -join ', '
            AllowNewSession = $sh.AllowNewSession
            Drain           = if ($sh.AllowNewSession) { '' } else { 'On' }
            AgentVersion    = $sh.AgentVersion
            # Sort keys: the grid sorts these columns by number, not by their display text.
            AgentSort       = ConvertTo-AhmVersionSortKey $sh.AgentVersion
            DiskSort        = [double]-1
            UptimeSort      = [double]-1
            DeepSort        = [double]-1
            ConnectionSort  = [double]-2
            LastHeartBeat   = $sh.LastHeartBeat
            StatusTimestamp = $sh.StatusTimestamp
            UpdateState     = $sh.UpdateState
            IssueSummary    = ''
            NoIssueText     = ''
            QuickFindings   = $findings
            Findings        = $findings
            Sessions        = $hostSessions
            HealthChecks    = @($sh.HealthChecks)
            ResourceGroup   = $resourceGroup
            VmResourceId    = $sh.ResourceId
            SessionHostId   = $sh.Id
            Deep            = $null
            DeepCheckedAt   = $null
            DeepFresh       = $false
            DeepAge         = ''
            DeepCheckText   = 'Not run yet. Use "Deep check…" to look inside the VM (disk, updates, agent, logons, join).'
            DiskText        = ''
            UptimeText      = ''   # only known from a deep check (os.bootUtc); blank until one has run
            DeepFields      = @()
            Intune          = $null
            IntuneText      = ''
            IntuneFindings  = @()
            IntuneFields    = @()
            IntuneCheckText = 'Not read.'
            Connection          = $null
            ConnectionText      = ''
            ConnectionFindings  = @()
            ConnectionFields    = @()
            ConnectionCheckText = 'Not read.'
            DetailFields    = @(
                [pscustomobject]@{ Label = 'Last checked'; Value = $Now.ToLocalTime().ToString('g') }
                [pscustomobject]@{ Label = 'Assigned user'; Value = if ($sh.AssignedUser) { $sh.AssignedUser } else { '(none)' } }
                [pscustomobject]@{ Label = 'AVD status'; Value = $sh.Status }
                [pscustomobject]@{ Label = 'Status since'; Value = if ($sh.StatusTimestamp) { $sh.StatusTimestamp.ToLocalTime().ToString('g') } else { '' } }
                [pscustomobject]@{ Label = 'Power state'; Value = $power }
                [pscustomobject]@{ Label = 'VM size'; Value = if ($vm) { $vm.VmSize } else { '' } }
                [pscustomobject]@{ Label = 'Agent'; Value = $sh.AgentVersion }
                [pscustomobject]@{ Label = 'Last heartbeat'; Value = if ($sh.LastHeartBeat) { $sh.LastHeartBeat.ToLocalTime().ToString('g') } else { '' } }
                [pscustomobject]@{ Label = 'New sessions'; Value = if ($sh.AllowNewSession) { 'Allowed' } else { 'Off (drain mode)' } }
                [pscustomobject]@{ Label = 'Resource group'; Value = $resourceGroup }
            )
        }
        Update-AhmRowState -Row $row
        $row
    }
    $rows | Sort-Object StateRank, VmName
}

function Update-AhmRowState {
    <#
    .SYNOPSIS
    Recomputes a row's state, badge and issue text from its findings and whether a fresh deep check ran.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Row)
    $findings = @($Row.Findings)
    $state = Get-AhmOverallState -Findings $findings -DeepChecked:([bool]$Row.DeepFresh)
    $Row.State = $state
    $Row.StateLabel = $script:AhmStateLabel[$state]
    $Row.StateRank = $script:AhmStateRank[$state]
    $severityRank = @{ Critical = 0; Warning = 1; Info = 2 }
    $Row.IssueSummary = ($findings | Sort-Object { $severityRank[$_.Severity] } | ForEach-Object Title) -join '; '
    $Row.NoIssueText = if ($findings.Count) { '' }
    elseif ($state -eq 'Ready') { 'Ready: the quick check and the deep check found no issues.' }
    elseif ($Row.Deep) { 'The quick check found no issues. The last deep check is too old to call this host ready; run it again.' }
    else { 'The quick check found no issues. Run a deep check to confirm the host is ready.' }
}
