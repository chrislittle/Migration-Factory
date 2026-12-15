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
