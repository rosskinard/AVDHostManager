# Connection history from Log Analytics (DESIGN.md §4.1, Q12; §8): when the host pool's diagnostic
# settings send its Connection and Error logs to a workspace, read the real reasons connections failed
# (WVDErrors) and when each desktop last had a successful connection (WVDConnections).
# Read-only. Queries go through Azure Resource Manager ({workspace}/api/query), so the Az sign-in is
# enough: the operator needs Log Analytics Reader (or read on the workspace). Failures never stop a refresh.

$script:AhmDiagnosticsApiVersion = '2021-05-01-preview'
$script:AhmLogQueryApiVersion = '2017-01-01-preview'

function Get-AhmPoolWorkspace {
    <#
    .SYNOPSIS
    The Log Analytics workspace the host pool sends its Connection and Error logs to.
    Status: Found, NoConnectionLogs (a workspace, but those categories are off), None, Error.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool)
    try {
        $response = Invoke-AhmArm -Method GET -Path "$($HostPool.Id)/providers/Microsoft.Insights/diagnosticSettings?api-version=$script:AhmDiagnosticsApiVersion"
    }
    catch {
        return [pscustomobject]@{ Status = 'Error'; WorkspaceId = ''; Name = ''; Categories = @(); Message = "The host pool's diagnostic settings could not be read: $($_.Exception.Message)" }
    }
    $withWorkspace = @($response.value | Where-Object { $_.properties.workspaceId })
    if (-not $withWorkspace) {
        return [pscustomobject]@{ Status = 'None'; WorkspaceId = ''; Name = ''; Categories = @(); Message = "$($HostPool.Name) sends no diagnostics to a Log Analytics workspace, so connection errors can't be read." }
    }
    $best = $null
    foreach ($setting in $withWorkspace) {
        $enabled = @($setting.properties.logs | Where-Object { $_.enabled } | ForEach-Object { if ($_.categoryGroup) { [string]$_.categoryGroup } else { [string]$_.category } })
        $hasAll = $enabled -contains 'allLogs'
        $categories = if ($hasAll) { @('Connection', 'Error') } else { @($enabled | Where-Object { $_ -in 'Connection', 'Error' }) }
        $candidate = [pscustomobject]@{ Setting = $setting; Categories = $categories }
        if (-not $best -or $candidate.Categories.Count -gt $best.Categories.Count) { $best = $candidate }
    }
    $workspaceId = [string]$best.Setting.properties.workspaceId
    $name = ($workspaceId -split '/')[-1]
    if ($best.Categories.Count -eq 0) {
        return [pscustomobject]@{ Status = 'NoConnectionLogs'; WorkspaceId = $workspaceId; Name = $name; Categories = @(); Message = "$($HostPool.Name) sends diagnostics to $name, but not its Connection and Error logs." }
    }
    $missing = @('Connection', 'Error' | Where-Object { $_ -notin $best.Categories })
    $message = if ($missing) { "Only the $($best.Categories -join ', ') log is sent to $name; $($missing -join ', ') is off." } else { '' }
    [pscustomobject]@{ Status = 'Found'; WorkspaceId = $workspaceId; Name = $name; Categories = @($best.Categories); Message = $message }
}

function ConvertTo-AhmKqlString {
    <#
    .SYNOPSIS
    A KQL string literal for any text.
    #>
    param([AllowEmptyString()] [string] $Value)
    "'" + $Value.Replace('\', '\\').Replace("'", "\'") + "'"
}

function ConvertTo-AhmKqlList {
    param([string[]] $Values = @())
    $items = @($Values | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique | ForEach-Object { ConvertTo-AhmKqlString $_ })
    if (-not $items) { return "dynamic([])" }
    "dynamic([$($items -join ', ')])"
}

function ConvertFrom-AhmLogTable {
    <#
    .SYNOPSIS
    Turns the first table of a Log Analytics query response into objects; datetime columns become UTC.
    #>
    [CmdletBinding()]
    param($Response)
    $table = @($Response.tables)[0]
    if (-not $table) { return @() }
    $columns = @($table.columns)
    @(foreach ($row in @($table.rows)) {
            $record = [ordered]@{}
            for ($i = 0; $i -lt $columns.Count; $i++) {
                $value = @($row)[$i]
                if ($columns[$i].type -eq 'datetime') { $value = ConvertTo-AhmUtc $value }
                elseif ($columns[$i].type -eq 'bool' -and $value -is [string]) { $value = $value -eq 'true' }
                $record[$columns[$i].name] = $value
            }
            [pscustomobject]$record
        })
}

function Invoke-AhmLogQuery {
    <#
    .SYNOPSIS
    Runs a KQL query on a workspace through Azure Resource Manager and returns the rows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $WorkspaceId,
        [Parameter(Mandatory)] [string] $Query,
        [int] $Hours = 24
    )
    $body = @{ query = $Query; timespan = "PT$($Hours)H" }
    $response = Invoke-AhmArm -Method POST -Path "$($WorkspaceId)/api/query?api-version=$script:AhmLogQueryApiVersion" -Body $body
    ConvertFrom-AhmLogTable $response
}

function Get-AhmConnectionQuery {
    <#
    .SYNOPSIS
    The KQL for failed connections (with the session host when AVD had picked one) and for each host's last
    successful connection, for a set of host names and users.
    #>
    [CmdletBinding()]
    param([string[]] $HostNames = @(), [string[]] $Users = @(), [int] $Hours = 24)
    $hosts = ConvertTo-AhmKqlList $HostNames
    $people = ConvertTo-AhmKqlList $Users
    [pscustomobject]@{
        Errors    = @"
let hosts = $hosts;
let people = $people;
let attempts = WVDConnections
    | where TimeGenerated > ago($($Hours)h)
    | summarize SessionHostName = take_anyif(SessionHostName, isnotempty(SessionHostName)) by CorrelationId;
WVDErrors
| where TimeGenerated > ago($($Hours)h)
| where ActivityType == 'Connection' or tolower(UserName) in (people)
| join kind=leftouter attempts on CorrelationId
| where tolower(SessionHostName) in (hosts) or tolower(UserName) in (people)
| project TimeGenerated, UserName, SessionHostName, ActivityType, CodeSymbolic, Message, ServiceError, Source, CorrelationId
| order by TimeGenerated desc
| take 2000
"@
        Connected = @"
let hosts = $hosts;
let people = $people;
WVDConnections
| where TimeGenerated > ago($($Hours)h)
| where State == 'Connected'
| where tolower(SessionHostName) in (hosts) or tolower(UserName) in (people)
| summarize LastConnected = max(TimeGenerated) by SessionHostName = tolower(SessionHostName), UserName = tolower(UserName)
"@
    }
}

function Get-AhmConnectionActivity {
    <#
    .SYNOPSIS
    Failed connections and last successful connections for the given hosts and users, from the host
    pool's workspace. Returns Status Found / None / NoConnectionLogs / Error with Errors and Connected rows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [string[]] $HostNames = @(),
        [string[]] $Users = @(),
        [int] $Hours = 24,
        $Workspace
    )
    if (-not $Workspace) { $Workspace = Get-AhmPoolWorkspace -HostPool $HostPool }
    $activity = [pscustomobject]@{ Status = $Workspace.Status; Workspace = $Workspace; Message = $Workspace.Message; Hours = $Hours; Errors = @(); Connected = @() }
    if ($Workspace.Status -ne 'Found') { return $activity }
    $queries = Get-AhmConnectionQuery -HostNames $HostNames -Users $Users -Hours $Hours
    try {
        $activity.Errors = @(Invoke-AhmLogQuery -WorkspaceId $Workspace.WorkspaceId -Query $queries.Errors -Hours $Hours)
        $activity.Connected = @(Invoke-AhmLogQuery -WorkspaceId $Workspace.WorkspaceId -Query $queries.Connected -Hours $Hours)
    }
    catch {
        $activity.Status = 'Error'
        $activity.Message = "Connection logs in $($Workspace.Name) could not be read: $($_.Exception.Message)"
    }
    $activity
}

function Get-AhmConnectionSummary {
    <#
    .SYNOPSIS
    One desktop's connection history: its failures (by host, or by the assigned user when AVD had not
    picked a host yet), the last successful connection, and whether the last attempt failed.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Row, [Parameter(Mandatory)] $Activity)
    $hostName = ([string]$Row.HostName).ToLowerInvariant()
    $user = ([string]$Row.AssignedUser).ToLowerInvariant()
    $failures = @($Activity.Errors | Where-Object {
            $h = ([string]$_.SessionHostName).ToLowerInvariant()
            $u = ([string]$_.UserName).ToLowerInvariant()
            ($h -and $h -eq $hostName) -or (-not $h -and $user -and $u -eq $user)
        } | Sort-Object TimeGenerated -Descending)
    $connected = @($Activity.Connected | Where-Object { ([string]$_.SessionHostName).ToLowerInvariant() -eq $hostName } | ForEach-Object LastConnected | Sort-Object -Descending)
    $last = if ($connected) { $connected[0] } else { $null }
    $lastFailure = if ($failures) { $failures[0] } else { $null }
    [pscustomobject]@{
        LastConnected    = $last
        Failures         = $failures
        LastFailure      = $lastFailure
        LastAttemptFailed = [bool]($lastFailure -and (-not $last -or $lastFailure.TimeGenerated -gt $last))
        Hours            = $Activity.Hours
    }
}

function Format-AhmConnectionError {
    param([Parameter(Mandatory)] $Failure)
    $code = if ($Failure.CodeSymbolic) { $Failure.CodeSymbolic } else { 'Error' }
    $text = "$code at $($Failure.TimeGenerated.ToLocalTime().ToString('g'))"
    if ($Failure.Message) { $text += ": $($Failure.Message)" }
    if ($Failure.ServiceError -eq $true) { $text += " This is an Azure-side error; give Microsoft the correlation id $($Failure.CorrelationId)." }
    $text
}

function Get-AhmConnectionFinding {
    [CmdletBinding()]
    param($Summary)
    if (-not $Summary -or -not @($Summary.Failures).Count) { return }
    $count = @($Summary.Failures).Count
    $codes = ($Summary.Failures | Group-Object CodeSymbolic | Sort-Object Count -Descending | ForEach-Object { if ($_.Name) { "$($_.Name) ×$($_.Count)" } else { "unknown ×$($_.Count)" } }) -join ', '
    $last = Format-AhmConnectionError $Summary.LastFailure
    if ($Summary.LastAttemptFailed) {
        $since = if ($Summary.LastConnected) { " The last successful connection was $($Summary.LastConnected.ToLocalTime().ToString('g'))." } else { " No successful connection in the last $($Summary.Hours) hours." }
        New-AhmFinding -Id 'ConnectionFailing' -Detail "The last connection attempt failed: $last ($count failure(s) in $($Summary.Hours) h: $codes).$since"
    }
    else {
        New-AhmFinding -Id 'ConnectionErrorsRecent' -Detail "$count failed connection(s) in the last $($Summary.Hours) h ($codes), but the user connected afterwards. Last: $last"
    }
}

function Add-AhmConnectionResult {
    <#
    .SYNOPSIS
    Applies connection history to rows (fields, text, findings) and recomputes findings and state.
    #>
    [CmdletBinding()]
    param(
        [object[]] $Rows = @(),
        $Activity,
        [Parameter(Mandatory)] [hashtable] $Settings,
        [datetime] $Now = [datetime]::UtcNow
    )
    foreach ($row in $Rows) {
        if (-not $Activity -or $Activity.Status -ne 'Found') {
            $row.Connection = $null
            $row.ConnectionText = ''
            $row.ConnectionSort = [double]-2
            $row.ConnectionFindings = @()
            $row.ConnectionFields = @()
            $row.ConnectionCheckText = if ($Activity -and $Activity.Message) { $Activity.Message } else { 'Not read.' }
            continue
        }
        $summary = Get-AhmConnectionSummary -Row $row -Activity $Activity
        $row.Connection = $summary
        $row.ConnectionFindings = @(Get-AhmConnectionFinding $summary)
        $row.ConnectionText = if ($summary.LastAttemptFailed) { 'Failed' } elseif ($summary.LastConnected) { Format-AhmAge ($Now - $summary.LastConnected) } else { "none in $($Activity.Hours) h" }
        # Failed first, then most recent connection, then hosts nobody connected to.
        $row.ConnectionSort = if ($summary.LastAttemptFailed) { [double]-1 } elseif ($summary.LastConnected) { [double]($Now - $summary.LastConnected).TotalSeconds } else { [double]::MaxValue }
        $row.ConnectionCheckText = "From Log Analytics ($($Activity.Workspace.Name)), last $($Activity.Hours) hours.$(if ($Activity.Message) { " $($Activity.Message)" })"
        $row.ConnectionFields = @(
            [pscustomobject]@{ Label = 'Last connected'; Value = if ($summary.LastConnected) { "$($summary.LastConnected.ToLocalTime().ToString('g')) ($(Format-AhmAge ($Now - $summary.LastConnected)))" } else { "not in the last $($Activity.Hours) h" } }
            [pscustomobject]@{ Label = 'Failures'; Value = "$(@($summary.Failures).Count)" }
            if ($summary.LastFailure) { [pscustomobject]@{ Label = 'Last error'; Value = Format-AhmConnectionError $summary.LastFailure } }
        )
    }
    $deep = @{}
    foreach ($row in $Rows) { if ($row.Deep) { $deep[([string]$row.HostName).ToLowerInvariant()] = $row.Deep } }
    Add-AhmDeepResult -Rows $Rows -DeepResults $deep -Settings $Settings -Now $Now
}

function Update-AhmSnapshotConnections {
    <#
    .SYNOPSIS
    Reads connection history for every row of a snapshot and applies it. Never throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Snapshot, [Parameter(Mandatory)] [hashtable] $Settings, [scriptblock] $ActivityProvider)
    $config = $Settings.LogAnalytics
    if ($config -and $config.Enabled -eq $false) { return }
    $hours = if ($config -and $config.Hours) { [int]$config.Hours } else { 24 }
    try {
        $hostNames = @($Snapshot.Rows | ForEach-Object HostName)
        $users = @($Snapshot.Rows | ForEach-Object AssignedUser | Where-Object { $_ })
        $activity = if ($ActivityProvider) { & $ActivityProvider $Snapshot.HostPool $hostNames $users $hours }
        else { Get-AhmConnectionActivity -HostPool $Snapshot.HostPool -HostNames $hostNames -Users $users -Hours $hours }
    }
    catch {
        $activity = [pscustomobject]@{ Status = 'Error'; Workspace = $null; Message = "Connection logs could not be read: $($_.Exception.Message)"; Hours = $hours; Errors = @(); Connected = @() }
    }
    Add-AhmConnectionResult -Rows $Snapshot.Rows -Activity $activity -Settings $Settings
    $Snapshot.Connections = $activity
    if ($activity.Status -eq 'Error') { $Snapshot.Errors = @($Snapshot.Errors) + $activity.Message }
    $Snapshot.Rows = @($Snapshot.Rows | Sort-Object StateRank, VmName)
}

function Get-AhmUserConnection {
    <#
    .SYNOPSIS
    One user's connection errors (feed, connection, any activity) and last connections in one host pool.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool, [Parameter(Mandatory)] [string] $Upn, [string[]] $HostNames = @(), [int] $Hours = 24)
    Get-AhmConnectionActivity -HostPool $HostPool -HostNames $HostNames -Users @($Upn) -Hours $Hours
}

function Get-AhmLookupConnectionCheck {
    <#
    .SYNOPSIS
    User lookup checks from one pool's connection history for the user.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Activity, [Parameter(Mandatory)] [string] $Upn, [Parameter(Mandatory)] $Pool)
    switch ($Activity.Status) {
        'Found' { }
        'Error' { return New-AhmLookupCheck Info 'Connection logs could not be read' $Activity.Message $Pool.Name }
        default { return New-AhmLookupCheck Info 'No connection logs' $Activity.Message $Pool.Name }
    }
    $user = $Upn.ToLowerInvariant()
    $failures = @($Activity.Errors | Where-Object { ([string]$_.UserName).ToLowerInvariant() -eq $user } | Sort-Object TimeGenerated -Descending)
    $connected = @($Activity.Connected | Where-Object { ([string]$_.UserName).ToLowerInvariant() -eq $user } | Sort-Object LastConnected -Descending)
    $last = if ($connected) { $connected[0].LastConnected } else { $null }
    $lastText = if ($last) { "Last successful connection: $($last.ToLocalTime().ToString('g'))$(if ($connected[0].SessionHostName) { " to $($connected[0].SessionHostName)" })." } else { "No successful connection in the last $($Activity.Hours) hours." }
    if (-not $failures) { return New-AhmLookupCheck OK 'No connection errors' "No failed connections or feed errors in the last $($Activity.Hours) hours. $lastText" $Pool.Name }
    $codes = ($failures | Group-Object CodeSymbolic | Sort-Object Count -Descending | ForEach-Object { "$(if ($_.Name) { $_.Name } else { 'unknown' }) ×$($_.Count)" }) -join ', '
    $detail = "$(Format-AhmConnectionError $failures[0]) ($($failures.Count) error(s) in $($Activity.Hours) h: $codes). $lastText"
    if (-not $last -or $failures[0].TimeGenerated -gt $last) { return New-AhmLookupCheck Warning 'Last connection attempt failed' $detail $Pool.Name }
    New-AhmLookupCheck Info 'Earlier connection errors' $detail $Pool.Name
}
