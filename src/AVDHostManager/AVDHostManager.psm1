$script:ModuleRoot = $PSScriptRoot

# Load every function file. Order matters only for script-scope data, which lives in Health/StateCatalogue.ps1.
foreach ($folder in 'Settings', 'Auth', 'Discovery', 'Health', 'Demo', 'UI') {
    $path = Join-Path $PSScriptRoot $folder
    if (-not (Test-Path $path)) { continue }
    Get-ChildItem -Path $path -Filter '*.ps1' -Recurse | Sort-Object FullName | ForEach-Object { . $_.FullName }
}
