# Deep tier (DESIGN.md §4.1): looks inside each VM with a read-only Run Command (RemoteScripts/
# Get-DeepHealth.ps1) and reads the VM's instance view for the Azure VM agent and extensions.
# Results are cached per host pool so they survive a refresh or a restart of the tool; a result older
# than DeepScan.StaleHours still shows its findings but no longer makes a host "Ready".

# --- Running the check ------------------------------------------------------------------------------

function Get-AhmVmInstanceView {
    <#
    .SYNOPSIS
    Power state, Azure VM agent status and failed extensions from the VM's instance view.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $VmResourceId)
    $vm = Invoke-AhmArm -Method GET -Path "$($VmResourceId)?`$expand=instanceView&api-version=$script:AhmComputeApiVersion"
    $view = $vm.properties.instanceView
    $power = @($view.statuses | Where-Object { $_.code -like 'PowerState/*' })[0].code
    $agentStatus = @($view.vmAgent.statuses)[0]
    $extensionErrors = foreach ($extension in @($view.extensions)) {
        $bad = @($extension.statuses | Where-Object { $_.level -eq 'Error' -or $_.code -like '*/failed*' })[0]
        if ($bad) {
            $text = if ($bad.message) { ([string]$bad.message -replace '\s+', ' ').Trim() } else { [string]$bad.displayStatus }
            if ($text.Length -gt 200) { $text = $text.Substring(0, 200) + '…' }
            "$($extension.name): $text"
        }
    }
    [pscustomobject]@{
        PowerState      = if ($power) { $power -replace '^PowerState/', '' } else { 'unknown' }
        Location        = [string]$vm.location
        VmAgent         = if ($agentStatus) { [string]$agentStatus.displayStatus } else { $null }
        VmAgentMessage  = if ($agentStatus) { [string]$agentStatus.message } else { '' }
        ExtensionErrors = @($extensionErrors)
    }
}

function New-AhmDeepResult {
    param($Row)
    [pscustomobject]@{
        HostName        = [string]$Row.HostName
        VmName          = [string]$Row.VmName
        CheckedAt       = [datetime]::UtcNow
        Outcome         = 'Failed'      # Checked, Failed, Skipped, NoPermission
        Message         = ''
        PowerState      = $null
        VmAgent         = $null
        VmAgentMessage  = ''
        ExtensionErrors = @()
        Data            = $null
    }
}

function Invoke-AhmDeepCheck {
    <#
    .SYNOPSIS
    Runs the deep check on one session host's VM and returns the raw result (no findings yet).
    Changes nothing on the VM. A VM that is not running is skipped, not started.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Row,
        $HostPool,
        [hashtable] $Settings = (Get-AhmSettings)
    )
    $result = New-AhmDeepResult -Row $Row
    $vmId = if ($Row.VmResourceId) { [string]$Row.VmResourceId } else { [string]$Row.ResourceId }
    try {
        if (-not $vmId) { throw 'The session host has no VM resource id.' }
        $view = Get-AhmVmInstanceView -VmResourceId $vmId
        $result.PowerState = $view.PowerState
        $result.VmAgent = $view.VmAgent
        $result.VmAgentMessage = $view.VmAgentMessage
        $result.ExtensionErrors = $view.ExtensionErrors
        if ($view.PowerState -ne 'running') {
            $result.Outcome = 'Skipped'
            $result.Message = "The VM is $($view.PowerState); the deep check only runs on running VMs."
        }
        elseif ($view.VmAgent -and $view.VmAgent -ne 'Ready') {
            $result.Message = "The Azure VM agent reports '$($view.VmAgent)', so Run Command cannot reach the VM."
        }
        else {
            $timeout = if ($Settings.DeepScan.TimeoutSeconds) { [int]$Settings.DeepScan.TimeoutSeconds } else { 600 }
            $script = Invoke-AhmRunCommand -VmResourceId $vmId -ScriptName 'Get-DeepHealth' -TimeoutSeconds $timeout
            if ($script.Data) {
                $result.Outcome = 'Checked'
                $result.Data = $script.Data
                $result.Message = $script.Message
            }
            else { $result.Message = $script.Message }
        }
    }
    catch {
        $message = $_.Exception.Message
        if ($message -match 'AuthorizationFailed|\b403\b') {
            $result.Outcome = 'NoPermission'
            $result.Message = "You don't have permission to run the deep check on this VM: $message"
        }
        else { $result.Message = "The deep check failed: $message" }
    }
    $result.CheckedAt = [datetime]::UtcNow
    try {
        $poolId = if ($HostPool) { [string]$HostPool.Id } else { '' }
        Write-AhmAudit -Action 'DeepCheck' -Target $Row.HostName -HostPool $poolId -Outcome $result.Outcome -Message $result.Message -DryRun $false
    }
    catch { Write-Warning "The audit entry was not written: $($_.Exception.Message)" }
    $result
}

function Invoke-AhmDeepScan {
    <#
    .SYNOPSIS
    Runs the deep check on many hosts in parallel, saves the results to the cache and returns them.
    -Progress (synchronized hashtable) gets Total, Done and a Results queue the GUI drains as hosts finish.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Rows,
        $HostPool,
        [hashtable] $Settings = (Get-AhmSettings),
        [int] $ThrottleLimit = 20,
        [hashtable] $Progress
    )
    if ($Progress) {
        $Progress.Total = $Rows.Count
        $Progress.Done = 0
        if (-not $Progress.Results) { $Progress.Results = [System.Collections.Concurrent.ConcurrentQueue[object]]::new() }
    }
    $results = if ($Rows.Count -le 1 -or $ThrottleLimit -le 1) {
        foreach ($row in $Rows) {
            $result = Invoke-AhmDeepCheck -Row $row -HostPool $HostPool -Settings $Settings
            if ($Progress) { $Progress.Results.Enqueue($result); $Progress.Done++ }
            $result
        }
    }
    else {
        $modulePath = Join-Path $script:ModuleRoot 'AVDHostManager.psd1'
        $Rows | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            Import-Module $using:modulePath
            $result = Invoke-AhmDeepCheck -Row $_ -HostPool $using:HostPool -Settings $using:Settings
            $progress = $using:Progress
            if ($progress) {
                $progress.Results.Enqueue($result)
                [System.Threading.Monitor]::Enter($progress.SyncRoot)
                try { $progress.Done++ } finally { [System.Threading.Monitor]::Exit($progress.SyncRoot) }
            }
            $result
        }
    }
    $results = @($results)
    if ($HostPool) {
        try { Save-AhmDeepCache -HostPool $HostPool -Results $results }
        catch { Write-Warning "Deep check results were not cached: $($_.Exception.Message)" }
    }
    $results
}

# --- Cache ------------------------------------------------------------------------------------------------

function Get-AhmCacheFolder {
    [CmdletBinding()]
    param()
    if ($env:AHM_CACHE_PATH) { return $env:AHM_CACHE_PATH }
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }
    Join-Path $base 'AVDHostManager/cache'
}

function Get-AhmDeepCachePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool)
    $bytes = [Text.Encoding]::UTF8.GetBytes(([string]$HostPool.Id).ToLowerInvariant())
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).Substring(0, 16).ToLowerInvariant()
    Join-Path (Get-AhmCacheFolder) "deep-$hash.json"
}

function ConvertFrom-AhmCachedDeepResult {
    param($Item)
    [pscustomobject]@{
        HostName        = [string]$Item.HostName
        VmName          = [string]$Item.VmName
        CheckedAt       = ConvertTo-AhmUtc $Item.CheckedAt
        Outcome         = [string]$Item.Outcome
        Message         = [string]$Item.Message
        PowerState      = $Item.PowerState
        VmAgent         = $Item.VmAgent
        VmAgentMessage  = [string]$Item.VmAgentMessage
        ExtensionErrors = @($Item.ExtensionErrors | Where-Object { $_ })
        Data            = $Item.Data
    }
}

function Read-AhmDeepCache {
    <#
    .SYNOPSIS
    Cached deep results for a host pool, keyed by lower-case host name.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $HostPool)
    $map = @{}
    $path = Get-AhmDeepCachePath -HostPool $HostPool
    if (-not (Test-Path -LiteralPath $path)) { return $map }
    try {
        $items = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -Depth 20 -ErrorAction Stop
        foreach ($item in @($items.Results)) {
            if ($item.HostName) { $map[([string]$item.HostName).ToLowerInvariant()] = ConvertFrom-AhmCachedDeepResult $item }
        }
    }
    catch { Write-Warning "The deep check cache '$path' could not be read: $($_.Exception.Message)" }
    $map
}

function Merge-AhmDeepResult {
    <#
    .SYNOPSIS
    Adds new results to a map of results. A skipped check (VM off, no permission) never replaces an
    earlier real result: it only fills a gap.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Map,
        [object[]] $Results = @()
    )
    foreach ($result in $Results) {
        if (-not $result -or -not $result.HostName) { continue }
        $key = $result.HostName.ToLowerInvariant()
        $real = $result.Outcome -in 'Checked', 'Failed'
        if ($real -or -not $Map.ContainsKey($key)) { $Map[$key] = $result }
    }
    $Map
}

function Save-AhmDeepCache {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [object[]] $Results = @()
    )
    $path = Get-AhmDeepCachePath -HostPool $HostPool
    $folder = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    $mutex = [System.Threading.Mutex]::new($false, 'Local\AVDHostManager-DeepCache')
    $null = $mutex.WaitOne(10000)
    try {
        $map = Read-AhmDeepCache -HostPool $HostPool
        $real = @($Results | Where-Object { $_ -and $_.Outcome -in 'Checked', 'Failed' })
        $null = Merge-AhmDeepResult -Map $map -Results $real
        $document = [ordered]@{
            HostPool = [string]$HostPool.Id
            SavedAt  = [datetime]::UtcNow.ToString('o')
            Results  = @($map.Values | Where-Object Outcome -in 'Checked', 'Failed' | ForEach-Object {
                    $copy = $_.PSObject.Copy()
                    $copy.CheckedAt = ([datetime]$_.CheckedAt).ToUniversalTime().ToString('o')
                    $copy
                })
        }
        $document | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8
    }
    finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
}

# --- Findings -----------------------------------------------------------------------------------------------

function Get-AhmMostCommonVersion {
    <#
    .SYNOPSIS
    The version most items have (highest wins a tie), or $null.
    #>
    [CmdletBinding()]
    param([object[]] $Versions = @())
    $parsed = foreach ($value in $Versions) {
        $v = $null
        if ([version]::TryParse([string]$value, [ref]$v)) { $v }
    }
    if (-not $parsed) { return $null }
    $parsed | Group-Object { $_.ToString() } |
        Sort-Object @{ Expression = 'Count'; Descending = $true }, @{ Expression = { [version]$_.Name }; Descending = $true } |
        Select-Object -First 1 | ForEach-Object { [version]$_.Name }
}

function Get-AhmDeepFinding {
    <#
    .SYNOPSIS
    Turns one deep result into findings for its row.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Deep,
        [Parameter(Mandatory)] $Row,
        [Parameter(Mandatory)] [hashtable] $Settings,
        [version] $PoolOsVersion,
        [datetime] $Now = [datetime]::UtcNow
    )
    $findings = [System.Collections.Generic.List[object]]::new()
    $add = {
        param([string]$Id, [string]$Detail)
        foreach ($f in $findings) { if ($f.Id -eq $Id) { $f.Detail = "$($f.Detail) $Detail".Trim(); return } }
        $findings.Add((New-AhmFinding -Id $Id -Detail $Detail))
    }

    if ($Deep.Outcome -in 'Skipped', 'NoPermission') { return @() }
    foreach ($text in @($Deep.ExtensionErrors)) { if ($text) { & $add 'ExtensionFailed' "$text." } }
    if ($Deep.Outcome -ne 'Checked') {
        if ($Deep.VmAgent -and $Deep.VmAgent -ne 'Ready') {
            $detail = "The Azure VM agent reports '$($Deep.VmAgent)'"
            if ($Deep.VmAgentMessage) { $detail += ": $($Deep.VmAgentMessage)" }
            & $add 'VmAgentNotReady' "$detail. Run Command and extensions cannot work until it is ready."
        }
        else { & $add 'DeepCheckFailed' $Deep.Message }
        return $findings.ToArray()
    }

    $data = $Deep.Data
    $t = $Settings.Thresholds

    # Disk
    if ($data.disk -and $data.disk.sizeGB -gt 0) {
        $free = [double]$data.disk.freeGB
        $percent = [math]::Round(100 * $free / [double]$data.disk.sizeGB, 1)
        $text = "C: has $free GB free of $($data.disk.sizeGB) GB ($percent%)."
        if ($percent -lt $t.DiskCriticalPercent -or $free -lt $t.DiskCriticalGB) { & $add 'DiskCritical' $text }
        elseif ($percent -lt $t.DiskWarnPercent -or $free -lt $t.DiskWarnGB) { & $add 'DiskLow' $text }
    }

    # Restart, updates, build
    if ($data.reboot.pending) {
        $why = (@($data.reboot.reasons) -join ', ')
        $boot = ConvertTo-AhmUtc $data.os.bootUtc
        $up = if ($boot) { " Up for $([math]::Floor(($Now - $boot).TotalDays)) day(s)." } else { '' }
        & $add 'PendingReboot' "Windows is waiting for a restart ($why).$up"
    }
    if ([int]$data.updates.failed -gt 0) {
        # Each failure as "KB12345 Name of the update — 0xHRESULT: description", so the operator sees
        # which update, by number and name, and why, without opening the VM.
        $list = (@($data.updates.failures) | Where-Object { $_ } | ForEach-Object {
                $kb = if ($_.kb) { "$($_.kb) " } else { '' }
                $text = Get-AhmWindowsUpdateErrorText -HResult $_.hresult -Description $_.description
                $why = if ($text) { ": $($text.TrimEnd('.'))" } else { '' }
                "$kb$($_.name) — $($_.hresult)$why"
            }) -join '; '
        & $add 'UpdatesFailing' "$($data.updates.failed) update(s) failed in the last 30 days and have not installed since: $list."
    }
    if ([int]$data.updates.pending -gt 0) {
        & $add 'UpdatesPending' "$($data.updates.pending) update(s) are available but not yet installed."
    }
    $osVersion = $null
    if ($PoolOsVersion -and [version]::TryParse([string]$data.os.version, [ref]$osVersion) -and $osVersion -lt $PoolOsVersion) {
        & $add 'OsBuildBehind' "Windows $osVersion; most checked hosts in this pool run $PoolOsVersion."
    }

    # Intune
    if ($data.intune) {
        if (-not $data.intune.enrolled) { & $add 'IntuneNotEnrolled' 'No Intune (MDM) enrollment was found on the VM, so Intune does not patch it.' }
        elseif ($data.intune.ime -eq 'Stopped') { & $add 'IntuneAgentStopped' 'The Intune Management Extension service is stopped.' }
    }

    # AVD agent
    if ($data.agent) {
        $down = @(
            if ($data.agent.bootLoader -ne 'Running') { "RDAgentBootLoader is $($data.agent.bootLoader)" }
            if ($data.agent.agent -ne 'Running') { "RDAgent is $($data.agent.agent)" }
        )
        if ($down) { & $add 'AgentServiceDown' (($down -join '; ') + '.') }
        if ($data.agent.registered -eq $false) { & $add 'AgentNotRegistered' 'The agent''s registry says the VM is not registered with the host pool (IsRegistered = 0).' }
        if ([int]$data.agent.msiFailures -gt 0) {
            $last = if ($data.agent.msiLast) { " Latest: $($data.agent.msiLast)" } else { '' }
            & $add 'AgentInstallErrors' "$($data.agent.msiFailures) failed AVD agent or SxS installer run(s) in the last 7 days.$last"
        }
    }

    # SxS listener
    if ($data.sxs -and $data.sxs.listening -eq $false) { & $add 'SxSListenerNotReady' 'qwinsta on the VM shows no rdp-sxs listener in the Listen state.' }

    # Join
    if ($data.join) {
        if (-not $data.join.entra -and -not $data.join.domain) { & $add 'DomainJoin' 'dsregcmd shows the VM is joined to neither AD DS nor Entra ID.' }
        elseif ($data.join.domain -and $data.join.secureChannel -eq $false) {
            $extra = if ($data.join.channelError) { " ($($data.join.channelError))" } else { '' }
            & $add 'DomainJoin' "The secure channel to $($data.join.name) is broken$extra."
        }
    }

    # Stuck sessions: AVD lists a session the VM has no logon for. Only compared when the deep check is
    # recent, and only for sessions AVD already had when the check ran (session ids match Windows' ids).
    $age = $Now - $Deep.CheckedAt
    if ($Row.PowerState -eq 'running' -and $age.TotalMinutes -le 15 -and $null -ne $data.logons) {
        $ids = @($data.logons | ForEach-Object { [string]$_.id })
        foreach ($session in @($Row.Sessions)) {
            if (-not $session -or ($session.CreateTime -and $session.CreateTime -gt $Deep.CheckedAt)) { continue }
            if ([string]$session.SessionId -notin $ids) {
                & $add 'StuckSession' "AVD lists session $($session.SessionId) for $($session.User) ($($session.State)), but the VM has no such logon."
            }
        }
    }
    $findings.ToArray()
}

function Format-AhmAge {
    param([timespan] $Age)
    if ($Age.TotalMinutes -lt 1) { return 'just now' }
    if ($Age.TotalMinutes -lt 60) { return "$([math]::Floor($Age.TotalMinutes)) min ago" }
    if ($Age.TotalHours -lt 48) { return "$([math]::Floor($Age.TotalHours)) h ago" }
    "$([math]::Floor($Age.TotalDays)) days ago"
}

function Format-AhmUptime {
    <#
    .SYNOPSIS
    How long the VM has been up since its last boot, as shown in the grid's Uptime column.
    #>
    param([timespan] $Uptime)
    if ($Uptime.TotalMinutes -lt 1) { return 'just booted' }
    if ($Uptime.TotalHours -lt 1) { return "$([math]::Floor($Uptime.TotalMinutes))m" }
    if ($Uptime.TotalDays -lt 1) { return "$([math]::Floor($Uptime.TotalHours))h $([math]::Floor($Uptime.TotalMinutes % 60))m" }
    "$([math]::Floor($Uptime.TotalDays))d $([math]::Floor($Uptime.TotalHours % 24))h"
}

function Get-AhmDeepField {
    param($Deep, [datetime] $Now)
    $fields = [System.Collections.Generic.List[object]]::new()
    $field = { param($Label, $Value) if ($null -ne $Value -and "$Value" -ne '') { $fields.Add([pscustomobject]@{ Label = $Label; Value = [string]$Value }) } }
    $data = $Deep.Data
    if ($data) {
        if ($data.disk) {
            $percent = if ($data.disk.sizeGB) { [math]::Round(100 * $data.disk.freeGB / $data.disk.sizeGB) } else { '?' }
            & $field 'C: free' "$($data.disk.freeGB) GB of $($data.disk.sizeGB) GB ($percent%)"
        }
        if ($data.reboot) { & $field 'Restart pending' $(if ($data.reboot.pending) { 'Yes: ' + (@($data.reboot.reasons) -join ', ') } else { 'No' }) }
        if ($data.os) {
            & $field 'Windows' "$($data.os.name) $($data.os.version)".Trim()
            $boot = ConvertTo-AhmUtc $data.os.bootUtc
            if ($boot) { & $field 'Last boot' "$($boot.ToLocalTime().ToString('g')) ($(Format-AhmAge ($Now - $boot)))" }
        }
        if ($data.updates) {
            $last = ConvertTo-AhmUtc $data.updates.lastInstallUtc
            & $field 'Last update' $(if ($last) { "$($last.ToLocalTime().ToString('d')) ($(Format-AhmAge ($Now - $last)))" } else { 'none in history' })
            if ([int]$data.updates.failed) { & $field 'Failed updates' "$($data.updates.failed)" }
        }
        if ($data.intune) { & $field 'Intune' "$(if ($data.intune.enrolled) { 'Enrolled' } else { 'Not enrolled' }); extension $($data.intune.ime)" }
        if ($data.agent) {
            & $field 'Agent services' "Boot loader $($data.agent.bootLoader), agent $($data.agent.agent)"
            if ($null -ne $data.agent.registered) { & $field 'Agent registered' $(if ($data.agent.registered) { 'Yes' } else { 'No' }) }
            if ([int]$data.agent.errors24h) { & $field 'Agent errors (24 h)' "$($data.agent.errors24h): $($data.agent.lastError)" }
        }
        if ($data.sxs) { & $field 'SxS listener' $(if ($data.sxs.listening) { 'Listening' } else { 'Not listening' }) }
        if ($data.join) {
            $join = @(if ($data.join.domain) { "AD DS ($($data.join.name))" }; if ($data.join.entra) { 'Entra ID' })
            $text = if ($join) { $join -join ' + ' } else { 'Not joined' }
            if ($data.join.domain) { $text += "; secure channel $(if ($data.join.secureChannel) { 'OK' } else { 'broken' })" }
            & $field 'Join' $text
        }
        if ($null -ne $data.logons) {
            $logons = @($data.logons | ForEach-Object { "$($_.user) (session $($_.id), $($_.state))" })
            & $field 'Logons on VM' $(if ($logons) { $logons -join ', ' } else { 'None' })
        }
        if (@($data.errors).Count) { & $field 'Not read' (@($data.errors) -join '; ') }
    }
    if ($Deep.VmAgent) { & $field 'Azure VM agent' $Deep.VmAgent }
    $fields.ToArray()
}

function Add-AhmDeepResult {
    <#
    .SYNOPSIS
    Applies deep results to rows: merges deep findings with the quick ones, fills the deep detail fields
    and recomputes each row's state. Safe to call again with a newer map. Pass every row of the pool so
    the pool's usual Windows build can be worked out.
    #>
    [CmdletBinding()]
    param(
        [object[]] $Rows = @(),
        [hashtable] $DeepResults = @{},
        [Parameter(Mandatory)] [hashtable] $Settings,
        [datetime] $Now = [datetime]::UtcNow
    )
    $staleHours = if ($Settings.DeepScan.StaleHours) { [double]$Settings.DeepScan.StaleHours } else { 24 }
    $checked = @($Rows | ForEach-Object { $DeepResults[([string]$_.HostName).ToLowerInvariant()] } | Where-Object { $_ -and $_.Outcome -eq 'Checked' })
    $poolOs = if ($checked.Count -ge 3) { Get-AhmMostCommonVersion -Versions @($checked | ForEach-Object { $_.Data.os.version }) } else { $null }

    foreach ($row in $Rows) {
        $deep = $DeepResults[([string]$row.HostName).ToLowerInvariant()]
        $row.Deep = $deep
        # Quick and Intune findings both come from outside the VM; deep findings are merged into them.
        $quick = @($row.QuickFindings)
        if ($row.PSObject.Properties['IntuneFindings']) { $quick += @($row.IntuneFindings) }
        if ($row.PSObject.Properties['ConnectionFindings']) { $quick += @($row.ConnectionFindings) }
        if (-not $deep) {
            $row.Findings = $quick
            $row.DeepFresh = $false; $row.DeepCheckedAt = $null; $row.DeepAge = ''; $row.DiskText = ''; $row.UptimeText = ''; $row.DeepFields = @()
            $row.DiskSort = [double]-1; $row.UptimeSort = [double]-1; $row.DeepSort = [double]-1
            $row.DeepCheckText = 'Not run yet. Use "Deep check…" to look inside the VM (disk, updates, agent, logons, join).'
            Update-AhmRowState -Row $row
            continue
        }

        $deepFindings = @(Get-AhmDeepFinding -Deep $deep -Row $row -Settings $Settings -PoolOsVersion $poolOs -Now $Now)
        $merged = [System.Collections.Generic.List[object]]::new()
        foreach ($finding in $quick) {
            $same = @($deepFindings | Where-Object Id -eq $finding.Id)[0]
            if ($same) {
                $copy = $finding.PSObject.Copy()
                $copy.Detail = "$($finding.Detail) $($same.Detail)".Trim()
                $merged.Add($copy)
            }
            else { $merged.Add($finding) }
        }
        foreach ($finding in $deepFindings) { if ($finding.Id -notin $quick.Id) { $merged.Add($finding) } }
        $row.Findings = $merged.ToArray()

        $age = $Now - $deep.CheckedAt
        $row.DeepCheckedAt = $deep.CheckedAt
        # A deep check reads the VM itself, so it is a fresher "last checked" than whatever quick
        # refresh set LastCheckedAt to, if it happened more recently than that.
        if (-not $row.LastCheckedAt -or $deep.CheckedAt -gt $row.LastCheckedAt) {
            $row.LastCheckedAt = $deep.CheckedAt
            $field = @($row.DetailFields | Where-Object Label -eq 'Last checked')[0]
            if ($field) { $field.Value = $deep.CheckedAt.ToLocalTime().ToString('g') }
        }
        $row.DeepAge = Format-AhmAge $age
        $row.DeepFresh = $deep.Outcome -eq 'Checked' -and $age.TotalHours -lt $staleHours
        $row.DiskText = if ($deep.Data.disk.sizeGB) { "$([math]::Round([double]$deep.Data.disk.freeGB)) GB ($([math]::Round(100 * $deep.Data.disk.freeGB / $deep.Data.disk.sizeGB))%)" } else { '' }
        $boot = ConvertTo-AhmUtc $deep.Data.os.bootUtc
        $row.UptimeText = if ($boot) { Format-AhmUptime ($Now - $boot) } else { '' }
        $row.DiskSort = if ($deep.Data.disk.sizeGB) { [double]$deep.Data.disk.freeGB } else { [double]-1 }
        $row.UptimeSort = if ($boot) { [double]($Now - $boot).TotalSeconds } else { [double]-1 }
        $row.DeepSort = [double]$age.TotalSeconds
        $when = "$($deep.CheckedAt.ToLocalTime().ToString('g')) ($($row.DeepAge))"
        $row.DeepCheckText = switch ($deep.Outcome) {
            'Checked' { if ($row.DeepFresh) { "Checked $when." } else { "Checked $when — older than $staleHours hours, run it again." } }
            'Skipped' { "Not run: $($deep.Message)" }
            'NoPermission' { $deep.Message }
            default { "Failed $($when): $($deep.Message)" }
        }
        $row.DeepFields = @(Get-AhmDeepField -Deep $deep -Now $Now)
        Update-AhmRowState -Row $row
    }
}

# --- Windows Update error codes -------------------------------------------------------------------
# The VM describes a failed update with Marshal.GetExceptionForHR, which knows only general Windows
# codes: for most Windows Update codes (0x8024xxxx) it gives "Exception from HRESULT: 0x8024...", which
# tells the operator nothing. These are the codes seen most often on session hosts, in plain words.
$script:AhmWindowsUpdateErrors = @{
    '0x80070002' = 'A file the update needed was missing, often a damaged download.'
    '0x80070005' = 'Access was denied.'
    '0x8007000E' = 'Not enough memory to finish.'
    '0x80070070' = 'Not enough disk space.'
    '0x800705B4' = 'The operation timed out.'
    '0x80070643' = 'The update''s installer failed (common with .NET and Defender updates; a restart and retry usually works).'
    '0x80070BC2' = 'Installed, but a restart is needed to finish.'
    '0x80070BC9' = 'A restart from an earlier install has to happen first.'
    '0x80073712' = 'The Windows component store is damaged (DISM /RestoreHealth usually repairs it).'
    '0x800F081F' = 'Source files the update needed could not be found.'
    '0x800F0831' = 'Files from an earlier update are missing from the component store.'
    '0x800F0922' = 'The update could not finish installing (often a full System Reserved partition or a blocked connection).'
    '0x8024000B' = 'The operation was cancelled.'
    '0x80240016' = 'Another install was running or a restart was pending.'
    '0x80240017' = 'The update does not apply to this computer.'
    '0x8024001E' = 'The Windows Update service stopped, or Windows was shutting down.'
    '0x80240022' = 'Every update in the operation failed.'
    '0x8024002E' = 'Windows Update is turned off by policy.'
    '0x80240438' = 'The update service could not be reached (proxy or firewall).'
    '0x80240FFF' = 'Windows Update hit an unexpected error.'
    '0x8024200D' = 'The update needs more files downloaded; Windows will retry.'
    '0x80242016' = 'The update was left in an unexpected state after the restart.'
    '0x80244018' = 'The update server refused the request (HTTP 403), often a proxy or firewall.'
    '0x80244019' = 'The update server could not find the file (HTTP 404).'
    '0x8024401C' = 'The request to the update server timed out.'
    '0x80244022' = 'The update server was unavailable (HTTP 503).'
    '0x8024402C' = 'The update server name could not be resolved (proxy or DNS).'
    '0x80246007' = 'The update was not downloaded.'
    '0x80246008' = 'The download service (BITS) could not be reached.'
}

function Get-AhmWindowsUpdateErrorText {
    <#
    .SYNOPSIS
    A readable description for a Windows Update HRESULT ("0x80240022"): the table above first, then
    the VM's own description unless it is the generic "Exception from HRESULT" text, then a broad
    description by Windows Update code range. Empty when none of these says anything useful.
    #>
    param([string] $HResult, [string] $Description)
    $code = ([string]$HResult).Trim().ToUpperInvariant() -replace '^0X', '0x'
    if ($script:AhmWindowsUpdateErrors.ContainsKey($code)) { return $script:AhmWindowsUpdateErrors[$code] }
    $own = ([string]$Description).Trim()
    if ($own -and $own -notmatch '^(Exception from HRESULT|Error HRESULT|Unknown error)') { return $own }
    switch -Regex ($code) {
        '^0x8024[45]' { return 'Windows Update could not talk to the update server (network, proxy or firewall).' }
        '^0x80246' { return 'Windows Update could not download the update.' }
        '^0x80242' { return 'The update''s installer reported a problem.' }
        '^0x8024' { return 'Windows Update reported an error.' }
    }
    ''
}

function Add-AhmWindowsUpdateErrorText {
    <#
    .SYNOPSIS
    Puts a readable description after each HRESULT in a message from Install-WindowsUpdates.ps1, e.g.
    "KB5012599 (0x80240022)" becomes "KB5012599 (0x80240022: Every update in the operation failed)".
    Codes with nothing useful to add are left as they are.
    #>
    param([string] $Text)
    if (-not $Text) { return $Text }
    [regex]::Replace($Text, '0x[0-9A-Fa-f]{8}', {
            param($m)
            $why = Get-AhmWindowsUpdateErrorText -HResult $m.Value
            if ($why) { "$($m.Value): $($why.TrimEnd('.'))" } else { $m.Value }
        })
}
