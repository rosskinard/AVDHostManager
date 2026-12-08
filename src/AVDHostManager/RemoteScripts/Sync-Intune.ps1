# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM).
# Starts an Intune check-in, the same as "Sync" in Settings > Accounts > Access work or school:
# runs each MDM enrollment's PushLaunch scheduled task and restarts the Intune Management Extension.
$ErrorActionPreference = 'Stop'
$result = @{ ok = $false; message = ''; steps = @() }
try {
    $tasks = @(Get-ScheduledTask -TaskPath '\Microsoft\Windows\EnterpriseMgmt\*' -ErrorAction SilentlyContinue | Where-Object TaskName -eq 'PushLaunch')
    foreach ($task in $tasks) {
        Start-ScheduledTask -TaskPath $task.TaskPath -TaskName $task.TaskName
        $result.steps += "Started $($task.TaskPath)$($task.TaskName)."
    }
    $ime = Get-Service -Name IntuneManagementExtension -ErrorAction SilentlyContinue
    if ($ime) {
        Restart-Service -Name IntuneManagementExtension -Force
        $result.steps += 'Restarted the Intune Management Extension.'
    }
    if (-not $tasks -and -not $ime) {
        $result.message = 'The VM is not enrolled in Intune: no MDM sync task and no Intune Management Extension.'
    }
    else {
        $result.ok = $true
        $result.message = 'An Intune sync was started. Updates and policies arrive over the next minutes to hours.'
    }
}
catch {
    $result.message = "Starting the Intune sync failed: $($_.Exception.Message)"
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
