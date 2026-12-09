function New-AhmFixPlan {
    <#
    .SYNOPSIS
    Groups the work for a set of rows: one group per remediation, each item a row plus the finding it fixes.
    -RemediationId runs that remediation on every row that offers it (and that the operator may run).
    -Recommended picks, per row, the first allowed remediation of its worst finding.
    #>
    [CmdletBinding(DefaultParameterSetName = 'One')]
    param(
        [Parameter(Mandatory)] [object[]] $Rows,
        [Parameter(Mandatory, ParameterSetName = 'One')] [string] $RemediationId,
        [Parameter(Mandatory, ParameterSetName = 'Recommended')] [switch] $Recommended
    )
    $groups = [ordered]@{}
    $skipped = [System.Collections.Generic.List[object]]::new()
    $severityRank = @{ Critical = 0; Warning = 1; Info = 2 }
    foreach ($row in $Rows) {
        $choice = $null
        $findings = @($row.Findings | Sort-Object { $severityRank[$_.Severity] })
        if ($Recommended) {
            foreach ($finding in $findings) {
                $choice = @($finding.Remediations | Where-Object Allowed)[0]
                if ($choice) { break }
            }
        }
        else {
            foreach ($finding in $findings) {
                $choice = @($finding.Remediations | Where-Object { $_.Id -eq $RemediationId -and $_.Allowed })[0]
                if ($choice) { break }
            }
            if (-not $choice) {
                # Start/Stop/Restart VM are offered for the row directly, not tied to a finding
                # (Get-AhmPowerActions): fall back to those so the detail pane's Power buttons work.
                $choice = @($row.PowerActions | Where-Object { $_.Id -eq $RemediationId -and $_.Allowed })[0]
            }
        }
        if (-not $choice) {
            $skipped.Add($row)
            continue
        }
        if (-not $groups.Contains($choice.Id)) { $groups[$choice.Id] = [System.Collections.Generic.List[object]]::new() }
        $groups[$choice.Id].Add([pscustomobject]@{ Row = $row; FindingId = $choice.FindingId; SessionIds = @() })
    }
    # A pool-wide remediation runs once, not once per host.
    foreach ($id in @($groups.Keys)) {
        if ((Get-AhmRemediationDefinition $id).PoolWide -and $groups[$id].Count -gt 1) {
            $first = $groups[$id][0]
            $groups[$id] = [System.Collections.Generic.List[object]]::new()
            $groups[$id].Add($first)
        }
    }
    [pscustomobject]@{
        Groups  = @($groups.Keys | ForEach-Object {
                $definition = Get-AhmRemediationDefinition $_
                [pscustomobject]@{ RemediationId = $_; Name = $definition.Name; Definition = $definition; Items = $groups[$_].ToArray() }
            })
        Skipped = $skipped.ToArray()
    }
}

function Get-AhmWavePlan {
    <#
    .SYNOPSIS
    Splits a count into waves: a first wave of FirstWavePercent (at least 1), then the rest.
    Fewer than 3 items run in one wave.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int] $Count,
        [int] $FirstWavePercent = 10
    )
    if ($Count -lt 3) { return @($Count) }
    $first = [math]::Max(1, [math]::Ceiling($Count * $FirstWavePercent / 100))
    if ($first -ge $Count) { return @($Count) }
    @([int]$first, [int]($Count - $first))
}

function Split-AhmPlanIntoBatches {
    <#
    .SYNOPSIS
    Turns a fix plan into the batches the GUI runs one after another. Remediations marked Waves get a first
    wave; the operator approves each next wave.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] [hashtable] $Settings
    )
    foreach ($group in $Plan.Groups) {
        $items = @($group.Items)
        $waves = if ($group.Definition.Waves) { Get-AhmWavePlan -Count $items.Count -FirstWavePercent $Settings.Batch.FirstWavePercent } else { @($items.Count) }
        $offset = 0
        for ($i = 0; $i -lt $waves.Count; $i++) {
            [pscustomobject]@{
                RemediationId = $group.RemediationId
                Name          = $group.Name
                Items         = @($items[$offset..($offset + $waves[$i] - 1)])
                Wave          = $i + 1
                WaveCount     = $waves.Count
            }
            $offset += $waves[$i]
        }
    }
}

function Invoke-AhmRemediationBatch {
    <#
    .SYNOPSIS
    Runs one remediation on many hosts in parallel and returns one result per host.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Items,
        [Parameter(Mandatory)] [string] $RemediationId,
        [Parameter(Mandatory)] $HostPool,
        [switch] $Force,
        [switch] $DryRun,
        [pscredential] $Credential,
        [string] $AssignUser,
        [int] $ThrottleLimit = 10,
        [hashtable] $Settings = (Get-AhmSettings),
        [hashtable] $Progress
    )
    $definition = Get-AhmRemediationDefinition $RemediationId
    if ($Progress) { $Progress.Total = $Items.Count; $Progress.Done = 0 }

    # Fetch shared inputs once: a new registration token replaces the old one, so per-host fetches would race.
    $token = $null
    $tokenSteps = [System.Collections.Generic.List[string]]::new()
    $credentialToUse = $Credential
    $setupError = $null
    try {
        if ($definition.NeedsToken -and -not $DryRun) { $token = Get-AhmRegistrationToken -HostPool $HostPool -Steps $tokenSteps }
    }
    catch { $setupError = "No registration token could be obtained: $($_.Exception.Message)" }
    try {
        if ($definition.NeedsCredential -and -not $DryRun) {
            $config = Get-AhmCredentialSetting -Purpose $definition.NeedsCredential -Settings $Settings
            # The prompt provider's credential is optional up front: Entra-joined hosts don't need it.
            if ($config.Provider -ne 'Prompt' -or $Credential) {
                $credentialToUse = Get-AhmCredential -Purpose $definition.NeedsCredential -Settings $Settings -PromptedCredential $Credential
            }
        }
    }
    catch { $setupError = "The credential could not be read: $($_.Exception.Message)" }

    if ($setupError) {
        foreach ($item in $Items) {
            [pscustomobject]@{
                Time = [datetime]::UtcNow; VmName = $item.Row.VmName; HostName = $item.Row.HostName; Action = $definition.Name
                RemediationId = $RemediationId; Outcome = 'Failed'; Message = $setupError; Steps = @(); StepsText = ''; Output = $null; DryRun = [bool]$DryRun
            }
            if ($Progress) { $Progress.Done++ }
        }
        return
    }

    $common = @{
        RemediationId     = $RemediationId
        HostPool          = $HostPool
        Force             = [bool]$Force
        DryRun            = [bool]$DryRun
        Credential        = $credentialToUse
        AssignUser        = $AssignUser
        RegistrationToken = $token
        Settings          = $Settings
    }

    $addTokenSteps = {
        param($result)
        if ($tokenSteps.Count -and $result) {
            $result.Steps = @($tokenSteps) + @($result.Steps)
            $result.StepsText = $result.Steps -join [Environment]::NewLine
        }
        $result
    }

    if ($Items.Count -le 1 -or $ThrottleLimit -le 1) {
        foreach ($item in $Items) {
            $result = Invoke-AhmRemediation -Row $item.Row -FindingId $item.FindingId -SessionIds $item.SessionIds @common
            if ($Progress) { $Progress.Done++ }
            & $addTokenSteps $result
        }
        return
    }

    $modulePath = Join-Path $script:ModuleRoot 'AVDHostManager.psd1'
    $results = $Items | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        Import-Module $using:modulePath
        $shared = $using:common
        $item = $_
        $params = @{}
        foreach ($key in $shared.Keys) { $params[$key] = $shared[$key] }
        $result = Invoke-AhmRemediation -Row $item.Row -FindingId $item.FindingId -SessionIds $item.SessionIds @params
        $progress = $using:Progress
        if ($progress) {
            [System.Threading.Monitor]::Enter($progress.SyncRoot)
            try { $progress.Done++ } finally { [System.Threading.Monitor]::Exit($progress.SyncRoot) }
        }
        $result
    }
    foreach ($result in $results) { & $addTokenSteps $result }
}
