# Azure Resource Manager calls by full resource path. Compute operations go through REST rather than
# the Az.Compute cmdlets so every call names its own subscription: batches run in parallel, and
# switching the shared Az context per VM would race.

$script:AhmComputeApiVersion = '2024-07-01'

function Get-AhmHeaderValue {
    param($Response, [Parameter(Mandatory)] [string] $Name)
    $headers = $Response.Headers
    if ($null -eq $headers) { return $null }
    if ($headers -is [System.Net.Http.Headers.HttpHeaders]) {
        $values = $null
        if ($headers.TryGetValues($Name, [ref]$values)) { return @($values)[0] }
        return $null
    }
    if ($headers -is [System.Collections.IDictionary]) {
        foreach ($key in $headers.Keys) { if ($key -eq $Name) { return @($headers[$key])[0] } }
    }
    $null
}

function Get-AhmArmErrorMessage {
    param($Response)
    $code = [int]$Response.StatusCode
    try {
        $body = $Response.Content | ConvertFrom-Json -ErrorAction Stop
        if ($body.error.message) { return "Azure returned $code ($($body.error.code)): $($body.error.message)" }
    }
    catch { }
    "Azure returned HTTP $code."
}

function ConvertFrom-AhmArmContent {
    param($Response)
    if (-not $Response -or [string]::IsNullOrWhiteSpace($Response.Content)) { return $null }
    $Response.Content | ConvertFrom-Json -Depth 50
}

function Wait-AhmArmOperation {
    <#
    .SYNOPSIS
    Follows an Azure long-running operation (Azure-AsyncOperation or Location header) to the end.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Response,
        [int] $TimeoutSeconds = 1800
    )
    $asyncUrl = Get-AhmHeaderValue $Response 'Azure-AsyncOperation'
    $locationUrl = Get-AhmHeaderValue $Response 'Location'
    $pollUrl = if ($asyncUrl) { $asyncUrl } else { $locationUrl }
    if (-not $pollUrl) { return $Response }
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $last = $Response
    while ($true) {
        if ([datetime]::UtcNow -gt $deadline) { throw "Timed out after $TimeoutSeconds seconds waiting for Azure to finish the operation." }
        $retryAfter = Get-AhmHeaderValue $last 'Retry-After'
        $delay = if ($retryAfter -as [int]) { [math]::Min([math]::Max([int]$retryAfter, 2), 30) } else { 5 }
        Start-Sleep -Seconds $delay
        $poll = Invoke-AzRestMethod -Method GET -Uri $pollUrl -ErrorAction Stop
        $code = [int]$poll.StatusCode
        if ($code -ge 400) { throw (Get-AhmArmErrorMessage $poll) }
        if ($asyncUrl) {
            $status = (ConvertFrom-AhmArmContent $poll).status
            if ($status -eq 'Succeeded') {
                if ($locationUrl) {
                    $final = Invoke-AzRestMethod -Method GET -Uri $locationUrl -ErrorAction Stop
                    if ([int]$final.StatusCode -eq 200 -and $final.Content) { return $final }
                }
                return $poll
            }
            if ($status -in 'Failed', 'Canceled') {
                $detail = (ConvertFrom-AhmArmContent $poll).error.message
                throw "The Azure operation ended as $status. $detail".Trim()
            }
        }
        elseif ($code -in 200, 204) {
            return $poll
        }
        $last = $poll
    }
}

function Invoke-AhmArm {
    <#
    .SYNOPSIS
    Calls Azure Resource Manager by path and returns the parsed body. -Wait follows long-running operations.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateSet('GET', 'PUT', 'POST', 'PATCH', 'DELETE')] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,
        $Body,
        [switch] $Wait,
        [int] $TimeoutSeconds = 1800
    )
    $params = @{ Method = $Method; Path = $Path; ErrorAction = 'Stop' }
    if ($null -ne $Body) { $params.Payload = $Body | ConvertTo-Json -Depth 20 -Compress }
    # Throttled (429): wait as Azure asks (or back off) and try again, up to 5 times.
    for ($attempt = 1; ; $attempt++) {
        $response = Invoke-AzRestMethod @params
        if ([int]$response.StatusCode -ne 429 -or $attempt -ge 6) { break }
        $retryAfter = Get-AhmHeaderValue $response 'Retry-After'
        $delay = if ($retryAfter -as [int]) { [math]::Min([int]$retryAfter, 120) } else { [math]::Min(5 * [math]::Pow(2, $attempt - 1), 60) }
        Start-Sleep -Seconds $delay
    }
    $code = [int]$response.StatusCode
    if ($code -ge 400) { throw (Get-AhmArmErrorMessage $response) }
    if ($Wait -and $code -in 201, 202) { $response = Wait-AhmArmOperation -Response $response -TimeoutSeconds $TimeoutSeconds }
    ConvertFrom-AhmArmContent $response
}

function Invoke-AhmVmAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $VmResourceId,
        [Parameter(Mandatory)] [ValidateSet('start', 'restart', 'deallocate', 'powerOff', 'reapply', 'redeploy')] [string] $Action,
        [int] $TimeoutSeconds = 1800
    )
    $null = Invoke-AhmArm -Method POST -Path "$($VmResourceId)/$($Action)?api-version=$script:AhmComputeApiVersion" -Wait -TimeoutSeconds $TimeoutSeconds
}

function Get-AhmVmLiveState {
    <#
    .SYNOPSIS
    Power state, provisioning state and location straight from the VM (Resource Graph can lag by
    minutes). Used both before a VM-kind remediation (to check it applies) and after one (to verify
    it actually did what it set out to do, rather than trusting the ARM operation's own "succeeded").
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $VmResourceId)
    $vm = Invoke-AhmArm -Method GET -Path "$($VmResourceId)?`$expand=instanceView&api-version=$script:AhmComputeApiVersion"
    $code = @($vm.properties.instanceView.statuses | Where-Object { $_.code -like 'PowerState/*' })[0].code
    [pscustomobject]@{
        PowerState        = if ($code) { $code -replace '^PowerState/', '' } else { 'unknown' }
        ProvisioningState = [string]$vm.properties.provisioningState
        Location          = [string]$vm.location
    }
}

function Get-AhmRemoteScript {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Name)
    $path = Join-Path $script:ModuleRoot "RemoteScripts/$Name.ps1"
    if (-not (Test-Path -LiteralPath $path)) { throw "Remote script '$Name' not found." }
    Get-Content -LiteralPath $path -Raw
}

function ConvertFrom-AhmScriptOutput {
    <#
    .SYNOPSIS
    Reads the "AHM-RESULT:{json}" line every remote script prints last.
    #>
    [CmdletBinding()]
    param([string] $StdOut, [string] $StdErr, $ExitCode, [string] $ExecutionState)
    $data = $null
    foreach ($line in @(([string]$StdOut) -split "`r?`n")) {
        if ($line -match '^AHM-RESULT:(.+)$') {
            try { $data = $Matches[1] | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
    }
    $message = if ($data -and $data.message) { [string]$data.message }
    elseif ($StdErr) { "The script reported an error: $($StdErr.Trim())" }
    elseif ($ExecutionState -and $ExecutionState -ne 'Succeeded') { "The script ended as $ExecutionState." }
    else { 'The script did not report a result.' }
    [pscustomobject]@{
        Succeeded = [bool]($data -and $data.ok)
        Data      = $data
        Message   = $message
        StdOut    = [string]$StdOut
        StdErr    = [string]$StdErr
        ExitCode  = $ExitCode
    }
}

function Invoke-AhmRunCommand {
    <#
    .SYNOPSIS
    Runs a remote script with the action Run Command (no secrets: parameters are visible in the VM's history).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $VmResourceId,
        [Parameter(Mandatory)] [string] $ScriptName,
        [hashtable] $Parameters = @{},
        [int] $TimeoutSeconds = 1800
    )
    $body = @{
        commandId  = 'RunPowerShellScript'
        script     = @((Get-AhmRemoteScript $ScriptName) -split "`r?`n")
        parameters = @($Parameters.GetEnumerator() | ForEach-Object { @{ name = $_.Key; value = [string]$_.Value } })
    }
    $result = Invoke-AhmArm -Method POST -Path "$($VmResourceId)/runCommand?api-version=$script:AhmComputeApiVersion" -Body $body -Wait -TimeoutSeconds $TimeoutSeconds
    # The final result is { value: [...] }; some operation responses wrap it in properties.output.
    $values = if ($result.value) { $result.value } elseif ($result.properties.output.value) { $result.properties.output.value } else { @() }
    $stdout = (@($values | Where-Object { $_.code -like '*StdOut*' }) | ForEach-Object message) -join "`n"
    $stderr = (@($values | Where-Object { $_.code -like '*StdErr*' }) | ForEach-Object message) -join "`n"
    ConvertFrom-AhmScriptOutput -StdOut $stdout -StdErr $stderr
}

function Invoke-AhmManagedRunCommand {
    <#
    .SYNOPSIS
    Runs a remote script with a managed Run Command so secrets travel as protected parameters, then deletes it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $VmResourceId,
        [Parameter(Mandatory)] [string] $Location,
        [Parameter(Mandatory)] [string] $ScriptName,
        [hashtable] $Parameters = @{},
        [hashtable] $ProtectedParameters = @{},
        [int] $TimeoutSeconds = 1800
    )
    $name = 'ahm-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
    $path = "$VmResourceId/runCommands/$name"
    $body = @{
        location   = $Location
        properties = @{
            source                          = @{ script = Get-AhmRemoteScript $ScriptName }
            parameters                      = @($Parameters.GetEnumerator() | ForEach-Object { @{ name = $_.Key; value = [string]$_.Value } })
            protectedParameters             = @($ProtectedParameters.GetEnumerator() | ForEach-Object { @{ name = $_.Key; value = [string]$_.Value } })
            asyncExecution                  = $false
            timeoutInSeconds                = $TimeoutSeconds
            treatFailureAsDeploymentFailure = $false
        }
    }
    try {
        $null = Invoke-AhmArm -Method PUT -Path "$($path)?api-version=$script:AhmComputeApiVersion" -Body $body -Wait -TimeoutSeconds ($TimeoutSeconds + 300)
        $command = Invoke-AhmArm -Method GET -Path "$($path)?`$expand=instanceView&api-version=$script:AhmComputeApiVersion"
        $view = $command.properties.instanceView
        ConvertFrom-AhmScriptOutput -StdOut $view.output -StdErr $view.error -ExitCode $view.exitCode -ExecutionState $view.executionState
    }
    finally {
        try { $null = Invoke-AhmArm -Method DELETE -Path "$($path)?api-version=$script:AhmComputeApiVersion" -Wait -TimeoutSeconds 300 }
        catch { Write-Warning "The run command $name was not removed from the VM: $($_.Exception.Message)" }
    }
}

function Reset-AhmAadLoginExtension {
    <#
    .SYNOPSIS
    Removes and reinstalls the AADLoginForWindows extension with its existing settings, which rejoins Entra ID.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $VmResourceId,
        [Parameter(Mandatory)] [string] $Location
    )
    $api = $script:AhmComputeApiVersion
    $extensions = Invoke-AhmArm -Method GET -Path "$($VmResourceId)/extensions?api-version=$api"
    $existing = @($extensions.value | Where-Object { $_.properties.type -eq 'AADLoginForWindows' })[0]
    $name = if ($existing) { $existing.name } else { 'AADLoginForWindows' }
    $version = if ($existing.properties.typeHandlerVersion) { $existing.properties.typeHandlerVersion } else { '2.0' }
    $settings = if ($existing.properties.settings) { $existing.properties.settings } else { @{} }
    if ($existing) {
        $null = Invoke-AhmArm -Method DELETE -Path "$($VmResourceId)/extensions/$($name)?api-version=$api" -Wait
    }
    $body = @{
        location   = $Location
        properties = @{
            publisher               = 'Microsoft.Azure.ActiveDirectory'
            type                    = 'AADLoginForWindows'
            typeHandlerVersion      = $version
            autoUpgradeMinorVersion = $true
            settings                = $settings
        }
    }
    $null = Invoke-AhmArm -Method PUT -Path "$($VmResourceId)/extensions/$($name)?api-version=$api" -Body $body -Wait
}
