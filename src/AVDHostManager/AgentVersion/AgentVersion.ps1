# Checks Microsoft's AVD agent release-notes page for the current Production release, so the tool can
# tell "older than the rest of this pool" (Health/QuickHealth.ps1's pool-relative AgentVersionBehind)
# apart from "genuinely behind what Microsoft ships" (AgentUpdateAvailable). Best effort, on purpose:
# the page's structure is not an API contract, so any failure (network, the page changing) returns
# $null rather than throwing, and the pool-relative check is used instead. Read once at startup
# (Settings.AgentDownload.VersionCheckEnabled), not on every refresh.

function Get-AhmLatestAgentVersion {
    <#
    .SYNOPSIS
    The AVD agent's current Production version from Microsoft's docs, or $null if it could not be read.
    #>
    [CmdletBinding()]
    param(
        [string] $Url = 'https://learn.microsoft.com/en-us/azure/virtual-desktop/whats-new-agent',
        [int] $TimeoutSeconds = 10
    )
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSeconds -ErrorAction Stop
        # The page has one dedicated table ("Latest available versions") with Production and Validation
        # rows; anchoring on the literal cell text "Production" is far more specific, and so less likely
        # to break when the page's wording elsewhere changes, than scanning every "Version x.y.z.w" heading.
        $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        $match = [regex]::Match($response.Content, '<td[^>]*>\s*Production\s*</td>\s*<td[^>]*>\s*([\d.]+)\s*</td>', $options)
        if (-not $match.Success) { return $null }
        [version] $match.Groups[1].Value
    }
    catch {
        $null
    }
}
