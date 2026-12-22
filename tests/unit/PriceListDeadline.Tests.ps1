#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
<#
CAPACITY-PRICE-DEADLINE-1: the price list request of the quota check had a
limit on the headers only.

Get-VmfRetailPrice read Azure's retail price list with
`Invoke-RestMethod -TimeoutSec 20`. That limit covers the wait for the headers;
an answer whose body stops coming held the quota check (and the start of a
wave that runs it) far past it: in the review, -TimeoutSec 2 ended after
9092 ms. Now the whole request has one limit, the caller's own wait, and a
request past it is cancelled on a dedicated thread, so no cancel and no
dispose runs on the caller's thread. Each seam here holds its read, or the
close of its connection, 4 s or more, and the tests marked "pool held" hold
every thread-pool thread 3 s (VmfPoolStarver): a limit that waits for any of
them ends after the bound.

STOPWATCH-BOUND-WARMUP-1: each bound times the call alone. The watch starts
inside InModuleScope, as the call starts, and the end is read as the call
ends (Measure-VmfBoundedCall, tests/unit/_LimitWatch.ps1); before, a
Stopwatch started before InModuleScope added its time to the bound. A case
with a free pool is bound by a control timer of the same limit
(Assert-VmfEndedAtLimit: not before the limit, at most 1 s after the
control). A case with the pool held keeps a plain bound of the limit and 1 s
on the same watch: the control queues a thread-pool work item, so a held pool
delays the control too, and a request that waits for the pool would pass it.
#>
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_ThreadPoolStarved.ps1')
    . (Join-Path $PSScriptRoot '_LimitWatch.ps1')
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath

    if (-not ('VmfPriceServer' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// A price list service on dedicated threads. Mode "answer" sends the whole
// answer; "stall" sends the headers and half of the body, then holds HoldMs;
// "silent" reads the request and never answers. Closed counts the connections
// that the client closed. When Starve is set, the thread that read the request
// calls it with StarveMs (VmfPoolStarver.Starve: the pool is held from a
// dedicated thread after the request is sent) and keeps its answer in Starved.
// BodySentAt is Stopwatch.GetTimestamp() when "stall" sent the half body, 0
// before: a stall case proves with it that the body stopped coming inside the
// limit, not that nothing came (STOPWATCH-BOUND-WARMUP-1).
public class VmfPriceServer : IDisposable
{
    readonly TcpListener listener;
    volatile bool stopping;
    public string Mode = "answer";
    public string Body = "{\"Items\":[]}";
    public int HoldMs = 8000;
    public int Closed;
    public long BodySentAt;
    // Dispose closes every connection the service took and ends each hold,
    // so no connection or thread outlives the case (STOPWATCH-BOUND-WARMUP-1).
    readonly System.Collections.Generic.List<TcpClient> taken = new System.Collections.Generic.List<TcpClient>();
    readonly ManualResetEventSlim released = new ManualResetEventSlim(false);
    public volatile string LastRequest = "";
    public Func<int, bool> Starve;
    public int StarveMs = 3000;
    public volatile int Starved = -1;
    public long StarveTookMs = -1;
    public string BaseUri { get; private set; }

    public VmfPriceServer()
    {
        listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        BaseUri = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port + "/api/retail/prices";
        var accept = new Thread(Accept);
        accept.IsBackground = true;
        accept.Start();
    }

    void Accept()
    {
        while (!stopping)
        {
            TcpClient c;
            try { c = listener.AcceptTcpClient(); } catch { return; }
            // Under the lock of Dispose: a connection taken just as Dispose
            // runs is closed at once, not added after the list was closed.
            lock (taken) { if (stopping) { try { c.Close(); } catch { } return; } taken.Add(c); }
            var t = new Thread(() => Serve(c));
            t.IsBackground = true;
            t.Start();
        }
    }

    void Serve(TcpClient c)
    {
        try
        {
            c.NoDelay = true;
            // The read of the request has a far limit, so a connection that
            // sends nothing does not keep its thread.
            c.ReceiveTimeout = 30000;
            var s = c.GetStream();
            var buf = new byte[8192];
            var seen = new StringBuilder();
            while (!seen.ToString().Contains("\r\n\r\n"))
            {
                int n = s.Read(buf, 0, buf.Length);
                if (n <= 0) { return; }
                seen.Append(Encoding.ASCII.GetString(buf, 0, n));
            }
            LastRequest = seen.ToString();
            var starve = Starve;
            if (starve != null)
            {
                var took = System.Diagnostics.Stopwatch.StartNew();
                Starved = starve(StarveMs) ? 1 : 0;
                StarveTookMs = took.ElapsedMilliseconds;
            }
            if (Mode == "silent")
            {
                // Waits for the client to close the connection, at most HoldMs.
                c.ReceiveTimeout = HoldMs;
                try { while (s.Read(buf, 0, buf.Length) > 0) { } Interlocked.Increment(ref Closed); }
                catch (IOException) { }
                return;
            }
            byte[] payload = Encoding.UTF8.GetBytes(Body);
            byte[] h = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " + payload.Length + "\r\n\r\n");
            s.Write(h, 0, h.Length);
            if (Mode == "stall")
            {
                s.Write(payload, 0, payload.Length / 2);
                s.Flush();
                Interlocked.Exchange(ref BodySentAt, System.Diagnostics.Stopwatch.GetTimestamp());
                released.Wait(HoldMs);
                return;
            }
            s.Write(payload, 0, payload.Length);
            s.Flush();
            Thread.Sleep(200);
        }
        catch { }
        finally { try { c.Close(); } catch { } }
    }

    public void Dispose()
    {
        lock (taken)
        {
            stopping = true;
            foreach (var t in taken) { try { t.Close(); } catch { } }
            taken.Clear();
        }
        try { listener.Stop(); } catch { }
        released.Set();
    }
}

// A connection whose read does not stop when it is disposed (Deaf), or whose
// first dispose itself takes CloseMs (Slow): one layer below the request, as
// a connection that does not close at once.
public class VmfPriceConnection : Stream
{
    readonly Stream inner;
    public static int HoldMs = 5000;
    public static int CloseMs = 0;
    // The thread of the first dispose: 1 for a thread-pool thread, 0 for
    // another thread, -1 before a dispose; and its managed thread id.
    public static volatile int DisposeOnPool = -1;
    public static volatile int DisposeThreadId = 0;
    int disposed;
    readonly ManualResetEventSlim gate = new ManualResetEventSlim(false);
    public VmfPriceConnection(Stream s) { inner = s; }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return false; } }
    public override bool CanWrite { get { return true; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
    public override void Flush() { inner.Flush(); }
    public override int Read(byte[] b, int o, int c) { gate.Wait(HoldMs); return 0; }
    public override int Read(Span<byte> b) { gate.Wait(HoldMs); return 0; }
    public override long Seek(long o, SeekOrigin so) { throw new NotSupportedException(); }
    public override void SetLength(long v) { throw new NotSupportedException(); }
    public override void Write(byte[] b, int o, int c) { inner.Write(b, o, c); }
    public override void Write(ReadOnlySpan<byte> b) { inner.Write(b); }
    protected override void Dispose(bool d)
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) { return; }
        DisposeThreadId = Thread.CurrentThread.ManagedThreadId;
        DisposeOnPool = Thread.CurrentThread.IsThreadPoolThread ? 1 : 0;
        if (CloseMs > 0) { gate.Set(); Thread.Sleep(CloseMs); }
    }
}

public static class VmfPriceClient
{
    public static HttpClient Make()
    {
        var h = new SocketsHttpHandler();
        h.ConnectCallback = (ctx, ct) =>
        {
            var s = new Socket(SocketType.Stream, ProtocolType.Tcp);
            s.NoDelay = true;
            s.Connect(ctx.DnsEndPoint);
            return new ValueTask<Stream>(new VmfPriceConnection(new NetworkStream(s, true)));
        };
        var client = new HttpClient(h);
        client.Timeout = Timeout.InfiniteTimeSpan;
        return client;
    }
}
'@
    }

    # Puts a client of the test in place of the module's price list client,
    # and gives back what to put back.
    function Global:Use-CpdClient {
        param($Client)
        InModuleScope VmMigrationFactory -Parameters @{ c = $Client } {
            $was = $script:VmfPriceListClient
            $script:VmfPriceListClient = $c
            $was
        }
    }
    function Global:Restore-CpdClient {
        param($Client)
        InModuleScope VmMigrationFactory -Parameters @{ c = $Client } { $script:VmfPriceListClient = $c }
    }
    # STOPWATCH-BOUND-WARMUP-1: a "stall" case measures a body that stops
    # coming only when the service sent the headers and the half body before
    # the limit. Else the request ended with nothing at all, which the
    # "silent" case measures, and the stall case proves nothing of its own.
    # The fix round: a 0.3 s limit leaves the service no wide window. A
    # service 0.5 s late with its headers never sends the half body (the
    # client closed), and a check of the body then fails a correct product.
    # So a case with a short limit checks only that the request reached the
    # service, the fact a pool held before the request took away (read after
    # a wait of at most 10 s: read at once after a short call, it can come
    # before the service wrote it). With -WithinLimit (the 2.5 s case) it
    # also checks that the half body went inside the limit.
    function Global:Assert-CpdBodyStoppedInLimit {
        param([Parameter(Mandatory)]$Server, [Parameter(Mandatory)]$Watch, [switch]$WithinLimit)
        $wait = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $Server.LastRequest -and $wait.ElapsedMilliseconds -lt 10000) { [System.Threading.Thread]::Sleep(20) }
        $Server.LastRequest | Should -Not -BeNullOrEmpty -Because 'the request reached the service, which then sends the headers and the half body'
        if ($WithinLimit) {
            $sent = $Server.BodySentAt
            $sent | Should -BeGreaterThan 0 -Because 'the service sends the headers and the half body before it holds the rest'
            $at = ($sent - $Watch.Started) / [System.Diagnostics.Stopwatch]::Frequency
            $at | Should -BeLessThan $Watch.Limit -Because "the half body came $([math]::Round($at, 3)) s after the request started, inside its $($Watch.Limit) s limit"
        }
    }
    $script:atLoad = InModuleScope VmMigrationFactory { @{ Base = $script:VmfPriceListBaseUri; Ms = $script:VmfPriceListTimeoutMs } }
}

AfterAll {
    [VmfPoolStarver]::Release()
    Remove-Item 'function:\Use-CpdClient', 'function:\Restore-CpdClient', 'function:\Assert-CpdBodyStoppedInLimit' -ErrorAction SilentlyContinue
}

Describe 'CAPACITY-PRICE-DEADLINE-1: the price list request ends at its limit, whatever the service or the connection does' {
    BeforeAll {
        # The first request of a process pays one-time costs (the client, its
        # handler, the code paths) inside the window of whichever test comes
        # first: 354 ms with the computer idle, 839 ms with every processor
        # busy, against a bound of 1.3 s. One whole request here pays them.
        # STOPWATCH-BOUND-WARMUP-1: that request succeeds, so the path of a
        # request past its limit (WaitAny past the limit, the cancel on its
        # own thread, the TimeoutException) and the watch of the bound ran
        # first inside the first timed case. One request past its limit, timed
        # by the same watch, pays those too.
        $warm = [VmfPriceServer]::new()
        try {
            $warm.Body = '{"Items":[{"retailPrice":0.1,"meterName":"D2s v5","productName":"Virtual Machines Dsv5 Series"}]}'
            InModuleScope VmMigrationFactory -Parameters @{ b = $warm.BaseUri } {
                $was = $script:VmfPriceListBaseUri
                $script:VmfPriceListBaseUri = $b
                try { $null = Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus' -OsType 'Linux' }
                finally { $script:VmfPriceListBaseUri = $was }
            }
            $warm.Mode = 'silent'
            # The fix round: the service holds the connection 60 s (Dispose
            # closes it), so the 200 ms limit has no near race with its close.
            $warm.HoldMs = 60000
            $given = InModuleScope VmMigrationFactory -Parameters @{ u = $warm.BaseUri } {
                Measure-VmfBoundedCall -LimitMs 200 -Bounded { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 200 }
            }
            try {
                $given.Error.Exception | Should -BeOfType ([System.TimeoutException]) -Because 'the warm-up runs the path of a request past its limit'
                $null = $given.Watch.FiredAt(5000)
            }
            finally { $given.Watch.Dispose() }
        }
        finally { $warm.Dispose() }
    }
    BeforeEach {
        $script:server = [VmfPriceServer]::new()
        [VmfPriceConnection]::CloseMs = 0
        [VmfPriceConnection]::DisposeOnPool = -1
        [VmfPriceConnection]::DisposeThreadId = 0
    }
    AfterEach {
        [VmfPoolStarver]::Release()
        $script:server.Dispose()
        InModuleScope VmMigrationFactory -Parameters $script:atLoad { $script:VmfPriceListBaseUri = $Base; $script:VmfPriceListTimeoutMs = $Ms }
    }

    It 'the limit is 20 seconds for the whole request, and the list is the public retail price list' {
        InModuleScope VmMigrationFactory {
            $script:VmfPriceListTimeoutMs | Should -Be 20000
            $script:VmfPriceListBaseUri | Should -Be 'https://prices.azure.com/api/retail/prices'
        }
    }

    It 'the price list code uses no generic method call, which is PowerShell 7.3 syntax above the 7.2 the module declares' {
        # A call X::M[T](...) does not parse on PowerShell 7.2
        # (about_Calling_Generic_Methods); the cancel delegate passes its type
        # to Lambda as an argument instead.
        $root = Join-Path $PSScriptRoot '..' '..' 'src' 'VmMigrationFactory'
        (Import-PowerShellDataFile (Join-Path $root 'VmMigrationFactory.psd1')).PowerShellVersion | Should -Be '7.2'
        $file = Join-Path $root 'Private' 'azureops' 'AzureOpsCapacity.ps1'
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
        $generic = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $null -ne $n.GenericTypeArguments -and $n.GenericTypeArguments.Count -gt 0 }, $true))
        $generic.Count | Should -Be 0 -Because ($generic.Extent.Text -join '; ')
    }

    It 'a price list answer whose body stops coming ends the quota check price at the limit, as unknown (pool held: <Pool>)' -Tag 'TimeBound' -ForEach @(
        @{ Pool = $false }
        @{ Pool = $true }
    ) {
        $script:server.Mode = 'stall'
        $script:server.Body = '{"Items":[{"retailPrice":0.5,"meterName":"D2s v5","productName":"Virtual Machines Dsv5 Series"}]}'
        # STOPWATCH-BOUND-WARMUP-1: the service holds the pool when it has read
        # the request, then sends the headers and the half body. A pool held
        # before the request (as this case did) kept the request from the
        # service: the half body never went (measured twice on a PC), and the
        # case measured a request with no answer, not a body that stops coming.
        if ($Pool) {
            $script:server.StarveMs = 3000
            $script:server.Starve = [System.Delegate]::CreateDelegate([System.Func[int, bool]], [VmfPoolStarver].GetMethod('Starve', [type[]]@([int])))
        }
        $r = InModuleScope VmMigrationFactory -Parameters @{ b = $script:server.BaseUri } {
            $script:VmfPriceListBaseUri = $b
            $script:VmfPriceListTimeoutMs = 300
            Measure-VmfBoundedCall -LimitMs 300 -Bounded { Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus' -OsType 'Linux' }
        }
        try {
            $stillHeld = if ($Pool) { [VmfPoolStarver]::IsStarved(50) } else { $true }
            [VmfPoolStarver]::Release()
            $stillHeld | Should -BeTrue -Because "the measured end came while the pool was still held (pool held: $Pool)"
            $r.Error | Should -BeNullOrEmpty -Because 'the quota check price gives unknown, never an error'
            $r.Output | Should -BeNullOrEmpty -Because 'a price that did not arrive is unknown, never zero'
            Assert-CpdBodyStoppedInLimit -Server $script:server -Watch $r.Watch
            if ($Pool) {
                $script:server.Starved | Should -Be 1 -Because 'the service held the pool after it read the request'
                $r.Ended | Should -BeLessThan 1.3 -Because 'the whole request ends at its 0.3 s limit; the service holds its body 8 s, and the pool 3 s'
            }
            else { Assert-VmfEndedAtLimit -Watch $r.Watch -Ended $r.Ended }
        }
        finally { if ($r) { $r.Watch.Dispose() } }
    }

    It 'a body that stops coming gives the limit error at the limit, and a service that never answers too (<Mode>)' -Tag 'TimeBound' -ForEach @(
        @{ Mode = 'stall' }
        @{ Mode = 'silent' }
    ) {
        $script:server.Mode = $Mode
        $r = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            Measure-VmfBoundedCall -LimitMs 300 -Bounded { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300 }
        }
        try {
            $err = $r.Error
            $err | Should -Not -BeNullOrEmpty
            $err.Exception | Should -BeOfType ([System.TimeoutException])
            $err.Exception.Message | Should -Be 'No whole answer from the Azure retail price list in 0.3 seconds: the request timed out.'
            if ($Mode -eq 'stall') { Assert-CpdBodyStoppedInLimit -Server $script:server -Watch $r.Watch }
            Assert-VmfEndedAtLimit -Watch $r.Watch -Ended $r.Ended
        }
        finally { if ($r) { $r.Watch.Dispose() } }
    }

    It 'a longer limit holds its size: a body that stops coming ends at 2.5 s, not at a multiple of it' -Tag 'TimeBound' {
        # The 0.3 s cases cannot tell a limit from twice it: 0.6 s ends 0.3 s
        # after the control timer, inside its 1 s slack. Here a limit 1.6
        # times its size ends 1.5 s after the control, and twice its size
        # 2.5 s after it, both past the slack. The service holds its body 8 s.
        $script:server.Mode = 'stall'
        $r = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            Measure-VmfBoundedCall -LimitMs 2500 -Bounded { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 2500 }
        }
        try {
            $r.Error.Exception | Should -BeOfType ([System.TimeoutException])
            Assert-CpdBodyStoppedInLimit -Server $script:server -Watch $r.Watch -WithinLimit
            Assert-VmfEndedAtLimit -Watch $r.Watch -Ended $r.Ended
        }
        finally { if ($r) { $r.Watch.Dispose() } }
    }

    It 'a request given up is cancelled: its connection closes soon after the limit' {
        $script:server.Mode = 'silent'
        $script:server.HoldMs = 4000
        $null = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300 } catch { }
        }
        $wait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($script:server.Closed -lt 1 -and $wait.ElapsedMilliseconds -lt 3000) { [System.Threading.Thread]::Sleep(20) }
        $script:server.Closed | Should -Be 1 -Because 'the cancel ends the request, and the connection with it; with no cancel the client has no limit of its own'
    }

    It 'a request given up is cancelled on a dedicated thread: the connection is disposed on a thread that is not a thread-pool thread, and not the caller''s' {
        # The direct fact behind "the cancel needs no thread-pool thread": the
        # cancel callbacks run on the thread that calls Cancel(), so the first
        # dispose of the connection shows which thread that was.
        $script:server.Mode = 'silent'
        $was = Use-CpdClient -Client ([VmfPriceClient]::Make())
        try {
            $caller = [System.Threading.Thread]::CurrentThread.ManagedThreadId
            $null = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
                try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300 } catch { }
            }
            $wait = [System.Diagnostics.Stopwatch]::StartNew()
            while ([VmfPriceConnection]::DisposeOnPool -lt 0 -and $wait.ElapsedMilliseconds -lt 3000) { [System.Threading.Thread]::Sleep(20) }
            [VmfPriceConnection]::DisposeOnPool | Should -Be 0 -Because 'the cancel runs on a LongRunning task, a thread of its own; 1 is a thread-pool thread, -1 no dispose'
            [VmfPriceConnection]::DisposeThreadId | Should -Not -Be $caller
        }
        finally { Restore-CpdClient -Client $was }
    }

    It 'a request given up is cancelled with no thread-pool thread: its connection closes near the limit while the pool is held' -Tag 'TimeBound' {
        # The pool is held from the moment the service reads the request, so
        # only the cancel needs a thread at the 1 s limit. A cancel queued to
        # the pool (TaskCreationOptions None) waits until the pool is free
        # again, 5 s after the request. The 1 s limit leaves time for the
        # hold to start before it. The hold is this case's own: the pool must
        # still be held after the close, so no timer of an earlier case can
        # have freed it.
        $script:server.Mode = 'silent'
        $script:server.HoldMs = 9000
        $script:server.StarveMs = 5000
        $script:server.Starve = [System.Delegate]::CreateDelegate([System.Func[int, bool]], [VmfPoolStarver].GetMethod('Starve', [type[]]@([int])))
        # STOPWATCH-BOUND-WARMUP-1: the clock starts inside InModuleScope, as
        # the request starts, not before it. It stops when the close is seen.
        $clock = [System.Diagnostics.Stopwatch]::new()
        $null = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri; k = $clock } {
            $k.Start()
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 1000 } catch { }
        }
        while ($script:server.Closed -lt 1 -and $clock.ElapsedMilliseconds -lt 7000) { [System.Threading.Thread]::Sleep(20) }
        $clock.Stop()
        $stillHeld = [VmfPoolStarver]::IsStarved(50)
        [VmfPoolStarver]::Release()
        $stillHeld | Should -BeTrue -Because 'the close came while the pool was still held, by this case''s own hold'
        $script:server.Starved | Should -Be 1 -Because 'the service held the pool after it read the request'
        $script:server.StarveTookMs | Should -BeLessThan 900 -Because 'the pool was held before the 1 s limit'
        $script:server.Closed | Should -Be 1
        # TIMING-TESTS-SWEEP-1: 3.5 s, midway between the close at the 1 s
        # limit and the close of a cancel that waits the 5 s hold. At 2 s it
        # failed at 2.55 s with the test run alone on a computer that other
        # test runs kept busy.
        $clock.ElapsedMilliseconds | Should -BeLessThan 3500 -Because 'the cancel runs on a dedicated thread at the 1 s limit; a cancel that needs the pool waits the 5 s hold'
    }

    It 'a connection whose read does not stop when it is disposed ends at the limit (<Name>, pool held: <Pool>)' -Tag 'TimeBound' -ForEach @(
        @{ Name = 'the read ignores the dispose'; CloseMs = 0; Pool = $false }
        @{ Name = 'the read ignores the dispose'; CloseMs = 0; Pool = $true }
        @{ Name = 'the dispose takes 4 s'; CloseMs = 4000; Pool = $false }
    ) {
        $script:server.Mode = 'silent'
        [VmfPriceConnection]::CloseMs = $CloseMs
        $r = $null
        $was = Use-CpdClient -Client ([VmfPriceClient]::Make())
        try {
            if ($Pool) { [VmfPoolStarver]::Starve(3000) | Should -BeTrue }
            $r = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
                Measure-VmfBoundedCall -LimitMs 300 -Bounded { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300 }
            }
            $stillHeld = if ($Pool) { [VmfPoolStarver]::IsStarved(50) } else { $true }
            [VmfPoolStarver]::Release()
            $stillHeld | Should -BeTrue -Because 'the measured end came while the pool was still held'
            $r.Error.Exception | Should -BeOfType ([System.TimeoutException])
            if ($Pool) {
                $r.Ended | Should -BeLessThan 1.3 -Because "the request ends at its 0.3 s limit, and no cancel or dispose runs on the caller's thread ($Name)"
            }
            else { Assert-VmfEndedAtLimit -Watch $r.Watch -Ended $r.Ended }
        }
        finally {
            if ($r) { $r.Watch.Dispose() }
            Restore-CpdClient -Client $was
        }
    }

    It 'the request sends the headers Invoke-RestMethod sent: a PowerShell User-Agent, and compressed answers accepted' {
        InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 5000
        }
        $sent = $script:server.LastRequest
        $sent | Should -Match '(?im)^User-Agent: PowerShell/7\.'
        $sent | Should -Match '(?im)^Accept-Encoding: .*gzip'
    }

    It 'a whole answer is given back, and a request that fails at once gives its own error' {
        $script:server.Body = '{"Items":[{"retailPrice":0.25}]}'
        InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 5000 | Should -Be '{"Items":[{"retailPrice":0.25}]}'
        }
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = "http://127.0.0.1:$port/api/retail/prices" } {
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 5000; $null } catch { $_ }
        }
        $err.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException]) -Because 'no port takes the connection: that error, not the limit error'
    }

    It 'the price is read from the answer as before: the filter, the meter rules and the operating system' {
        $script:server.Body = (@{ Items = @(
                    @{ retailPrice = 0.9; meterName = 'D2s v5'; productName = 'Virtual Machines Dsv5 Series Windows' }
                    @{ retailPrice = 0.2; meterName = 'D2s v5 Spot'; productName = 'Virtual Machines Dsv5 Series' }
                    @{ retailPrice = 0.4; meterName = 'D2s v5'; productName = 'Virtual Machines Dsv5 Series' }
                    @{ retailPrice = 0.1; meterName = 'D2s v5'; productName = 'SQL Managed Instance' }
                ) } | ConvertTo-Json -Depth 4)
        InModuleScope VmMigrationFactory -Parameters @{ b = $script:server.BaseUri } {
            $script:VmfPriceListBaseUri = $b
            Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus' -OsType 'Linux' | Should -Be 0.4
            Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus' -OsType 'Windows' | Should -Be 0.9
            Mock Invoke-VmfPriceListRequest { '{"Items":[]}' }
            $null = Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus'
            Should -Invoke Invoke-VmfPriceListRequest -Times 1 -Exactly -ParameterFilter {
                [string]$Uri -eq ($b + '?$filter=' + [uri]::EscapeDataString("armRegionName eq 'eastus' and armSkuName eq 'Standard_D2s_v5' and priceType eq 'Consumption'"))
            }
        }
    }
}
