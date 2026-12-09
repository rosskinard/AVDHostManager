function Invoke-AhmResourceGraph {
    <#
    .SYNOPSIS
    Runs an Azure Resource Graph query and follows skip tokens until every row is returned.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Query,
        [string[]] $Subscription,
        [int] $PageSize = 1000
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    $skipToken = $null
    do {
        $params = @{ Query = $Query; First = $PageSize; ErrorAction = 'Stop' }
        if ($Subscription) { $params.Subscription = $Subscription }
        if ($skipToken) { $params.SkipToken = $skipToken }
        $page = Search-AzGraph @params
        # Az.ResourceGraph 0.13+ returns a response object with Data and SkipToken.
        $data = if ($page -and $page.PSObject.Properties['Data']) { $page.Data } else { $page }
        foreach ($row in @($data)) { if ($null -ne $row) { $rows.Add($row) } }
        $skipToken = if ($page -and $page.PSObject.Properties['SkipToken']) { $page.SkipToken } else { $null }
    } while ($skipToken)
    $rows.ToArray()
}

function ConvertTo-AhmUtc {
    [CmdletBinding()]
    param($Value)
    if ($null -eq $Value -or $Value -eq '') { return $null }
    $date = [datetime]$Value
    if ($date.Year -lt 2000) { return $null }
    switch ($date.Kind) {
        'Local' { $date.ToUniversalTime() }
        'Unspecified' { [datetime]::SpecifyKind($date, 'Utc') }
        default { $date }
    }
}

function ConvertTo-AhmHostPool {
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] $Row)
    process {
        $subscriptionName = if ($Row.subscriptionName) { [string]$Row.subscriptionName } else { [string]$Row.subscriptionId }
        $type = [string]$Row.hostPoolType
        [pscustomobject]@{
            Id               = [string]$Row.id
            Name             = [string]$Row.name
            ResourceGroup    = [string]$Row.resourceGroup
            SubscriptionId   = [string]$Row.subscriptionId
            SubscriptionName = $subscriptionName
            Location         = [string]$Row.location
            HostPoolType     = $type
            AssignmentType   = [string]$Row.assignmentType
            MaxSessionLimit  = $Row.maxSessionLimit
            StartVMOnConnect = [bool]$Row.startVMOnConnect
            AgentUpdateType  = [string]$Row.agentUpdateType
            IsPersonal       = $type -eq 'Personal'
            Display          = if ($type -eq 'Personal') { "$($Row.name)   ·   $($Row.resourceGroup)   ·   $subscriptionName" } else { "$($Row.name)   ·   $($Row.resourceGroup)   ·   $subscriptionName   (pooled, read-only)" }
        }
    }
}

function Get-AhmHostPool {
    <#
    .SYNOPSIS
    Lists the host pools the signed-in account can see in a tenant. Personal pools only unless -IncludePooled.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $TenantId,
        [switch] $IncludePooled
    )
    $subscriptions = @(Get-AhmSubscription -TenantId $TenantId | ForEach-Object { [string]$_.Id })
    if (-not $subscriptions) { return @() }
    $query = @'
resources
| where type =~ 'microsoft.desktopvirtualization/hostpools'
| project id, name, resourceGroup, subscriptionId, location,
    hostPoolType = tostring(properties.hostPoolType),
    assignmentType = tostring(properties.personalDesktopAssignmentType),
    maxSessionLimit = toint(properties.maxSessionLimit),
    startVMOnConnect = tobool(properties.startVMOnConnect),
    agentUpdateType = tostring(properties.agentUpdate.type)
| join kind=leftouter (
    resourcecontainers
    | where type =~ 'microsoft.resources/subscriptions'
    | project subscriptionId, subscriptionName = name
  ) on subscriptionId
| order by name asc
'@
    $pools = @(Invoke-AhmResourceGraph -Query $query -Subscription $subscriptions | ConvertTo-AhmHostPool)
    if ($IncludePooled) { return $pools }
    $pools | Where-Object IsPersonal
}

function ConvertTo-AhmSessionHost {
    <#
    .SYNOPSIS
    Turns a Get-AzWvdSessionHost object into the flat record the health rules use.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] $Raw)
    process {
        $fullName = [string]$Raw.Name
        $parts = $fullName -split '/'
        $hostName = $parts[-1]
        # Az.DesktopVirtualization 6.x calls the list HealthCheckResult; older builds used SessionHostHealthCheckResult.
        $rawChecks = if ($null -ne $Raw.HealthCheckResult) { $Raw.HealthCheckResult } else { $Raw.SessionHostHealthCheckResult }
        $checks = foreach ($check in @($rawChecks)) {
            if ($null -eq $check) { continue }
            # The SDK exposes failure details either flattened or as a nested object, depending on version.
            $message = $check.AdditionalFailureDetailMessage
            if (-not $message -and $check.AdditionalFailureDetail) { $message = $check.AdditionalFailureDetail.Message }
            $errorCode = $check.AdditionalFailureDetailErrorCode
            if ($null -eq $errorCode -and $check.AdditionalFailureDetail) { $errorCode = $check.AdditionalFailureDetail.ErrorCode }
            $name = [string]$check.HealthCheckName
            $result = [string]$check.HealthCheckResult
            [pscustomobject]@{
                Name      = $name
                Result    = $result
                Message   = [string]$message
                ErrorCode = $errorCode
                Display   = if ($message) { "$name — $result — $message" } else { "$name — $result" }
            }
        }
        [pscustomobject]@{
            Id                 = [string]$Raw.Id
            HostName           = $hostName
            VmName             = ($hostName -split '\.')[0]
            HostPoolName       = if ($parts.Count -gt 1) { $parts[0] } else { $null }
            Status             = [string]$Raw.Status
            AllowNewSession    = $Raw.AllowNewSession -ne $false
            AssignedUser       = [string]$Raw.AssignedUser
            AgentVersion       = [string]$Raw.AgentVersion
            SxSStackVersion    = [string]$Raw.SxSStackVersion
            OSVersion          = [string]$Raw.OSVersion
            LastHeartBeat      = ConvertTo-AhmUtc $Raw.LastHeartBeat
            StatusTimestamp    = ConvertTo-AhmUtc $Raw.StatusTimestamp
            UpdateState        = [string]$Raw.UpdateState
            UpdateErrorMessage = [string]$Raw.UpdateErrorMessage
            ResourceId         = [string]$Raw.ResourceId
            SessionCount       = [int]$Raw.Session
            HealthChecks       = @($checks)
        }
    }
}

function ConvertTo-AhmUserSession {
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] $Raw)
    process {
        # Name is "<hostpool>/<sessionhost fqdn>/<session id>".
        $parts = ([string]$Raw.Name) -split '/'
        $created = ConvertTo-AhmUtc $Raw.CreateTime
        $user = [string]$Raw.UserPrincipalName
        $state = [string]$Raw.SessionState
        [pscustomobject]@{
            Id              = [string]$Raw.Id
            HostName        = if ($parts.Count -ge 3) { $parts[1] } else { '' }
            SessionId       = $parts[-1]
            User            = $user
            State           = $state
            CreateTime      = $created
            ApplicationType = [string]$Raw.ApplicationType
            Display         = if ($created) { "$user — $state — since $($created.ToLocalTime().ToString('g'))" } else { "$user — $state" }
        }
    }
}

function Get-AhmVmState {
    <#
    .SYNOPSIS
    Power and provisioning state of the session host VMs, read from Resource Graph in one query.
    #>
    [CmdletBinding()]
    param([string[]] $VmResourceId)
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $VmResourceId) { if ($id) { $null = $ids.Add($id) } }
    if ($ids.Count -eq 0) { return @() }

    $subscriptions = @($ids | ForEach-Object { ($_ -split '/')[2] } | Sort-Object -Unique)
    # Resource group names allow only letters, digits, _ - . ( ), so anything else is dropped rather than quoted.
    $groups = @($ids | ForEach-Object { ($_ -split '/')[4].ToLowerInvariant() } | Sort-Object -Unique | Where-Object { $_ -match '^[\w\-\.\(\)]+$' })
    $groupList = ($groups | ForEach-Object { "'$_'" }) -join ', '
    $query = @"
resources
| where type =~ 'microsoft.compute/virtualmachines'
| where tolower(resourceGroup) in ($groupList)
| project id = tolower(id), name,
    powerState = tostring(properties.extended.instanceView.powerState.code),
    powerStateDisplay = tostring(properties.extended.instanceView.powerState.displayStatus),
    hibernationEnabled = tobool(properties.additionalCapabilities.hibernationEnabled),
    provisioningState = tostring(properties.provisioningState),
    vmSize = tostring(properties.hardwareProfile.vmSize)
"@
    $rows = Invoke-AhmResourceGraph -Query $query -Subscription $subscriptions
    foreach ($row in $rows) {
            if (-not $ids.Contains([string]$row.id)) { continue }
            $power = ([string]$row.powerState) -replace '^PowerState/', ''
            $display = [string]$row.powerStateDisplay
            # Microsoft's docs (states-billing) say a hibernated VM shows in the portal as "Hibernated
            # (Deallocated)" rather than "Stopped (Deallocated)"; the underlying power state code stays
            # "deallocated" either way (confirmed), but the exact displayStatus text for the hibernated
            # case is not documented, so this is a best-effort match on it, kept alongside the raw
            # capability flag and the raw display text for the work laptop to confirm against a real
            # hibernated VM and correct here if it does not match (see HANDOFF.md Current state).
            $isHibernated = $power -eq 'deallocated' -and $display -match 'hibernat'
            [pscustomobject]@{
                Id                  = [string]$row.id
                Name                = [string]$row.name
                PowerState          = $power
                PowerStateDisplay   = $display
                HibernationEnabled  = [bool]$row.hibernationEnabled
                IsHibernated        = $isHibernated
                ProvisioningState   = [string]$row.provisioningState
                VmSize              = [string]$row.vmSize
            }
    }
}

function Get-AhmPoolSnapshot {
    <#
    .SYNOPSIS
    Quick-tier health of every session host in a host pool: control-plane data only, no Run Command.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [hashtable] $Settings = (Get-AhmSettings),
        # Microsoft's current Production agent release, read once at startup (Get-AhmLatestAgentVersion).
        [version] $LatestAgentVersion
    )
    $errors = [System.Collections.Generic.List[string]]::new()
    $common = @{
        HostPoolName      = $HostPool.Name
        ResourceGroupName = $HostPool.ResourceGroup
        SubscriptionId    = $HostPool.SubscriptionId
        ErrorAction       = 'Stop'
    }
    $hosts = @(Get-AzWvdSessionHost @common | ConvertTo-AhmSessionHost)

    $sessions = @()
    try { $sessions = @(Get-AzWvdUserSession @common | ConvertTo-AhmUserSession) }
    catch { $errors.Add("User sessions could not be read, so session checks were skipped: $($_.Exception.Message)") }

    $vms = @()
    $vmDataAvailable = $true
    try { $vms = @(Get-AhmVmState -VmResourceId $hosts.ResourceId) }
    catch {
        $vmDataAvailable = $false
        $errors.Add("VM power states could not be read, so power checks were skipped: $($_.Exception.Message)")
    }

    $rows = @(New-AhmHostRows -HostPool $HostPool -SessionHosts $hosts -Sessions $sessions -Vms $vms -Settings $Settings -LatestAgentVersion $LatestAgentVersion -VmDataUnavailable:(-not $vmDataAvailable))

    # Earlier deep check results for this pool (cached on this computer).
    $deep = @{}
    try { $deep = Read-AhmDeepCache -HostPool $HostPool } catch { $errors.Add("Cached deep check results could not be read: $($_.Exception.Message)") }
    if ($deep.Count) {
        Add-AhmDeepResult -Rows $rows -DeepResults $deep -Settings $Settings
        $rows = @($rows | Sort-Object StateRank, VmName)
    }
    [pscustomobject]@{
        HostPool    = $HostPool
        Rows        = $rows
        TakenAt     = [datetime]::UtcNow
        Errors      = $errors.ToArray()
        DeepResults = $deep
        Access      = $null
        Intune      = @{}
        Connections = $null
    }
}
