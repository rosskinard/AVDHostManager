$script:ModuleRoot = $PSScriptRoot

# Load every function file. RemoteScripts/ is not loaded: those scripts run on the session hosts.
foreach ($folder in 'Settings', 'Azure', 'Auth', 'Discovery', 'Health', 'Permissions', 'HostPool', 'Intune', 'LogAnalytics', 'AgentVersion', 'Lookup', 'Credentials', 'Audit', 'Remediation', 'Reporting', 'Demo', 'UI') {
    $path = Join-Path $PSScriptRoot $folder
    if (-not (Test-Path $path)) { continue }
    Get-ChildItem -Path $path -Filter '*.ps1' -Recurse | Sort-Object FullName | ForEach-Object { . $_.FullName }
}
