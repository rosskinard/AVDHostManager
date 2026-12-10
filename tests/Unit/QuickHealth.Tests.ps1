BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $script:Settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }

    function Get-Ids {
        param([hashtable] $HostOverride = @{}, $Vm = (New-TestVm), [object[]] $Sessions = @(), $Pool = (New-TestPool), [version] $PoolVersion, [version] $LatestVersion, [switch] $VmDataUnavailable)
        $params = @{
            SessionHost = (New-TestHost $HostOverride); Sessions = $Sessions; Vm = $Vm; HostPool = $Pool
            Settings = $script:Settings; VmDataUnavailable = $VmDataUnavailable
        }
        if ($PoolVersion) { $params.PoolAgentVersion = $PoolVersion }
        if ($LatestVersion) { $params.LatestAgentVersion = $LatestVersion }
        @(Get-AhmQuickFinding @params | ForEach-Object Id)
    }
}

Describe 'Get-AhmQuickFinding' {
    It 'finds nothing on a healthy, running, assigned host' {
        Get-Ids | Should -BeNullOrEmpty
    }

    It 'accepts a deallocated VM when Start VM on Connect is on' {
        Get-Ids -HostOverride @{ Status = 'Shutdown' } -Vm (New-TestVm 'deallocated') | Should -BeNullOrEmpty
    }

    It 'flags a deallocated VM when Start VM on Connect is off' {
        Get-Ids -HostOverride @{ Status = 'Shutdown' } -Vm (New-TestVm 'deallocated') -Pool (New-TestPool $false) | Should -Be @('NoStartOnConnect')
    }

    It 'treats a hibernated VM as expected (Info), not NoStartOnConnect, even with Start VM on Connect off' {
        Get-Ids -HostOverride @{ Status = 'Shutdown' } -Vm (New-TestVm -PowerState 'deallocated' -IsHibernated) -Pool (New-TestPool $false) | Should -Be @('VmHibernated')
    }

    It 'flags a stopped (still billed) VM' {
        Get-Ids -Vm (New-TestVm 'stopped') | Should -Contain 'VmStoppedNotDeallocated'
    }

    It 'flags a running VM that AVD reports as <_>' -ForEach @('Unavailable', 'NoHeartbeat', 'Shutdown', '') {
        Get-Ids -HostOverride @{ Status = $_ } | Should -Be @('HeartbeatLost')
    }

    It 'does not flag an unavailable status while the VM is deallocated' {
        Get-Ids -HostOverride @{ Status = 'Unavailable' } -Vm (New-TestVm 'deallocated') | Should -BeNullOrEmpty
    }

    It 'reports a failed agent update with the error message' {
        $finding = Get-AhmQuickFinding -SessionHost (New-TestHost @{ Status = 'UpgradeFailed'; UpdateErrorMessage = 'exit code 1603' }) -Vm (New-TestVm) -HostPool (New-TestPool) -Settings $script:Settings
        $finding.Id | Should -Be 'AgentUpgradeFailed'
        $finding.Detail | Should -Match '1603'
        $finding.Remediations.Id | Should -Contain 'ReinstallAgent'
    }

    It 'flags an agent update that has run for longer than the threshold' {
        Get-Ids -HostOverride @{ Status = 'Upgrading'; StatusTimestamp = [datetime]::UtcNow.AddHours(-5) } | Should -Be @('AgentUpgradeStuck')
    }

    It 'does not flag an agent update that just started' {
        Get-Ids -HostOverride @{ Status = 'Upgrading'; StatusTimestamp = [datetime]::UtcNow.AddMinutes(-10) } | Should -BeNullOrEmpty
    }

    It 'reports the SxS listener once when both the status and the health check say so' {
        Get-Ids -HostOverride @{ Status = 'SxSStackListenerNotReady'; HealthChecks = @(New-TestCheck 'SxSStackListenerCheck') } | Should -Be @('SxSListenerNotReady')
    }

    It 'maps <_> to a domain join problem' -ForEach @('NotJoinedToDomain', 'DomainTrustRelationshipLost') {
        Get-Ids -HostOverride @{ Status = $_ } | Should -Be @('DomainJoin')
    }

    It 'maps a failed DomainTrustCheck to a domain join problem' {
        Get-Ids -HostOverride @{ HealthChecks = @(New-TestCheck 'DomainTrustCheck') } | Should -Be @('DomainJoin')
    }

    It 'reports other failed health checks generically' {
        Get-Ids -HostOverride @{ HealthChecks = @(New-TestCheck 'UrlsAccessibleCheck'), (New-TestCheck 'MetaDataServiceCheck' 'HealthCheckSucceeded') } | Should -Be @('HealthCheckFailed')
    }

    It 'reports an unexpected status as needing assistance' {
        Get-Ids -HostOverride @{ Status = 'SomethingNew' } | Should -Be @('NeedsAssistance')
    }

    It 'flags more than one session' {
        Get-Ids -Sessions @((New-TestSession), (New-TestSession -State 'Disconnected')) | Should -Be @('MultipleSessions')
    }

    It 'flags a session listed while the VM is deallocated as stuck' {
        Get-Ids -HostOverride @{ Status = 'Shutdown' } -Vm (New-TestVm 'deallocated') -Sessions @(New-TestSession -State 'Disconnected') | Should -Be @('StuckSession')
    }

    It 'flags a session from someone other than the assigned user' {
        Get-Ids -Sessions @(New-TestSession -User 'mallory@contoso.example') | Should -Be @('ForeignSession')
    }

    It 'compares user names without regard to case' {
        Get-Ids -Sessions @(New-TestSession -User 'ALICE@Contoso.Example') | Should -BeNullOrEmpty
    }

    It 'flags drain mode' {
        Get-Ids -HostOverride @{ AllowNewSession = $false } | Should -Be @('DrainMode')
    }

    It 'flags a host with no assigned user' {
        Get-Ids -HostOverride @{ AssignedUser = '' } | Should -Be @('Unassigned')
    }

    It 'flags a session host whose VM is missing' {
        Get-Ids -Vm $null | Should -Be @('VmNotFound')
    }

    It 'skips VM checks when VM data could not be read' {
        Get-Ids -Vm $null -VmDataUnavailable | Should -BeNullOrEmpty
    }

    It 'still applies status rules when VM data could not be read' {
        Get-Ids -Vm $null -VmDataUnavailable -HostOverride @{ Status = 'UpgradeFailed' } | Should -Be @('AgentUpgradeFailed')
    }

    It 'flags a failed VM provisioning state' {
        Get-Ids -Vm (New-TestVm -ProvisioningState 'Failed') | Should -Be @('VmProvisioningFailed')
    }

    It 'notes an agent older than the pool' {
        Get-Ids -PoolVersion '1.0.200.1' | Should -Be @('AgentVersionBehind')
    }

    It 'offers Upgrade agent instead of the pool-relative check once Microsoft''s current release is known' {
        Get-Ids -PoolVersion '1.0.200.1' -LatestVersion '1.0.300.1' | Should -Be @('AgentUpdateAvailable')
    }

    It 'still falls back to the pool-relative check when this host is not behind Microsoft''s release' {
        # Pool says most hosts run 1.0.200.1 (this host, at the default 1.0.100.1, is behind that), but
        # Microsoft's latest is older than the pool's own version — an unlikely but possible case (the
        # pool may be ahead through validation flighting) — so AgentVersionBehind is still the one shown.
        Get-Ids -PoolVersion '1.0.200.1' -LatestVersion '1.0.50.1' | Should -Be @('AgentVersionBehind')
    }

    It 'flags an old heartbeat on an available host' {
        Get-Ids -HostOverride @{ LastHeartBeat = [datetime]::UtcNow.AddHours(-25) } | Should -Be @('HeartbeatStale')
    }

    It 'does not flag a heartbeat less than 24 hours old' {
        Get-Ids -HostOverride @{ LastHeartBeat = [datetime]::UtcNow.AddHours(-23) } | Should -BeNullOrEmpty
    }
}

Describe 'New-AhmHostRows' {
    BeforeAll {
        $hosts = @(
            New-TestHost @{ VmName = 'vm-001'; HostName = 'vm-001.corp.example'; AgentVersion = '1.0.200.1' }
            New-TestHost @{ VmName = 'vm-002'; HostName = 'vm-002.corp.example'; AgentVersion = '1.0.200.1'; Status = 'UpgradeFailed'; ResourceId = '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-002' }
            New-TestHost @{ VmName = 'vm-003'; HostName = 'vm-003.corp.example'; AgentVersion = '1.0.100.1'; ResourceId = '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-003' }
        )
        $vms = @((New-TestVm), (New-TestVm -Name 'vm-002'), (New-TestVm -Name 'vm-003'))
        $sessions = @(New-TestSession -HostName 'VM-001.CORP.EXAMPLE')
        $script:Rows = @(New-AhmHostRows -HostPool (New-TestPool) -SessionHosts $hosts -Sessions $sessions -Vms $vms -Settings $script:Settings)
    }

    It 'returns one row per session host, worst state first' {
        $script:Rows.Count | Should -Be 3
        $script:Rows[0].VmName | Should -Be 'vm-002'
        $script:Rows[0].State | Should -Be 'Critical'
    }

    It 'matches VMs by resource id regardless of case' {
        $script:Rows.PowerState | Should -Not -Contain 'missing'
    }

    It 'matches sessions to hosts regardless of case' {
        ($script:Rows | Where-Object VmName -eq 'vm-001').SessionCount | Should -Be 1
    }

    It 'uses the most common agent version in the pool as the baseline' {
        ($script:Rows | Where-Object VmName -eq 'vm-003').Findings.Id | Should -Be @('AgentVersionBehind')
        ($script:Rows | Where-Object VmName -eq 'vm-003').State | Should -Be 'QuickOK'
    }

    It 'labels hosts with no problems as OK from the quick check' {
        ($script:Rows | Where-Object VmName -eq 'vm-001').StateLabel | Should -Be 'OK (quick)'
    }

    It 'offers Start/Stop/Restart VM on every row, gated by the current power state' {
        $running = $script:Rows | Where-Object VmName -eq 'vm-001'
        $running.PowerActions.Count | Should -Be 3
        ($running.PowerActions | Where-Object Id -eq 'StartVm').Allowed | Should -BeFalse
        ($running.PowerActions | Where-Object Id -eq 'RestartVm').Allowed | Should -BeTrue
        ($running.PowerActions | Where-Object Id -eq 'StopVm').Allowed | Should -BeTrue
    }
}

Describe 'Get-AhmPowerActions' {
    It 'allows only Start when the VM is off' {
        $actions = @(Get-AhmPowerActions -PowerState 'deallocated' -PowerKnown $true)
        ($actions | Where-Object Id -eq 'StartVm').Allowed | Should -BeTrue
        ($actions | Where-Object Id -eq 'RestartVm').Allowed | Should -BeFalse
        ($actions | Where-Object Id -eq 'StopVm').Allowed | Should -BeFalse
    }

    It 'offers Stop for a VM that is stopped but still billed' {
        $actions = @(Get-AhmPowerActions -PowerState 'stopped' -PowerKnown $true)
        ($actions | Where-Object Id -eq 'StartVm').Allowed | Should -BeTrue
        ($actions | Where-Object Id -eq 'StopVm').Allowed | Should -BeTrue
        ($actions | Where-Object Id -eq 'RestartVm').Allowed | Should -BeFalse
    }

    It 'allows only Restart and Stop when the VM is running' {
        $actions = @(Get-AhmPowerActions -PowerState 'running' -PowerKnown $true)
        ($actions | Where-Object Id -eq 'StartVm').Allowed | Should -BeFalse
        ($actions | Where-Object Id -eq 'RestartVm').Allowed | Should -BeTrue
        ($actions | Where-Object Id -eq 'StopVm').Allowed | Should -BeTrue
    }

    It 'allows nothing when the power state is not known' {
        $actions = @(Get-AhmPowerActions -PowerState 'missing' -PowerKnown $false)
        $actions.Allowed | Should -Not -Contain $true
    }
}

Describe 'State catalogue' {
    It 'names a known remediation for every state' {
        InModuleScope AVDHostManager {
            foreach ($entry in $script:AhmStateCatalogue.Values) {
                foreach ($id in $entry.Remediations) { $script:AhmRemediationCatalogue.Contains($id) | Should -BeTrue -Because $id }
                $entry.Severity | Should -BeIn @('Critical', 'Warning', 'Info')
            }
        }
    }
}
