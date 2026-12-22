#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
<#
STORE-REQUEST-TIMEOUT-1: a run store request that gets no answer ends, with
all its attempts and their back-off, well inside the five-minute time limit of
the service (Consumption; host.json sets no functionTimeout).

Before: each attempt waited HttpClient's default, 100 s, and a request made up
to 5 attempts - about 8 minutes. On the lab install a schedule pass ended with
FunctionTimeoutException at 300 s after one store request waited about 3.5
minutes (FACADE-QUEUE-1, 2026-11-07).

The numbers, from what was measured (the item file has the sources):
  - the slowest store answer the lab install measured since every request
    shares one pooled client is 2.7 s (PAGE-LOAD-FREEZE-1, 4,889 calls), and
    a pass's slowest 1,020 ms (STORE-CALL-SLOW-1, 469 calls);
  - in the service, one attempt waits at most 20 s for the store's headers,
    and the whole request (every wait for headers and the back-off) at most
    40 s; once the headers came, the body has 100 s, as before (decided
    2026-11-09: a store that has started to answer finishes a large body);
  - the schedule and retention passes stop starting runs at 210 s, so 90 s
    are left for the last run and the pass record: two requests with no
    answer take 80 s.
  - the engine has no five-minute limit, and keeps its attempts as they were.

Tests against a real HTTP service on this computer (_FakeBlobService.ps1),
which waits LatencyMs before each answer: a mock that throws at once cannot
show a request that waits.
#>
BeforeAll {
    $script:repo = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    Import-Module (Join-Path $script:repo 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_FakeBlobService.ps1')
    # A body stream whose read waits until the stream is disposed, then gives
    # a clean end (0 bytes) - what a chunked answer with no Content-Length can
    # do when its limit disposes it.
    if (-not ('VmfHoldStream' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Threading;
public class VmfHoldStream : Stream
{
    readonly ManualResetEventSlim gate = new ManualResetEventSlim(false);
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    // CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: a read that no dispose ends gives up
    // after 20 s, so no test that uses it waits for ever (one hung for 35
    // minutes in a mutation check, before STORE-BODY-DEADLINE-1).
    public override int Read(byte[] buffer, int offset, int count)
    {
        gate.Wait(20000);
        return 0;
    }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    protected override void Dispose(bool disposing) { gate.Set(); base.Dispose(disposing); }
}
"@
    }
    . (Join-Path $PSScriptRoot '_TempWork.ps1')
    # CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the bound of a limit on the real clock.
    . (Join-Path $PSScriptRoot '_LimitWatch.ps1')
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    # Az is not installed in CI: a stand-in to mock, defined BEFORE the guard.
    function Global:Get-AzAccessToken { param($ResourceUrl) throw 'stub' }
    Block-VmfAzureCalls -TestFile $PSCommandPath

    $script:dir = Join-Path (New-VmfTestTemp -Prefix 'storetimeout') 'c'
    New-Item -ItemType Directory -Path $script:dir | Out-Null
    foreach ($i in 1..3) { Set-Content (Join-Path $script:dir "doc$i.json") -Value "{`"n`":$i}" -NoNewline -Encoding utf8NoBOM }
    $script:svc = [VmfFakeBlobService]::new($script:dir, 0)
    $script:svc.RequireToken = 'Bearer timeout-token'
    $script:Uri = { param($name) "$($script:svc.BaseUri)cont/$name" }
    # MAIN-RED-STORE-REQUEST-LATE-1: the first store request of a process
    # makes the store client, compiles its delegates and runs each function of
    # the path for the first time. That is done once a process, outside the
    # wait that the limit counts, but inside the window a test measures from
    # just before the call. MEASURED on this computer, in a new process: the
    # first given-up request ended 105 ms after its limit (66 ms before its
    # wait, 39 ms after it), a later one 4 ms. In CI the tests that bound a
    # time run in a new process of their own (Invoke-VmfPesterParallel.ps1,
    # TIMING-TESTS-SWEEP-1), and its first request, the first attempt of 'a
    # store that never answers', ended 1.47 s after its control timer with no
    # stall of the runner and no work item waiting (main run 49552086400),
    # while its second attempt ended on time. So one request that the store
    # answers and one that it does not answer run here first, on a service of
    # their own that is closed after, so no request of the tests' service is
    # left open.
    $warm = [VmfFakeBlobService]::new($script:dir, 0)
    try {
        InModuleScope VmMigrationFactory -Parameters @{ w = $warm; u = "$($warm.BaseUri)cont/doc1.json" } {
            $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs 20000 6>$null
            $w.LatencyMs = 20000
            try { $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs 100 } catch [System.TimeoutException] { $null = $_ }
        }
    }
    finally { $warm.Dispose() }
    # The values the module loads with, before any test changes them.
    $script:atLoad = InModuleScope VmMigrationFactory {
        @{
            ServiceAttemptMs = $script:VmfStoreServiceAttemptMs
            ServiceRequestMs = $script:VmfStoreServiceRequestMs
            EngineAttemptMs  = $script:VmfStoreEngineAttemptMs
            FloorMs          = $script:VmfStoreAttemptFloorMs
            BodyMs           = $script:VmfStoreBodyMs
        }
    }
    $script:envAtLoad = $env:FUNCTIONS_WORKER_RUNTIME
    function Global:Restore-StoreTimeoutLimits {
        param($Values)
        InModuleScope VmMigrationFactory -Parameters @{ v = $Values } {
            $script:VmfStoreServiceAttemptMs = $v.ServiceAttemptMs
            $script:VmfStoreServiceRequestMs = $v.ServiceRequestMs
            $script:VmfStoreEngineAttemptMs = $v.EngineAttemptMs
            $script:VmfStoreAttemptFloorMs = $v.FloorMs
            $script:VmfStoreBodyMs = $v.BodyMs
        }
    }
    # The default of a pass's budget, read from the function itself.
    function Global:Get-PassBudgetDefault {
        param([string]$Name)
        $ast = (InModuleScope VmMigrationFactory -Parameters @{ n = $Name } { Get-Command $n }).ScriptBlock.Ast
        $param = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.ParameterAst] -and $x.Name.VariablePath.UserPath -eq 'BudgetSeconds' }, $true) | Select-Object -First 1
        [int]$param.DefaultValue.Value
    }
}
AfterAll {
    $script:svc.Dispose()
    Remove-VmfTestTemp
    $env:FUNCTIONS_WORKER_RUNTIME = $script:envAtLoad
    Remove-Item 'function:\Get-AzAccessToken', 'function:\Restore-StoreTimeoutLimits', 'function:\Get-PassBudgetDefault' -ErrorAction SilentlyContinue
}

Describe 'STORE-REQUEST-TIMEOUT-1: the limits' {
    It 'in the service, one attempt waits at most 20 seconds and the whole request at most 40 seconds' {
        $limit = InModuleScope VmMigrationFactory { Get-VmfStoreRequestLimit -HostTimeLimited $true }
        $limit.AttemptMs | Should -Be 20000
        $limit.BudgetMs | Should -Be 40000
        $limit.BodyMs | Should -Be 100000 -Because 'a store that has started to answer finishes its body under the limit the service had before'
        $script:atLoad.ServiceAttemptMs | Should -Be 20000
        $script:atLoad.ServiceRequestMs | Should -Be 40000
    }

    It 'two requests with no answer end inside the 90 seconds a pass keeps after its budget' {
        $limit = InModuleScope VmMigrationFactory { Get-VmfStoreRequestLimit -HostTimeLimited $true }
        foreach ($name in 'Test-VmfPassTimeLeft', 'Test-VmfRetentionTimeLeft') {
            $budget = Get-PassBudgetDefault -Name $name
            $budget | Should -Be 210 -Because "$name stops starting runs at 210 s"
            ($budget * 1000 + 2 * $limit.BudgetMs) | Should -BeLessThan 300000 -Because 'the last run the pass started and the pass record must both end inside the five-minute limit'
        }
    }

    It 'a request in the service gets at least two attempts, and an attempt waits far longer than the slowest answer measured' {
        $limit = InModuleScope VmMigrationFactory { Get-VmfStoreRequestLimit -HostTimeLimited $true }
        $limit.BudgetMs | Should -BeGreaterOrEqual (2 * $limit.AttemptMs)
        # 2.7 s: the slowest store answer measured on the lab install since one pooled client.
        $limit.AttemptMs | Should -BeGreaterOrEqual (5 * 2700)
    }

    It 'outside the service (the engine, a script) each attempt waits 100 seconds as before, with no limit on the whole request' {
        $limit = InModuleScope VmMigrationFactory { Get-VmfStoreRequestLimit -HostTimeLimited $false }
        $limit.AttemptMs | Should -Be 100000
        $limit.BudgetMs | Should -Be 0
        $limit.BodyMs | Should -Be 100000
    }

    It 'the service is known by the setting Azure Functions gives every function app, and the install sets it' {
        try {
            $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
            InModuleScope VmMigrationFactory { Test-VmfStoreHostTimeLimited } | Should -BeTrue
            (InModuleScope VmMigrationFactory { Get-VmfStoreRequestLimit }).BudgetMs | Should -Be 40000
            $env:FUNCTIONS_WORKER_RUNTIME = $null
            InModuleScope VmMigrationFactory { Test-VmfStoreHostTimeLimited } | Should -BeFalse
            (InModuleScope VmMigrationFactory { Get-VmfStoreRequestLimit }).BudgetMs | Should -Be 0
        }
        finally { $env:FUNCTIONS_WORKER_RUNTIME = $script:envAtLoad }
        Get-VmfCodeOnly -Path (Join-Path $script:repo 'infra' 'platform.bicep') -Language CStyle | Should -Match "FUNCTIONS_WORKER_RUNTIME:\s*'powershell'"
    }

    It 'the next attempt waits what is left of the request, and starts only with a second or more left' -ForEach @(
        @{ Elapsed = 0; Attempt = 20000; Budget = 40000; Want = 20000 }
        @{ Elapsed = 25000; Attempt = 20000; Budget = 40000; Want = 15000 }
        @{ Elapsed = 38999; Attempt = 20000; Budget = 40000; Want = 1001 }
        @{ Elapsed = 39001; Attempt = 20000; Budget = 40000; Want = 0 }
        @{ Elapsed = 45000; Attempt = 20000; Budget = 40000; Want = 0 }
        @{ Elapsed = 900000; Attempt = 100000; Budget = 0; Want = 100000 }
    ) {
        InModuleScope VmMigrationFactory -Parameters $_ {
            Get-VmfStoreAttemptTimeoutMs -ElapsedMs $Elapsed -AttemptMs $Attempt -BudgetMs $Budget | Should -Be $Want
        }
    }
}

Describe 'STORE-REQUEST-TIMEOUT-1: a request over HTTP' {
    BeforeEach {
        Mock -ModuleName VmMigrationFactory Get-AzAccessToken { [pscustomobject]@{ Token = 'timeout-token' } }
        $script:svc.ResetCounts()
        $script:svc.LatencyMs = 0
        $script:svc.TrickleMs = 0
    }
    AfterEach {
        $env:FUNCTIONS_WORKER_RUNTIME = $script:envAtLoad
        $script:svc.LatencyMs = 0
        $script:svc.TrickleMs = 0
        Restore-StoreTimeoutLimits -Values $script:atLoad
    }

    # STORE-REQUEST-TIMEOUT-TEST-FLAKY-3: a test here that counts attempts
    # against the limit on the whole request does not use the real clock for
    # that count. A loaded computer adds time to each attempt, and a count that
    # depends on that time failed main three times (FLAKY-1, FLAKY-2, FLAKY-3)
    # while the code did what it should. The counts and the limit of each
    # attempt are in 'the wait between attempts' below, with a stand-in that
    # reports a set time. A test here on the real clock asserts only what load
    # cannot change: an error, a lower bound, or an upper bound far below the
    # store's 20 s wait. The tests here count attempts from what the code
    # decided (its error text, or the calls of Send-VmfStorageHttpRequest), not
    # from the stand-in store: an attempt ended in 250 ms can end before the
    # store sees it.
    #
    # CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: a bound of a limit on the real clock
    # is a control timer of the same limit (tests/unit/_LimitWatch.ps1), never a
    # fixed bound of several times the limit, which lets every limit up to that
    # size through. The control has a slack of 1 s, so a limit here is longer
    # than 1 s, or the bound sums the limits that ran one after another: then
    # a limit twice its size fails.
    It 'in the service, a store that never answers ends the request with an error at its limit, not when the store answers' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # Two attempts of 1.5 s and a wait of 0.25 s on a computer that is not
        # loaded; one attempt when the first ran 1.85 s past its limit. That
        # count is held exactly by 'a store that never answers gets two attempts
        # in the limit on the whole request' below.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 1500; $script:VmfStoreServiceRequestMs = 3800; $script:VmfStoreAttemptFloorMs = 200 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        $script:svc.LatencyMs = 20000
        # Each attempt goes to the store as it was, beside a control timer of
        # the limit the code gave it.
        # FAKE-BLOB-OWN-THREAD-1: the control of each attempt starts as the
        # send starts and the end is read as it throws (Measure-VmfBoundedCall,
        # LIMIT-WATCH-START-1). The time between is the send's own: its
        # request, its thread and its wait, then its give-up.
        $global:SrtRealSend = InModuleScope VmMigrationFactory { Get-Command Send-VmfStorageHttpRequest -CommandType Function }
        $global:SrtAttempts = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $call = @{ Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutMs = $TimeoutMs; BodyTimeoutMs = $BodyTimeoutMs; HeaderWait = $HeaderWait }
            if ($null -ne $Body) { $call.Body = $Body }
            Measure-VmfBoundedCall -LimitMs $TimeoutMs -Record $global:SrtAttempts -Rethrow -Bounded { & $global:SrtRealSend @call }
        }
        # FAKE-BLOB-OWN-THREAD-1: the control of the whole request starts as
        # the request starts, inside InModuleScope, not before its dispatch
        # (TIMING-OVERRUN-CAUSE-1, step 4).
        $whole = $null
        try {
            $whole = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc1.json') } {
                Measure-VmfBoundedCall -LimitMs 3800 -Bounded { $null = Invoke-VmfStorageRequest -Method GET -Uri $u }
            }
            $err = $whole.Error
            $err | Should -Not -BeNullOrEmpty -Because 'a request with no answer must end with an error, not wait'
            $err.Exception.Message | Should -Match 'got no answer in 3\.8 seconds, after [12] attempts?\. Last error: No answer from the run store in [0-9.]+ seconds: the request timed out\.'
            # Each attempt ends at its own limit, not when the store answers after 20 s.
            Assert-VmfEndedAtLimit -Watch @($global:SrtAttempts.Watch) -Ended @($global:SrtAttempts.Ended)
            # The whole request ends by its limit of 3.8 s, after the first
            # attempt waited its whole 1.5 s.
            Assert-VmfEndedAtLimit -Watch $whole.Watch -Ended $whole.Ended -NotBefore 1.5
        }
        finally {
            if ($whole) { $whole.Watch.Dispose() }
            foreach ($a in $global:SrtAttempts) { $a.Watch.Dispose() }
            Remove-Variable -Name SrtRealSend, SrtAttempts -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'in the service, a store that sends its headers at once finishes a slow body past the attempt and request limits' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # STORE-TIMEOUT-TEST-MARGIN-1: the headers get 1.5 s, not 0.3 s - on a
        # busy CI runner the local server once took longer than 0.3 s to answer.
        # STORE-TIMEOUT-TEST-MARGIN-4: 3 s, not 1.5 s - on 2026-12-11 a loaded
        # CI group took longer than 1.5 s, and a second attempt was sent. The
        # body is longer to match, so it still runs past both limits.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 5000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 15000 }
        # Seven bytes, one each 1000 ms after the first: 6 s of body, past both limits.
        $script:svc.TrickleMs = 1000
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $r = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc2.json') } { Invoke-VmfStorageRequest -Method GET -Uri $u }
        $clock.Stop()
        $r.StatusCode | Should -Be 200
        ($r.Content | ConvertFrom-Json).n | Should -Be 2
        $script:svc.Requests | Should -Be 1 -Because 'the limit of 3 s covers only the wait for the headers, never the body'
        $clock.ElapsedMilliseconds | Should -BeGreaterOrEqual 5900
    }

    It 'a body that stops coming ends at the body limit, and the request is sent again as before' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 400 }
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: a body of 6 s (one byte each
        # second), so a handler that drains for 2 s takes 12 s for the five
        # attempts, far from the 2 s they take, and a loaded computer has 4 s.
        $script:svc.TrickleMs = 1000
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        # CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: each body read beside a control
        # timer of its limit. The clock covers the body only, not the five
        # waits for headers. The five reads of 0.4 s are summed, so a body
        # limit of 0.8 s is 2 s late in all.
        $global:SrtRealRead = InModuleScope VmMigrationFactory { Get-Command Read-VmfStorageHttpBytes -CommandType Function }
        $global:SrtBodies = [System.Collections.Generic.List[object]]::new()
        # FAKE-BLOB-OWN-THREAD-1: the control starts as the read starts and
        # the end is read as it throws (Measure-VmfBoundedCall). -Note reads
        # the limit and the hand-off after the read set it. The byte[] the
        # read writes goes on whole.
        Mock -ModuleName VmMigrationFactory Read-VmfStorageHttpBytes {
            Measure-VmfBoundedCall -LimitMs $TimeoutMs -Record $global:SrtBodies -Rethrow `
                -Note { @{ TimeoutMs = $TimeoutMs; HandedOff = ($null -ne $HandOff -and $HandOff.Response -eq $true) } } `
                -Bounded { & $global:SrtRealRead -Response $Response -TimeoutMs $TimeoutMs -HandOff $HandOff }
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc3.json') } {
                try { $null = Invoke-VmfStorageRequest -Method GET -Uri $u; $null } catch { $_ }
            }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match 'stopped sending'
            $global:SrtBodies.Count | Should -Be 5 -Because 'each attempt read its body'
            @($global:SrtBodies | Where-Object { $_.TimeoutMs -ne 400 }).Count | Should -Be 0 -Because 'each body read has the body limit'
            # STORE-BODY-DEADLINE-1: a read given up at its limit hands the
            # answer to its read thread, so the caller does not dispose it. The
            # stand-in passes -HandOff on: without it the caller disposes.
            @($global:SrtBodies | Where-Object { -not $_.HandedOff }).Count | Should -Be 0 -Because 'each body read given up at its limit sets -HandOff.Response for the caller'
            Assert-VmfEndedAtLimit -Watch @($global:SrtBodies.Watch) -Ended @($global:SrtBodies.Ended)
            $script:svc.Requests | Should -Be 5 -Because 'the time a body takes is not counted against the limit on the whole request: the five attempts are as before'
        }
        finally {
            foreach ($b in $global:SrtBodies) { $b.Watch.Dispose() }
            Remove-Variable -Name SrtRealRead, SrtBodies -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'the time bodies take is not counted against the limit on the whole request' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # FAKE-BLOB-OWN-THREAD-1 (review): a near bound. Each body read must
        # end at its 1.5 s limit, 0.9 s before the 2.4 s body is all there;
        # a read 0.9 s late gets the whole body, and the request does not
        # fail with 'stopped sending'. So it runs in the group alone.
        # STORE-TIMEOUT-TEST-MARGIN-3: the back-off is 3.75 s (Get-Random gives
        # 0), so the waits for the five headers have 2.15 s of the 6 s before
        # the fifth attempt has less than 0.1 s. If the bodies counted, the
        # third attempt would end at 5.25 s and leave no time for a fourth.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 6000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 1500 }
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        # Each body takes its whole 1.5 s limit: five attempts would count 7.5 s.
        $script:svc.TrickleMs = 400
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-3: each attempt goes to the store as
        # it was, and its wait for headers, when the headers came, is reported
        # as 100 ms: so the count does not depend on how fast a loaded computer
        # answers. 5 x 100 ms and 3.75 s of back-off is 4.25 s of the 6 s.
        $global:SrtRealSend = InModuleScope VmMigrationFactory { Get-Command Send-VmfStorageHttpRequest -CommandType Function }
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $call = @{ Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutMs = $TimeoutMs; BodyTimeoutMs = $BodyTimeoutMs; HeaderWait = $HeaderWait }
            if ($null -ne $Body) { $call.Body = $Body }
            try { & $global:SrtRealSend @call }
            finally { if ($HeaderWait.ContainsKey('Ms')) { $HeaderWait.Ms = 100.0 } }
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc3.json') } {
                try { $null = Invoke-VmfStorageRequest -Method GET -Uri $u; $null } catch { $_ }
            }
            $err.Exception.Message | Should -Match 'stopped sending'
            $script:svc.Requests | Should -Be 5 -Because 'only the waits for headers and the back-off count against the 6 s'
        }
        finally { Remove-Variable -Name SrtRealSend -Scope Global -ErrorAction SilentlyContinue }
    }
    It 'reads sent together finish a slow body past the attempt limit' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # STORE-TIMEOUT-TEST-MARGIN-4: the headers get 3 s, not 1.5 s, as in the
        # test of one read above - three reads at once wait at least as long on
        # a loaded CI group. The body (6 s) still runs past the attempt limit.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 5000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 15000 }
        $script:svc.TrickleMs = 1000
        $out = InModuleScope VmMigrationFactory -Parameters @{ u = @(1..3 | ForEach-Object { & $script:Uri "doc$_.json" }) } { Invoke-VmfStorageGetMany -Uri $u }
        @($out | ForEach-Object { ($_.Content | ConvertFrom-Json).n }) | Should -Be @(1, 2, 3)
        $script:svc.Requests | Should -Be 3
    }

    It 'a read sent together whose body stops coming is sent again, and the time of its body is not counted' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the body of the read together has
        # 1.5 s, longer than the 1 s slack of its control timer, so a limit
        # twice its size fails. The request sent again gets 0.4 s for each of
        # its five bodies, as before: the test above bounds those.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 1500 }
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: a body of 6 s, so the six reads
        # take about 3.5 s at their limit, and 14 s when a handler drains.
        $script:svc.TrickleMs = 1000
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        # The control starts when the read together has its headers (the
        # body stream is taken just before its limit), and the read ends when
        # the request is sent again.
        $global:SrtBatchWatch = $null
        $global:SrtBatchEnded = $null
        $global:SrtRealRequest = InModuleScope VmMigrationFactory { Get-Command Invoke-VmfStorageRequest -CommandType Function }
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream {
            if ($null -eq $global:SrtBatchWatch) { $global:SrtBatchWatch = [VmfLimitWatch]::new(1500) }
            $Response.Content.ReadAsStream()
        }
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            if ($null -eq $global:SrtBatchEnded) { $global:SrtBatchEnded = $global:SrtBatchWatch.Now }
            InModuleScope VmMigrationFactory { $script:VmfStoreBodyMs = 400 }
            & $global:SrtRealRequest -Method $Method -Uri $Uri -SpentMs $SpentMs
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = @(& $script:Uri 'doc1.json') } {
                try { $null = Invoke-VmfStorageGetMany -Uri $u; $null } catch { $_ }
            }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match 'stopped sending'
            # One read together, then the request sent again with its five attempts, as before.
            $script:svc.Requests | Should -Be 6
            # The read together ends at its 1.5 s body limit too, not when the 6 s body is all there.
            $global:SrtBatchWatch | Should -Not -BeNullOrEmpty -Because 'the read together got its headers and read its body'
            Assert-VmfEndedAtLimit -Watch $global:SrtBatchWatch -Ended $global:SrtBatchEnded
        }
        finally {
            if ($global:SrtBatchWatch) { $global:SrtBatchWatch.Dispose() }
            Remove-Variable -Name SrtBatchWatch, SrtBatchEnded, SrtRealRequest -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'a read sent together whose body its limit ends with a clean end is not taken as the document' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 300 }
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream { [VmfHoldStream]::new() }
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = @(& $script:Uri 'doc1.json') } {
            try { $o = Invoke-VmfStorageGetMany -Uri $u; "returned: $($o[0].Content)" } catch { $_ }
        }
        $err | Should -Not -BeOfType ([string]) -Because "a cut body must never come back as the document ($err)"
        $err.Exception.Message | Should -Match 'stopped sending'
    }
    It 'a read sent together carries only its wait for headers, not its body, to the request sent again' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: the back-off is 3.75 s (Get-Random
        # gives 0), so the waits for the six headers have 1.95 s of the 5.8 s.
        # If the 2 s body of the read together counted, the request sent again
        # would reach 5.75 s before its fifth attempt, with less than 0.1 s left.
        # The body takes 3 s (one byte each 0.5 s), 1 s past its limit.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 5800; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 2000 }
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        $script:svc.TrickleMs = 500
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-3: the time the read together gives
        # the request sent again is read where the code passes it (-SpentMs),
        # and each attempt of the request sent again reports a wait for headers
        # of 100 ms. The count then depends on the read together alone: 5 x 100
        # ms and 3.75 s of back-off leave 1.55 s for it, and its body takes 2 s.
        $global:SrtRealSend = InModuleScope VmMigrationFactory { Get-Command Send-VmfStorageHttpRequest -CommandType Function }
        $global:SrtRealRequest = InModuleScope VmMigrationFactory { Get-Command Invoke-VmfStorageRequest -CommandType Function }
        $global:SrtSpent = [System.Collections.Generic.List[double]]::new()
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $call = @{ Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutMs = $TimeoutMs; BodyTimeoutMs = $BodyTimeoutMs; HeaderWait = $HeaderWait }
            if ($null -ne $Body) { $call.Body = $Body }
            try { & $global:SrtRealSend @call }
            finally { if ($HeaderWait.ContainsKey('Ms')) { $HeaderWait.Ms = 100.0 } }
        }
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            $global:SrtSpent.Add($SpentMs)
            & $global:SrtRealRequest -Method $Method -Uri $Uri -SpentMs $SpentMs
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = @(& $script:Uri 'doc1.json') } {
                try { $null = Invoke-VmfStorageGetMany -Uri $u; $null } catch { $_ }
            }
            $err.Exception.Message | Should -Match 'stopped sending'
            $global:SrtSpent.Count | Should -Be 1
            $global:SrtSpent[0] | Should -BeGreaterThan 0 -Because 'the read together waited for its headers'
            $global:SrtSpent[0] | Should -BeLessThan 2000 -Because 'the read together gives only its wait for headers, not its body, which took its whole 2 s limit'
            $script:svc.Requests | Should -Be 6 -Because 'the 2 s body of the read together is not spent time: the request sent again still has its five attempts'
        }
        finally { Remove-Variable -Name SrtRealSend, SrtRealRequest, SrtSpent -Scope Global -ErrorAction SilentlyContinue }
    }
    It 'a slow answer that comes inside the attempt limit is given back as it was' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 6000 }
        $script:svc.LatencyMs = 400
        $r = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc2.json') } { Invoke-VmfStorageRequest -Method GET -Uri $u }
        $r.StatusCode | Should -Be 200
        ($r.Content | ConvertFrom-Json).n | Should -Be 2
        $script:svc.Requests | Should -Be 1
    }

    It 'outside the service, a store that never answers gets the five attempts, each ended at the attempt limit' {
        $env:FUNCTIONS_WORKER_RUNTIME = $null
        InModuleScope VmMigrationFactory { $script:VmfStoreEngineAttemptMs = 250 }
        $script:svc.LatencyMs = 20000
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: the attempts are counted where
        # the code sends them, and each is sent on as it was. The stand-in store
        # does not see an attempt that ended before its request reached it
        # (2026-12-05: 4 of 5 seen, on a loaded computer).
        $global:SrtRealSend = InModuleScope VmMigrationFactory { Get-Command Send-VmfStorageHttpRequest -CommandType Function }
        $global:SrtSent = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $call = @{ Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutMs = $TimeoutMs; BodyTimeoutMs = $BodyTimeoutMs; HeaderWait = $HeaderWait }
            if ($null -ne $Body) { $call.Body = $Body }
            try { & $global:SrtRealSend @call }
            catch { $global:SrtSent.Add([pscustomobject]@{ TimeoutMs = $TimeoutMs; Error = $_.Exception.Message }); throw }
            $global:SrtSent.Add([pscustomobject]@{ TimeoutMs = $TimeoutMs; Error = $null })
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc1.json') } {
                try { $null = Invoke-VmfStorageRequest -Method GET -Uri $u; $null } catch { $_ }
            }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match 'no answer'
            $global:SrtSent.Count | Should -Be 5
            @($global:SrtSent | Where-Object { $_.TimeoutMs -ne 250 }).Count | Should -Be 0 -Because 'each attempt has the whole attempt limit: outside the service no limit on the whole request cuts it'
            @($global:SrtSent | Where-Object { $_.Error -notmatch '^No answer from the run store in [0-9.]+ seconds: the request timed out\.$' }).Count | Should -Be 0 -Because 'each attempt ended at its limit with no answer'
            $script:svc.Requests | Should -BeLessOrEqual 5
        }
        finally { Remove-Variable -Name SrtSent, SrtRealSend -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'reads sent together end at the attempt limit, and a read sent again keeps what the batch already spent' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: the read sent again starts with
        # about 1.5 s spent, and gets one attempt of 1.4 s. Without what they
        # spent, it would have 1.5 s, then 1.15 s left and a second attempt,
        # after its 0.25 s wait (Get-Random gives 0).
        # CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the attempt limit is 1.5 s, longer
        # than the 1 s slack of the control timer, so a limit twice its size
        # fails.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 1500; $script:VmfStoreServiceRequestMs = 2900; $script:VmfStoreAttemptFloorMs = 700 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        $script:svc.LatencyMs = 20000
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-3: the time the batch gives the read
        # sent again is read where the code passes it (-SpentMs). Each attempt
        # of the read sent again is a stand-in that reports it waited its whole
        # limit and got no answer, so its count does not depend on the clock.
        $global:SrtRealRequest = InModuleScope VmMigrationFactory { Get-Command Invoke-VmfStorageRequest -CommandType Function }
        $global:SrtSpent = [System.Collections.Generic.List[double]]::new()
        $global:SrtTimeouts = [System.Collections.Generic.List[int]]::new()
        $global:SrtNoAnswerText = InModuleScope VmMigrationFactory { Get-Command Get-VmfStoreNoAnswerText -CommandType Function }
        # CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the reads together end when the
        # first read is sent again, beside a control timer of their limit.
        # FAKE-BLOB-OWN-THREAD-1: the control starts when the batch reads its
        # limits (Get-VmfStoreRequestLimit, just before it sends the reads),
        # not before InModuleScope, the token and the set-up of the batch
        # (TIMING-OVERRUN-CAUSE-1, step 4). The end is read in the mock of the
        # first read sent again, so Measure-VmfBoundedCall does not fit here.
        $global:SrtBatchWatch = $null
        $global:SrtBatchEnded = $null
        $global:SrtRealLimit = InModuleScope VmMigrationFactory { Get-Command Get-VmfStoreRequestLimit -CommandType Function }
        # The order, not a time: the batch takes its token before it reads its
        # limits, so a control made before the token (before InModuleScope, or
        # as its first line) starts before this stamp.
        $global:SrtTokenAt = $null
        Mock -ModuleName VmMigrationFactory Get-AzAccessToken {
            if ($null -eq $global:SrtTokenAt) { $global:SrtTokenAt = [System.Diagnostics.Stopwatch]::GetTimestamp() }
            [pscustomobject]@{ Token = 'timeout-token' }
        }
        Mock -ModuleName VmMigrationFactory Get-VmfStoreRequestLimit {
            if ($null -eq $global:SrtBatchWatch) { $global:SrtBatchWatch = [VmfLimitWatch]::new(1500) }
            # Every caller asks with no argument (a mock's $PSBoundParameters is empty).
            & $global:SrtRealLimit
        }
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            if ($null -eq $global:SrtBatchEnded) { $global:SrtBatchEnded = $global:SrtBatchWatch.Now }
            $global:SrtSpent.Add($SpentMs)
            & $global:SrtRealRequest -Method $Method -Uri $Uri -SpentMs $SpentMs
        }
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $global:SrtTimeouts.Add($TimeoutMs)
            $HeaderWait.Ms = [double]$TimeoutMs
            throw [System.TimeoutException]::new((& $global:SrtNoAnswerText -TimeoutMs $TimeoutMs))
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = @(1..3 | ForEach-Object { & $script:Uri "doc$_.json" }) } {
                try { $null = Invoke-VmfStorageGetMany -Uri $u; $null } catch { $_ }
            }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match 'got no answer in 2\.9 seconds'
            $global:SrtBatchWatch | Should -Not -BeNullOrEmpty -Because 'the batch read its limits before it sent the reads'
            $global:SrtTokenAt | Should -Not -BeNullOrEmpty -Because 'the batch took its token through the stamped stand-in'
            $global:SrtBatchWatch.Started | Should -BeGreaterThan $global:SrtTokenAt -Because 'the control starts after the batch took its token, where the batch reads its limits'
            # The reads end at their 1.5 s limit, not when the store answers after 20 s.
            Assert-VmfEndedAtLimit -Watch $global:SrtBatchWatch -Ended $global:SrtBatchEnded
            # 3 reads together (1.5 s each, at once), then the first read sent
            # again. The error ends the batch there.
            $global:SrtSpent.Count | Should -Be 1
            # 1500 ms or more: a read is given up when its deadline (its send
            # time and the 1.5 s attempt limit, STORE-BODY-DEADLINE-1) has
            # passed, and its spent time is read after that, from the same send
            # time. Then 2900 - spent is under 1.5 s, the read sent again gets
            # one attempt of what is left, and then nothing is left.
            $global:SrtSpent[0] | Should -BeGreaterOrEqual 1500 -Because 'a read sent again starts with the time its first attempt took: the read together waited about its whole 1.5 s limit'
            # Without what the batch spent, a second attempt would start: 1.5 s,
            # a wait of 0.25 s, and 1.15 s left. More time spent on a loaded
            # computer only leaves less.
            $global:SrtTimeouts.Count | Should -BeLessOrEqual 1 -Because 'the read sent again has what is left after the time the batch spent'
            $script:svc.Requests | Should -BeLessOrEqual 3
        }
        finally {
            if ($global:SrtBatchWatch) { $global:SrtBatchWatch.Dispose() }
            Remove-Variable -Name SrtRealRequest, SrtRealLimit, SrtTokenAt, SrtSpent, SrtTimeouts, SrtNoAnswerText, SrtBatchWatch, SrtBatchEnded -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'reads sent together that are answered in time are given back as before' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 6000 }
        $script:svc.LatencyMs = 300
        $out = InModuleScope VmMigrationFactory -Parameters @{ u = @(1..3 | ForEach-Object { & $script:Uri "doc$_.json" }) } { Invoke-VmfStorageGetMany -Uri $u }
        @($out | ForEach-Object { ($_.Content | ConvertFrom-Json).n }) | Should -Be @(1, 2, 3)
        $script:svc.Requests | Should -Be 3
    }
}

Describe 'STORE-REQUEST-TIMEOUT-1: a body that is not whole' {
    It 'a body shorter than the length the store gave is named; a whole body and a HEAD answer are not' {
        InModuleScope VmMigrationFactory {
            $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $resp.RequestMessage = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'http://localhost/c/x.json')
            $resp.Content = [System.Net.Http.ByteArrayContent]::new([byte[]]::new(10))
            Get-VmfStorageBodyShortText -Response $resp -Length 10 | Should -BeNullOrEmpty
            Get-VmfStorageBodyShortText -Response $resp -Length 5 | Should -Be 'The run store answer ended after 5 of 10 bytes.'
            $resp.RequestMessage = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Head, 'http://localhost/c/x.json')
            Get-VmfStorageBodyShortText -Response $resp -Length 0 | Should -BeNullOrEmpty
            $resp.Dispose()
        }
    }

    It 'a body read shorter than its length is an error, not the document' {
        InModuleScope VmMigrationFactory {
            $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $resp.RequestMessage = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'http://localhost/c/x.json')
            $resp.Content = [System.Net.Http.ByteArrayContent]::new([byte[]]::new(5))
            $resp.Content.Headers.ContentLength = 10
            { Read-VmfStorageHttpBytes -Response $resp -TimeoutMs 5000 } | Should -Throw '*ended after 5 of 10 bytes*'
            $resp.Dispose()
        }
    }
    It 'a body read that its limit ends with a clean end is the body limit error, not a short body' {
        InModuleScope VmMigrationFactory {
            Mock Get-VmfStorageBodyStream { [VmfHoldStream]::new() }
            $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $resp.RequestMessage = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'http://localhost/c/x.json')
            $resp.Content = [System.Net.Http.StreamContent]::new([VmfHoldStream]::new())
            $resp.Content.Headers.ContentLength | Should -BeNullOrEmpty -Because 'no length, as a chunked answer has none'
            { Read-VmfStorageHttpBytes -Response $resp -TimeoutMs 300 } | Should -Throw '*stopped sending*'
            $resp.Dispose()
        }
    }
    It 'the store client drains nothing, so a body read ends at its limit' {
        $handler = InModuleScope VmMigrationFactory { Get-VmfStorageHttpHandler }
        $handler.MaxResponseDrainSize | Should -Be 0
        $handler.ResponseDrainTimeout | Should -Be ([timespan]::Zero)
    }
}

Describe 'STORE-REQUEST-TIMEOUT-1: the wait between attempts' {
    BeforeEach {
        Mock -ModuleName VmMigrationFactory Get-AzAccessToken { [pscustomobject]@{ Token = 'timeout-token' } }
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        # An attempt that waits its whole limit and gets no answer.
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-3: the stand-in reports that time
        # (-HeaderWait, the time the code counts for an attempt) and does not
        # wait on the real clock. So each count and each limit below is exact:
        # a loaded computer cannot add time to an attempt. The code counts a
        # timed-out attempt from its own clock; 'a timed-out attempt counts the
        # time it waited' holds that branch on the real clock.
        $global:SrtTimeouts = [System.Collections.Generic.List[int]]::new()
        # The product's own words for an attempt that reached its limit.
        $global:SrtNoAnswerText = InModuleScope VmMigrationFactory { Get-Command Get-VmfStoreNoAnswerText -CommandType Function }
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $global:SrtTimeouts.Add($TimeoutMs)
            $HeaderWait.Ms = [double]$TimeoutMs
            throw [System.TimeoutException]::new((& $global:SrtNoAnswerText -TimeoutMs $TimeoutMs))
        }
    }
    AfterEach {
        $env:FUNCTIONS_WORKER_RUNTIME = $script:envAtLoad
        Restore-StoreTimeoutLimits -Values $script:atLoad
        Remove-Variable -Name SrtTimeouts, SrtNoAnswerText -Scope Global -ErrorAction SilentlyContinue
    }

    It 'in the service, a store that never answers gets two attempts in the limit on the whole request' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # 1.5 s, a wait of 0.25 s, 1.5 s: 3.25 s of the 3.8 s. A third attempt
        # needs 0.2 s after a wait of 0.5 s, and only 0.05 s is left.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 1500; $script:VmfStoreServiceRequestMs = 3800; $script:VmfStoreAttemptFloorMs = 200 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' } } |
            Should -Throw '*got no answer in 3.8 seconds, after 2 attempts. Last error: No answer from the run store in 1.5 seconds: the request timed out.'
        @($global:SrtTimeouts) | Should -Be @(1500, 1500)
        Should -Invoke -ModuleName VmMigrationFactory Start-Sleep -ParameterFilter { $Milliseconds -eq 250 } -Times 1 -Exactly -Scope It
        Should -Invoke -ModuleName VmMigrationFactory Start-Sleep -Times 1 -Exactly -Scope It -Because 'no wait for a third attempt the limit leaves no time for'
    }

    It 'the last attempt waits only what is left of the whole request' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # 2 s, then a wait of 0.25 s: 1.25 s is left for the second attempt.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 3500; $script:VmfStoreAttemptFloorMs = 300 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        $err = InModuleScope VmMigrationFactory {
            try { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json'; $null } catch { $_ }
        }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -Match 'got no answer in 3\.5 seconds, after 2 attempts\.'
        @($global:SrtTimeouts) | Should -Be @(2000, 1250) -Because 'the second attempt has what is left of the 3.5 s, not a whole 2 s attempt'
        # The last error names the limit the code gave the last attempt.
        $err.Exception.Message | Should -Match 'Last error: No answer from the run store in 1\.2 seconds: the request timed out\.$'
    }

    It 'a timed-out attempt counts the time it waited' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # An attempt that waits 1 s on the real clock and reports no wait for
        # headers (the headers never came). 3 s attempts, a 3.5 s request, a
        # wait of 0.25 s: after the first attempt at most 2.25 s is left. Time
        # a loaded computer adds only leaves less, so the bound holds on any
        # computer. If the wait were not counted, a second attempt of 3 s would
        # start.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 3500; $script:VmfStoreAttemptFloorMs = 100 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $global:SrtTimeouts.Add($TimeoutMs)
            [System.Threading.Thread]::Sleep(1000)
            throw [System.TimeoutException]::new('No answer from the run store: the request timed out.')
        }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' } } | Should -Throw '*got no answer in 3.5 seconds*'
        $global:SrtTimeouts[0] | Should -Be 3000
        @($global:SrtTimeouts | Select-Object -Skip 1 | Where-Object { $_ -gt 2250 }).Count | Should -Be 0 -Because 'the second attempt has what is left after the 1 s the first waited and the 0.25 s wait'
    }

    It 'no wait and no attempt when the limit on the whole request leaves no time for another attempt' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 500; $script:VmfStoreServiceRequestMs = 1100; $script:VmfStoreAttemptFloorMs = 400 }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' } } |
            Should -Throw '*no answer in 1.1 seconds, after 1 attempt.*'
        Should -Invoke -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest -Times 1 -Exactly
        Should -Invoke -ModuleName VmMigrationFactory Start-Sleep -Times 0 -Exactly -Because 'the wait (250 to 500 ms) would leave less than the 400 ms an attempt needs'
    }

    It 'a request whose earlier attempt spent the whole limit sends nothing and says it got no answer' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 500; $script:VmfStoreServiceRequestMs = 1000; $script:VmfStoreAttemptFloorMs = 200 }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' -SpentMs 950 } } |
            Should -Throw '*no answer in 1 seconds, after 0 attempts*'
        Should -Invoke -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest -Times 0 -Exactly -Scope It
    }

    It 'the first attempt of a request sent again waits only what its earlier attempt left' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 3000; $script:VmfStoreAttemptFloorMs = 200 }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' -SpentMs 2600 } } | Should -Throw '*no answer*'
        Should -Invoke -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest -Times 1 -Exactly -Scope It
        Should -Invoke -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest -ParameterFilter { $TimeoutMs -le 400 } -Times 1 -Exactly -Scope It
    }

    It 'the waits between attempts count against the limit on the whole request' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # STORE-TIMEOUT-TEST-MARGIN-2: 1 s, a wait of 0.25 s, 1 s, a wait of
        # 0.5 s: 0.95 s of the 3.7 s is left for the third attempt, less than
        # its 1 s limit. STORE-REQUEST-TIMEOUT-TEST-FLAKY-3: the stand-in of
        # this Describe reports each attempt's time, so the three limits are exact.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 1000; $script:VmfStoreServiceRequestMs = 3700; $script:VmfStoreAttemptFloorMs = 100 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' } } | Should -Throw '*no answer in 3.7 seconds, after 3 attempts.*'
        @($global:SrtTimeouts) | Should -Be @(1000, 1000, 950) -Because 'the waits of 0.25 s and 0.5 s are part of the 3.7 s'
    }
    It 'each attempt is sent with the time it may wait' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 300; $script:VmfStoreServiceRequestMs = 900; $script:VmfStoreAttemptFloorMs = 100 }
        { InModuleScope VmMigrationFactory { $null = Invoke-VmfStorageRequest -Method GET -Uri 'https://acct.blob.core.windows.net/c/x.json' } } | Should -Throw '*no answer*'
        Should -Invoke -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest -ParameterFilter { $TimeoutMs -eq 300 } -Times 1 -Scope It
        Should -Invoke -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest -ParameterFilter { $TimeoutMs -le 0 -or $TimeoutMs -gt 300 } -Times 0 -Exactly -Scope It
    }
}

Describe 'STORE-REQUEST-TIMEOUT-1: a write whose answer was lost' {
    BeforeEach {
        Mock -ModuleName VmMigrationFactory Get-AzAccessToken { [pscustomobject]@{ Token = 'timeout-token' } }
        $global:LostStored = '{"a":1}'
        $global:LostTag = '"0x1"'
        $global:LostPuts = 0
        # The store as Azure keeps it: the first PUT is written, and its answer
        # never reaches the service (a timeout on the client).
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $h = @{}; foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
            if ($Method -eq 'GET') {
                return [pscustomobject]@{ StatusCode = 200; Content = [System.Text.Encoding]::UTF8.GetBytes($global:LostStored); Headers = @{ ETag = @($global:LostTag) } }
            }
            $global:LostPuts++
            if ($h['If-Match'] -and $h['If-Match'] -ne $global:LostTag) { return [pscustomobject]@{ StatusCode = 412; Content = [byte[]]@(); Headers = @{} } }
            $global:LostStored = [System.Text.Encoding]::UTF8.GetString($Body)
            $global:LostTag = '"0x2"'
            if ($global:LostPuts -eq 1) { throw [System.TimeoutException]::new('No answer from the run store in 20 seconds: the request timed out.') }
            [pscustomobject]@{ StatusCode = 201; Content = [byte[]]@(); Headers = @{} }
        }
    }
    AfterEach { Remove-Variable -Name LostStored, LostTag, LostPuts -Scope Global -ErrorAction SilentlyContinue }

    It 'a version-checked write that landed, sent again after its timeout, is a success - not somebody else''s change' {
        $v1 = InModuleScope VmMigrationFactory { Get-VmfDocumentVersion -Text '{"a":1}' }
        { InModuleScope VmMigrationFactory -Parameters @{ v = $v1 } {
                Write-VmfTextDocumentIfVersion -Path 'azblob://acct/cont/run-1/plan.json' -Content '{"a":2}' -ExpectedVersion $v
            } } | Should -Not -Throw
        $global:LostPuts | Should -Be 2 -Because 'the first PUT timed out on the client and was sent again, and the store answered 412'
        $global:LostStored | Should -Be '{"a":2}'
    }

    It 'a version-checked write that meets another text after its timeout is still a 409' {
        $v1 = InModuleScope VmMigrationFactory { Get-VmfDocumentVersion -Text '{"a":1}' }
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            if ($Method -eq 'GET') {
                return [pscustomobject]@{ StatusCode = 200; Content = [System.Text.Encoding]::UTF8.GetBytes($global:LostStored); Headers = @{ ETag = @($global:LostTag) } }
            }
            $global:LostPuts++
            if ($global:LostPuts -eq 1) {
                # Somebody else wrote while this PUT waited, and this PUT was refused.
                $global:LostStored = '{"a":9}'; $global:LostTag = '"0x9"'
                throw [System.TimeoutException]::new('No answer from the run store in 20 seconds: the request timed out.')
            }
            [pscustomobject]@{ StatusCode = 412; Content = [byte[]]@(); Headers = @{} }
        }
        { InModuleScope VmMigrationFactory -Parameters @{ v = $v1 } {
                Write-VmfTextDocumentIfVersion -Path 'azblob://acct/cont/run-1/plan.json' -Content '{"a":2}' -ExpectedVersion $v
            } } | Should -Throw '409: Somebody changed the plan*'
        $global:LostStored | Should -Be '{"a":9}'
    }
}

Describe 'STORE-BODY-DEADLINE-1: a run store request ends at its limit, whatever its connection does' {
    # STORE-BODY-DEADLINE-1: a limit ended a store request only when the
    # dispose its timer ran ended the blocked read, and the caller waited for
    # that dispose. Seen in CI: a 0.4 s body limit that ended after 8.28 s;
    # measured on this computer: a 0.3 s body limit after 3.08 s, and a 0.3 s
    # header limit after 5 s, with a stream or a connection whose read does
    # not stop when it is disposed. Now the caller's own wait is the limit: no
    # timer, and no thread-pool thread. Each test bounds the end at the limit
    # and 1 s, on a plain Stopwatch: these tests do not use the control timer
    # of _LimitWatch.ps1 yet (STORE-DEADLINE-TESTS-LIMITWATCH-1), and a control
    # that waits in the thread pool cannot bound a pool-held case. Each seam
    # holds its read, or its dispose, 4 s or more, and the tests marked "pool
    # held" hold every
    # thread-pool thread 3 s (VmfPoolStarver), so a limit that waits for a
    # timer callback, a dispose or the pool ends after the bound.
    BeforeAll {
        . (Join-Path $PSScriptRoot '_ThreadPoolStarved.ps1')
        if (-not ('VmfDeafStream' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Net.Http;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
// A body stream whose read does not stop when the stream is disposed: it
// gives a clean end after HoldMs, as a read on a socket that its dispose
// did not close.
public class VmfDeafStream : Stream
{
    public int HoldMs = 5000;
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) { Thread.Sleep(HoldMs); return 0; }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
}
// A body stream whose first dispose ends the read at once, then itself
// takes HoldMs; a second dispose returns at once, as the dispose of the
// answer stream of SocketsHttpHandler does (HttpContentReadStream).
public class VmfSlowDisposeStream : Stream
{
    public int HoldMs = 4000;
    int disposed;
    public bool Disposed { get { return Volatile.Read(ref disposed) != 0; } }
    readonly ManualResetEventSlim gate = new ManualResetEventSlim(false);
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    // Bounded, so a run whose limit is broken ends too (a mutation check).
    public override int Read(byte[] buffer, int offset, int count) { gate.Wait(HoldMs + 6000); return 0; }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    protected override void Dispose(bool disposing)
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        gate.Set();
        Thread.Sleep(HoldMs);
        base.Dispose(disposing);
    }
}
// A body stream whose read fails at once, before any limit.
public class VmfResetStream : Stream
{
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) { throw new IOException("The connection was reset."); }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
}
// A connection whose reads do not stop when it is disposed: the store's
// headers never come, and the dispose of the connection does not end the
// wait (the review's seam, one layer along from VmfDeafStream).
public class VmfDeafConnection : Stream
{
    readonly Stream inner;
    public static int HoldMs = 5000;
    public VmfDeafConnection(Stream s) { inner = s; }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return true; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { inner.Flush(); }
    public override int Read(byte[] b, int o, int c) { Thread.Sleep(HoldMs); return 0; }
    public override int Read(Span<byte> b) { Thread.Sleep(HoldMs); return 0; }
    public override long Seek(long o, SeekOrigin so) { throw new NotSupportedException(); }
    public override void SetLength(long v) { throw new NotSupportedException(); }
    public override void Write(byte[] b, int o, int c) { inner.Write(b, o, c); }
    public override void Write(ReadOnlySpan<byte> b) { inner.Write(b); }
    protected override void Dispose(bool d) { }
}
public static class VmfDeafClient
{
    public static HttpClient Make()
    {
        var h = new SocketsHttpHandler();
        h.MaxResponseDrainSize = 0;
        h.ResponseDrainTimeout = TimeSpan.Zero;
        h.ConnectCallback = (ctx, ct) =>
        {
            var s = new Socket(SocketType.Stream, ProtocolType.Tcp);
            s.NoDelay = true;
            s.Connect(ctx.DnsEndPoint);
            return new ValueTask<Stream>(new VmfDeafConnection(new NetworkStream(s, true)));
        };
        return new HttpClient(h);
    }
}
"@
        }
        if (-not ('VmfGatedStream' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Threading;
// STORE-TIMEOUT-TAIL-1: a body stream whose first read waits until the test
// calls Open (at most LimitMs, so a broken run ends too), then reads the
// body it wraps, or gives a clean end when it wraps none. Its dispose does
// not end the wait, as a read on a socket that its dispose did not close.
// A signal the test gives, not a time: a slow runner cannot end the read
// early or late (it replaced a stream that waited a fixed time).
public class VmfGatedStream : Stream
{
    readonly Stream inner;
    readonly ManualResetEventSlim gate = new ManualResetEventSlim(false);
    int waited;
    public int LimitMs = 30000;
    public VmfGatedStream(Stream s) { inner = s; }
    public void Open() { gate.Set(); }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count)
    {
        if (Interlocked.Exchange(ref waited, 1) == 0) { gate.Wait(LimitMs); }
        return inner == null ? 0 : inner.Read(buffer, offset, count);
    }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    protected override void Dispose(bool disposing) { if (disposing && inner != null) { inner.Dispose(); } base.Dispose(disposing); }
}
// Runs a cancel action DelayMs later on a thread of its own: a cancel thread
// that starts late, so a source that the caller disposed first is seen.
public static class VmfLateCancel
{
    public static void Start(Action<object> action, object state, int delayMs)
    {
        var t = new Thread(() => { Thread.Sleep(delayMs); action(state); });
        t.IsBackground = true;
        t.Start();
    }
}
"@
        }
        # A service that takes each connection and never answers.
        function Global:New-SbdSilent {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $listener
        }
        # The time on -Clock when the client closed the next connection the
        # listener took, or -1 when it did not close before -UntilMs on -Clock.
        function Global:Measure-SbdClose {
            param($Listener, $Clock, [int]$UntilMs)
            while (-not $Listener.Pending()) {
                if ($Clock.ElapsedMilliseconds -ge $UntilMs) { return -1 }
                [System.Threading.Thread]::Sleep(10)
            }
            $sock = $Listener.AcceptSocket()
            try {
                $buf = [byte[]]::new(4096)
                while ($true) {
                    $left = $UntilMs - $Clock.ElapsedMilliseconds
                    if ($left -le 0) { return -1 }
                    $sock.ReceiveTimeout = [int]$left
                    try { if ($sock.Receive($buf) -le 0) { return $Clock.ElapsedMilliseconds } }
                    catch {
                        if ($_.Exception.GetBaseException().SocketErrorCode -eq [System.Net.Sockets.SocketError]::TimedOut) { return -1 }
                        return $Clock.ElapsedMilliseconds
                    }
                }
            }
            finally { $sock.Dispose() }
        }
        # Whether an answer was disposed (no public property says so: the
        # field of dotnet/runtime HttpResponseMessage.cs).
        function Global:Test-SbdDisposed {
            param($Response)
            [System.Net.Http.HttpResponseMessage].GetField('_disposed', [System.Reflection.BindingFlags]'NonPublic,Instance').GetValue($Response)
        }
        # Waits at most -WithinMs for -Condition; gives back whether it came.
        function Global:Wait-SbdTrue {
            param([scriptblock]$Condition, [int]$WithinMs)
            $deadline = [datetime]::UtcNow.AddMilliseconds($WithinMs)
            while (-not (& $Condition)) {
                if ([datetime]::UtcNow -ge $deadline) { return $false }
                [System.Threading.Thread]::Sleep(20)
            }
            $true
        }
        # An answer with no Content-Length, as a chunked answer has none.
        function Global:New-SbdAnswer {
            $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $resp.RequestMessage = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'http://localhost/c/x.json')
            $resp.Content = [System.Net.Http.StreamContent]::new([System.IO.MemoryStream]::new())
            $resp.Content.Headers.ContentLength = $null
            $resp
        }
        # Every store request of the module goes through a client whose
        # connection never gives the headers, to a service that takes the
        # connection and never answers. Gives back what to put back.
        # STORE-TIMEOUT-TAIL-1 (#108, #112): the send delegate of the new
        # client is built here, before any test starts its clock. The
        # product builds it on the first send of a client, before that
        # send's limit starts; here that first send is in a test, and its
        # compile ran inside the time the test bounds.
        function Global:Use-SbdDeafClient {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $old = InModuleScope VmMigrationFactory -Parameters @{ c = [VmfDeafClient]::Make() } {
                $h = Get-VmfStorageHttpHolder
                $was = $h.Client
                $h.Client = $c
                $h.SendHeaders = $null
                $null = Get-VmfStorageHttpSendFunc
                $was
            }
            @{ Listener = $listener; Client = $old; Base = "http://127.0.0.1:$($listener.LocalEndpoint.Port)/c/" }
        }
        function Global:Restore-SbdClient {
            param($Used)
            InModuleScope VmMigrationFactory -Parameters @{ c = $Used.Client } {
                $h = Get-VmfStorageHttpHolder
                $h.Client = $c
                $h.SendHeaders = $null
            }
            $Used.Listener.Stop()
        }
    }
    AfterAll {
        [VmfPoolStarver]::Release()
        Remove-Item 'function:\New-SbdAnswer', 'function:\Use-SbdDeafClient', 'function:\Restore-SbdClient', 'function:\New-SbdSilent', 'function:\Measure-SbdClose', 'function:\Test-SbdDisposed', 'function:\Wait-SbdTrue' -ErrorAction SilentlyContinue
    }

    BeforeEach {
        Mock -ModuleName VmMigrationFactory Get-AzAccessToken { [pscustomobject]@{ Token = 'timeout-token' } }
        $script:svc.ResetCounts()
        $script:svc.LatencyMs = 0
        $script:svc.TrickleMs = 0
    }
    AfterEach {
        [VmfPoolStarver]::Release()
        $env:FUNCTIONS_WORKER_RUNTIME = $script:envAtLoad
        Restore-StoreTimeoutLimits -Values $script:atLoad
    }

    It 'a body read whose stream does not stop when it is disposed ends at the body limit (<Kind>, pool held: <Pool>)' -Tag 'TimeBound' -ForEach @(
        @{ Kind = 'VmfDeafStream'; Pool = $false }
        @{ Kind = 'VmfSlowDisposeStream'; Pool = $false }
        @{ Kind = 'VmfDeafStream'; Pool = $true }
    ) {
        $resp = New-SbdAnswer
        # STORE-TIMEOUT-TAIL-1 (#108): the mock is made, and InModuleScope
        # entered, before the clock starts; the clock times only the read.
        $global:SbdKind = $Kind
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream { New-Object -TypeName $global:SbdKind }
        try {
            if ($Pool) { [VmfPoolStarver]::Starve(3000) | Should -BeTrue }
            $r = InModuleScope VmMigrationFactory -Parameters @{ r = $resp } {
                $clock = [System.Diagnostics.Stopwatch]::StartNew()
                $e = try { $null = Read-VmfStorageHttpBytes -Response $r -TimeoutMs 300; $null } catch { $_ }
                @{ Err = $e; Ms = $clock.ElapsedMilliseconds }
            }
            # STORE-DEADLINE-TESTS-LIMITWATCH-1, step 4: a holder that holds
            # nothing proves nothing about the pool.
            if ($Pool) { [VmfPoolStarver]::IsStarved(50) | Should -BeTrue -Because 'the read ended while the pool was still held' }
            [VmfPoolStarver]::Release()
            $r.Err | Should -Not -BeNullOrEmpty -Because 'a body that never comes is an error'
            $r.Err.Exception | Should -BeOfType ([System.TimeoutException])
            $r.Err.Exception.Message | Should -Be 'The run store stopped sending its answer: the body did not arrive in 0.3 seconds.'
            $r.Ms | Should -BeLessThan 1300 -Because "the read ends at its 0.3 s limit; the $Kind holds the read or its dispose for 4 s or more, and a held pool 3 s"
        }
        finally {
            [VmfPoolStarver]::Release()
            $resp.Dispose()
            Remove-Variable -Name SbdKind -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'a send whose connection does not stop when it is disposed ends at the header limit (pool held: <Pool>)' -Tag 'TimeBound' -ForEach @(
        @{ Pool = $false }
        @{ Pool = $true }
    ) {
        $used = Use-SbdDeafClient
        try {
            # STORE-TIMEOUT-TAIL-1 (#108): the send delegate of the deaf
            # client is built before the clock (Use-SbdDeafClient), and the
            # clock times only the send.
            InModuleScope VmMigrationFactory { (Get-VmfStorageHttpHolder).SendHeaders } | Should -Not -BeNullOrEmpty -Because 'the send delegate is built before the clock starts'
            if ($Pool) { [VmfPoolStarver]::Starve(3000) | Should -BeTrue }
            $r = InModuleScope VmMigrationFactory -Parameters @{ u = "$($used.Base)doc1.json" } {
                $clock = [System.Diagnostics.Stopwatch]::StartNew()
                $e = try { $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs 300 -BodyTimeoutMs 300; $null } catch { $_ }
                @{ Err = $e; Ms = $clock.ElapsedMilliseconds }
            }
            if ($Pool) { [VmfPoolStarver]::IsStarved(50) | Should -BeTrue -Because 'the send ended while the pool was still held' }
            [VmfPoolStarver]::Release()
            $r.Err | Should -Not -BeNullOrEmpty -Because 'a store that never answers is an error'
            $r.Err.Exception | Should -BeOfType ([System.TimeoutException])
            $r.Err.Exception.Message | Should -Be 'No answer from the run store in 0.3 seconds: the request timed out.'
            $r.Ms | Should -BeLessThan 1300 -Because 'the wait for headers ends at its 0.3 s limit; the connection holds its read 5 s, and a held pool 3 s'
        }
        finally { [VmfPoolStarver]::Release(); Restore-SbdClient -Used $used }
    }

    It 'a read given up has its stream disposed, on a thread that is not the caller' {
        $global:SbdStream = [VmfSlowDisposeStream]::new()
        $resp = New-SbdAnswer
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ r = $resp } {
                Mock Get-VmfStorageBodyStream { $global:SbdStream }
                try { $null = Read-VmfStorageHttpBytes -Response $r -TimeoutMs 300; $null } catch { $_ }
            }
            $err.Exception.Message | Should -BeLike '*stopped sending*'
            $deadline = [datetime]::UtcNow.AddSeconds(3)
            while (-not $global:SbdStream.Disposed -and [datetime]::UtcNow -lt $deadline) { [System.Threading.Thread]::Sleep(20) }
            $global:SbdStream.Disposed | Should -BeTrue -Because 'a read given up is asked to end: its stream is disposed'
        }
        finally { $resp.Dispose(); Remove-Variable -Name SbdStream -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'a send given up closes its connection, and so do reads sent together that are given up' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 300; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100 }
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest { [pscustomobject]@{ StatusCode = 200; Content = '{}' } }
        # A service that takes each connection and never answers. Each
        # connection must close soon after its request is given up: without
        # the cancel it stays open until the client's own 100 s timeout.
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        # STORE-TIMEOUT-TAIL-1 (#110): the wait for the next connection has a
        # limit too (Measure-SbdClose), so a request that made no connection
        # fails the check in 4 s, not never.
        $closedAt = {
            $within = [System.Diagnostics.Stopwatch]::StartNew()
            (Measure-SbdClose -Listener $listener -Clock $within -UntilMs 4000) -ge 0
        }
        try {
            $base = "http://127.0.0.1:$($listener.LocalEndpoint.Port)/c/"
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = "${base}one.json" } {
                try { $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs 300; $null } catch { $_ }
            }
            $err.Exception.Message | Should -Be 'No answer from the run store in 0.3 seconds: the request timed out.'
            & $closedAt | Should -BeTrue -Because 'the send given up is cancelled, which closes its connection'
            $null = InModuleScope VmMigrationFactory -Parameters @{ u = @("${base}a.json", "${base}b.json") } { Invoke-VmfStorageGetMany -Uri $u }
            & $closedAt | Should -BeTrue -Because 'each read given up is cancelled, which closes its connection'
            & $closedAt | Should -BeTrue -Because 'each read given up is cancelled, which closes its connection'
        }
        finally { $listener.Stop() }
    }

    It 'a send that fails at once gives its own error, not the header limit error' {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = "http://127.0.0.1:$port/c/x.json" } {
            try { $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs 5000; $null } catch { $_ }
        }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException]) -Because 'the error HttpClient.Send gave, as before: no port takes the connection'
    }

    It 'a whole body is given back under its limit, and a read that fails before its limit gives its own error' {
        InModuleScope VmMigrationFactory {
            $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $resp.RequestMessage = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, 'http://localhost/c/x.json')
            $resp.Content = [System.Net.Http.ByteArrayContent]::new([System.Text.Encoding]::UTF8.GetBytes('{"n":7}'))
            try { [System.Text.Encoding]::UTF8.GetString((Read-VmfStorageHttpBytes -Response $resp -TimeoutMs 5000)) | Should -Be '{"n":7}' }
            finally { $resp.Dispose() }
            # The read itself fails at once: its own error, not the body limit error.
            Mock Get-VmfStorageBodyStream { [VmfResetStream]::new() }
            $resp = New-SbdAnswer
            $err = try { $null = Read-VmfStorageHttpBytes -Response $resp -TimeoutMs 5000; $null } catch { $_ } finally { $resp.Dispose() }
            $err.Exception | Should -BeOfType ([System.IO.IOException])
            $err.Exception.Message | Should -Be 'The connection was reset.'
        }
    }

    It 'a cancel runs on its own thread: the caller does not wait for a dispose that blocks, and the source is disposed after it' -Tag 'TimeBound' {
        InModuleScope VmMigrationFactory {
            $source = [System.Threading.CancellationTokenSource]::new()
            $slow = [VmfSlowDisposeStream]::new()
            $slow.HoldMs = 1500
            $null = $source.Token.Register((Get-VmfStorageDisposeAction), $slow)
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            Start-VmfStorageCancel -Source $source
            $clock.ElapsedMilliseconds | Should -BeLessThan 500 -Because 'the dispose of 1.5 s runs on the thread of the cancel, not the caller'
            # CancelAfter throws ObjectDisposedException on a disposed source
            # (Token no longer does, on .NET 9 and later).
            $deadline = [datetime]::UtcNow.AddSeconds(8)
            $gone = $false
            while (-not $gone -and [datetime]::UtcNow -lt $deadline) {
                try { $source.CancelAfter(600000); [System.Threading.Thread]::Sleep(20) } catch { if ($_.Exception.GetBaseException() -is [System.ObjectDisposedException]) { $gone = $true } else { throw } }
            }
            $gone | Should -BeTrue -Because 'the source is disposed when its callbacks ended'
            $clock.ElapsedMilliseconds | Should -BeGreaterOrEqual 1400 -Because 'the source is disposed after the dispose that took 1.5 s, not while it runs'
        }
    }

    It 'a read that was given up disposes what it holds when it ends, a late answer too, and its error is observed' {
        InModuleScope VmMigrationFactory {
            # A send given up: its request and the answer that comes later.
            $sent = [System.Threading.Tasks.TaskCompletionSource[System.Net.Http.HttpResponseMessage]]::new()
            $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Put, 'http://localhost/c/x.json')
            $req.Content = [System.Net.Http.StreamContent]::new([System.IO.MemoryStream]::new())
            Step-VmfStorageAbandon -Task $sent.Task -State $req
            $late = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::OK)
            $lateBody = [System.IO.MemoryStream]::new()
            $late.Content = [System.Net.Http.StreamContent]::new($lateBody)
            $null = $late.Content.ReadAsStream()
            { $null = $req.Content.ReadAsStream() } | Should -Not -Throw -Because 'the send has not ended, and it still holds its request'
            $sent.SetResult($late)
            $lateBody.CanRead | Should -BeFalse -Because 'an answer that came after the caller gave up holds a connection, and is disposed'
            { $null = $req.Content.ReadAsStream() } | Should -Throw -Because 'the request is disposed when the send ended'
            # A body read given up that then fails: its error is observed.
            # Task.Exception marks it handled; no public property says so, so
            # it is read by reflection - fields of dotnet/runtime Task.cs and
            # TaskExceptionHolder.cs, pinned to the .NET that PowerShell 7.6
            # runs (.NET 10).
            $read = [System.Threading.Tasks.TaskCompletionSource[byte[]]]::new()
            $answer = [System.IO.MemoryStream]::new()
            Step-VmfStorageAbandon -Task $read.Task -State $answer
            $read.SetException([System.IO.IOException]::new('The connection was reset.'))
            $answer.CanRead | Should -BeFalse -Because 'the answer whose body was read is disposed when the read ended'
            $bf = [System.Reflection.BindingFlags]'NonPublic,Instance'
            $props = [System.Threading.Tasks.Task].GetField('m_contingentProperties', $bf).GetValue($read.Task)
            $holder = $props.GetType().GetField('m_exceptionsHolder', $bf).GetValue($props)
            $holder.GetType().GetField('m_isHandled', $bf).GetValue($holder) | Should -BeTrue -Because 'a read that was given up and then failed must not leave an unobserved exception'
        }
    }

    It 'reads sent together give up only the reads past their deadline' {
        InModuleScope VmMigrationFactory {
            $due = [System.Collections.Generic.Dictionary[int, long]]::new()
            $due[11] = 1000; $due[12] = 2000; $due[13] = 1500
            ((@(Select-VmfStorageLateRead -DueOf $due -Now 1500) | Sort-Object) -join ',') | Should -Be '11,13'
            @(Select-VmfStorageLateRead -DueOf $due -Now 999).Count | Should -Be 0
        }
    }

    It 'a read sent together whose body stream does not stop when it is disposed ends at the body limit and is sent again; the other read goes on (<Kind>)' -Tag 'TimeBound' -ForEach @(
        @{ Kind = 'VmfDeafStream' }
        @{ Kind = 'VmfSlowDisposeStream' }
    ) {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 600 }
        $global:SbdClock = $null
        $global:SbdAgain = [System.Collections.Generic.List[object]]::new()
        # doc1 has the stream that holds; doc2 is read from the store as it is.
        # STORE-TIMEOUT-TAIL-1 (#111): the clock starts when the batch takes
        # the body stream of doc1, where its body limit starts, not before
        # the mocks, InModuleScope and the headers of both reads.
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream -MockWith ([scriptblock]::Create(@"
if (`$Response.RequestMessage.RequestUri.AbsolutePath -like '*doc1.json') { `$global:SbdClock = [System.Diagnostics.Stopwatch]::StartNew(); New-Object -TypeName $Kind } else { `$Response.Content.ReadAsStream() }
"@))
        # The read sent again is where the batch hands over: its time is when
        # the batch gave up the read it sent together.
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            $global:SbdAgain.Add([pscustomobject]@{ Uri = $Uri; AtMs = $global:SbdClock.ElapsedMilliseconds; SpentMs = $SpentMs })
            [pscustomobject]@{ StatusCode = 200; Content = '{"again":1}' }
        }
        try {
            $out = InModuleScope VmMigrationFactory -Parameters @{ u = @((& $script:Uri 'doc1.json'), (& $script:Uri 'doc2.json')) } { Invoke-VmfStorageGetMany -Uri $u }
            $global:SbdAgain.Count | Should -Be 1 -Because 'only the read whose body stopped is sent again'
            $global:SbdAgain[0].Uri | Should -BeLike '*doc1.json'
            $global:SbdAgain[0].SpentMs | Should -BeGreaterThan 0
            $global:SbdAgain[0].SpentMs | Should -BeLessThan 600 -Because 'a read sent again carries its wait for headers only, never its body, which took its whole 0.6 s limit'
            $global:SbdAgain[0].AtMs | Should -BeOfType ([long]) -Because 'the clock started when the batch took the body stream of doc1'
            $global:SbdAgain[0].AtMs | Should -BeLessThan 1600 -Because "the read ends at its 0.6 s body limit; the $Kind holds the read or its dispose for 4 s or more"
            ($out[0].Content | ConvertFrom-Json).again | Should -Be 1
            ($out[1].Content | ConvertFrom-Json).n | Should -Be 2 -Because 'the other read goes on, and its body comes from the store'
            $script:svc.Requests | Should -Be 2
        }
        finally { Remove-Variable -Name SbdClock, SbdAgain -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'reads sent together whose connection does not stop when it is disposed end at the header limit and are sent again (<Ms> ms, pool held: <Pool>)' -Tag 'TimeBound' -ForEach @(
        @{ Ms = 300; Pool = $false; Bound = 1300 }
        # A 1.5 s limit ends past 2.5 s when it is twice its size (3 s): the
        # 0.3 s case cannot tell a limit from four times it.
        @{ Ms = 1500; Pool = $false; Bound = 2500 }
        # With the pool held 4 s, a wait that a pool thread ends (a timer, a
        # Task.Delay) ends after the bound.
        @{ Ms = 1500; Pool = $true; Bound = 2500 }
    ) {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory -Parameters @{ ms = $Ms } { $script:VmfStoreServiceAttemptMs = $ms; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 3000 }
        $used = Use-SbdDeafClient
        $global:SbdAgain = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            $global:SbdAgain.Add([pscustomobject]@{ AtMs = $global:SbdClock.ElapsedMilliseconds; SpentMs = $SpentMs })
            [pscustomobject]@{ StatusCode = 200; Content = '{"n":1}' }
        }
        # STORE-TIMEOUT-TAIL-1 (#112): the clock starts when the batch reads
        # its limits, just before it sends the reads (as the control of
        # FAKE-BLOB-OWN-THREAD-1 does), not before InModuleScope and the
        # token. The send delegate is built before (Use-SbdDeafClient).
        $global:SbdClock = $null
        $global:SbdRealLimit = InModuleScope VmMigrationFactory { Get-Command Get-VmfStoreRequestLimit -CommandType Function }
        Mock -ModuleName VmMigrationFactory Get-VmfStoreRequestLimit {
            if ($null -eq $global:SbdClock) { $global:SbdClock = [System.Diagnostics.Stopwatch]::StartNew() }
            # The batch asks with no argument (a mock's $PSBoundParameters is empty).
            & $global:SbdRealLimit
        }
        try {
            if ($Pool) { [VmfPoolStarver]::Starve(4000) | Should -BeTrue }
            $null = InModuleScope VmMigrationFactory -Parameters @{ u = @("$($used.Base)a.json", "$($used.Base)b.json") } { Invoke-VmfStorageGetMany -Uri $u }
            # The pool is held 4 s: a batch whose wait a pool thread ends (a
            # timer, a Task.Delay) ends only when the hold ended.
            if ($Pool) { [VmfPoolStarver]::IsStarved(50) | Should -BeTrue -Because 'the batch ends while the pool is still held' }
            [VmfPoolStarver]::Release()
            $global:SbdAgain.Count | Should -Be 2 -Because 'both reads got no headers in their limit and were sent again'
            @($global:SbdAgain | Where-Object { $_.SpentMs -lt $Ms }).Count | Should -Be 0 -Because 'a read given up at its header limit waited that whole limit'
            $global:SbdAgain[1].AtMs | Should -BeOfType ([long]) -Because 'the clock started when the batch read its limits'
            $global:SbdAgain[1].AtMs | Should -BeLessThan $Bound -Because "the reads end at their $Ms ms header limit; the connection holds its read 5 s"
        }
        finally {
            [VmfPoolStarver]::Release()
            Restore-SbdClient -Used $used
            Remove-Variable -Name SbdClock, SbdAgain, SbdRealLimit -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'a read sent together that is past its deadline is given up alone: a read with a later deadline goes on and gives its document' -Tag 'TimeBound' {
        # a.json goes to a service that never answers (header limit 2 s);
        # doc2 gets its headers at once, and its body waits until the batch
        # gives up a.json, inside its 5 s body limit. So when a.json is past
        # its deadline, doc2 is still in flight, and must go on.
        # STORE-TIMEOUT-TAIL-1 (#109): the body of doc2 came after a fixed
        # 1.5 s, against a 1 s header limit and a 3 s body limit: a runner
        # that stalls 0.5 s ended doc2 before a.json was given up (then the
        # test proves nothing), and one that stalls 1.5 s gave up doc2. Now
        # its body waits for a signal: the cancel of a.json. What is left on
        # the real clock has 2 s or more on each side: the headers of doc2
        # in the 2 s limit (they come in ms), and its body 3 s inside its
        # limit after that cancel.
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 5000 }
        $silent = New-SbdSilent
        $global:SbdAgain = [System.Collections.Generic.List[object]]::new()
        $global:SbdGate = $null
        $global:SbdCancels = 0
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream { $global:SbdGate = [VmfGatedStream]::new($Response.Content.ReadAsStream()); $global:SbdGate }
        # A pass-through: the cancel of the read given up opens the body of doc2.
        $global:SbdRealCancel = InModuleScope VmMigrationFactory { Get-Command Start-VmfStorageCancel -CommandType Function }
        Mock -ModuleName VmMigrationFactory Start-VmfStorageCancel {
            $global:SbdCancels++
            if ($global:SbdGate) { $global:SbdGate.Open() }
            & $global:SbdRealCancel -Source $Source
        }
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            $global:SbdAgain.Add($Uri)
            [pscustomobject]@{ StatusCode = 200; Content = '{"again":1}' }
        }
        try {
            $u = @("http://127.0.0.1:$($silent.LocalEndpoint.Port)/c/a.json", (& $script:Uri 'doc2.json'))
            $out = InModuleScope VmMigrationFactory -Parameters @{ u = $u } { Invoke-VmfStorageGetMany -Uri $u }
            $global:SbdGate | Should -Not -BeNullOrEmpty -Because 'doc2 got its headers, and its body was in flight when a.json was given up'
            $global:SbdCancels | Should -Be 1 -Because 'one read was given up: a.json'
            @($global:SbdAgain) | Should -Be @($u[0]) -Because 'only the read past its deadline is given up and sent again'
            ($out[1].Content | ConvertFrom-Json).n | Should -Be 2 -Because 'the read with the later deadline was not given up: its body came from the store'
        }
        finally {
            if ($global:SbdGate) { $global:SbdGate.Open() }
            $silent.Stop()
            Remove-Variable -Name SbdAgain, SbdGate, SbdCancels, SbdRealCancel -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'a read given up is asked to end at once, also with every thread-pool thread held' -Tag 'TimeBound' {
        # The cancel runs on a thread of its own. On a thread-pool thread it
        # would wait for the pool, held here 4 s. (A send cannot show it here:
        # with the pool held its connection is not made until the pool is free.)
        # STORE-TIMEOUT-TAIL-1 (#113): the mock is made before the pool is
        # held, and the clock starts when the read takes its stream, where
        # its limit starts, not before InModuleScope and the mock. The pool
        # is held 5 s and the bound is 2.5 s: 2 s or more on each side of a
        # dispose at about 0.3 s, and of one that waits for the pool.
        $global:SbdStream = [VmfSlowDisposeStream]::new()
        $global:SbdStream.HoldMs = 200
        $global:SbdClock = $null
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream { $global:SbdClock = [System.Diagnostics.Stopwatch]::StartNew(); $global:SbdStream }
        $resp = New-SbdAnswer
        try {
            [VmfPoolStarver]::Starve(5000) | Should -BeTrue
            $err = InModuleScope VmMigrationFactory -Parameters @{ r = $resp } {
                try { $null = Read-VmfStorageHttpBytes -Response $r -TimeoutMs 300; $null } catch { $_ }
            }
            $asked = Wait-SbdTrue -Condition { $global:SbdStream.Disposed } -WithinMs 3000
            $askedMs = $global:SbdClock.ElapsedMilliseconds
            [VmfPoolStarver]::IsStarved(50) | Should -BeTrue -Because 'the pool is held until the read was asked to end'
            [VmfPoolStarver]::Release()
            $err.Exception | Should -BeOfType ([System.TimeoutException])
            $asked | Should -BeTrue -Because 'the cancel does not wait for a thread-pool thread'
            $askedMs | Should -BeOfType ([long]) -Because 'the clock started when the read took its stream'
            $askedMs | Should -BeLessThan 2500 -Because 'the stream is disposed soon after the 0.3 s limit; the pool is held 5 s'
        }
        finally { [VmfPoolStarver]::Release(); $resp.Dispose(); Remove-Variable -Name SbdStream, SbdClock -Scope Global -ErrorAction SilentlyContinue }
    }
    It 'a body read given up hands its answer over: the caller does not dispose it, and it is disposed when the read ends' {
        # STORE-TIMEOUT-TAIL-1 (#133): the read ends when the test opens its
        # stream, not after a fixed 1.5 s. Before, a caller 1.2 s late after
        # its 0.3 s limit found the read already ended and its answer
        # disposed, as it must be, and the test failed.
        $global:SbdResp = $null
        $global:SbdGate = $null
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream {
            $global:SbdResp = $Response
            $global:SbdGate = [VmfGatedStream]::new($null)
            $global:SbdGate
        }
        try {
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc1.json') } {
                try { $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -Headers @{ Authorization = 'Bearer timeout-token' } -TimeoutMs 5000 -BodyTimeoutMs 300; $null } catch { $_ }
            }
            $err.Exception.Message | Should -Be 'The run store stopped sending its answer: the body did not arrive in 0.3 seconds.'
            Test-SbdDisposed -Response $global:SbdResp | Should -BeFalse -Because 'the read still holds its answer: a dispose by the caller could be the first one of its stream, and block'
            $global:SbdGate.Open()
            Wait-SbdTrue -Condition { Test-SbdDisposed -Response $global:SbdResp } -WithinMs 4000 | Should -BeTrue -Because 'the answer is disposed when the read ends'
        }
        finally {
            if ($global:SbdGate) { $global:SbdGate.Open() }
            Remove-Variable -Name SbdResp, SbdGate -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'a send given up disposes its request when it ends, and its error is observed' {
        $silent = New-SbdSilent
        try {
            $global:SbdTask = $null
            $req = InModuleScope VmMigrationFactory -Parameters @{ u = "http://127.0.0.1:$($silent.LocalEndpoint.Port)/c/x.json" } {
                # The send task, kept for the test; the wait is the real one.
                Mock Test-VmfStorageTaskEnded {
                    $global:SbdTask = $Task
                    [System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]@($Task), $TimeoutMs) -ge 0
                }
                try { $null = Send-VmfStorageHttpRequest -Method PUT -Uri $u -Body ([byte[]](1, 2, 3)) -TimeoutMs 300 } catch { }
                $global:SbdTask.AsyncState[0]
            }
            Wait-SbdTrue -Condition { $global:SbdTask.IsCompleted } -WithinMs 4000 | Should -BeTrue -Because 'the cancel ends the send'
            Wait-SbdTrue -Condition { try { $null = $req.Content.ReadAsStream(); $false } catch { $true } } -WithinMs 2000 | Should -BeTrue -Because 'the request is disposed when the send ended'
            $bf = [System.Reflection.BindingFlags]'NonPublic,Instance'
            $props = [System.Threading.Tasks.Task].GetField('m_contingentProperties', $bf).GetValue($global:SbdTask)
            $holder = $props.GetType().GetField('m_exceptionsHolder', $bf).GetValue($props)
            $holder.GetType().GetField('m_isHandled', $bf).GetValue($holder) | Should -BeTrue -Because 'a send that was given up and then failed must not leave an unobserved exception'
        }
        finally { $silent.Stop(); Remove-Variable -Name SbdTask -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'the caller never disposes a source that a cancel will still use' -Tag 'TimeBound' {
        # The cancel starts 0.4 s late: a source the caller disposed first
        # cannot cancel, and the connection stays open.
        # STORE-TIMEOUT-TAIL-1 (#114): the mock is made before, and the clock
        # starts when the send asks for its cancel (at its limit), not before
        # InModuleScope and the mock. The close comes about 0.4 s after it;
        # the bound of 2.5 s leaves 2 s, and a source disposed first never
        # closes the connection (-1 at 4 s).
        # The cancel delegate is read before: a module's private function is
        # not found from the body of a -ModuleName mock, and the send's own
        # catch hides that error (the cancel then never runs).
        $global:SbdClock = $null
        $global:SbdCancelAction = InModuleScope VmMigrationFactory { Get-VmfStorageCancelAction }
        Mock -ModuleName VmMigrationFactory Start-VmfStorageCancel {
            $global:SbdClock = [System.Diagnostics.Stopwatch]::StartNew()
            [VmfLateCancel]::Start($global:SbdCancelAction, $Source, 400)
        }
        $silent = New-SbdSilent
        try {
            $null = InModuleScope VmMigrationFactory -Parameters @{ u = "http://127.0.0.1:$($silent.LocalEndpoint.Port)/c/x.json" } {
                try { $null = Send-VmfStorageHttpRequest -Method GET -Uri $u -TimeoutMs 300 } catch { }
            }
            $global:SbdClock | Should -Not -BeNullOrEmpty -Because 'the send asked for its cancel at its limit'
            $closedMs = Measure-SbdClose -Listener $silent -Clock $global:SbdClock -UntilMs 4000
            $closedMs | Should -BeGreaterThan 0 -Because 'the source is still there when its cancel runs'
            $closedMs | Should -BeLessThan 2500
        }
        finally { $silent.Stop(); Remove-Variable -Name SbdClock, SbdCancelAction -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'a body read sent together and given up has its stream disposed at its limit, and its answer disposed when the read ends' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 3000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 300 }
        $global:SbdStream = [VmfSlowDisposeStream]::new()
        $global:SbdStream.HoldMs = 200
        $global:SbdResp = $null
        # STORE-TIMEOUT-TAIL-1 (review): the clock starts when the batch takes
        # the stream, where its body limit starts, and is read when the batch
        # sends the read again. A batch that lost its body deadline waits for
        # the read to end by itself (6.2 s), whose own dispose sets the same
        # flag as the cancel: so the end of the batch is bounded, not only
        # the flag. 2.5 s leaves 2 s or more on each side of a 0.3 s limit
        # and of the 6.2 s end.
        $global:SbdClock = $null
        $global:SbdAgainMs = [System.Collections.Generic.List[long]]::new()
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream { $global:SbdClock = [System.Diagnostics.Stopwatch]::StartNew(); $global:SbdResp = $Response; $global:SbdStream }
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            $global:SbdAgainMs.Add($global:SbdClock.ElapsedMilliseconds)
            [pscustomobject]@{ StatusCode = 200; Content = '{"again":1}' }
        }
        try {
            $null = InModuleScope VmMigrationFactory -Parameters @{ u = @(& $script:Uri 'doc1.json') } { Invoke-VmfStorageGetMany -Uri $u }
            $global:SbdAgainMs.Count | Should -Be 1 -Because 'the read given up at its body limit is sent again'
            $global:SbdAgainMs[0] | Should -BeLessThan 2500 -Because 'the batch gives the read up at its 0.3 s body limit; the read ends by itself only at 6.2 s'
            # Without the dispose its limit asks for, the read ends after 6 s.
            # STORE-TIMEOUT-TAIL-1 (#109): 3.5 s from the end of the batch (at
            # about 0.3 s) leaves 2 s or more on each side: the dispose comes
            # at once, and with no dispose the read ends at 6.2 s.
            Wait-SbdTrue -Condition { $global:SbdStream.Disposed } -WithinMs 3500 | Should -BeTrue -Because 'a read given up is asked to end: its stream is disposed'
            Wait-SbdTrue -Condition { Test-SbdDisposed -Response $global:SbdResp } -WithinMs 3000 | Should -BeTrue -Because 'the answer is disposed when the read ends'
        }
        finally { Remove-Variable -Name SbdStream, SbdResp, SbdClock, SbdAgainMs -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'an error in the middle of a batch cancels the reads still in flight' -Tag 'TimeBound' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 10000; $script:VmfStoreServiceRequestMs = 20000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 3000 }
        $silent = New-SbdSilent
        # STORE-TIMEOUT-TAIL-1 (#115): the clock starts at the error, in the
        # mock that throws it, not before InModuleScope and the headers of
        # doc2 from the stand-in store.
        $global:SbdClock = $null
        Mock -ModuleName VmMigrationFactory Get-VmfStorageBodyStream {
            $global:SbdClock = [System.Diagnostics.Stopwatch]::StartNew()
            throw [System.IO.IOException]::new('The body stream failed.')
        }
        try {
            $u = @("http://127.0.0.1:$($silent.LocalEndpoint.Port)/c/a.json", (& $script:Uri 'doc2.json'))
            { InModuleScope VmMigrationFactory -Parameters @{ u = $u } { Invoke-VmfStorageGetMany -Uri $u } } | Should -Throw -ExpectedMessage 'The body stream failed.'
            $global:SbdClock | Should -Not -BeNullOrEmpty -Because 'the error came from the body stream of doc2'
            $closedMs = Measure-SbdClose -Listener $silent -Clock $global:SbdClock -UntilMs 4000
            # 0 or more: the close can come in the same millisecond as the
            # error; -1 is "not closed in 4 s".
            $closedMs | Should -BeGreaterOrEqual 0 -Because 'the read the batch left is cancelled, which closes its connection'
            $closedMs | Should -BeLessThan 2000 -Because 'its own limit is 10 s'
        }
        finally { $silent.Stop(); Remove-Variable -Name SbdClock -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'a stop of the pipeline during the wait for headers gives up the send: its connection closes' -Tag 'TimeBound' {
        # PowerShell.Stop (and Ctrl+C) ends the wait at its limit, then
        # throws before any line after it.
        $silent = New-SbdSilent
        $ps = [powershell]::Create()
        try {
            $psd1 = Join-Path $script:repo 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1'
            $null = $ps.AddScript({
                    param($m, $u)
                    Import-Module $m
                    & (Get-Module VmMigrationFactory) { param($v) Send-VmfStorageHttpRequest -Method GET -Uri $v -TimeoutMs 2000 } $u
                }).AddArgument($psd1).AddArgument("http://127.0.0.1:$($silent.LocalEndpoint.Port)/c/x.json")
            $run = $ps.BeginInvoke()
            # The send has started when its connection waits to be taken.
            $deadline = [datetime]::UtcNow.AddSeconds(60)
            while (-not $silent.Pending() -and [datetime]::UtcNow -lt $deadline) { [System.Threading.Thread]::Sleep(10) }
            $silent.Pending() | Should -BeTrue -Because 'the send started'
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            [System.Threading.Thread]::Sleep(300)
            $ps.Stop()
            $closedMs = Measure-SbdClose -Listener $silent -Clock $clock -UntilMs 6000
            $closedMs | Should -BeGreaterThan 0 -Because 'a send that a stop left is cancelled, as one past its limit'
            # STORE-TIMEOUT-TAIL-1: 4 s, so 2 s or more is left after the 2 s
            # limit (it started before this clock); a send not cancelled
            # never closes (-1 at 6 s).
            $closedMs | Should -BeLessThan 4000 -Because 'the wait ends at its 2 s limit, and the cancel follows'
            $null = $run
        }
        finally { $ps.Dispose(); $silent.Stop() }
    }
}
Describe 'MAIN-RED-STORE-REQUEST-LATE-1: a wait given up at its limit builds nothing after the limit' {
    # MAIN-RED-STORE-REQUEST-LATE-1: the cancel and the give-up delegates
    # (Start-VmfStorageCancel, Step-VmfStorageAbandon) were built the first
    # time a wait reached its limit, after the limit. MEASURED on this
    # computer: the first given-up wait of a new process spent 39 ms after
    # its limit, a later one 2 ms. Now they are built when the process makes
    # its store client, before any wait starts. The test makes a new client
    # in a slot of its own, so the client of the process is not touched.
    It 'a new store client is made with the cancel and the give-up delegates already built' {
        InModuleScope VmMigrationFactory {
            $was = $script:VmfStorageHttpSlot
            $slot = 'VmMigrationFactory.StorageHttp.test-' + [guid]::NewGuid().ToString('N')
            $script:VmfStorageHttpSlot = $slot
            try {
                $held = Get-VmfStorageHttpHolder 6>$null
                $held.CancelLimit | Should -BeOfType ([System.Action[object]]) -Because 'a cancel after a limit compiles nothing'
                $held.AbandonRead | Should -BeOfType ([System.Action[System.Threading.Tasks.Task, object]]) -Because 'a give-up after a limit compiles nothing'
                # The getters give back the delegates built with the client.
                [object]::ReferenceEquals((Get-VmfStorageCancelAction), $held.CancelLimit) | Should -BeTrue
                [object]::ReferenceEquals((Get-VmfStorageAbandonAction), $held.AbandonRead) | Should -BeTrue
            }
            finally {
                $made = [System.AppDomain]::CurrentDomain.GetData($slot)
                if ($made) { $made.Client.Dispose() }
                [System.AppDomain]::CurrentDomain.SetData($slot, $null)
                $script:VmfStorageHttpSlot = $was
            }
        }
    }
}