# Reports (DESIGN.md §9, Q32): the current filtered grid as CSV for Excel, or as one self-contained HTML
# file (pool summary, counts by state and by issue, problem hosts, every exported host, recent fixes from
# the audit log). Reports hold company data: they are written only where the operator chooses.

function ConvertTo-AhmCsvSafe {
    <#
    .SYNOPSIS
    Stops Excel from treating a cell as a formula (CSV injection): text starting with = + - @ gets a quote.
    #>
    param($Value)
    if ($null -eq $Value) { return '' }
    $text = [string]$Value
    if ($text -match '^[=+\-@\t\r]') { return "'$text" }
    $text
}

function Get-AhmRowFreeGB {
    param($Row)
    if ($Row.Deep -and $Row.Deep.Outcome -eq 'Checked' -and $Row.Deep.Data -and $Row.Deep.Data.disk) {
        $free = $Row.Deep.Data.disk.freeGB
        if ($null -ne $free) { return [math]::Round([double]$free, 1) }
    }
    $null
}

function ConvertTo-AhmReportRow {
    <#
    .SYNOPSIS
    One flat record per host for CSV export. Dates are UTC, ISO 8601.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] $Row)
    process {
        $findings = @($Row.Findings)
        $iso = { param($d) if ($d -is [datetime]) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' } }
        $record = [ordered]@{
            State         = $Row.StateLabel
            VM            = $Row.VmName
            HostName      = $Row.HostName
            HostPool      = $Row.HostPoolName
            AssignedUser  = $Row.AssignedUser
            AvdStatus     = $Row.Status
            Power         = if ($Row.PSObject.Properties['PowerStateLabel']) { $Row.PowerStateLabel } else { $Row.PowerState }
            Sessions      = $Row.SessionCount
            SessionStates = $Row.SessionSummary
            SessionUsers  = $Row.SessionUsers
            DrainMode     = if ($Row.AllowNewSession -eq $false) { 'On' } else { 'Off' }
            FreeGB        = Get-AhmRowFreeGB $Row
            DeepCheckUtc  = & $iso $Row.DeepCheckedAt
            DeepCheckAge  = $Row.DeepAge
            Agent         = $Row.AgentVersion
            Intune        = if ($Row.PSObject.Properties['Intune'] -and $Row.Intune) { $(if ($Row.Intune.Status -eq 'Found') { $Row.Intune.Compliance } else { $Row.Intune.Status }) } else { '' }
            IntuneSyncUtc = if ($Row.PSObject.Properties['Intune'] -and $Row.Intune -and $Row.Intune.LastSync) { $Row.Intune.LastSync.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' }
            IntuneUser    = if ($Row.PSObject.Properties['Intune'] -and $Row.Intune) { $Row.Intune.PrimaryUser } else { '' }
            LastConnectedUtc   = if ($Row.PSObject.Properties['Connection'] -and $Row.Connection) { & $iso $Row.Connection.LastConnected } else { '' }
            ConnectionFailures = if ($Row.PSObject.Properties['Connection'] -and $Row.Connection) { @($Row.Connection.Failures).Count } else { '' }
            LastConnectionError = if ($Row.PSObject.Properties['Connection'] -and $Row.Connection -and $Row.Connection.LastFailure) { Format-AhmConnectionError $Row.Connection.LastFailure } else { '' }
            HeartbeatUtc  = & $iso $Row.LastHeartBeat
            IssueCount    = $findings.Count
            Issues        = $Row.IssueSummary
            IssueIds      = ($findings | ForEach-Object Id) -join ';'
            IssueDetails  = ($findings | ForEach-Object { "$($_.Title): $($_.Detail)" }) -join ' | '
            ResourceGroup = $Row.ResourceGroup
            VmResourceId  = $Row.VmResourceId
        }
        foreach ($key in @($record.Keys)) {
            if ($record[$key] -is [string]) { $record[$key] = ConvertTo-AhmCsvSafe $record[$key] }
        }
        [pscustomobject]$record
    }
}

function Export-AhmCsvReport {
    <#
    .SYNOPSIS
    Writes the rows as CSV (UTF-8 with BOM so Excel reads names correctly).
    #>
    [CmdletBinding()]
    param(
        [object[]] $Rows = @(),
        [Parameter(Mandatory)] [string] $Path
    )
    $records = @($Rows | Where-Object { $_ } | ConvertTo-AhmReportRow)
    if (-not $records) {
        # Still write a header so the file opens as an empty table.
        $header = (ConvertTo-AhmReportRow -Row ([pscustomobject]@{ Findings = @() }) | ConvertTo-Csv -NoTypeInformation)[0]
        [System.IO.File]::WriteAllText($Path, $header + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($true))
        return Get-Item -LiteralPath $Path
    }
    $records | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding utf8BOM
    Get-Item -LiteralPath $Path
}

function Get-AhmRecentRemediation {
    <#
    .SYNOPSIS
    Fixes recorded in the audit log for one host pool in the last -Days days, newest first.
    Deep checks are not fixes and are left out.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [int] $Days = 30,
        [int] $Last = 5000,
        [datetime] $Now = [datetime]::UtcNow
    )
    $since = $Now.AddDays(-$Days)
    foreach ($entry in @(Get-AhmAuditEntry -Last $Last)) {
        if (-not $entry -or $entry.action -eq 'DeepCheck') { continue }
        if ([string]$entry.hostPool -ne [string]$HostPool.Id) { continue }
        $time = ConvertTo-AhmUtc $entry.time
        if (-not $time -or $time -lt $since) { continue }
        $definition = $script:AhmRemediationCatalogue[[string]$entry.action]
        [pscustomobject]@{
            Time     = $time
            Operator = [string]$entry.operator
            Action   = if ($definition) { $definition.Name } else { [string]$entry.action }
            Target   = (([string]$entry.target) -split '\.')[0]
            Outcome  = [string]$entry.outcome
            DryRun   = [bool]$entry.dryRun
            Message  = [string]$entry.message
        }
    }
}

function Get-AhmReportSummary {
    <#
    .SYNOPSIS
    Counts for the report header: states, power, drain, assignment, deep check coverage, issues by type.
    #>
    [CmdletBinding()]
    param([object[]] $Rows = @())
    $rows = @($Rows | Where-Object { $_ })
    $issues = foreach ($group in @($rows | ForEach-Object { $_.Findings } | Where-Object { $_ } | Group-Object Id)) {
        $first = $group.Group[0]
        [pscustomobject]@{
            Id       = $group.Name
            Title    = $first.Title
            Severity = $first.Severity
            Rank     = @{ Critical = 0; Warning = 1; Info = 2 }[[string]$first.Severity]
            Hosts    = @($rows | Where-Object { @($_.Findings).Id -contains $group.Name }).Count
        }
    }
    [pscustomobject]@{
        Total       = $rows.Count
        Critical    = @($rows | Where-Object State -eq 'Critical').Count
        Warning     = @($rows | Where-Object State -eq 'Warning').Count
        QuickOK     = @($rows | Where-Object State -eq 'QuickOK').Count
        Ready       = @($rows | Where-Object State -eq 'Ready').Count
        Running     = @($rows | Where-Object PowerState -eq 'running').Count
        Deallocated = @($rows | Where-Object PowerState -eq 'deallocated').Count
        Drain       = @($rows | Where-Object { $_.AllowNewSession -eq $false }).Count
        Unassigned  = @($rows | Where-Object { -not $_.AssignedUser }).Count
        Sessions    = ($rows | Measure-Object SessionCount -Sum).Sum
        DeepFresh   = @($rows | Where-Object DeepFresh).Count
        Issues      = @($issues | Sort-Object Rank, @{ Expression = 'Hosts'; Descending = $true }, Title)
    }
}

function New-AhmHtmlReport {
    <#
    .SYNOPSIS
    Builds the HTML report as one string: inline CSS, no scripts, no external files, prints cleanly.
    .PARAMETER Rows
    The hosts to list (the grid as filtered). -AllRows is the whole pool, for the pool-wide counts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [object[]] $Rows = @(),
        [object[]] $AllRows = $Rows,
        [object[]] $Remediations = @(),
        [string] $FilterText = '',
        [string] $Operator = '',
        $SnapshotTime,
        [int] $RemediationDays = 30,
        [datetime] $Now = [datetime]::UtcNow
    )
    $e = { param($Value) [System.Net.WebUtility]::HtmlEncode([string]$Value) }
    $local = { param($d) if ($d -is [datetime]) { $d.ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else { '' } }
    $rows = @($Rows | Where-Object { $_ })
    $pool = Get-AhmReportSummary -Rows $AllRows
    $shown = Get-AhmReportSummary -Rows $rows
    $version = if ($ExecutionContext.SessionState.Module) { $ExecutionContext.SessionState.Module.Version } else { '' }
    $sb = [System.Text.StringBuilder]::new()
    $add = { param([string]$Text) $null = $sb.AppendLine($Text) }

    & $add '<!DOCTYPE html>'
    & $add '<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
    & $add "<title>AVD host report - $(& $e $HostPool.Name) - $(& $local $Now)</title>"
    & $add @'
<style>
  :root { color-scheme: light; }
  body { font-family: "Segoe UI", system-ui, sans-serif; font-size: 13px; color: #111827; background: #F4F5F7; margin: 0; }
  header { background: #1F2A44; color: #fff; padding: 18px 28px; }
  header h1 { margin: 0 0 4px; font-size: 21px; font-weight: 600; }
  header p { margin: 2px 0; color: #D0D6E2; }
  main { padding: 18px 28px 32px; }
  section { background: #fff; border: 1px solid #DDE1E6; border-radius: 4px; padding: 14px 18px; margin-bottom: 16px; }
  h2 { font-size: 15px; font-weight: 600; margin: 0 0 10px; }
  .note { color: #6B7280; margin: 0 0 10px; }
  .tiles { display: flex; flex-wrap: wrap; gap: 10px; }
  .tile { border-radius: 4px; padding: 8px 14px; min-width: 110px; background: #E5E7EB; }
  .tile b { display: block; font-size: 22px; font-weight: 600; }
  .badge { display: inline-block; border-radius: 3px; padding: 0 7px; font-size: 12px; background: #E5E7EB; white-space: nowrap; }
  .Critical { background: #F8D3D7; } .Warning { background: #FCEBB6; } .QuickOK { background: #D3ECDD; }
  .Ready { background: #B5DEC5; } .Info { background: #DCE7F7; }
  table { border-collapse: collapse; width: 100%; }
  th { text-align: left; font-weight: 600; color: #374151; border-bottom: 2px solid #DDE1E6; padding: 5px 8px; }
  td { border-bottom: 1px solid #EEF0F3; padding: 5px 8px; vertical-align: top; }
  ul.findings { margin: 0; padding-left: 16px; } ul.findings li { margin: 2px 0; }
  .detail { color: #4B5563; }
  .num { text-align: right; }
  .nw { white-space: nowrap; }
  footer { color: #6B7280; padding: 0 28px 24px; }
  @media print { body { background: #fff; } section { break-inside: avoid; border: none; padding: 0; } header { color: #000; background: none; } header p { color: #374151; } }
</style></head><body>
'@
    & $add '<header>'
    & $add "<h1>$(& $e $HostPool.Name)</h1>"
    & $add "<p>$(& $e $HostPool.ResourceGroup) &middot; $(& $e $HostPool.SubscriptionName) &middot; $(& $e $HostPool.HostPoolType) host pool</p>"
    $by = if ($Operator) { ' by ' + (& $e $Operator) } else { '' }
    $taken = if ($SnapshotTime) { ' Health checked ' + (& $local $SnapshotTime) + '.' } else { '' }
    & $add ('<p>Report made ' + (& $local $Now) + ' (local time)' + $by + '.' + $taken + '</p>')
    & $add '</header><main>'

    # Summary of the whole pool.
    & $add '<section><h2>Host pool summary</h2>'
    & $add "<p class=""note"">All $($pool.Total) session hosts in the pool. Start VM on Connect is $(if ($HostPool.StartVMOnConnect) { 'on' } else { 'off' }).</p>"
    & $add '<div class="tiles">'
    foreach ($tile in @(
            @{ Class = ''; Label = 'Session hosts'; Value = $pool.Total }
            @{ Class = 'Critical'; Label = 'Critical'; Value = $pool.Critical }
            @{ Class = 'Warning'; Label = 'Warning'; Value = $pool.Warning }
            @{ Class = 'QuickOK'; Label = 'OK (quick check)'; Value = $pool.QuickOK }
            @{ Class = 'Ready'; Label = 'Ready'; Value = $pool.Ready }
            @{ Class = ''; Label = 'Running'; Value = $pool.Running }
            @{ Class = ''; Label = 'Deallocated'; Value = $pool.Deallocated }
            @{ Class = ''; Label = 'Sessions'; Value = [int]$pool.Sessions }
            @{ Class = ''; Label = 'Drain mode on'; Value = $pool.Drain }
            @{ Class = ''; Label = 'Unassigned'; Value = $pool.Unassigned }
            @{ Class = ''; Label = 'Deep check < 24 h'; Value = $pool.DeepFresh }
        )) {
        & $add "<div class=""tile $($tile.Class)""><b>$($tile.Value)</b>$(& $e $tile.Label)</div>"
    }
    & $add '</div></section>'

    # Issues by type across the pool.
    & $add '<section><h2>Issues by type</h2>'
    if ($pool.Issues) {
        & $add '<table><thead><tr><th>Severity</th><th>Issue</th><th class="num">Hosts</th></tr></thead><tbody>'
        foreach ($issue in $pool.Issues) {
            & $add "<tr><td><span class=""badge $(& $e $issue.Severity)"">$(& $e $issue.Severity)</span></td><td>$(& $e $issue.Title)</td><td class=""num"">$($issue.Hosts)</td></tr>"
        }
        & $add '</tbody></table>'
    }
    else { & $add '<p class="note">No issues found.</p>' }
    & $add '</section>'

    # Problem hosts in the exported set, with every finding.
    $scope = if ($FilterText) { "Hosts in this report: $($rows.Count) of $($pool.Total) ($(& $e $FilterText))." } else { "Hosts in this report: all $($rows.Count)." }
    $problems = @($rows | Where-Object State -in 'Critical', 'Warning' | Sort-Object StateRank, VmName)
    & $add "<section><h2>Problem hosts ($($problems.Count))</h2><p class=""note"">$scope</p>"
    if ($problems) {
        & $add '<table><thead><tr><th>State</th><th>VM</th><th>Assigned user</th><th>AVD status</th><th>Power</th><th>Sessions</th><th>Issues</th></tr></thead><tbody>'
        foreach ($row in $problems) {
            $items = ($row.Findings | Sort-Object { @{ Critical = 0; Warning = 1; Info = 2 }[[string]$_.Severity] } | ForEach-Object {
                    $severity = & $e $_.Severity
                    $detail = if ($_.Detail) { '<br><span class="detail">' + (& $e $_.Detail) + '</span>' } else { '' }
                    '<li><span class="badge ' + $severity + '">' + $severity + '</span> ' + (& $e $_.Title) + $detail + '</li>'
                }) -join ''
            & $add "<tr><td><span class=""badge $(& $e $row.State)"">$(& $e $row.StateLabel)</span></td><td class=""nw"">$(& $e $row.VmName)</td><td>$(& $e $row.AssignedUser)</td><td>$(& $e $row.Status)</td><td>$(& $e $(if ($row.PSObject.Properties['PowerStateLabel']) { $row.PowerStateLabel } else { $row.PowerState }))</td><td>$(& $e $row.SessionSummary)</td><td><ul class=""findings"">$items</ul></td></tr>"
        }
        & $add '</tbody></table>'
    }
    else { & $add '<p class="note">None of the hosts in this report has a critical or warning issue.</p>' }
    & $add '</section>'

    # Every exported host, compact.
    & $add "<section><h2>All hosts in this report ($($rows.Count))</h2>"
    & $add '<table><thead><tr><th>State</th><th>VM</th><th>Assigned user</th><th>AVD status</th><th>Power</th><th>Sessions</th><th>Drain</th><th class="num">C: free</th><th>Deep check</th><th>Intune</th><th>Last connection</th><th>Agent</th><th>Issues</th></tr></thead><tbody>'
    foreach ($row in @($rows | Sort-Object StateRank, VmName)) {
        & $add "<tr><td><span class=""badge $(& $e $row.State)"">$(& $e $row.StateLabel)</span></td><td class=""nw"">$(& $e $row.VmName)</td><td>$(& $e $row.AssignedUser)</td><td>$(& $e $row.Status)</td><td>$(& $e $(if ($row.PSObject.Properties['PowerStateLabel']) { $row.PowerStateLabel } else { $row.PowerState }))</td><td>$(& $e $row.SessionSummary)</td><td>$(& $e $row.Drain)</td><td class=""num"">$(& $e $row.DiskText)</td><td>$(& $e $row.DeepAge)</td><td class=nw>$(& $e $(if ($row.PSObject.Properties['IntuneText']) { $row.IntuneText }))</td><td class=""nw"">$(& $e $(if ($row.PSObject.Properties['ConnectionText']) { $row.ConnectionText }))</td><td>$(& $e $row.AgentVersion)</td><td>$(& $e $row.IssueSummary)</td></tr>"
    }
    & $add '</tbody></table></section>'

    # Recent fixes from this computer's audit log.
    $fixes = @($Remediations | Where-Object { $_ } | Sort-Object Time -Descending)
    & $add "<section><h2>Recent fixes ($($fixes.Count))</h2>"
    & $add "<p class=""note"">From the audit log on this computer, last $RemediationDays days. Fixes run by other operators are in their own logs.</p>"
    if ($fixes) {
        & $add '<table><thead><tr><th>Time</th><th>Operator</th><th>Fix</th><th>VM</th><th>Outcome</th><th>Message</th></tr></thead><tbody>'
        foreach ($fix in $fixes) {
            $outcome = if ($fix.DryRun) { "$($fix.Outcome) (dry run)" } else { $fix.Outcome }
            $class = switch ($fix.Outcome) { 'Succeeded' { 'QuickOK' } 'Failed' { 'Critical' } 'Skipped' { 'Warning' } default { 'Info' } }
            & $add "<tr><td>$(& $local $fix.Time)</td><td>$(& $e $fix.Operator)</td><td>$(& $e $fix.Action)</td><td>$(& $e $fix.Target)</td><td><span class=""badge $class"">$(& $e $outcome)</span></td><td>$(& $e $fix.Message)</td></tr>"
        }
        & $add '</tbody></table>'
    }
    else { & $add '<p class="note">No fixes recorded.</p>' }
    & $add '</section></main>'
    & $add "<footer>Made by AVD Host Manager $version. This report contains names of users and machines in your organization: share it only inside it.</footer>"
    & $add '</body></html>'
    $sb.ToString()
}

function Export-AhmReport {
    <#
    .SYNOPSIS
    Writes a CSV or HTML report (chosen by the file extension) for the given rows. Returns the file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [object[]] $Rows = @(),
        [object[]] $AllRows = $Rows,
        [Parameter(Mandatory)] [string] $Path,
        [string] $FilterText = '',
        [string] $Operator = '',
        $SnapshotTime,
        [hashtable] $Settings = (Get-AhmSettings),
        # Demo mode: no audit log is read.
        [switch] $NoAudit,
        [datetime] $Now = [datetime]::UtcNow
    )
    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    if ([IO.Path]::GetExtension($Path) -eq '.csv') { return Export-AhmCsvReport -Rows $Rows -Path $Path }

    $days = if ($Settings.Reports -and $Settings.Reports.RemediationDays) { [int]$Settings.Reports.RemediationDays } else { 30 }
    $fixes = @()
    if (-not $NoAudit) {
        try { $fixes = @(Get-AhmRecentRemediation -HostPool $HostPool -Days $days -Now $Now) }
        catch { Write-Warning "The audit log could not be read for the report: $($_.Exception.Message)" }
    }
    $html = New-AhmHtmlReport -HostPool $HostPool -Rows $Rows -AllRows $AllRows -Remediations $fixes -FilterText $FilterText `
        -Operator $Operator -SnapshotTime $SnapshotTime -RemediationDays $days -Now $Now
    [System.IO.File]::WriteAllText($Path, $html, [System.Text.UTF8Encoding]::new($false))
    Get-Item -LiteralPath $Path
}
