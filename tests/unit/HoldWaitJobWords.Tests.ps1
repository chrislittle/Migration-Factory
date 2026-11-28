#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# HOLD-WAIT-JOB-WORDS-1: a wave that waits names the job that holds its machine.
#
# When the service cannot start a stopped wave again because a job holds one of
# its machines, it writes a 'held' line (Write-VmfResumeHoldLine). Every job
# that holds a machine as a restore does gave HoldBy 'restore', and the line and
# the page said "waits for a restore to finish" - also while Return to the
# power state or Delete these disks held it.
#
# Now Get-VmfResumeLeaseHold gives the action of the hold too (HoldAction), the
# line names it and records it as data (holdAction), and the page shows it
# (tests/js/retry-wait-says-why.test.js). A restore keeps its words.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_TempWork.ps1')
    $script:temp = New-VmfTestTemp -Prefix 'hwj'

    function Script:Hold([string[]]$Holders) {
        $leases = @($Holders | ForEach-Object { [pscustomobject]@{ vmId = "/x/$_"; workerId = $_ } })
        InModuleScope VmMigrationFactory -Parameters @{ l = $leases } { Get-VmfResumeLeaseHold -Plan ([pscustomobject]@{ entries = @() }) -Wave 'w1' -Leases $l }
    }
    function Script:NewRun {
        $rp = Join-Path $script:temp "hwj-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        InModuleScope VmMigrationFactory -Parameters @{ rp = $rp } { Initialize-VmfRun -RunPath $rp -RunId 'hwj' | Out-Null }
        $rp
    }
    function Script:Held([string]$RunPath) {
        InModuleScope VmMigrationFactory -Parameters @{ rp = $RunPath } { @(Read-VmfEvents -RunPath $rp -Step 'resume' | Where-Object { [string]$_.code -eq 'held' }) }
    }
}

AfterAll { if ($script:temp -and (Test-Path $script:temp)) { Remove-Item $script:temp -Recurse -Force } }

Describe 'HOLD-WAIT-JOB-WORDS-1: the hold names its action' {
    It 'a hold of <Holder> is said as <Action>' -ForEach @(
        @{ Holder = 'restore:op-1'; Action = 'Restore this machine' }
        @{ Holder = 'restore:finishrestore:op-1'; Action = 'Finish the restore' }
        @{ Holder = 'restore:finishrollback:op-1'; Action = 'Finish the rollback' }
        @{ Holder = 'restore:powerback:op-1'; Action = 'Return to the power state' }
        @{ Holder = 'restore:deleteearlier:op-1'; Action = 'Delete these disks' }
        @{ Holder = 'restore:deletemade:op-1'; Action = 'Delete these disks now' }
        @{ Holder = 'restore:checkvolumes:op-1'; Action = 'Check the volumes' }) {
        $h = Script:Hold @($Holder)
        $h.HoldBy | Should -Be 'restore'
        $h.HoldAction | Should -Be $Action
    }

    It 'of several, one by the order of the actions, so the cause does not change from pass to pass' {
        (Script:Hold @('restore:deletemade:op-2', 'restore:op-1')).HoldAction | Should -Be 'Restore this machine'
        (Script:Hold @('restore:checkvolumes:op-2', 'restore:powerback:op-1')).HoldAction | Should -Be 'Return to the power state'
        (Script:Hold @('restore:powerback:op-1', 'restore:checkvolumes:op-2')).HoldAction | Should -Be 'Return to the power state'
    }

    It 'a wave worker is still named before a put-back job, with no action' {
        $h = Script:Hold @('restore:powerback:op-1', 'run-x-w2')
        $h.HoldBy | Should -Be 'wave'
        $h.ContainsKey('HoldAction') | Should -BeFalse
    }
}

Describe 'HOLD-WAIT-JOB-WORDS-1: the held line names the job' {
    It 'a job that is not a restore: the line names its action and records it' {
        $rp = Script:NewRun
        InModuleScope VmMigrationFactory -Parameters @{ rp = $rp } { Write-VmfResumeHoldLine -RunPath $rp -Wave 'w1' -Hold @{ HoldBy = 'restore'; HoldWave = ''; HoldAction = 'Delete these disks' } } | Should -BeTrue
        $line = @(Script:Held $rp)[-1]
        $line.detail | Should -Be 'A machine in wave w1 waits for the job of Delete these disks to finish. Then the service starts wave w1 again.'
        $line.holdAction | Should -Be 'Delete these disks'
        $line.holdBy | Should -Be 'restore'
    }

    It 'a restore keeps its words: <Name>' -ForEach @(
        @{ Name = 'Restore this machine'; Hold = @{ HoldBy = 'restore'; HoldWave = ''; HoldAction = 'Restore this machine' } }
        @{ Name = 'no action given'; Hold = @{ HoldBy = 'restore'; HoldWave = '' } }) {
        $rp = Script:NewRun
        InModuleScope VmMigrationFactory -Parameters @{ rp = $rp; h = $Hold } { Write-VmfResumeHoldLine -RunPath $rp -Wave 'w1' -Hold $h } | Should -BeTrue
        @(Script:Held $rp)[-1].detail | Should -Be 'A machine in wave w1 waits for a restore to finish. Then the service starts wave w1 again.'
    }

    It 'once per cause: the same job is not said again, another job is' {
        $rp = Script:NewRun
        foreach ($a in 'Delete these disks', 'Delete these disks', 'Check the volumes') {
            $null = InModuleScope VmMigrationFactory -Parameters @{ rp = $rp; a = $a } { Write-VmfResumeHoldLine -RunPath $rp -Wave 'w1' -Hold @{ HoldBy = 'restore'; HoldWave = ''; HoldAction = $a } }
        }
        @(Script:Held $rp | ForEach-Object { [string]$_.holdAction }) | Should -Be @('Delete these disks', 'Check the volumes')
    }
}
