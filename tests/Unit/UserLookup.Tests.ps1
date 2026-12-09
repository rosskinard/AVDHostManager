BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_CACHE_PATH = Join-Path $TestDrive 'cache'
    $script:Settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }

    function New-LookupPool {
        param([string] $Name = 'hp-test', [string] $AssignmentType = 'Direct')
        [pscustomobject]@{
            Id = "/subscriptions/sub-1/resourceGroups/rg-pool/providers/Microsoft.DesktopVirtualization/hostPools/$Name"
            Name = $Name; ResourceGroup = 'rg-pool'; SubscriptionId = 'sub-1'; StartVMOnConnect = $true; IsPersonal = $true; AssignmentType = $AssignmentType
        }
    }

    function New-LookupRow {
        param($Pool, [string] $VmName = 'vm-001', [string] $User = 'alice@contoso.example', [hashtable] $Override = @{}, [string] $Power = 'running')
        $sh = New-TestHost (@{ HostName = "$VmName.corp.example"; VmName = $VmName; AssignedUser = $User; ResourceId = "/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/$VmName" } + $Override)
        $row = @(New-AhmHostRows -HostPool $Pool -SessionHosts @($sh) -Vms @(New-TestVm -Name $VmName -PowerState $Power) -Settings $script:Settings)[0]
        $row | Add-Member -NotePropertyName LookupPool -NotePropertyValue $Pool -Force
        $row | Add-Member -NotePropertyName LookupPoolName -NotePropertyValue $Pool.Name -Force
        $row
    }

    function New-Access {
        param($Pool, [string] $Status = 'Group', [string[]] $NoWorkspace = @())
        [pscustomobject]@{ HostPoolId = $Pool.Id; Status = $Status; AppGroups = @("$($Pool.Name)-DAG"); NoWorkspace = $NoWorkspace; Message = "access $Status" }
    }

    function Get-Diagnosis {
        param([string] $Upn = 'alice@contoso.example', [object[]] $Pools, [object[]] $Rows = @(), [hashtable] $Access = @{}, [hashtable] $FreeHosts = @{})
        @(InModuleScope AVDHostManager -Parameters @{ Upn = $Upn; Pools = $Pools; Rows = $Rows; Access = $Access; FreeHosts = $FreeHosts } {
                param($Upn, $Pools, $Rows, $Access, $FreeHosts)
                Get-AhmUserDiagnosis -Upn $Upn -Pools $Pools -Rows $Rows -Access $Access -FreeHosts $FreeHosts
            })
    }

    # Seams for Invoke-AhmUserLookup: a fake directory and host index.
    function Invoke-Lookup {
        param([string] $Query, [object[]] $Items, [object[]] $Users = @(), [string] $DirectoryStatus, $User, [object[]] $Pools)
        $directory = {
            param($Text)
            $found = @($Users | Where-Object { $_.Upn -eq $Text -or $_.DisplayName -like "$Text*" -or $_.Upn -like "$Text*" })
            $status = if ($DirectoryStatus) { $DirectoryStatus } elseif ($found) { 'Found' } else { 'NotFound' }
            [pscustomobject]@{ Status = $status; Users = if ($status -eq 'Found') { $found } else { @() }; Message = if ($status -eq 'Blocked') { 'blocked' } else { '' } }
        }.GetNewClosure()
        $index = { param($P) [pscustomobject]@{ Items = $Items; Errors = @() } }.GetNewClosure()
        $rows = {
            param($Pool, $SessionHosts, $Settings)
            @(New-AhmHostRows -HostPool $Pool -SessionHosts $SessionHosts -Vms @($SessionHosts | ForEach-Object { New-TestVm -Name $_.VmName }) -Settings $Settings)
        }
        $access = { param($Pool, $User) [pscustomobject]@{ HostPoolId = $Pool.Id; Status = if ($User) { 'Group' } else { 'Unknown' }; AppGroups = @('dag'); NoWorkspace = @(); Message = 'm' } }
        $params = @{ Query = $Query; HostPools = $Pools; Settings = $script:Settings; DirectorySearch = $directory; HostIndexProvider = $index; RowProvider = $rows; AccessProvider = $access }
        if ($User) { $params.User = $User }
        InModuleScope AVDHostManager -Parameters @{ P = $params } { param($P) Invoke-AhmUserLookup @P }
    }

    function New-Item2 {
        param($Pool, [string] $VmName, [string] $User)
        [pscustomobject]@{ HostPool = $Pool; SessionHost = (New-TestHost @{ HostName = "$VmName.corp.example"; VmName = $VmName; AssignedUser = $User; ResourceId = "/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/$VmName" }) }
    }

    function New-DirUser {
        param([string] $Name, [string] $Upn)
        [pscustomobject]@{ Id = "id-$Upn"; DisplayName = $Name; Upn = $Upn; Mail = $Upn; Department = 'IT'; JobTitle = ''; Enabled = $true; Display = $Name }
    }
}

AfterAll {
    Remove-Item Env:AHM_CACHE_PATH -ErrorAction SilentlyContinue
}

Describe 'Get-AhmUserDiagnosis' {
    BeforeAll {
        $script:P1 = New-LookupPool 'hp-prod'
        $script:P2 = New-LookupPool 'hp-test'
    }

    It 'calls out a user with no desktop in a direct-assignment pool' {
        $checks = Get-Diagnosis -Pools @($P1) -Access @{ $P1.Id = (New-Access $P1) }
        $checks[0].Severity | Should -Be 'Critical'
        $checks[0].Title | Should -Be 'No desktop assigned'
    }

    It 'expects automatic assignment to hand out a free host' {
        $auto = New-LookupPool 'hp-auto' 'Automatic'
        $checks = Get-Diagnosis -Pools @($auto) -Access @{ $auto.Id = (New-Access $auto) } -FreeHosts @{ $auto.Id = 3 }
        $checks[0].Severity | Should -Be 'Warning'
        $checks[0].Detail | Should -Match '3 free host'
        $none = Get-Diagnosis -Pools @($auto) -Access @{ $auto.Id = (New-Access $auto) } -FreeHosts @{ $auto.Id = 0 }
        $none[0].Title | Should -Be 'No desktop assigned, and no free host'
    }

    It 'does not count an automatic pool the user has no access to' {
        $auto = New-LookupPool 'hp-auto' 'Automatic'
        $checks = Get-Diagnosis -Pools @($auto) -Access @{ $auto.Id = (New-Access $auto 'None') } -FreeHosts @{ $auto.Id = 3 }
        $checks[0].Title | Should -Be 'No desktop assigned'
    }

    It 'reports a healthy desktop the user can see as OK only' {
        $row = New-LookupRow $P1
        $checks = Get-Diagnosis -Pools @($P1) -Rows @($row) -Access @{ $P1.Id = (New-Access $P1) }
        @($checks | Where-Object Severity -ne 'OK').Count | Should -Be 0
        $checks.Title | Should -Contain 'In the desktop application group'
        $checks.Title | Should -Contain 'Desktop looks healthy'
    }

    It 'flags a user who is not in the desktop application group' {
        $checks = Get-Diagnosis -Pools @($P1) -Rows @(New-LookupRow $P1) -Access @{ $P1.Id = (New-Access $P1 'None') }
        $checks[0].Severity | Should -Be 'Critical'
        $checks[0].Title | Should -Be 'Not in the desktop application group'
    }

    It 'flags an application group that is in no workspace' {
        $checks = Get-Diagnosis -Pools @($P1) -Rows @(New-LookupRow $P1) -Access @{ $P1.Id = (New-Access $P1 'Group' @('hp-prod-DAG')) }
        $checks.Title | Should -Contain 'Application group is not in a workspace'
    }

    It 'warns about desktops in more than one host pool' {
        $rows = @((New-LookupRow $P1 'vm-001'), (New-LookupRow $P2 'vm-900'))
        $checks = Get-Diagnosis -Pools @($P1, $P2) -Rows $rows -Access @{ $P1.Id = (New-Access $P1); $P2.Id = (New-Access $P2) }
        ($checks | Where-Object Title -eq 'Assigned in more than one host pool').Detail | Should -Match 'hp-prod and hp-test'
    }

    It 'notes several desktops in the same pool' {
        $rows = @((New-LookupRow $P1 'vm-001'), (New-LookupRow $P1 'vm-002'))
        $checks = Get-Diagnosis -Pools @($P1) -Rows $rows -Access @{ $P1.Id = (New-Access $P1) }
        ($checks | Where-Object Title -eq 'More than one desktop in this pool').Severity | Should -Be 'Info'
    }

    It 'lists the health findings of the desktop, worst first' {
        $drain = New-LookupRow $P1 -Override @{ AllowNewSession = $false }
        $checks = Get-Diagnosis -Pools @($P1) -Rows @($drain) -Access @{ $P1.Id = (New-Access $P1) }
        ($checks | Where-Object Target -eq 'vm-001').Title | Should -Contain 'Drain mode is on'
        $checks[-1].Severity | Should -Be 'OK'
    }

    It 'flags a VM nobody is assigned to' {
        $checks = Get-Diagnosis -Upn '' -Pools @($P1) -Rows @(New-LookupRow $P1 -User '')
        $checks.Title | Should -Contain 'No user assigned to this desktop'
    }

    It 'says when access could not be confirmed' {
        $checks = Get-Diagnosis -Pools @($P1) -Rows @(New-LookupRow $P1) -Access @{ $P1.Id = (New-Access $P1 'Unknown') }
        ($checks | Where-Object Title -eq 'Application group access not confirmed').Severity | Should -Be 'Info'
    }
}

Describe 'Invoke-AhmUserLookup' {
    BeforeAll {
        $script:P1 = New-LookupPool 'hp-prod'
        $script:P2 = New-LookupPool 'hp-test'
        $script:Items = @(
            (New-Item2 $P1 'vm-001' 'alice@contoso.example')
            (New-Item2 $P1 'vm-002' 'bob@contoso.example')
            (New-Item2 $P1 'vm-003' '')
            (New-Item2 $P2 'vm-900' 'alice@contoso.example')
        )
        $script:Users = @((New-DirUser 'Alice Archer' 'alice@contoso.example'), (New-DirUser 'Alicia Keys' 'alicia@contoso.example'), (New-DirUser 'Bob Baker' 'bob@contoso.example'))
    }

    It 'finds a VM by name and diagnoses its assigned user' {
        $result = Invoke-Lookup -Query 'vm-002' -Items $Items -Users $Users -Pools @($P1, $P2)
        $result.Kind | Should -Be 'Result'
        $result.Upn | Should -Be 'bob@contoso.example'
        $result.User.DisplayName | Should -Be 'Bob Baker'
        @($result.Rows).Count | Should -Be 1
    }

    It 'finds every desktop of a user across pools' {
        $result = Invoke-Lookup -Query 'alice@contoso.example' -Items $Items -Users $Users -Pools @($P1, $P2)
        @($result.Rows.VmName) | Should -Be @('vm-001', 'vm-900')
        $result.Checks.Title | Should -Contain 'Assigned in more than one host pool'
        $result.Verdict.Severity | Should -Be 'Warning'
    }

    It 'returns candidates when several people match a name' {
        $result = Invoke-Lookup -Query 'Ali' -Items $Items -Users $Users -Pools @($P1)
        $result.Kind | Should -Be 'Candidates'
        @($result.Candidates).Count | Should -Be 2
        $again = Invoke-Lookup -Query 'Ali' -Items $Items -Users $Users -Pools @($P1) -User $result.Candidates[1]
        $again.Kind | Should -Be 'Result'
        $again.Upn | Should -Be 'alicia@contoso.example'
        $again.Checks[0].Title | Should -Be 'No desktop assigned'
    }

    It 'still checks an email address that is not in the directory' {
        $result = Invoke-Lookup -Query 'ghost@contoso.example' -Items $Items -Users $Users -Pools @($P1)
        $result.Kind | Should -Be 'Result'
        $result.Upn | Should -Be 'ghost@contoso.example'
        $result.User | Should -BeNullOrEmpty
    }

    It 'falls back to assigned user names when the directory is blocked' {
        $result = Invoke-Lookup -Query 'bob' -Items $Items -Users $Users -DirectoryStatus 'Blocked' -Pools @($P1)
        $result.Upn | Should -Be 'bob@contoso.example'
        $result.DirectoryMessage | Should -Be 'blocked'
        ($result.Checks | Where-Object Title -eq 'Application group access not confirmed') | Should -Not -BeNullOrEmpty
    }

    It 'says nothing matches' {
        (Invoke-Lookup -Query 'zed' -Items $Items -Users $Users -Pools @($P1)).Kind | Should -Be 'NotFound'
    }

    It 'diagnoses an unassigned VM' {
        $result = Invoke-Lookup -Query 'vm-003' -Items $Items -Users $Users -Pools @($P1)
        $result.Upn | Should -BeNullOrEmpty
        $result.Verdict.Severity | Should -Be 'Critical'
        $result.Who | Should -Be 'vm-003'
    }

    It 'refuses to search without personal host pools' {
        { Invoke-Lookup -Query 'alice' -Items $Items -Pools @() } | Should -Throw '*No personal host pools*'
    }
}

Describe 'Find-AhmDirectoryUser' {
    BeforeEach {
        $global:AhmGraphCalls = [System.Collections.Generic.List[string]]::new()
        $global:AhmGraphStatus = @(200)
    }
    BeforeAll {
        Mock -ModuleName AVDHostManager Invoke-AzRestMethod {
            $global:AhmGraphCalls.Add([uri]::UnescapeDataString($Uri))
            $code = $global:AhmGraphStatus[[math]::Min($global:AhmGraphCalls.Count - 1, $global:AhmGraphStatus.Count - 1)]
            if ($code -ne 200) { return [pscustomobject]@{ StatusCode = $code; Content = '{"error":{"code":"x","message":"nope"}}'; Headers = @{} } }
            $body = @{ value = @(@{ id = 'u1'; displayName = "O'Brien, Pat"; userPrincipalName = 'pat@contoso.example'; mail = 'pat.obrien@contoso.example'; department = 'Finance'; accountEnabled = $true }) }
            [pscustomobject]@{ StatusCode = 200; Content = ($body | ConvertTo-Json -Depth 5); Headers = @{} }
        }
    }

    It 'matches an email address exactly on UPN or mail' {
        $result = InModuleScope AVDHostManager { Find-AhmDirectoryUser -Text 'pat.obrien@contoso.example' }
        $result.Status | Should -Be 'Found'
        $result.Users[0].Upn | Should -Be 'pat@contoso.example'
        $result.Users[0].Display | Should -Match 'Finance'
        $global:AhmGraphCalls[0] | Should -BeLike "*userPrincipalName eq 'pat.obrien@contoso.example' or mail eq 'pat.obrien@contoso.example'*"
        $global:AhmGraphCalls[0] | Should -BeLike 'https://graph.microsoft.com/v1.0/users*'
    }

    It 'escapes quotes and tries first name and surname in both orders' {
        $null = InModuleScope AVDHostManager { Find-AhmDirectoryUser -Text "O'Brien, Pat" }
        $global:AhmGraphCalls[0] | Should -BeLike "*startswith(displayName,'O''Brien, Pat')*"
        $global:AhmGraphCalls[0] | Should -BeLike "*startswith(givenName,'Pat') and startswith(surname,'O''Brien')*"
    }

    It 'falls back to the simple filter when the combined one is rejected' {
        $global:AhmGraphStatus = @(400, 200)
        $result = InModuleScope AVDHostManager { Find-AhmDirectoryUser -Text 'Pat Obrien' }
        $result.Status | Should -Be 'Found'
        $global:AhmGraphCalls.Count | Should -Be 2
        $global:AhmGraphCalls[1] | Should -Not -BeLike '*givenName*'
    }

    It 'reports a blocked directory without throwing' {
        $global:AhmGraphStatus = @(403)
        $result = InModuleScope AVDHostManager { Find-AhmDirectoryUser -Text 'Pat' }
        $result.Status | Should -Be 'Blocked'
        $result.Message | Should -Match 'email address or VM name'
    }

    It 'checks group membership 20 ids at a time' {
        $ids = 1..25 | ForEach-Object { "g$_" }
        $null = InModuleScope AVDHostManager -Parameters @{ Ids = $ids } { param($Ids) Get-AhmUserMemberOf -UserId 'u1' -ObjectId $Ids }
        @($global:AhmGraphCalls | Where-Object { $_ -like '*/users/u1/checkMemberObjects' }).Count | Should -Be 2
    }
}

Describe 'Get-AhmUserPoolAccess' {
    BeforeAll {
        $script:Pool = New-LookupPool 'hp-prod'
        $script:User = New-DirUser 'Alice' 'alice@contoso.example'
        $script:RoleId = '/subscriptions/sub-1/providers/Microsoft.Authorization/roleDefinitions/1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63'
    }
    BeforeEach {
        $global:AhmAssignments = @()
        $global:AhmMember = @()
        $global:AhmGroups = @([pscustomobject]@{ Id = '/x/applicationGroups/dag'; Name = 'hp-prod-DAG'; GroupType = 'Desktop'; Workspace = '/x/workspaces/ws' })
        Mock -ModuleName AVDHostManager Get-AhmDesktopAppGroup { $global:AhmGroups }
        Mock -ModuleName AVDHostManager Get-AhmRoleAssignmentAtScope { $global:AhmAssignments }
        Mock -ModuleName AVDHostManager Get-AhmUserMemberOf { $global:AhmMember }
    }

    It 'finds a direct assignment' {
        $global:AhmAssignments = @([pscustomobject]@{ PrincipalId = $User.Id; PrincipalType = 'User'; RoleDefinitionId = $RoleId })
        (InModuleScope AVDHostManager -Parameters @{ P = $Pool; U = $User } { param($P, $U) Get-AhmUserPoolAccess -HostPool $P -User $U }).Status | Should -Be 'Direct'
    }

    It 'finds an assignment through a group' {
        $global:AhmAssignments = @([pscustomobject]@{ PrincipalId = 'grp-1'; PrincipalType = 'Group'; RoleDefinitionId = $RoleId })
        $global:AhmMember = @('grp-1')
        (InModuleScope AVDHostManager -Parameters @{ P = $Pool; U = $User } { param($P, $U) Get-AhmUserPoolAccess -HostPool $P -User $U }).Status | Should -Be 'Group'
    }

    It 'ignores other roles and reports no access' {
        $global:AhmAssignments = @([pscustomobject]@{ PrincipalId = $User.Id; PrincipalType = 'User'; RoleDefinitionId = '/providers/Microsoft.Authorization/roleDefinitions/acdd72a7-3385-48ef-bd42-f606fba81ae7' })
        (InModuleScope AVDHostManager -Parameters @{ P = $Pool; U = $User } { param($P, $U) Get-AhmUserPoolAccess -HostPool $P -User $U }).Status | Should -Be 'None'
    }

    It 'reports a pool without a desktop application group, and groups in no workspace' {
        $global:AhmGroups = @()
        (InModuleScope AVDHostManager -Parameters @{ P = $Pool; U = $User } { param($P, $U) Get-AhmUserPoolAccess -HostPool $P -User $U }).Status | Should -Be 'NoAppGroup'
        $global:AhmGroups = @([pscustomobject]@{ Id = '/x/applicationGroups/dag'; Name = 'hp-prod-DAG'; GroupType = 'Desktop'; Workspace = '' })
        (InModuleScope AVDHostManager -Parameters @{ P = $Pool; U = $User } { param($P, $U) Get-AhmUserPoolAccess -HostPool $P -User $U }).NoWorkspace | Should -Be @('hp-prod-DAG')
    }

    It 'cannot check without a directory user' {
        (InModuleScope AVDHostManager -Parameters @{ P = $Pool } { param($P) Get-AhmUserPoolAccess -HostPool $P -User $null }).Status | Should -Be 'Unknown'
    }
}

Describe 'Demo user lookup' {
    BeforeAll {
        $script:Snapshot = New-AhmDemoSnapshot -Settings $script:Settings
        function Invoke-Demo { param([string] $Query, $User) InModuleScope AVDHostManager -Parameters @{ Q = $Query; S = $script:Snapshot; U = $User } { param($Q, $S, $U) Invoke-AhmDemoUserLookup -Query $Q -Snapshot $S -User $U } }
    }

    It 'shows a user who is not in the application group' {
        $result = Invoke-Demo 'user003@contoso.example'
        $result.Checks[0].Title | Should -Be 'Not in the desktop application group'
    }

    It 'shows a user with desktops in two pools' {
        $result = Invoke-Demo 'user002@contoso.example'
        @($result.Rows).Count | Should -Be 2
        $result.Checks.Title | Should -Contain 'Assigned in more than one host pool'
    }

    It 'shows a new user waiting for automatic assignment' {
        $result = Invoke-Demo 'Nora'
        $result.Upn | Should -Be 'newhire@contoso.example'
        $result.Checks[0].Title | Should -Be 'No desktop assigned yet'
    }

    It 'offers a choice when a first name matches several people' {
        $result = Invoke-Demo 'Anna'
        $result.Kind | Should -Be 'Candidates'
        $pick = Invoke-Demo '' $result.Candidates[0]
        $pick.Kind | Should -Be 'Result'
    }

    It 'finds the unassigned demo VM by name' {
        $unassigned = $Snapshot.Rows | Where-Object { -not $_.AssignedUser } | Select-Object -First 1
        $result = Invoke-Demo $unassigned.VmName
        $result.Checks.Title | Should -Contain 'No user assigned to this desktop'
    }
}
