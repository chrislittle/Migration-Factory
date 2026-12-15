#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the control timer of the real-clock limit
# tests (tests/unit/_LimitWatch.ps1). These tests make a backlog in the .NET
# thread pool of this process, the cause of CI run 49114387770: a request whose
# cancellation waited in the pool's queue ended 1.22 s after a control timer
# that fired at once. The control now waits in the same queue.
#
# A stand-in request: a CancellationTokenSource of its limit, whose callback
# queues a work item that records when it ran. So its end waits in the queue
# of the pool, as the end of the request in CI run 49114387770 did when its
# timer was not the first of its timer pass (Timer.cs, FireNextTimers). Which
# timer of a pass is first is not fixed, so the stand-in takes the late case.
BeforeAll {
    . (Join-Path $PSScriptRoot '_LimitWatch.ps1')
    if (-not ('VmfLimitTestRequest' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Threading;

public sealed class VmfLimitTestRequest : IDisposable
{
    readonly CancellationTokenSource limit;
    readonly ManualResetEventSlim ended = new ManualResetEventSlim(false);
    double endedAt = -1;

    public VmfLimitTestRequest(long started, int limitMs)
    {
        limit = new CancellationTokenSource(limitMs);
        limit.Token.Register(() => ThreadPool.UnsafeQueueUserWorkItem(_ => { endedAt = VmfPoolBacklog.Since(started); ended.Set(); }, null));
    }

    public double EndedAt(int waitMs) { ended.Wait(waitMs); return endedAt; }
    public void Dispose() { limit.Dispose(); }
}

public static class VmfPoolBacklog
{
    // On a dedicated thread: at queueAt (seconds on the watch's clock), queue
    // count work items. Each holds a worker thread for 50 ms, or until
    // releaseAt when that is sooner, so the queue empties at releaseAt. Worker
    // threads come free each 50 ms, so a timer pass due in the backlog runs
    // at once (as in CI): only what it queues waits.
    public static double Since(long started) { return (Stopwatch.GetTimestamp() - started) / (double)Stopwatch.Frequency; }

    public static void At(long started, double queueAt, double releaseAt, int count)
    {
        var t = new Thread(() =>
        {
            double wait = queueAt - Since(started);
            if (wait > 0) { Thread.Sleep((int)Math.Ceiling(wait * 1000)); }
            for (int i = 0; i < count; i++)
            {
                ThreadPool.QueueUserWorkItem(_ =>
                {
                    double left = releaseAt - Since(started);
                    if (left > 0) { Thread.Sleep((int)Math.Ceiling(Math.Min(left, 0.05) * 1000)); }
                });
            }
        });
        t.IsBackground = true;
        t.Start();
    }
}
"@
    }
}

Describe 'CLOCK-LIMIT-TESTS-CONTROL-TIMER-1: the control timer waits in the queue of the pool' {
    It 'a backlog in the pool delays the control as it delays the request, and a limit twice its size still fails' -Tag 'TimeBound' {
        # 2.5 s limits. The backlog comes at 2.2 s and holds every worker
        # thread until 3.7 s: 1.2 s past the limit. A control timer that fired
        # in its timer pass, not in the queue, fired at once: worker threads come
        # free each 50 ms, and the pass runs on one. MEASURED with such a
        # control and a backlog to 3.6 s, 3 runs of 3: it fired at 2.52 to
        # 2.58 s, and the request ended 1.04 to 1.10 s after it.
        # A limit of 5 s ends 1.4 s after the control, past the 1 s slack.
        # Each timer starts 60 ms after the one before, so each control is the
        # only timer of its timer pass: the pass fires its first timer at once,
        # and a control that does not queue a work item would fire at 2.5 s.
        $watch = [VmfLimitWatch]::new(2500)
        [System.Threading.Thread]::Sleep(60)
        $double = [VmfLimitWatch]::new(2500)
        [System.Threading.Thread]::Sleep(60)
        $right = [VmfLimitTestRequest]::new($watch.Started, 2500)
        $twice = [VmfLimitTestRequest]::new($double.Started, 5000)
        try {
            [VmfPoolBacklog]::At($watch.Started, 2.2, 3.7, [math]::Max(4000, 200 * [System.Threading.ThreadPool]::ThreadCount))
            $ended = $right.EndedAt(30000)
            $endedTwice = $twice.EndedAt(30000)
            $ended | Should -BeGreaterThan 3.5 -Because 'the backlog held the request past its limit: else this test made no backlog and proves nothing'
            Assert-VmfEndedAtLimit -Watch $watch -Ended $ended
            $watch.FiredAt(0) | Should -BeGreaterThan 3.5 -Because 'the control waited in the same queue as the request'
            $watch.Report($ended) | Should -Match 'most work items waiting in the pool [1-9][0-9]* ' -Because 'the dedicated thread saw the backlog'
            { Assert-VmfEndedAtLimit -Watch $double -Ended $endedTwice } | Should -Throw '*at most 1 s after a control timer*'
        }
        finally { $right.Dispose(); $twice.Dispose(); $watch.Dispose(); $double.Dispose() }
    }

    It 'a request that ends before its limit fails' {
        $watch = [VmfLimitWatch]::new(300)
        try {
            $ended = $watch.Now
            { Assert-VmfEndedAtLimit -Watch $watch -Ended $ended } | Should -Throw '*does not end before its limit*'
            Assert-VmfEndedAtLimit -Watch $watch -Ended $ended -NotBefore 0
        }
        finally { $watch.Dispose() }
    }

    It 'the time past each control is summed over limits that ran one after another' {
        $a = [VmfLimitWatch]::new(200)
        $b = [VmfLimitWatch]::new(200)
        try {
            $firedA = $a.FiredAt(10000)
            $firedB = $b.FiredAt(10000)
            Assert-VmfEndedAtLimit -Watch $a, $b -Ended ($firedA + 0.6), $firedB
            { Assert-VmfEndedAtLimit -Watch $a, $b -Ended ($firedA + 0.6), ($firedB + 0.6) } | Should -Throw '*summed over its limits*'
        }
        finally { $a.Dispose(); $b.Dispose() }
    }

    It 'a watch with no time it ended is not a pass' {
        $watch = [VmfLimitWatch]::new(100)
        try {
            { Assert-VmfEndedAtLimit -Watch $watch, $watch -Ended 1 } | Should -Throw '*each watch has the time its request ended*'
        }
        finally { $watch.Dispose() }
    }
}
