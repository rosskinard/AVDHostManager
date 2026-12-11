# The remediation engine. Invoke-AhmRemediation runs one remediation on one session host:
#   1. reads the host's live sessions and applies the session-safety rule (DESIGN.md §5)
#   2. starts the VM if a Run Command needs it running, and puts it back afterwards
#   3. runs the remediation's handler, recording every step
#   4. writes an audit entry and returns a result
# A dry run reads live state but changes nothing; each change becomes a "Would: …" step.

function Add-AhmStep {
    <#
    .SYNOPSIS
    Records a step and runs it, or in a dry run records "Would: …" and skips it.
    #>
    param(
        [Parameter(Mandatory)] [hashtable] $Context,
        [Parameter(Mandatory)] [string] $Description,
        [Parameter(Mandatory)] [scriptblock] $Action
    )
    if ($Context.DryRun) {
        $Context.Steps.Add("Would: $Description")
        return
    }
    $Context.Steps.Add($Description)
    & $Action
}

function Stop-AhmRemediation {
    <#
    .SYNOPSIS
    Ends the remediation without changing anything more, with a reason (outcome Skipped).
    #>
    param([Parameter(Mandatory)] [string] $Reason)
    throw [System.Management.Automation.ErrorRecord]::new([System.Exception]::new($Reason), 'AhmSkip', 'OperationStopped', $null)
}

function Get-AhmLiveSession {
    param([Parameter(Mandatory)] [hashtable] $Context)
    $wvd = $Context.Wvd
    @(Get-AzWvdUserSession @wvd -SessionHostName $Context.HostName -ErrorAction Stop | ConvertTo-AhmUserSession)
}

function Select-AhmTargetSession {
    <#
    .SYNOPSIS
    Which sessions a session-scoped remediation acts on.
    #>
    param(
        [object[]] $Sessions = @(),
        [string] $FindingId,
        [string] $AssignedUser,
        [string[]] $SessionIds
    )
    if ($SessionIds) { return @($Sessions | Where-Object { $_.SessionId -in $SessionIds }) }
    switch ($FindingId) {
        'ForeignSession' { return @($Sessions | Where-Object { $AssignedUser -and $_.User -ne $AssignedUser }) }
        'MultipleSessions' {
            # Keep the assigned user's newest session; act on the rest.
            $keep = @($Sessions | Where-Object { -not $AssignedUser -or $_.User -eq $AssignedUser } | Sort-Object CreateTime -Descending)[0]
            return @($Sessions | Where-Object { $_ -ne $keep })
        }
        default { return @($Sessions) }
    }
}

function Get-AhmRegistrationToken {
    <#
    .SYNOPSIS
    A registration token for the host pool: reuses the current one if it has an hour left, else creates one.
    Creating a token replaces the pool's previous one, so a batch fetches it once.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [System.Collections.Generic.List[string]] $Steps
    )
    $wvd = @{ HostPoolName = $HostPool.Name; ResourceGroupName = $HostPool.ResourceGroup; SubscriptionId = $HostPool.SubscriptionId }
    $current = $null
    try { $current = Get-AzWvdHostPoolRegistrationToken @wvd -ErrorAction Stop } catch { $current = $null }
    if ($current -and $current.Token -and $current.ExpirationTime -and ([datetime]$current.ExpirationTime).ToUniversalTime() -gt [datetime]::UtcNow.AddHours(1)) {
        if ($Steps) { $Steps.Add("Reused the host pool's current registration token (valid until $(([datetime]$current.ExpirationTime).ToUniversalTime().ToString('u'))).") }
        return [string]$current.Token
    }
    $info = New-AzWvdRegistrationInfo @wvd -ExpirationTime ([datetime]::UtcNow.AddHours(4)) -ErrorAction Stop
    if ($Steps) { $Steps.Add('Created a host pool registration token valid for 4 hours. It replaces the pool''s previous token.') }
    [string]$info.Token
}

function Invoke-AhmRemediation {
    <#
    .SYNOPSIS
    Runs one remediation on one session host and returns the result. -DryRun changes nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Row,
        [Parameter(Mandatory)] [string] $RemediationId,
        [Parameter(Mandatory)] $HostPool,
        [string] $FindingId,
        [string[]] $SessionIds,
        [switch] $Force,
        [switch] $DryRun,
        [pscredential] $Credential,
        [string] $AssignUser,
        [string] $RegistrationToken,
        [hashtable] $Settings = (Get-AhmSettings)
    )
    # For the Operations window's "Started"/"Finished" columns (DESIGN note in Operations.ps1): the
    # audit entry below is written once the remediation already ended, so without this it would have
    # no way to say when it actually began.
    $startedAt = [datetime]::UtcNow
    $definition = Get-AhmRemediationDefinition $RemediationId
    $context = @{
        Row               = $Row
        HostPool          = $HostPool
        Definition        = $definition
        RemediationId     = $RemediationId
        FindingId         = $FindingId
        DryRun            = [bool]$DryRun
        Force             = [bool]$Force
        Credential        = $Credential
        AssignUser        = $AssignUser
        RegistrationToken = $RegistrationToken
        Settings          = $Settings
        Steps             = [System.Collections.Generic.List[string]]::new()
        Message           = $null
        Output            = $null
        HostName          = $Row.HostName
        VmResourceId      = if ($Row.VmResourceId) { [string]$Row.VmResourceId } else { [string]$Row.ResourceId }
        Wvd               = @{ HostPoolName = $HostPool.Name; ResourceGroupName = $HostPool.ResourceGroup; SubscriptionId = $HostPool.SubscriptionId }
        Sessions          = @()
        TargetSessions    = @()
        InitialPower      = $null
        Location          = $null
        StartedVm         = $false
    }
    $outcome = 'Succeeded'
    $message = $null

    try {
        if (-not $HostPool.IsPersonal) { Stop-AhmRemediation 'Pooled host pools are read-only in this tool.' }

        # 1. Session safety.
        if ($definition.Disruptive -or $definition.SessionScoped) {
            $context.Sessions = @(Get-AhmLiveSession -Context $context)
            $context.TargetSessions = if ($definition.SessionScoped) {
                @(Select-AhmTargetSession -Sessions $context.Sessions -FindingId $FindingId -AssignedUser $Row.AssignedUser -SessionIds $SessionIds)
            }
            else { $context.Sessions }
            if ($definition.SessionScoped -and $context.TargetSessions.Count -eq 0) { Stop-AhmRemediation 'There are no sessions to act on any more.' }
            $active = @($context.TargetSessions | Where-Object State -eq 'Active')
            if ($active.Count) {
                $who = ($active | ForEach-Object User | Sort-Object -Unique) -join ', '
                $wait = [int]$Settings.ForceWaitMinutes
                if (-not $Force) { Stop-AhmRemediation "$who has an active session. Tick Force to message them and go ahead after $wait minutes." }
                Add-AhmStep $context "Message $who and wait $wait minutes" {
                    $wvd = $context.Wvd
                    $body = [string]::Format([string]$Settings.UserMessage.Body, $wait)
                    foreach ($session in $active) {
                        Send-AzWvdUserSessionMessage @wvd -SessionHostName $context.HostName -UserSessionId $session.SessionId -MessageTitle $Settings.UserMessage.Title -MessageBody $body -ErrorAction Stop
                    }
                    Start-Sleep -Seconds ($wait * 60)
                }
            }
        }

        # 2. Power: Run Command needs a running VM.
        if ($definition.Kind -eq 'RunCommand') {
            $live = Get-AhmVmLiveState -VmResourceId $context.VmResourceId
            $context.InitialPower = $live.PowerState
            $context.Location = $live.Location
            if ($live.PowerState -ne 'running') {
                Add-AhmStep $context "Start the VM (it is $($live.PowerState)); it is put back afterwards" {
                    Invoke-AhmVmAction -VmResourceId $context.VmResourceId -Action start
                }
                $context.StartedVm = -not $context.DryRun
            }
        }

        # 3. The remediation itself.
        & $script:AhmRemediationHandlers[$RemediationId] $context
    }
    catch {
        $outcome = if ($_.FullyQualifiedErrorId -like 'AhmSkip*') { 'Skipped' } else { 'Failed' }
        $message = $_.Exception.Message
    }
    finally {
        # Put the VM back the way it was found.
        if ($definition.Kind -eq 'RunCommand' -and $context.InitialPower -in 'deallocated', 'stopped') {
            $restore = if ($context.InitialPower -eq 'deallocated') { 'deallocate' } else { 'powerOff' }
            try {
                if ($context.DryRun -or $context.StartedVm) {
                    Add-AhmStep $context "Return the VM to $($context.InitialPower)" {
                        Invoke-AhmVmAction -VmResourceId $context.VmResourceId -Action $restore
                    }
                }
            }
            catch {
                $outcome = 'Failed'
                $message = "$message The VM was left running: $($_.Exception.Message)".Trim()
            }
        }
    }

    if ($outcome -eq 'Succeeded' -and $context.DryRun) { $outcome = 'DryRun' }
    if (-not $message) {
        $message = if ($context.Message) { $context.Message }
        elseif ($outcome -eq 'DryRun') { 'Dry run: nothing was changed.' }
        else { 'Done.' }
    }
    $result = [pscustomobject]@{
        Time          = [datetime]::UtcNow
        StartedAt     = $startedAt
        VmName        = $Row.VmName
        HostName      = $Row.HostName
        Action        = $definition.Name
        RemediationId = $RemediationId
        Outcome       = $outcome
        Message       = $message
        Steps         = $context.Steps.ToArray()
        StepsText     = $context.Steps -join [Environment]::NewLine
        Output        = $context.Output
        DryRun        = $context.DryRun
    }
    try {
        Write-AhmAudit -Action $RemediationId -Target $Row.HostName -HostPool $HostPool.Id -Outcome $outcome -Message $message -DryRun $context.DryRun `
            -Steps $result.Steps -Output ([string]$context.Output) -StartedAt $startedAt `
            -Parameters @{ FindingId = $FindingId; Force = [bool]$Force; SessionIds = ($SessionIds -join ','); AssignUser = $AssignUser; Credential = $Credential }
    }
    catch { Write-Warning "The audit entry was not written: $($_.Exception.Message)" }
    $result
}

function Assert-AhmScriptResult {
    <#
    .SYNOPSIS
    Keeps a remote script's output for the audit log and fails the remediation if the script failed.
    #>
    param([Parameter(Mandatory)] [hashtable] $Context, $Result)
    if (-not $Result) { return }
    $Context.Output = (@($Context.Output, $Result.StdOut) | Where-Object { $_ }) -join "`n"
    foreach ($step in @($Result.Data.steps)) { if ($step) { $Context.Steps.Add("  $step") } }
    if (-not $Result.Succeeded) { throw $Result.Message }
    $Context.Message = $Result.Message
}

function Assert-AhmVmPowerState {
    <#
    .SYNOPSIS
    Reads the VM back after a power action and fails the remediation if it is not in the expected
    state. The ARM operation reporting "succeeded" is not, on its own, taken as proof the VM actually
    ended up where it should have.
    #>
    param([Parameter(Mandatory)] [hashtable] $Context, [Parameter(Mandatory)] [string] $Expect, [Parameter(Mandatory)] [string] $Verb)
    if ($Context.DryRun) { return }
    $after = Get-AhmVmLiveState -VmResourceId $Context.VmResourceId
    if ($after.PowerState -ne $Expect) {
        throw "Azure reported the VM as $Verb, but it now shows $($after.PowerState), not $Expect."
    }
}

function Invoke-AhmAgentInstall {
    param([Parameter(Mandatory)] [hashtable] $Context)
    $token = $Context.RegistrationToken
    if (-not $token -and -not $Context.DryRun) { $token = Get-AhmRegistrationToken -HostPool $Context.HostPool -Steps $Context.Steps }
    if ($Context.DryRun -and -not $token) { $Context.Steps.Add('Would: reuse the host pool''s registration token, or create one valid for 4 hours') }
    $script:AhmLastScriptResult = $null
    Add-AhmStep $Context 'Remove the agent, boot loader and SxS stack, then install the current agent from Microsoft' {
        $script:AhmLastScriptResult = Invoke-AhmManagedRunCommand -VmResourceId $Context.VmResourceId -Location $Context.Location -ScriptName 'Reinstall-Agent' `
            -Parameters @{ AgentUrl = $Context.Settings.AgentDownload.AgentUrl; BootLoaderUrl = $Context.Settings.AgentDownload.BootLoaderUrl } `
            -ProtectedParameters @{ RegistrationToken = $token }
    }
    Assert-AhmScriptResult $Context $script:AhmLastScriptResult
    # Microsoft's own reinstall steps restart the VM after installing the agent and boot loader, before
    # the host registers again (learn.microsoft.com/azure/virtual-desktop/troubleshoot-agent, "Step 4:
    # Reinstall the agent and boot loader"): the freshly-installed agent is not reliably running until
    # the VM comes back up, so without this the host can sit on the old version, Unavailable, no matter
    # how long you wait. The restart can't happen from inside the Run Command script itself (that would
    # cut the command off before it could report back), so it happens here instead, after the install
    # reported success.
    Add-AhmStep $Context 'Restart the VM so the new agent actually starts' { Invoke-AhmVmAction -VmResourceId $Context.VmResourceId -Action restart }
    Assert-AhmVmPowerState $Context -Expect 'running' -Verb 'restarted'
    if (-not $Context.DryRun) {
        $Context.Message = "$($Context.Message) The VM restarted; the host usually shows Available again within a few minutes."
    }
}

$script:AhmRemediationHandlers = @{
    SyncIntuneCloud        = {
        param($ctx)
        $device = $ctx.Row.Intune
        if (-not $device -or $device.Status -ne 'Found' -or -not $device.DeviceId) { Stop-AhmRemediation 'This VM has no Intune device record, so there is nothing to sync. Refresh to read Intune again.' }
        Add-AhmStep $ctx "Ask Intune to sync device $($device.Name)" { Invoke-AhmIntuneSync -DeviceId $device.DeviceId }
        $ctx.Message = if ($ctx.Row.PowerState -and $ctx.Row.PowerState -ne 'running') { "Sync requested. The VM is $($ctx.Row.PowerState): it checks in after it starts." } else { 'Sync requested. The VM usually checks in within a few minutes.' }
    }

    EnableNewSessions      = {
        param($ctx)
        Add-AhmStep $ctx 'Allow new sessions on the host' {
            $wvd = $ctx.Wvd
            $null = Update-AzWvdSessionHost @wvd -Name $ctx.HostName -AllowNewSession:$true -ErrorAction Stop
        }
        $ctx.Message = 'New sessions are allowed again.'
    }

    AssignUser             = {
        param($ctx)
        $user = ([string]$ctx.AssignUser).Trim()
        if ($user -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { Stop-AhmRemediation "'$user' is not a user principal name (name@domain)." }
        $previous = [string]$ctx.Row.AssignedUser
        $what = if ($previous) { "Assign $user (replacing $previous)" } else { "Assign $user" }
        Add-AhmStep $ctx $what {
            $wvd = $ctx.Wvd
            $null = Update-AzWvdSessionHost @wvd -Name $ctx.HostName -AssignedUser $user -Force:([bool]$previous) -ErrorAction Stop
        }
        $ctx.Message = "Assigned to $user."
    }

    LogOffSession          = {
        param($ctx)
        foreach ($session in $ctx.TargetSessions) {
            Add-AhmStep $ctx "Log off $($session.User) (session $($session.SessionId), $($session.State))" {
                $wvd = $ctx.Wvd
                Remove-AzWvdUserSession @wvd -SessionHostName $ctx.HostName -Id $session.SessionId -ErrorAction Stop
            }
        }
        $ctx.Message = "Logged off $($ctx.TargetSessions.Count) session(s)."
    }

    RemoveSession          = {
        param($ctx)
        foreach ($session in $ctx.TargetSessions) {
            Add-AhmStep $ctx "Force-remove the session record for $($session.User) (session $($session.SessionId), $($session.State))" {
                $wvd = $ctx.Wvd
                Remove-AzWvdUserSession @wvd -SessionHostName $ctx.HostName -Id $session.SessionId -Force -ErrorAction Stop
            }
        }
        $ctx.Message = "Removed $($ctx.TargetSessions.Count) session record(s)."
    }

    StartVm                = {
        param($ctx)
        $live = Get-AhmVmLiveState -VmResourceId $ctx.VmResourceId
        if ($live.PowerState -eq 'running') { Stop-AhmRemediation 'The VM is already running.' }
        Add-AhmStep $ctx "Start the VM (it is $($live.PowerState))" { Invoke-AhmVmAction -VmResourceId $ctx.VmResourceId -Action start }
        # Azure's own "succeeded" on the start operation is not taken on trust: read the VM back.
        Assert-AhmVmPowerState $ctx -Expect 'running' -Verb 'started'
        $ctx.Message = 'The VM is running.'
    }

    RestartVm              = {
        param($ctx)
        $live = Get-AhmVmLiveState -VmResourceId $ctx.VmResourceId
        if ($live.PowerState -ne 'running') { Stop-AhmRemediation "The VM is $($live.PowerState), not running. Use Start VM instead." }
        Add-AhmStep $ctx 'Restart the VM' { Invoke-AhmVmAction -VmResourceId $ctx.VmResourceId -Action restart }
        Assert-AhmVmPowerState $ctx -Expect 'running' -Verb 'restarted'
        $ctx.Message = 'The VM restarted.'
    }

    StopVm                 = {
        param($ctx)
        $live = Get-AhmVmLiveState -VmResourceId $ctx.VmResourceId
        if ($live.PowerState -eq 'deallocated') { Stop-AhmRemediation 'The VM is already deallocated.' }
        Add-AhmStep $ctx "Stop (deallocate) the VM (it is $($live.PowerState))" { Invoke-AhmVmAction -VmResourceId $ctx.VmResourceId -Action deallocate }
        Assert-AhmVmPowerState $ctx -Expect 'deallocated' -Verb 'stopped'
        $ctx.Message = 'The VM is deallocated.'
    }

    ReapplyVm              = {
        param($ctx)
        Add-AhmStep $ctx 'Reapply the VM' { Invoke-AhmVmAction -VmResourceId $ctx.VmResourceId -Action reapply }
        if (-not $ctx.DryRun) {
            $after = Get-AhmVmLiveState -VmResourceId $ctx.VmResourceId
            if ($after.ProvisioningState -ne 'Succeeded') {
                throw "Azure reported the reapply as finished, but the VM's provisioning state is still $($after.ProvisioningState), not Succeeded."
            }
        }
        $ctx.Message = 'The VM was reapplied.'
    }

    RedeployVm             = {
        param($ctx)
        Add-AhmStep $ctx 'Redeploy the VM to a new Azure host' { Invoke-AhmVmAction -VmResourceId $ctx.VmResourceId -Action redeploy -TimeoutSeconds 3600 }
        # Redeploy ends with the VM started on its new host, so the same running check applies.
        Assert-AhmVmPowerState $ctx -Expect 'running' -Verb 'redeployed'
        $ctx.Message = 'The VM was redeployed.'
    }

    EnableStartVmOnConnect = {
        param($ctx)
        if ($ctx.HostPool.StartVMOnConnect) { Stop-AhmRemediation 'Start VM on Connect is already on for this host pool.' }
        Add-AhmStep $ctx "Turn on Start VM on Connect for host pool $($ctx.HostPool.Name)" {
            $null = Update-AzWvdHostPool -Name $ctx.HostPool.Name -ResourceGroupName $ctx.HostPool.ResourceGroup -SubscriptionId $ctx.HostPool.SubscriptionId -StartVMOnConnect:$true -ErrorAction Stop
        }
        $ctx.Message = 'Start VM on Connect is on. The Azure Virtual Desktop service principal also needs the "Desktop Virtualization Power On Contributor" role over the VMs.'
    }

    RemoveSessionHost      = {
        param($ctx)
        Add-AhmStep $ctx 'Remove the session host from the host pool' {
            $wvd = $ctx.Wvd
            Remove-AzWvdSessionHost @wvd -Name $ctx.HostName -Force -ErrorAction Stop
        }
        $ctx.Message = 'The session host record was removed.'
    }

    RestartAgentServices   = {
        param($ctx)
        $script:AhmLastScriptResult = $null
        Add-AhmStep $ctx 'Restart the agent services on the VM' {
            $script:AhmLastScriptResult = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Restart-AgentServices'
        }
        Assert-AhmScriptResult $ctx $script:AhmLastScriptResult
    }

    ReinstallSxS           = {
        param($ctx)
        $script:AhmLastScriptResult = $null
        Add-AhmStep $ctx 'Reinstall the SxS network stack' {
            $script:AhmLastScriptResult = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Reinstall-SxS'
        }
        Assert-AhmScriptResult $ctx $script:AhmLastScriptResult
    }

    CleanDisk              = {
        param($ctx)
        $script:AhmLastScriptResult = $null
        Add-AhmStep $ctx 'Clean up C: (temp files, update cache, component store, old logs, the assigned user''s Recycle Bin)' {
            $script:AhmLastScriptResult = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Clear-DiskSpace' `
                -Parameters @{ AssignedUser = [string]$ctx.Row.AssignedUser } -TimeoutSeconds 3600
        }
        Assert-AhmScriptResult $ctx $script:AhmLastScriptResult
    }

    SyncIntune             = {
        param($ctx)
        $script:AhmLastScriptResult = $null
        Add-AhmStep $ctx 'Start an Intune sync on the VM' {
            $script:AhmLastScriptResult = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Sync-Intune'
        }
        Assert-AhmScriptResult $ctx $script:AhmLastScriptResult
    }

    InstallWindowsUpdates  = {
        param($ctx)
        $script:AhmLastScriptResult = $null
        Add-AhmStep $ctx 'Download and install pending Windows updates on the VM' {
            $script:AhmLastScriptResult = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Install-WindowsUpdates' -TimeoutSeconds 3600
        }
        if ($script:AhmLastScriptResult) {
            $script:AhmLastScriptResult.Message = Add-AhmWindowsUpdateErrorText $script:AhmLastScriptResult.Message
        }
        Assert-AhmScriptResult $ctx $script:AhmLastScriptResult
    }

    ReinstallAgent         = {
        param($ctx)
        Invoke-AhmAgentInstall -Context $ctx
    }

    UpgradeAgent           = {
        param($ctx)
        Invoke-AhmAgentInstall -Context $ctx
    }

    ReRegisterHost         = {
        param($ctx)
        $saved = [string]$ctx.Row.AssignedUser
        $wvd = $ctx.Wvd
        $ctx.Removed = $false
        try {
            Add-AhmStep $ctx "Remove the session host from the pool (assigned user saved: $(if ($saved) { $saved } else { 'none' }))" {
                Remove-AzWvdSessionHost @wvd -Name $ctx.HostName -Force -ErrorAction Stop
                $ctx.Removed = $true
            }
            Invoke-AhmAgentInstall -Context $ctx
            Add-AhmStep $ctx 'Wait up to 20 minutes for the host to register again' {
                $deadline = [datetime]::UtcNow.AddMinutes(20)
                $back = $null
                while (-not $back -and [datetime]::UtcNow -lt $deadline) {
                    Start-Sleep -Seconds 30
                    try { $back = Get-AzWvdSessionHost @wvd -Name $ctx.HostName -ErrorAction Stop } catch { $back = $null }
                }
                if (-not $back) { throw 'The host did not register again within 20 minutes.' }
            }
            if ($saved) {
                Add-AhmStep $ctx "Assign $saved again" {
                    $null = Update-AzWvdSessionHost @wvd -Name $ctx.HostName -AssignedUser $saved -ErrorAction Stop
                }
            }
            $ctx.Message = if ($saved) { "Re-registered and assigned to $saved again." } else { 'Re-registered.' }
        }
        catch {
            if ($ctx.Removed -and $saved) { throw "$($_.Exception.Message) The host was removed from the pool and was assigned to $saved. Assign it again once it registers." }
            throw
        }
    }

    RepairDomainJoin       = {
        param($ctx)
        if ($ctx.DryRun) {
            $ctx.Steps.Add('Would: find how the VM is joined (dsregcmd /status, Test-ComputerSecureChannel)')
            $ctx.Steps.Add('Would: AD DS or hybrid: repair the secure channel with the domain account; hybrid also re-runs the Entra device join')
            $ctx.Steps.Add('Would: Entra ID only: leave Entra ID, then reinstall the AADLoginForWindows extension to rejoin')
            return
        }
        $ctx.Steps.Add('Find how the VM is joined')
        $detect = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Repair-DomainJoin' -Parameters @{ Mode = 'Detect' }
        if (-not $detect.Succeeded) { throw $detect.Message }
        $state = $detect.Data
        $ctx.Steps.Add("  Join type $($state.joinType); AD DS secure channel healthy: $($state.secureChannel).")
        switch ($state.joinType) {
            { $_ -in 'ActiveDirectory', 'Hybrid' } {
                if ($state.secureChannel -and $state.joinType -eq 'ActiveDirectory') { Stop-AhmRemediation 'The AD DS secure channel is healthy; nothing to repair.' }
                $credential = Get-AhmCredential -Purpose 'DomainJoinRepair' -Settings $ctx.Settings -PromptedCredential $ctx.Credential
                $ctx.Steps.Add("Repair the AD DS secure channel as $($credential.UserName)")
                $repair = Invoke-AhmManagedRunCommand -VmResourceId $ctx.VmResourceId -Location $ctx.Location -ScriptName 'Repair-DomainJoin' `
                    -Parameters @{ Mode = 'RepairDomain' } `
                    -ProtectedParameters @{ DomainUser = $credential.UserName; DomainPassword = $credential.GetNetworkCredential().Password }
                Assert-AhmScriptResult $ctx $repair
            }
            'EntraID' {
                $ctx.Steps.Add('Leave Entra ID on the VM')
                $leave = Invoke-AhmRunCommand -VmResourceId $ctx.VmResourceId -ScriptName 'Repair-DomainJoin' -Parameters @{ Mode = 'LeaveEntra' }
                Assert-AhmScriptResult $ctx $leave
                $ctx.Steps.Add('Reinstall the AADLoginForWindows extension to rejoin Entra ID')
                Reset-AhmAadLoginExtension -VmResourceId $ctx.VmResourceId -Location $ctx.Location
                $ctx.Message = 'The VM left Entra ID and the AADLoginForWindows extension was reinstalled to rejoin it.'
            }
            default {
                $ctx.Steps.Add('The VM is not joined; reinstall the AADLoginForWindows extension in case an Entra join failed')
                Reset-AhmAadLoginExtension -VmResourceId $ctx.VmResourceId -Location $ctx.Location
                $ctx.Message = 'The VM was not joined to anything. The AADLoginForWindows extension was reinstalled; if this host should be AD DS joined, it has to be joined again by hand.'
            }
        }
    }
}
