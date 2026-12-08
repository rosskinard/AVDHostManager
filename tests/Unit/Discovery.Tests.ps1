BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
}

Describe 'Invoke-AhmResourceGraph' {
    It 'follows skip tokens until every page is read' {
        InModuleScope AVDHostManager {
            Mock Search-AzGraph {
                if (-not $SkipToken) { [pscustomobject]@{ Data = @([pscustomobject]@{ n = 1 }, [pscustomobject]@{ n = 2 }); SkipToken = 'page2' } }
                else { [pscustomobject]@{ Data = @([pscustomobject]@{ n = 3 }); SkipToken = $null } }
            }
            $rows = @(Invoke-AhmResourceGraph -Query 'resources' -Subscription 'sub-1')
            $rows.n | Should -Be @(1, 2, 3)
            Should -Invoke Search-AzGraph -Times 2 -Exactly
        }
    }
}

Describe 'ConvertTo-AhmSessionHost' {
    It 'reads the Az 6.x shape with flattened failure details' {
        InModuleScope AVDHostManager {
            $raw = [pscustomobject]@{
                Name = 'hp-test/vm-001.corp.example'; Id = 'id-1'; Status = 'Available'; AllowNewSession = $true
                AssignedUser = 'alice@contoso.example'; AgentVersion = '1.0.1.1'; Session = 1
                ResourceId = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm-001'
                LastHeartBeat = [datetime]::new(1, 1, 1); StatusTimestamp = [datetime]::SpecifyKind([datetime]::new(2026, 12, 1, 8, 0, 0), 'Utc')
                HealthCheckResult = @([pscustomobject]@{ HealthCheckName = 'DomainTrustCheck'; HealthCheckResult = 'HealthCheckFailed'; AdditionalFailureDetailMessage = 'trust lost'; AdditionalFailureDetailErrorCode = 5 })
            }
            $sh = ConvertTo-AhmSessionHost $raw
            $sh.HostPoolName | Should -Be 'hp-test'
            $sh.HostName | Should -Be 'vm-001.corp.example'
            $sh.VmName | Should -Be 'vm-001'
            $sh.SessionCount | Should -Be 1
            $sh.LastHeartBeat | Should -BeNullOrEmpty
            $sh.StatusTimestamp.Kind | Should -Be 'Utc'
            $sh.HealthChecks[0].Message | Should -Be 'trust lost'
            $sh.HealthChecks[0].ErrorCode | Should -Be 5
        }
    }

    It 'reads the older shape with nested failure details' {
        InModuleScope AVDHostManager {
            $raw = [pscustomobject]@{
                Name = 'hp-test/vm-001.corp.example'
                SessionHostHealthCheckResult = @([pscustomobject]@{ HealthCheckName = 'UrlsAccessibleCheck'; HealthCheckResult = 'HealthCheckFailed'; AdditionalFailureDetail = [pscustomobject]@{ Message = 'blocked'; ErrorCode = 7 } })
            }
            $sh = ConvertTo-AhmSessionHost $raw
            $sh.HealthChecks[0].Message | Should -Be 'blocked'
            $sh.HealthChecks[0].ErrorCode | Should -Be 7
        }
    }

    It 'treats a missing AllowNewSession as allowed' {
        InModuleScope AVDHostManager {
            (ConvertTo-AhmSessionHost ([pscustomobject]@{ Name = 'hp/vm.corp.example' })).AllowNewSession | Should -BeTrue
            (ConvertTo-AhmSessionHost ([pscustomobject]@{ Name = 'hp/vm.corp.example'; AllowNewSession = $false })).AllowNewSession | Should -BeFalse
        }
    }
}

Describe 'ConvertTo-AhmUserSession' {
    It 'takes the host name from the session resource name' {
        InModuleScope AVDHostManager {
            $s = ConvertTo-AhmUserSession ([pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/3'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Disconnected' })
            $s.HostName | Should -Be 'vm-001.corp.example'
            $s.SessionId | Should -Be '3'
            $s.State | Should -Be 'Disconnected'
        }
    }
}

Describe 'Get-AhmHostPool' {
    BeforeAll {
        Mock -ModuleName AVDHostManager Get-AzSubscription { [pscustomobject]@{ Id = 'sub-1'; State = 'Enabled' }; [pscustomobject]@{ Id = 'sub-2'; State = 'Disabled' } }
        Mock -ModuleName AVDHostManager Search-AzGraph {
            [pscustomobject]@{
                Data      = @(
                    [pscustomobject]@{ id = 'p1'; name = 'hp-personal'; resourceGroup = 'rg'; subscriptionId = 'sub-1'; subscriptionName = 'Sub One'; hostPoolType = 'Personal'; startVMOnConnect = $true }
                    [pscustomobject]@{ id = 'p2'; name = 'hp-pooled'; resourceGroup = 'rg'; subscriptionId = 'sub-1'; subscriptionName = 'Sub One'; hostPoolType = 'Pooled'; startVMOnConnect = $null }
                )
                SkipToken = $null
            }
        }
    }

    It 'returns personal pools only by default' {
        $pools = @(Get-AhmHostPool -TenantId 't1')
        $pools.Name | Should -Be @('hp-personal')
        $pools[0].StartVMOnConnect | Should -BeTrue
    }

    It 'includes pooled pools when asked' {
        @(Get-AhmHostPool -TenantId 't1' -IncludePooled).Name | Should -Be @('hp-personal', 'hp-pooled')
    }

    It 'queries only enabled subscriptions' {
        $null = Get-AhmHostPool -TenantId 't1'
        Should -Invoke -ModuleName AVDHostManager Search-AzGraph -ParameterFilter { ($Subscription -join ',') -eq 'sub-1' }
    }
}

Describe 'Get-AhmPoolSnapshot' {
    BeforeAll {
        $script:Pool = New-TestPool
        Mock -ModuleName AVDHostManager Get-AzWvdSessionHost {
            [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example'; Status = 'Available'; AllowNewSession = $true; AssignedUser = 'alice@contoso.example'; AgentVersion = '1.0.1.1'; ResourceId = '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-001' }
            [pscustomobject]@{ Name = 'hp-test/vm-002.corp.example'; Status = 'Unavailable'; AllowNewSession = $true; AssignedUser = 'bob@contoso.example'; AgentVersion = '1.0.1.1'; ResourceId = '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-002' }
        }
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession {
            [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Active' }
        }
    }

    It 'joins hosts, sessions and VM power states' {
        Mock -ModuleName AVDHostManager Search-AzGraph {
            [pscustomobject]@{
                Data      = @(
                    [pscustomobject]@{ id = '/subscriptions/sub-1/resourcegroups/rg-vms/providers/microsoft.compute/virtualmachines/vm-001'; name = 'vm-001'; powerState = 'PowerState/running'; provisioningState = 'Succeeded' }
                    [pscustomobject]@{ id = '/subscriptions/sub-1/resourcegroups/rg-vms/providers/microsoft.compute/virtualmachines/vm-002'; name = 'vm-002'; powerState = 'PowerState/running'; provisioningState = 'Succeeded' }
                    [pscustomobject]@{ id = '/subscriptions/sub-1/resourcegroups/rg-vms/providers/microsoft.compute/virtualmachines/unrelated'; name = 'unrelated'; powerState = 'PowerState/running' }
                )
                SkipToken = $null
            }
        }
        $snapshot = Get-AhmPoolSnapshot -HostPool $script:Pool
        $snapshot.Errors | Should -BeNullOrEmpty
        $snapshot.Rows.Count | Should -Be 2
        ($snapshot.Rows | Where-Object VmName -eq 'vm-001').SessionCount | Should -Be 1
        ($snapshot.Rows | Where-Object VmName -eq 'vm-002').Findings.Id | Should -Be @('HeartbeatLost')
        Should -Invoke -ModuleName AVDHostManager Get-AzWvdSessionHost -ParameterFilter { $HostPoolName -eq 'hp-test' -and $ResourceGroupName -eq 'rg-pool' -and $SubscriptionId -eq 'sub-1' }
    }

    It 'reports a VM query failure without marking every VM as missing' {
        Mock -ModuleName AVDHostManager Search-AzGraph { throw 'throttled' }
        $snapshot = Get-AhmPoolSnapshot -HostPool $script:Pool
        $snapshot.Errors | Should -Match 'power states could not be read'
        $snapshot.Rows.Findings.Id | Should -Not -Contain 'VmNotFound'
        $snapshot.Rows.PowerState | Should -Be @('?', '?')
    }
}
