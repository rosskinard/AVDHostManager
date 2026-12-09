# User lookup (DESIGN.md §8): one search box for a full name, an email address / UPN or a VM name.
# The result walks the usual "resource not available" causes for that user across every personal host
# pool: no desktop assigned, assigned in more than one pool, not in the desktop application group (or the
# group is in no workspace), and every health finding on the user's desktop(s).
# Reads only. Connection errors come from the host pool's Log Analytics workspace when it has one.

$script:AhmDesktopUserRoleId = '1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63'   # Desktop Virtualization User
$script:AhmLookupSeverityRank = @{ Critical = 0; Warning = 1; Info = 2; OK = 3 }

# --- Microsoft Graph (Entra ID) --------------------------------------------------------------------

function Invoke-AhmGraph {
    <#
    .SYNOPSIS
    Calls Microsoft Graph v1.0 with the Az sign-in. Errors carry the HTTP status in Exception.Data.StatusCode.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('GET', 'POST')] [string] $Method = 'GET',
        [Parameter(Mandatory)] [string] $Path,
        $Body
    )
    $params = @{ Method = $Method; Uri = "https://graph.microsoft.com/v1.0$Path"; ErrorAction = 'Stop' }
    if ($null -ne $Body) { $params.Payload = $Body | ConvertTo-Json -Depth 10 -Compress }
    $response = Invoke-AzRestMethod @params
    $code = [int]$response.StatusCode
    if ($code -ge 400) {
        $exception = [System.Exception]::new((Get-AhmArmErrorMessage $response))
        $exception.Data['StatusCode'] = $code
        throw $exception
    }
    ConvertFrom-AhmArmContent $response
}

function ConvertTo-AhmODataLiteral {
    param([string] $Value)
    $Value.Replace("'", "''")
}

function ConvertTo-AhmDirectoryUser {
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] $Raw)
    process {
        $upn = [string]$Raw.userPrincipalName
        $department = [string]$Raw.department
        $mail = [string]$Raw.mail
        $parts = @($upn)
        if ($mail -and $mail -ne $upn) { $parts += $mail }
        if ($department) { $parts += $department }
        [pscustomobject]@{
            Id          = [string]$Raw.id
            DisplayName = [string]$Raw.displayName
            Upn         = $upn
            Mail        = $mail
            Department  = $department
            JobTitle    = [string]$Raw.jobTitle
            Enabled     = $Raw.accountEnabled -ne $false
            Display     = "$($Raw.displayName)   ·   $($parts -join '   ·   ')"
        }
    }
}

function Find-AhmDirectoryUser {
    <#
    .SYNOPSIS
    Searches Entra ID for people by email / UPN (exact) or by name (starts with). Never throws:
    returns Status Found, NotFound, Blocked (no permission to read the directory) or Error.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Text)
    $text = $Text.Trim()
    $select = 'id,displayName,userPrincipalName,mail,department,jobTitle,accountEnabled'
    $t = ConvertTo-AhmODataLiteral $text
    $filters = [System.Collections.Generic.List[string]]::new()
    if ($text -like '*@*') {
        $filters.Add("userPrincipalName eq '$t' or mail eq '$t'")
    }
    else {
        $basic = "startswith(displayName,'$t') or startswith(userPrincipalName,'$t') or startswith(mail,'$t')"
        # "Anna Smith" or "Smith, Anna": also match first name + surname in either order.
        $words = @(($text -replace ',', ' ') -split '\s+' | Where-Object { $_ })
        if ($words.Count -eq 2) {
            $a = ConvertTo-AhmODataLiteral $words[0]
            $b = ConvertTo-AhmODataLiteral $words[1]
            $filters.Add("$basic or (startswith(givenName,'$a') and startswith(surname,'$b')) or (startswith(givenName,'$b') and startswith(surname,'$a'))")
        }
        $filters.Add($basic)
    }
    for ($i = 0; $i -lt $filters.Count; $i++) {
        try {
            $query = "/users?`$filter=$([uri]::EscapeDataString($filters[$i]))&`$select=$select&`$top=25"
            $response = Invoke-AhmGraph -Path $query
            $users = @($response.value | Where-Object { $_ } | ConvertTo-AhmDirectoryUser | Sort-Object DisplayName)
            return [pscustomobject]@{ Status = if ($users) { 'Found' } else { 'NotFound' }; Users = $users; Message = '' }
        }
        catch {
            $code = $_.Exception.Data['StatusCode']
            if ($code -in 401, 403) {
                return [pscustomobject]@{ Status = 'Blocked'; Users = @(); Message = 'Your account is not allowed to read users in Entra ID, so names cannot be searched. Search by email address or VM name instead.' }
            }
            # A tenant that rejects the combined name filter still gets the simple one.
            if ($code -eq 400 -and $i -lt $filters.Count - 1) { continue }
            return [pscustomobject]@{ Status = 'Error'; Users = @(); Message = "The directory search failed: $($_.Exception.Message)" }
        }
    }
}

function Get-AhmUserMemberOf {
    <#
    .SYNOPSIS
    Which of the given group ids the user belongs to, including through nested groups.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $UserId,
        [string[]] $ObjectId = @()
    )
    $ids = @($ObjectId | Where-Object { $_ } | Sort-Object -Unique)
    $found = [System.Collections.Generic.List[string]]::new()
    # checkMemberObjects takes at most 20 ids per call.
    for ($i = 0; $i -lt $ids.Count; $i += 20) {
        $chunk = @($ids[$i..([math]::Min($i + 19, $ids.Count - 1))])
        $response = Invoke-AhmGraph -Method POST -Path "/users/$UserId/checkMemberObjects" -Body @{ ids = $chunk }
        foreach ($id in @($response.value)) { if ($id) { $found.Add([string]$id) } }
    }
    $found.ToArray()
}

# --- Application groups and access ----------------------------------------------------------------

function Get-AhmDesktopAppGroup {
    <#
    .SYNOPSIS
    The application groups that point at a host pool, with the workspace each is registered in.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool)
    $poolId = ([string]$HostPool.Id).ToLowerInvariant().Replace("'", "''")
    $query = @"
resources
| where type =~ 'microsoft.desktopvirtualization/applicationgroups'
| where tolower(tostring(properties.hostPoolArmPath)) == '$poolId'
| project id, name, groupType = tostring(properties.applicationGroupType), workspace = tostring(properties.workspaceArmPath)
"@
    foreach ($row in @(Invoke-AhmResourceGraph -Query $query)) {
        [pscustomobject]@{
            Id        = [string]$row.id
            Name      = [string]$row.name
            GroupType = [string]$row.groupType
            Workspace = [string]$row.workspace
        }
    }
}

function Get-AhmRoleAssignmentAtScope {
    <#
    .SYNOPSIS
    Role assignments that apply at a scope, including ones inherited from above it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Scope)
    $response = Invoke-AhmArm -Method GET -Path "$($Scope.TrimEnd('/'))/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()"
    foreach ($item in @($response.value)) {
        if (-not $item) { continue }
        [pscustomobject]@{
            PrincipalId      = [string]$item.properties.principalId
            PrincipalType    = [string]$item.properties.principalType
            RoleDefinitionId = [string]$item.properties.roleDefinitionId
        }
    }
}

function Get-AhmUserPoolAccess {
    <#
    .SYNOPSIS
    Whether a user is assigned (directly or through a group) to a host pool's desktop application group.
    Status: Direct, Group, None, NoAppGroup or Unknown.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        $User
    )
    $result = [pscustomobject]@{ HostPoolId = $HostPool.Id; Status = 'Unknown'; AppGroups = @(); NoWorkspace = @(); Message = '' }
    try { $groups = @(Get-AhmDesktopAppGroup -HostPool $HostPool | Where-Object GroupType -eq 'Desktop') }
    catch { $result.Message = "The application groups could not be read: $($_.Exception.Message)"; return $result }
    if (-not $groups) {
        $result.Status = 'NoAppGroup'
        $result.Message = "$($HostPool.Name) has no desktop application group, so nobody sees a desktop from it."
        return $result
    }
    $result.AppGroups = @($groups.Name)
    $result.NoWorkspace = @($groups | Where-Object { -not $_.Workspace } | ForEach-Object Name)
    if (-not $User -or -not $User.Id) {
        $result.Message = 'The user could not be found in Entra ID, so application group access was not checked.'
        return $result
    }

    $principals = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($group in $groups) {
            foreach ($assignment in @(Get-AhmRoleAssignmentAtScope -Scope $group.Id)) {
                if ($assignment.RoleDefinitionId -like "*/$script:AhmDesktopUserRoleId") { $principals.Add($assignment) }
            }
        }
    }
    catch { $result.Message = "The application group assignments could not be read: $($_.Exception.Message)"; return $result }

    if ($principals | Where-Object PrincipalId -eq $User.Id) {
        $result.Status = 'Direct'
        $result.Message = "Assigned directly to $($result.AppGroups -join ', ')."
        return $result
    }
    $groupIds = @($principals | Where-Object PrincipalType -eq 'Group' | ForEach-Object PrincipalId)
    if ($groupIds) {
        try { $member = @(Get-AhmUserMemberOf -UserId $User.Id -ObjectId $groupIds) }
        catch {
            $result.Message = "Not assigned directly, and group membership could not be read: $($_.Exception.Message)"
            return $result
        }
        if ($member) {
            $result.Status = 'Group'
            $result.Message = "Assigned to $($result.AppGroups -join ', ') through a group."
            return $result
        }
    }
    $result.Status = 'None'
    $result.Message = "Not assigned to $($result.AppGroups -join ', '), directly or through any of its $($groupIds.Count) group(s)."
    $result
}

# --- Session hosts across pools ---------------------------------------------------------------------

function Get-AhmUserLookupHostIndex {
    <#
    .SYNOPSIS
    Every session host in the given personal host pools: @{ Items = @({ HostPool; SessionHost }); Errors }.
    #>
    [CmdletBinding()]
    param([object[]] $HostPools = @())
    $items = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($pool in $HostPools) {
        try {
            $hosts = @(Get-AzWvdSessionHost -HostPoolName $pool.Name -ResourceGroupName $pool.ResourceGroup -SubscriptionId $pool.SubscriptionId -ErrorAction Stop | ConvertTo-AhmSessionHost)
            foreach ($sh in $hosts) { $items.Add([pscustomobject]@{ HostPool = $pool; SessionHost = $sh }) }
        }
        catch { $errors.Add("Session hosts in $($pool.Name) could not be read: $($_.Exception.Message)") }
    }
    [pscustomobject]@{ Items = $items.ToArray(); Errors = $errors.ToArray() }
}

function New-AhmLookupRows {
    <#
    .SYNOPSIS
    Health rows for a few session hosts of one pool: their sessions, VM state and cached deep results.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [object[]] $SessionHosts = @(),
        [hashtable] $Settings = (Get-AhmSettings)
    )
    $common = @{ HostPoolName = $HostPool.Name; ResourceGroupName = $HostPool.ResourceGroup; SubscriptionId = $HostPool.SubscriptionId; ErrorAction = 'Stop' }
    $sessions = foreach ($sh in $SessionHosts) {
        try { Get-AzWvdUserSession @common -SessionHostName $sh.HostName | ConvertTo-AhmUserSession } catch { }
    }
    $vmData = $true
    $vms = @()
    try { $vms = @(Get-AhmVmState -VmResourceId @($SessionHosts.ResourceId)) } catch { $vmData = $false }
    $rows = @(New-AhmHostRows -HostPool $HostPool -SessionHosts $SessionHosts -Sessions @($sessions) -Vms $vms -Settings $Settings -VmDataUnavailable:(-not $vmData))
    try {
        $deep = Read-AhmDeepCache -HostPool $HostPool
        if ($deep.Count) { Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $Settings }
    }
    catch { }
    $rows
}

# --- Diagnosis ---------------------------------------------------------------------------------------

function New-AhmLookupCheck {
    param(
        [Parameter(Mandatory)] [ValidateSet('Critical', 'Warning', 'Info', 'OK')] [string] $Severity,
        [Parameter(Mandatory)] [string] $Title,
        [string] $Detail = '',
        [string] $Target = ''
    )
    [pscustomobject]@{
        Severity = $Severity
        Rank     = $script:AhmLookupSeverityRank[$Severity]
        Title    = $Title
        Detail   = $Detail
        Target   = $Target
    }
}

function Get-AhmUserDiagnosis {
    <#
    .SYNOPSIS
    Walks the "resource not available" causes for one user (or one unassigned VM). Pure: no Azure calls.
    Returns the checks, worst first.
    #>
    [CmdletBinding()]
    param(
        [string] $Upn,
        [object[]] $Pools = @(),
        # Health rows for the user's desktops; each has a LookupPool property.
        [object[]] $Rows = @(),
        # Host pool id -> Get-AhmUserPoolAccess result.
        [hashtable] $Access = @{},
        # Host pool id -> number of unassigned hosts that accept new sessions.
        [hashtable] $FreeHosts = @{},
        # Host pool id -> Get-AhmUserConnection result (Log Analytics).
        [hashtable] $Connections = @{}
    )
    $checks = [System.Collections.Generic.List[object]]::new()
    $rows = @($Rows | Where-Object { $_ })

    if (-not $Upn) {
        foreach ($row in $rows) {
            $checks.Add((New-AhmLookupCheck Critical 'No user assigned to this desktop' "Nobody can use $($row.VmName) until a user is assigned to it." $row.VmName))
        }
    }
    elseif (-not $rows) {
        $reachable = @($Pools | Where-Object { $_.AssignmentType -eq 'Automatic' -and $Access[$_.Id] -and $Access[$_.Id].Status -in 'Direct', 'Group' })
        if ($reachable) {
            foreach ($pool in $reachable) {
                $free = [int]$FreeHosts[$pool.Id]
                if ($free -gt 0) {
                    $checks.Add((New-AhmLookupCheck Warning 'No desktop assigned yet' "$($pool.Name) assigns desktops automatically: the user gets one of its $free free host(s) at their first sign-in." $pool.Name))
                }
                else {
                    $checks.Add((New-AhmLookupCheck Critical 'No desktop assigned, and no free host' "$($pool.Name) assigns desktops automatically, but it has no unassigned host that accepts new sessions." $pool.Name))
                }
            }
        }
        else {
            $checks.Add((New-AhmLookupCheck Critical 'No desktop assigned' "No session host in any personal host pool is assigned to $Upn. Assign one: select an unassigned host and use Fix selected… > Assign user."))
        }
    }

    # The pools the user has a desktop in, in a stable order.
    $byPool = [ordered]@{}
    foreach ($row in $rows) {
        $pool = $row.LookupPool
        if (-not $byPool.Contains($pool.Id)) { $byPool[$pool.Id] = [System.Collections.Generic.List[object]]::new() }
        $byPool[$pool.Id].Add($row)
    }
    if ($Upn -and $byPool.Count -gt 1) {
        $names = ($byPool.Values | ForEach-Object { $_[0].LookupPool.Name }) -join ' and '
        $checks.Add((New-AhmLookupCheck Warning 'Assigned in more than one host pool' "The user has a desktop in $names. Their client shows one desktop per pool, so they may be opening the wrong one."))
    }

    foreach ($poolId in $byPool.Keys) {
        $poolRows = $byPool[$poolId]
        $pool = $poolRows[0].LookupPool
        if ($Upn -and $poolRows.Count -gt 1) {
            $checks.Add((New-AhmLookupCheck Info 'More than one desktop in this pool' "$($poolRows.Count) hosts in $($pool.Name) are assigned to the user: $(($poolRows.VmName) -join ', ')." $pool.Name))
        }
        if (-not $Upn) { continue }
        $poolAccess = $Access[$poolId]
        $status = if ($poolAccess) { $poolAccess.Status } else { 'Unknown' }
        switch ($status) {
            'None' { $checks.Add((New-AhmLookupCheck Critical 'Not in the desktop application group' "$($poolAccess.Message) Without it the desktop does not appear in the user's client." $pool.Name)) }
            'NoAppGroup' { $checks.Add((New-AhmLookupCheck Critical 'Host pool has no desktop application group' $poolAccess.Message $pool.Name)) }
            { $_ -in 'Direct', 'Group' } { $checks.Add((New-AhmLookupCheck OK 'In the desktop application group' $poolAccess.Message $pool.Name)) }
            default {
                $why = if ($poolAccess -and $poolAccess.Message) { $poolAccess.Message } else { 'It was not checked.' }
                $checks.Add((New-AhmLookupCheck Info 'Application group access not confirmed' $why $pool.Name))
            }
        }
        if ($poolAccess -and @($poolAccess.NoWorkspace).Count) {
            $checks.Add((New-AhmLookupCheck Critical 'Application group is not in a workspace' "$($poolAccess.NoWorkspace -join ', ') is not registered in any workspace, so no client shows its desktop." $pool.Name))
        }
    }

    foreach ($poolId in $byPool.Keys) {
        if ($Upn -and $Connections[$poolId]) { $checks.Add((Get-AhmLookupConnectionCheck -Activity $Connections[$poolId] -Upn $Upn -Pool $byPool[$poolId][0].LookupPool)) }
    }

    foreach ($row in $rows) {
        $findings = @($row.Findings)
        # Connection history is reported once per pool above, from the user's point of view.
        if ($Connections[$row.LookupPool.Id]) { $findings = @($findings | Where-Object { $_.Id -notin 'ConnectionFailing', 'ConnectionErrorsRecent' }) }
        foreach ($finding in $findings) {
            $checks.Add((New-AhmLookupCheck $finding.Severity $finding.Title $finding.Detail $row.VmName))
        }
        if (-not $findings) {
            $how = if ($row.State -eq 'Ready') { 'The quick check and a recent deep check found no issues.' } else { 'The quick check found no issues. A deep check would look inside the VM.' }
            $checks.Add((New-AhmLookupCheck OK 'Desktop looks healthy' $how $row.VmName))
        }
    }
    @($checks | Sort-Object Rank)
}

function Get-AhmLookupVerdict {
    param([object[]] $Checks = @(), [string] $Who)
    $critical = @($Checks | Where-Object Severity -eq 'Critical').Count
    $warning = @($Checks | Where-Object Severity -eq 'Warning').Count
    if ($critical) { return [pscustomobject]@{ Severity = 'Critical'; Text = "$critical problem(s) found that stop $Who from connecting." } }
    if ($warning) { return [pscustomobject]@{ Severity = 'Warning'; Text = "Nothing certainly stops $Who from connecting, but $warning warning(s) could." } }
    [pscustomobject]@{ Severity = 'OK'; Text = "No cause found on the Azure side for $Who. If they still cannot connect, look at their client and network or at the connection errors in Log Analytics if the host pool sends none here)." }
}

function Invoke-AhmUserLookup {
    <#
    .SYNOPSIS
    Looks up a person or a VM and diagnoses why the desktop may be unavailable. Read-only.
    Returns Kind 'Result', 'Candidates' (several people match: call again with -User) or 'NotFound'.
    .PARAMETER User
    A person picked from an earlier Candidates result.
    .PARAMETER DirectorySearch
    Scriptblocks below are seams for demo mode and tests; the defaults call Azure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Query,
        [object[]] $HostPools = @(),
        [hashtable] $Settings = (Get-AhmSettings),
        $User,
        [scriptblock] $DirectorySearch = { param($Text) Find-AhmDirectoryUser -Text $Text },
        [scriptblock] $HostIndexProvider = { param($Pools) Get-AhmUserLookupHostIndex -HostPools $Pools },
        [scriptblock] $RowProvider = { param($Pool, $SessionHosts, $Settings) New-AhmLookupRows -HostPool $Pool -SessionHosts $SessionHosts -Settings $Settings },
        [scriptblock] $AccessProvider = { param($Pool, $User) Get-AhmUserPoolAccess -HostPool $Pool -User $User },
        [scriptblock] $ConnectionProvider = { param($Pool, $Upn, $HostNames, $Hours) Get-AhmUserConnection -HostPool $Pool -Upn $Upn -HostNames $HostNames -Hours $Hours }
    )
    $text = $Query.Trim()
    if (-not $text -and -not $User) { throw 'Type a name, an email address or a VM name.' }
    $pools = @($HostPools | Where-Object IsPersonal)
    $errors = [System.Collections.Generic.List[string]]::new()
    $result = [pscustomobject]@{
        Kind = 'Result'; Query = $text; User = $User; Upn = $null; DirectoryStatus = 'NotSearched'; DirectoryMessage = ''
        Candidates = @(); Rows = @(); Checks = @(); Verdict = $null; Errors = @(); Who = $text
    }
    if (-not $pools) { throw 'No personal host pools are loaded. Sign in first.' }

    $index = & $HostIndexProvider $pools
    $items = @($index.Items)
    foreach ($e in @($index.Errors)) { if ($e) { $errors.Add($e) } }

    $vmMatch = @()
    if ($User) {
        $result.DirectoryStatus = if ($User.Id) { 'Found' } else { 'NotFound' }
    }
    elseif ($text -notlike '*@*') {
        $vmMatch = @($items | Where-Object { $_.SessionHost.VmName -eq $text -or $_.SessionHost.HostName -eq $text })
        if (-not $vmMatch) {
            $prefix = @($items | Where-Object { $_.SessionHost.VmName -like "$text*" })
            if ($prefix.Count -eq 1) { $vmMatch = $prefix }
        }
    }

    if ($vmMatch) {
        $target = $vmMatch[0]
        $result.Upn = $target.SessionHost.AssignedUser
        if ($result.Upn) {
            $directory = & $DirectorySearch $result.Upn
            $result.DirectoryStatus = $directory.Status
            $result.DirectoryMessage = $directory.Message
            $exact = @($directory.Users | Where-Object { $_.Upn -eq $result.Upn })
            if ($exact.Count -eq 1) { $result.User = $exact[0] }
        }
    }
    elseif (-not $User) {
        $directory = & $DirectorySearch $text
        $result.DirectoryStatus = $directory.Status
        $result.DirectoryMessage = $directory.Message
        $users = @($directory.Users)
        if ($directory.Status -eq 'Found' -and $users.Count -gt 1) {
            $result.Kind = 'Candidates'
            $result.Candidates = $users
            $result.Errors = $errors.ToArray()
            return $result
        }
        if ($directory.Status -eq 'Found') { $result.User = $users[0] }
        elseif ($text -like '*@*') { $result.Upn = $text }
        else {
            # Not in the directory (or it cannot be read): try the start of the assigned users' UPNs.
            $upns = @($items | ForEach-Object { $_.SessionHost.AssignedUser } | Where-Object { $_ -and $_ -like "$text*" } | Sort-Object -Unique)
            if ($upns.Count -eq 1) { $result.Upn = $upns[0] }
            elseif ($upns.Count -gt 1) {
                $result.Kind = 'Candidates'
                $result.Candidates = @($upns | ForEach-Object { [pscustomobject]@{ Id = $null; DisplayName = $_; Upn = $_; Mail = ''; Department = ''; JobTitle = ''; Enabled = $true; Display = "$_   ·   (assigned user; not looked up in Entra ID)" } })
                $result.Errors = $errors.ToArray()
                return $result
            }
            else {
                $result.Kind = 'NotFound'
                $result.Errors = $errors.ToArray()
                return $result
            }
        }
    }
    if ($result.User) { $result.Upn = $result.User.Upn }
    $result.Who = if ($result.User) { $result.User.DisplayName } elseif ($result.Upn) { $result.Upn } else { $vmMatch[0].SessionHost.VmName }

    # The user's desktops (or the one VM that was searched for, when nobody is assigned to it).
    $mine = if ($result.Upn) { @($items | Where-Object { $_.SessionHost.AssignedUser -eq $result.Upn }) } else { @($vmMatch[0]) }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($group in @($mine | Group-Object { $_.HostPool.Id })) {
        $pool = $group.Group[0].HostPool
        try {
            foreach ($row in @(& $RowProvider $pool @($group.Group.SessionHost) $Settings)) {
                $row | Add-Member -NotePropertyName LookupPool -NotePropertyValue $pool -Force
                $row | Add-Member -NotePropertyName LookupPoolName -NotePropertyValue $pool.Name -Force
                $rows.Add($row)
            }
        }
        catch { $errors.Add("The desktops in $($pool.Name) could not be checked: $($_.Exception.Message)") }
    }

    $access = @{}
    $free = @{}
    if ($result.Upn) {
        foreach ($pool in $pools) {
            try { $access[$pool.Id] = & $AccessProvider $pool $result.User }
            catch { $access[$pool.Id] = [pscustomobject]@{ HostPoolId = $pool.Id; Status = 'Unknown'; AppGroups = @(); NoWorkspace = @(); Message = "Access could not be checked: $($_.Exception.Message)" } }
            $free[$pool.Id] = @($items | Where-Object { $_.HostPool.Id -eq $pool.Id -and -not $_.SessionHost.AssignedUser -and $_.SessionHost.AllowNewSession }).Count
        }
    }

    # Connection history for each pool the user has a desktop in.
    $connections = @{}
    $logs = $Settings.LogAnalytics
    if ($result.Upn -and -not ($logs -and $logs.Enabled -eq $false)) {
        $hours = if ($logs -and $logs.Hours) { [int]$logs.Hours } else { 24 }
        foreach ($group in @($rows | Group-Object { $_.LookupPool.Id })) {
            $pool = $group.Group[0].LookupPool
            try { $connections[$pool.Id] = & $ConnectionProvider $pool $result.Upn @($group.Group.HostName) $hours }
            catch { $connections[$pool.Id] = [pscustomobject]@{ Status = 'Error'; Message = "Connection logs could not be read: $($_.Exception.Message)"; Hours = $hours; Errors = @(); Connected = @() } }
        }
    }

    $result.Rows = @($rows | Sort-Object StateRank, VmName)
    $result.Checks = @(Get-AhmUserDiagnosis -Upn $result.Upn -Pools $pools -Rows $result.Rows -Access $access -FreeHosts $free -Connections $connections)
    $result.Verdict = Get-AhmLookupVerdict -Checks $result.Checks -Who $result.Who
    $result.Errors = $errors.ToArray()
    $result
}
