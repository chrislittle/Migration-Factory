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
them ends after the bound. The bound is a plain Stopwatch of the limit and
1 s (PRICE-DEADLINE-TESTS-LIMITWATCH-1 moves it to the control timer).
#>
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_ThreadPoolStarved.ps1')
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
public class VmfPriceServer : IDisposable
{
    readonly TcpListener listener;
    volatile bool stopping;
    public string Mode = "answer";
    public string Body = "{\"Items\":[]}";
    public int HoldMs = 8000;
    public int Closed;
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
                Thread.Sleep(HoldMs);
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
        stopping = true;
        try { listener.Stop(); } catch { }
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
    $script:atLoad = InModuleScope VmMigrationFactory { @{ Base = $script:VmfPriceListBaseUri; Ms = $script:VmfPriceListTimeoutMs } }
}

AfterAll {
    [VmfPoolStarver]::Release()
    Remove-Item 'function:\Use-CpdClient', 'function:\Restore-CpdClient' -ErrorAction SilentlyContinue
}

Describe 'CAPACITY-PRICE-DEADLINE-1: the price list request ends at its limit, whatever the service or the connection does' {
    BeforeAll {
        # The first request of a process pays one-time costs (the client, its
        # handler, the code paths) inside the window of whichever test comes
        # first: 354 ms with the computer idle, 839 ms with every processor
        # busy, against a bound of 1.3 s. One whole request here pays them.
        $warm = [VmfPriceServer]::new()
        try {
            $warm.Body = '{"Items":[{"retailPrice":0.1,"meterName":"D2s v5","productName":"Virtual Machines Dsv5 Series"}]}'
            InModuleScope VmMigrationFactory -Parameters @{ b = $warm.BaseUri } {
                $was = $script:VmfPriceListBaseUri
                $script:VmfPriceListBaseUri = $b
                try { $null = Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus' -OsType 'Linux' }
                finally { $script:VmfPriceListBaseUri = $was }
            }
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
        if ($Pool) { [VmfPoolStarver]::Starve(3000) | Should -BeTrue }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $price = InModuleScope VmMigrationFactory -Parameters @{ b = $script:server.BaseUri } {
            $script:VmfPriceListBaseUri = $b
            $script:VmfPriceListTimeoutMs = 300
            Get-VmfRetailPrice -Size 'Standard_D2s_v5' -Region 'eastus' -OsType 'Linux'
        }
        $clock.Stop()
        $stillHeld = if ($Pool) { [VmfPoolStarver]::IsStarved(50) } else { $true }
        [VmfPoolStarver]::Release()
        $stillHeld | Should -BeTrue -Because "the measured end came while the pool was still held (pool held: $Pool)"
        $price | Should -BeNullOrEmpty -Because 'a price that did not arrive is unknown, never zero'
        $clock.ElapsedMilliseconds | Should -BeLessThan 1300 -Because 'the whole request ends at its 0.3 s limit; the service holds its body 8 s, and a held pool 3 s'
    }

    It 'a body that stops coming gives the limit error at the limit, and a service that never answers too (<Mode>)' -Tag 'TimeBound' -ForEach @(
        @{ Mode = 'stall' }
        @{ Mode = 'silent' }
    ) {
        $script:server.Mode = $Mode
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300; $null } catch { $_ }
        }
        $clock.Stop()
        $err | Should -Not -BeNullOrEmpty
        $err.Exception | Should -BeOfType ([System.TimeoutException])
        $err.Exception.Message | Should -Be 'No whole answer from the Azure retail price list in 0.3 seconds: the request timed out.'
        $clock.ElapsedMilliseconds | Should -BeLessThan 1300
    }

    It 'a longer limit holds its size: a body that stops coming ends at 1.5 s, not at a multiple of it' -Tag 'TimeBound' {
        # The 0.3 s cases cannot tell a limit from twice or four times it
        # (0.6 s and 1.2 s are under their 1.3 s bound). Here twice the limit
        # (3 s) is past the bound of the limit and 1 s.
        $script:server.Mode = 'stall'
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 1500; $null } catch { $_ }
        }
        $clock.Stop()
        $err.Exception | Should -BeOfType ([System.TimeoutException])
        $clock.ElapsedMilliseconds | Should -BeGreaterOrEqual 1450 -Because 'the request waits its whole limit'
        $clock.ElapsedMilliseconds | Should -BeLessThan 2500 -Because 'the request ends at its 1.5 s limit; the service holds its body 8 s'
    }

    It 'a request given up is cancelled: its connection closes soon after the limit' {
        $script:server.Mode = 'silent'
        $script:server.HoldMs = 4000
        $null = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300 } catch { }
        }
        $deadline = [datetime]::UtcNow.AddSeconds(3)
        while ($script:server.Closed -lt 1 -and [datetime]::UtcNow -lt $deadline) { [System.Threading.Thread]::Sleep(20) }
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
            $deadline = [datetime]::UtcNow.AddSeconds(3)
            while ([VmfPriceConnection]::DisposeOnPool -lt 0 -and [datetime]::UtcNow -lt $deadline) { [System.Threading.Thread]::Sleep(20) }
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
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $null = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
            try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 1000 } catch { }
        }
        $deadline = [datetime]::UtcNow.AddSeconds(7)
        while ($script:server.Closed -lt 1 -and [datetime]::UtcNow -lt $deadline) { [System.Threading.Thread]::Sleep(20) }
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
        $was = Use-CpdClient -Client ([VmfPriceClient]::Make())
        try {
            if ($Pool) { [VmfPoolStarver]::Starve(3000) | Should -BeTrue }
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $err = InModuleScope VmMigrationFactory -Parameters @{ u = $script:server.BaseUri } {
                try { $null = Invoke-VmfPriceListRequest -Uri $u -TimeoutMs 300; $null } catch { $_ }
            }
            $clock.Stop()
            $stillHeld = if ($Pool) { [VmfPoolStarver]::IsStarved(50) } else { $true }
            [VmfPoolStarver]::Release()
            $stillHeld | Should -BeTrue -Because 'the measured end came while the pool was still held'
            $err.Exception | Should -BeOfType ([System.TimeoutException])
            $clock.ElapsedMilliseconds | Should -BeLessThan 1300 -Because "the request ends at its 0.3 s limit, and no cancel or dispose runs on the caller's thread ($Name)"
        }
        finally { Restore-CpdClient -Client $was }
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
