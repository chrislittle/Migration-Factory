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
    It 'a backlog in the pool delays the control as it delays the request, and a limit far past it still fails' -Tag 'TimeBound' {
        # 2.5 s limits. The backlog comes at 2.2 s and holds every worker
        # thread until 3.7 s: 1.2 s past the limit. A control timer that fired
        # in its timer pass, not in the queue, fired at once: worker threads come
        # free each 50 ms, and the pass runs on one. MEASURED with such a
        # control and a backlog to 3.6 s, 3 runs of 3: it fired at 2.52 to
        # 2.58 s, and the request ended 1.04 to 1.10 s after it.
        # A wrong limit of 7 s ends about 3.3 s after the control, past the
        # 1 s slack. LIMIT-WATCH-START-1: it was 5 s, twice the limit, and
        # ended only about 1.3 s after a control that fired when the backlog
        # emptied at 3.7 s, so a backlog that emptied 0.4 s late let the
        # wrong limit pass and failed this test with nothing broken. A
        # backlog delays the control, so while it lasts the bound admits more
        # than the 1 s slack past the limit: the requests of the other tests
        # run with no backlog the test makes.
        # Each timer starts 60 ms after the one before, so each control is the
        # only timer of its timer pass: the pass fires its first timer at once,
        # and a control that does not queue a work item would fire at 2.5 s.
        $watch = [VmfLimitWatch]::new(2500)
        [System.Threading.Thread]::Sleep(60)
        $double = [VmfLimitWatch]::new(2500)
        [System.Threading.Thread]::Sleep(60)
        $right = [VmfLimitTestRequest]::new($watch.Started, 2500)
        $twice = [VmfLimitTestRequest]::new($double.Started, 7000)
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
        # LIMIT-WATCH-START-1: a fixed end of 0.1 s, not the clock: an end
        # read from the clock passed the limit of 0.25 s when the runner
        # stalled for 0.25 s after the watch started, and the refusal failed.
        $watch = [VmfLimitWatch]::new(300)
        try {
            $ended = 0.1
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

# LIMIT-WATCH-START-1: a control watch made before the set-up of a call
# (InModuleScope, a Pester mock, a thread job) starts early, and an end read
# after Should or a mock adds their time: each counts against the 1 s slack.
# Measure-VmfBoundedCall makes the watch as the call starts and reads the end
# as it ends.
Describe 'LIMIT-WATCH-START-1: the control watch times only the bounded call' {
    It 'the watch starts as the call starts, and the end is read as the call ends' -Tag 'TimeBound' {
        # LIMIT-WATCH-START-1 review: an order is checked exactly, and a gap
        # by its smallest value over 5 calls, on the error path and on the
        # success path. A stall of the runner can make one gap long, not the
        # smallest of five; a step of 0.6 s added between the watch and the
        # call, or between the call and the read of the end, makes every gap
        # long. The call stamps the clock when it starts and when it ends,
        # and the stamps are put on the watch's clock (Started).
        $freq = [double][System.Diagnostics.Stopwatch]::Frequency
        $gapsIn = [System.Collections.Generic.List[double]]::new()
        $gapsOut = [System.Collections.Generic.List[double]]::new()
        foreach ($i in 1..10) {
            $fails = $i -le 5
            $global:LwIn = $null; $global:LwOut = $null
            $r = Measure-VmfBoundedCall -LimitMs 5000 -Bounded {
                $global:LwIn = [System.Diagnostics.Stopwatch]::GetTimestamp()
                [System.Threading.Thread]::Sleep(50)
                $global:LwOut = [System.Diagnostics.Stopwatch]::GetTimestamp()
                if ($fails) { throw 'refused at the limit' }
                'done'
            }
            try {
                if ($fails) { $r.Error.Exception.Message | Should -Be 'refused at the limit'; $r.Output | Should -BeNullOrEmpty }
                else { $r.Error | Should -BeNullOrEmpty; $r.Output | Should -Be 'done' }
                $in = ($global:LwIn - $r.Watch.Started) / $freq
                $out = ($global:LwOut - $r.Watch.Started) / $freq
                $in | Should -BeGreaterOrEqual 0 -Because 'the watch is made before the call starts'
                # Ended is on the watch's own clock, which starts after Started
                # (the next initializer), so Ended is not compared with a
                # stamp from Started. The watch's clock starts before the call
                # and the end is read after it, so Ended is at least the time
                # the call took, read between two stamps of one clock.
                $r.Ended | Should -BeGreaterOrEqual (($global:LwOut - $global:LwIn) / $freq) -Because 'the end is read after the call ended, not before it'
                $gapsIn.Add($in)
                $gapsOut.Add($r.Ended - $out)
            }
            finally { $r.Watch.Dispose() }
        }
        Remove-Variable -Name LwIn, LwOut -Scope Global -ErrorAction SilentlyContinue
        $errorIn = ($gapsIn[0..4] | Measure-Object -Minimum).Minimum
        $errorOut = ($gapsOut[0..4] | Measure-Object -Minimum).Minimum
        $okIn = ($gapsIn[5..9] | Measure-Object -Minimum).Minimum
        $okOut = ($gapsOut[5..9] | Measure-Object -Minimum).Minimum
        $errorIn | Should -BeLessThan 0.3 -Because "the call starts as the watch is made (error path; each gap $($gapsIn[0..4] -join ', ') s)"
        $okIn | Should -BeLessThan 0.3 -Because "the call starts as the watch is made (success path; each gap $($gapsIn[5..9] -join ', ') s)"
        $errorOut | Should -BeLessThan 0.3 -Because "the end is read as the call throws (each gap $($gapsOut[0..4] -join ', ') s)"
        $okOut | Should -BeLessThan 0.3 -Because "the end is read as the call returns (each gap $($gapsOut[5..9] -join ', ') s)"
    }

    It 'an object the call writes whole stays whole: a byte[] written with a comma, in the record and with -Rethrow' {
        $list = [System.Collections.Generic.List[object]]::new()
        try {
            $r = Measure-VmfBoundedCall -LimitMs 100 -Bounded { , [byte[]](1, 2, 3) }
            $list.Add($r)
            $r.Output.GetType().FullName | Should -Be 'System.Byte[]'
            $out = Measure-VmfBoundedCall -LimitMs 100 -Record $list -Rethrow -Bounded { , [byte[]](4, 5, 6) }
            $out.GetType().FullName | Should -Be 'System.Byte[]' -Because 'a pass-through mock of Read-VmfStorageHttpBytes gives its caller the byte[] it read'
            @($out) | Should -Be @(4, 5, 6)
            $list[1].Output.GetType().FullName | Should -Be 'System.Byte[]'
            $two = @(Measure-VmfBoundedCall -LimitMs 100 -Record $list -Rethrow -Bounded { , [byte[]](7); , [byte[]](8, 9) })
            $two.Count | Should -Be 2 -Because 'two objects written stay two objects'
            $two[1].GetType().FullName | Should -Be 'System.Byte[]'
        }
        finally { foreach ($x in $list) { $x.Watch.Dispose() } }
    }

    It '-Note adds the fields it gives to the record, read after the call, also when the call throws' {
        $list = [System.Collections.Generic.List[object]]::new()
        try {
            $handOff = @{ Response = $false }
            { Measure-VmfBoundedCall -LimitMs 100 -Record $list -Rethrow -Note { @{ TimeoutMs = 400; HandedOff = $handOff.Response } } -Bounded { $handOff.Response = $true; throw 'given up' } } |
                Should -Throw 'given up'
            $list.Count | Should -Be 1
            $list[0].TimeoutMs | Should -Be 400
            $list[0].HandedOff | Should -BeTrue -Because 'the note is read after the call set it'
            $r = Measure-VmfBoundedCall -LimitMs 100 -Note { @{ Kind = 'ok' } } -Bounded { 'y' }
            $list.Add($r)
            $r.Kind | Should -Be 'ok'
        }
        finally { foreach ($x in $list) { $x.Watch.Dispose() } }
    }
    It 'a call that ends with no error gives its output and no error, and its record goes in the list' {
        $list = [System.Collections.Generic.List[object]]::new()
        $r = Measure-VmfBoundedCall -LimitMs 100 -Record $list -Bounded { 'a'; 'b' }
        try {
            $r.Error | Should -BeNullOrEmpty
            @($r.Output) | Should -Be @('a', 'b')
            $r.Ended | Should -BeGreaterOrEqual 0
            $list.Count | Should -Be 1
            [object]::ReferenceEquals($list[0], $r) | Should -BeTrue
        }
        finally { $r.Watch.Dispose() }
    }

    It 'with -Rethrow the output and the error go on to the caller, and each record goes in the list' {
        $list = [System.Collections.Generic.List[object]]::new()
        try {
            { Measure-VmfBoundedCall -LimitMs 100 -Record $list -Rethrow -Bounded { throw 'x9 refused' } } | Should -Throw 'x9 refused'
            $list.Count | Should -Be 1 -Because 'the record is kept before the error goes on'
            $list[0].Error.Exception.Message | Should -Be 'x9 refused'
            $out = Measure-VmfBoundedCall -LimitMs 100 -Record $list -Rethrow -Bounded { 'y'; 'z' }
            @($out) | Should -Be @('y', 'z') -Because 'with -Rethrow the call gives its own output, as a pass-through mock must'
            $list.Count | Should -Be 2
            @($list[1].Output) | Should -Be @('y', 'z')
        }
        finally { foreach ($x in $list) { $x.Watch.Dispose() } }
    }

    It 'with -Rethrow and no -Record it is refused, as nothing would dispose the watch' {
        { Measure-VmfBoundedCall -LimitMs 100 -Rethrow -Bounded { 'y' } } | Should -Throw '*-Record*'
    }

    It 'the call sees the variables of the scope that called it, and the functions of a module it runs in' {
        $null = New-Module -Name VmfLwScopeProbe -ScriptBlock { function Get-LwPrivate { 'private' }; Export-ModuleMember -Function @() } | Import-Module -PassThru
        try {
            $r = InModuleScope VmfLwScopeProbe -Parameters @{ q = 7 } { Measure-VmfBoundedCall -LimitMs 100 -Bounded { "$(Get-LwPrivate) $q" } }
            try { $r.Error | Should -BeNullOrEmpty; $r.Output | Should -Be 'private 7' } finally { $r.Watch.Dispose() }
            # The names a pass-through mock uses (StoreRequestTimeout: $call,
            # $TimeoutMs) reach the call; no name of the helper hides them.
            $r = & { $call = @{ Text = 'z1' }; $TimeoutMs = 42; $Record = 'r1'; $Output = 'o1'; Measure-VmfBoundedCall -LimitMs 100 -Bounded { "$($call.Text) $TimeoutMs $Record $Output" } }
            try { $r.Error | Should -BeNullOrEmpty; $r.Output | Should -Be 'z1 42 r1 o1' } finally { $r.Watch.Dispose() }
        }
        finally { Remove-Module VmfLwScopeProbe -Force -ErrorAction SilentlyContinue }
    }
}

# LIMIT-WATCH-START-1: a thread job that a limit test waits on must have
# started, or the test bounds something else: a test server whose job starts
# after the limit makes the body test time out on its headers, and still pass.
Describe 'LIMIT-WATCH-START-1: a thread job that has not started fails the test' {
    BeforeAll {
        if (-not ('VmfLwNeverStartedJob' -as [type])) {
            Add-Type -TypeDefinition @"
using System.Management.Automation;
public sealed class VmfLwNeverStartedJob : Job
{
    public VmfLwNeverStartedJob() : base("x", "never started") { }
    public override string StatusMessage { get { return ""; } }
    public override bool HasMoreData { get { return false; } }
    public override string Location { get { return "here"; } }
    public override void StopJob() { }
}
"@
        }
    }

    It 'a job whose ready signal is not set in the limit is removed, and the test fails with its name' {
        $ready = [System.Threading.ManualResetEventSlim]::new($false)
        $j = Start-ThreadJob -ScriptBlock { foreach ($i in 1..1500) { [System.Threading.Thread]::Sleep(20) } }
        try {
            { Wait-VmfThreadJobStarted -Job $j -Ready $ready -LimitMs 200 -What 'the test server' } | Should -Throw 'the test server did not start in 0.2 s*'
            @(Get-Job -Id $j.Id -ErrorAction SilentlyContinue).Count | Should -Be 0 -Because 'a job that did not start is removed'
        }
        finally { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue; $ready.Dispose() }
    }

    It 'a job whose ready signal is set is given back' {
        $ready = [System.Threading.ManualResetEventSlim]::new($false)
        $j = Start-ThreadJob -ArgumentList $ready -ScriptBlock { param($ready) $ready.Set() }
        try {
            $got = Wait-VmfThreadJobStarted -Job $j -Ready $ready -LimitMs 30000 -What 'the test server'
            [object]::ReferenceEquals($got, $j) | Should -BeTrue
        }
        finally { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue; $ready.Dispose() }
    }

    It 'with no ready signal, a job still NotStarted at the limit fails the test, and a job that runs is given back' {
        $still = [VmfLwNeverStartedJob]::new()
        $still.JobStateInfo.State | Should -Be 'NotStarted'
        { Wait-VmfThreadJobStarted -Job $still -LimitMs 200 -What 'the hung job' } | Should -Throw 'the hung job did not start in 0.2 s*'
        $j = Start-ThreadJob -ScriptBlock { foreach ($i in 1..1500) { [System.Threading.Thread]::Sleep(20) } }
        try {
            $got = Wait-VmfThreadJobStarted -Job $j -LimitMs 30000 -What 'the hung job'
            $got.State | Should -Not -Be 'NotStarted'
        }
        finally { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue }
    }
}
