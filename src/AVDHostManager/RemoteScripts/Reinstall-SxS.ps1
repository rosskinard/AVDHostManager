# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM).
# Reinstalls the SxS network stack from the installer the AVD agent keeps on the VM.
$ErrorActionPreference = 'Stop'
$result = @{ ok = $false; message = ''; steps = @() }
try {
    $folder = Join-Path $env:ProgramFiles 'Microsoft RDInfra'
    $installer = Get-ChildItem -Path $folder -Filter 'SxSStack*.msi' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $installer) { throw "No SxS stack installer was found in $folder. Reinstall the agent instead." }

    $keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $installed = Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'Remote Desktop Services SxS Network Stack*' }
    foreach ($product in $installed) {
        if ($product.PSChildName -notmatch '^\{') { continue }
        $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/x $($product.PSChildName) /qn /norestart" -Wait -PassThru
        $result.steps += "Removed SxS stack $($product.DisplayVersion) (exit $($process.ExitCode))."
    }
    $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$($installer.FullName)`" /qn /norestart" -Wait -PassThru
    if ($process.ExitCode -notin 0, 3010) { throw "Installing $($installer.Name) returned $($process.ExitCode)." }
    $result.steps += "Installed $($installer.Name)."

    Restart-Service -Name 'RDAgentBootLoader' -Force
    Start-Sleep -Seconds 30
    $listener = (qwinsta 2>$null) -match 'rdp-sxs'
    $result.ok = [bool]$listener
    if ($result.ok) { $result.message = "Reinstalled $($installer.Name); the SxS listener is up." }
    else { $result.message = "Reinstalled $($installer.Name), but no rdp-sxs listener appeared after 30 seconds. A restart may be needed." }
}
catch {
    $result.message = "The SxS stack reinstall failed: $($_.Exception.Message)"
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
