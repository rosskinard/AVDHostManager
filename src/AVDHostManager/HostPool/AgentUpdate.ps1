# Scheduled agent updates (design Q26): when Azure may update the AVD agent, the side-by-side stack and
# the Geneva monitoring agent on a host pool's session hosts. A host pool setting: up to two 2-hour
# maintenance windows a week, in one time zone or in each VM's local time. "Default" lets Azure update
# whenever it likes. Read and written through the host pool resource; every change is audited.

$script:AhmWvdApiVersion = '2024-04-03'
$script:AhmWeekDays = @('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday')
$script:AhmAgentUpdateAction = 'Microsoft.DesktopVirtualization/hostpools/write'

function New-AhmAgentUpdateSetting {
    <#
    .SYNOPSIS
    The agent update setting in the shape this tool uses. Windows: objects or hashtables with DayOfWeek and Hour.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Default', 'Scheduled')] [string] $Type = 'Default',
        [bool] $UseSessionHostLocalTime,
        [string] $TimeZone,
        [object[]] $Windows = @()
    )
    $list = @(foreach ($window in @($Windows)) {
            if ($null -eq $window) { continue }
            [pscustomobject]@{ DayOfWeek = [string]$window.DayOfWeek; Hour = [int]$window.Hour }
        })
    [pscustomobject]@{
        Type                    = $Type
        UseSessionHostLocalTime = $UseSessionHostLocalTime
        TimeZone                = if ($TimeZone) { $TimeZone } else { '' }
        Windows                 = $list
    }
}

function ConvertFrom-AhmAgentUpdateProperty {
    <#
    .SYNOPSIS
    Reads properties.agentUpdate of a host pool (missing or null means Default).
    #>
    [CmdletBinding()]
    param($AgentUpdate)
    if ($null -eq $AgentUpdate -or [string]$AgentUpdate.type -ne 'Scheduled') {
        return New-AhmAgentUpdateSetting -Type Default
    }
    $windows = @($AgentUpdate.maintenanceWindows | Where-Object { $_ } | ForEach-Object { @{ DayOfWeek = $_.dayOfWeek; Hour = $_.hour } })
    New-AhmAgentUpdateSetting -Type Scheduled -UseSessionHostLocalTime ([bool]$AgentUpdate.useSessionHostLocalTime) `
        -TimeZone ([string]$AgentUpdate.maintenanceWindowTimeZone) -Windows $windows
}

function Format-AhmAgentUpdate {
    <#
    .SYNOPSIS
    One line a person can read, e.g. "Scheduled: Saturday 02:00–04:00, Sunday 02:00–04:00 (Eastern Standard Time)".
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Setting)
    if ($Setting.Type -ne 'Scheduled') { return 'Not scheduled: Azure updates the agent whenever a new version is rolled out.' }
    $windows = @($Setting.Windows | ForEach-Object { '{0} {1:00}:00–{2:00}:00' -f $_.DayOfWeek, $_.Hour, (($_.Hour + 2) % 24) }) -join ', '
    $zone = if ($Setting.UseSessionHostLocalTime) { "each VM's local time" } elseif ($Setting.TimeZone) { $Setting.TimeZone } else { 'no time zone' }
    "Scheduled: $windows ($zone)"
}

function Test-AhmAgentUpdateSetting {
    <#
    .SYNOPSIS
    The reasons Azure would refuse a setting, in plain words. Empty when it is valid.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Setting)
    $problems = [System.Collections.Generic.List[string]]::new()
    if ($Setting.Type -ne 'Scheduled') { return $problems.ToArray() }
    $windows = @($Setting.Windows)
    if ($windows.Count -lt 1) { $problems.Add('Choose at least one maintenance window.') }
    if ($windows.Count -gt 2) { $problems.Add('Azure allows at most two maintenance windows.') }
    foreach ($window in $windows) {
        if ($window.DayOfWeek -notin $script:AhmWeekDays) { $problems.Add("'$($window.DayOfWeek)' is not a day of the week.") }
        if ($window.Hour -lt 0 -or $window.Hour -gt 23) { $problems.Add("The hour must be 0 to 23, not $($window.Hour).") }
    }
    if ($windows.Count -eq 2 -and $windows[0].DayOfWeek -eq $windows[1].DayOfWeek -and $windows[0].Hour -eq $windows[1].Hour) {
        $problems.Add('The two maintenance windows are the same; pick a different day or hour for the second one, or remove it.')
    }
    if (-not $Setting.UseSessionHostLocalTime) {
        if (-not $Setting.TimeZone) { $problems.Add("Choose a time zone, or use each VM's local time.") }
        else {
            try { $null = [System.TimeZoneInfo]::FindSystemTimeZoneById($Setting.TimeZone) }
            catch { $problems.Add("'$($Setting.TimeZone)' is not a Windows time zone id.") }
        }
    }
    $problems.ToArray()
}

function ConvertTo-AhmAgentUpdateBody {
    <#
    .SYNOPSIS
    The PATCH body for the host pool. Only properties.agentUpdate is sent, so nothing else on the pool changes.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Setting)
    $agentUpdate = if ($Setting.Type -eq 'Scheduled') {
        $body = [ordered]@{
            type                    = 'Scheduled'
            useSessionHostLocalTime = [bool]$Setting.UseSessionHostLocalTime
            maintenanceWindows      = @($Setting.Windows | ForEach-Object { [ordered]@{ dayOfWeek = $_.DayOfWeek; hour = [int]$_.Hour } })
        }
        if (-not $Setting.UseSessionHostLocalTime) { $body.maintenanceWindowTimeZone = $Setting.TimeZone }
        $body
    }
    else {
        [ordered]@{ type = 'Default'; useSessionHostLocalTime = $false }
    }
    @{ properties = @{ agentUpdate = $agentUpdate } }
}

function Test-AhmAgentUpdateEqual {
    param([Parameter(Mandatory)] $A, [Parameter(Mandatory)] $B)
    (Format-AhmAgentUpdate $A) -eq (Format-AhmAgentUpdate $B)
}

function Get-AhmAgentUpdate {
    <#
    .SYNOPSIS
    Reads a host pool's scheduled agent update setting from Azure.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool)
    $pool = Invoke-AhmArm -Method GET -Path "$($HostPool.Id)?api-version=$script:AhmWvdApiVersion"
    ConvertFrom-AhmAgentUpdateProperty $pool.properties.agentUpdate
}

function Get-AhmAgentUpdateAccess {
    <#
    .SYNOPSIS
    Whether the operator may change the setting on this pool, and why not.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool, $Access)
    if (-not $HostPool.IsPersonal) { return [pscustomobject]@{ Allowed = $false; Reason = 'Pooled host pools are read-only in this tool.' } }
    if ($Access -and -not (Test-AhmPermission -Permissions $Access.Pool -Action $script:AhmAgentUpdateAction)) {
        return [pscustomobject]@{ Allowed = $false; Reason = "You don't have $script:AhmAgentUpdateAction on this host pool." }
    }
    [pscustomobject]@{ Allowed = $true; Reason = '' }
}

function Get-AhmAgentUpdateNote {
    <#
    .SYNOPSIS
    What the operator should know about the setting for this pool's hosts right now.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Setting, [object[]] $Rows = @())
    $notes = [System.Collections.Generic.List[string]]::new()
    if ($Setting.Type -eq 'Scheduled') {
        $notes.Add('Each window lasts 2 hours. Azure tries in up to four windows, then installs the update anyway; critical updates install at any time.')
        $off = @($Rows | Where-Object { $_.PowerState -and $_.PowerState -ne 'running' })
        if ($off.Count) { $notes.Add("$($off.Count) of $(@($Rows).Count) VMs are not running now. An update can't install on a VM that is off during the window.") }
        if ($Setting.UseSessionHostLocalTime) { $notes.Add("VMs made in the Azure portal use UTC unless their time zone was changed, so 'local time' is often UTC.") }
    }
    else {
        $notes.Add('Without a schedule, Azure may update the agent during working hours, which can briefly disconnect users.')
    }
    $notes.ToArray()
}

function Set-AhmAgentUpdate {
    <#
    .SYNOPSIS
    Changes a host pool's scheduled agent update setting. -DryRun only checks and audits what would change.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [Parameter(Mandatory)] $Setting,
        # The setting as last read; read from Azure when not given.
        $Current,
        [switch] $DryRun,
        [switch] $NoAudit
    )
    $result = { param($Outcome, $Message, $Applied) [pscustomobject]@{ Outcome = $Outcome; Message = $Message; Setting = $Applied } }
    $audit = {
        param($Outcome, $Message, $Before)
        if ($NoAudit) { return }
        Write-AhmAudit -Action 'AgentUpdateWindow' -Target $HostPool.Name -HostPool $HostPool.Id -Outcome $Outcome -Message $Message -DryRun ([bool]$DryRun) `
            -Parameters @{ before = $(if ($Before) { Format-AhmAgentUpdate $Before } else { 'unknown' }); after = (Format-AhmAgentUpdate $Setting) }
    }
    if (-not $HostPool.IsPersonal) { return & $result 'Refused' 'Pooled host pools are read-only in this tool.' $null }
    $problems = @(Test-AhmAgentUpdateSetting $Setting)
    if ($problems) { return & $result 'Invalid' ($problems -join ' ') $null }

    try { if (-not $Current) { $Current = Get-AhmAgentUpdate -HostPool $HostPool } }
    catch { $Current = $null }
    if ($Current -and (Test-AhmAgentUpdateEqual $Current $Setting)) { return & $result 'Unchanged' 'The host pool already has this setting.' $Current }

    $change = if ($Current) { "$(Format-AhmAgentUpdate $Current) → $(Format-AhmAgentUpdate $Setting)" } else { Format-AhmAgentUpdate $Setting }
    if ($DryRun) {
        & $audit 'DryRun' "Would change the agent update setting: $change" $Current
        return & $result 'DryRun' "Dry run: would change $change" $null
    }
    try {
        $null = Invoke-AhmArm -Method PATCH -Path "$($HostPool.Id)?api-version=$script:AhmWvdApiVersion" -Body (ConvertTo-AhmAgentUpdateBody $Setting)
        $applied = Get-AhmAgentUpdate -HostPool $HostPool
    }
    catch {
        & $audit 'Failed' $_.Exception.Message $Current
        return & $result 'Failed' "The setting was not changed: $($_.Exception.Message)" $null
    }
    if (-not (Test-AhmAgentUpdateEqual $applied $Setting)) {
        $message = "Azure accepted the change but now reports: $(Format-AhmAgentUpdate $applied)"
        & $audit 'Failed' $message $Current
        return & $result 'Failed' $message $applied
    }
    & $audit 'Succeeded' "Changed the agent update setting: $change" $Current
    & $result 'Succeeded' "Changed: $change" $applied
}
