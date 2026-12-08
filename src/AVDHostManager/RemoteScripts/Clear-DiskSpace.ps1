# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM).
# Safe disk cleanup (DESIGN.md section 4.4). It only touches:
#   Windows and SYSTEM temp (items untouched for 2 days), SoftwareDistribution\Download,
#   DISM component cleanup (no /ResetBase), CBS and agent logs older than 30 days,
#   and the assigned user's Recycle Bin. Never user profiles or user data.
param([string] $AssignedUser)

$ErrorActionPreference = 'Continue'
$result = @{ ok = $false; message = ''; steps = @() }

function Get-FreeGB { [math]::Round((Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'").FreeSpace / 1GB, 2) }
function Remove-Old([string] $Path, [int] $Days, [string[]] $Include = @('*')) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $cutoff = (Get-Date).AddDays(-$Days)
    $removed = 0
    $items = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -File -Include $Include -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff })
    foreach ($item in $items) {
        try { Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop; $removed++ } catch { }
    }
    # Empty folders left behind under temp.
    if ($Include -contains '*') {
        Get-ChildItem -LiteralPath $Path -Recurse -Force -Directory -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending |
            Where-Object { -not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue) -and $_.LastWriteTime -lt $cutoff } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    }
    $removed
}

try {
    $before = Get-FreeGB

    $n = (Remove-Old "$env:windir\Temp" 2) + (Remove-Old "$env:windir\System32\config\systemprofile\AppData\Local\Temp" 2)
    $result.steps += "Removed $n temp file(s) older than 2 days."

    # The update download cache: stop the services that hold it, empty it, start them again.
    $stopped = @()
    foreach ($name in 'wuauserv', 'bits') {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue; $stopped += $name }
    }
    $download = "$env:windir\SoftwareDistribution\Download"
    $n = 0
    if (Test-Path -LiteralPath $download) {
        foreach ($item in @(Get-ChildItem -LiteralPath $download -Force -ErrorAction SilentlyContinue)) {
            try { Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop; $n++ } catch { }
        }
    }
    foreach ($name in $stopped) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    $result.steps += "Emptied the Windows Update download cache ($n item(s))."

    $n = (Remove-Old "$env:windir\Logs\CBS" 30 @('*.log', '*.cab')) + (Remove-Old "$env:ProgramFiles\Microsoft RDInfra" 30 @('*.log'))
    $result.steps += "Removed $n CBS and agent log file(s) older than 30 days."

    # The assigned user's Recycle Bin: match the bin's SID to the user by the Entra identity cache (UPN)
    # or by the account name. Nothing is emptied if no bin matches.
    if ($AssignedUser) {
        $prefix = ($AssignedUser -split '@')[0]
        $matched = @()
        foreach ($bin in @(Get-ChildItem -LiteralPath "$env:SystemDrive\`$Recycle.Bin" -Force -Directory -ErrorAction SilentlyContinue)) {
            $sid = $bin.Name
            if ($sid -notmatch '^S-1-(5-21|12-1)-') { continue }
            $isUser = $false
            $cache = Get-ChildItem "HKLM:\SOFTWARE\Microsoft\IdentityStore\Cache\$sid\IdentityCache" -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($cache -and (Get-ItemProperty $cache.PSPath -ErrorAction SilentlyContinue).UserName -eq $AssignedUser) { $isUser = $true }
            if (-not $isUser) {
                try {
                    $account = (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
                    if (($account -split '\\')[-1] -eq $prefix) { $isUser = $true }
                }
                catch { }
            }
            if ($isUser) { $matched += $bin }
        }
        if ($matched) {
            foreach ($bin in $matched) {
                Get-ChildItem -LiteralPath $bin.FullName -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' } |
                    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
            }
            $result.steps += "Emptied the Recycle Bin of $AssignedUser."
        }
        else { $result.steps += "Left the Recycle Bin alone: no bin on the VM could be matched to $AssignedUser." }
    }

    # Component store cleanup last: it is the slowest step.
    $dism = Start-Process -FilePath "$env:windir\System32\Dism.exe" -ArgumentList '/Online', '/Cleanup-Image', '/StartComponentCleanup', '/Quiet', '/NoRestart' -Wait -PassThru -WindowStyle Hidden
    $result.steps += "DISM component cleanup finished with exit code $($dism.ExitCode)."

    $after = Get-FreeGB
    $freed = [math]::Round($after - $before, 2)
    $result.freeBeforeGB = $before
    $result.freeAfterGB = $after
    $result.ok = $true
    $result.message = "Freed $freed GB on C: ($before GB free before, $after GB after)."
}
catch {
    $result.message = "Disk cleanup failed: $($_.Exception.Message)"
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
