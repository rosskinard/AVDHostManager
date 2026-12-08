# Health states the quick tier can report. Ids are stable: the UI, the audit log and the remediation
# code all refer to them. See docs/DESIGN.md §4.3. Remediations are listed least disruptive first.
$script:AhmStateCatalogue = @{
    VmNotFound              = @{ Severity = 'Critical'; Title = 'VM not found'; Remediations = @('RemoveSessionHost') }
    VmProvisioningFailed    = @{ Severity = 'Critical'; Title = 'VM provisioning failed'; Remediations = @('ReapplyVm', 'RedeployVm') }
    NoStartOnConnect        = @{ Severity = 'Critical'; Title = 'VM off and Start VM on Connect is off'; Remediations = @('StartVm', 'EnableStartVmOnConnect') }
    VmStoppedNotDeallocated = @{ Severity = 'Warning'; Title = 'VM stopped but not deallocated'; Remediations = @('StartVm') }
    HeartbeatLost           = @{ Severity = 'Critical'; Title = 'Agent not responding'; Remediations = @('RestartAgentServices', 'RestartVm', 'ReinstallAgent') }
    HeartbeatStale          = @{ Severity = 'Warning'; Title = 'Agent heartbeat is old'; Remediations = @('RestartAgentServices', 'RestartVm') }
    AgentUpgradeFailed      = @{ Severity = 'Critical'; Title = 'Agent update failed'; Remediations = @('ReinstallAgent', 'ReRegisterHost') }
    AgentUpgradeStuck       = @{ Severity = 'Critical'; Title = 'Agent update stuck'; Remediations = @('RestartAgentServices', 'ReinstallAgent', 'ReRegisterHost') }
    AgentVersionBehind      = @{ Severity = 'Info'; Title = 'Agent older than the rest of the pool'; Remediations = @('ReinstallAgent') }
    SxSListenerNotReady     = @{ Severity = 'Critical'; Title = 'SxS stack listener not ready'; Remediations = @('ReinstallSxS', 'RestartVm') }
    DomainJoin              = @{ Severity = 'Critical'; Title = 'Domain join problem'; Remediations = @('RepairDomainJoin') }
    MultipleSessions        = @{ Severity = 'Critical'; Title = 'More than one session'; Remediations = @('LogOffSession', 'RemoveSession') }
    StuckSession            = @{ Severity = 'Critical'; Title = 'Stuck session'; Remediations = @('RemoveSession', 'LogOffSession', 'RestartAgentServices') }
    ForeignSession          = @{ Severity = 'Warning'; Title = 'Session from a user who is not assigned'; Remediations = @('LogOffSession') }
    DrainMode               = @{ Severity = 'Warning'; Title = 'Drain mode is on'; Remediations = @('EnableNewSessions') }
    Unassigned              = @{ Severity = 'Warning'; Title = 'No user assigned'; Remediations = @('AssignUser') }
    NeedsAssistance         = @{ Severity = 'Warning'; Title = 'AVD reports the host needs assistance'; Remediations = @('RestartAgentServices', 'RestartVm') }
    HealthCheckFailed       = @{ Severity = 'Warning'; Title = 'AVD health check failed'; Remediations = @('RestartAgentServices', 'RestartVm') }
}

$script:AhmRemediationCatalogue = [ordered]@{
    RestartAgentServices   = 'Restart agent services'
    RestartVm              = 'Restart VM'
    ReinstallAgent         = 'Reinstall agent'
    ReRegisterHost         = 'Remove and re-register'
    ReinstallSxS           = 'Reinstall SxS stack'
    RepairDomainJoin       = 'Repair domain join'
    LogOffSession          = 'Log off session'
    RemoveSession          = 'Remove session record'
    EnableNewSessions      = 'Turn off drain mode'
    AssignUser             = 'Assign user'
    StartVm                = 'Start VM'
    EnableStartVmOnConnect = 'Turn on Start VM on Connect'
    ReapplyVm              = 'Reapply VM'
    RedeployVm             = 'Redeploy VM'
    RemoveSessionHost      = 'Remove session host record'
}

$script:AhmStateRank = @{ Critical = 0; Warning = 1; QuickOK = 2; Ready = 3 }
$script:AhmStateLabel = @{ Critical = 'Critical'; Warning = 'Warning'; QuickOK = 'OK (quick)'; Ready = 'Ready' }

function New-AhmFinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Id,
        [string] $Detail
    )
    $entry = $script:AhmStateCatalogue[$Id]
    if (-not $entry) { throw "Unknown health state '$Id'." }
    [pscustomobject]@{
        Id           = $Id
        Severity     = $entry.Severity
        Title        = $entry.Title
        Detail       = $Detail
        Remediations = @($entry.Remediations | ForEach-Object { [pscustomobject]@{ Id = $_; Name = $script:AhmRemediationCatalogue[$_] } })
    }
}

function Get-AhmOverallState {
    [CmdletBinding()]
    param([object[]] $Findings = @())
    $severities = @($Findings | ForEach-Object Severity)
    if ($severities -contains 'Critical') { return 'Critical' }
    if ($severities -contains 'Warning') { return 'Warning' }
    # Deep checks are not built yet, so no host can be fully "Ready".
    'QuickOK'
}
