#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# No storage account key is ever used: allowSharedKeyAccess is false and every
# access uses an identity. The Azure Verified Modules storage-account module
# (the version pinned in infra/platform.bicep) reads the keys into four unconditional
# @secure() outputs at deploy time - primaryAccessKey, secondaryAccessKey,
# primaryConnectionString, secondaryConnectionString. That is accepted only
# while nothing reads them. This file holds it: no template, script or
# engine file names those outputs, calls listKeys or listAccountSas, runs
# Get-AzStorageAccountKey or az storage account keys list, passes
# -StorageAccountKey (New-AzStorageContext), or builds a connection string
# with AccountKey=. Comments are left out (Get-VmfCodeOnly): the
# template explains in a comment why listKeys was removed.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    $script:pattern = '(?i)\b(primaryAccessKey|secondaryAccessKey|primaryConnectionString|secondaryConnectionString)\b|\blistKeys\s*\(|\blistAccountSas\s*\(|\bAccountKey=|\bGet-AzStorageAccountKey\b|\baz\s+storage\s+account\s+keys\s+list\b|-StorageAccountKey\b'
    $exts = '.bicep', '.bicepparam', '.json', '.ps1', '.psm1', '.sh', '.yaml', '.yml', '.cmd'
    $script:files = @(foreach ($dir in 'infra', 'tools', 'scripts', 'docker', 'lab', 'src/facade', 'src/VmMigrationFactory', 'src/guest', 'tests/lab') {
            $full = Join-Path $script:repoRoot $dir
            if (Test-Path -LiteralPath $full) {
                Get-ChildItem -LiteralPath $full -Recurse -File | Where-Object { $_.Extension -in $exts }
            }
        })
    # Read the code only. JSON and YAML have no comments this helper knows, so
    # they are read whole.
    function Get-KeyFinding([string]$Path) {
        $ext = [System.IO.Path]::GetExtension($Path)
        $text = if ($ext -in '.json', '.yaml', '.yml', '.bicepparam') { [System.IO.File]::ReadAllText($Path) } else { Get-VmfCodeOnly -Path $Path }
        [regex]::Matches($text, $script:pattern) | ForEach-Object { $_.Value }
    }
}

Describe 'No template, script or engine file reads a storage account key: no AVM key output, listKeys, listAccountSas, Get-AzStorageAccountKey, az storage account keys list, -StorageAccountKey or AccountKey=' {

    It 'reads the templates and scripts, so this cannot pass by reading nothing' {
        $script:files.Count | Should -BeGreaterThan 100
        @($script:files | Where-Object Name -EQ 'platform.bicep').Count | Should -Be 1
        @($script:files | Where-Object { $_.FullName -like '*\tools\*' -or $_.FullName -like '*/tools/*' }).Count | Should -BeGreaterThan 20 -Because 'the tools are read too'
    }

    It 'the storage account refuses a shared key' {
        $platform = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'infra' 'platform.bicep')
        $platform | Should -Match 'allowSharedKeyAccess:\s*false'
    }

    It 'no template, script or engine file names a key output, calls listKeys, or builds AccountKey=' {
        $found = @(foreach ($f in $script:files) {
                foreach ($hit in Get-KeyFinding $f.FullName) { "$($f.FullName.Substring($script:repoRoot.Length + 1)): $hit" }
            })
        $found -join '; ' | Should -BeNullOrEmpty -Because 'the AVM module''s key outputs are accepted only while nothing reads them'
    }

    It 'the check finds each form it refuses' {
        foreach ($sample in "x = storage.outputs.primaryAccessKey", "listKeys(acct.id, '2023-01-01')", 'DefaultEndpointsProtocol=https;AccountKey=abc', "y = m.outputs.secondaryConnectionString", '$k = Get-AzStorageAccountKey -ResourceGroupName rg -Name sa', 'az storage account keys list --account-name sa', 'listAccountSas(sa.id, ''2023-01-01'', props)', 'New-AzStorageContext -StorageAccountName sa -StorageAccountKey $k') {
            $sample | Should -Match $script:pattern
        }
        "// listKeys() was removed" | Should -Match $script:pattern -Because 'the raw pattern matches a comment; Get-VmfCodeOnly is what leaves comments out'
        (Get-VmfCodeOnly -Text "/* listKeys() was removed */`nparam a string" -Language CStyle) | Should -Not -Match $script:pattern
    }
}
