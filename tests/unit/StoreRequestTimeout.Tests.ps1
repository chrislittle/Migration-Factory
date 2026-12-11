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
    public override int Read(byte[] buffer, int offset, int count) { gate.Wait(); return 0; }
    public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
    public override void SetLength(long value) { throw new NotSupportedException(); }
    public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    protected override void Dispose(bool disposing) { gate.Set(); base.Dispose(disposing); }
}
"@
    }
    . (Join-Path $PSScriptRoot '_TempWork.ps1')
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
    It 'in the service, a store that never answers ends the request with an error at its limit, not when the store answers' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # Two attempts of 1.5 s and a wait of 0.25 s on a computer that is not
        # loaded; one attempt when the first ran 1.85 s past its limit. That
        # count is held exactly by 'a store that never answers gets two attempts
        # in the limit on the whole request' below.
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 1500; $script:VmfStoreServiceRequestMs = 3800; $script:VmfStoreAttemptFloorMs = 200 }
        Mock -ModuleName VmMigrationFactory Get-Random { 0 }
        $script:svc.LatencyMs = 20000
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc1.json') } {
            try { $null = Invoke-VmfStorageRequest -Method GET -Uri $u; $null } catch { $_ }
        }
        $clock.Stop()
        $err | Should -Not -BeNullOrEmpty -Because 'a request with no answer must end with an error, not wait'
        $err.Exception.Message | Should -Match 'got no answer in 3\.8 seconds, after [12] attempts?\. Last error: No answer from the run store in [0-9.]+ seconds: the request timed out\.'
        $clock.ElapsedMilliseconds | Should -BeLessThan 12000 -Because 'the request ends at its limit of 3.8 s, not when the store answers after 20 s'
        $clock.ElapsedMilliseconds | Should -BeGreaterOrEqual 1500 -Because 'the first attempt waited its whole limit of 1.5 s'
    }

    It 'in the service, a store that sends its headers at once finishes a slow body past the attempt and request limits' {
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

    It 'a body that stops coming ends at the body limit, and the request is sent again as before' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 400 }
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: a body of 6 s (one byte each
        # second), so a handler that drains for 2 s takes 12 s for the five
        # attempts, far from the 2 s they take, and a loaded computer has 4 s.
        $script:svc.TrickleMs = 1000
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = (& $script:Uri 'doc3.json') } {
            try { $null = Invoke-VmfStorageRequest -Method GET -Uri $u; $null } catch { $_ }
        }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -Match 'stopped sending'
        $clock.ElapsedMilliseconds | Should -BeLessThan 6000 -Because 'each body read ends at its 0.4 s limit, not after the handler drains the rest for 2 s'
        $script:svc.Requests | Should -Be 5 -Because 'the time a body takes is not counted against the limit on the whole request: the five attempts are as before'
    }

    It 'the time bodies take is not counted against the limit on the whole request' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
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

    It 'a read sent together whose body stops coming is sent again, and the time of its body is not counted' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 2000; $script:VmfStoreServiceRequestMs = 10000; $script:VmfStoreAttemptFloorMs = 100; $script:VmfStoreBodyMs = 400 }
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: a body of 6 s, so the six reads
        # take about 2.4 s at their limit, and 14 s when a handler drains.
        $script:svc.TrickleMs = 1000
        Mock -ModuleName VmMigrationFactory Start-Sleep { }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = @(& $script:Uri 'doc1.json') } {
            try { $null = Invoke-VmfStorageGetMany -Uri $u; $null } catch { $_ }
        }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -Match 'stopped sending'
        # One read together, then the request sent again with its five attempts, as before.
        $script:svc.Requests | Should -Be 6
        $clock.ElapsedMilliseconds | Should -BeLessThan 6000 -Because 'the read together ends at its 0.4 s body limit too, not when the 6 s body is all there'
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
    It 'a read sent together carries only its wait for headers, not its body, to the request sent again' {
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

    It 'reads sent together end at the attempt limit, and a read sent again keeps what the batch already spent' {
        $env:FUNCTIONS_WORKER_RUNTIME = 'powershell'
        # STORE-REQUEST-TIMEOUT-TEST-FLAKY-1: the read sent again starts with
        # about 1 s spent, and gets one attempt of 1 s while the reads together
        # took up to 2.2 s. Without what they spent, it would have 1.65 s, and a
        # second attempt, after its 0.25 s wait (Get-Random gives 0).
        InModuleScope VmMigrationFactory { $script:VmfStoreServiceAttemptMs = 1000; $script:VmfStoreServiceRequestMs = 2900; $script:VmfStoreAttemptFloorMs = 700 }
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
        Mock -ModuleName VmMigrationFactory Invoke-VmfStorageRequest {
            $global:SrtSpent.Add($SpentMs)
            & $global:SrtRealRequest -Method $Method -Uri $Uri -SpentMs $SpentMs
        }
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $global:SrtTimeouts.Add($TimeoutMs)
            $HeaderWait.Ms = [double]$TimeoutMs
            throw [System.TimeoutException]::new((& $global:SrtNoAnswerText -TimeoutMs $TimeoutMs))
        }
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = @(1..3 | ForEach-Object { & $script:Uri "doc$_.json" }) } {
                try { $null = Invoke-VmfStorageGetMany -Uri $u; $null } catch { $_ }
            }
            $clock.Stop()
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match 'got no answer in 2\.9 seconds'
            $clock.ElapsedMilliseconds | Should -BeLessThan 10000 -Because 'the reads end at their limits, not when the store answers after 20 s'
            # 3 reads together (1 s each, at once), then the first read sent
            # again. The error ends the batch there.
            $global:SrtSpent.Count | Should -Be 1
            # More than 950 ms, not 1000: the batch takes its start time after it
            # makes the 1 s token, so a fast timeout gives a value just under
            # 1000 (a review run measured 999.9). The decision below needs only
            # more than 950 ms spent: 2900 - spent - 1000 - 250 is under 700.
            $global:SrtSpent[0] | Should -BeGreaterThan 950 -Because 'a read sent again starts with the time its first attempt took: the read together waited about its whole 1 s limit'
            # With about 1 s spent, at most 0.7 s is left after one attempt
            # and its wait, and a second attempt needs 0.7 s. Without what the
            # batch spent, a second attempt would start. More time spent on a
            # loaded computer only leaves less.
            $global:SrtTimeouts.Count | Should -BeLessOrEqual 1 -Because 'the read sent again has what is left after the time the batch spent'
            $script:svc.Requests | Should -BeLessOrEqual 3
        }
        finally { Remove-Variable -Name SrtRealRequest, SrtSpent, SrtTimeouts, SrtNoAnswerText -Scope Global -ErrorAction SilentlyContinue }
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
