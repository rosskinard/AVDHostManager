BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    Import-Module $ModulePath -Force
}

Describe 'Grid sort keys' {
    It 'sorts agent versions by number, not as text' {
        InModuleScope AVDHostManager {
            $versions = '1.0.10.2', '1.0.9.1', '1.0.9.10', ''
            $sorted = @($versions | Sort-Object { ConvertTo-AhmVersionSortKey $_ })
            $sorted | Should -Be @('', '1.0.9.1', '1.0.9.10', '1.0.10.2')
        }
    }

    It 'gives deep-checked demo rows numeric disk, uptime, deep check and connection keys' {
        InModuleScope AVDHostManager {
            $snapshot = New-AhmDemoSnapshot -Settings (Get-AhmDefaultSettings)
            $checked = @($snapshot.Rows | Where-Object DiskText)
            $checked.Count | Should -BeGreaterThan 0
            foreach ($row in $checked) {
                $row.DiskSort | Should -BeOfType [double]
                $row.DiskSort | Should -Be ([double]$row.Deep.Data.disk.freeGB)
                $row.DeepSort | Should -BeGreaterOrEqual 0
            }
            @($snapshot.Rows | Where-Object { -not $_.Deep -and $_.DiskSort -ne -1 }) | Should -BeNullOrEmpty
            $failed = @($snapshot.Rows | Where-Object ConnectionText -eq 'Failed')
            $failed.Count | Should -BeGreaterThan 0
            @($failed | Where-Object ConnectionSort -ne -1) | Should -BeNullOrEmpty
            $recent = $snapshot.Rows | Where-Object ConnectionText -eq '3 h ago' | Select-Object -First 1
            $older = $snapshot.Rows | Where-Object ConnectionText -eq '20 h ago' | Select-Object -First 1
            $recent.ConnectionSort | Should -BeLessThan $older.ConnectionSort
        }
    }
}
