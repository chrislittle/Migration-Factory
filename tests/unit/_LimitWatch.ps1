# CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the bound of a test that checks a time
# limit on the real clock. Dot-source it, then:
#
#   $watch = [VmfLimitWatch]::new(<the limit in ms>)   # just before the limit starts
#   ... the request ...
#   $ended = $watch.Now                                 # when it ended
#   Assert-VmfEndedAtLimit -Watch $watch -Ended $ended
#
# A fixed bound of N times the limit lets every limit up to N times its size
# through (STORE-TIMEOUT-TEST-MARGIN-1 to -4 made such bounds wider after each
# CI failure). So the bound is a control timer of the same limit, started
# beside the request: the request ends at or after the limit, and at most a
# short fixed time (1 s) after the control fired.
#
# WHY THE CONTROL QUEUES A WORK ITEM. A .NET timer pass fires the first due
# timer on its own thread and queues every other timer due in the same pass to
# the thread pool (dotnet/runtime, release/10.0,
# src/libraries/System.Private.CoreLib/src/System/Threading/Timer.cs,
# TimerQueue.FireNextTimers: "We fire the first timer on this thread; any
# other timers that need to be fired are queued to the ThreadPool"). With a
# backlog of work items in the pool, the control fired on time and the
# request's own cancellation waited in the queue: CI run 49114387770 ended a 2
# s request 1.22 s after the control, and a repro on a PC ended 4 of 4 runs
# 0.93 to 2.44 s late with a backlog, 0 of 27 without one. So the control's
# callback queues a work item, and the control counts as fired when that item
# runs: a backlog then delays both, and the bound holds for the right reason.
#
# A DEDICATED THREAD, which needs no worker thread, samples each 100 ms until
# Dispose: how late it woke (the runner stalled), the work items waiting
# (ThreadPool.PendingWorkItemCount) and the threads of the pool
# (ThreadPool.ThreadCount). The failure text reports the samples between the
# limit and the end. ThreadPool.GetAvailableThreads is not read: it counts
# against the pool's maximum (32767), so it read 32751 with 24 items waiting,
# and a "no free worker thread" check on it can never fire.
#
# C#, because a script block cannot run on a worker thread or a dedicated
# thread with no runspace.
if (-not ('VmfLimitWatch' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

public sealed class VmfLimitWatch : IDisposable
{
    readonly long started = Stopwatch.GetTimestamp();
    readonly Stopwatch clock = Stopwatch.StartNew();
    readonly CancellationTokenSource control;
    readonly ManualResetEventSlim fired = new ManualResetEventSlim(false);
    readonly List<double[]> samples = new List<double[]>();
    readonly Thread reader;
    readonly double limit;
    volatile bool stopping;
    double timerAt = -1;
    double firedAt = -1;

    public VmfLimitWatch(int limitMs)
    {
        limit = limitMs / 1000.0;
        control = new CancellationTokenSource(limitMs);
        control.Token.Register(() =>
        {
            timerAt = clock.Elapsed.TotalSeconds;
            ThreadPool.UnsafeQueueUserWorkItem(_ => { firedAt = clock.Elapsed.TotalSeconds; fired.Set(); }, null);
        });
        reader = new Thread(() =>
        {
            double planned = 0.1;
            while (!stopping)
            {
                double wait = planned - clock.Elapsed.TotalSeconds;
                if (wait > 0) { Thread.Sleep((int)Math.Ceiling(wait * 1000)); }
                double now = clock.Elapsed.TotalSeconds;
                long waiting = ThreadPool.PendingWorkItemCount;
                int threads = ThreadPool.ThreadCount;
                lock (samples) { samples.Add(new double[] { now, now - planned, waiting, threads }); }
                planned = now + 0.1;
            }
        });
        reader.IsBackground = true;
        reader.Start();
    }

    public double Limit { get { return limit; } }
    // Stopwatch.GetTimestamp() when the watch started: a test stand-in reads
    // the same clock from it.
    public long Started { get { return started; } }
    public double Now { get { return clock.Elapsed.TotalSeconds; } }
    // When the control's timer called back, before its work item ran. -1 when it did not.
    public double TimerAt { get { return timerAt; } }

    // Waits for the control's work item. -1 when it never ran.
    public double FiredAt(int waitMs)
    {
        fired.Wait(waitMs);
        return firedAt;
    }

    // The samples between the limit and the end of the request: the largest
    // late wake of the dedicated thread (the runner stalled), and the most
    // work items waiting in the pool, with its thread count then.
    public string Report(double ended)
    {
        int count = 0;
        double late = 0, lateAt = -1;
        double mostWaiting = 0, waitingAt = -1, threadsThen = 0;
        lock (samples)
        {
            foreach (var x in samples)
            {
                if (x[0] < limit || x[0] > ended) { continue; }
                count++;
                if (x[1] > late) { late = x[1]; lateAt = x[0]; }
                if (x[2] > mostWaiting) { mostWaiting = x[2]; waitingAt = x[0]; threadsThen = x[3]; }
            }
        }
        return string.Format(System.Globalization.CultureInfo.InvariantCulture,
            "limit {0:0.00} s; control timer called back at {1:0.00} s, its work item ran at {2:0.00} s; request ended at {3:0.00} s; {4} samples between the limit and the end; largest late wake of the dedicated thread {5:0.00} s (at {6:0.00} s); most work items waiting in the pool {7} (at {8:0.00} s, {9} threads)",
            limit, timerAt, firedAt, ended, count, late, lateAt, mostWaiting, waitingAt, threadsThen);
    }

    public void Dispose()
    {
        stopping = true;
        reader.Join(2000);
        control.Dispose();
    }
}
"@
}
if (-not ([VmfLimitWatch].GetProperty('TimerAt'))) {
    throw 'An older VmfLimitWatch type is loaded in this process: the one in tests/unit/_LimitWatch.ps1 is the only one.'
}

function global:Assert-VmfEndedAtLimit {
    <#
    .SYNOPSIS
        Each request ended at or after its limit (or -NotBefore), and the
        time each ended after its control fired, summed, is at most
        -SlackSeconds. One watch for each limit that ran one after another
        (each body read of a request), so a limit of twice its size fails
        when the limit is shorter than the slack, once per read.
    #>
    param(
        [Parameter(Mandatory)][object[]]$Watch,
        [Parameter(Mandatory)][double[]]$Ended,
        [Parameter()][double[]]$NotBefore,
        [Parameter()][double]$SlackSeconds = 1
    )
    $Watch.Count | Should -Be $Ended.Count -Because 'each watch has the time its request ended'
    $Watch.Count | Should -BeGreaterThan 0 -Because 'a bound with no request measures nothing'
    $late = 0.0
    $reports = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $Watch.Count; $i++) {
        $w = $Watch[$i]
        $firedAt = $w.FiredAt(60000)
        $report = $w.Report($Ended[$i])
        $reports.Add($report)
        $firedAt | Should -BeGreaterThan 0 -Because "the control timer fires ($report)"
        # 50 ms: the watch starts just before the request makes its own limit,
        # and a timer may fire up to a tick (15.6 ms on Windows) early.
        $floor = if ($PSBoundParameters.ContainsKey('NotBefore')) { $NotBefore[$i] } else { $w.Limit - 0.05 }
        $Ended[$i] | Should -BeGreaterOrEqual $floor -Because "the request does not end before its limit ($report)"
        $late += [math]::Max([double]0, [double]($Ended[$i] - $firedAt))
    }
    $late | Should -BeLessOrEqual $SlackSeconds -Because ("the request ends at most $SlackSeconds s after a control timer of the same limit, summed over its limits (" + ($reports -join ' | ') + ')')
}

function global:Measure-VmfBoundedCall {
    <#
    .SYNOPSIS
        LIMIT-WATCH-START-1: one bounded call beside a control watch that
        starts as the call starts, and the end read as the call ends. A watch
        made before InModuleScope, a mock or a thread job, or an end read
        after Should or a mock, adds their time to the time past the control.
        Call it where the call is made: inside InModuleScope, or inside a
        pass-through mock. The call runs in the scope that called this, so it
        sees that scope's variables, and a module's functions when it was
        written inside InModuleScope.
    .OUTPUTS
        @{ Watch; Ended; Error; Output } and the fields that -Note gives. The
        caller disposes Watch (after Assert-VmfEndedAtLimit). The error of the
        call is kept in Error, not thrown. Output is the one object the call
        wrote (a byte[] written with `, $bytes` stays one byte[]), or an array
        of the objects it wrote, or $null. With -Rethrow (a pass-through
        mock), the record goes only in -Record, each object the call wrote is
        written on as it was (one byte[] stays one byte[]), and the error of
        the call is thrown again.
    .PARAMETER Note
        Runs after the end is read, in the scope that called this, also when
        the call threw. The hashtable it gives is added to the record: for
        example @{ TimeoutMs = $TimeoutMs; HandedOff = $HandOff.Response } in a
        mock, read after the call set them.
    .EXAMPLE
        $r = InModuleScope VmMigrationFactory -Parameters @{ f = $file } {
            Measure-VmfBoundedCall -LimitMs 2000 -Bounded { Write-VmfTextDocumentIfVersion -Path $f ... }
        }
        try { $r.Error | Should -Not -BeNullOrEmpty; Assert-VmfEndedAtLimit -Watch $r.Watch -Ended $r.Ended }
        finally { $r.Watch.Dispose() }
    .EXAMPLE
        # A pass-through mock, one record for each attempt:
        Mock -ModuleName VmMigrationFactory Send-VmfStorageHttpRequest {
            $call = @{ Method = $Method; Uri = $Uri; TimeoutMs = $TimeoutMs }
            Measure-VmfBoundedCall -LimitMs $TimeoutMs -Record $global:Attempts -Rethrow -Bounded { & $global:RealSend @call }
        }
    .EXAMPLE
        # A pass-through mock whose record also keeps facts of the call:
        Mock -ModuleName VmMigrationFactory Read-VmfStorageHttpBytes {
            Measure-VmfBoundedCall -LimitMs $TimeoutMs -Record $global:Bodies -Rethrow `
                -Note { @{ TimeoutMs = $TimeoutMs; HandedOff = ($null -ne $HandOff -and $HandOff.Response -eq $true) } } `
                -Bounded { & $global:RealRead -Response $Response -TimeoutMs $TimeoutMs -HandOff $HandOff }
        }
    #>
    # The variables below are local to this function, and the call reads
    # names from the scope that called it (a mock reads $call, $TimeoutMs).
    # So each variable has a name no caller uses, and the parameters keep
    # short names as aliases: none hides a caller's variable.
    param(
        [Parameter(Mandatory)][Alias('LimitMs')][int]$VmfBcLimitMs,
        [Parameter(Mandatory)][Alias('Bounded')][scriptblock]$VmfBcBounded,
        [Parameter()][Alias('Record')][System.Collections.IList]$VmfBcRecord,
        [Parameter()][Alias('Rethrow')][switch]$VmfBcRethrow,
        [Parameter()][Alias('Note')][scriptblock]$VmfBcNote
    )
    if ($VmfBcRethrow -and -not $PSBoundParameters.ContainsKey('VmfBcRecord')) {
        throw 'Measure-VmfBoundedCall -Rethrow needs -Record: the test disposes each watch from that list.'
    }
    # Each object the call writes is kept as it came down the pipeline: an
    # assignment then a plain write would split a byte[] written as one
    # object (Read-VmfStorageHttpBytes writes `, $bytes`).
    $vmfBcItems = [System.Collections.Generic.List[object]]::new()
    $vmfBcError = $null
    $vmfBcWatch = [VmfLimitWatch]::new($VmfBcLimitMs)
    try {
        & $VmfBcBounded | ForEach-Object { $vmfBcItems.Add($_) }
        $vmfBcEnded = $vmfBcWatch.Now
    }
    catch {
        $vmfBcEnded = $vmfBcWatch.Now
        $vmfBcError = $_
    }
    $vmfBcOutput = switch ($vmfBcItems.Count) { 0 { $null } 1 { , $vmfBcItems[0] } default { , $vmfBcItems.ToArray() } }
    $vmfBcResult = [pscustomobject]@{ Watch = $vmfBcWatch; Ended = $vmfBcEnded; Error = $vmfBcError; Output = $vmfBcOutput }
    if ($PSBoundParameters.ContainsKey('VmfBcNote')) {
        $vmfBcFields = & $VmfBcNote
        foreach ($vmfBcKey in $vmfBcFields.Keys) { $vmfBcResult | Add-Member -NotePropertyName $vmfBcKey -NotePropertyValue $vmfBcFields[$vmfBcKey] }
    }
    if ($PSBoundParameters.ContainsKey('VmfBcRecord')) { $VmfBcRecord.Add($vmfBcResult) | Out-Null }
    if (-not $VmfBcRethrow) { return $vmfBcResult }
    if ($null -ne $vmfBcError) { throw $vmfBcError }
    foreach ($vmfBcItem in $vmfBcItems) { Write-Output -NoEnumerate $vmfBcItem }
}

function global:Wait-VmfThreadJobStarted {
    <#
    .SYNOPSIS
        LIMIT-WATCH-START-1: gives the thread job back when it has started,
        within -LimitMs. With -Ready, started means the job set that signal
        (put it where the job is ready, for example before a test server's
        accept loop); with none, the job's state is no longer NotStarted
        (Start-ThreadJob gives every job back NotStarted). A job that has not
        started in the limit is removed, and the test fails with -What: a
        test that goes on bounds something else, and can pass with nothing
        measured.
    #>
    param(
        [Parameter(Mandatory)][System.Management.Automation.Job]$Job,
        [Parameter()][System.Threading.ManualResetEventSlim]$Ready,
        [Parameter()][int]$LimitMs = 30000,
        [Parameter(Mandatory)][string]$What
    )
    if ($PSBoundParameters.ContainsKey('Ready')) {
        $started = $Ready.Wait($LimitMs)
    }
    else {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        while ($Job.JobStateInfo.State -eq 'NotStarted' -and $clock.ElapsedMilliseconds -lt $LimitMs) { [System.Threading.Thread]::Sleep(10) }
        $started = $Job.JobStateInfo.State -ne 'NotStarted'
    }
    if (-not $started) {
        Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
        throw ('{0} did not start in {1} s: the test cannot measure what it bounds.' -f $What, ($LimitMs / 1000).ToString([System.Globalization.CultureInfo]::InvariantCulture))
    }
    $Job
}
