#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
<#
FAKE-BLOB-OWN-THREAD-1: the stand-in blob service of the store tests
(_FakeBlobService.ps1) takes and answers each request on a dedicated thread,
never on the .NET thread pool.

Before, its accept loop awaited GetContextAsync and each answer ran as
Task.Run with Task.Delay, so each answer waited for a free thread-pool thread.
On a busy CI runner the headers then came late, and the limit tests of
StoreRequestTimeout.Tests.ps1 counted that time against the product: the wait
for headers in 'a store that sends its headers at once finishes a slow body'
was raised from 0.3 s to 1.5 s to 3 s after CI failures.

These tests hold every thread the pool may have (VmfPoolStarver,
_ThreadPoolStarved.ps1), as StoreCallStarved.Tests.ps1 does, and send store
requests through the product's own path, which needs no thread-pool thread on
plain HTTP (STORE-CALL-SLOW-1). The service must answer while the pool is held.
#>
BeforeAll {
    $script:repo = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repo 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_FakeBlobService.ps1')
    . (Join-Path $PSScriptRoot '_ThreadPoolStarved.ps1')
    . (Join-Path $PSScriptRoot '_TempWork.ps1')
    . (Join-Path $PSScriptRoot '_BoundedProcess.ps1')
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath

    $script:dir = Join-Path (New-VmfTestTemp -Prefix 'fakeblob') 'c'
    New-Item -ItemType Directory -Path $script:dir | Out-Null
    Set-Content (Join-Path $script:dir 'doc1.json') -Value '{"n":1}' -NoNewline -Encoding utf8NoBOM
    Set-Content (Join-Path $script:dir 'doc2.json') -Value '{"n":2}' -NoNewline -Encoding utf8NoBOM
    # The pool is held far longer than a request may wait: a service that
    # needs the pool answers only after the hold, so the request ends at its
    # limit with no answer. Neither number is near the time a correct
    # service takes (a few ms on a dedicated thread).
    $script:holdMs = 30000
    $script:limitMs = 10000
    # One GET through the product's own send, with its own limit for the
    # headers and the body. The send and the body read run on dedicated
    # threads (STORE-CALL-SLOW-1, STORE-BODY-DEADLINE-1).
    $script:Get = { param([string]$Base, [string]$Name)
        InModuleScope VmMigrationFactory -Parameters @{ u = "$($Base)cont/$Name"; l = $script:limitMs } {
            Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs $l -BodyTimeoutMs $l
        }
    }
}
AfterAll {
    [VmfPoolStarver]::Release()
    Remove-VmfTestTemp
}

Describe 'FAKE-BLOB-OWN-THREAD-1: the stand-in blob service answers on its own threads' {
    BeforeEach {
        $script:svc = [VmfFakeBlobService]::new($script:dir, 0)
    }
    AfterEach {
        [VmfPoolStarver]::Release()
        $script:svc.Dispose()
    }

    It 'answers no request on a thread-pool thread' {
        $script:svc.LatencyMs = 50
        $script:svc.TrickleMs = 20
        $one = & $script:Get $script:svc.BaseUri 'doc1.json'
        $missing = & $script:Get $script:svc.BaseUri 'nothing.json'
        $one.StatusCode | Should -Be 200
        $missing.StatusCode | Should -Be 404
        $script:svc.Requests | Should -Be 2
        $script:svc.PoolAnswers | Should -Be 0 -Because 'an answer on a thread-pool thread waits for a free one on a busy runner, and a limit test counts that wait'
    }

    It 'answers a request, with its wait and a body sent one byte at a time, while the thread pool has no free thread' -Tag 'TimeBound' -Skip:(-not $IsWindows) {
        # The pooled connection is open before the pool is held, as in
        # StoreCallStarved.Tests.ps1.
        (& $script:Get $script:svc.BaseUri 'doc1.json').StatusCode | Should -Be 200
        $script:svc.LatencyMs = 100
        $script:svc.TrickleMs = 50
        [VmfPoolStarver]::Starve($script:holdMs) | Should -BeTrue
        [VmfPoolStarver]::IsStarved(300) | Should -BeTrue -Because 'the test proves nothing unless the pool really has no free thread'
        $err = $null
        $r = $null
        try { $r = & $script:Get $script:svc.BaseUri 'doc2.json' } catch { $err = $_ }
        $stillHeld = [VmfPoolStarver]::IsStarved(50)
        [VmfPoolStarver]::Release()
        $err | Should -BeNullOrEmpty -Because "the service answers from its own threads while the pool is held for $($script:holdMs) ms ($err)"
        $stillHeld | Should -BeTrue -Because 'the request must run while the pool is held'
        $r.StatusCode | Should -Be 200
        [System.Text.Encoding]::UTF8.GetString($r.Content) | Should -BeExactly '{"n":2}'
    }

    It 'ends the wait of each answer when it is disposed, and leaves no thread of its own running' {
        # A test that leaves a store with no answer (LatencyMs of 20 s) must
        # not leave a thread waiting after the service is gone.
        $script:svc.LatencyMs = 60000
        $client = [System.Net.Http.HttpClient]::new()
        try {
            $null = $client.GetAsync("$($script:svc.BaseUri)cont/doc1.json")
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            while ($script:svc.Answering -lt 1 -and $clock.ElapsedMilliseconds -lt 30000) { [System.Threading.Thread]::Sleep(10) }
            $script:svc.Answering | Should -Be 1 -Because 'the request reached the service, and its answer waits'
            $script:svc.ThreadsAlive | Should -Be 2 -Because 'the thread that takes the requests and the thread of the answer run'
            $script:svc.Dispose()
            # Read at once: Dispose returns only when its threads ended.
            $script:svc.ThreadsAlive | Should -Be 0 -Because 'Dispose stops the listener and waits for the thread that takes the requests and for each answer thread'
            $script:svc.Answering | Should -Be 0 -Because 'Dispose ends the wait of each answer; with no end, its thread waits the whole 60 s'
        }
        finally { $client.Dispose() }
    }

    It 'waits in Dispose for an answer that ends only after Dispose started' -Tag 'TimeBound' {
        # The gate holds the answer, and Dispose does not end that wait. A
        # thread opens the gate only when Dispose starts to wait for its
        # threads (Joining). A Dispose with no wait block at all returns with
        # the gate still closed and the answer thread alive, at any speed. A
        # Dispose that sets Joining and drops only the waits is a race that
        # this test very likely wins. TimeBound: the opener must start within
        # the 10 s that Dispose waits.
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        $script:svc.Gate = $gate
        $client = [System.Net.Http.HttpClient]::new()
        $opener = $null
        # Ends the wait of the opener at once if Dispose never set Joining.
        $cancel = [System.Threading.ManualResetEventSlim]::new($false)
        try {
            $null = $client.GetAsync("$($script:svc.BaseUri)cont/doc1.json")
            $script:svc.AtGate.Wait(30000) | Should -BeTrue -Because 'the answer reached the gate and is held there'
            $opener = Start-ThreadJob -ArgumentList $script:svc.Joining, $gate, $cancel {
                param($joining, $g, $stop)
                $null = [System.Threading.WaitHandle]::WaitAny(@($joining.WaitHandle, $stop.WaitHandle), 60000)
                $g.Set()
            }
            $script:svc.Dispose()
            $script:svc.ThreadsAlive | Should -Be 0 -Because 'Dispose waits for the answer thread that it could not end'
            $script:svc.Answering | Should -Be 0
        }
        finally {
            $gate.Set()
            $cancel.Set()
            if ($opener) { $null = Wait-Job $opener -Timeout 60; Remove-Job $opener -Force }
            $client.Dispose()
        }
    }

    It 'a request whose body is cut off does not end the test process, and the service goes on answering' {
        # An answer thread with no catch that throws ends the whole process.
        # When the answers ran as tasks, such an error ended only the task.
        $probe = Join-Path $TestDrive 'cut-body.ps1'
        $folder = Join-Path $TestDrive 'cut-body'
        New-Item -ItemType Directory -Path $folder | Out-Null
        Set-Content (Join-Path $folder 'doc.json') -Value '{"n":1}' -NoNewline -Encoding utf8NoBOM
        $lines = @(
            'param([string]$Helper, [string]$Folder)'
            '$ErrorActionPreference = ''Stop'''
            '. $Helper'
            '$svc = [VmfFakeBlobService]::new($Folder, 0)'
            'try {'
            '    $port = ([uri]$svc.BaseUri).Port'
            '    $tcp = [System.Net.Sockets.TcpClient]::new(''127.0.0.1'', $port)'
            '    $s = $tcp.GetStream()'
            '    $head = "PUT /cont/x.json HTTP/1.1`r`nHost: localhost:$port`r`nContent-Length: 100000`r`n`r`n"'
            '    $b = [Text.Encoding]::ASCII.GetBytes($head + (''a'' * 10))'
            '    $s.Write($b, 0, $b.Length); $s.Flush()'
            '    $clock = [System.Diagnostics.Stopwatch]::StartNew()'
            '    while ($svc.Requests -lt 1 -and $clock.ElapsedMilliseconds -lt 30000) { [System.Threading.Thread]::Sleep(10) }'
            '    # The connection is reset with the body not all sent.'
            '    $tcp.Client.LingerState = [System.Net.Sockets.LingerOption]::new($true, 0)'
            '    $tcp.Close()'
            '    $clock.Restart()'
            '    while ($svc.Answering -gt 0 -and $clock.ElapsedMilliseconds -lt 30000) { [System.Threading.Thread]::Sleep(10) }'
            '    $client = [System.Net.Http.HttpClient]::new()'
            '    $code = [int]$client.GetAsync("$($svc.BaseUri)cont/doc.json").GetAwaiter().GetResult().StatusCode'
            '    $client.Dispose()'
            '    # Read after Dispose, which waits for each answer thread: the client'
            '    # can have the whole answer before its thread counts itself out.'
            '    $svc.Dispose()'
            '    "SEEN $($svc.Requests) ANSWERING $($svc.Answering) ALIVE $($svc.ThreadsAlive) THEN $code"'
            '}'
            'finally { $svc.Dispose() }'
        )
        Set-Content -Path $probe -Value $lines -Encoding utf8NoBOM
        $r = Invoke-VmfBoundedProcess -FilePath ([Environment]::ProcessPath) -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $probe, '-Helper', (Join-Path $PSScriptRoot '_FakeBlobService.ps1'), '-Folder', $folder) -TimeoutSeconds 120
        $r.TimedOut | Should -BeFalse -Because $r.Text
        $r.ExitCode | Should -Be 0 -Because "an error in an answer thread must not end the process ($($r.Text))"
        $r.Output | Should -Match 'SEEN 2 ANSWERING 0 ALIVE 0 THEN 200' -Because "the cut request reached the service, its answer ended, and the next request is answered ($($r.Text))"
    }
}


Describe 'STORE-OVERLAP-HOLD-1: the meeting of the stand-in blob service' {
    # A store test proves that the product sends its reads together by a
    # meeting: each read waits until MeetCount are in flight. No limit here is
    # near the time a correct service takes: the meetings that must end end at
    # once, and each far limit (60 s) only ends a wait on a broken service.
    BeforeEach {
        $script:svc = [VmfFakeBlobService]::new($script:dir, 0)
        $script:client = [System.Net.Http.HttpClient]::new()
        $script:client.Timeout = [timespan]::FromSeconds(90)
        # GETs sent together; the answers' status codes, each wait bounded.
        $script:Send = { param([string[]]$Names)
            $tasks = @(foreach ($n in $Names) { $script:client.GetAsync("$($script:svc.BaseUri)cont/$n") })
            [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$tasks, 120000) | Should -BeTrue -Because 'each answer comes in its limit'
            @($tasks | ForEach-Object { [int]$_.Result.StatusCode })
        }
    }
    AfterEach {
        $script:client.Dispose()
        $script:svc.Dispose()
    }

    It 'holds each request until the count is in flight together, then answers all of them' {
        $script:svc.MeetCount = 3
        $script:svc.MeetLimitMs = 60000
        $codes = & $script:Send @('doc1.json', 'doc2.json', 'doc1.json')
        $codes | Should -Be @(200, 200, 200)
        $script:svc.Met | Should -BeTrue -Because 'three requests were in flight together'
        $script:svc.MeetTimedOut | Should -BeFalse
        $script:svc.MaxInFlight | Should -Be 3
    }

    It 'a request alone ends its wait at the limit, says so, and the meeting is over for later requests' {
        $script:svc.MeetCount = 2
        $script:svc.MeetLimitMs = 200
        (& $script:Send @('doc1.json')) | Should -Be @(200)
        $script:svc.MeetTimedOut | Should -BeTrue -Because 'the second request never came'
        $script:svc.Met | Should -BeFalse -Because 'two requests were never in flight together'
        # A later request is not held: with the meeting still on it would wait
        # the 60 s, past the client limit of 30 s.
        $script:svc.MeetLimitMs = 60000
        $script:client.Dispose()
        $script:client = [System.Net.Http.HttpClient]::new()
        $script:client.Timeout = [timespan]::FromSeconds(30)
        (& $script:Send @('doc2.json')) | Should -Be @(200)
    }

    It 'a wait that reaches its limit ends the meeting for a request that still waits' {
        # The first request waits with a far limit; the second, sent once the
        # first waits, has a short one. When the second reaches its limit, the
        # meeting is over, and the first goes on at once: a product that sends
        # some of its reads together fails in one limit, not in one for each.
        $script:svc.MeetCount = 3
        $script:svc.MeetLimitMs = 60000
        $script:client.Timeout = [timespan]::FromSeconds(30)
        $first = $script:client.GetAsync("$($script:svc.BaseUri)cont/doc1.json")
        $script:svc.AtMeet.Wait(30000) | Should -BeTrue -Because 'the first request waits at the meeting'
        $script:svc.MeetLimitMs = 200
        (& $script:Send @('doc2.json')) | Should -Be @(200)
        $first.Wait(60000) | Should -BeTrue -Because 'the first answer comes in its limit'
        [int]$first.Result.StatusCode | Should -Be 200 -Because 'with the meeting still on, the first request waits 60 s, past the client limit of 30 s'
        $script:svc.MeetTimedOut | Should -BeTrue
        $script:svc.Met | Should -BeFalse
    }

    It 'does not hold a request that MeetPattern does not match' {
        $script:svc.MeetCount = 2
        $script:svc.MeetPattern = 'doc2\.json$'
        $script:svc.MeetLimitMs = 60000
        $script:client.Timeout = [timespan]::FromSeconds(30)
        (& $script:Send @('doc1.json')) | Should -Be @(200)
        $script:svc.Met | Should -BeFalse
        $script:svc.MeetTimedOut | Should -BeFalse -Because 'the request took no part in the meeting'
    }

    It 'holds a request that MeetPattern matches' {
        $script:svc.MeetCount = 2
        $script:svc.MeetPattern = 'doc2\.json$'
        $script:svc.MeetLimitMs = 200
        (& $script:Send @('doc2.json')) | Should -Be @(200)
        $script:svc.MeetTimedOut | Should -BeTrue -Because 'the matched request waited for a second one that never came'
    }

    It 'counts out a request that was answered: two requests one after another never meet' {
        $script:svc.MeetCount = 2
        $script:svc.MeetLimitMs = 200
        (& $script:Send @('doc1.json')) | Should -Be @(200)
        $script:svc.ResetCounts()
        (& $script:Send @('doc2.json')) | Should -Be @(200)
        $script:svc.Met | Should -BeFalse -Because 'the first request was answered before the second came'
        $script:svc.MeetTimedOut | Should -BeTrue
    }

    It 'a request that MeetPattern does not match, answered during an open meeting, does not leave the meeting count' {
        $script:svc.MeetCount = 2
        $script:svc.MeetPattern = 'doc2\.json$'
        $script:svc.MeetLimitMs = 60000
        $script:client.Timeout = [timespan]::FromSeconds(30)
        $null = $script:client.GetAsync("$($script:svc.BaseUri)cont/doc2.json")
        $script:svc.AtMeet.Wait(30000) | Should -BeTrue -Because 'the matched request waits at the meeting'
        (& $script:Send @('doc1.json')) | Should -Be @(200)
        $script:svc.MeetIn | Should -Be 1 -Because 'only the matched request that still waits is in the meeting count'
        $script:svc.Met | Should -BeFalse
    }

    It 'after a timeout, a later group that reaches MeetCount does not set Met' {
        $script:svc.MeetCount = 2
        $script:svc.MeetLimitMs = 200
        (& $script:Send @('doc1.json')) | Should -Be @(200)
        $script:svc.MeetTimedOut | Should -BeTrue
        # The two later requests stay in flight (a far wait that Dispose ends),
        # so both are in the meeting count together.
        $script:svc.LatencyMs = 60000
        $null = $script:client.GetAsync("$($script:svc.BaseUri)cont/doc1.json")
        $null = $script:client.GetAsync("$($script:svc.BaseUri)cont/doc2.json")
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        while ($script:svc.MeetIn -lt 2 -and $clock.ElapsedMilliseconds -lt 30000) { [System.Threading.Thread]::Sleep(10) }
        $script:svc.MeetIn | Should -Be 2 -Because 'both later requests are in flight'
        $script:svc.Met | Should -BeFalse -Because 'the meeting ended at the timeout; a later group is not a meeting'
    }

    It 'ResetCounts clears Met and MeetTimedOut, and a new meeting is held' {
        $script:svc.MeetCount = 2
        $script:svc.MeetLimitMs = 200
        $null = & $script:Send @('doc1.json')
        $script:svc.MeetTimedOut | Should -BeTrue
        $script:svc.ResetCounts()
        $script:svc.MeetTimedOut | Should -BeFalse
        $script:svc.Met | Should -BeFalse
        $script:svc.MeetLimitMs = 60000
        (& $script:Send @('doc1.json', 'doc2.json')) | Should -Be @(200, 200)
        $script:svc.Met | Should -BeTrue
        $script:svc.ResetCounts()
        $script:svc.Met | Should -BeFalse
    }

    It 'Dispose ends a wait at the meeting, and leaves no thread of its own running' {
        $script:svc.MeetCount = 2
        $script:svc.MeetLimitMs = 60000
        $null = $script:client.GetAsync("$($script:svc.BaseUri)cont/doc1.json")
        $script:svc.AtMeet.Wait(30000) | Should -BeTrue -Because 'the request waits at the meeting'
        $script:svc.Dispose()
        # Dispose waits at most 10 s for its threads; a meeting wait that
        # Dispose does not end lasts 60 s.
        $script:svc.ThreadsAlive | Should -Be 0 -Because 'Dispose ends the wait at the meeting'
    }
}
