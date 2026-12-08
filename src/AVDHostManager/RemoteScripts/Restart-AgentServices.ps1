# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM).
# Restarts the AVD agent boot loader, which restarts the agent, and waits for the agent to run.
$ErrorActionPreference = 'Stop'
$result = @{ ok = $false; message = ''; services = @() }
try {
    Restart-Service -Name 'RDAgentBootLoader' -Force
    $deadline = (Get-Date).AddSeconds(120)
    do {
        Start-Sleep -Seconds 5
        $agent = Get-Service -Name 'RDAgent' -ErrorAction SilentlyContinue
    } while ((-not $agent -or $agent.Status -ne 'Running') -and (Get-Date) -lt $deadline)
    $result.services = @(Get-Service -Name 'RDAgentBootLoader', 'RDAgent' -ErrorAction SilentlyContinue | ForEach-Object { @{ name = $_.Name; status = [string]$_.Status } })
    $result.ok = [bool]($agent -and $agent.Status -eq 'Running')
    if ($result.ok) { $result.message = 'The agent services restarted and the agent is running.' }
    else { $result.message = 'The boot loader restarted, but the agent was not running after 2 minutes.' }
}
catch {
    $result.message = "Restarting the agent services failed: $($_.Exception.Message)"
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
