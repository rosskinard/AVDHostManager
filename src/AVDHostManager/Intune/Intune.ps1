# Intune status through Microsoft Graph (DESIGN.md §7): for every session host, the Intune managed device
# with the same computer name — compliance, last check-in, primary user — and a cloud "Sync" request.
#
# Graph access: the Az sign-in's Graph token is tried first. Azure PowerShell's app is usually not allowed
# to read Intune, so the operator can also sign in to Microsoft Graph ("Connect Intune…", needs the
# Microsoft.Graph.Authentication module) with DeviceManagementManagedDevices.Read.All and, for Sync,
# DeviceManagementManagedDevices.PrivilegedOperations.All. When a Graph session exists it is used.

$script:AhmIntuneReadScope = 'DeviceManagementManagedDevices.Read.All'
$script:AhmIntuneSyncScope = 'DeviceManagementManagedDevices.PrivilegedOperations.All'
$script:AhmIntuneSelect = 'id,deviceName,complianceState,lastSyncDateTime,userPrincipalName,osVersion,managedDeviceOwnerType,enrolledDateTime,managementState,azureADDeviceId'

function Test-AhmMgGraphAvailable {
    [CmdletBinding()]
    param()
    [bool](Get-Module -ListAvailable -Name Microsoft.Graph.Authentication | Select-Object -First 1)
}

function Get-AhmMgGraphContext {
    <#
    .SYNOPSIS
    The current Microsoft Graph SDK session, or $null when the module is missing or nobody signed in.
    #>
    [CmdletBinding()]
    param()
    if (-not (Get-Command -Name Get-MgContext -ErrorAction SilentlyContinue)) {
        if (-not (Test-AhmMgGraphAvailable)) { return $null }
        try { Import-Module Microsoft.Graph.Authentication -ErrorAction Stop } catch { return $null }
    }
    $context = Get-MgContext
    if ($context -and $context.Account) { $context } else { $null }
}

function Connect-AhmIntuneGraph {
    <#
    .SYNOPSIS
    Signs in to Microsoft Graph for Intune with the read and sync scopes.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $TenantId, [switch] $UseDeviceCode)
    if (-not (Test-AhmMgGraphAvailable)) { throw 'The Microsoft.Graph.Authentication module is not installed. Install it with: Install-PSResource Microsoft.Graph.Authentication' }
    Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
    $params = @{ TenantId = $TenantId; Scopes = @($script:AhmIntuneReadScope, $script:AhmIntuneSyncScope); NoWelcome = $true; ErrorAction = 'Stop' }
    if ($UseDeviceCode) { $params.UseDeviceCode = $true }
    Connect-MgGraph @params
    $context = Get-MgContext
    [pscustomobject]@{ Account = [string]$context.Account; Scopes = @($context.Scopes) }
}

function Invoke-AhmIntuneGraph {
    <#
    .SYNOPSIS
    Calls Graph v1.0 through the Graph SDK session when there is one, otherwise with the Az sign-in.
    Errors carry the HTTP status in Exception.Data.StatusCode.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('GET', 'POST')] [string] $Method = 'GET',
        [Parameter(Mandatory)] [string] $Path,
        $Body
    )
    if (-not (Get-AhmMgGraphContext)) { return Invoke-AhmGraph -Method $Method -Path $Path -Body $Body }
    $params = @{ Method = $Method; Uri = "https://graph.microsoft.com/v1.0$Path"; OutputType = 'PSObject'; ErrorAction = 'Stop' }
    if ($null -ne $Body) { $params.Body = $Body | ConvertTo-Json -Depth 10 -Compress; $params.ContentType = 'application/json' }
    try { Invoke-MgGraphRequest @params }
    catch {
        $code = 0
        $response = $_.Exception.PSObject.Properties['Response']
        if ($response -and $response.Value -and $response.Value.StatusCode) { $code = [int]$response.Value.StatusCode }
        elseif ($_.Exception.Message -match '\b(401|403|404|429)\b') { $code = [int]$Matches[1] }
        $exception = [System.Exception]::new($_.Exception.Message)
        $exception.Data['StatusCode'] = $code
        throw $exception
    }
}

function Get-AhmComputerName {
    <#
    .SYNOPSIS
    The Windows computer name of a session host: the first label of its host name (the Intune device name).
    #>
    param([string] $HostName)
    if (-not $HostName) { return '' }
    ($HostName -split '\.')[0].ToLowerInvariant()
}

function ConvertTo-AhmIntuneDevice {
    <#
    .SYNOPSIS
    Picks the record for one computer name from the managed devices Graph returned (newest check-in wins).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Name, [object[]] $Devices = @())
    $matched = @($Devices | Where-Object { $_ -and ([string]$_.deviceName).ToLowerInvariant() -eq $Name.ToLowerInvariant() } |
            Sort-Object { if ($_.lastSyncDateTime) { [datetime]$_.lastSyncDateTime } else { [datetime]::MinValue } } -Descending)
    if (-not $matched) {
        return [pscustomobject]@{ Name = $Name; Status = 'NotFound'; DeviceId = ''; Compliance = ''; LastSync = $null; PrimaryUser = ''; OsVersion = ''; Ownership = ''; EnrolledAt = $null; Count = 0; Message = '' }
    }
    $device = $matched[0]
    [pscustomobject]@{
        Name        = $Name
        Status      = 'Found'
        DeviceId    = [string]$device.id
        Compliance  = [string]$device.complianceState
        LastSync    = ConvertTo-AhmUtc $device.lastSyncDateTime
        PrimaryUser = [string]$device.userPrincipalName
        OsVersion   = [string]$device.osVersion
        Ownership   = [string]$device.managedDeviceOwnerType
        EnrolledAt  = ConvertTo-AhmUtc $device.enrolledDateTime
        Count       = $matched.Count
        Message     = ''
    }
}

function Get-AhmIntuneDevice {
    <#
    .SYNOPSIS
    Reads the Intune managed device of each computer name, 20 names per Graph $batch call.
    Returns a hashtable: lowercase computer name -> record. Throws when Graph refuses the first call.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Name,
        [int] $BatchSize = 20,
        [int] $MaxRetries = 3
    )
    $result = @{}
    $names = @($Name | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
    for ($start = 0; $start -lt $names.Count; $start += $BatchSize) {
        $chunk = @($names[$start..([math]::Min($start + $BatchSize, $names.Count) - 1)])
        $pending = @{}
        for ($i = 0; $i -lt $chunk.Count; $i++) { $pending["$i"] = $chunk[$i] }
        for ($attempt = 0; $pending.Count -and $attempt -le $MaxRetries; $attempt++) {
            $requests = @($pending.Keys | Sort-Object | ForEach-Object {
                    $filter = [uri]::EscapeDataString("deviceName eq '$(ConvertTo-AhmODataLiteral $pending[$_])'")
                    @{ id = $_; method = 'GET'; url = "/deviceManagement/managedDevices?`$filter=$filter&`$select=$script:AhmIntuneSelect" }
                })
            $response = Invoke-AhmIntuneGraph -Method POST -Path '/$batch' -Body @{ requests = $requests }
            $wait = 0
            foreach ($item in @($response.responses)) {
                $id = [string]$item.id
                if (-not $pending.ContainsKey($id)) { continue }
                $status = [int]$item.status
                if ($status -eq 429 -or $status -ge 500) {
                    $after = 5
                    if ($item.headers -and $item.headers.'Retry-After' -as [int]) { $after = [int]$item.headers.'Retry-After' }
                    $wait = [math]::Max($wait, [math]::Min($after, 30))
                    continue
                }
                $computer = $pending[$id]
                $pending.Remove($id)
                if ($status -in 401, 403) {
                    $exception = [System.Exception]::new("Graph refused to read Intune devices ($status). $($item.body.error.message)".Trim())
                    $exception.Data['StatusCode'] = $status
                    throw $exception
                }
                if ($status -ge 400) {
                    $result[$computer] = [pscustomobject]@{ Name = $computer; Status = 'Error'; DeviceId = ''; Compliance = ''; LastSync = $null; PrimaryUser = ''; OsVersion = ''; Ownership = ''; EnrolledAt = $null; Count = 0; Message = "Graph returned $status. $($item.body.error.message)".Trim() }
                    continue
                }
                $result[$computer] = ConvertTo-AhmIntuneDevice -Name $computer -Devices @($item.body.value)
            }
            if ($pending.Count -and $attempt -lt $MaxRetries) { Start-Sleep -Seconds ([math]::Max($wait, 1)) }
        }
        foreach ($id in @($pending.Keys)) {
            $computer = $pending[$id]
            $result[$computer] = [pscustomobject]@{ Name = $computer; Status = 'Error'; DeviceId = ''; Compliance = ''; LastSync = $null; PrimaryUser = ''; OsVersion = ''; Ownership = ''; EnrolledAt = $null; Count = 0; Message = 'Graph kept throttling the request.' }
        }
    }
    $result
}

function Get-AhmIntuneFinding {
    <#
    .SYNOPSIS
    Health findings from one host's Intune record.
    #>
    [CmdletBinding()]
    param(
        $Intune,
        [Parameter(Mandatory)] $Row,
        [Parameter(Mandatory)] [hashtable] $Settings,
        [datetime] $Now = [datetime]::UtcNow
    )
    if (-not $Intune -or $Intune.Status -eq 'Error') { return }
    if ($Intune.Status -eq 'NotFound') {
        New-AhmFinding -Id 'IntuneNotFound' -Detail "Intune has no device named $($Intune.Name). If the VM should be managed, check its enrollment (or the deep check's Intune line)."
        return
    }
    if ($Intune.Compliance -in 'noncompliant', 'conflict', 'error') {
        New-AhmFinding -Id 'IntuneNoncompliant' -Detail "Intune reports the device as $($Intune.Compliance). Conditional Access may block the user's apps; see the device's compliance in the Intune admin center."
    }
    $staleDays = if ($Settings.Thresholds.IntuneSyncStaleDays) { [double]$Settings.Thresholds.IntuneSyncStaleDays } else { 7 }
    if ($Intune.LastSync) {
        $age = $Now - $Intune.LastSync
        if ($age.TotalDays -ge $staleDays) {
            $off = if ($Row.PowerState -and $Row.PowerState -ne 'running') { " The VM is $($Row.PowerState) now; it can only check in while running." } else { '' }
            New-AhmFinding -Id 'IntuneSyncStale' -Detail "Last Intune check-in $([math]::Floor($age.TotalDays)) days ago ($($Intune.LastSync.ToLocalTime().ToString('g'))), so updates and policies may be missing.$off"
        }
    }
    if ($Intune.Count -gt 1) {
        New-AhmFinding -Id 'IntuneDuplicate' -Detail "Intune has $($Intune.Count) devices named $($Intune.Name); the one that checked in last is shown. Old records can confuse compliance and reports."
    }
    if ($Intune.PrimaryUser -and $Row.AssignedUser -and $Intune.PrimaryUser -ne $Row.AssignedUser) {
        New-AhmFinding -Id 'IntunePrimaryUser' -Detail "Intune's primary user is $($Intune.PrimaryUser), but the desktop is assigned to $($Row.AssignedUser). User-targeted apps and policies follow the primary user."
    }
}

function Format-AhmIntuneShort {
    param($Intune, [datetime] $Now = [datetime]::UtcNow)
    if (-not $Intune) { return '' }
    switch ($Intune.Status) {
        'NotFound' { return 'Not found' }
        'Error' { return 'Error' }
    }
    $compliance = switch ($Intune.Compliance) {
        'compliant' { 'Compliant' } 'noncompliant' { 'Not compliant' } 'inGracePeriod' { 'Grace period' }
        'conflict' { 'Conflict' } 'error' { 'Error' } default { if ($Intune.Compliance) { $Intune.Compliance } else { 'Unknown' } }
    }
    if ($Intune.LastSync) { "$compliance · $(Format-AhmAge ($Now - $Intune.LastSync))" } else { $compliance }
}

function Add-AhmIntuneResult {
    <#
    .SYNOPSIS
    Applies Intune records to rows (fields, text, findings) and recomputes each row's findings and state.
    -Unavailable explains why Intune could not be read; rows then show that instead.
    #>
    [CmdletBinding()]
    param(
        [object[]] $Rows = @(),
        [hashtable] $Intune = @{},
        [Parameter(Mandatory)] [hashtable] $Settings,
        [string] $Unavailable,
        [datetime] $Now = [datetime]::UtcNow
    )
    foreach ($row in $Rows) {
        $record = $Intune[(Get-AhmComputerName $row.HostName)]
        $row.Intune = $record
        $row.IntuneText = Format-AhmIntuneShort $record -Now $Now
        $row.IntuneFindings = @(Get-AhmIntuneFinding -Intune $record -Row $row -Settings $Settings -Now $Now)
        $row.IntuneCheckText = if ($Unavailable) { $Unavailable }
        elseif (-not $record) { 'Not read.' }
        elseif ($record.Status -eq 'Error') { "Could not be read: $($record.Message)" }
        elseif ($record.Status -eq 'NotFound') { "No Intune device named $($record.Name)." }
        else { "Read from Intune at $($Now.ToLocalTime().ToString('t'))." }
        $row.IntuneFields = if ($record -and $record.Status -eq 'Found') {
            @(
                [pscustomobject]@{ Label = 'Compliance'; Value = $record.Compliance }
                [pscustomobject]@{ Label = 'Last check-in'; Value = if ($record.LastSync) { "$($record.LastSync.ToLocalTime().ToString('g')) ($(Format-AhmAge ($Now - $record.LastSync)))" } else { 'never' } }
                [pscustomobject]@{ Label = 'Primary user'; Value = if ($record.PrimaryUser) { $record.PrimaryUser } else { '(none)' } }
                [pscustomobject]@{ Label = 'Windows'; Value = $record.OsVersion }
                [pscustomobject]@{ Label = 'Enrolled'; Value = if ($record.EnrolledAt) { $record.EnrolledAt.ToLocalTime().ToString('d') } else { '' } }
                [pscustomobject]@{ Label = 'Records'; Value = "$($record.Count)" }
            )
        }
        else { @() }
    }
    # Rebuild every row's findings (quick + Intune + deep) and state.
    $deep = @{}
    foreach ($row in $Rows) { if ($row.Deep) { $deep[([string]$row.HostName).ToLowerInvariant()] = $row.Deep } }
    Add-AhmDeepResult -Rows $Rows -DeepResults $deep -Settings $Settings -Now $Now
}

function Get-AhmIntuneUnavailableText {
    param([Parameter(Mandatory)] $Exception)
    $code = [int]$Exception.Data['StatusCode']
    if ($code -in 401, 403) {
        if (Test-AhmMgGraphAvailable) { return "Intune status not shown: Graph refused ($code). Use ""Connect Intune…"" to sign in to Microsoft Graph with $script:AhmIntuneReadScope." }
        return "Intune status not shown: Graph refused ($code). Install the Microsoft.Graph.Authentication module, then use ""Connect Intune…""."
    }
    "Intune status could not be read: $($Exception.Message)"
}

function Update-AhmSnapshotIntune {
    <#
    .SYNOPSIS
    Reads Intune for every row of a snapshot and applies it. Never throws: problems go to Snapshot.Errors.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Snapshot, [Parameter(Mandatory)] [hashtable] $Settings, [scriptblock] $DeviceProvider)
    if ($Settings.Intune -and $Settings.Intune.Enabled -eq $false) { return }
    try {
        $names = @($Snapshot.Rows | ForEach-Object { Get-AhmComputerName $_.HostName })
        $map = if ($DeviceProvider) { & $DeviceProvider $names } else { Get-AhmIntuneDevice -Name $names }
        Add-AhmIntuneResult -Rows $Snapshot.Rows -Intune $map -Settings $Settings
        $Snapshot.Intune = $map
    }
    catch {
        $text = Get-AhmIntuneUnavailableText $_.Exception
        Add-AhmIntuneResult -Rows $Snapshot.Rows -Settings $Settings -Unavailable $text
        $Snapshot.Errors = @($Snapshot.Errors) + $text
    }
    $Snapshot.Rows = @($Snapshot.Rows | Sort-Object StateRank, VmName)
}

function Invoke-AhmIntuneSync {
    <#
    .SYNOPSIS
    Asks Intune to have the device check in (Graph syncDevice). The device acts on it next time it is online.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $DeviceId)
    $null = Invoke-AhmIntuneGraph -Method POST -Path "/deviceManagement/managedDevices/$([uri]::EscapeDataString($DeviceId))/syncDevice"
}
