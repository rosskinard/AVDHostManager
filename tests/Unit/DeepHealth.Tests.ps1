BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_AUDIT_PATH = Join-Path $TestDrive 'audit'
    $env:AHM_CACHE_PATH = Join-Path $TestDrive 'cache'

    $script:Settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }
    $script:Pool = New-TestPool
    $script:Now = [datetime]::SpecifyKind([datetime]'2026-12-08T12:00:00', 'Utc')

    # Clean deep data shaped like the remote script's JSON. -Change replaces parts, e.g. @{ disk = @{...} }.
    function New-DeepData {
        param([hashtable] $Change = @{}, [object[]] $Logons = @())
        $data = @{
            v = 1
            disk = @{ sizeGB = 128; freeGB = 60 }
            os = @{ version = '10.0.26100.4652'; name = 'Windows 11 Enterprise'; bootUtc = '2026-12-05T08:00:00Z' }
            reboot = @{ pending = $false; reasons = @() }
            updates = @{ lastInstallUtc = '2026-12-01T03:00:00Z'; failed = 0; failures = @() }
            intune = @{ enrolled = $true; ime = 'Running' }
            agent = @{ bootLoader = 'Running'; agent = 'Running'; registered = $true; msiFailures = 0; msiLast = ''; errors24h = 0; lastError = '' }
            sxs = @{ listening = $true }
            logons = $Logons
            join = @{ entra = $true; domain = $true; name = 'corp.example'; secureChannel = $true }
            errors = @()
        }
        foreach ($key in $Change.Keys) {
            if ($data[$key] -is [hashtable] -and $Change[$key] -is [hashtable]) { foreach ($k in $Change[$key].Keys) { $data[$key][$k] = $Change[$key][$k] } }
            else { $data[$key] = $Change[$key] }
        }
        $data | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    }

    function New-Deep {
        param(
            [string] $HostName = 'vm-001.corp.example', [string] $Outcome = 'Checked', $Data = (New-DeepData),
            [datetime] $CheckedAt = $script:Now.AddMinutes(-5), [string] $VmAgent = 'Ready', [string[]] $ExtensionErrors = @(), [string] $Message = ''
        )
        [pscustomobject]@{
            HostName = $HostName; VmName = ($HostName -split '\.')[0]; CheckedAt = $CheckedAt; Outcome = $Outcome; Message = $Message
            PowerState = 'running'; VmAgent = $VmAgent; VmAgentMessage = ''; ExtensionErrors = $ExtensionErrors
            Data = if ($Outcome -eq 'Checked') { $Data } else { $null }
        }
    }

    function New-Rows {
        param([object[]] $Sessions = @(), [int] $Count = 1)
        $hosts = 1..$Count | ForEach-Object { New-TestHost @{ HostName = ('vm-{0:d3}.corp.example' -f $_); VmName = ('vm-{0:d3}' -f $_); ResourceId = ('/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-{0:d3}' -f $_) } }
        $vms = 1..$Count | ForEach-Object { New-TestVm -Name ('vm-{0:d3}' -f $_) }
        @(New-AhmHostRows -HostPool $script:Pool -SessionHosts $hosts -Sessions $Sessions -Vms $vms -Settings $script:Settings -Now $script:Now)
    }

    function Get-Ids {
        param($Deep, $Row = (New-Rows)[0], [version] $PoolOs)
        @(Get-AhmDeepFinding -Deep $Deep -Row $Row -Settings $script:Settings -PoolOsVersion $PoolOs -Now $script:Now).Id
    }
}

AfterAll {
    Remove-Item Env:AHM_AUDIT_PATH, Env:AHM_CACHE_PATH -ErrorAction SilentlyContinue
}

Describe 'Get-AhmDeepFinding' {
    It 'finds nothing on a clean host' {
        Get-Ids (New-Deep) | Should -BeNullOrEmpty
    }

    It 'flags low and critical disk space by percent or GB' -ForEach @(
        @{ Size = 128; Free = 30; Expected = $null }
        @{ Size = 128; Free = 18; Expected = 'DiskLow' }        # 14 %
        @{ Size = 150; Free = 19; Expected = 'DiskLow' }        # 12.7 % and under 20 GB
        @{ Size = 128; Free = 9; Expected = 'DiskCritical' }    # 7 %
        @{ Size = 64; Free = 7; Expected = 'DiskCritical' }     # under 10 GB
    ) {
        $ids = Get-Ids (New-Deep -Data (New-DeepData @{ disk = @{ sizeGB = $Size; freeGB = $Free } }))
        if ($Expected) { $ids | Should -Be @($Expected) } else { $ids | Should -BeNullOrEmpty }
    }

    It 'flags a pending restart, failed updates and Intune state' {
        $data = New-DeepData @{
            reboot = @{ pending = $true; reasons = @('Windows Update') }
            updates = @{ failed = 1; failures = @(@{ kb = 'KB5012599'; name = 'Cumulative Update for Windows 11'; hresult = '0x80070643'; description = 'Windows Update encountered an unknown error.' }) }
            intune = @{ enrolled = $true; ime = 'Stopped' }
        }
        $deep = New-Deep -Data $data
        $ids = Get-Ids $deep
        $ids | Should -Contain 'PendingReboot'
        $ids | Should -Contain 'UpdatesFailing'
        $ids | Should -Contain 'IntuneAgentStopped'
        $finding = Get-AhmDeepFinding -Deep $deep -Row (New-Rows)[0] -Settings $script:Settings -Now $script:Now | Where-Object Id -eq 'UpdatesFailing'
        $finding.Detail | Should -Match 'KB5012599'
        $finding.Detail | Should -Match 'Cumulative Update for Windows 11'
        $finding.Detail | Should -Match '0x80070643'
        $finding.Detail | Should -Match "0x80070643: The update's installer failed" -Because 'a known code reads better than the VM''s generic text'
        Get-Ids (New-Deep -Data (New-DeepData @{ intune = @{ enrolled = $false; ime = 'Missing' } })) | Should -Be @('IntuneNotEnrolled')
        Get-Ids (New-Deep -Data (New-DeepData @{ intune = @{ enrolled = $true; ime = 'Missing' } })) | Should -BeNullOrEmpty -Because 'the extension only installs when Intune needs it'
    }

    It 'describes Windows Update codes in plain words' {
        InModuleScope AVDHostManager {
            Get-AhmWindowsUpdateErrorText -HResult '0x80240022' -Description 'Exception from HRESULT: 0x80240022' | Should -Be 'Every update in the operation failed.'
            Get-AhmWindowsUpdateErrorText -HResult '0X8024402c' | Should -Match 'could not be resolved' -Because 'case does not matter'
            Get-AhmWindowsUpdateErrorText -HResult '0x80244ABC' -Description 'Exception from HRESULT: 0x80244ABC' | Should -Match 'could not talk to the update server' -Because 'unknown codes fall back to their range'
            Get-AhmWindowsUpdateErrorText -HResult '0x80246ABC' | Should -Be 'Windows Update could not download the update.'
            Get-AhmWindowsUpdateErrorText -HResult '0x80071234' -Description 'Some real text.' | Should -Be 'Some real text.' -Because 'a useful VM description is kept'
            Get-AhmWindowsUpdateErrorText -HResult '0x80071234' -Description 'Exception from HRESULT: 0x80071234' | Should -BeNullOrEmpty
            Add-AhmWindowsUpdateErrorText '1 of 2 update(s) installed; failed: KB1 (0x80240022); KB2 (0x80071234)' |
                Should -Be '1 of 2 update(s) installed; failed: KB1 (0x80240022: Every update in the operation failed); KB2 (0x80071234)'
        }
    }

    It 'flags updates that are pending but not yet failing' {
        Get-Ids (New-Deep -Data (New-DeepData @{ updates = @{ pending = 3 } })) | Should -Be @('UpdatesPending')
        InModuleScope AVDHostManager { (New-AhmFinding -Id 'UpdatesPending' -Detail 'x').Severity | Should -Be 'Info' }
        Get-Ids (New-Deep -Data (New-DeepData @{ updates = @{ pending = 0 } })) | Should -BeNullOrEmpty
    }

    It 'flags an older Windows build than the pool' {
        $deep = New-Deep -Data (New-DeepData @{ os = @{ version = '10.0.26100.4061' } })
        Get-Ids $deep -PoolOs '10.0.26100.4652' | Should -Be @('OsBuildBehind')
        Get-Ids (New-Deep) -PoolOs '10.0.26100.4652' | Should -BeNullOrEmpty
    }

    It 'flags agent problems' {
        Get-Ids (New-Deep -Data (New-DeepData @{ agent = @{ agent = 'Stopped' } })) | Should -Be @('AgentServiceDown')
        Get-Ids (New-Deep -Data (New-DeepData @{ agent = @{ registered = $false } })) | Should -Be @('AgentNotRegistered')
        Get-Ids (New-Deep -Data (New-DeepData @{ agent = @{ msiFailures = 2; msiLast = 'failed' } })) | Should -Be @('AgentInstallErrors')
        Get-Ids (New-Deep -Data (New-DeepData @{ sxs = @{ listening = $false } })) | Should -Be @('SxSListenerNotReady')
    }

    It 'flags join problems' {
        Get-Ids (New-Deep -Data (New-DeepData @{ join = @{ entra = $false; domain = $false } })) | Should -Be @('DomainJoin')
        Get-Ids (New-Deep -Data (New-DeepData @{ join = @{ secureChannel = $false } })) | Should -Be @('DomainJoin')
        Get-Ids (New-Deep -Data (New-DeepData @{ join = @{ entra = $true; domain = $false; secureChannel = $null } })) | Should -BeNullOrEmpty
    }

    It 'flags an AVD session the VM has no logon for, only when the check is recent' {
        $session = New-TestSession -State 'Disconnected'
        $session.CreateTime = $script:Now.AddHours(-2)
        $row = (New-Rows -Sessions @($session))[0]
        Get-Ids (New-Deep -Data (New-DeepData -Logons @())) -Row $row | Should -Be @('StuckSession')
        Get-Ids (New-Deep -Data (New-DeepData -Logons @(@{ user = 'alice'; id = 1; state = 'Disc' }))) -Row $row | Should -BeNullOrEmpty
        Get-Ids (New-Deep -Data (New-DeepData -Logons @()) -CheckedAt $script:Now.AddHours(-1)) -Row $row | Should -BeNullOrEmpty -Because 'sessions change; an old check cannot judge them'
    }

    It 'does not call a session stuck that started after the check' {
        $session = New-TestSession
        $session.CreateTime = $script:Now.AddMinutes(-1)
        $row = (New-Rows -Sessions @($session))[0]
        Get-Ids (New-Deep -Data (New-DeepData -Logons @()) -CheckedAt $script:Now.AddMinutes(-3)) -Row $row | Should -BeNullOrEmpty
    }

    It 'reports a failed check, a VM agent that is not ready, and failed extensions' {
        Get-Ids (New-Deep -Outcome Failed -Message 'timed out') | Should -Be @('DeepCheckFailed')
        Get-Ids (New-Deep -Outcome Failed -VmAgent 'Not Ready') | Should -Be @('VmAgentNotReady')
        Get-Ids (New-Deep -ExtensionErrors 'CustomScript: exit code 1') | Should -Be @('ExtensionFailed')
        Get-Ids (New-Deep -Outcome Skipped) | Should -BeNullOrEmpty
        Get-Ids (New-Deep -Outcome NoPermission) | Should -BeNullOrEmpty
    }
}

Describe 'Add-AhmDeepResult' {
    It 'makes a quick-OK host Ready after a fresh clean deep check' {
        $rows = New-Rows
        $rows[0].State | Should -Be 'QuickOK'
        Add-AhmDeepResult -Rows $rows -DeepResults @{ 'vm-001.corp.example' = (New-Deep) } -Settings $script:Settings -Now $script:Now
        $rows[0].State | Should -Be 'Ready'
        $rows[0].DeepFresh | Should -BeTrue
        $rows[0].DiskText | Should -Be '60 GB (47%)'
        $rows[0].UptimeText | Should -Be '3d 4h'
        ($rows[0].DeepFields | Where-Object Label -eq 'Join').Value | Should -Match 'AD DS \(corp.example\) \+ Entra ID; secure channel OK'
    }

    It 'keeps a host quick-OK when the deep check is stale, a skip, or not run' {
        $rows = New-Rows -Count 3
        $deep = @{
            'vm-001.corp.example' = New-Deep -CheckedAt $script:Now.AddHours(-30)
            'vm-002.corp.example' = New-Deep -HostName 'vm-002.corp.example' -Outcome Skipped -Message 'The VM is deallocated.'
        }
        Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $script:Settings -Now $script:Now
        $rows.State | Should -Be @('QuickOK', 'QuickOK', 'QuickOK')
        $rows[0].DeepCheckText | Should -Match 'older than 24 hours'
        $rows[1].DeepCheckText | Should -Match '^Not run: The VM is deallocated'
        $rows[2].DeepCheckText | Should -Match '^Not run yet'
        $rows[2].UptimeText | Should -BeNullOrEmpty -Because 'uptime is only known from a deep check'
    }

    It 'turns a deep problem into the row state and summary' {
        $rows = New-Rows
        Add-AhmDeepResult -Rows $rows -DeepResults @{ 'vm-001.corp.example' = (New-Deep -Data (New-DeepData @{ disk = @{ freeGB = 5 } })) } -Settings $script:Settings -Now $script:Now
        $rows[0].State | Should -Be 'Critical'
        $rows[0].IssueSummary | Should -Be 'C: almost full'
        $rows[0].Findings[0].Remediations.Id | Should -Be @('CleanDisk')
    }

    It 'merges a deep finding into the quick finding with the same id without changing the quick one' {
        $hosts = @(New-TestHost @{ Status = 'SxSStackListenerNotReady' })
        $rows = @(New-AhmHostRows -HostPool $script:Pool -SessionHosts $hosts -Vms @(New-TestVm) -Settings $script:Settings -Now $script:Now)
        $quickDetail = $rows[0].QuickFindings[0].Detail
        $deep = @{ 'vm-001.corp.example' = (New-Deep -Data (New-DeepData @{ sxs = @{ listening = $false } })) }
        Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $script:Settings -Now $script:Now
        Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $script:Settings -Now $script:Now
        @($rows[0].Findings | Where-Object Id -eq 'SxSListenerNotReady').Count | Should -Be 1
        ($rows[0].Findings | Where-Object Id -eq 'SxSListenerNotReady').Detail | Should -Match 'qwinsta'
        $rows[0].QuickFindings[0].Detail | Should -Be $quickDetail
    }

    It 'compares Windows builds once three hosts were checked' {
        $rows = New-Rows -Count 4
        $deep = @{}
        foreach ($i in 1..3) { $deep["vm-00$i.corp.example"] = New-Deep -HostName "vm-00$i.corp.example" }
        $deep['vm-004.corp.example'] = New-Deep -HostName 'vm-004.corp.example' -Data (New-DeepData @{ os = @{ version = '10.0.26100.3000' } })
        Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $script:Settings -Now $script:Now
        ($rows | Where-Object VmName -eq 'vm-004').Findings.Id | Should -Be @('OsBuildBehind')
        ($rows | Where-Object VmName -eq 'vm-004').State | Should -Be 'Ready' -Because 'Info findings do not block Ready'
    }

    It 'goes back to the quick findings when the deep result is removed' {
        $rows = New-Rows
        Add-AhmDeepResult -Rows $rows -DeepResults @{ 'vm-001.corp.example' = (New-Deep -Data (New-DeepData @{ disk = @{ freeGB = 5 } })) } -Settings $script:Settings -Now $script:Now
        Add-AhmDeepResult -Rows $rows -DeepResults @{} -Settings $script:Settings -Now $script:Now
        $rows[0].Findings | Should -BeNullOrEmpty
        $rows[0].State | Should -Be 'QuickOK'
    }
}

Describe 'Deep result map and cache' {
    It 'never replaces a real result with a skipped one' {
        $map = @{}
        $null = InModuleScope AVDHostManager -Parameters @{ Map = $map; Results = @((New-Deep)) } { param($Map, $Results) Merge-AhmDeepResult -Map $Map -Results $Results }
        $skip = New-Deep -Outcome Skipped
        $null = InModuleScope AVDHostManager -Parameters @{ Map = $map; Results = @($skip) } { param($Map, $Results) Merge-AhmDeepResult -Map $Map -Results $Results }
        $map['vm-001.corp.example'].Outcome | Should -Be 'Checked'
    }

    It 'saves and reads results per host pool, keeping only real results' {
        $results = @((New-Deep), (New-Deep -HostName 'vm-002.corp.example' -Outcome Skipped))
        InModuleScope AVDHostManager -Parameters @{ Pool = $script:Pool; Results = $results } { param($Pool, $Results) Save-AhmDeepCache -HostPool $Pool -Results $Results }
        $map = Read-AhmDeepCache -HostPool $script:Pool
        $map.Keys | Should -Be @('vm-001.corp.example')
        $map['vm-001.corp.example'].CheckedAt.Kind | Should -Be 'Utc'
        $map['vm-001.corp.example'].CheckedAt | Should -Be $script:Now.AddMinutes(-5)
        $map['vm-001.corp.example'].Data.disk.freeGB | Should -Be 60

        $other = New-TestPool; $other.Id = '/subscriptions/sub-1/resourceGroups/rg-pool/providers/Microsoft.DesktopVirtualization/hostPools/hp-other'
        (Read-AhmDeepCache -HostPool $other).Count | Should -Be 0
    }
}

Describe 'Invoke-AhmDeepCheck' {
    BeforeEach {
        $global:AhmCalls = [System.Collections.Generic.List[string]]::new()
        $global:AhmPower = 'running'
        $global:AhmAgent = 'Ready'
        $global:AhmRunStatus = 200
        Mock -ModuleName AVDHostManager Start-Sleep { }
        Mock -ModuleName AVDHostManager Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'operator@contoso.example' } } }
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $target = if ($Path) { $Path } else { $Uri }
            $global:AhmCalls.Add("$Method $target")
            if ($Method -eq 'GET' -and $target -like '*expand=instanceView*') {
                $view = @{
                    statuses   = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = "PowerState/$global:AhmPower" })
                    vmAgent    = @{ statuses = @(@{ displayStatus = $global:AhmAgent; message = 'agent says hi' }) }
                    extensions = @(@{ name = 'AADLoginForWindows'; statuses = @(@{ level = 'Info'; code = 'ProvisioningState/succeeded' }) })
                }
                return [pscustomobject]@{ StatusCode = 200; Content = (@{ location = 'eastus'; properties = @{ instanceView = $view } } | ConvertTo-Json -Depth 10); Headers = @{} }
            }
            if ($Method -eq 'POST' -and $target -like '*/runCommand?*') {
                if ($global:AhmRunStatus -eq 403) {
                    return [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"no"}}'; Headers = @{} }
                }
                $out = 'AHM-RESULT:' + ((New-DeepData) | ConvertTo-Json -Depth 6 -Compress)
                return [pscustomobject]@{ StatusCode = 200; Content = (@{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = $out }) } | ConvertTo-Json -Depth 10); Headers = @{} }
            }
            [pscustomobject]@{ StatusCode = 200; Content = ''; Headers = @{} }
        }
    }

    It 'runs the read-only script on a running VM' {
        $result = Invoke-AhmDeepCheck -Row (New-TestHost) -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Checked'
        $result.Data.disk.freeGB | Should -Be 60
        $result.VmAgent | Should -Be 'Ready'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*/runCommand?*' }).Count | Should -Be 1
        (Get-AhmAuditEntry -Last 1).action | Should -Be 'DeepCheck'
    }

    It 'skips a VM that is off without starting it' {
        $global:AhmPower = 'deallocated'
        $result = Invoke-AhmDeepCheck -Row (New-TestHost) -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Skipped'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
    }

    It 'does not try Run Command when the VM agent is not ready' {
        $global:AhmAgent = 'Not Ready'
        $result = Invoke-AhmDeepCheck -Row (New-TestHost) -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.VmAgent | Should -Be 'Not Ready'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
    }

    It 'reports missing permission separately from a failure' {
        $global:AhmRunStatus = 403
        (Invoke-AhmDeepCheck -Row (New-TestHost) -HostPool $script:Pool -Settings $script:Settings).Outcome | Should -Be 'NoPermission'
    }

    It 'scans several hosts, streams progress and caches the results' {
        $rows = 1..3 | ForEach-Object { New-TestHost @{ HostName = "vm-00$_.corp.example"; VmName = "vm-00$_" } }
        $progress = [hashtable]::Synchronized(@{})
        $results = @(Invoke-AhmDeepScan -Rows $rows -HostPool $script:Pool -Settings $script:Settings -ThrottleLimit 1 -Progress $progress)
        $results.Count | Should -Be 3
        $progress.Done | Should -Be 3
        $progress.Results.Count | Should -Be 3
        (Read-AhmDeepCache -HostPool $script:Pool).Keys | Should -Contain 'vm-003.corp.example'
    }
}

Describe 'Invoke-AhmArm throttling' {
    It 'waits and retries when Azure answers 429' {
        $global:AhmTries = 0
        Mock -ModuleName AVDHostManager Start-Sleep { }
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $global:AhmTries++
            if ($global:AhmTries -lt 3) { return [pscustomobject]@{ StatusCode = 429; Content = ''; Headers = @{ 'Retry-After' = '7' } } }
            [pscustomobject]@{ StatusCode = 200; Content = '{"ok":true}'; Headers = @{} }
        }
        $result = InModuleScope AVDHostManager { Invoke-AhmArm -Method GET -Path '/subscriptions/sub-1/x?api-version=1' }
        $result.ok | Should -BeTrue
        $global:AhmTries | Should -Be 3
        Should -Invoke -ModuleName AVDHostManager Start-Sleep -Times 2 -ParameterFilter { $Seconds -eq 7 }
    }
}

Describe 'Disk and Intune fixes' {
    BeforeEach {
        $global:AhmCalls = [System.Collections.Generic.List[string]]::new()
        $global:AhmScriptOutput = 'AHM-RESULT:{"ok":true,"message":"Freed 12 GB on C:.","steps":["Removed 40 temp file(s) older than 2 days."]}'
        Mock -ModuleName AVDHostManager Start-Sleep { }
        Mock -ModuleName AVDHostManager Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'operator@contoso.example' } } }
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { }
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $target = if ($Path) { $Path } else { $Uri }
            $global:AhmCalls.Add("$Method $target $Payload")
            if ($Method -eq 'GET' -and $target -like '*expand=instanceView*') {
                return [pscustomobject]@{ StatusCode = 200; Content = '{"location":"eastus","properties":{"instanceView":{"statuses":[{"code":"PowerState/running"}]}}}'; Headers = @{} }
            }
            if ($Method -eq 'POST' -and $target -like '*/runCommand?*') {
                return [pscustomobject]@{ StatusCode = 200; Content = (@{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = $global:AhmScriptOutput }) } | ConvertTo-Json -Depth 5); Headers = @{} }
            }
            [pscustomobject]@{ StatusCode = 200; Content = ''; Headers = @{} }
        }
    }

    It 'cleans the disk with the assigned user passed to the script, even with an active session' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Active' } }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId CleanDisk -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        $result.Message | Should -Be 'Freed 12 GB on C:.'
        $run = @($global:AhmCalls | Where-Object { $_ -like 'POST*/runCommand?*' })[0]
        $run | Should -Match 'Clear-DiskSpace|\$Recycle\.Bin'
        $run | Should -Match 'AssignedUser'
        $run | Should -Match 'alice@contoso\.example'
    }

    It 'starts an Intune sync' {
        $global:AhmScriptOutput = 'AHM-RESULT:{"ok":true,"message":"An Intune sync was started."}'
        (Invoke-AhmRemediation -Row (New-TestHost) -RemediationId SyncIntune -HostPool $script:Pool -Settings $script:Settings).Message | Should -Be 'An Intune sync was started.'
    }

    It 'installs pending Windows updates, noting when a restart is needed' {
        $global:AhmScriptOutput = 'AHM-RESULT:{"ok":true,"message":"3 update(s) installed. A restart is needed to finish.","installed":3,"rebootRequired":true}'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId InstallWindowsUpdates -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        $result.Message | Should -Be '3 update(s) installed. A restart is needed to finish.'
        $run = @($global:AhmCalls | Where-Object { $_ -like 'POST*/runCommand?*' })[0]
        $run | Should -Match 'CreateUpdateInstaller'
    }

    It 'fails if Windows Update reports some updates could not install' {
        $global:AhmScriptOutput = 'AHM-RESULT:{"ok":false,"message":"2 of 3 update(s) installed; failed: KB123"}'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId InstallWindowsUpdates -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.Message | Should -Match 'failed: KB123'
    }

    It 'adds readable text to Windows Update codes in the install result' {
        $global:AhmScriptOutput = 'AHM-RESULT:{"ok":false,"message":"Windows Update failed: Exception from HRESULT: 0x8024402C"}'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId InstallWindowsUpdates -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.Message | Should -Match '0x8024402C: The update server name could not be resolved'
    }
}

Describe 'Remote scripts' {
    It '<Name> parses without errors' -ForEach @(
        Get-ChildItem (Join-Path $PSScriptRoot '../../src/AVDHostManager/RemoteScripts') -Filter *.ps1 | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
    ) {
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
        # Run Command sends the script as text; keep it ASCII so Windows PowerShell 5.1 reads it the same.
        [IO.File]::ReadAllBytes($Path) | Where-Object { $_ -gt 127 } | Should -BeNullOrEmpty
    }

    It 'Get-DeepHealth runs under Windows PowerShell 5.1 and prints a result under 4 KB' -Skip:(-not $IsWindows) {
        $script = Join-Path $PSScriptRoot '../../src/AVDHostManager/RemoteScripts/Get-DeepHealth.ps1'
        $output = & "$env:windir\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $script 2>&1 | Out-String
        $line = @($output -split "`r?`n" | Where-Object { $_ -like 'AHM-RESULT:*' })[-1]
        $line | Should -Not -BeNullOrEmpty -Because $output
        $output.Length | Should -BeLessThan 4096
        $data = $line.Substring(11) | ConvertFrom-Json
        $data.ok | Should -BeTrue
        $data.disk.sizeGB | Should -BeGreaterThan 0
        $data.os.version | Should -Match '^10\.0\.\d+\.\d+$'
        $null -ne $data.agent | Should -BeTrue
        $null -ne $data.join | Should -BeTrue
        # This machine's own ProductName says "Windows 10 ..." despite running a build well past
        # 22000 (confirmed: Get-ItemProperty ...CurrentVersion), the exact real-world case the build
        # number + DisplayVersion correction exists for. If it ever reports "Windows 10" again, the
        # correction broke.
        [int]($data.os.version -split '\.')[2] | Should -BeGreaterOrEqual 22000
        $data.os.name | Should -Match '^Windows 11\b'
        $data.os.name | Should -Match '\d{2}H[12]$'
    }
}
