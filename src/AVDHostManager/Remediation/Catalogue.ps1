# Every remediation the tool can run. Ids are stable (audit log, settings, tests).
#   Kind        Control = AVD control plane only; Vm = VM power operation; RunCommand = script on the VM.
#   Disruptive  Interrupts the user's session. Active sessions then need Force (message + wait).
#   SessionScoped  Acts on particular sessions, so only those sessions count for the Force check.
#   PoolActions / VmActions  Azure RBAC actions needed at the host pool / VM resource group.
#   NeedsToken  Needs a host pool registration token (fetched once per batch).
#   Waves       Rolled out in waves when run on many hosts (DESIGN.md §5).
$script:AhmRunCommandActions = @('Microsoft.Compute/virtualMachines/runCommand/action', 'Microsoft.Compute/virtualMachines/read')
$script:AhmManagedRunCommandActions = @(
    'Microsoft.Compute/virtualMachines/runCommands/write'
    'Microsoft.Compute/virtualMachines/runCommands/read'
    'Microsoft.Compute/virtualMachines/runCommands/delete'
)
$script:AhmPowerRestoreActions = @('Microsoft.Compute/virtualMachines/start/action', 'Microsoft.Compute/virtualMachines/deallocate/action')

# Remediations that reboot the VM, so the UI (MainWindow.ps1's Complete-AhmFixRun) can wait longer than
# the usual 30 seconds before re-checking: a reboot needs a few minutes before the OS, the agent and
# then Azure's own status all catch up, not the few seconds an in-place control-plane change needs.
$script:AhmVmRebootRemediationIds = @('RestartVm', 'ReinstallAgent', 'UpgradeAgent', 'ReRegisterHost')

$script:AhmRemediationCatalogue = [ordered]@{
    RestartAgentServices   = @{
        # Disruptive until a run on the test pool shows a connected session survives the restart: with
        # an active session it needs Force, like every other fix that can affect a connected user.
        Name = 'Restart agent services'; Kind = 'RunCommand'; Disruptive = $true
        Description = 'Restarts the Remote Desktop Agent Boot Loader and agent services on the VM. A connected user can be disconnected.'
        PoolActions = @(); VmActions = $script:AhmRunCommandActions
    }
    RestartVm              = @{
        Name = 'Restart VM'; Kind = 'Vm'; Disruptive = $true
        Description = 'Restarts the VM. Unsaved work in the user''s session is lost.'
        PoolActions = @(); VmActions = @('Microsoft.Compute/virtualMachines/restart/action', 'Microsoft.Compute/virtualMachines/read')
    }
    ReinstallAgent         = @{
        Name = 'Reinstall agent'; Kind = 'RunCommand'; Disruptive = $true; NeedsToken = $true; Waves = $true
        Description = 'Removes the AVD agent, boot loader and SxS stack, then installs the current agent from Microsoft with a registration token and restarts the VM, same as Microsoft''s own reinstall steps. The session host and its user assignment stay. The VM restart disconnects a connected user.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/retrieveRegistrationToken/action', 'Microsoft.DesktopVirtualization/hostpools/write')
        VmActions = $script:AhmRunCommandActions + $script:AhmManagedRunCommandActions + @('Microsoft.Compute/virtualMachines/restart/action')
    }
    # Same mechanics as ReinstallAgent (it always installs Microsoft's current download, Agent/BootLoader
    # links in Settings.AgentDownload): a separate id so the button reads "Upgrade agent" when the reason
    # is a known newer Microsoft release (AgentUpdateAvailable), not "something about this host is broken".
    UpgradeAgent           = @{
        Name = 'Upgrade agent'; Kind = 'RunCommand'; Disruptive = $true; NeedsToken = $true; Waves = $true
        Description = 'Removes the current agent, boot loader and SxS stack, then installs Microsoft''s current release with a registration token and restarts the VM, same as Microsoft''s own reinstall steps. The session host and its user assignment stay. The VM restart disconnects a connected user.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/retrieveRegistrationToken/action', 'Microsoft.DesktopVirtualization/hostpools/write')
        VmActions = $script:AhmRunCommandActions + $script:AhmManagedRunCommandActions + @('Microsoft.Compute/virtualMachines/restart/action')
    }
    ReRegisterHost         = @{
        Name = 'Remove and re-register'; Kind = 'RunCommand'; Disruptive = $true; NeedsToken = $true; Waves = $true
        Description = 'Removes the session host from the pool, reinstalls the agent and restarts the VM so it registers again, then assigns the same user again. Use when an in-place reinstall did not help.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/retrieveRegistrationToken/action', 'Microsoft.DesktopVirtualization/hostpools/write',
            'Microsoft.DesktopVirtualization/hostpools/sessionhosts/delete', 'Microsoft.DesktopVirtualization/hostpools/sessionhosts/write')
        VmActions = $script:AhmRunCommandActions + $script:AhmManagedRunCommandActions + @('Microsoft.Compute/virtualMachines/restart/action')
    }
    ReinstallSxS           = @{
        Name = 'Reinstall SxS stack'; Kind = 'RunCommand'; Disruptive = $true
        Description = 'Reinstalls the SxS network stack from the installer the agent keeps on the VM, then restarts the agent.'
        PoolActions = @(); VmActions = $script:AhmRunCommandActions
    }
    RepairDomainJoin       = @{
        Name = 'Repair domain join'; Kind = 'RunCommand'; Disruptive = $true; NeedsCredential = 'DomainJoinRepair'
        Description = 'Finds how the VM is joined. AD DS or hybrid: repairs the computer''s secure channel with a domain account. Entra ID: leaves and rejoins by reinstalling the AADLoginForWindows extension.'
        PoolActions = @()
        VmActions = $script:AhmRunCommandActions + $script:AhmManagedRunCommandActions + @('Microsoft.Compute/virtualMachines/extensions/read', 'Microsoft.Compute/virtualMachines/extensions/write', 'Microsoft.Compute/virtualMachines/extensions/delete')
    }
    LogOffSession          = @{
        Name = 'Log off session'; Kind = 'Control'; Disruptive = $true; SessionScoped = $true
        Description = 'Logs off the selected sessions. Unsaved work in them is lost.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/sessionhosts/usersessions/delete'); VmActions = @()
    }
    RemoveSession          = @{
        Name = 'Remove session record'; Kind = 'Control'; Disruptive = $true; SessionScoped = $true
        Description = 'Force-removes the session records from AVD. Use for sessions AVD lists but the VM no longer has.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/sessionhosts/usersessions/delete'); VmActions = @()
    }
    EnableNewSessions      = @{
        Name = 'Turn off drain mode'; Kind = 'Control'; Disruptive = $false
        Description = 'Allows new sessions on the host again.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/sessionhosts/write'); VmActions = @()
    }
    AssignUser             = @{
        Name = 'Assign user'; Kind = 'Control'; Disruptive = $false; NeedsUser = $true; SingleHost = $true
        Description = 'Assigns a user to this personal desktop, replacing any current assignment.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/sessionhosts/write'); VmActions = @()
    }
    StartVm                = @{
        Name = 'Start VM'; Kind = 'Vm'; Disruptive = $false
        Description = 'Starts the VM.'
        PoolActions = @(); VmActions = @('Microsoft.Compute/virtualMachines/start/action', 'Microsoft.Compute/virtualMachines/read')
    }
    StopVm                 = @{
        Name = 'Stop VM'; Kind = 'Vm'; Disruptive = $true
        Description = 'Deallocates the VM, so compute is no longer billed. Any active session is disconnected; unsaved work in it is lost. Also deallocates a VM that is stopped but still billed.'
        PoolActions = @(); VmActions = @('Microsoft.Compute/virtualMachines/deallocate/action', 'Microsoft.Compute/virtualMachines/read')
    }
    EnableStartVmOnConnect = @{
        Name = 'Turn on Start VM on Connect'; Kind = 'Control'; Disruptive = $false; PoolWide = $true
        Description = 'Turns on Start VM on Connect for the whole host pool so a deallocated VM starts when its user connects.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/write'); VmActions = @()
    }
    ReapplyVm              = @{
        Name = 'Reapply VM'; Kind = 'Vm'; Disruptive = $false
        Description = 'Reapplies the VM''s state in Azure, which can clear a failed provisioning state.'
        PoolActions = @(); VmActions = @('Microsoft.Compute/virtualMachines/reapply/action', 'Microsoft.Compute/virtualMachines/read')
    }
    RedeployVm             = @{
        Name = 'Redeploy VM'; Kind = 'Vm'; Disruptive = $true
        Description = 'Moves the VM to a new Azure host and restarts it. Temporary-disk data is lost. Last resort.'
        PoolActions = @(); VmActions = @('Microsoft.Compute/virtualMachines/redeploy/action', 'Microsoft.Compute/virtualMachines/read')
    }
    InstallWindowsUpdates  = @{
        Name = 'Install updates'; Kind = 'RunCommand'; Disruptive = $true
        Description = 'Downloads and installs pending Windows updates (not drivers or optional updates) directly on the VM, ahead of whatever Intune/WSUS deployment schedule would otherwise apply. Notes afterward if a restart is needed, but does not restart the VM itself.'
        PoolActions = @(); VmActions = $script:AhmRunCommandActions
    }
    CleanDisk              = @{
        Name = 'Clean up disk'; Kind = 'RunCommand'; Disruptive = $false
        Description = 'Frees space on C: safely: old Windows and SYSTEM temp files, the Windows Update download cache, DISM component cleanup, CBS and agent logs older than 30 days, and the assigned user''s Recycle Bin. User files are never touched.'
        PoolActions = @(); VmActions = $script:AhmRunCommandActions
    }
    SyncIntune             = @{
        Name = 'Start Intune sync'; Kind = 'RunCommand'; Disruptive = $false
        Description = 'Starts an Intune check-in on the VM (like Sync in Access work or school) and restarts the Intune Management Extension, so pending updates and policies are fetched.'
        PoolActions = @(); VmActions = $script:AhmRunCommandActions
    }
    SyncIntuneCloud        = @{
        Name = 'Ask Intune to sync'; Kind = 'Control'; Disruptive = $false
        Description = 'Sends Intune''s "Sync" device action through Microsoft Graph. The VM checks in the next time it is running; nothing runs on the VM now. Needs DeviceManagementManagedDevices.PrivilegedOperations.All.'
        PoolActions = @(); VmActions = @()
    }
    RemoveSessionHost      = @{
        Name = 'Remove session host record'; Kind = 'Control'; Disruptive = $false
        Description = 'Removes the session host from the host pool. The VM itself is not touched.'
        PoolActions = @('Microsoft.DesktopVirtualization/hostpools/sessionhosts/delete'); VmActions = @()
    }
}

function Get-AhmRemediationDefinition {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Id)
    $definition = $script:AhmRemediationCatalogue[$Id]
    if (-not $definition) { throw "Unknown remediation '$Id'." }
    $definition
}
