#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# HOLD-KIND-MIXED-DEPLOY-1: a hold of the new version reads as a restore's
# hold to an engine and pages of version 1.1.0.
#
# PUTBACK-BUSY-WORDS-1 gave each job that holds a machine its own kind, as the
# first part of the holder ('powerback:<id>'). While `azd up` updates an
# installation, the service and the pages can be new while an engine job of
# 1.1.0 still runs. That engine knows only 'restore:' holders, so it read a new
# kind as a WAVE WORKER's hold: it refused a restore with words about a wave,
# and never took over the hold of a job that died.
#
# Now every put-back hold starts 'restore:', and a job that is not a restore
# carries its kind after it: 'restore:<kind>:<operation id>'. A restore keeps
# 'restore:<operation id>', the holder 1.1.0 writes, so a hold either version
# writes reads the same to the other.
#
# The readers of 1.1.0 below are COPIED from the tag v1.1.0 (git show
# v1.1.0:<path>), not read from it: a clone in CI may not have the tag.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    . (Join-Path $PSScriptRoot '_BoundedNode.ps1')

    # v1.1.0, src/VmMigrationFactory/Private/state/MachineLease.ps1:77 (Test-VmfPutBackLeaseHolder).
    $script:v110PutBack = { param($WorkerId) [bool]($WorkerId -match '^restore:') }
    # v1.1.0, MachineLease.ps1:90 (Get-VmfLeaseHolderWords) and WaveResume.ps1:175 (Get-VmfResumeLeaseHold).
    $script:v110Like = { param($WorkerId) [bool]([string]$WorkerId -like 'restore:*') }
    # v1.1.0, src/dashboard/help.js:3850 (machineHold).
    $script:v110Js = '/^restore:/'

    $script:kinds = @('restore', 'finishrestore', 'finishrollback', 'powerback', 'deleteearlier', 'deletemade', 'checkvolumes')
    $script:holders = foreach ($k in $script:kinds) {
        InModuleScope VmMigrationFactory -Parameters @{ k = $k } { Get-VmfMachineLeaseHolder -Kind $k -CorrelationId 'op-1' }
    }
}

Describe 'HOLD-KIND-MIXED-DEPLOY-1: an engine of 1.1.0 reads every new hold as a restore''s' {
    It 'a restore keeps the holder 1.1.0 writes; another job puts its kind after restore:' {
        $script:holders | Should -Be @('restore:op-1', 'restore:finishrestore:op-1', 'restore:finishrollback:op-1', 'restore:powerback:op-1',
            'restore:deleteearlier:op-1', 'restore:deletemade:op-1', 'restore:checkvolumes:op-1')
    }

    It 'the 1.1.0 readers in PowerShell take <_> as a restore''s hold' -ForEach @('restore:op-1', 'restore:finishrestore:op-1', 'restore:finishrollback:op-1', 'restore:powerback:op-1', 'restore:deleteearlier:op-1', 'restore:deletemade:op-1', 'restore:checkvolumes:op-1') {
        $_ | Should -BeIn $script:holders
        & $script:v110PutBack $_ | Should -BeTrue -Because '1.1.0 takes it over when its job died, and never names a wave for it'
        & $script:v110Like $_ | Should -BeTrue -Because 'a 1.1.0 wave waits for it as for a restore'
    }

    It 'the 1.1.0 reader of the pages takes every new hold as a restore''s (node)' {
        $js = "const re = $($script:v110Js); const hs = $(ConvertTo-Json -Compress @($script:holders)); " +
              "const bad = hs.filter(h => !re.test(h)); if (bad.length) { console.log('NOT A RESTORE: ' + bad.join(',')); process.exit(1); } console.log('ok');"
        $r = Invoke-VmfNode -What 'HOLD-KIND-MIXED-DEPLOY-1 page reader of 1.1.0' -ArgumentList @('-e', $js)
        $out = $r.Lines
        $r.ExitCode | Should -Be 0 -Because ([string]$out)
    }

    It 'the pages read a put-back hold with the same pattern as 1.1.0, so the two versions agree' {
        $code = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'src' 'dashboard' 'help.js')
        $code | Should -Match ([regex]::Escape("const putBack = $($script:v110Js).test(String(lease.workerId ?? ''));"))
    }

    It 'a wave worker is not a restore to either version' {
        & $script:v110PutBack 'run-x-w1' | Should -BeFalse
        InModuleScope VmMigrationFactory { Test-VmfPutBackLeaseHolder -WorkerId 'run-x-w1' } | Should -BeFalse
    }
}

Describe 'HOLD-KIND-MIXED-DEPLOY-1: the new version reads the kind of either shape' {
    It '<Holder> is the hold of <Kind>' -ForEach @(
        @{ Holder = 'restore:op-1'; Kind = 'restore' }
        @{ Holder = 'restore:00000000-0000-0000-0000-000000000000'; Kind = 'restore' }
        @{ Holder = 'restore:powerback:op-1'; Kind = 'powerback' }
        @{ Holder = 'restore:deleteearlier:op-1'; Kind = 'deleteearlier' }
        @{ Holder = 'restore:deletemade:op-1'; Kind = 'deletemade' }
        @{ Holder = 'restore:checkvolumes:op-1'; Kind = 'checkvolumes' }
        @{ Holder = 'restore:finishrestore:op-1'; Kind = 'finishrestore' }
        @{ Holder = 'restore:finishrollback:op-1'; Kind = 'finishrollback' }
        @{ Holder = 'restore:somethingelse:op-1'; Kind = 'restore' }) {
        InModuleScope VmMigrationFactory -Parameters @{ h = $Holder } { Get-VmfPutBackHolderKind -WorkerId $h } | Should -Be $Kind
    }

    It 'a kind with no restore: before it is no put-back hold: <_>' -ForEach @('powerback:op-1', 'deletemade:op-1', 'rebuild:op-1', 'run-x-w1', '') {
        InModuleScope VmMigrationFactory -Parameters @{ h = $_ } { Get-VmfPutBackHolderKind -WorkerId $h } | Should -BeNullOrEmpty
    }

    It 'a refusal of the new version names the job of a new hold, and calls a 1.1.0 hold a restore' {
        InModuleScope VmMigrationFactory { Format-VmfMachineLeaseRefusal -Lease ([pscustomobject]@{ workerId = 'restore:powerback:op-1' }) -VmName 'app01' } |
            Should -BeLike "The product runs Return to the power state on 'app01'.*"
        InModuleScope VmMigrationFactory { Format-VmfMachineLeaseRefusal -Lease ([pscustomobject]@{ workerId = 'restore:op-9' }) -VmName 'app01' } |
            Should -BeLike "The product runs Restore this machine on 'app01'.*"
    }
}
