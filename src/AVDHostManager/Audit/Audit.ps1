# Local audit trail: one JSON object per line, one file per month, per operator.
# Secrets never reach it: parameters whose names look secret are redacted, credentials keep only the user name.

function Get-AhmAuditFolder {
    [CmdletBinding()]
    param()
    if ($env:AHM_AUDIT_PATH) { return $env:AHM_AUDIT_PATH }
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }
    Join-Path $base 'AVDHostManager/audit'
}

function Protect-AhmAuditValue {
    param([hashtable] $Parameters)
    $clean = [ordered]@{}
    foreach ($key in $Parameters.Keys) {
        $value = $Parameters[$key]
        if ($value -is [pscredential]) { $clean[$key] = "credential for $($value.UserName)" }
        elseif ($key -match 'password|token|secret|credential|key') { $clean[$key] = '[redacted]' }
        elseif ($value -is [switch]) { $clean[$key] = $value.IsPresent }
        else { $clean[$key] = $value }
    }
    $clean
}

function Get-AhmOperatorName {
    try {
        $account = (Get-AzContext -ErrorAction Stop).Account
        if ($account) { return [string]$account.Id }
    }
    catch { }
    [Environment]::UserName
}

function Write-AhmAudit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Action,
        [string] $Target,
        [string] $HostPool,
        [Parameter(Mandatory)] [string] $Outcome,
        [string] $Message,
        [hashtable] $Parameters = @{},
        [string[]] $Steps = @(),
        [string] $Output,
        [bool] $DryRun,
        # When the action actually started, for the Operations window's "Started"/"Finished" columns.
        # Defaults to now (same as "time") for callers that don't track their own start, e.g. a
        # host-pool-wide setting change rather than a per-VM remediation.
        [datetime] $StartedAt = [datetime]::UtcNow
    )
    $entry = [ordered]@{
        time       = [datetime]::UtcNow.ToString('o')
        startedAt  = $StartedAt.ToString('o')
        operator   = Get-AhmOperatorName
        machine    = [Environment]::MachineName
        action     = $Action
        target     = $Target
        hostPool   = $HostPool
        dryRun     = $DryRun
        outcome    = $Outcome
        message    = $Message
        parameters = Protect-AhmAuditValue $Parameters
        steps      = $Steps
        output     = if ($Output -and $Output.Length -gt 8000) { $Output.Substring(0, 8000) + '…' } else { $Output }
    }
    $folder = Get-AhmAuditFolder
    if (-not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    $file = Join-Path $folder ('audit-{0:yyyy-MM}.jsonl' -f [datetime]::UtcNow)
    $line = $entry | ConvertTo-Json -Depth 6 -Compress
    # Batches write from parallel runspaces; a named mutex keeps lines whole.
    $mutex = [System.Threading.Mutex]::new($false, 'Local\AVDHostManagerAudit')
    $held = $false
    try {
        $held = $mutex.WaitOne(10000)
        [System.IO.File]::AppendAllText($file, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    }
    finally {
        if ($held) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-AhmAuditEntry {
    <#
    .SYNOPSIS
    Reads recent audit entries, newest first.
    #>
    [CmdletBinding()]
    param([int] $Last = 200)
    $folder = Get-AhmAuditFolder
    if (-not (Test-Path -LiteralPath $folder)) { return }
    $entries = foreach ($file in Get-ChildItem -LiteralPath $folder -Filter 'audit-*.jsonl' | Sort-Object Name -Descending) {
        foreach ($line in [System.IO.File]::ReadAllLines($file.FullName)) {
            if ($line) { try { $line | ConvertFrom-Json } catch { } }
        }
    }
    $entries | Sort-Object time -Descending | Select-Object -First $Last
}
