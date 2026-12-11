BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_AUDIT_PATH = Join-Path $TestDrive 'audit'

    function New-Response {
        param([int] $Code = 200, $Body, [hashtable] $Headers = @{})
        [pscustomobject]@{ StatusCode = $Code; Content = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 10 -Compress } else { '' }; Headers = $Headers }
    }

    # Routes REST calls by method and path; records each call in $global:AhmCalls.
    function Set-ArmMock {
        param([string] $PowerState = 'running', [string] $ScriptOutput = 'AHM-RESULT:{"ok":true,"message":"Script worked."}')
        $global:AhmCalls = [System.Collections.Generic.List[string]]::new()
        $global:AhmPower = $PowerState
        $global:AhmScriptOutput = $ScriptOutput
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $target = if ($Path) { $Path } else { $Uri }
            $global:AhmCalls.Add("$Method $target")
            if ($Method -eq 'GET' -and $target -like '*expand=instanceView*' -and $target -notlike '*runCommands*') {
                return New-Response -Body @{ location = 'eastus'; properties = @{ instanceView = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = "PowerState/$global:AhmPower" }) } } }
            }
            if ($Method -eq 'POST' -and $target -like '*/runCommand?*') {
                return New-Response -Body @{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = $global:AhmScriptOutput }, @{ code = 'ComponentStatus/StdErr/succeeded'; message = '' }) }
            }
            if ($Method -eq 'GET' -and $target -like '*runCommands*expand=instanceView*') {
                return New-Response -Body @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $global:AhmScriptOutput; error = '' } } }
            }
            # A power action actually moves the mocked power state, so the "read the VM back after
            # acting" verification in Remediation.ps1 has something real to check against.
            if ($Method -eq 'POST' -and $target -match '/(start|restart|deallocate|powerOff)\?') {
                $global:AhmPower = switch ($Matches[1]) { 'start' { 'running' }; 'restart' { 'running' }; 'deallocate' { 'deallocated' }; 'powerOff' { 'stopped' } }
            }
            New-Response -Code 200
        }
    }

    $script:Pool = New-TestPool
    $script:Settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }
    Mock -ModuleName AVDHostManager Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'operator@contoso.example' } } }
    Mock -ModuleName AVDHostManager Start-Sleep { }
}

AfterAll { Remove-Item Env:AHM_AUDIT_PATH -ErrorAction SilentlyContinue }

Describe 'Invoke-AhmRemediation' {
    BeforeEach {
        Set-ArmMock
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { }
        Mock -ModuleName AVDHostManager Update-AzWvdSessionHost { }
        Mock -ModuleName AVDHostManager Remove-AzWvdUserSession { }
        Mock -ModuleName AVDHostManager Send-AzWvdUserSessionMessage { }
    }

    It 'turns off drain mode' {
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId EnableNewSessions -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        Should -Invoke -ModuleName AVDHostManager Update-AzWvdSessionHost -Times 1 -ParameterFilter { $AllowNewSession -eq $true -and $Name -eq 'vm-001.corp.example' -and $SubscriptionId -eq 'sub-1' }
    }

    It 'changes nothing in a dry run' {
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId EnableNewSessions -HostPool $script:Pool -Settings $script:Settings -DryRun
        $result.Outcome | Should -Be 'DryRun'
        $result.Steps[0] | Should -BeLike 'Would:*'
        Should -Invoke -ModuleName AVDHostManager Update-AzWvdSessionHost -Times 0
    }

    It 'refuses pooled host pools' {
        $pooled = New-TestPool; $pooled.IsPersonal = $false
        (Invoke-AhmRemediation -Row (New-TestHost) -RemediationId EnableNewSessions -HostPool $pooled -Settings $script:Settings).Outcome | Should -Be 'Skipped'
    }

    It 'skips a disruptive fix when the user has an active session and Force is off' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Active' } }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartVm -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Skipped'
        $result.Message | Should -Match 'active session'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*restart*' }).Count | Should -Be 0
        Should -Invoke -ModuleName AVDHostManager Send-AzWvdUserSessionMessage -Times 0
    }

    It 'with Force, messages the user, waits, then restarts' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Active' } }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartVm -HostPool $script:Pool -Settings $script:Settings -Force
        $result.Outcome | Should -Be 'Succeeded'
        Should -Invoke -ModuleName AVDHostManager Send-AzWvdUserSessionMessage -Times 1 -ParameterFilter { $UserSessionId -eq '1' -and $MessageBody -match '10 minutes' }
        Should -Invoke -ModuleName AVDHostManager Start-Sleep -ParameterFilter { $Seconds -eq 600 }
        @($global:AhmCalls | Where-Object { $_ -like 'POST*/restart?*' }).Count | Should -Be 1
    }

    It 'treats disconnected sessions as safe to act on' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Disconnected' } }
        (Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartVm -HostPool $script:Pool -Settings $script:Settings).Outcome | Should -Be 'Succeeded'
    }

    It 'deallocates a running VM with Stop VM' {
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId StopVm -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        $result.Message | Should -Be 'The VM is deallocated.'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*/deallocate?*' }).Count | Should -Be 1
    }

    It 'fails Stop VM when Azure reports the deallocate as done but the VM is still running' {
        # The deallocate call itself "succeeds" (HTTP 200, as always in this mock), but the power
        # state read back afterward never actually moves off 'running' - the real-world case this
        # after-action check exists to catch.
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $target = if ($Path) { $Path } else { $Uri }
            if ($Method -eq 'GET' -and $target -like '*expand=instanceView*') {
                return [pscustomobject]@{ StatusCode = 200; Content = (@{ location = 'eastus'; properties = @{ instanceView = @{ statuses = @(@{ code = 'PowerState/running' }) } } } | ConvertTo-Json -Depth 10 -Compress); Headers = @{} }
            }
            [pscustomobject]@{ StatusCode = 200; Content = ''; Headers = @{} }
        }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId StopVm -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.Message | Should -Match 'now shows running, not deallocated'
    }

    It 'skips Stop VM when the VM is already off' {
        Set-ArmMock -PowerState 'deallocated'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId StopVm -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Skipped'
        $result.Message | Should -Match 'already deallocated'
    }

    It 'Stop VM on a session respects the active-session safety rule, like Restart VM' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Active' } }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId StopVm -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Skipped'
        $result.Message | Should -Match 'active session'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*deallocate*' }).Count | Should -Be 0
    }

    It 'does not restart agent services under an active session without Force' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Active' } }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartAgentServices -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Skipped'
        $result.Message | Should -Match 'active session'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*runCommand*' }).Count | Should -Be 0
    }

    It 'starts a deallocated VM for a Run Command and deallocates it afterwards' {
        Set-ArmMock -PowerState 'deallocated'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartAgentServices -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        $result.Message | Should -Be 'Script worked.'
        $posts = @($global:AhmCalls | Where-Object { $_ -like 'POST*' })
        $posts[0] | Should -BeLike '*/start?*'
        $posts[1] | Should -BeLike '*/runCommand?*'
        $posts[2] | Should -BeLike '*/deallocate?*'
    }

    It 'still deallocates the VM when the script fails' {
        Set-ArmMock -PowerState 'deallocated' -ScriptOutput 'AHM-RESULT:{"ok":false,"message":"agent would not start"}'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartAgentServices -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.Message | Should -Be 'agent would not start'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*/deallocate?*' }).Count | Should -Be 1
    }

    It 'only lists the power steps in a dry run' {
        Set-ArmMock -PowerState 'deallocated'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RestartAgentServices -HostPool $script:Pool -Settings $script:Settings -DryRun
        $result.Outcome | Should -Be 'DryRun'
        @($global:AhmCalls | Where-Object { $_ -like 'POST*' }).Count | Should -Be 0
        ($result.Steps -join '|') | Should -Match 'Would: Start the VM.*Would: Restart the agent.*Would: Return the VM to deallocated'
    }

    It 'logs off only the sessions of users who are not assigned' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession {
            [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Disconnected' }
            [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/2'; UserPrincipalName = 'mallory@contoso.example'; SessionState = 'Disconnected' }
        }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId LogOffSession -FindingId ForeignSession -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        Should -Invoke -ModuleName AVDHostManager Remove-AzWvdUserSession -Times 1 -ParameterFilter { $Id -eq '2' -and -not $Force }
    }

    It 'keeps the assigned user''s newest session when clearing extra sessions' {
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession {
            [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/1'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Disconnected'; CreateTime = [datetime]::UtcNow.AddDays(-3) }
            [pscustomobject]@{ Name = 'hp-test/vm-001.corp.example/2'; UserPrincipalName = 'alice@contoso.example'; SessionState = 'Disconnected'; CreateTime = [datetime]::UtcNow.AddHours(-1) }
        }
        $null = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId RemoveSession -FindingId MultipleSessions -HostPool $script:Pool -Settings $script:Settings
        Should -Invoke -ModuleName AVDHostManager Remove-AzWvdUserSession -Times 1 -ParameterFilter { $Id -eq '1' -and $Force }
    }

    It 'rejects a user that is not a UPN' {
        (Invoke-AhmRemediation -Row (New-TestHost) -RemediationId AssignUser -AssignUser 'not a user' -HostPool $script:Pool -Settings $script:Settings).Outcome | Should -Be 'Skipped'
    }

    It 'replaces an existing assignment with -Force' {
        $null = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId AssignUser -AssignUser 'bob@contoso.example' -HostPool $script:Pool -Settings $script:Settings
        Should -Invoke -ModuleName AVDHostManager Update-AzWvdSessionHost -ParameterFilter { $AssignedUser -eq 'bob@contoso.example' -and $Force }
    }

    It 'names the saved user when re-registration fails after the host was removed' {
        Mock -ModuleName AVDHostManager Remove-AzWvdSessionHost { }
        Set-ArmMock -ScriptOutput 'AHM-RESULT:{"ok":false,"message":"msiexec returned 1603"}'
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId ReRegisterHost -RegistrationToken 'tok' -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.Message | Should -Match 'alice@contoso.example'
        $result.Message | Should -Match '1603'
    }

    It 'sends the registration token only as a protected parameter' {
        $global:AhmPayloads = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $target = if ($Path) { $Path } else { $Uri }
            if ($Payload) { $global:AhmPayloads.Add($Payload) }
            if ($target -like '*expand=instanceView*' -and $target -notlike '*runCommands*') { return New-Response -Body @{ location = 'eastus'; properties = @{ instanceView = @{ statuses = @(@{ code = 'PowerState/running' }) } } } }
            if ($target -like '*runCommands*expand=instanceView*') { return New-Response -Body @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; output = 'AHM-RESULT:{"ok":true,"message":"registered"}' } } } }
            New-Response
        }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId ReinstallAgent -RegistrationToken 'SECRET-TOKEN' -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        $body = $global:AhmPayloads | Where-Object { $_ -match 'SECRET-TOKEN' } | ConvertFrom-Json
        $body.properties.protectedParameters.name | Should -Be 'RegistrationToken'
        $body.properties.parameters.value | Should -Not -Contain 'SECRET-TOKEN'
        ($result.StepsText + $result.Message) | Should -Not -Match 'SECRET-TOKEN'
    }

    It 'restarts the VM after reinstalling the agent, so the new agent actually starts (a real run showed a reinstall reporting success without this, and the host just stayed on the old version)' {
        Set-ArmMock
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId ReinstallAgent -RegistrationToken 'tok' -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Succeeded'
        $global:AhmCalls | Where-Object { $_ -match '/restart\?' } | Should -Not -BeNullOrEmpty -Because 'Microsoft''s own reinstall steps restart the VM after installing the agent and boot loader'
        $result.StepsText | Should -Match 'Restart the VM'
    }

    It 'fails the reinstall, rather than reporting success, if the VM does not come back up after the restart' {
        Set-ArmMock
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $target = if ($Path) { $Path } else { $Uri }
            $global:AhmCalls.Add("$Method $target")
            if ($Method -eq 'GET' -and $target -like '*expand=instanceView*' -and $target -notlike '*runCommands*') {
                return New-Response -Body @{ location = 'eastus'; properties = @{ instanceView = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = 'PowerState/stopped' }) } } }
            }
            if ($Method -eq 'POST' -and $target -like '*/runCommand?*') { return New-Response -Body @{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = $global:AhmScriptOutput }) } }
            if ($Method -eq 'GET' -and $target -like '*runCommands*expand=instanceView*') { return New-Response -Body @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $global:AhmScriptOutput } } } }
            New-Response -Code 200
        }
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId ReinstallAgent -RegistrationToken 'tok' -HostPool $script:Pool -Settings $script:Settings
        $result.Outcome | Should -Be 'Failed'
        $result.Message | Should -Match 'stopped'
    }

    It 'does not restart the VM in a dry run of the agent reinstall' {
        Set-ArmMock
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId ReinstallAgent -RegistrationToken 'tok' -HostPool $script:Pool -Settings $script:Settings -DryRun
        $result.Outcome | Should -Be 'DryRun'
        $global:AhmCalls | Where-Object { $_ -match '/restart\?' } | Should -BeNullOrEmpty
        $result.StepsText | Should -Match 'Would: Restart the VM'
    }

    It 'writes an audit entry without secrets' {
        $credential = [pscredential]::new('CORP\fixer', (ConvertTo-SecureString 'P@ss' -AsPlainText -Force))
        $null = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId EnableNewSessions -HostPool $script:Pool -Settings $script:Settings -Credential $credential
        $entry = Get-AhmAuditEntry -Last 1
        $entry.action | Should -Be 'EnableNewSessions'
        $entry.operator | Should -Be 'operator@contoso.example'
        $entry.parameters.Credential | Should -Be 'credential for CORP\fixer'
        (Get-Content (Get-ChildItem $env:AHM_AUDIT_PATH -Filter *.jsonl).FullName -Raw) | Should -Not -Match 'P@ss'
    }

    It 'records when the remediation started, not just when the audit entry was written' {
        $result = Invoke-AhmRemediation -Row (New-TestHost) -RemediationId EnableNewSessions -HostPool $script:Pool -Settings $script:Settings
        $entry = Get-AhmAuditEntry -Last 1
        [datetime]$entry.startedAt | Should -BeLessOrEqual ([datetime]$entry.time)
        $result.StartedAt | Should -BeOfType [datetime]
        $result.StartedAt | Should -BeLessOrEqual $result.Time
    }
}

Describe 'Invoke-AhmRemediationBatch' {
    It 'fetches one registration token for the whole batch' {
        Set-ArmMock
        Mock -ModuleName AVDHostManager Get-AzWvdUserSession { }
        Mock -ModuleName AVDHostManager Get-AzWvdHostPoolRegistrationToken { }
        Mock -ModuleName AVDHostManager New-AzWvdRegistrationInfo { [pscustomobject]@{ Token = 'fresh-token' } }
        $items = 1..3 | ForEach-Object { [pscustomobject]@{ Row = (New-TestHost @{ VmName = "vm-00$_"; HostName = "vm-00$_.corp.example" }); FindingId = 'AgentUpgradeFailed'; SessionIds = @() } }
        $progress = [hashtable]::Synchronized(@{})
        $results = @(Invoke-AhmRemediationBatch -Items $items -RemediationId ReinstallAgent -HostPool $script:Pool -Settings $script:Settings -ThrottleLimit 1 -Progress $progress)
        $results.Count | Should -Be 3
        $results.Outcome | Should -Be @('Succeeded', 'Succeeded', 'Succeeded')
        $progress.Done | Should -Be 3
        Should -Invoke -ModuleName AVDHostManager New-AzWvdRegistrationInfo -Times 1 -Exactly
    }

    It 'reuses the pool''s token when it has more than an hour left' {
        Mock -ModuleName AVDHostManager Get-AzWvdHostPoolRegistrationToken { [pscustomobject]@{ Token = 'old-token'; ExpirationTime = [datetime]::UtcNow.AddHours(3) } }
        Mock -ModuleName AVDHostManager New-AzWvdRegistrationInfo { }
        InModuleScope AVDHostManager -Parameters @{ Pool = $script:Pool } {
            param($Pool)
            Get-AhmRegistrationToken -HostPool $Pool | Should -Be 'old-token'
        }
        Should -Invoke -ModuleName AVDHostManager New-AzWvdRegistrationInfo -Times 0
    }
}

Describe 'Permissions' {
    It 'matches wildcards and honours NotActions' {
        InModuleScope AVDHostManager {
            $permissions = @([pscustomobject]@{ Actions = @('Microsoft.Compute/*'); NotActions = @('Microsoft.Compute/virtualMachines/redeploy/action') })
            Test-AhmPermission -Permissions $permissions -Action 'Microsoft.Compute/virtualMachines/restart/action' | Should -BeTrue
            Test-AhmPermission -Permissions $permissions -Action 'Microsoft.Compute/virtualMachines/redeploy/action' | Should -BeFalse
            Test-AhmPermission -Permissions $permissions -Action 'Microsoft.DesktopVirtualization/hostpools/write' | Should -BeFalse
        }
    }

    It 'greys out fixes the operator lacks permission for, naming the action' {
        $row = (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost @{ AllowNewSession = $false; Status = 'UpgradeFailed' }) -Vms @(New-TestVm) -Settings $script:Settings)[0]
        $access = [pscustomobject]@{
            Pool     = @([pscustomobject]@{ Actions = @('Microsoft.DesktopVirtualization/hostpools/sessionhosts/write'); NotActions = @() })
            VmGroups = @{ '/subscriptions/sub-1/resourcegroups/rg-vms' = @([pscustomobject]@{ Actions = @('*/read'); NotActions = @() }) }
        }
        Set-AhmRowAccess -Rows @($row) -Access $access -HostPool $script:Pool
        $remediations = $row.Findings.Remediations
        ($remediations | Where-Object Id -eq 'EnableNewSessions').Allowed | Should -BeTrue
        $reinstall = $remediations | Where-Object Id -eq 'ReinstallAgent'
        $reinstall.Allowed | Should -BeFalse
        $reinstall.Reason | Should -Match 'runCommand/action'
    }

    It 'makes every fix read-only on a pooled host pool' {
        $pooled = New-TestPool; $pooled.IsPersonal = $false
        $row = (New-AhmHostRows -HostPool $pooled -SessionHosts @(New-TestHost @{ AllowNewSession = $false }) -Vms @(New-TestVm) -Settings $script:Settings)[0]
        Set-AhmRowAccess -Rows @($row) -HostPool $pooled -AccessUnknown
        $row.Findings.Remediations.Allowed | Should -Not -Contain $true
    }

    It 'greys out Start/Stop/Restart VM the operator lacks permission for, without granting back what the power state ruled out' {
        $row = (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost) -Vms @(New-TestVm) -Settings $script:Settings)[0]
        $access = [pscustomobject]@{
            Pool     = @()
            VmGroups = @{ '/subscriptions/sub-1/resourcegroups/rg-vms' = @([pscustomobject]@{ Actions = @('Microsoft.Compute/virtualMachines/restart/action', 'Microsoft.Compute/virtualMachines/read'); NotActions = @() }) }
        }
        Set-AhmRowAccess -Rows @($row) -Access $access -HostPool $script:Pool
        ($row.PowerActions | Where-Object Id -eq 'RestartVm').Allowed | Should -BeTrue
        $stop = $row.PowerActions | Where-Object Id -eq 'StopVm'
        $stop.Allowed | Should -BeFalse
        $stop.Reason | Should -Match 'deallocate/action'
        # The VM is running, so Start VM was already disallowed by power state; permission cannot grant it back.
        ($row.PowerActions | Where-Object Id -eq 'StartVm').Allowed | Should -BeFalse
    }
}

Describe 'Fix plans and waves' {
    BeforeAll {
        $script:PlanRows = @(
            (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost @{ VmName = 'vm-a'; HostName = 'vm-a'; AllowNewSession = $false }) -Vms @(New-TestVm) -Settings $script:Settings)[0]
            (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost @{ VmName = 'vm-b'; HostName = 'vm-b'; Status = 'UpgradeFailed' }) -Vms @(New-TestVm) -Settings $script:Settings)[0]
            (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost @{ VmName = 'vm-c'; HostName = 'vm-c' }) -Vms @(New-TestVm) -Settings $script:Settings)[0]
        )
    }

    It 'picks the first fix of each host''s worst issue for a recommended run' {
        $plan = New-AhmFixPlan -Rows $script:PlanRows -Recommended
        ($plan.Groups | ForEach-Object RemediationId) | Should -Be @('EnableNewSessions', 'ReinstallAgent')
        $plan.Skipped.VmName | Should -Be @('vm-c')
    }

    It 'skips fixes the operator may not run' {
        $copy = (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost @{ Status = 'UpgradeFailed' }) -Vms @(New-TestVm) -Settings $script:Settings)[0]
        ($copy.Findings.Remediations | Where-Object Id -eq 'ReinstallAgent').Allowed = $false
        $plan = New-AhmFixPlan -Rows @($copy) -Recommended
        $plan.Groups[0].RemediationId | Should -Be 'ReRegisterHost'
    }

    It 'splits <count> hosts into waves <expected>' -ForEach @(
        @{ count = 300; expected = @(30, 270) }
        @{ count = 5; expected = @(1, 4) }
        @{ count = 2; expected = @(2) }
        @{ count = 1; expected = @(1) }
    ) {
        Get-AhmWavePlan -Count $count -FirstWavePercent 10 | Should -Be $expected
    }

    It 'falls back to the row''s Power actions for a remediation no finding offers, like the detail pane''s Restart VM button' {
        $healthy = $script:PlanRows | Where-Object VmName -eq 'vm-c'
        $healthy.Findings.Count | Should -Be 0   # nothing offers RestartVm through a finding
        $plan = New-AhmFixPlan -Rows @($healthy) -RemediationId RestartVm
        $plan.Groups.RemediationId | Should -Be 'RestartVm'
        $plan.Groups[0].Items[0].FindingId | Should -BeNullOrEmpty
        $plan.Skipped | Should -BeNullOrEmpty
    }

    It 'skips a row for a Power action the current power state disallows' {
        $healthy = $script:PlanRows | Where-Object VmName -eq 'vm-c'
        $plan = New-AhmFixPlan -Rows @($healthy) -RemediationId StartVm   # vm-c is running; Start is not offered
        $plan.Groups | Should -BeNullOrEmpty
        $plan.Skipped.VmName | Should -Be 'vm-c'
    }

    It 'only puts agent changes in waves' {
        $rows = 1..12 | ForEach-Object { (New-AhmHostRows -HostPool $script:Pool -SessionHosts @(New-TestHost @{ VmName = "vm-$_"; HostName = "vm-$_"; Status = 'UpgradeFailed'; AllowNewSession = $false }) -Vms @(New-TestVm) -Settings $script:Settings)[0] }
        $agent = @(Split-AhmPlanIntoBatches -Plan (New-AhmFixPlan -Rows $rows -RemediationId ReinstallAgent) -Settings $script:Settings)
        $agent.Count | Should -Be 2
        $agent[0].Items.Count | Should -Be 2
        $agent[1].Items.Count | Should -Be 10
        $drain = @(Split-AhmPlanIntoBatches -Plan (New-AhmFixPlan -Rows $rows -RemediationId EnableNewSessions) -Settings $script:Settings)
        $drain.Count | Should -Be 1
    }
}

Describe 'Azure plumbing' {
    It 'follows an Azure-AsyncOperation until it succeeds, then reads the result' {
        $global:AhmPolls = 0
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            if ($Method -eq 'POST') { return New-Response -Code 202 -Headers @{ 'Azure-AsyncOperation' = 'https://op/status'; 'Location' = 'https://op/result' } }
            if ($Uri -eq 'https://op/status') { $global:AhmPolls++; $status = if ($global:AhmPolls -lt 2) { 'InProgress' } else { 'Succeeded' }; return New-Response -Body @{ status = $status } }
            if ($Uri -eq 'https://op/result') { return New-Response -Body @{ value = @(@{ code = 'ComponentStatus/StdOut/succeeded'; message = 'AHM-RESULT:{"ok":true,"message":"done"}' }) } }
        }
        InModuleScope AVDHostManager {
            Mock Get-AhmRemoteScript { 'Write-Output hi' }
            $result = Invoke-AhmRunCommand -VmResourceId '/subscriptions/s/resourceGroups/r/providers/Microsoft.Compute/virtualMachines/v' -ScriptName 'X'
            $result.Succeeded | Should -BeTrue
            $result.Message | Should -Be 'done'
        }
        $global:AhmPolls | Should -Be 2
    }

    It 'reports the Azure error message' {
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod { New-Response -Code 409 -Body @{ error = @{ code = 'Conflict'; message = 'Another operation is in progress.' } } }
        InModuleScope AVDHostManager {
            { Invoke-AhmVmAction -VmResourceId '/subscriptions/s/resourceGroups/r/providers/Microsoft.Compute/virtualMachines/v' -Action restart } | Should -Throw '*Another operation is in progress*'
        }
    }

    It 'reads a script result line and reports a missing one' {
        InModuleScope AVDHostManager {
            (ConvertFrom-AhmScriptOutput -StdOut "noise`nAHM-RESULT:{`"ok`":true,`"message`":`"fine`"}").Succeeded | Should -BeTrue
            $missing = ConvertFrom-AhmScriptOutput -StdOut 'nothing' -StdErr 'boom'
            $missing.Succeeded | Should -BeFalse
            $missing.Message | Should -Match 'boom'
        }
    }
}

Describe 'Credentials' {
    It 'needs a prompted credential for the Prompt provider' {
        { Get-AhmCredential -Purpose DomainJoinRepair -Settings $script:Settings } | Should -Throw '*domain account*'
    }

    It 'reads user and password from Key Vault' {
        $settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }
        $settings.Credentials.DomainJoinRepair.Provider = 'KeyVault'
        $settings.Credentials.DomainJoinRepair.VaultName = 'kv-test'
        $settings.Credentials.DomainJoinRepair.UserName = 'CORP\fixer'
        $settings.Credentials.DomainJoinRepair.PasswordSecretName = 'fixer-password'
        Mock -ModuleName AVDHostManager Get-AzKeyVaultSecret { [pscustomobject]@{ SecretValue = (ConvertTo-SecureString 'pw' -AsPlainText -Force) } }
        $credential = Get-AhmCredential -Purpose DomainJoinRepair -Settings $settings
        $credential.UserName | Should -Be 'CORP\fixer'
        $credential.GetNetworkCredential().Password | Should -Be 'pw'
    }

    It 'refuses a provider that is not built yet' {
        $settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }
        $settings.Credentials.DomainJoinRepair.Provider = 'BeyondTrust'
        { Get-AhmCredential -Purpose DomainJoinRepair -Settings $settings } | Should -Throw '*not supported yet*'
    }
}

Describe 'Remote scripts' {
    It '<_> parses without errors' -ForEach @('Restart-AgentServices', 'Reinstall-Agent', 'Reinstall-SxS', 'Repair-DomainJoin') {
        $path = Join-Path $PSScriptRoot "../../src/AVDHostManager/RemoteScripts/$_.ps1"
        $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $path), [ref]$null, [ref]$errors)
        $errors | Should -BeNullOrEmpty
    }

    It '<_> parses in Windows PowerShell 5.1, which Run Command uses' -ForEach @('Restart-AgentServices', 'Reinstall-Agent', 'Reinstall-SxS', 'Repair-DomainJoin') -Skip:(-not (Get-Command powershell.exe -ErrorAction SilentlyContinue)) {
        $path = (Resolve-Path (Join-Path $PSScriptRoot "../../src/AVDHostManager/RemoteScripts/$_.ps1")).Path
        $output = & powershell.exe -NoProfile -NonInteractive -Command "`$e = `$null; `$null = [System.Management.Automation.Language.Parser]::ParseFile('$path', [ref]`$null, [ref]`$e); if (`$e) { `$e | ForEach-Object { `$_.Message } } else { 'OK' }"
        $output | Should -Be 'OK'
    }

    It 'Repair-DomainJoin reports a result line when run for detection' -Skip:(-not $IsWindows) {
        $path = Join-Path $PSScriptRoot '../../src/AVDHostManager/RemoteScripts/Repair-DomainJoin.ps1'
        $output = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Resolve-Path $path) -Mode Detect
        $line = $output | Where-Object { $_ -like 'AHM-RESULT:*' }
        $line | Should -Not -BeNullOrEmpty
        ($line -replace '^AHM-RESULT:', '' | ConvertFrom-Json).joinType | Should -BeIn @('None', 'ActiveDirectory', 'Hybrid', 'EntraID')
    }
}
