BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
}

Describe 'Settings' {
    BeforeEach {
        $env:AHM_SETTINGS_PATH = Join-Path $TestDrive "settings-$([guid]::NewGuid()).json"
    }
    AfterAll { Remove-Item Env:AHM_SETTINGS_PATH -ErrorAction SilentlyContinue }

    It 'returns defaults when there is no settings file' {
        $settings = Get-AhmSettings
        $settings.Thresholds.DiskWarnPercent | Should -Be 15
        $settings.AutoRefreshMinutes | Should -Be 5
    }

    It 'saves and reloads, keeping defaults for keys the file does not have' {
        $settings = Get-AhmSettings
        $settings.Thresholds.DiskWarnPercent = 25
        $settings.LastHostPoolId = 'pool-1'
        Save-AhmSettings -Settings $settings
        $saved = Get-Content $env:AHM_SETTINGS_PATH -Raw | ConvertFrom-Json -AsHashtable
        $saved.Thresholds.Remove('DiskWarnGB')
        $saved | ConvertTo-Json -Depth 10 | Set-Content $env:AHM_SETTINGS_PATH

        $reloaded = Get-AhmSettings
        $reloaded.Thresholds.DiskWarnPercent | Should -Be 25
        $reloaded.Thresholds.DiskWarnGB | Should -Be 20
        $reloaded.LastHostPoolId | Should -Be 'pool-1'
    }

    It 'falls back to defaults with a warning when the file is corrupt' {
        Set-Content -Path $env:AHM_SETTINGS_PATH -Value '{ not json'
        $settings = Get-AhmSettings -WarningVariable warnings -WarningAction SilentlyContinue
        $settings.AutoRefreshMinutes | Should -Be 5
        $warnings | Should -Not -BeNullOrEmpty
    }
}

Describe 'New-AhmDemoSnapshot' {
    BeforeAll { $script:Demo = New-AhmDemoSnapshot }

    It 'contains critical, warning and OK hosts' {
        $states = $script:Demo.Rows.State | Sort-Object -Unique
        $states | Should -Contain 'Critical'
        $states | Should -Contain 'Warning'
        $states | Should -Contain 'QuickOK'
    }

    It 'shows every health state the quick tier can report' {
        $ids = $script:Demo.Rows.Findings.Id | Sort-Object -Unique
        $catalogue = InModuleScope AVDHostManager { $script:AhmStateCatalogue.Keys }
        foreach ($id in $catalogue) {
            if ($id -eq 'HeartbeatStale') { continue }  # needs a real clock gap; covered by unit tests
            if ($id -eq 'AgentUpdateAvailable') { continue }  # needs Microsoft's real current release; covered by unit tests
            $ids | Should -Contain $id -Because "the demo should show $id"
        }
    }

    It 'uses only example domains' {
        $script:Demo.Rows.AssignedUser | Where-Object { $_ } | ForEach-Object { $_ | Should -Match '@contoso\.example$' }
    }
}

Describe 'Get-AhmPortalUrl' {
    It 'links straight to the VM resource, in the signed-in tenant' {
        $url = Get-AhmPortalUrl -VmResourceId '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-001' -TenantId 'tenant-1'
        $url | Should -Be 'https://portal.azure.com/#@tenant-1/resource/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-001/overview'
    }

    It 'omits the tenant segment when no tenant is known' {
        $url = Get-AhmPortalUrl -VmResourceId '/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-001'
        $url | Should -Be 'https://portal.azure.com/#resource/subscriptions/sub-1/resourceGroups/rg-vms/providers/Microsoft.Compute/virtualMachines/vm-001/overview'
    }

    It 'returns nothing when there is no resource id to link to' {
        Get-AhmPortalUrl -VmResourceId '' -TenantId 'tenant-1' | Should -BeNullOrEmpty
    }
}

Describe 'Format-AhmDuration' {
    It 'shows seconds alone under a minute' {
        Format-AhmDuration -Duration ([timespan]::FromSeconds(42)) | Should -Be '42s'
    }

    It 'shows minutes and seconds, zero-padded, at or past a minute' {
        Format-AhmDuration -Duration ([timespan]::FromSeconds(90)) | Should -Be '1m 30s'
        Format-AhmDuration -Duration ([timespan]::FromSeconds(605)) | Should -Be '10m 05s'
    }

    It 'floors rather than rounds' {
        Format-AhmDuration -Duration ([timespan]::FromSeconds(89.9)) | Should -Be '1m 29s'
    }
}

Describe 'Get-AhmMachineSummaryText' {
    It 'includes name, issues, user, status, power, sessions and agent version' {
        $row = [pscustomobject]@{
            VmName = 'vm-001'; HostName = 'vm-001.corp.example'; IssueSummary = 'Agent update available'
            NoIssueText = ''; AssignedUser = 'alice@contoso.example'; Status = 'Available'
            PowerStateLabel = 'running'; SessionSummary = '1 (Active)'; AgentVersion = '1.0.9.0'
        }
        $text = Get-AhmMachineSummaryText -Row $row
        $text | Should -Match 'VM: vm-001 \(vm-001\.corp\.example\)'
        $text | Should -Match 'Issues: Agent update available'
        $text | Should -Match 'User: alice@contoso\.example'
        $text | Should -Match 'Status: Available'
        $text | Should -Match 'Power: running'
        $text | Should -Match 'Sessions: 1 \(Active\)'
        $text | Should -Match 'Agent: 1\.0\.9\.0'
    }

    It 'shows placeholders for an unassigned host with no issues' {
        $row = [pscustomobject]@{
            VmName = 'vm-002'; HostName = 'vm-002.corp.example'; IssueSummary = ''
            NoIssueText = 'Ready: the quick check and the deep check found no issues.'; AssignedUser = $null
            Status = 'Available'; PowerStateLabel = 'running'; SessionSummary = '0'; AgentVersion = '1.0.9.0'
        }
        $text = Get-AhmMachineSummaryText -Row $row
        $text | Should -Match 'Issues: Ready:'
        $text | Should -Match 'User: \(none\)'
    }

    It 'returns nothing without a row' {
        Get-AhmMachineSummaryText -Row $null | Should -BeNullOrEmpty
    }
}
