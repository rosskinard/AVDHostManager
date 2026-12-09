BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_AUDIT_PATH = Join-Path $TestDrive 'audit'
}

AfterAll {
    Remove-Item Env:AHM_AUDIT_PATH -ErrorAction SilentlyContinue
}

Describe 'Get-AhmIntuneDevice' {
    It 'looks up each computer name in one $batch call of up to 20 requests' {
        InModuleScope AVDHostManager {
            $script:bodies = [System.Collections.Generic.List[object]]::new()
            Mock Get-AhmMgGraphContext { $null }
            Mock Invoke-AhmGraph {
                $script:bodies.Add($Body)
                $responses = foreach ($request in $Body.requests) {
                    $name = [regex]::Match([uri]::UnescapeDataString($request.url), "deviceName eq '([^']+)'").Groups[1].Value
                    $value = if ($name -eq 'vm-002') { @() } else { @([pscustomobject]@{ id = "id-$name"; deviceName = $name.ToUpperInvariant(); complianceState = 'compliant'; lastSyncDateTime = '2026-12-01T10:00:00Z'; userPrincipalName = 'a@contoso.example' }) }
                    [pscustomobject]@{ id = $request.id; status = 200; body = [pscustomobject]@{ value = $value } }
                }
                [pscustomobject]@{ responses = @($responses) }
            }
            $names = 1..25 | ForEach-Object { 'vm-{0:d3}' -f $_ }
            $map = Get-AhmIntuneDevice -Name ($names + 'VM-001')
            $map.Count | Should -Be 25
            $script:bodies.Count | Should -Be 2
            $script:bodies[0].requests.Count | Should -Be 20
            Should -Invoke Invoke-AhmGraph -ParameterFilter { $Method -eq 'POST' -and $Path -eq '/$batch' } -Times 2
            $map['vm-001'].Status | Should -Be 'Found'
            $map['vm-001'].DeviceId | Should -Be 'id-vm-001'
            $map['vm-001'].LastSync.Kind | Should -Be 'Utc'
            $map['vm-002'].Status | Should -Be 'NotFound'
            $script:bodies[0].requests[0].url | Should -Match '^/deviceManagement/managedDevices\?\$filter=deviceName%20eq%20%27vm-001%27&\$select='
        }
    }

    It 'keeps the newest of several devices with the same name' {
        InModuleScope AVDHostManager {
            $devices = @(
                [pscustomobject]@{ id = 'old'; deviceName = 'vm-1'; complianceState = 'noncompliant'; lastSyncDateTime = [datetime]'2026-01-01T00:00:00Z' }
                [pscustomobject]@{ id = 'new'; deviceName = 'VM-1'; complianceState = 'compliant'; lastSyncDateTime = [datetime]'2026-12-01T00:00:00Z' }
                [pscustomobject]@{ id = 'other'; deviceName = 'vm-10'; complianceState = 'compliant'; lastSyncDateTime = [datetime]'2026-12-02T00:00:00Z' }
            )
            $record = ConvertTo-AhmIntuneDevice -Name 'vm-1' -Devices $devices
            $record.DeviceId | Should -Be 'new'
            $record.Count | Should -Be 2
        }
    }

    It 'stops with the status when Graph refuses, and retries throttled requests' {
        InModuleScope AVDHostManager {
            Mock Get-AhmMgGraphContext { $null }
            Mock Invoke-AhmGraph { [pscustomobject]@{ responses = @([pscustomobject]@{ id = '0'; status = 403; body = [pscustomobject]@{ error = [pscustomobject]@{ message = 'Forbidden' } } }) } }
            $err = { Get-AhmIntuneDevice -Name 'vm-1' } | Should -Throw -PassThru
            $err.Exception.Data['StatusCode'] | Should -Be 403
            (Get-AhmIntuneUnavailableText $err.Exception) | Should -Match 'Connect Intune|Microsoft.Graph.Authentication'

            $script:tries = 0
            Mock Start-Sleep { }
            Mock Invoke-AhmGraph {
                $script:tries++
                $status = if ($script:tries -eq 1) { 429 } else { 200 }
                [pscustomobject]@{ responses = @([pscustomobject]@{ id = '0'; status = $status; headers = [pscustomobject]@{ 'Retry-After' = '2' }; body = [pscustomobject]@{ value = @() } }) }
            }
            (Get-AhmIntuneDevice -Name 'vm-1')['vm-1'].Status | Should -Be 'NotFound'
            $script:tries | Should -Be 2
            Should -Invoke Start-Sleep -ParameterFilter { $Seconds -eq 2 } -Times 1
        }
    }

    It 'uses the Graph SDK session when one exists' {
        InModuleScope AVDHostManager {
            Mock Get-AhmMgGraphContext { [pscustomobject]@{ Account = 'op@contoso.example' } }
            function Invoke-MgGraphRequest { param($Method, $Uri, $OutputType, $Body, $ContentType, $ErrorAction) }
            Mock Invoke-MgGraphRequest { [pscustomobject]@{ responses = @() } }
            Mock Invoke-AhmGraph { throw 'should not use the Az token' }
            $null = Invoke-AhmIntuneGraph -Method POST -Path '/$batch' -Body @{ requests = @() }
            Should -Invoke Invoke-MgGraphRequest -ParameterFilter { $Uri -eq 'https://graph.microsoft.com/v1.0/$batch' -and $Method -eq 'POST' } -Times 1
        }
    }
}

Describe 'Intune findings' {
    BeforeAll {
        $script:Now = [datetime]::SpecifyKind([datetime]'2026-12-08T12:00:00', 'Utc')
        $script:Settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }
        function New-IntuneRecord {
            param([hashtable] $Override = @{})
            $r = [ordered]@{ Name = 'vm-001'; Status = 'Found'; DeviceId = 'd1'; Compliance = 'compliant'; LastSync = $Now.AddHours(-2); PrimaryUser = 'alice@contoso.example'; OsVersion = '10.0'; Ownership = 'company'; EnrolledAt = $Now.AddDays(-90); Count = 1; Message = '' }
            foreach ($key in $Override.Keys) { $r[$key] = $Override[$key] }
            [pscustomobject]$r
        }
    }

    It 'finds nothing on a compliant device that checked in recently' {
        $row = [pscustomobject]@{ AssignedUser = 'alice@contoso.example'; PowerState = 'running' }
        $record = New-IntuneRecord
        @(InModuleScope AVDHostManager -Parameters @{ I = $record; R = $row; S = $Settings; N = $Now } { param($I, $R, $S, $N) Get-AhmIntuneFinding -Intune $I -Row $R -Settings $S -Now $N }) | Should -BeNullOrEmpty
    }

    It 'flags <Id>' -ForEach @(
        @{ Id = 'IntuneNoncompliant'; Override = @{ Compliance = 'noncompliant' }; Match = 'noncompliant' }
        @{ Id = 'IntuneSyncStale'; Override = @{ LastSync = [datetime]::SpecifyKind([datetime]'2026-11-20T12:00:00', 'Utc') }; Match = '18 days ago.*deallocated' }
        @{ Id = 'IntuneDuplicate'; Override = @{ Count = 3 }; Match = '3 devices' }
        @{ Id = 'IntunePrimaryUser'; Override = @{ PrimaryUser = 'bob@contoso.example' }; Match = 'bob@contoso.example' }
        @{ Id = 'IntuneNotFound'; Override = @{ Status = 'NotFound' }; Match = 'no device named vm-001' }
    ) {
        $row = [pscustomobject]@{ AssignedUser = 'alice@contoso.example'; PowerState = 'deallocated' }
        $record = New-IntuneRecord -Override $Override
        $findings = @(InModuleScope AVDHostManager -Parameters @{ I = $record; R = $row; S = $Settings; N = $Now } { param($I, $R, $S, $N) Get-AhmIntuneFinding -Intune $I -Row $R -Settings $S -Now $N })
        $finding = $findings | Where-Object Id -eq $Id
        $finding | Should -Not -BeNullOrEmpty
        $finding.Detail | Should -Match $Match
    }

    It 'adds Intune findings to the row and keeps them through a deep check update' {
        InModuleScope AVDHostManager -Parameters @{ N = $Now } {
            param($N)
            $settings = Get-AhmDefaultSettings
            $pool = [pscustomobject]@{ Id = '/p'; Name = 'hp'; StartVMOnConnect = $true; IsPersonal = $true }
            $sh = [pscustomobject]@{ Id = 'sh'; HostName = 'vm-001.corp.example'; VmName = 'vm-001'; HostPoolName = 'hp'; Status = 'Available'; AllowNewSession = $true
                AssignedUser = 'alice@contoso.example'; AgentVersion = '1.0'; LastHeartBeat = $N; StatusTimestamp = $N; UpdateState = 'Succeeded'; UpdateErrorMessage = ''
                ResourceId = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm-001'; SessionCount = 0; HealthChecks = @() }
            $vm = [pscustomobject]@{ Id = $sh.ResourceId.ToLowerInvariant(); Name = 'vm-001'; PowerState = 'running'; ProvisioningState = 'Succeeded'; VmSize = 'x' }
            $rows = @(New-AhmHostRows -HostPool $pool -SessionHosts @($sh) -Vms @($vm) -Settings $settings -Now $N)
            $rows[0].State | Should -Be 'QuickOK'
            $map = @{ 'vm-001' = [pscustomobject]@{ Name = 'vm-001'; Status = 'Found'; DeviceId = 'd'; Compliance = 'noncompliant'; LastSync = $N.AddHours(-1); PrimaryUser = 'alice@contoso.example'; OsVersion = ''; Ownership = ''; EnrolledAt = $null; Count = 1; Message = '' } }
            Add-AhmIntuneResult -Rows $rows -Intune $map -Settings $settings -Now $N
            $rows[0].State | Should -Be 'Warning'
            $rows[0].IntuneText | Should -Be 'Not compliant · 1 h ago'
            ($rows[0].Findings | Where-Object Id -eq 'IntuneNoncompliant').Remediations.Id | Should -Contain 'SyncIntuneCloud'
            ($rows[0].IntuneFields | Where-Object Label -eq 'Compliance').Value | Should -Be 'noncompliant'

            $deep = New-AhmDemoDeepResult -Row $rows[0] -Now $N
            Add-AhmDeepResult -Rows $rows -DeepResults @{ 'vm-001.corp.example' = $deep } -Settings $settings -Now $N
            @($rows[0].Findings).Id | Should -Contain 'IntuneNoncompliant'
            $rows[0].State | Should -Be 'Warning'
        }
    }

    It 'notes on every row why Intune could not be read, and never throws' {
        InModuleScope AVDHostManager {
            $settings = Get-AhmDefaultSettings
            $snapshot = New-AhmDemoSnapshot -Settings $settings
            $provider = { param($names) $e = [System.Exception]::new('Forbidden'); $e.Data['StatusCode'] = 403; throw $e }
            Update-AhmSnapshotIntune -Snapshot $snapshot -Settings $settings -DeviceProvider $provider
            @($snapshot.Errors)[-1] | Should -Match 'Graph refused \(403\)'
            @($snapshot.Rows | Where-Object { $_.IntuneFindings.Count }) | Should -BeNullOrEmpty
            $snapshot.Rows[0].IntuneCheckText | Should -Match 'refused'

            $settings.Intune.Enabled = $false
            $before = @($snapshot.Errors).Count
            Update-AhmSnapshotIntune -Snapshot $snapshot -Settings $settings -DeviceProvider $provider
            @($snapshot.Errors).Count | Should -Be $before
        }
    }

    It 'shows each Intune state in demo mode' {
        $snapshot = InModuleScope AVDHostManager { New-AhmDemoSnapshot -Settings (Get-AhmDefaultSettings) }
        $ids = @($snapshot.Rows | ForEach-Object { $_.Findings } | ForEach-Object Id)
        foreach ($id in 'IntuneNoncompliant', 'IntuneSyncStale', 'IntuneNotFound', 'IntuneDuplicate', 'IntunePrimaryUser') { $ids | Should -Contain $id }
        @($snapshot.Rows | Where-Object { -not $_.IntuneText }) | Should -BeNullOrEmpty
    }
}

Describe 'Ask Intune to sync' {
    It 'sends syncDevice for the row''s device, and only lists it in a dry run' {
        InModuleScope AVDHostManager {
            Mock Invoke-AhmIntuneGraph { }
            $pool = [pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/hostPools/hp'; Name = 'hp'; ResourceGroup = 'rg'; SubscriptionId = 's'; IsPersonal = $true }
            $snapshot = New-AhmDemoSnapshot -Settings (Get-AhmDefaultSettings)
            $row = $snapshot.Rows | Where-Object { @($_.Findings).Id -contains 'IntuneNoncompliant' } | Select-Object -First 1
            $dry = Invoke-AhmRemediation -HostPool $pool -Row $row -RemediationId SyncIntuneCloud -Settings (Get-AhmDefaultSettings) -DryRun
            $dry.Outcome | Should -Be 'DryRun'
            Should -Invoke Invoke-AhmIntuneGraph -Times 0
            $result = Invoke-AhmRemediation -HostPool $pool -Row $row -RemediationId SyncIntuneCloud -Settings (Get-AhmDefaultSettings)
            $result.Outcome | Should -Be 'Succeeded'
            Should -Invoke Invoke-AhmIntuneGraph -ParameterFilter { $Method -eq 'POST' -and $Path -eq "/deviceManagement/managedDevices/$($row.Intune.DeviceId)/syncDevice" } -Times 1

            $none = $snapshot.Rows | Where-Object { $_.Intune.Status -eq 'NotFound' } | Select-Object -First 1
            (Invoke-AhmRemediation -HostPool $pool -Row $none -RemediationId SyncIntuneCloud -Settings (Get-AhmDefaultSettings)).Outcome | Should -Be 'Skipped'
        }
    }
}
