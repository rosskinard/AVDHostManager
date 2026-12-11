# Runs ON the session host through a managed Run Command (Windows PowerShell 5.1, as SYSTEM).
# Removes the AVD agent, boot loader, Geneva agent and SxS stack, then installs the current agent
# and boot loader from Microsoft with a registration token. The token arrives as a protected parameter
# and is never written to the output. The download folder, including the MSI logs, is deleted at the end.
param(
    [string] $AgentUrl,
    [string] $BootLoaderUrl,
    [string] $RegistrationToken
)
$ErrorActionPreference = 'Stop'
$result = @{ ok = $false; message = ''; steps = @() }
$work = Join-Path $env:TEMP ('ahm-agent-' + [guid]::NewGuid().ToString('N').Substring(0, 8))

function Add-Step([string] $Text) { $script:result.steps += $Text }

function Get-LogErrors([string] $Path) {
    if (-not (Test-Path $Path)) { return '' }
    $lines = Get-Content -Path $Path -ErrorAction SilentlyContinue |
        Where-Object { $_ -match 'error|failed|return value 3' -and $_ -notmatch 'REGISTRATIONTOKEN' } |
        Select-Object -Last 8
    ($lines -join ' | ')
}

function Install-Msi([string] $Path, [string] $Arguments, [string] $Log) {
    $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$Path`" /qn /norestart $Arguments /l*v `"$Log`"" -Wait -PassThru
    if ($process.ExitCode -notin 0, 3010) {
        throw "msiexec returned $($process.ExitCode) for $(Split-Path $Path -Leaf). $(Get-LogErrors $Log)"
    }
}

try {
    if (-not $RegistrationToken) { throw 'No registration token was provided.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $names = @(
        'Remote Desktop Agent Boot Loader'
        'Remote Desktop Services Infrastructure Agent'
        'Remote Desktop Services Infrastructure Geneva Agent'
        'Remote Desktop Services SxS Network Stack'
    )
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $products = Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object {
        $displayName = $_.DisplayName
        $displayName -and ($names | Where-Object { $displayName -like "$_*" })
    }
    foreach ($product in $products) {
        if ($product.PSChildName -notmatch '^\{') { continue }
        $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/x $($product.PSChildName) /qn /norestart" -Wait -PassThru
        Add-Step "Removed $($product.DisplayName) $($product.DisplayVersion) (exit $($process.ExitCode))."
    }
    if (-not $products) { Add-Step 'No existing agent components were installed.' }

    $null = New-Item -ItemType Directory -Path $work -Force
    $agentMsi = Join-Path $work 'RDAgent.msi'
    $bootMsi = Join-Path $work 'RDAgentBootLoader.msi'
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $AgentUrl -OutFile $agentMsi -UseBasicParsing
    Invoke-WebRequest -Uri $BootLoaderUrl -OutFile $bootMsi -UseBasicParsing
    Add-Step 'Downloaded the agent and boot loader from Microsoft.'

    Install-Msi -Path $agentMsi -Arguments "REGISTRATIONTOKEN=$RegistrationToken" -Log (Join-Path $work 'agent.log')
    $version = (Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'Remote Desktop Services Infrastructure Agent*' } | Select-Object -First 1).DisplayVersion
    Add-Step "Installed the agent $version."
    Install-Msi -Path $bootMsi -Arguments '' -Log (Join-Path $work 'bootloader.log')
    Add-Step 'Installed the boot loader.'

    $loader = Get-Service -Name 'RDAgentBootLoader' -ErrorAction SilentlyContinue
    if (-not $loader) { throw 'The boot loader service was not found after installing it.' }

    # Microsoft's own fix for a stuck/invalid registration is to clear IsRegistered and restart the
    # service (see "INVALID_REGISTRATION_TOKEN" at learn.microsoft.com/azure/virtual-desktop/
    # troubleshoot-agent) - uninstalling the old agent does not reliably clear this key on its own, so
    # without resetting it here a stale IsRegistered=1 left over from the previous install could make
    # the agent look registered before the freshly-installed one actually has. The restart that brings
    # the new agent online for real happens one level up, after this Run Command returns: Azure's own
    # reinstall steps restart the VM after installing the agent and boot loader, and a restart from
    # inside this script would cut the Run Command off before it could report back.
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent' -Name 'IsRegistered' -Value 0 -Force -ErrorAction SilentlyContinue

    $result.ok = $true
    $result.message = "The agent $version and boot loader are installed. The VM restarts next; the host usually registers again within a few minutes of coming back up."
}
catch {
    $result.message = "The agent reinstall failed: $($_.Exception.Message)"
}
finally {
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
