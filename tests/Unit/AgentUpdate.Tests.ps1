BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_AUDIT_PATH = Join-Path $TestDrive 'audit'
}

AfterAll {
    Remove-Item Env:AHM_AUDIT_PATH -ErrorAction SilentlyContinue
}

Describe 'Agent update setting' {
    It 'reads a scheduled setting from the host pool' {
        InModuleScope AVDHostManager {
            $raw = [pscustomobject]@{ type = 'Scheduled'; useSessionHostLocalTime = $false; maintenanceWindowTimeZone = 'Eastern Standard Time'
                maintenanceWindows = @([pscustomobject]@{ dayOfWeek = 'Saturday'; hour = 2 }, [pscustomobject]@{ dayOfWeek = 'Sunday'; hour = 23 }) }
            $setting = ConvertFrom-AhmAgentUpdateProperty $raw
            $setting.Type | Should -Be 'Scheduled'
            $setting.Windows.Count | Should -Be 2
            Format-AhmAgentUpdate $setting | Should -Be 'Scheduled: Saturday 02:00–04:00, Sunday 23:00–01:00 (Eastern Standard Time)'
        }
    }

    It 'treats a missing or Default setting as not scheduled' {
        InModuleScope AVDHostManager {
            (ConvertFrom-AhmAgentUpdateProperty $null).Type | Should -Be 'Default'
            (ConvertFrom-AhmAgentUpdateProperty ([pscustomobject]@{ type = 'Default' })).Type | Should -Be 'Default'
            Format-AhmAgentUpdate (New-AhmAgentUpdateSetting) | Should -Match '^Not scheduled'
        }
    }

    It 'names each problem Azure would refuse' {
        InModuleScope AVDHostManager {
            @(Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC')) | Should -Contain 'Choose at least one maintenance window.'
            $three = 1..3 | ForEach-Object { @{ DayOfWeek = 'Monday'; Hour = $_ } }
            @(Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows $three)) | Should -Contain 'Azure allows at most two maintenance windows.'
            $same = @(@{ DayOfWeek = 'Monday'; Hour = 1 }, @{ DayOfWeek = 'Monday'; Hour = 1 })
            (Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows $same)) -join ' ' | Should -Match 'are the same'
            $one = @(@{ DayOfWeek = 'Funday'; Hour = 24 })
            $problems = (Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Scheduled -Windows $one)) -join ' '
            $problems | Should -Match 'Funday'
            $problems | Should -Match '0 to 23'
            $problems | Should -Match 'Choose a time zone'
            (Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'Mars/Olympus' -Windows @(@{ DayOfWeek = 'Monday'; Hour = 1 }))) -join ' ' | Should -Match 'not a Windows time zone'
            @(Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Scheduled -UseSessionHostLocalTime $true -Windows @(@{ DayOfWeek = 'Monday'; Hour = 1 }))) | Should -BeNullOrEmpty
            @(Test-AhmAgentUpdateSetting (New-AhmAgentUpdateSetting -Type Default)) | Should -BeNullOrEmpty
        }
    }

    It 'sends only agentUpdate, without a time zone when local time is used' {
        InModuleScope AVDHostManager {
            $body = ConvertTo-AhmAgentUpdateBody (New-AhmAgentUpdateSetting -Type Scheduled -UseSessionHostLocalTime $true -TimeZone 'UTC' -Windows @(@{ DayOfWeek = 'Friday'; Hour = 22 }))
            @($body.properties.Keys) | Should -Be @('agentUpdate')
            $body.properties.agentUpdate.Contains('maintenanceWindowTimeZone') | Should -BeFalse
            $json = $body | ConvertTo-Json -Depth 10 -Compress
            $json | Should -Match '"maintenanceWindows":\[\{"dayOfWeek":"Friday","hour":22\}\]'
            (ConvertTo-AhmAgentUpdateBody (New-AhmAgentUpdateSetting)).properties.agentUpdate.type | Should -Be 'Default'
        }
    }

    It 'notes VMs that are off during the window' {
        InModuleScope AVDHostManager {
            $rows = @([pscustomobject]@{ PowerState = 'running' }, [pscustomobject]@{ PowerState = 'deallocated' })
            $setting = New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows @(@{ DayOfWeek = 'Monday'; Hour = 1 })
            (Get-AhmAgentUpdateNote -Setting $setting -Rows $rows) -join ' ' | Should -Match '1 of 2 VMs are not running'
            (Get-AhmAgentUpdateNote -Setting (New-AhmAgentUpdateSetting)) -join ' ' | Should -Match 'working hours'
        }
    }

    It 'lets only operators with hostpools/write on a personal pool change it' {
        InModuleScope AVDHostManager {
            $pool = [pscustomobject]@{ Id = '/x'; Name = 'hp'; IsPersonal = $true }
            (Get-AhmAgentUpdateAccess -HostPool $pool).Allowed | Should -BeTrue
            $reader = [pscustomobject]@{ Pool = @([pscustomobject]@{ Actions = @('Microsoft.DesktopVirtualization/*/read'); NotActions = @() }) }
            $result = Get-AhmAgentUpdateAccess -HostPool $pool -Access $reader
            $result.Allowed | Should -BeFalse
            $result.Reason | Should -Match 'hostpools/write'
            $writer = [pscustomobject]@{ Pool = @([pscustomobject]@{ Actions = @('Microsoft.DesktopVirtualization/hostpools/*'); NotActions = @() }) }
            (Get-AhmAgentUpdateAccess -HostPool $pool -Access $writer).Allowed | Should -BeTrue
            $pooled = [pscustomobject]@{ Id = '/y'; Name = 'hp2'; IsPersonal = $false }
            (Get-AhmAgentUpdateAccess -HostPool $pooled -Access $writer).Allowed | Should -BeFalse
        }
    }
}

Describe 'Set-AhmAgentUpdate' {
    BeforeEach {
        Remove-Item -Recurse -Force $env:AHM_AUDIT_PATH -ErrorAction SilentlyContinue
    }

    It 'patches the host pool, reads it back and audits before and after' {
        InModuleScope AVDHostManager {
            $script:calls = [System.Collections.Generic.List[object]]::new()
            $script:stored = [pscustomobject]@{ type = 'Default' }
            Mock Invoke-AhmArm {
                $script:calls.Add([pscustomobject]@{ Method = $Method; Path = $Path; Body = $Body })
                if ($Method -eq 'PATCH') { $script:stored = $Body.properties.agentUpdate | ConvertTo-Json -Depth 5 | ConvertFrom-Json }
                [pscustomobject]@{ properties = [pscustomobject]@{ agentUpdate = $script:stored } }
            }
            $pool = [pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/hostPools/hp'; Name = 'hp'; IsPersonal = $true }
            $new = New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows @(@{ DayOfWeek = 'Saturday'; Hour = 3 })
            $result = Set-AhmAgentUpdate -HostPool $pool -Setting $new
            $result.Outcome | Should -Be 'Succeeded'
            $result.Message | Should -Match 'Not scheduled.*→ Scheduled: Saturday 03:00–05:00 \(UTC\)'
            @($script:calls | Where-Object Method -eq 'PATCH').Count | Should -Be 1
            $script:calls[1].Path | Should -Match '/hostPools/hp\?api-version=2024-04-03$'
            $entry = Get-AhmAuditEntry -Last 1
            $entry.action | Should -Be 'AgentUpdateWindow'
            $entry.target | Should -Be 'hp'
            $entry.parameters.before | Should -Match '^Not scheduled'
            $entry.parameters.after | Should -Match '^Scheduled'
        }
    }

    It 'changes nothing in a dry run, and still logs it' {
        InModuleScope AVDHostManager {
            Mock Invoke-AhmArm { throw 'no Azure calls expected' }
            $pool = [pscustomobject]@{ Id = '/p'; Name = 'hp'; IsPersonal = $true }
            $new = New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows @(@{ DayOfWeek = 'Saturday'; Hour = 3 })
            $result = Set-AhmAgentUpdate -HostPool $pool -Setting $new -Current (New-AhmAgentUpdateSetting) -DryRun
            $result.Outcome | Should -Be 'DryRun'
            Should -Invoke Invoke-AhmArm -Times 0
            (Get-AhmAuditEntry -Last 1).dryRun | Should -BeTrue
        }
    }

    It 'does not call Azure for an invalid, unchanged or pooled setting' {
        InModuleScope AVDHostManager {
            Mock Invoke-AhmArm { throw 'no Azure calls expected' }
            $pool = [pscustomobject]@{ Id = '/p'; Name = 'hp'; IsPersonal = $true }
            (Set-AhmAgentUpdate -HostPool $pool -Setting (New-AhmAgentUpdateSetting -Type Scheduled) -Current (New-AhmAgentUpdateSetting)).Outcome | Should -Be 'Invalid'
            (Set-AhmAgentUpdate -HostPool $pool -Setting (New-AhmAgentUpdateSetting) -Current (New-AhmAgentUpdateSetting)).Outcome | Should -Be 'Unchanged'
            $pooled = [pscustomobject]@{ Id = '/p'; Name = 'hp'; IsPersonal = $false }
            (Set-AhmAgentUpdate -HostPool $pooled -Setting (New-AhmAgentUpdateSetting) -Current (New-AhmAgentUpdateSetting)).Outcome | Should -Be 'Refused'
            Should -Invoke Invoke-AhmArm -Times 0
        }
    }

    It 'reports a failure when Azure refuses or keeps a different value' {
        InModuleScope AVDHostManager {
            $pool = [pscustomobject]@{ Id = '/p'; Name = 'hp'; IsPersonal = $true }
            $new = New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows @(@{ DayOfWeek = 'Saturday'; Hour = 3 })
            Mock Invoke-AhmArm { if ($Method -eq 'PATCH') { throw 'Azure returned 403 (AuthorizationFailed): nope' } }
            $result = Set-AhmAgentUpdate -HostPool $pool -Setting $new -Current (New-AhmAgentUpdateSetting)
            $result.Outcome | Should -Be 'Failed'
            $result.Message | Should -Match 'AuthorizationFailed'
            (Get-AhmAuditEntry -Last 1).outcome | Should -Be 'Failed'

            Mock Invoke-AhmArm { [pscustomobject]@{ properties = [pscustomobject]@{ agentUpdate = [pscustomobject]@{ type = 'Default' } } } }
            $result = Set-AhmAgentUpdate -HostPool $pool -Setting $new -Current (New-AhmAgentUpdateSetting -Type Scheduled -TimeZone 'UTC' -Windows @(@{ DayOfWeek = 'Monday'; Hour = 1 }))
            $result.Outcome | Should -Be 'Failed'
            $result.Message | Should -Match 'now reports: Not scheduled'
        }
    }
}
