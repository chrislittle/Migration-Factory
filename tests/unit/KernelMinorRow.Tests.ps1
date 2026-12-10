#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

# KERNEL-MINOR-ROW-1 (2026-11-21): an interim Ubuntu release was judged by the
# kernel row of the LTS release below it.
#
# Microsoft's MANA table (Accelerated Networking overview, pinned in
# docs/upstream-docs) lists Ubuntu 22.04, 24.04 and 26.04 only - each an LTS
# release with its own kernel series. Find-VmfManaTableEntry took the row of
# the same major with the highest minor at or below the machine's, for every
# distribution: Ubuntu 24.10 got the 24.04 row, so the product said Microsoft
# lists it, and compared its kernel with 6.8.0-1041.47. An Ubuntu version is
# YY.MM, not major.minor: 24.10 is a release of its own, not an update of
# 24.04.
#
# The rule now: a later minor release is covered by an earlier row only on a
# distribution named in coveredByEarlierRow (data/driver-floors.json): Red Hat
# and its rebuilds (Red Hat 9.8 by the 9.6 row - measured, it got MANA). SUSE
# left that list with SLES-SP-ROW-1 (2026-12-09): each service pack has its own
# row and kernel series. Any other distribution takes a row only for its exact
# release. An Ubuntu release with no row is a release
# Microsoft does not list, as Ubuntu 20.04 is.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    $script:floorsPath = Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'data' 'driver-floors.json'
}

Describe 'KERNEL-MINOR-ROW-1: the MANA table row of a release' {

    It 'an interim Ubuntu release <Version> has no row (Microsoft lists LTS releases only)' -ForEach @(
        @{ Version = '24.10' }
        @{ Version = '22.10' }
        @{ Version = '26.10' }
    ) {
        InModuleScope VmMigrationFactory -Parameters @{ v = $Version } {
            Find-VmfManaTableEntry -DistroId 'ubuntu' -DistroVersion $v -Kernel '6.11.0-1015-azure' | Should -BeNullOrEmpty
        }
    }

    It 'an Ubuntu release the table names keeps its own row' {
        InModuleScope VmMigrationFactory {
            (Find-VmfManaTableEntry -DistroId 'ubuntu' -DistroVersion '24.04' -Kernel '6.8.0-1041-azure').minKernel | Should -Be '6.8.0-1041.47'
            (Find-VmfManaTableEntry -DistroId 'ubuntu' -DistroVersion '22.04' -Kernel '5.15.0-1096-azure').versionId | Should -Be '22.04'
            (Find-VmfManaTableEntry -DistroId 'ubuntu' -DistroVersion '26.04' -Kernel '7.0.0-14-azure').versionId | Should -Be '26.04'
        }
    }

    It 'Red Hat and its rebuilds keep the covering row, and the row reached by an update' {
        InModuleScope VmMigrationFactory {
            (Find-VmfManaTableEntry -DistroId 'rhel' -DistroVersion '9.8' -Kernel '5.14.0-687.30.1.el9_8.x86_64').versionId | Should -Be '9.6'
            (Find-VmfManaTableEntry -DistroId 'rhel' -DistroVersion '9.7' -Kernel '5.14.0-611.5.1.el9_7.x86_64').versionId | Should -Be '9.6'
            (Find-VmfManaTableEntry -DistroId 'rocky' -DistroVersion '9.7' -Kernel '5.14.0-611.5.1.el9_7.x86_64').versionId | Should -Be '9.6'
            (Find-VmfManaTableEntry -DistroId 'almalinux' -DistroVersion '10.1' -Kernel '6.12.0-124.el10.x86_64').versionId | Should -Be '10.0'
            (Find-VmfManaTableEntry -DistroId 'rhel' -DistroVersion '9.5' -Kernel '5.14.0-503.11.1.el9_5.x86_64').versionId | Should -Be '9.6' -Because 'minorReachedByUpdate: the lowest row of its major above it'
        }
    }

    # SLES-SP-ROW-1 (2026-12-09): a SUSE service pack takes only its own row.
    # Microsoft's table gives each service pack its own row and kernel series
    # (SP5 5.14, SP6 and SP7 6.4), and no published source says what kernel
    # series a later service pack has. So SUSE 15 SP8 is a release Microsoft
    # does not list until the table names it, not SP7 with its minimum.
    It 'a SUSE 15 service pack the table does not name (<Version>) has no row' -ForEach @(
        @{ Version = '15.8' }
        @{ Version = '15.9' }
    ) {
        InModuleScope VmMigrationFactory -Parameters @{ v = $Version } {
            Find-VmfManaTableEntry -DistroId 'sles' -DistroVersion $v -Kernel '6.4.0-150800.1-default' | Should -BeNullOrEmpty
        }
    }

    It 'each SUSE service pack the table names keeps its own row' -ForEach @(
        @{ Version = '15.5'; Min = '5.14.21-150500.55.121.2' }
        @{ Version = '15.6'; Min = '6.4.0-150600.23.73.1' }
        @{ Version = '15.7'; Min = '6.4.0-150700.53.16.1' }
        @{ Version = '16.0'; Min = '6.12.0-160000.5.1' }
    ) {
        InModuleScope VmMigrationFactory -Parameters @{ v = $Version; m = $Min } {
            (Find-VmfManaTableEntry -DistroId 'sles' -DistroVersion $v -Kernel '6.4.0-150700.53.16-default').minKernel | Should -Be $m
        }
    }

    It 'a distribution not named in coveredByEarlierRow takes a row only for its exact release' {
        InModuleScope VmMigrationFactory -Parameters @{ path = $script:floorsPath } {
            $f = Get-Content $path -Raw | ConvertFrom-Json
            $f.mana.linux.distros = @(@($f.mana.linux.distros) + [pscustomobject]@{ id = 'newdistro'; versionId = '5.2'; kernelSeries = '6.6'; minKernel = '6.6.10' })
            (Find-VmfManaTableEntry -DistroId 'newdistro' -DistroVersion '5.2' -Kernel '6.6.20' -Floors $f).versionId | Should -Be '5.2'
            Find-VmfManaTableEntry -DistroId 'newdistro' -DistroVersion '5.4' -Kernel '6.6.20' -Floors $f | Should -BeNullOrEmpty
            # And the same table with the distribution named: covered.
            $f.mana.linux.coveredByEarlierRow.ids = @(@($f.mana.linux.coveredByEarlierRow.ids) + 'newdistro')
            (Find-VmfManaTableEntry -DistroId 'newdistro' -DistroVersion '5.4' -Kernel '6.6.20' -Floors $f).versionId | Should -Be '5.2'
        }
    }

    It 'the data names Red Hat and its rebuilds, and not SUSE or Ubuntu' {
        $f = Get-Content $script:floorsPath -Raw | ConvertFrom-Json
        $ids = @($f.mana.linux.coveredByEarlierRow.ids)
        $ids | Should -Contain 'rhel'
        $ids | Should -Contain 'rocky'
        $ids | Should -Contain 'almalinux'
        $ids | Should -Not -Contain 'sles'
        $ids | Should -Not -Contain 'ubuntu'
        [string]$f.mana.linux.coveredByEarlierRow.note | Should -Match 'KERNEL-MINOR-ROW-1'
        [string]$f.mana.linux.coveredByEarlierRow.note | Should -Match 'SLES-SP-ROW-1'
    }
}

Describe 'SLES-SP-ROW-1: what the product does with SUSE 15 SP8' {

    It 'the judgement is UNKNOWN (no floor to compare with), not a pass against the SP7 row' {
        InModuleScope VmMigrationFactory {
            $facts = [pscustomobject]@{ os = 'Linux'; distroId = 'sles'; distroVersion = '15.8'; kernelVersion = '6.4.0-150800.1-default' }
            $j = Get-VmfDriverJudgement -Facts $facts
            $j.Status | Should -Be 'UNKNOWN'
            $j.Detail | Should -Match 'not listed'
        }
    }

    It 'SUSE 15 SP7 with a kernel above its minimum still passes by its own row' {
        InModuleScope VmMigrationFactory {
            $facts = [pscustomobject]@{ os = 'Linux'; distroId = 'sles'; distroVersion = '15.7'; kernelVersion = '6.4.0-150700.53.19-default' }
            (Get-VmfDriverJudgement -Facts $facts).Status | Should -Be 'PASS'
        }
    }

    It 'a kernel with the module is unlisted, as on SUSE 15 SP4' {
        InModuleScope VmMigrationFactory {
            $out = [pscustomobject]@{ checks = @([pscustomobject]@{ name = 'mana module available'; status = 'PASS' }) }
            Get-VmfManaDriverPresence -GuestOutput $out -Os 'Linux' -Facts ([pscustomobject]@{ distroId = 'sles'; distroVersion = '15.8'; kernelVersion = '6.4.0-150800.1-default' }) | Should -Be 'unlisted'
        }
    }

    It 'the release the VM agent reports is unlisted, and the upgrade it names is 16' {
        $vm = [pscustomobject]@{
            vmId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/m'
            name = 'm'; os = 'Linux'; osVersion = 'server'; imagePublisher = 'SUSE'; imageOffer = 'sles-15-sp7'; imageId = ''
            runningOsName = 'sles'; runningOsVersion = '15.8'
        }
        InModuleScope VmMigrationFactory -Parameters @{ v = $vm } {
            $r = Get-VmfLinuxRelease -Vm $v
            $r.source | Should -Be 'agent'
            $r.version | Should -Be '15.8'
            Get-VmfManaReleaseListing -Release $r | Should -Be 'unlisted'
            Test-VmfReleaseKnownUnlisted -Vm $v | Should -BeTrue
            (Get-VmfManaUpgradeRelease -Release $r).version | Should -Be '16'
            $reason = Get-VmfNoManaDriverReason -Vm $v -Size 'Standard_D4ds_v6'
            $reason | Should -Match 'Microsoft does not list sles 15\.8 for MANA'
            $reason | Should -Match 'to sles 16 or a later release'
        }
    }

    It 'SUSE 15 SP7 from the agent is still listed' {
        InModuleScope VmMigrationFactory {
            Get-VmfManaReleaseListing -Release @{ distroId = 'sles'; version = '15.7'; source = 'agent' } | Should -Be 'listed'
        }
    }
}

Describe 'KERNEL-MINOR-ROW-1: what the product does with Ubuntu 24.10' {

    It 'the judgement is UNKNOWN (no floor to compare with), not a pass against the 24.04 row' {
        InModuleScope VmMigrationFactory {
            $facts = [pscustomobject]@{ os = 'Linux'; distroId = 'ubuntu'; distroVersion = '24.10'; kernelVersion = '6.11.0-1015-azure' }
            $j = Get-VmfDriverJudgement -Facts $facts
            $j.Status | Should -Be 'UNKNOWN'
            $j.Detail | Should -Match 'not listed'
        }
    }

    It 'a kernel with the module is unlisted, as on Ubuntu 20.04' {
        InModuleScope VmMigrationFactory {
            $out = [pscustomobject]@{ checks = @([pscustomobject]@{ name = 'mana module available'; status = 'PASS' }) }
            Get-VmfManaDriverPresence -GuestOutput $out -Os 'Linux' -Facts ([pscustomobject]@{ distroId = 'ubuntu'; distroVersion = '24.10'; kernelVersion = '6.11.0-1015-azure' }) | Should -Be 'unlisted'
        }
    }

    It 'the release the VM agent reports is unlisted, and the upgrade it names is 26.04' {
        $vm = [pscustomobject]@{
            vmId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/m'
            name = 'm'; os = 'Linux'; osVersion = 'server'; imagePublisher = 'Canonical'; imageOffer = 'ubuntu-24_04-lts'; imageId = ''
            runningOsName = 'ubuntu'; runningOsVersion = '24.10'
        }
        InModuleScope VmMigrationFactory -Parameters @{ v = $vm } {
            $r = Get-VmfLinuxRelease -Vm $v
            $r.source | Should -Be 'agent'
            $r.version | Should -Be '24.10'
            Get-VmfManaReleaseListing -Release $r | Should -Be 'unlisted'
            Test-VmfReleaseKnownUnlisted -Vm $v | Should -BeTrue
            (Get-VmfManaUpgradeRelease -Release $r).version | Should -Be '26.04'
        }
    }

    It 'Ubuntu 24.04 from the agent is still listed' {
        InModuleScope VmMigrationFactory {
            Get-VmfManaReleaseListing -Release @{ distroId = 'ubuntu'; version = '24.04'; source = 'agent' } | Should -Be 'listed'
        }
    }
}
