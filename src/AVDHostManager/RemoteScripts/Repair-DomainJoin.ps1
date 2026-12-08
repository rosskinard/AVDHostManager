# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM).
#   Detect        report how the VM is joined and whether the AD DS secure channel works
#   RepairDomain  repair the AD DS secure channel (credentials arrive as protected parameters);
#                 on hybrid-joined VMs also re-run the Entra device join
#   LeaveEntra    leave Entra ID, before the AADLoginForWindows extension is reinstalled
param(
    [string] $Mode = 'Detect',
    [string] $DomainUser,
    [string] $DomainPassword
)
$ErrorActionPreference = 'Stop'
$result = @{ ok = $false; message = ''; joinType = 'None'; domainJoined = $false; entraJoined = $false; secureChannel = $null; steps = @() }

function Read-JoinState {
    $status = (dsregcmd /status 2>&1) | Out-String
    $entra = $status -match 'AzureAdJoined\s*:\s*YES'
    $domain = $status -match 'DomainJoined\s*:\s*YES'
    $script:result.entraJoined = [bool]$entra
    $script:result.domainJoined = [bool]$domain
    if ($entra -and $domain) { $script:result.joinType = 'Hybrid' }
    elseif ($domain) { $script:result.joinType = 'ActiveDirectory' }
    elseif ($entra) { $script:result.joinType = 'EntraID' }
    else { $script:result.joinType = 'None' }
    if ($domain) {
        try { $script:result.secureChannel = [bool](Test-ComputerSecureChannel) } catch { $script:result.secureChannel = $false }
    }
}

try {
    Read-JoinState
    switch ($Mode) {
        'Detect' {
            $result.ok = $true
            $result.message = "Join type: $($result.joinType)."
            if ($result.domainJoined) { $result.message += " AD DS secure channel healthy: $($result.secureChannel)." }
        }
        'RepairDomain' {
            if (-not $result.domainJoined) { throw 'The VM is not joined to AD DS, so there is no secure channel to repair.' }
            if (-not $result.secureChannel) {
                if (-not $DomainUser -or -not $DomainPassword) { throw 'A domain account is needed to repair the secure channel.' }
                $credential = New-Object System.Management.Automation.PSCredential ($DomainUser, (ConvertTo-SecureString $DomainPassword -AsPlainText -Force))
                $repaired = Test-ComputerSecureChannel -Repair -Credential $credential
                $result.steps += "Secure channel repair returned $repaired."
            }
            else {
                $result.steps += 'The secure channel was already healthy.'
            }
            if ($result.joinType -eq 'Hybrid') {
                $null = (dsregcmd /join 2>&1) | Out-String
                $result.steps += 'Ran dsregcmd /join.'
            }
            Read-JoinState
            $result.ok = [bool]$result.secureChannel
            if ($result.ok) { $result.message = "The AD DS secure channel is healthy. Join type now: $($result.joinType)." }
            else { $result.message = 'The secure channel is still broken after the repair attempt.' }
        }
        'LeaveEntra' {
            $null = (dsregcmd /leave 2>&1) | Out-String
            $result.steps += 'Ran dsregcmd /leave.'
            Read-JoinState
            $result.ok = -not $result.entraJoined
            if ($result.ok) { $result.message = 'The VM left Entra ID.' } else { $result.message = 'The VM still reports as Entra ID joined after dsregcmd /leave.' }
        }
        default { throw "Unknown mode '$Mode'." }
    }
}
catch {
    $result.message = "Domain join work failed: $($_.Exception.Message)"
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
