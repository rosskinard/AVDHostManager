# What the signed-in operator may do, read from Azure's effective-permissions API at the host pool and
# at each VM resource group. Actions they lack are greyed out in the GUI with the missing action named.
# Resource-level role assignments on single VMs are not read, so this is a guide, not a guarantee:
# Azure still refuses anything the operator is not allowed to do.

function Get-AhmEffectivePermission {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Scope)
    $response = Invoke-AhmArm -Method GET -Path "$($Scope.TrimEnd('/'))/providers/Microsoft.Authorization/permissions?api-version=2022-04-01"
    @($response.value | ForEach-Object {
            [pscustomobject]@{ Actions = @($_.actions); NotActions = @($_.notActions) }
        })
}

function Test-AhmPermission {
    [CmdletBinding()]
    param(
        [object[]] $Permissions = @(),
        [Parameter(Mandatory)] [string] $Action
    )
    foreach ($permission in $Permissions) {
        $granted = $false
        foreach ($pattern in $permission.Actions) { if ($Action -like $pattern) { $granted = $true; break } }
        if (-not $granted) { continue }
        $denied = $false
        foreach ($pattern in $permission.NotActions) { if ($Action -like $pattern) { $denied = $true; break } }
        if (-not $denied) { return $true }
    }
    $false
}

function Get-AhmResourceGroupScope {
    param([string] $ResourceId)
    $parts = ([string]$ResourceId).Split('/')
    if ($parts.Count -lt 5) { return $null }
    ('/subscriptions/{0}/resourceGroups/{1}' -f $parts[2], $parts[4]).ToLowerInvariant()
}

function Get-AhmAccess {
    <#
    .SYNOPSIS
    Effective permissions at the host pool and at every resource group that holds one of its VMs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $HostPool,
        [string[]] $VmResourceId = @()
    )
    $groups = @{}
    foreach ($scope in @($VmResourceId | ForEach-Object { Get-AhmResourceGroupScope $_ } | Where-Object { $_ } | Sort-Object -Unique)) {
        $groups[$scope] = Get-AhmEffectivePermission -Scope $scope
    }
    [pscustomobject]@{
        Pool     = Get-AhmEffectivePermission -Scope $HostPool.Id
        VmGroups = $groups
    }
}

function Get-AhmMissingAction {
    <#
    .SYNOPSIS
    The RBAC actions a remediation needs on one host that the operator lacks.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Access,
        [Parameter(Mandatory)] [string] $RemediationId,
        $Row
    )
    $definition = Get-AhmRemediationDefinition $RemediationId
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($action in $definition.PoolActions) {
        if (-not (Test-AhmPermission -Permissions $Access.Pool -Action $action)) { $missing.Add($action) }
    }
    $vmActions = @($definition.VmActions)
    if ($definition.Kind -eq 'RunCommand' -and $Row -and $Row.PowerState -ne 'running') { $vmActions += $script:AhmPowerRestoreActions }
    if ($vmActions) {
        $scope = Get-AhmResourceGroupScope $Row.VmResourceId
        $permissions = if ($scope -and $Access.VmGroups.ContainsKey($scope)) { $Access.VmGroups[$scope] } else { @() }
        foreach ($action in $vmActions) {
            if (-not (Test-AhmPermission -Permissions $permissions -Action $action)) { $missing.Add($action) }
        }
    }
    $missing.ToArray()
}

function Set-AhmRowAccess {
    <#
    .SYNOPSIS
    Marks each remediation on each row as allowed or not, with the reason shown as the button's tooltip.
    #>
    [CmdletBinding()]
    param(
        [object[]] $Rows = @(),
        $Access,
        [Parameter(Mandatory)] $HostPool,
        [switch] $AccessUnknown
    )
    foreach ($row in $Rows) {
        foreach ($finding in @($row.Findings)) {
            foreach ($remediation in @($finding.Remediations)) {
                $definition = Get-AhmRemediationDefinition $remediation.Id
                if (-not $HostPool.IsPersonal) {
                    $remediation.Allowed = $false
                    $remediation.Reason = 'Pooled host pools are read-only in this tool.'
                    continue
                }
                if ($AccessUnknown -or -not $Access) {
                    $remediation.Allowed = $true
                    $remediation.Reason = "$($definition.Description) (Your permissions could not be checked; Azure will refuse anything you are not allowed to do.)"
                    continue
                }
                $missing = @(Get-AhmMissingAction -Access $Access -RemediationId $remediation.Id -Row $row)
                $remediation.Allowed = $missing.Count -eq 0
                $remediation.Reason = if ($missing.Count) { "You don't have permission: $($missing -join ', ')." } else { $definition.Description }
            }
        }
        # Start/Stop/Restart VM: always offered for the selected host, not tied to a finding. Permission
        # can only take away what the current power state already allowed (see Get-AhmPowerActions);
        # it never grants back an action the power state itself rules out (e.g. Start on a running VM).
        foreach ($action in @($row.PowerActions)) {
            if (-not $HostPool.IsPersonal) {
                $action.Allowed = $false
                $action.Reason = 'Pooled host pools are read-only in this tool.'
                continue
            }
            if (-not $action.Allowed) { continue }
            if ($AccessUnknown -or -not $Access) {
                $action.Reason = "$($action.Reason) (Your permissions could not be checked; Azure will refuse anything you are not allowed to do.)"
                continue
            }
            $missing = @(Get-AhmMissingAction -Access $Access -RemediationId $action.Id -Row $row)
            if ($missing.Count) {
                $action.Allowed = $false
                $action.Reason = "You don't have permission: $($missing -join ', ')."
            }
        }
    }
}
