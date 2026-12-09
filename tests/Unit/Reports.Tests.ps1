BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_AUDIT_PATH = Join-Path $TestDrive 'audit'
    $env:AHM_CACHE_PATH = Join-Path $TestDrive 'cache'
    $script:Settings = InModuleScope AVDHostManager { Get-AhmDefaultSettings }
    $script:Snapshot = New-AhmDemoSnapshot -Settings $script:Settings
    $script:Rows = @($script:Snapshot.Rows)
    $script:Pool = $script:Snapshot.HostPool
    $script:Now = [datetime]::SpecifyKind([datetime]'2026-12-08T12:00:00', 'Utc')

    function Write-TestAudit {
        param([string] $Action, [string] $Target, [string] $HostPool, [string] $Outcome = 'Succeeded', [datetime] $Time, [bool] $DryRun = $false)
        $folder = $env:AHM_AUDIT_PATH
        if (-not (Test-Path $folder)) { $null = New-Item -ItemType Directory -Path $folder }
        $entry = [ordered]@{ time = $Time.ToString('o'); operator = 'op@contoso.example'; machine = 'PC'; action = $Action; target = $Target; hostPool = $HostPool; dryRun = $DryRun; outcome = $Outcome; message = "msg $Action"; parameters = @{}; steps = @(); output = '' }
        Add-Content -LiteralPath (Join-Path $folder 'audit-2026-12.jsonl') -Value ($entry | ConvertTo-Json -Compress)
    }
}

AfterAll {
    Remove-Item Env:AHM_AUDIT_PATH, Env:AHM_CACHE_PATH -ErrorAction SilentlyContinue
}

Describe 'CSV report' {
    It 'writes one line per host with the issue ids, and reads back in' {
        $path = Join-Path $TestDrive 'r.csv'
        $file = Export-AhmReport -HostPool $Pool -Rows $Rows -Path $path -Settings $Settings -NoAudit
        $file.Name | Should -Be 'r.csv'
        $back = @(Import-Csv -LiteralPath $path)
        $back.Count | Should -Be $Rows.Count
        $drain = $back | Where-Object { $_.IssueIds -split ';' -contains 'DrainMode' }
        $drain.DrainMode | Should -Be 'On'
        ($back | Where-Object { $_.IssueIds -split ';' -contains 'DiskCritical' }).FreeGB | Should -Be '4.1'
        $back[0].PSObject.Properties.Name | Should -Contain 'VmResourceId'
    }

    It 'is UTF-8 with a BOM so Excel reads it' {
        $path = Join-Path $TestDrive 'bom.csv'
        $null = Export-AhmReport -HostPool $Pool -Rows $Rows -Path $path -Settings $Settings -NoAudit
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
    }

    It 'neutralises text Excel would run as a formula' {
        InModuleScope AVDHostManager {
            ConvertTo-AhmCsvSafe '=HYPERLINK("x")' | Should -Be "'=HYPERLINK(""x"")"
            ConvertTo-AhmCsvSafe '+1' | Should -Be "'+1"
            ConvertTo-AhmCsvSafe '@cmd' | Should -Be "'@cmd"
            ConvertTo-AhmCsvSafe 'vm-001' | Should -Be 'vm-001'
        }
    }

    It 'writes a header even with no hosts' {
        $path = Join-Path $TestDrive 'empty.csv'
        $null = Export-AhmReport -HostPool $Pool -Rows @() -Path $path -Settings $Settings -NoAudit
        (Get-Content -LiteralPath $path -TotalCount 1) | Should -Match '"State","VM","HostName"'
    }
}

Describe 'HTML report' {
    It 'is one self-contained page with the pool summary and problem hosts' {
        $html = New-AhmHtmlReport -HostPool $Pool -Rows $Rows -AllRows $Rows -Now $Now
        $html | Should -Match '^<!DOCTYPE html>'
        $html | Should -Not -Match '<script'
        $html | Should -Not -Match '(src|href)="http'
        $html | Should -Match 'Host pool summary'
        $critical = @($Rows | Where-Object State -eq 'Critical').Count
        $html | Should -Match "<b>$critical</b>Critical"
        $problems = @($Rows | Where-Object State -in 'Critical', 'Warning').Count
        $html | Should -Match "Problem hosts \($problems\)"
        $html | Should -Match 'Drain mode is on'
    }

    It 'counts hosts per issue type' {
        $summary = InModuleScope AVDHostManager -Parameters @{ R = $Rows } { param($R) Get-AhmReportSummary -Rows $R }
        $drain = $summary.Issues | Where-Object Id -eq 'DrainMode'
        $drain.Hosts | Should -Be @($Rows | Where-Object { @($_.Findings).Id -contains 'DrainMode' }).Count
        $summary.Issues[0].Severity | Should -Be 'Critical'
        $summary.Total | Should -Be $Rows.Count
    }

    It 'says which hosts a filtered report holds' {
        $some = @($Rows | Where-Object State -eq 'Warning')
        $html = New-AhmHtmlReport -HostPool $Pool -Rows $some -AllRows $Rows -FilterText 'shown: Warning' -Now $Now
        $html | Should -Match "Hosts in this report: $($some.Count) of $($Rows.Count) \(shown: Warning\)"
        $html | Should -Match "All hosts in this report \($($some.Count)\)"
    }

    It 'encodes text so a name cannot inject markup' {
        $row = $Rows[0].PSObject.Copy()
        $row.AssignedUser = '<img src=x onerror=alert(1)>@contoso.example'
        $html = New-AhmHtmlReport -HostPool $Pool -Rows @($row) -Now $Now
        $html | Should -Not -Match '<img'
        $html | Should -Match '&lt;img src=x'
    }

    It 'lists recent fixes for this pool only, without deep checks' {
        Write-TestAudit -Action 'RestartVm' -Target 'avd-demo-021.corp.example' -HostPool $Pool.Id -Time $Now.AddDays(-1)
        Write-TestAudit -Action 'EnableNewSessions' -Target 'avd-demo-028.corp.example' -HostPool $Pool.Id -Time $Now.AddDays(-2) -DryRun $true -Outcome 'DryRun'
        Write-TestAudit -Action 'DeepCheck' -Target 'avd-demo-001.corp.example' -HostPool $Pool.Id -Time $Now.AddHours(-1)
        Write-TestAudit -Action 'RestartVm' -Target 'other-001.corp.example' -HostPool '/subscriptions/x/other' -Time $Now.AddDays(-1)
        Write-TestAudit -Action 'RestartVm' -Target 'avd-demo-022.corp.example' -HostPool $Pool.Id -Time $Now.AddDays(-45)
        $fixes = @(InModuleScope AVDHostManager -Parameters @{ P = $Pool; N = $Now } { param($P, $N) Get-AhmRecentRemediation -HostPool $P -Days 30 -Now $N })
        $fixes.Count | Should -Be 2
        $fixes.Action | Should -Contain 'Restart VM'
        $fixes.Target | Should -Contain 'avd-demo-021'

        $path = Join-Path $TestDrive 'r.html'
        $null = Export-AhmReport -HostPool $Pool -Rows $Rows -Path $path -Settings $Settings -Now $Now
        $html = Get-Content -LiteralPath $path -Raw
        $html | Should -Match 'Recent fixes \(2\)'
        $html | Should -Match 'DryRun \(dry run\)'
        $html | Should -Not -Match 'other-001'
    }

    It 'skips the audit log in demo mode' {
        $path = Join-Path $TestDrive 'demo.html'
        $null = Export-AhmReport -HostPool $Pool -Rows $Rows -Path $path -Settings $Settings -NoAudit -Now $Now
        Get-Content -LiteralPath $path -Raw | Should -Match 'Recent fixes \(0\)'
    }
}
