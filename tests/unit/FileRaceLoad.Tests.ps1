#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

# FILE-RACE-LOAD-1: on a busy computer the file store gave up on a held lease
# file too soon.
#
# Every file-store read, replace, delete, aside move, log append and lock take
# tries again while another handle holds the file (FILE-BACKEND-RACE-1). The
# wait was 1 second of clock time, counted from before the first try. On a
# busy computer that failed twice in this repository's own suites and once in
# CI on a GitHub runner (2026-11-18, WAVE-APPROVE-1: "Exception calling .ctor
# with 4 argument(s) ... rg-app--app-02--3572842f.lease ... being used by
# another process"): a holder that is not given the processor keeps its handle
# for longer than a second, and a thread that is not given the processor
# misses the whole second and makes ONE try.
#
# MEASURED on this computer (2026-11-20, 16 logical processors, 48 busy
# threads and 4 disk writers with Flush(true)): the longest stretch for which
# the store's own lease create, renew and delete kept a shared reader out was
# 65 ms (82 ms with no processor load). The I/O is short; the risk is the
# scheduler. So the wait is now 10 seconds (the same as the lock a
# version-checked writer waits for), AND at least a set number of tries,
# whatever the clock says.
#
# Most tests here hold the file from a second handle in THIS thread, and let
# go when the store has tried again a set number of times
# (Wait-VmfFileRetry is the store's pause between tries). That makes them
# independent of the speed of the computer. The tests of the clock bound use
# a second thread, because they test the clock.

BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')

    $script:storeApi = Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'Private' 'state' 'StoreApi.ps1'

    function Global:FrlRun {
        $rp = Join-Path $TestDrive "run-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path (Join-Path $rp 'leases') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $rp 'logs') -Force | Out-Null
        $rp
    }
    # Hold $Path from a second handle in this thread.
    function Global:FrlHold([string]$Path, [string]$Share) {
        $global:FrlHandle = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]$Share)
        $global:FrlRelease = { if ($global:FrlHandle) { $global:FrlHandle.Dispose(); $global:FrlHandle = $null } }
    }
    # Hold a file from another thread until a signal (FILE-HOLD-SIGNAL-1).
    . (Join-Path $PSScriptRoot '_FileHold.ps1')
    $script:wasWait = InModuleScope VmMigrationFactory { $script:VmfFileWaitMilliseconds }
    $script:wasTries = InModuleScope VmMigrationFactory { $script:VmfFileMinAttempts }
}
AfterAll { Clear-VmfFileHolds; Remove-Item function:FrlRun, function:FrlHold -ErrorAction SilentlyContinue }

Describe 'FILE-RACE-LOAD-1: the wait for a held file' {
    It 'is 10 seconds and at least 20 tries' {
        InModuleScope VmMigrationFactory {
            $script:VmfFileWaitMilliseconds | Should -Be 10000
            $script:VmfFileMinAttempts | Should -Be 20
        }
    }

    It 'every file-store retry loop asks the one rule (Test-VmfFileRetryLeft), and none asks the clock alone' {
        $code = Get-VmfCodeOnly -Path $script:storeApi
        $code | Should -Not -Match 'UtcNow\s+-ge\s+\$deadline' -Because 'a clock-only bound gives a thread that missed the wait ONE try'
        $code | Should -Not -Match 'UtcNow\s+-gt\s+\$deadline'
        $code | Should -Not -Match '\$attempt\s+-le\s+5' -Because 'the log append used to give up after 5 tries with no wait under test'
        ([regex]::Matches($code, 'Test-VmfFileRetryLeft\s+-')).Count | Should -Be 8 -Because 'read, replace, delete, aside move, put-back (ASIDE-PUTBACK-ONE-TRY-1), log append, and the lock take for a held lock and for a delete-pending one (FILE-LOCK-DENIED-FLAKE-1)'
        ([regex]::Matches($code, 'Wait-VmfFileRetry\b(?!\s*\{)')).Count | Should -BeGreaterOrEqual 6
    }
}

Describe 'FILE-RACE-LOAD-1: a thread that missed the whole wait still tries again' {
    BeforeEach {
        $script:rp = FrlRun
        $global:FrlHandle = $null
        $global:FrlRelease = $null
        $global:FrlTries = 0
        $global:FrlReleaseAt = 3
        # The clock bound is already spent at the first try, as for a thread
        # the computer did not run for longer than the wait.
        InModuleScope VmMigrationFactory { $script:VmfFileWaitMilliseconds = 0; $script:VmfFileMinAttempts = 5 }
        Mock -ModuleName VmMigrationFactory Wait-VmfFileRetry {
            $global:FrlTries++
            if ($global:FrlReleaseAt -gt 0 -and $global:FrlTries -ge $global:FrlReleaseAt -and $global:FrlRelease) { & $global:FrlRelease; $global:FrlRelease = $null }
        }
    }
    AfterEach {
        if ($global:FrlHandle) { $global:FrlHandle.Dispose(); $global:FrlHandle = $null }
        InModuleScope VmMigrationFactory -Parameters @{ w = $script:wasWait; t = $script:wasTries } { param($w, $t) $script:VmfFileWaitMilliseconds = $w; $script:VmfFileMinAttempts = $t }
    }

    It 'a lease read while another handle holds the lease exclusively' {
        $file = Join-Path $script:rp 'leases' 'a.lease'
        [System.IO.File]::WriteAllText($file, '{"vmId":"a","workerId":"w1"}')
        FrlHold $file 'None'
        $text = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Read-VmfStoreText -RunPath $rp -RelPath 'leases/a.lease' }
        $text | Should -Match '"workerId":"w1"'
        $global:FrlTries | Should -Be 3
    }

    It 'a lease renewal (a replace) while another process reads the lease' {
        $file = Join-Path $script:rp 'leases' 'b.lease'
        [System.IO.File]::WriteAllText($file, 'old')
        FrlHold $file 'Read'
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Write-VmfStoreText -RunPath $rp -RelPath 'leases/b.lease' -Content 'new' }
        [System.IO.File]::ReadAllText($file) | Should -Be 'new'
        @(Get-ChildItem (Join-Path $script:rp 'leases') -Filter '*.tmp.*').Count | Should -Be 0
        $global:FrlTries | Should -Be 3
    }

    It 'a lease delete while another process reads the lease' {
        $file = Join-Path $script:rp 'leases' 'c.lease'
        [System.IO.File]::WriteAllText($file, '{}')
        FrlHold $file 'Read'
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Remove-VmfStoreItem -RunPath $rp -RelPath 'leases/c.lease' }
        Test-Path -LiteralPath $file | Should -BeFalse
        $global:FrlTries | Should -Be 3
    }

    It 'a worker releases its lease (Remove-VmfLease) while another process reads it: the lease is moved aside and removed' {
        $vmId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-app/providers/Microsoft.Compute/virtualMachines/app-02'
        $null = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp; v = $vmId } { param($rp, $v) New-VmfLease -RunPath $rp -VmId $v -WorkerId 'w1' }
        $file = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp; v = $vmId } { param($rp, $v) Get-VmfLeasePath -RunPath $rp -VmId $v }
        Test-Path -LiteralPath $file | Should -BeTrue
        FrlHold $file 'Read'
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp; v = $vmId } { param($rp, $v) Remove-VmfLease -RunPath $rp -VmId $v -WorkerId 'w1' }
        Test-Path -LiteralPath $file | Should -BeFalse
        @(Get-ChildItem (Join-Path $script:rp 'leases')).Count | Should -Be 0 -Because 'no lock file and no text moved aside is left'
        $global:FrlTries | Should -Be 3
    }

    It 'a log line appended while another process reads the log without write sharing' {
        $file = Join-Path $script:rp 'logs' 'events.jsonl'
        [System.IO.File]::WriteAllText($file, "first`n")
        FrlHold $file 'Read'
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Add-VmfStoreLine -RunPath $rp -RelPath 'logs/events.jsonl' -Line 'second' }
        [System.IO.File]::ReadAllText($file) | Should -Be "first`nsecond`n"
        $global:FrlTries | Should -Be 3
    }

    It 'the lock of a version-checked writer, held by another writer, is taken when that writer lets it go' {
        $doc = Join-Path $script:rp 'leases' 'e.lease'
        [System.IO.File]::WriteAllText($doc, '{}')
        [System.IO.File]::WriteAllText("$doc.lock", 'other')
        $global:FrlRelease = { [System.IO.File]::Delete("$doc.lock") }.GetNewClosure()
        $lock = InModuleScope VmMigrationFactory -Parameters @{ d = $doc } { param($d) Enter-VmfDocumentFileLock -Path $d -WaitMilliseconds 0 }
        try {
            $lock.Outcome | Should -Be 'held'
            $global:FrlTries | Should -Be 3
        }
        finally { InModuleScope VmMigrationFactory -Parameters @{ l = $lock } { param($l) Exit-VmfDocumentFileLock -Lock $l } }
    }

    It 'a file nobody lets go of is an error after the tries, and the error names the file and the wait' {
        $global:FrlReleaseAt = 0
        $file = Join-Path $script:rp 'leases' 'stuck.lease'
        [System.IO.File]::WriteAllText($file, '{}')
        FrlHold $file 'None'
        $err = $null
        try { InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Read-VmfStoreText -RunPath $rp -RelPath 'leases/stuck.lease' } }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -Match ([regex]::Escape($file))
        $err.Exception.Message | Should -Match 'tried 5 times'
        $err.Exception.Message | Should -Match 'another process kept the file open'
        $global:FrlTries | Should -Be 4 -Because 'five tries have four pauses between them'
    }

    It 'a replace and a delete of a file nobody lets go of are errors too, with no temporary file left' {
        $global:FrlReleaseAt = 0
        $file = Join-Path $script:rp 'leases' 'stuck2.lease'
        [System.IO.File]::WriteAllText($file, '{}')
        FrlHold $file 'Read'
        { InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Write-VmfStoreText -RunPath $rp -RelPath 'leases/stuck2.lease' -Content 'x' } } |
            Should -Throw '*tried 5 times*another process kept the file open*'
        { InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Remove-VmfStoreItem -RunPath $rp -RelPath 'leases/stuck2.lease' } } |
            Should -Throw '*tried 5 times*another process kept the file open*'
        @(Get-ChildItem (Join-Path $script:rp 'leases') -Filter '*.tmp.*').Count | Should -Be 0
        Test-Path -LiteralPath $file | Should -BeTrue
    }

    It 'a lock nobody lets go of is busy after the tries, not taken' {
        $global:FrlReleaseAt = 0
        $doc = Join-Path $script:rp 'leases' 'f.lease'
        [System.IO.File]::WriteAllText("$doc.lock", 'other')
        $lock = InModuleScope VmMigrationFactory -Parameters @{ d = $doc } { param($d) Enter-VmfDocumentFileLock -Path $d -WaitMilliseconds 0 }
        $lock.Outcome | Should -Be 'busy'
        $global:FrlTries | Should -Be 4
        [System.IO.File]::ReadAllText("$doc.lock") | Should -Be 'other'
    }
}

# FILE-LOCK-DENIED-FLAKE-1: on Windows, a lock file that its writer has just
# removed (Exit-VmfDocumentFileLock) while another handle still has it open is
# "delete pending": the name stays until the last handle closes, and a
# CreateNew of it throws UnauthorizedAccessException ("Access to the path ...
# is denied"), not IOException. The lock take did not catch that, so one writer
# of the reservation race test in Odcr.Tests.ps1 failed in CI on 2026-12-10.
# These tests make that state for real: hold the lock with delete sharing,
# delete it, and let go after a set number of tries. Linux removes the name at
# once, so the state cannot be made there.
Describe 'FILE-LOCK-DENIED-FLAKE-1: a lock file that is delete pending' -Skip:(-not $IsWindows) {
    BeforeEach {
        $script:rp = FrlRun
        $global:FrlHandle = $null
        $global:FrlRelease = $null
        $global:FrlTries = 0
        $global:FrlReleaseAt = 3
        InModuleScope VmMigrationFactory { $script:VmfFileWaitMilliseconds = 0; $script:VmfFileMinAttempts = 5 }
        Mock -ModuleName VmMigrationFactory Wait-VmfFileRetry {
            $global:FrlTries++
            if ($global:FrlReleaseAt -gt 0 -and $global:FrlTries -ge $global:FrlReleaseAt -and $global:FrlRelease) { & $global:FrlRelease; $global:FrlRelease = $null }
        }
        # A lock file another writer has just removed, still open in a handle.
        # File.Delete on a current Windows 11 removes the name at once (POSIX
        # delete), so the state is made with a delete-on-close handle that is
        # closed while a second handle stays open: the name stays, delete
        # pending, until FrlRelease closes the second handle (measured
        # 2026-12-10 on NTFS: Exists True, CreateNew UnauthorizedAccessException).
        function script:FrlPendingDelete([string]$Lock) {
            [System.IO.File]::WriteAllText($Lock, 'other')
            $owner = [System.IO.FileStream]::new($Lock, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]'ReadWrite, Delete', 4096, [System.IO.FileOptions]::DeleteOnClose)
            try { FrlHold $Lock 'ReadWrite, Delete' }
            finally { $owner.Dispose() }
        }
    }
    AfterEach {
        if ($global:FrlHandle) { $global:FrlHandle.Dispose(); $global:FrlHandle = $null }
        InModuleScope VmMigrationFactory -Parameters @{ w = $script:wasWait; t = $script:wasTries } { param($w, $t) $script:VmfFileWaitMilliseconds = $w; $script:VmfFileMinAttempts = $t }
    }

    It 'the state is real: a create of the name is refused with access denied, not as a file in use' {
        $doc = Join-Path $script:rp 'leases' 'p0.lease'
        FrlPendingDelete "$doc.lock"
        $err = $null
        try { [System.IO.File]::Open("$doc.lock", [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose() }
        catch { $err = $_.Exception }
        while ($err -is [System.Management.Automation.MethodInvocationException] -and $err.InnerException) { $err = $err.InnerException }
        $err | Should -BeOfType ([System.UnauthorizedAccessException])
    }

    It 'the lock take waits for the last handle to close and then takes the lock' {
        $doc = Join-Path $script:rp 'leases' 'p1.lease'
        [System.IO.File]::WriteAllText($doc, '{}')
        FrlPendingDelete "$doc.lock"
        $lock = InModuleScope VmMigrationFactory -Parameters @{ d = $doc } { param($d) Enter-VmfDocumentFileLock -Path $d -WaitMilliseconds 0 }
        try {
            $lock.Outcome | Should -Be 'held'
            $global:FrlTries | Should -Be 3
            [System.IO.File]::ReadAllText("$doc.lock") | Should -Be $lock.Token
        }
        finally { InModuleScope VmMigrationFactory -Parameters @{ l = $lock } { param($l) Exit-VmfDocumentFileLock -Lock $l } }
    }

    It 'a refusal that lasts for every try is the error itself, not a lock that is taken or a busy answer' {
        $global:FrlReleaseAt = 0
        $doc = Join-Path $script:rp 'leases' 'p2.lease'
        FrlPendingDelete "$doc.lock"
        $err = $null
        try { $null = InModuleScope VmMigrationFactory -Parameters @{ d = $doc } { param($d) Enter-VmfDocumentFileLock -Path $d -WaitMilliseconds 0 } }
        catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty -Because 'a real denial (a permission) must not be hidden as "another writer holds it"'
        $err.Exception.Message | Should -Match 'denied'
        $global:FrlTries | Should -Be 4 -Because 'five tries have four pauses between them'
    }
}

# The store waits for a holder that keeps the file for longer than one second.
# The holder lets go at the first pause of the store that comes 1500 ms or more
# after its first pause (FILE-HOLD-SIGNAL-1): so the store has met the held
# file and kept trying for at least 1.5 s, whatever the speed of the computer.
# A hold of a fixed 1500 ms started when the holder opened the file, before
# the store call, and proved nothing on a slow computer. The pauses here are
# real (25 ms each), and the clock bound of the store is the module's own.
Describe 'FILE-RACE-LOAD-1: a holder that keeps a lease for longer than one second' {
    BeforeEach {
        $script:rp = FrlRun
        Mock -ModuleName VmMigrationFactory Wait-VmfFileRetry { Step-VmfFileHold; [System.Threading.Thread]::Sleep(25) }
    }
    AfterEach { Clear-VmfFileHolds }

    It 'a read waits for it and reads the lease' {
        $file = Join-Path $script:rp 'leases' 'g.lease'
        [System.IO.File]::WriteAllText($file, '{"vmId":"g","workerId":"w1"}')
        $hold = Start-VmfFileHold -Path $file -Share 'None' -Access 'Read' -ReleaseAfterTries 1 -ReleaseAfterMilliseconds 1500
        $text = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Read-VmfStoreText -RunPath $rp -RelPath 'leases/g.lease' }
        Stop-VmfFileHold -Hold $hold
        $text | Should -Match '"workerId":"w1"'
        $hold.ReleasedBy | Should -Be 'store' -Because 'the store kept trying until the holder let go'
        $hold.ReleasedAfterMilliseconds | Should -BeGreaterOrEqual 1500
    }

    It 'a release waits for it and removes the lease' {
        $file = Join-Path $script:rp 'leases' 'h.lease'
        [System.IO.File]::WriteAllText($file, '{}')
        $hold = Start-VmfFileHold -Path $file -Share 'Read' -Access 'Read' -ReleaseAfterTries 1 -ReleaseAfterMilliseconds 1500
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Remove-VmfStoreItem -RunPath $rp -RelPath 'leases/h.lease' }
        Stop-VmfFileHold -Hold $hold
        Test-Path -LiteralPath $file | Should -BeFalse
        $hold.ReleasedBy | Should -Be 'store'
        $hold.ReleasedAfterMilliseconds | Should -BeGreaterOrEqual 1500
    }

    It 'a renewal waits for it and replaces the lease' {
        $file = Join-Path $script:rp 'leases' 'i.lease'
        [System.IO.File]::WriteAllText($file, 'old')
        $hold = Start-VmfFileHold -Path $file -Share 'Read' -Access 'Read' -ReleaseAfterTries 1 -ReleaseAfterMilliseconds 1500
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rp } { param($rp) Write-VmfStoreText -RunPath $rp -RelPath 'leases/i.lease' -Content 'new' }
        Stop-VmfFileHold -Hold $hold
        [System.IO.File]::ReadAllText($file) | Should -Be 'new'
        $hold.ReleasedBy | Should -Be 'store'
        $hold.ReleasedAfterMilliseconds | Should -BeGreaterOrEqual 1500
    }
}
