function Get-AhmSettingsPath {
    [CmdletBinding()]
    param()
    if ($env:AHM_SETTINGS_PATH) { return $env:AHM_SETTINGS_PATH }
    $base = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath('ApplicationData') }
    Join-Path $base 'AVDHostManager/settings.json'
}

function Get-AhmDefaultSettings {
    [CmdletBinding()]
    param()
    @{
        Thresholds          = @{
            DiskWarnPercent       = 15
            DiskWarnGB            = 20
            DiskCriticalPercent   = 10
            DiskCriticalGB        = 10
            UpgradingStuckMinutes = 120
            # 24 hours: a heartbeat does not count as old until a full day has passed.
            HeartbeatStaleMinutes = 1440
            # A VM whose last Intune check-in is older than this is flagged.
            IntuneSyncStaleDays   = 7
        }
        Concurrency         = @{
            DeepScan = 20
        }
        DeepScan            = @{
            # A deep result older than this still shows its findings, but no longer makes a host "Ready".
            StaleHours     = 24
            TimeoutSeconds = 600
        }
        Intune              = @{
            # Read each host's Intune device through Microsoft Graph on every refresh.
            Enabled = $true
        }
        LogAnalytics        = @{
            # Read connection errors and last connections from the host pool's workspace on every refresh.
            Enabled = $true
            Hours   = 24
        }
        Reports             = @{
            # How far back the HTML report lists fixes from the audit log.
            RemediationDays = 30
            LastFolder      = ''
        }
        AutoRefreshEnabled  = $true
        AutoRefreshMinutes  = 5
        ShowPooledHostPools = $false
        ForceWaitMinutes    = 10
        UserMessage         = @{
            Title = 'IT maintenance on your desktop'
            Body  = 'IT needs to restart your virtual desktop in {0} minutes. Please save your work and sign out.'
        }
        SignIn              = @{
            UseDeviceCode = $false
            # WAM sign-in needs a window handle on the calling thread. Sign-in runs on a background
            # thread so the window stays responsive, so the system browser is the default.
            UseWam        = $false
        }
        AgentDownload       = @{
            # Microsoft's current download links for the AVD agent and boot loader.
            AgentUrl            = 'https://go.microsoft.com/fwlink/?linkid=2310011'
            BootLoaderUrl       = 'https://go.microsoft.com/fwlink/?linkid=2311028'
            # Read once at startup (Get-AhmLatestAgentVersion) to offer "Upgrade agent" instead of the
            # pool-relative AgentVersionBehind check. Best effort: any failure is silent, never blocks
            # startup. Turn off if this computer has no path to learn.microsoft.com.
            VersionCheckEnabled = $true
            VersionCheckUrl     = 'https://learn.microsoft.com/en-us/azure/virtual-desktop/whats-new-agent'
        }
        Credentials         = @{
            DomainJoinRepair = @{
                Provider           = 'Prompt'   # Prompt, KeyVault or SecretManagement
                UserName           = ''
                VaultName          = ''
                UserSecretName     = ''
                PasswordSecretName = ''
                SecretVault        = ''
                SecretName         = ''
            }
        }
        Batch               = @{
            ThrottleLimit      = 10
            FirstWavePercent   = 10
            StopFailurePercent = 20
        }
        LastTenantId        = $null
        LastHostPoolId      = $null
    }
}

function Merge-AhmHashtable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Base,
        [Parameter(Mandatory)] [hashtable] $Override
    )
    $result = @{}
    foreach ($key in $Base.Keys) { $result[$key] = $Base[$key] }
    foreach ($key in $Override.Keys) {
        if ($result[$key] -is [hashtable] -and $Override[$key] -is [hashtable]) {
            $result[$key] = Merge-AhmHashtable -Base $result[$key] -Override $Override[$key]
        }
        else {
            $result[$key] = $Override[$key]
        }
    }
    $result
}

function Get-AhmSettings {
    [CmdletBinding()]
    param()
    $defaults = Get-AhmDefaultSettings
    $path = Get-AhmSettingsPath
    if (-not (Test-Path -LiteralPath $path)) { return $defaults }
    try {
        $stored = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($stored -isnot [hashtable]) { return $defaults }
        Merge-AhmHashtable -Base $defaults -Override $stored
    }
    catch {
        Write-Warning "Settings file '$path' could not be read, so defaults are used: $($_.Exception.Message)"
        $defaults
    }
}

function Save-AhmSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Settings
    )
    $path = Get-AhmSettingsPath
    $folder = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    $Settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding utf8
}
