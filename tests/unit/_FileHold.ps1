# FILE-HOLD-SIGNAL-1: hold a file open from another thread until the test lets
# go, for the tests of the file store's wait for a held file. Dot-source it,
# then:
#
#   Mock -ModuleName VmMigrationFactory Wait-VmfFileRetry { Step-VmfFileHold; [System.Threading.Thread]::Sleep(25) }
#   $hold = Start-VmfFileHold -Path $file -Share 'Read' -Access 'Read' -ReleaseAfterTries 1
#   ... the store call ...
#   Stop-VmfFileHold -Hold $hold
#   $hold.ReleasedBy | Should -Be 'store'
#
# WHY. The holders this replaces held the file for a fixed time that started
# when the holder opened it, before the caller saw the flag file and entered
# InModuleScope. On a slow computer the hold could end before the store call
# started, so a test of "the store waits for a held file" passed with no wait
# at all. And a holder that never started was not reported: the caller waited
# for its flag file, then went on, and tested nothing.
#
# So:
# - Start-VmfFileHold returns only when the file IS held, and throws when the
#   holder could not open it or did not hold it within its start limit. The
#   hold is in the cleanup list from before its thread starts, so a holder
#   that a failed start could not join is still let go and waited for.
# - The hold ends on a signal: Stop-VmfFileHold, or Step-VmfFileHold, which
#   the test's stand-in for the store's pause between tries (Wait-VmfFileRetry)
#   calls. A pause comes after a try that met a held file. Step-VmfFileHold
#   steps every hold on every pause, the 50 ms pause of the lock take too, so a
#   release by the store proves that the store met THIS hold only where the
#   held file is the only cause of a pause, as in the tests that use it. When
#   Step lets go, it waits for the holder to close the file before the store
#   tries again, so the next try does not depend on how soon that thread runs.
# - Each hold has an outer limit (60 s) counted from when its thread is made:
#   the wait for the open (the test seam) and the hold both end there, so a
#   test that never lets go cannot keep a file held for ever. The test seam's
#   close ends at that limit too, and Clear-VmfFileHolds lets it close at once.
#   Stop-VmfFileHold throws when the hold ended at that limit, not on the
#   signal, and when the holder did not close the file within its own limit.
#   A FileStream open that blocks inside Windows cannot be ended from another
#   thread; the thread is a background thread, so it does not keep the test
#   process alive.
#
# Test seams, for the helper's own tests only: TestBlockOpen makes the thread
# wait before the open until the hold is let go (or LetOpen), and
# TestBlockClose makes it wait before the close until LetClose. They put the
# holder in a state a slow computer could reach, with no time in the test.
#
# C#, on a dedicated thread: a thread job queues behind the thread job
# throttle and can stay NotStarted, and a script block needs a runspace.
if (-not ('VmfFileHold' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;

public sealed class VmfFileHold
{
    readonly ManualResetEventSlim held = new ManualResetEventSlim(false);
    readonly ManualResetEventSlim release = new ManualResetEventSlim(false);
    readonly ManualResetEventSlim ended = new ManualResetEventSlim(false);
    readonly ManualResetEventSlim openGate;
    readonly ManualResetEventSlim closeGate;
    readonly Stopwatch sinceMade = Stopwatch.StartNew();
    readonly Stopwatch sinceFirstTry = new Stopwatch();
    readonly object gate = new object();
    readonly FileShare share;
    readonly FileAccess access;
    readonly int limitMs;
    Thread thread;

    public readonly string Path;
    public int ReleaseAfterTries;
    public int ReleaseAfterMilliseconds;
    public volatile Exception OpenError;
    public volatile bool EndedAtLimit;
    public int Tries;
    public int TriesAtRelease = -1;
    public long ReleasedAfterMilliseconds = -1;
    public long HoldWaitMilliseconds = -1;
    public long EndedAfterMilliseconds = -1;
    public string ReleasedBy = "";

    public VmfFileHold(string path, FileShare share, FileAccess access, int limitMs, bool testBlockOpen, bool testBlockClose)
    {
        Path = path; this.share = share; this.access = access; this.limitMs = limitMs;
        openGate = new ManualResetEventSlim(!testBlockOpen);
        closeGate = new ManualResetEventSlim(!testBlockClose);
    }

    // Separate from the constructor, so the caller can list the hold for
    // cleanup before its thread exists.
    public void Begin()
    {
        thread = new Thread(Run);
        thread.IsBackground = true;
        thread.Name = "vmf-file-hold";
        thread.Start();
    }

    int Remaining()
    {
        long left = limitMs - sinceMade.ElapsedMilliseconds;
        return left > 0 ? (int)left : 0;
    }

    void Run()
    {
        FileStream fs = null;
        try
        {
            if (!openGate.Wait(Remaining())) { EndedAtLimit = true; return; }
            try { fs = new FileStream(Path, FileMode.Open, access, share); }
            catch (Exception e) { OpenError = e; return; }
            // Record the limit of the hold BEFORE the signal that the file is
            // held: WaitHeld wakes on that signal, and a test that reads the
            // limit then must read the limit the hold waits with, never the
            // initial -1. The wait uses the same recorded value.
            int holdMs = Remaining();
            HoldWaitMilliseconds = holdMs;
            held.Set();
            EndedAtLimit = !release.Wait(holdMs);
            // The test seam's close waits for LetClose, or the outer limit.
            closeGate.Wait(Remaining());
        }
        finally
        {
            if (fs != null) { fs.Dispose(); }
            EndedAfterMilliseconds = sinceMade.ElapsedMilliseconds;
            ended.Set();
        }
    }

    public bool WasHeld { get { return held.IsSet; } }
    public bool HasEnded { get { return ended.IsSet; } }

    // True when the file is held; false when the holder ended (it could not
    // open the file, or its outer limit came first) or did not hold it within
    // limitMs.
    public bool WaitHeld(int limitMs)
    {
        WaitHandle.WaitAny(new WaitHandle[] { held.WaitHandle, ended.WaitHandle }, limitMs);
        return held.IsSet;
    }

    // One pause of the store between two tries of a held file.
    public void Step()
    {
        lock (gate)
        {
            if (release.IsSet || !held.IsSet) { return; }
            Tries++;
            if (Tries == 1) { sinceFirstTry.Start(); }
            if (ReleaseAfterTries > 0 && Tries >= ReleaseAfterTries && sinceFirstTry.ElapsedMilliseconds >= ReleaseAfterMilliseconds)
            {
                Let("store", Tries, sinceFirstTry.ElapsedMilliseconds);
            }
        }
    }

    public void Release()
    {
        lock (gate)
        {
            if (!release.IsSet) { Let("test", Tries, sinceFirstTry.IsRunning ? sinceFirstTry.ElapsedMilliseconds : -1); }
        }
    }

    void Let(string by, int tries, long ms)
    {
        ReleasedBy = by; TriesAtRelease = tries; ReleasedAfterMilliseconds = ms;
        release.Set();
        openGate.Set();
    }

    public void LetOpen() { openGate.Set(); }
    public void LetClose() { closeGate.Set(); }

    public bool WaitEnded(int limitMs) { return ended.Wait(limitMs); }
}
"@
}

if (-not $global:VmfFileHolds) { $global:VmfFileHolds = [System.Collections.Generic.List[object]]::new() }

function global:Start-VmfFileHold {
    # Hold $Path from another thread; returns the hold once the file IS held.
    # ReleaseAfterTries 0: only Stop-VmfFileHold lets go. Otherwise the hold
    # lets go at the pause (Step-VmfFileHold) that reaches ReleaseAfterTries
    # tries AND ReleaseAfterMilliseconds since the first pause.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Share,
        [Parameter(Mandatory)][string]$Access,
        [int]$ReleaseAfterTries = 0,
        [int]$ReleaseAfterMilliseconds = 0,
        [int]$LimitMilliseconds = 60000,
        [int]$StartLimitMilliseconds = 20000,
        [int]$StopLimitMilliseconds = 20000,
        [switch]$TestBlockOpen,
        [switch]$TestBlockClose
    )
    $hold = [VmfFileHold]::new($Path, [System.IO.FileShare]$Share, [System.IO.FileAccess]$Access, $LimitMilliseconds, [bool]$TestBlockOpen, [bool]$TestBlockClose)
    $hold.ReleaseAfterTries = $ReleaseAfterTries
    $hold.ReleaseAfterMilliseconds = $ReleaseAfterMilliseconds
    # Listed before the thread starts: Clear-VmfFileHolds lets go of it and
    # waits for it whatever happens below.
    $global:VmfFileHolds.Add($hold)
    $hold.Begin()
    if (-not $hold.WaitHeld($StartLimitMilliseconds)) {
        # Let go at once if the holder opens the file later, and join it.
        $hold.Release()
        $joined = $hold.WaitEnded($StopLimitMilliseconds)
        if ($joined) { $null = $global:VmfFileHolds.Remove($hold) }
        if ($hold.OpenError) { throw "The holder could not open '$Path': $($hold.OpenError.Message)" }
        if ($hold.EndedAtLimit -and -not $hold.WasHeld) { throw "The holder did not open '$Path' within its outer limit of $LimitMilliseconds ms." }
        $still = if ($joined) { '' } else { " Its thread did not end within $StopLimitMilliseconds ms of the release, and stays in the cleanup list." }
        throw "The holder did not hold '$Path' within $StartLimitMilliseconds ms, so the test would test no wait.$still"
    }
    $hold
}

function global:Step-VmfFileHold {
    # Call from the stand-in for Wait-VmfFileRetry: one pause of the store.
    # When the pause lets go of a hold, wait for its holder to close the file,
    # so the store's next try finds it closed.
    param([int]$LimitMilliseconds = 20000)
    foreach ($hold in @($global:VmfFileHolds)) {
        $hold.Step()
        if ($hold.ReleasedBy -eq 'store' -and -not $hold.WaitEnded($LimitMilliseconds)) {
            throw "The holder of '$($hold.Path)' did not close it within $LimitMilliseconds ms of the release by the store."
        }
    }
}

function global:Stop-VmfFileHold {
    # Let go (if Step has not), and wait for the holder to close the file.
    param([Parameter(Mandatory)]$Hold, [int]$LimitMilliseconds = 20000)
    $Hold.Release()
    $ended = $Hold.WaitEnded($LimitMilliseconds)
    if ($ended) { $null = $global:VmfFileHolds.Remove($Hold) }
    if (-not $ended) { throw "The holder of '$($Hold.Path)' did not close it within $LimitMilliseconds ms of the release." }
    if ($Hold.EndedAtLimit) { throw "The hold of '$($Hold.Path)' ended at its outer limit, not on the signal of the test." }
}

function global:Clear-VmfFileHolds {
    # AfterEach: let go of every hold a test left, and wait for each to end.
    $left = @()
    foreach ($hold in @($global:VmfFileHolds)) {
        $hold.Release()
        $hold.LetClose()   # a hold of the test seam whose test failed before LetClose
        if ($hold.WaitEnded(20000)) { $null = $global:VmfFileHolds.Remove($hold) } else { $left += $hold.Path }
    }
    if ($left) { throw "These holders did not close their file within 20 s: $($left -join ', ')" }
}
