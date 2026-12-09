BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
}

Describe 'Workspace discovery' {
    BeforeAll {
        $script:Pool = [pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/hostPools/hp'; Name = 'hp'; IsPersonal = $true }
    }

    It 'finds the workspace that gets the Connection and Error logs' {
        InModuleScope AVDHostManager -Parameters @{ P = $Pool } {
            param($P)
            Mock Invoke-AhmArm {
                [pscustomobject]@{ value = @(
                        [pscustomobject]@{ properties = [pscustomobject]@{ storageAccountId = '/x/storage'; logs = @([pscustomobject]@{ category = 'Connection'; enabled = $true }) } }
                        [pscustomobject]@{ properties = [pscustomobject]@{ workspaceId = '/subscriptions/s/resourceGroups/m/providers/Microsoft.OperationalInsights/workspaces/law-a'
                                logs = @([pscustomobject]@{ category = 'Connection'; enabled = $true }, [pscustomobject]@{ category = 'Error'; enabled = $true }, [pscustomobject]@{ category = 'Feed'; enabled = $false }) } }
                    ) }
            }
            $ws = Get-AhmPoolWorkspace -HostPool $P
            $ws.Status | Should -Be 'Found'
            $ws.Name | Should -Be 'law-a'
            $ws.Categories | Should -Be @('Connection', 'Error')
            Should -Invoke Invoke-AhmArm -ParameterFilter { $Path -like '*/hostPools/hp/providers/Microsoft.Insights/diagnosticSettings?api-version=*' } -Times 1
        }
    }

    It 'accepts the allLogs category group' {
        InModuleScope AVDHostManager -Parameters @{ P = $Pool } {
            param($P)
            Mock Invoke-AhmArm { [pscustomobject]@{ value = @([pscustomobject]@{ properties = [pscustomobject]@{ workspaceId = '/w/law-b'; logs = @([pscustomobject]@{ categoryGroup = 'allLogs'; enabled = $true }) } }) } }
            (Get-AhmPoolWorkspace -HostPool $P).Status | Should -Be 'Found'
        }
    }

    It 'says when nothing or the wrong logs are sent, or the settings cannot be read' {
        InModuleScope AVDHostManager -Parameters @{ P = $Pool } {
            param($P)
            Mock Invoke-AhmArm { [pscustomobject]@{ value = @() } }
            (Get-AhmPoolWorkspace -HostPool $P).Status | Should -Be 'None'
            Mock Invoke-AhmArm { [pscustomobject]@{ value = @([pscustomobject]@{ properties = [pscustomobject]@{ workspaceId = '/w/law-c'; logs = @([pscustomobject]@{ category = 'Checkpoint'; enabled = $true }) } }) } }
            $ws = Get-AhmPoolWorkspace -HostPool $P
            $ws.Status | Should -Be 'NoConnectionLogs'
            $ws.Message | Should -Match 'law-c'
            Mock Invoke-AhmArm { throw 'Azure returned 403' }
            (Get-AhmPoolWorkspace -HostPool $P).Status | Should -Be 'Error'
        }
    }
}

Describe 'Log queries' {
    It 'escapes text in KQL string literals and lists' {
        InModuleScope AVDHostManager {
            ConvertTo-AhmKqlString "o'brien\x" | Should -Be "'o\'brien\\x'"
            ConvertTo-AhmKqlList @('B@x', 'b@x', '') | Should -Be "dynamic(['b@x'])"
            ConvertTo-AhmKqlList @() | Should -Be 'dynamic([])'
            $q = Get-AhmConnectionQuery -HostNames @('VM-1.corp.example') -Users @("o'brien@contoso.example") -Hours 6
            $q.Errors | Should -Match "let hosts = dynamic\(\['vm-1.corp.example'\]\);"
            $q.Errors | Should -Match "o\\'brien"
            $q.Errors | Should -Match 'ago\(6h\)'
            $q.Connected | Should -Match "State == 'Connected'"
        }
    }

    It 'queries the workspace through ARM and converts the table' {
        InModuleScope AVDHostManager {
            Mock Invoke-AhmArm {
                [pscustomobject]@{ tables = @([pscustomobject]@{ name = 'PrimaryResult'
                            columns = @([pscustomobject]@{ name = 'TimeGenerated'; type = 'datetime' }, [pscustomobject]@{ name = 'UserName'; type = 'string' }, [pscustomobject]@{ name = 'ServiceError'; type = 'bool' })
                            rows = @(, @('2026-12-08T10:00:00Z', 'a@contoso.example', 'true')) }) }
            }
            $rows = @(Invoke-AhmLogQuery -WorkspaceId '/w/law' -Query 'WVDErrors' -Hours 12)
            $rows.Count | Should -Be 1
            $rows[0].TimeGenerated.Kind | Should -Be 'Utc'
            $rows[0].ServiceError | Should -BeTrue
            Should -Invoke Invoke-AhmArm -ParameterFilter { $Method -eq 'POST' -and $Path -eq '/w/law/api/query?api-version=2017-01-01-preview' -and $Body.timespan -eq 'PT12H' } -Times 1
        }
    }
}

Describe 'Connection findings' {
    BeforeAll {
        $script:Now = [datetime]::SpecifyKind([datetime]'2026-12-08T12:00:00', 'Utc')
        function New-Failure {
            param([datetime] $Time, [string] $HostName = '', [string] $User = 'alice@contoso.example', [string] $Code = 'ConnectionFailedNoHealthyRdshAvailable', [bool] $ServiceError = $false)
            [pscustomobject]@{ TimeGenerated = $Time; UserName = $User; SessionHostName = $HostName; ActivityType = 'Connection'; CodeSymbolic = $Code; Message = 'msg'; ServiceError = $ServiceError; Source = 'RDBroker'; CorrelationId = 'c-1' }
        }
        function New-Activity {
            param([object[]] $Errors = @(), [object[]] $Connected = @())
            [pscustomobject]@{ Status = 'Found'; Workspace = [pscustomobject]@{ Name = 'law' }; Message = ''; Hours = 24; Errors = $Errors; Connected = $Connected }
        }
        $script:Row = [pscustomobject]@{ HostName = 'vm-001.corp.example'; AssignedUser = 'Alice@contoso.example' }
    }

    It 'flags a desktop whose last attempt failed, matching by host or by the assigned user' {
        $activity = New-Activity -Errors @(
            (New-Failure -Time $Now.AddMinutes(-10) -HostName 'VM-001.corp.example')
            (New-Failure -Time $Now.AddMinutes(-20) -Code 'ConnectionFailedPersonalDesktopFailedToBeStarted')
            (New-Failure -Time $Now.AddMinutes(-5) -HostName 'vm-002.corp.example' -User 'bob@contoso.example')
        ) -Connected @([pscustomobject]@{ SessionHostName = 'vm-001.corp.example'; UserName = 'alice@contoso.example'; LastConnected = $Now.AddHours(-5) })
        $finding = InModuleScope AVDHostManager -Parameters @{ R = $Row; A = $activity } {
            param($R, $A)
            $summary = Get-AhmConnectionSummary -Row $R -Activity $A
            @($summary.Failures).Count | Should -Be 2
            $summary.LastAttemptFailed | Should -BeTrue
            Get-AhmConnectionFinding $summary
        }
        $finding.Id | Should -Be 'ConnectionFailing'
        $finding.Detail | Should -Match 'ConnectionFailedNoHealthyRdshAvailable ×1, ConnectionFailedPersonalDesktopFailedToBeStarted ×1|ConnectionFailedPersonalDesktopFailedToBeStarted ×1, ConnectionFailedNoHealthyRdshAvailable ×1'
        $finding.Detail | Should -Match 'last successful connection'
    }

    It 'calls errors followed by a successful connection recent, not failing' {
        $activity = New-Activity -Errors @(New-Failure -Time $Now.AddHours(-6) -HostName 'vm-001.corp.example' -ServiceError $true) `
            -Connected @([pscustomobject]@{ SessionHostName = 'vm-001.corp.example'; UserName = 'alice@contoso.example'; LastConnected = $Now.AddHours(-1) })
        $finding = InModuleScope AVDHostManager -Parameters @{ R = $Row; A = $activity } { param($R, $A) Get-AhmConnectionFinding (Get-AhmConnectionSummary -Row $R -Activity $A) }
        $finding.Id | Should -Be 'ConnectionErrorsRecent'
        $finding.Severity | Should -Be 'Info'
        $finding.Detail | Should -Match 'correlation id c-1'
    }

    It 'keeps connection findings through a deep check update, and notes a pool without logs' {
        InModuleScope AVDHostManager {
            $settings = Get-AhmDefaultSettings
            $snapshot = New-AhmDemoSnapshot -Settings $settings
            $failing = @($snapshot.Rows | Where-Object { @($_.Findings).Id -contains 'ConnectionFailing' })
            $failing.Count | Should -Be 2
            $recovered = $snapshot.Rows | Where-Object VmName -eq 'avd-demo-004'
            @($recovered.Findings).Id | Should -Contain 'ConnectionErrorsRecent'
            $recovered.State | Should -Not -Be 'Warning'
            $recovered.ConnectionText | Should -Be '3 h ago'
            Add-AhmDeepResult -Rows $snapshot.Rows -DeepResults $snapshot.DeepResults -Settings $settings
            @($recovered.Findings).Id | Should -Contain 'ConnectionErrorsRecent'

            $provider = { param($Pool, $Hosts, $Users, $Hours) [pscustomobject]@{ Status = 'None'; Workspace = $null; Message = 'hp sends no diagnostics.'; Hours = $Hours; Errors = @(); Connected = @() } }
            $errorsBefore = @($snapshot.Errors).Count
            Update-AhmSnapshotConnections -Snapshot $snapshot -Settings $settings -ActivityProvider $provider
            @($snapshot.Rows | Where-Object { $_.ConnectionFindings.Count }) | Should -BeNullOrEmpty
            $snapshot.Rows[0].ConnectionCheckText | Should -Be 'hp sends no diagnostics.'
            @($snapshot.Errors).Count | Should -Be $errorsBefore

            $broken = { param($Pool, $Hosts, $Users, $Hours) throw 'boom' }
            Update-AhmSnapshotConnections -Snapshot $snapshot -Settings $settings -ActivityProvider $broken
            @($snapshot.Errors)[-1] | Should -Match 'boom'
        }
    }
}

Describe 'Connection errors in the user lookup' {
    It 'adds the user''s connection history per pool' {
        InModuleScope AVDHostManager {
            $now = [datetime]::UtcNow
            $pool = [pscustomobject]@{ Id = '/p'; Name = 'hp' }
            $failure = [pscustomobject]@{ TimeGenerated = $now.AddMinutes(-5); UserName = 'Alice@contoso.example'; SessionHostName = ''; ActivityType = 'Feed'; CodeSymbolic = 'ConnectionFailedUserNotAuthorized'; Message = 'not authorized'; ServiceError = $false; Source = 'x'; CorrelationId = 'c' }
            $activity = [pscustomobject]@{ Status = 'Found'; Message = ''; Hours = 24; Errors = @($failure); Connected = @() }
            $check = Get-AhmLookupConnectionCheck -Activity $activity -Upn 'alice@contoso.example' -Pool $pool
            $check.Severity | Should -Be 'Warning'
            $check.Detail | Should -Match 'ConnectionFailedUserNotAuthorized'
            (Get-AhmLookupConnectionCheck -Activity ([pscustomobject]@{ Status = 'Found'; Message = ''; Hours = 24; Errors = @(); Connected = @() }) -Upn 'alice@contoso.example' -Pool $pool).Severity | Should -Be 'OK'
            (Get-AhmLookupConnectionCheck -Activity ([pscustomobject]@{ Status = 'None'; Message = 'no logs'; Hours = 24; Errors = @(); Connected = @() }) -Upn 'a' -Pool $pool).Title | Should -Be 'No connection logs'
        }
    }

    It 'reports a failed start in the demo lookup once, from the user''s side' {
        InModuleScope AVDHostManager {
            $settings = Get-AhmDefaultSettings
            $snapshot = New-AhmDemoSnapshot -Settings $settings
            $row = $snapshot.Rows | Where-Object { @($_.Findings).Id -contains 'ConnectionFailing' -and $_.PowerState -eq 'deallocated' } | Select-Object -First 1
            $result = Invoke-AhmDemoUserLookup -Query $row.AssignedUser -Snapshot $snapshot -Settings $settings
            $titles = @($result.Checks | ForEach-Object Title)
            @($titles | Where-Object { $_ -eq 'Last connection attempt failed' }).Count | Should -Be 1
            ($result.Checks | Where-Object Title -eq 'Last connection attempt failed').Detail | Should -Match 'PersonalDesktopFailedToBeStarted'
        }
    }
}
