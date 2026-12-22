# PERF-RUNS-LIST-1: a small blob service on this computer, for tests of the
# store reads that go over HTTP at the same time.
#
# Every other store test fakes ONE seam, Invoke-VmfStorageRequest, which sends
# one request and waits for it. The run list sends several requests at once
# (Invoke-VmfStorageGetMany), and what must be proved there - how many are in
# flight, that each answer goes back to the request that asked, that a "try
# later" answer is tried again - is a property of real requests on a real
# socket. A mock that answers at once cannot show any of it.
#
# The service serves the files of one folder as the blobs of a container
# (GET <container>/<path>), answers a container listing (comp=list, with
# prefix and delimiter) in Azure's XML shape, waits LatencyMs before each
# answer, and counts the requests and the largest number in flight.
# FailFirst makes the next N reads of one blob answer 503, and RequireToken
# answers 403 to a request without that Authorization header.
#
# STORE-OVERLAP-HOLD-1: MeetCount holds the matching requests until that many
# are in flight together, so a test proves overlap by a meeting, not by a
# short wait (the comment above MeetCount says why).
#
# FAKE-BLOB-OWN-THREAD-1: each request is taken and answered on a dedicated
# thread, never on the .NET thread pool, so a busy pool does not delay the
# answers that a limit test times (the comment above Accept says why).
#
# Not named *.Tests.ps1 on purpose: Pester discovers only test files.

if (-not ('VmfFakeBlobService' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public class VmfFakeBlobService : IDisposable
{
    readonly HttpListener listener = new HttpListener();
    readonly object gate = new object();
    int inFlight;
    public string Root { get; private set; }
    public string BaseUri { get; private set; }
    public int LatencyMs { get; set; }
    // STORE-REQUEST-TIMEOUT-1: when above 0, a found blob's answer sends its
    // headers and first byte at once, then each further byte after this wait,
    // so a body takes (length - 1) x TrickleMs to arrive.
    public int TrickleMs { get; set; }
    public string RequireToken { get; set; }
    public int MaxInFlight { get; private set; }
    public int Requests;
    public ConcurrentQueue<string> Log = new ConcurrentQueue<string>();
    public ConcurrentDictionary<string, int> FailFirst = new ConcurrentDictionary<string, int>();
    // PAGE-LOAD-FREEZE-1: one key for each TCP connection a client opened
    // (its address and port), and each request as it arrived, so a test can
    // count the connections and read what was sent.
    public ConcurrentDictionary<string, int> Connections = new ConcurrentDictionary<string, int>();
    public ConcurrentQueue<VmfFakeBlobRequest> Captured = new ConcurrentQueue<VmfFakeBlobRequest>();

    public VmfFakeBlobService(string root, int latencyMs)
    {
        Root = root;
        LatencyMs = latencyMs;
        MeetLimitMs = 15000;
        var probe = new TcpListener(IPAddress.Loopback, 0);
        probe.Start();
        int port = ((IPEndPoint)probe.LocalEndpoint).Port;
        probe.Stop();
        BaseUri = "http://localhost:" + port + "/";
        listener.Prefixes.Add(BaseUri);
        listener.Start();
        accept = new Thread(Accept);
        accept.IsBackground = true;
        accept.Start();
    }

    // FAKE-BLOB-OWN-THREAD-1 (review): the thread that takes the requests
    // and each answer thread, so Dispose can wait for them, and a test can
    // see that none runs after it.
    readonly Thread accept;
    readonly List<Thread> answers = new List<Thread>();
    bool disposing;
    public int ThreadsAlive
    {
        get
        {
            lock (answers)
            {
                int n = accept.IsAlive ? 1 : 0;
                foreach (var a in answers) { if (a.IsAlive) { n++; } }
                return n;
            }
        }
    }

    // FAKE-BLOB-OWN-THREAD-1: how many requests were answered on a
    // thread-pool thread (0 while every answer has a dedicated thread), and
    // how many answers run now.
    public int PoolAnswers;
    public int Answering;
    // Set by Dispose: the wait of each answer (LatencyMs, TrickleMs) ends at
    // once, so no thread is left waiting after the service is gone.
    readonly ManualResetEventSlim stopped = new ManualResetEventSlim(false);
    // For a test: when set, each answer waits for it (Dispose does not end
    // this wait); Disposing is set as Dispose starts.
    public ManualResetEventSlim Gate;
    public readonly ManualResetEventSlim Disposing = new ManualResetEventSlim(false);
    // Set when an answer waits at the Gate, and when Dispose starts to wait for its threads.
    public readonly ManualResetEventSlim AtGate = new ManualResetEventSlim(false);
    public readonly ManualResetEventSlim Joining = new ManualResetEventSlim(false);

    // STORE-OVERLAP-HOLD-1: a meeting, so a test proves that requests were in
    // flight together without a short hold. Before, a test set LatencyMs to
    // 20 to 40 ms and read MaxInFlight: on a cold runner a read that started
    // more than that after the others found them answered, and parallel code
    // read as serial. Now, when MeetCount is above 0, each request whose
    // PathAndQuery matches MeetPattern (null: every request) waits before its
    // answer until MeetCount such requests are in flight together. Then Met
    // is true, every waiting request goes on, and every later one answers at
    // once (one meeting only). A wait that reaches MeetLimitMs sets
    // MeetTimedOut and ends the meeting, so a product that sends one request
    // after another fails in MeetLimitMs, not in MeetLimitMs for each
    // request. 15 s is below the 20 s attempt limit of the service's store
    // requests. Dispose ends every wait; ResetCounts clears Met and
    // MeetTimedOut for the next meeting.
    public int MeetCount { get; set; }
    public string MeetPattern { get; set; }
    public int MeetLimitMs { get; set; }
    public bool Met { get; private set; }
    public bool MeetTimedOut { get; private set; }
    // Set when a request waits at the meeting.
    public readonly ManualResetEventSlim AtMeet = new ManualResetEventSlim(false);
    readonly object meetLock = new object();
    readonly ManualResetEventSlim meetOver = new ManualResetEventSlim(false);
    int meetIn;
    // How many matching requests are in the meeting count now (in flight,
    // not yet released), so a test can wait for a group without a sleep.
    public int MeetIn { get { lock (meetLock) { return meetIn; } } }

    // Waits at the meeting when this request takes part in it. Returns true
    // when the request is counted in meetIn (its release takes it out).
    bool Meet(string pathAndQuery)
    {
        if (MeetCount <= 0) { return false; }
        string pattern = MeetPattern;
        if (pattern != null && !System.Text.RegularExpressions.Regex.IsMatch(pathAndQuery, pattern)) { return false; }
        // Read before AtMeet is set: a test that changes MeetLimitMs once a
        // request waits does not change the limit of that request.
        int limit = MeetLimitMs;
        bool wait;
        lock (meetLock)
        {
            meetIn++;
            if (!Met && !MeetTimedOut && meetIn >= MeetCount) { Met = true; meetOver.Set(); }
            wait = !Met && !MeetTimedOut;
        }
        if (wait)
        {
            AtMeet.Set();
            int at = WaitHandle.WaitAny(new WaitHandle[] { meetOver.WaitHandle, stopped.WaitHandle }, limit);
            if (at == WaitHandle.WaitTimeout)
            {
                lock (meetLock) { if (!Met) { MeetTimedOut = true; meetOver.Set(); } }
            }
        }
        return true;
    }

    // Call it only when no request is in flight: it clears the counts and the
    // meeting flags, not the meeting count of requests still in flight (a
    // reset count would go below 0 when they are released), and a request
    // that waits at a meeting goes on waiting.
    public void ResetCounts()
    {
        lock (meetLock) { Met = false; MeetTimedOut = false; meetOver.Reset(); AtMeet.Reset(); }
        lock (gate) { MaxInFlight = 0; Requests = 0; PoolAnswers = 0; }
        string ignored;
        while (Log.TryDequeue(out ignored)) { }
        Connections.Clear();
        VmfFakeBlobRequest dropped;
        while (Captured.TryDequeue(out dropped)) { }
    }

    // FAKE-BLOB-OWN-THREAD-1: the requests are taken (GetContext) and
    // answered on dedicated threads, with calls and waits that block, never
    // on the .NET thread pool. Before, the accept loop awaited
    // GetContextAsync and each answer was Task.Run with Task.Delay: each
    // needed a free thread-pool thread, so on a busy runner the headers came
    // late and a store limit test counted that time (the header limit of
    // StoreRequestTimeout.Tests.ps1 was raised from 0.3 to 1.5 to 3 s after
    // CI failures). On Windows, HttpListener (http.sys) takes and sends on
    // the thread that calls it: FakeBlobService.Tests.ps1 holds every thread
    // of the pool and the answers still come.
    //
    // An exception that no catch takes on a thread of its own ends the whole
    // process (a task kept it). So the accept loop and each answer catch
    // every error: a client that resets its connection in the middle of a
    // body made the read of the body throw, and ended the test process.
    void Accept()
    {
        try
        {
            while (listener.IsListening)
            {
                HttpListenerContext c;
                try { c = listener.GetContext(); }
                catch { return; }
                lock (answers)
                {
                    // A request taken while Dispose runs gets no thread:
                    // Dispose waits only for the threads it can see.
                    if (disposing) { try { c.Response.Abort(); } catch { } return; }
                    answers.RemoveAll(a => !a.IsAlive);
                    var t = new Thread(() => Handle(c));
                    t.IsBackground = true;
                    // Counted before the thread starts, so 0 means no answer is
                    // waiting to start.
                    Interlocked.Increment(ref Answering);
                    answers.Add(t);
                    t.Start();
                }
            }
        }
        catch { }
    }

    void Handle(HttpListenerContext c)
    {
        try { Answer(c); }
        catch { try { c.Response.Abort(); } catch { } }
        finally { Interlocked.Decrement(ref Answering); }
    }

    void Answer(HttpListenerContext c)
    {
        if (Thread.CurrentThread.IsThreadPoolThread) { Interlocked.Increment(ref PoolAnswers); }
        int now = Interlocked.Increment(ref inFlight);
        // A request stops counting BEFORE its answer is sent: once the answer
        // is on its way the client may send the next one, and counting both
        // would report one more in flight than the client ever had.
        int released = 0;
        bool met = false;
        Action release = () =>
        {
            if (Interlocked.Exchange(ref released, 1) == 0)
            {
                Interlocked.Decrement(ref inFlight);
                if (met) { lock (meetLock) { meetIn--; } }
            }
        };
        try
        {
            Interlocked.Increment(ref Requests);
            Connections.AddOrUpdate(c.Request.RemoteEndPoint.ToString(), 1, (k, v) => v + 1);
            var seen = new VmfFakeBlobRequest { Method = c.Request.HttpMethod, PathAndQuery = c.Request.Url.PathAndQuery };
            foreach (string k in c.Request.Headers.AllKeys) { seen.Headers[k] = c.Request.Headers[k]; }
            // A client that resets its connection in the middle of the body
            // makes this read throw: the catch below aborts the answer.
            if (c.Request.HasEntityBody)
            {
                using (var ms = new MemoryStream()) { c.Request.InputStream.CopyTo(ms); seen.Body = ms.ToArray(); }
            }
            Captured.Enqueue(seen);
            lock (gate) { if (now > MaxInFlight) { MaxInFlight = now; } }
            // A test holds the answer here, past the start of Dispose, to see
            // that Dispose waits for it. At most 30 s.
            var held = Gate;
            if (held != null) { AtGate.Set(); held.Wait(30000); }
            met = Meet(c.Request.Url.PathAndQuery);
            if (LatencyMs > 0) { stopped.Wait(LatencyMs); }
            Log.Enqueue(c.Request.HttpMethod + " " + c.Request.Url.PathAndQuery);
            string path = Uri.UnescapeDataString(c.Request.Url.AbsolutePath.TrimStart('/'));
            int slash = path.IndexOf('/');
            string blob = slash < 0 ? "" : path.Substring(slash + 1);
            if (RequireToken != null && c.Request.Headers["Authorization"] != RequireToken)
            {
                release();
                c.Response.StatusCode = 403;
                c.Response.Close();
                return;
            }
            int fails;
            if (blob.Length > 0 && FailFirst.TryGetValue(blob, out fails) && fails > 0)
            {
                FailFirst[blob] = fails - 1;
                release();
                c.Response.StatusCode = 503;
                c.Response.Close();
                return;
            }
            byte[] body = null;
            if (c.Request.QueryString["comp"] == "list") { body = Encoding.UTF8.GetBytes(List(c.Request.QueryString["prefix"] ?? "", c.Request.QueryString["delimiter"])); }
            else
            {
                string file = Path.Combine(Root, blob.Replace('/', Path.DirectorySeparatorChar));
                if (blob.Length > 0 && File.Exists(file)) { body = File.ReadAllBytes(file); }
            }
            release();
            if (c.Request.HttpMethod == "HEAD")
            {
                // A HEAD answer has headers and no body, as Azure gives it.
                c.Response.StatusCode = body == null ? 404 : 200;
                c.Response.Close();
                return;
            }
            if (body == null)
            {
                // Azure answers a missing blob with an XML error body, not an
                // empty one - a reader that took the body as the document fails.
                byte[] err = Encoding.UTF8.GetBytes("<?xml version=\"1.0\" encoding=\"utf-8\"?><Error><Code>BlobNotFound</Code><Message>The specified blob does not exist.</Message></Error>");
                c.Response.StatusCode = 404;
                c.Response.ContentLength64 = err.Length;
                c.Response.OutputStream.Write(err, 0, err.Length);
            }
            else
            {
                c.Response.StatusCode = 200;
                c.Response.ContentType = "application/octet-stream";
                c.Response.AddHeader("ETag", "\"0x" + body.Length.ToString("X") + "\"");
                c.Response.ContentLength64 = body.Length;
                if (TrickleMs > 0 && c.Request.HttpMethod == "GET" && body.Length > 1)
                {
                    for (int at = 0; at < body.Length; at++)
                    {
                        if (at > 0) { stopped.Wait(TrickleMs); }
                        c.Response.OutputStream.Write(body, at, 1);
                        c.Response.OutputStream.Flush();
                    }
                }
                else { c.Response.OutputStream.Write(body, 0, body.Length); }
            }
            c.Response.Close();
        }
        catch { try { c.Response.Abort(); } catch { } }
        finally { release(); }
    }

    string List(string prefix, string delimiter)
    {
        var blobs = new SortedSet<string>(StringComparer.Ordinal);
        var prefixes = new SortedSet<string>(StringComparer.Ordinal);
        if (Directory.Exists(Root))
        {
            foreach (var f in Directory.EnumerateFiles(Root, "*", SearchOption.AllDirectories))
            {
                string rel = Path.GetRelativePath(Root, f).Replace(Path.DirectorySeparatorChar, '/');
                if (!rel.StartsWith(prefix, StringComparison.Ordinal)) { continue; }
                string rest = rel.Substring(prefix.Length);
                int cut = delimiter == "/" ? rest.IndexOf('/') : -1;
                if (cut >= 0) { prefixes.Add(prefix + rest.Substring(0, cut + 1)); } else { blobs.Add(rel); }
            }
        }
        var sb = new StringBuilder("<?xml version=\"1.0\" encoding=\"utf-8\"?><EnumerationResults><Blobs>");
        foreach (var b in blobs) { sb.Append("<Blob><Name>").Append(WebUtility.HtmlEncode(b)).Append("</Name></Blob>"); }
        foreach (var p in prefixes) { sb.Append("<BlobPrefix><Name>").Append(WebUtility.HtmlEncode(p)).Append("</Name></BlobPrefix>"); }
        sb.Append("</Blobs><NextMarker /></EnumerationResults>");
        return sb.ToString();
    }

    // Ends the waits of the answers, stops the listener, then waits at most
    // 10 s in all for the thread that takes the requests and for each answer
    // thread (ThreadsAlive is 0 after it, unless a thread is stuck).
    public void Dispose()
    {
        stopped.Set();
        Disposing.Set();
        lock (answers) { disposing = true; }
        try { listener.Stop(); listener.Close(); } catch { }
        var clock = System.Diagnostics.Stopwatch.StartNew();
        Joining.Set();
        accept.Join(Math.Max(0, 10000 - (int)clock.ElapsedMilliseconds));
        Thread[] left;
        lock (answers) { left = answers.ToArray(); }
        foreach (var a in left) { a.Join(Math.Max(0, 10000 - (int)clock.ElapsedMilliseconds)); }
    }
}

public class VmfFakeBlobRequest
{
    public string Method;
    public string PathAndQuery;
    public Dictionary<string, string> Headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    public byte[] Body = new byte[0];
}
'@
}
if (-not ([VmfFakeBlobService].GetField('PoolAnswers')) -or -not ([VmfFakeBlobService].GetProperty('MeetCount'))) {
    throw 'An older VmfFakeBlobService type is loaded in this process: the one in tests/unit/_FakeBlobService.ps1 is the only one.'
}