# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM). Read-only: it changes
# nothing. Collects disk, reboot, update, Intune, agent, SxS, logon and join state and prints one compact
# AHM-RESULT line. Action Run Command keeps only the last 4 KB of output, so every list is short and
# every message is cut to a few hundred characters.
param([int] $EventDays = 7)

$ErrorActionPreference = 'Stop'
$result = @{ ok = $true; message = 'Deep check finished.'; v = 1; errors = @() }

function Limit-Text([string] $Text, [int] $Max = 160) {
    if (-not $Text) { return '' }
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
    $t
}
function Add-Error([string] $Part, $ErrorRecord) {
    $script:result.errors += (Limit-Text "${Part}: $($ErrorRecord.Exception.Message)" 120)
}

# --- Disk (C:) -----------------------------------------------------------------------------------
try {
    $disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'"
    $result.disk = @{ sizeGB = [math]::Round($disk.Size / 1GB, 1); freeGB = [math]::Round($disk.FreeSpace / 1GB, 1) }
}
catch { Add-Error 'disk' $_ }

# --- OS and pending reboot ------------------------------------------------------------------------
try {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    # ProductName is not reliable for telling 10 and 11 apart: on many builds it still literally says
    # "Windows 10 <edition>" on a genuine Windows 11 machine (both are internally NT 10.0; Microsoft
    # did not update this string everywhere). The build number is authoritative (11 starts at 22000),
    # and DisplayVersion already has the feature-update label (e.g. "23H2") Microsoft itself uses, so
    # neither needs guessing. Only overridden when ProductName actually says "Windows 10/11" to begin
    # with, so an unexpected OS (e.g. Windows Server, not expected on an AVD session host) is untouched.
    $name = [string]$cv.ProductName
    if ($name -match '^Windows 1[01]\b') {
        $build = 0
        $null = [int]::TryParse([string]$cv.CurrentBuild, [ref]$build)
        $major = if ($build -ge 22000) { 'Windows 11' } else { 'Windows 10' }
        $edition = ($name -replace '^Windows 1[01]\s*', '').Trim()
        $displayVersion = [string]$cv.DisplayVersion
        $name = (@($major, $edition, $displayVersion) | Where-Object { $_ }) -join ' '
    }
    $result.os = @{
        version = "10.0.$($cv.CurrentBuild).$($cv.UBR)"
        name    = Limit-Text $name 60
        bootUtc = $os.LastBootUpTime.ToUniversalTime().ToString('o')
    }
}
catch { Add-Error 'os' $_ }

try {
    $reasons = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $reasons += 'Component servicing' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $reasons += 'Windows Update' }
    $rename = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    if ($rename) { $reasons += 'File rename' }
    $active = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName').ComputerName
    $pending = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName
    if ($active -ne $pending) { $reasons += 'Computer rename' }
    $result.reboot = @{ pending = [bool]$reasons; reasons = $reasons }
}
catch { Add-Error 'reboot' $_ }

# --- Windows Update history (last 30 days) and pending updates --------------------------------------
try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $count = $searcher.GetTotalHistoryCount()
    $history = if ($count) { @($searcher.QueryHistory(0, [math]::Min($count, 60))) } else { @() }
    $since = (Get-Date).AddDays(-30)
    $installs = @($history | Where-Object { $_.Operation -eq 1 -and $_.Title })   # 1 = installation
    $lastOk = $installs | Where-Object { $_.ResultCode -in 2, 3 } | Sort-Object Date -Descending | Select-Object -First 1
    $failed = @($installs | Where-Object { $_.ResultCode -in 4, 5 -and $_.Date -gt $since } | Sort-Object Date -Descending)
    # A failure later fixed by a successful install of the same title does not count.
    $stillFailing = @($failed | Where-Object { $t = $_.Title; $d = $_.Date; -not ($installs | Where-Object { $_.Title -eq $t -and $_.ResultCode -in 2, 3 -and $_.Date -gt $d }) })
    $toFailureDetail = {
        param($item)
        $kb = [regex]::Match($item.Title, 'KB(\d+)')
        $name = ($item.Title -replace '\s*\(KB\d+\)\s*$', '')
        $description = ''
        try { $description = [System.Runtime.InteropServices.Marshal]::GetExceptionForHR($item.HResult).Message } catch { }
        @{
            kb          = if ($kb.Success) { "KB$($kb.Groups[1].Value)" } else { '' }
            name        = Limit-Text $name 90
            hresult     = ('0x{0:X8}' -f $item.HResult)
            description = Limit-Text $description 100
        }
    }
    # IsHidden=0 excludes updates the operator has already declined. Online=$false: reads only the
    # update agent's own local metadata cache rather than contacting Windows Update, so a routine deep
    # check (budgeted at about a minute per VM) cannot be held up by an online catalog scan.
    $pendingCount = 0
    try {
        $searcher.Online = $false
        # Software only (no drivers), and not the optional ones Windows only offers on request, so the
        # number matches what Install-WindowsUpdates.ps1 would install.
        $pendingCount = @($searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'").Updates | Where-Object { -not $_.BrowseOnly }).Count
    }
    catch { } # leave at 0 rather than fail the whole deep check over this one secondary number
    $result.updates = @{
        lastInstallUtc = if ($lastOk) { $lastOk.Date.ToUniversalTime().ToString('o') } else { $null }
        failed         = $stillFailing.Count
        failures       = @($stillFailing | Select-Object -First 2 | ForEach-Object { & $toFailureDetail $_ })
        pending        = $pendingCount
    }
}
catch { Add-Error 'updates' $_ }

# --- Intune (MDM enrollment and the Intune Management Extension) ------------------------------------
try {
    $enrolled = $false
    foreach ($key in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
        if ($p.ProviderID -eq 'MS DM Server' -and $p.EnrollmentState -eq 1) { $enrolled = $true; break }
    }
    $ime = Get-Service -Name IntuneManagementExtension -ErrorAction SilentlyContinue
    $result.intune = @{ enrolled = $enrolled; ime = if ($ime) { [string]$ime.Status } else { 'Missing' } }
}
catch { Add-Error 'intune' $_ }

# --- AVD agent ------------------------------------------------------------------------------------------
try {
    $services = @{}
    foreach ($name in 'RDAgentBootLoader', 'RDAgent') {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        $services[$name] = if ($svc) { [string]$svc.Status } else { 'Missing' }
    }
    $agentKey = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent' -ErrorAction SilentlyContinue
    $since = (Get-Date).AddDays(-$EventDays)
    # MsiInstaller 11708 = installation failed; 1033 carries the exit status.
    # Get-WinEvent throws when nothing matches or the provider is not registered: each query on its own.
    $msi = @()
    try {
        $msi = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'MsiInstaller'; Id = 11708, 1033; StartTime = $since } -ErrorAction Stop |
                Where-Object { $_.Message -match 'Remote Desktop|RDAgent|SxS' -and ($_.Id -eq 11708 -or $_.Message -notmatch 'status:\s*0\b') })
    }
    catch { }
    $agentErrors = @()
    try { $agentErrors = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'RDAgent'; Level = 2; StartTime = (Get-Date).AddDays(-1) } -MaxEvents 50 -ErrorAction Stop) }
    catch { }
    $result.agent = @{
        bootLoader   = $services['RDAgentBootLoader']
        agent        = $services['RDAgent']
        registered   = if ($agentKey) { [int]$agentKey.IsRegistered -eq 1 } else { $null }
        msiFailures  = $msi.Count
        msiLast      = if ($msi.Count) { Limit-Text $msi[0].Message 140 } else { '' }
        errors24h    = $agentErrors.Count
        lastError    = if ($agentErrors.Count) { Limit-Text $agentErrors[0].Message 140 } else { '' }
    }
}
catch { Add-Error 'agent' $_ }

# --- SxS listener and logons ------------------------------------------------------------------------
# Native tools write to stderr when there is nothing to show; with Stop that would throw in 5.1.
$ErrorActionPreference = 'Continue'
try {
    $qwinsta = @(qwinsta 2>$null)
    $result.sxs = @{ listening = [bool]($qwinsta | Where-Object { $_ -match 'rdp-sxs' -and $_ -match '\bListen\b' }) }
}
catch { Add-Error 'sxs' $_ }

try {
    $logons = @()
    $lines = @(quser 2>$null)
    foreach ($line in ($lines | Select-Object -Skip 1)) {
        # USERNAME  SESSIONNAME  ID  STATE  IDLE TIME  LOGON TIME   (SESSIONNAME is blank when disconnected)
        if ($line -match '^\s?>?(?<user>\S+)\s+(?:(?<session>\S+)\s+)?(?<id>\d+)\s+(?<state>Active|Disc|\S+)\s+(?<idle>\S+)\s+(?<logon>.+?)\s*$') {
            $logons += @{ user = $Matches.user; id = [int]$Matches.id; state = $Matches.state; idle = $Matches.idle; logon = $Matches.logon }
        }
    }
    $result.logons = @($logons | Select-Object -First 4)
}
catch { Add-Error 'logons' $_ }

# --- Join state ------------------------------------------------------------------------------------------
try {
    $ds = @(dsregcmd /status 2>$null)
    $value = { param($name) $m = $ds | Select-String -Pattern "^\s*$name\s*:\s*(.+)$" | Select-Object -First 1; if ($m) { $m.Matches[0].Groups[1].Value.Trim() } else { '' } }
    $entra = (& $value 'AzureAdJoined') -eq 'YES'
    $domain = (& $value 'DomainJoined') -eq 'YES'
    $join = @{
        entra  = $entra
        domain = $domain
        name   = Limit-Text (& $value 'DomainName') 60
        prt    = (& $value 'AzureAdPrt') -eq 'YES'
    }
    if ($domain) {
        try { $join.secureChannel = [bool](Test-ComputerSecureChannel -ErrorAction Stop) } catch { $join.secureChannel = $false; $join.channelError = Limit-Text $_.Exception.Message 100 }
    }
    $result.join = $join
}
catch { Add-Error 'join' $_ }

if ($result.errors.Count) { $result.message = "Deep check finished; $($result.errors.Count) part(s) could not be read." }
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
