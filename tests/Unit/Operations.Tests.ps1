BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
    $env:AHM_AUDIT_PATH = Join-Path $TestDrive 'operations-audit'
}

AfterAll { Remove-Item Env:AHM_AUDIT_PATH -ErrorAction SilentlyContinue }

Describe 'Get-AhmOperationsTargetText' {
    It 'joins up to 3 names as-is' {
        Get-AhmOperationsTargetText -Names @('vm-001', 'vm-002') | Should -Be 'vm-001, vm-002'
    }

    It 'truncates to the first 3 and a count beyond that, so one operation across many hosts stays readable' {
        Get-AhmOperationsTargetText -Names @('vm-001', 'vm-002', 'vm-003', 'vm-004', 'vm-005') | Should -Be 'vm-001, vm-002, vm-003 and 2 more'
    }

    It 'drops blanks' {
        Get-AhmOperationsTargetText -Names @('vm-001', '', $null, 'vm-002') | Should -Be 'vm-001, vm-002'
    }

    It 'returns nothing for no names' {
        Get-AhmOperationsTargetText -Names @() | Should -BeNullOrEmpty
    }
}

Describe 'Get-AhmAuditActionName' {
    It 'names a remediation by its catalogue name' {
        Get-AhmAuditActionName -Action 'ReinstallAgent' | Should -Be 'Reinstall agent'
    }

    It 'names the audited actions that are not remediations' {
        Get-AhmAuditActionName -Action 'DeepCheck' | Should -Be 'Deep check'
        Get-AhmAuditActionName -Action 'AgentUpdateWindow' | Should -Be 'Agent update schedule'
    }

    It 'falls back to the raw action id for anything it does not recognize' {
        Get-AhmAuditActionName -Action 'SomeFutureAction' | Should -Be 'SomeFutureAction'
    }
}

Describe 'Get-AhmOperationsHistory' {
    BeforeEach { Remove-Item -Recurse -Force $env:AHM_AUDIT_PATH -ErrorAction SilentlyContinue }

    It 'reads a finished operation back with its start time, end time, target and result' {
        $startedAt = [datetime]::UtcNow.AddMinutes(-4)
        InModuleScope AVDHostManager -Parameters @{ StartedAt = $startedAt } {
            param($StartedAt)
            Write-AhmAudit -Action 'ReinstallAgent' -Target 'vm-001.corp.example' -HostPool 'hp-1' -Outcome 'Succeeded' -Message 'Done.' -StartedAt $StartedAt
        }
        $entry = @(Get-AhmOperationsHistory -Last 10) | Where-Object Target -eq 'vm-001.corp.example'
        $entry.Operation | Should -Be 'Reinstall agent'
        $entry.Status | Should -Be 'Succeeded'
        $entry.Result | Should -Be 'Done.'
        $entry.Started | Should -Not -BeNullOrEmpty
        $entry.Finished | Should -Not -BeNullOrEmpty
        $entry.StartedAt | Should -BeOfType [datetime]
        $entry.StartedAt.ToUniversalTime() | Should -BeLessOrEqual ([datetime]::UtcNow)
    }

    It 'still shows an entry written before startedAt existed, using the end time instead' {
        $folder = Get-AhmAuditFolder
        $null = New-Item -ItemType Directory -Path $folder -Force
        $file = Join-Path $folder ('audit-{0:yyyy-MM}.jsonl' -f [datetime]::UtcNow)
        $legacy = [ordered]@{ time = [datetime]::UtcNow.ToString('o'); action = 'RestartVm'; target = 'vm-legacy.corp.example'; outcome = 'Succeeded'; message = 'The VM restarted.' }
        Add-Content -LiteralPath $file -Value ($legacy | ConvertTo-Json -Compress)
        $entry = @(Get-AhmOperationsHistory -Last 10) | Where-Object Target -eq 'vm-legacy.corp.example'
        $entry | Should -Not -BeNullOrEmpty
        $entry.Started | Should -Not -BeNullOrEmpty
        $entry.Finished | Should -Not -BeNullOrEmpty
    }

    It 'returns nothing when there is no audit log yet' {
        Get-AhmOperationsHistory -Last 10 | Should -BeNullOrEmpty
    }
}
