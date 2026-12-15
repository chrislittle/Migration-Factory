#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# DRIFT-STORAGE-AVM-1 (upstream drift issue 1180, 2026-12-11): the Azure
# Verified Module avm/res/storage/storage-account that the install templates
# call for the run store moved from 0.33.2 to 0.33.4. 0.33.3 omits the default
# access tier on a file share of a StandardV2 account; 0.33.4 moves two file
# service input types to the 2025-06-01 API version. The run store has no file
# share, and the compiled templates were compared path by path (the item's
# Done section lists each difference).
#
# The on-demand CI runners' scaler calls the same module and moves with it;
# the runners take it at their next deploy.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    $script:pins = Get-Content (Join-Path $script:repoRoot 'infra' 'part-versions.json') -Raw | ConvertFrom-Json
    $script:platform = Get-Content (Join-Path $script:repoRoot 'infra' 'platform.bicep') -Raw
    $script:key = 'bicep:mcr.microsoft.com/bicep/avm/res/storage/storage-account'
}

Describe 'DRIFT-STORAGE-AVM-1: the run store module moves to 0.33.4' {

    It 'the storage account module is pinned at 0.33.4' {
        $part = @($script:pins.parts | Where-Object { $_.key -eq $script:key })
        $part.Count | Should -Be 1
        $part[0].version | Should -Be '0.33.4'
    }

    It 'platform.bicep calls the storage account module once, at the pinned version and no other' {
        $calls = @([regex]::Matches($script:platform, "br/public:avm/res/storage/storage-account:([0-9.]+)'") | ForEach-Object { $_.Groups[1].Value })
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be '0.33.4'
    }

    It 'the run store still refuses a shared key and keeps its network rules' {
        $store = [regex]::Match($script:platform, "(?s)module store 'br/public:avm/res/storage/storage-account:[^']+' = \{.*?\r?\n\}").Value
        $store | Should -Not -BeNullOrEmpty
        $store | Should -Match '(?m)^\s*allowSharedKeyAccess:\s*false\s*$'
        $store | Should -Match '(?m)^\s*allowBlobPublicAccess:\s*false\s*$'
        $store | Should -Match "(?m)^\s*defaultAction:\s*'Allow'\s*$"
        $store | Should -Match "(?m)^\s*bypass:\s*'AzureServices'\s*$"
    }
}

# The runners do not ship, so the public copy has no scaler to read: this
# Describe skips where on-demand-runners/config/runners.json is absent, as the
# other runner checks do.
Describe 'DRIFT-STORAGE-AVM-1: the on-demand CI runners'' scaler calls 0.33.4 too' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot '..' '..' 'on-demand-runners' 'config' 'runners.json'))) {

    It 'the scaler calls the storage account module once, at the pinned version, with no known difference' {
        $scaler = Get-Content (Join-Path $script:repoRoot 'on-demand-runners' 'infra' 'modules' 'scaler.bicep') -Raw
        $calls = @([regex]::Matches($scaler, "br/public:avm/res/storage/storage-account:([0-9.]+)'") | ForEach-Object { $_.Groups[1].Value })
        $calls.Count | Should -Be 1
        $calls[0] | Should -Be '0.33.4'
        @($script:pins.knownDifferences | Where-Object { $_ -and $_.key -eq $script:key }) | Should -BeNullOrEmpty
    }

    It 'the scaler storage account still refuses a shared key' {
        $scaler = Get-Content (Join-Path $script:repoRoot 'on-demand-runners' 'infra' 'modules' 'scaler.bicep') -Raw
        $storage = [regex]::Match($scaler, "(?s)module storage 'br/public:avm/res/storage/storage-account:[^']+' = \{.*?\r?\n\}").Value
        $storage | Should -Not -BeNullOrEmpty
        $storage | Should -Match '(?m)^\s*allowSharedKeyAccess:\s*false\s*$'
    }
}
