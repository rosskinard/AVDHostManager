# Health states the quick tier can report. Ids are stable: the UI, the audit log and the remediation
# code all refer to them. See docs/DESIGN.md §4.3. Remediations are listed least disruptive first.
$script:AhmStateCatalogue = @{
    VmNotFound              = @{ Severity = 'Critical'; Title = 'VM not found'; Remediations = @('RemoveSessionHost') }
    VmProvisioningFailed    = @{ Severity = 'Critical'; Title = 'VM provisioning failed'; Remediations = @('ReapplyVm', 'RedeployVm') }
    NoStartOnConnect        = @{ Severity = 'Critical'; Title = 'VM off and Start VM on Connect is off'; Remediations = @('StartVm', 'EnableStartVmOnConnect') }
    VmStoppedNotDeallocated = @{ Severity = 'Warning'; Title = 'VM stopped but not deallocated'; Remediations = @('StartVm', 'StopVm') }
    VmHibernated            = @{ Severity = 'Info'; Title = 'VM is hibernated'; Remediations = @('StartVm') }
    HeartbeatLost           = @{ Severity = 'Critical'; Title = 'Agent not responding'; Remediations = @('RestartAgentServices', 'RestartVm', 'ReinstallAgent') }
    HeartbeatStale          = @{ Severity = 'Warning'; Title = 'Agent heartbeat is old'; Remediations = @('RestartAgentServices', 'RestartVm') }
    AgentUpgradeFailed      = @{ Severity = 'Critical'; Title = 'Agent update failed'; Remediations = @('ReinstallAgent', 'ReRegisterHost') }
    AgentUpgradeStuck       = @{ Severity = 'Critical'; Title = 'Agent update stuck'; Remediations = @('RestartAgentServices', 'ReinstallAgent', 'ReRegisterHost') }
    AgentVersionBehind      = @{ Severity = 'Info'; Title = 'Agent older than the rest of the pool'; Remediations = @('ReinstallAgent') }
    AgentUpdateAvailable    = @{ Severity = 'Info'; Title = 'Newer agent version available'; Remediations = @('UpgradeAgent') }
    SxSListenerNotReady     = @{ Severity = 'Critical'; Title = 'SxS stack listener not ready'; Remediations = @('ReinstallSxS', 'RestartVm') }
    DomainJoin              = @{ Severity = 'Critical'; Title = 'Domain join problem'; Remediations = @('RepairDomainJoin') }
    MultipleSessions        = @{ Severity = 'Critical'; Title = 'More than one session'; Remediations = @('LogOffSession', 'RemoveSession') }
    StuckSession            = @{ Severity = 'Critical'; Title = 'Stuck session'; Remediations = @('RemoveSession', 'LogOffSession', 'RestartAgentServices') }
    ForeignSession          = @{ Severity = 'Warning'; Title = 'Session from a user who is not assigned'; Remediations = @('LogOffSession') }
    DrainMode               = @{ Severity = 'Warning'; Title = 'Drain mode is on'; Remediations = @('EnableNewSessions') }
    Unassigned              = @{ Severity = 'Warning'; Title = 'No user assigned'; Remediations = @('AssignUser') }
    NeedsAssistance         = @{ Severity = 'Warning'; Title = 'AVD reports the host needs assistance'; Remediations = @('RestartAgentServices', 'RestartVm') }
    HealthCheckFailed       = @{ Severity = 'Warning'; Title = 'AVD health check failed'; Remediations = @('RestartAgentServices', 'RestartVm') }

    # Deep tier (Run Command on the VM, plus the VM's instance view). See Health/DeepHealth.ps1.
    DeepCheckFailed         = @{ Severity = 'Warning'; Title = 'Deep check could not run'; Remediations = @('RestartVm') }
    VmAgentNotReady         = @{ Severity = 'Critical'; Title = 'Azure VM agent not ready'; Remediations = @('RestartVm', 'ReapplyVm') }
    ExtensionFailed         = @{ Severity = 'Warning'; Title = 'VM extension failed'; Remediations = @('ReapplyVm') }
    DiskCritical            = @{ Severity = 'Critical'; Title = 'C: almost full'; Remediations = @('CleanDisk') }
    DiskLow                 = @{ Severity = 'Warning'; Title = 'C: low on space'; Remediations = @('CleanDisk') }
    PendingReboot           = @{ Severity = 'Warning'; Title = 'Restart pending'; Remediations = @('RestartVm') }
    UpdatesFailing          = @{ Severity = 'Warning'; Title = 'Windows updates failing'; Remediations = @('InstallWindowsUpdates', 'SyncIntune', 'RestartVm') }
    UpdatesPending          = @{ Severity = 'Info'; Title = 'Windows updates available'; Remediations = @('InstallWindowsUpdates', 'SyncIntune') }
    OsBuildBehind           = @{ Severity = 'Info'; Title = 'Windows build older than the rest of the pool'; Remediations = @('SyncIntune', 'RestartVm') }
    IntuneNotEnrolled       = @{ Severity = 'Info'; Title = 'Not enrolled in Intune'; Remediations = @() }
    IntuneAgentStopped      = @{ Severity = 'Warning'; Title = 'Intune Management Extension not running'; Remediations = @('SyncIntune') }
    # From Intune through Microsoft Graph.
    IntuneNotFound          = @{ Severity = 'Info'; Title = 'No Intune device'; Remediations = @() }
    IntuneNoncompliant      = @{ Severity = 'Warning'; Title = 'Not compliant in Intune'; Remediations = @('SyncIntuneCloud', 'SyncIntune') }
    IntuneSyncStale         = @{ Severity = 'Warning'; Title = 'No recent Intune check-in'; Remediations = @('SyncIntuneCloud', 'SyncIntune') }
    IntuneDuplicate         = @{ Severity = 'Info'; Title = 'Several Intune devices with this name'; Remediations = @() }
    # From Log Analytics (WVDErrors / WVDConnections).
    ConnectionFailing       = @{ Severity = 'Warning'; Title = 'Last connection attempt failed'; Remediations = @() }
    ConnectionErrorsRecent  = @{ Severity = 'Info'; Title = 'Recent connection errors'; Remediations = @() }
    IntunePrimaryUser       = @{ Severity = 'Info'; Title = 'Intune primary user differs from the assigned user'; Remediations = @() }
    AgentServiceDown        = @{ Severity = 'Critical'; Title = 'AVD agent service not running'; Remediations = @('RestartAgentServices', 'ReinstallAgent') }
    AgentNotRegistered      = @{ Severity = 'Critical'; Title = 'AVD agent not registered'; Remediations = @('ReinstallAgent', 'ReRegisterHost') }
    AgentInstallErrors      = @{ Severity = 'Warning'; Title = 'Agent installer errors on the VM'; Remediations = @('ReinstallAgent') }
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
        Remediations = @($entry.Remediations | ForEach-Object {
                [pscustomobject]@{
                    Id        = $_
                    Name      = $script:AhmRemediationCatalogue[$_].Name
                    FindingId = $Id
                    Allowed   = $true
                    Reason    = $script:AhmRemediationCatalogue[$_].Description
                }
            })
    }
}

function Get-AhmOverallState {
    [CmdletBinding()]
    param(
        [object[]] $Findings = @(),
        # A recent deep check ran on this host. Only then can it be "Ready" (DESIGN.md §4.2).
        [switch] $DeepChecked
    )
    $severities = @($Findings | ForEach-Object Severity)
    if ($severities -contains 'Critical') { return 'Critical' }
    if ($severities -contains 'Warning') { return 'Warning' }
    # Info findings (an older agent or Windows build) do not stop a host from being ready.
    if ($DeepChecked) { return 'Ready' }
    'QuickOK'
}
