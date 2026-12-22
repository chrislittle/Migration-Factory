#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

# FILE-HOLD-SIGNAL-1: the shared holder of the file store's race tests
# (tests/unit/_FileHold.ps1). It holds a file until a signal, fails loudly when
# it did not start, and never holds a file for longer than its outer limit:
# the open, the hold and the close of the test seam all end there.
#
# Every wait on the real clock here can fail only when the helper is wrong, or
# when the computer stops the test for 20 s: a state a slow computer could
# reach is made with the test seams (TestBlockOpen, TestBlockClose), not with a
# short time that the test hopes to beat.

BeforeAll {
    . (Join-Path $PSScriptRoot '_FileHold.ps1')
    function script:Test-FhOpenable([string]$Path) {
        try { [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None).Dispose(); $true }
        catch { $false }
    }
}

Describe 'FILE-HOLD-SIGNAL-1: a file held until a signal' {
    BeforeEach {
        $script:file = Join-Path $TestDrive "f-$([guid]::NewGuid().ToString('N').Substring(0,8)).lease"
        [System.IO.File]::WriteAllText($script:file, '{}')
    }
    AfterEach { Clear-VmfFileHolds }

    It 'returns with the file held, and holds it until the test lets go' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite'
        Test-FhOpenable $script:file | Should -BeFalse -Because 'the file is held when the call returns'
        [System.Threading.Thread]::Sleep(300)
        Test-FhOpenable $script:file | Should -BeFalse -Because 'no time limit of the test lets go, only the signal'
        Stop-VmfFileHold -Hold $hold
        Test-FhOpenable $script:file | Should -BeTrue
        $hold.ReleasedBy | Should -Be 'test'
        $global:VmfFileHolds.Count | Should -Be 0
    }

    It 'fails loudly when the holder cannot open the file' {
        $missing = Join-Path $TestDrive 'not-there.lease'
        { Start-VmfFileHold -Path $missing -Share 'None' -Access 'ReadWrite' } | Should -Throw "*could not open*not-there.lease*"
        $global:VmfFileHolds.Count | Should -Be 0
    }

    It 'fails loudly when the holder does not hold the file within its start limit, and then lets go' {
        # The open waits until the hold is let go, so the file is never held
        # within the start limit, however fast or slow the computer is.
        { Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -StartLimitMilliseconds 100 -TestBlockOpen } |
            Should -Throw '*did not hold*within 100 ms*'
        Test-FhOpenable $script:file | Should -BeTrue -Because 'a holder that opens after a failed start lets go at once'
        $global:VmfFileHolds.Count | Should -Be 0 -Because 'the failed start joined its thread'
    }

    It 'a failed start whose thread does not end stays in the cleanup list, and the cleanup ends it' {
        { Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -StartLimitMilliseconds 100 -StopLimitMilliseconds 100 -TestBlockOpen -TestBlockClose } |
            Should -Throw '*did not hold*stays in the cleanup list*'
        $global:VmfFileHolds.Count | Should -Be 1 -Because 'a thread that a failed start could not join is not lost'
        $left = $global:VmfFileHolds[0]
        $left.HasEnded | Should -BeFalse
        $left.LetClose()
        Clear-VmfFileHolds
        $left.HasEnded | Should -BeTrue
        $global:VmfFileHolds.Count | Should -Be 0
    }

    It 'the outer limit also ends a holder that never opens the file' {
        { Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -LimitMilliseconds 200 -TestBlockOpen } |
            Should -Throw '*did not open*within its outer limit of 200 ms*'
        $global:VmfFileHolds.Count | Should -Be 0
    }

    It 'the outer limit counts from when the holder is made, not from the open' {
        # No real-time window: the test reads the limit the hold waits with.
        # A correct hold waits with what is left of the 60 s limit, and at
        # least 500 ms passed before the test let it open. A hold that waited
        # a full limit from the open records 60000; a hold that read the value
        # before it was recorded gives the initial -1. Both fail. A delay of
        # the test only makes the recorded value smaller, and it stays above
        # 0 unless the test stalls for nearly 60 s.
        $hold = [VmfFileHold]::new($script:file, [System.IO.FileShare]::None, [System.IO.FileAccess]::ReadWrite, 60000, $true, $false)
        $global:VmfFileHolds.Add($hold)
        $hold.Begin()
        [System.Threading.Thread]::Sleep(500)
        $hold.LetOpen()
        $hold.WaitHeld(20000) | Should -BeTrue
        $hold.HoldWaitMilliseconds | Should -BeGreaterThan 0 -Because 'the hold records its limit before it signals that the file is held, so the test never reads the initial -1'
        $hold.HoldWaitMilliseconds | Should -BeLessOrEqual 59500 -Because 'the hold waits with what is left of the 60 s limit, and at least 500 ms passed before the open'
        Stop-VmfFileHold -Hold $hold
    }

    It 'the close of the test seam ends at the outer limit when nobody lets it close' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -LimitMilliseconds 300 -TestBlockClose
        $hold.Release()
        $hold.WaitEnded(20000) | Should -BeTrue -Because 'the close waits for LetClose or the outer limit, not for ever'
        Test-FhOpenable $script:file | Should -BeTrue
    }

    It 'the cleanup lets the close of the test seam go, so a test that failed before LetClose leaves nothing held' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -TestBlockClose
        Clear-VmfFileHolds
        $hold.HasEnded | Should -BeTrue
        $global:VmfFileHolds.Count | Should -Be 0
        Test-FhOpenable $script:file | Should -BeTrue
    }
    It 'lets go at the pause that reaches the set number of tries, and not before' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -ReleaseAfterTries 3
        Step-VmfFileHold; Step-VmfFileHold
        $hold.WaitEnded(300) | Should -BeFalse -Because 'two pauses are fewer than three tries'
        Test-FhOpenable $script:file | Should -BeFalse
        Step-VmfFileHold
        $hold.HasEnded | Should -BeTrue -Because 'the pause that lets go waits for the holder to close the file'
        Test-FhOpenable $script:file | Should -BeTrue
        $hold.ReleasedBy | Should -Be 'store'
        $hold.TriesAtRelease | Should -Be 3
        Stop-VmfFileHold -Hold $hold
    }

    It 'does not let go before the set time since the first pause' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -ReleaseAfterTries 1 -ReleaseAfterMilliseconds 30000
        1..5 | ForEach-Object { Step-VmfFileHold }
        $hold.HasEnded | Should -BeFalse -Because 'five pauses came long before 30 s'
        $hold.Tries | Should -Be 5
        Stop-VmfFileHold -Hold $hold
        $hold.ReleasedBy | Should -Be 'test'
    }

    It 'lets go at the first pause after the set time since the first pause' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -ReleaseAfterTries 1 -ReleaseAfterMilliseconds 400
        Step-VmfFileHold
        [System.Threading.Thread]::Sleep(450)
        Step-VmfFileHold
        $hold.HasEnded | Should -BeTrue
        $hold.ReleasedBy | Should -Be 'store'
        $hold.ReleasedAfterMilliseconds | Should -BeGreaterOrEqual 400
        $hold.TriesAtRelease | Should -Be 2 -Because 'the first pause starts the time'
        Stop-VmfFileHold -Hold $hold
    }

    It 'with no release on tries, only the test lets go' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'Read' -Access 'Read'
        1..5 | ForEach-Object { Step-VmfFileHold }
        $hold.HasEnded | Should -BeFalse
        $hold.Tries | Should -Be 5
        Stop-VmfFileHold -Hold $hold
        $hold.ReleasedBy | Should -Be 'test'
    }

    It 'a pause that lets go is an error when the holder does not close the file within its limit' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -ReleaseAfterTries 1 -TestBlockClose
        { Step-VmfFileHold -LimitMilliseconds 100 } | Should -Throw '*did not close it within 100 ms of the release by the store*'
        $hold.LetClose()
        Stop-VmfFileHold -Hold $hold
    }

    It 'a hold that ended at its outer limit is an error, not a release' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -LimitMilliseconds 200
        $hold.WaitEnded(20000) | Should -BeTrue -Because 'the outer limit ends a hold nobody lets go of'
        Test-FhOpenable $script:file | Should -BeTrue
        { Stop-VmfFileHold -Hold $hold } | Should -Throw '*outer limit*'
    }

    It 'a holder that does not close the file within the limit of the stop is an error' {
        $hold = Start-VmfFileHold -Path $script:file -Share 'None' -Access 'ReadWrite' -TestBlockClose
        { Stop-VmfFileHold -Hold $hold -LimitMilliseconds 100 } | Should -Throw '*did not close it within 100 ms*'
        $hold.LetClose()
        $hold.WaitEnded(20000) | Should -BeTrue
    }

    It 'clears every hold a test left' {
        $one = Start-VmfFileHold -Path $script:file -Share 'Read' -Access 'Read'
        $two = Start-VmfFileHold -Path $script:file -Share 'Read' -Access 'Read'
        $global:VmfFileHolds.Count | Should -Be 2
        Clear-VmfFileHolds
        $one.HasEnded | Should -BeTrue
        $two.HasEnded | Should -BeTrue
        $global:VmfFileHolds.Count | Should -Be 0
    }
}
