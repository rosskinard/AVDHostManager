# Runs ON the session host through Run Command (Windows PowerShell 5.1, as SYSTEM).
# Searches Windows Update online (unlike the deep check's own, local-only search), downloads and
# installs anything pending, and reports whether a restart is needed. Never restarts the VM itself:
# that stays a separate, operator-approved step (Restart VM), so the usual session-safety rules apply
# to it on their own.
$ErrorActionPreference = 'Stop'
$result = @{ ok = $false; message = ''; steps = @(); installed = 0; rebootRequired = $false }
try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    # Software updates only: no drivers, and none of the optional updates Windows offers only on
    # request (BrowseOnly), so this installs what Windows Update itself would install automatically.
    $searchResult = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
    $updates = @($searchResult.Updates | Where-Object { -not $_.BrowseOnly })
    if ($updates.Count -eq 0) {
        $result.ok = $true
        $result.message = 'No pending updates were found.'
    }
    else {
        $result.steps += "Found $($updates.Count) pending update(s)."
        $toDownload = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($update in $updates) {
            if ($update.EulaAccepted -eq $false) { $null = $update.AcceptEula() }
            $null = $toDownload.Add($update)
        }
        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $toDownload
        $downloadResult = $downloader.Download()
        # WUA result codes: 2 = succeeded, 3 = succeeded with errors.
        if ($downloadResult.ResultCode -notin 2, 3) { throw "Download did not finish (result code $($downloadResult.ResultCode))." }
        $result.steps += "Downloaded. Result code $($downloadResult.ResultCode)."

        $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($update in $updates) { if ($update.IsDownloaded) { $null = $toInstall.Add($update) } }
        $installer = $session.CreateUpdateInstaller()
        $installer.Updates = $toInstall
        $installResult = $installer.Install()

        $succeeded = 0
        $failedTitles = [System.Collections.Generic.List[string]]::new()
        for ($i = 0; $i -lt $toInstall.Count; $i++) {
            $updateResult = $installResult.GetUpdateResult($i)
            if ($updateResult.ResultCode -in 2, 3) { $succeeded++ } else { $failedTitles.Add(('{0} (0x{1:X8})' -f $toInstall.Item($i).Title, $updateResult.HResult)) }
        }
        $result.installed = $succeeded
        $result.rebootRequired = [bool]$installResult.RebootRequired
        $result.steps += "Installed $succeeded of $($toInstall.Count)."
        if ($result.rebootRequired) { $result.steps += 'A restart is needed to finish. This script does not restart the VM.' }

        if ($failedTitles.Count) {
            $result.ok = $false
            $names = ($failedTitles | Select-Object -First 3) -join '; '
            $result.message = "$succeeded of $($toInstall.Count) update(s) installed; failed: $names"
        }
        else {
            $result.ok = $true
            $result.message = "$succeeded update(s) installed.$(if ($result.rebootRequired) { ' A restart is needed to finish.' })"
        }
    }
}
catch {
    $result.message = "Windows Update failed: $($_.Exception.Message)"
}
'AHM-RESULT:' + ($result | ConvertTo-Json -Compress -Depth 5)
