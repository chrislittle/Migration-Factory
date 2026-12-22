<#
.SYNOPSIS
    CI-SPEED-3: run the Pester suite as several groups of test files at once.
.DESCRIPTION
    Pester 5 runs every test file one after another on one core. The suite is
    about 340 files, and most of the time goes on each file's own set-up, not
    on its tests - so on a machine with idle cores, groups of files in
    separate processes finish in a fraction of the time.

    Each group is its own PowerShell process with the pinned Pester loaded,
    so the groups share nothing in memory. The results are added up here:
    every failure is printed with its message, a file that could not even be
    read counts as a failure, and the exit code is 1 when anything failed.
    TEST-DISCOVERY-DROP-1: a file that throws while Pester reads it is a
    failure too, even when the tests found before the throw all passed - and
    so is any group whose run Pester itself calls Failed.

    The groups are balanced by how long each file took last time on this
    machine (kept in the temp folder), and by file size when there is no
    record yet. CI's shares are balanced on the measured times in the
    repository instead (tests/test-timings.json), the same on every runner.

    TIMING-TESTS-SWEEP-1: a test tagged TimeBound (a near bound on a real
    wait) does not run in those groups. When they have all ended, one more
    group runs only those tests, alone, so no other group takes the
    processors while they measure a time.

    TIMING-CHECKS-RETRY-ALONE-1: a file whose TimeBound test failed there runs
    again, once, in a group alone. If it passes, the run passes and the first
    failure is printed as a warning (in GitHub Actions also an annotation and
    a table in the job summary). If it fails again, the run fails. No other
    failure runs again.
.PARAMETER TestPath
    A folder of *.Tests.ps1 files, or one file. Default tests/unit.
.PARAMETER Groups
    How many processes at once. Default: half the logical processors, at
    least 1. On a person's PC at most 6, so the machine stays usable; on CI
    (GITHUB_ACTIONS set) at most 32, so a runner with more vCPUs runs more
    files at once (CI-FASTER-RUNNERS-1).
.PARAMETER Shard
    CI-SHARD-1: run only this share of the files, from 1 to ShardCount. CI
    runs each share as its own job, on its own runner. Give the same two
    numbers here to run one CI job's files on this machine.
.PARAMETER ShardCount
    CI-SHARD-1: how many shares the files are split into.
.PARAMETER TimingsFile
    CI-SHARD-MEASURE-1: the measured seconds of each test file, which the
    shares are balanced on. Default tests/test-timings.json. Refresh it with
    tools/Update-VmfTestTimings.ps1. CI-FASTER-RUNNERS-1: its firstShard
    seconds are the time of the gates that share 1 runs before its tests, so
    share 1 gets that much less of the tests.
.PARAMETER ExcludeGateSteps
    CI-JS-TESTS-LINUX-1: names of gate steps (as ci.yml names them) that run
    in another job this run. Their seconds leave share 1's head start. Every
    share of a run must get the same names.
.PARAMETER GitHubOutputName
    CI-FASTER-RUNNERS-1: with -Shard in a GitHub Actions job, the name of the
    job output to write the split id to (in the file GITHUB_OUTPUT names), so
    the job "CI result" can check that every share made the same split.
.PARAMETER GroupLimitMinutes
    TEST-SILENT-CARRY-ON-1: the most minutes each phase may take: the groups
    at once, the group alone, and its run again. Default 45: a CI share of
    two jobs runs its tests in about 35 minutes (ci.yml, from the committed
    timings), and a CI test job stops at 50 minutes. A group that has not
    ended then is stopped with every process it started, and the run fails
    and names the group and its files. Before, the wait had no limit: a
    test that hung held a local run, and the suite slot, for ever, and a CI
    job to its own limit, with no line that named the group.
.PARAMETER ShowTimings
    CI-SHARD-MEASURE-1: write the seconds of each test file to the output,
    one line each, for tools/Update-VmfTestTimings.ps1 to read. A share run
    (-Shard) always writes them.
.EXAMPLE
    ./tools/Invoke-VmfPesterParallel.ps1
.EXAMPLE
    ./tools/Invoke-VmfPesterParallel.ps1 -Groups 1
.EXAMPLE
    ./tools/Invoke-VmfPesterParallel.ps1 -Shard 2 -ShardCount 3
.EXAMPLE
    ./tools/Invoke-VmfPesterParallel.ps1 -ShowTimings *> pester.log
#>
[CmdletBinding()]
param(
    [Parameter()][string]$TestPath = 'tests/unit',
    # 0: the default, worked out below (Get-VmfDefaultGroups).
    [Parameter()][ValidateRange(0, 32)][int]$Groups = 0,
    [Parameter()][string]$PesterVersion = '5.9.2',
    [Parameter()][ValidateRange(1, 32)][int]$Shard,
    [Parameter()][ValidateRange(1, 32)][int]$ShardCount,
    [Parameter()][string]$TimingsFile = (Join-Path $PSScriptRoot '..' 'tests' 'test-timings.json'),
    [Parameter()][switch]$ShowTimings,
    # CI-JS-TESTS-LINUX-1: gates of share 1 (step names of ci.yml) that run in
    # another job this run, so they leave share 1's head start. CI passes the
    # same names to every share, from one repository variable.
    [Parameter()][string[]]$ExcludeGateSteps = @(),
    # CI-FASTER-RUNNERS-1 (review): the job output this share writes its split
    # id to, in the file GITHUB_OUTPUT names; "CI result" compares them.
    [Parameter()][ValidatePattern('^[A-Za-z0-9_]*$')][string]$GitHubOutputName = '',
    # TEST-SILENT-CARRY-ON-1: how long each phase (the groups at once, the
    # group alone, its run again) may take. A group still running then is
    # stopped with its children, and every file it ran fails.
    [Parameter()][ValidateRange(0.01, 1440)][double]$GroupLimitMinutes = 45,
    # Internal: the file of test paths ONE group runs, and where it writes its
    # result. The parent calls this same script with these.
    [Parameter()][string]$GroupFile,
    [Parameter()][string]$ResultFile,
    # Internal: which tests the group runs. 'parallel', a group that runs
    # beside others: every test but those tagged TimeBound. 'serial', the one
    # group that runs alone after them: only those (TIMING-TESTS-SWEEP-1).
    [Parameter()][ValidateSet('parallel', 'serial')][string]$Phase = 'parallel'
)

$ErrorActionPreference = 'Stop'

# TIMING-TESTS-SWEEP-1: THE TESTS THAT BOUND A TIME RUN IN ONE GROUP ALONE. A
# test that bounds a real wait near its correct time (a limit and a slack of
# about 1 s) failed CI on the small runners, where 4 groups run at once: the
# other groups take the processors, and the test reads a late end with nothing
# broken (main run 49022295659 and run 49114387770: a 2 s limit ended at 3.05
# and 3.21 s). Such a test is tagged TimeBound (`It '...' -Tag TimeBound`).
# The groups at once leave it out, and after every one of them has ended ONE
# group runs only these tests, alone. A test that guards a wait with no limit
# needs no tag: it takes a bound far from its correct time.
$script:VmfTimeBoundTag = 'TimeBound'

function Wait-VmfTestGroups {
    <#
    .SYNOPSIS
        TEST-SILENT-CARRY-ON-1: waits for the processes of one phase, all
        within one limit counted on a Stopwatch from the start of the wait.
        A group whose process has not ended then is stopped with every process
        it started, and gets TimedOut = $true; the caller fails each file it
        ran. Before, each wait was WaitForExit() with no limit: a test that
        hung held the run until the CI job's own time limit, and the job log
        ended with no line that named the group.
    #>
    param(
        [Parameter(Mandatory)][object[]]$Group,
        [Parameter(Mandatory)][double]$LimitMinutes,
        # A test's stand-in clock (anything with ElapsedMilliseconds); a
        # Stopwatch started here when none is given.
        [Parameter()][object]$Clock
    )
    if ($null -eq $Clock) { $Clock = [System.Diagnostics.Stopwatch]::StartNew() }
    $limitMs = [long]($LimitMinutes * 60000)
    foreach ($g in $Group) {
        # One limit for the phase: each group gets only what is left of it.
        $leftMs = [long][Math]::Max([long]0, $limitMs - [long]$Clock.ElapsedMilliseconds)
        if (-not $g.Process.WaitForExit([int][Math]::Min($leftMs, [long][int]::MaxValue))) {
            $g.TimedOut = $true
            # A kill that throws (the process ended just then, or access is
            # refused) is judged by the wait after it, not by the throw.
            try { $g.Process.Kill($true) } catch { $null = $_ }
            # The kill is asynchronous: give the process a moment to go, so
            # its files are closed before the caller reads them.
            if (-not $g.Process.WaitForExit(10000)) { $g.StillRunning = $true }
        }
    }
}

function Get-VmfGroupLimitFailure {
    <#
    .SYNOPSIS
        TEST-SILENT-CARRY-ON-1: the failure of a group that Wait-VmfTestGroups
        stopped at the limit: its label, the limit, its files and the start of
        its error output; and, when its process was still there after the
        kill, its id and that it may still run.
    #>
    param([Parameter(Mandatory)]$Group, [Parameter(Mandatory)][double]$LimitMinutes, [AllowNull()][AllowEmptyString()][string]$ErrorText)
    $name = "$($Group.Label) did not end in $LimitMinutes minutes, so it was stopped, and every file it ran fails"
    if ($Group.StillRunning) { $name += ". Its process $($Group.Process.Id) was still there 10 s after the kill, and may still run" }
    $files = 'Files: ' + ((@($Group.Paths) | ForEach-Object { Split-Path $_ -Leaf }) -join ', ')
    [pscustomobject]@{ name = $name; why = @(@($files) + @("$ErrorText".Trim() -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 4)) }
}

function Get-VmfDefaultGroups {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: how many groups of files run at once when
        -Groups is not given: half the logical processors (one Pester process
        for every two vCPUs), at least 1. At most 6 on a person's PC, so the
        machine stays usable; at most 32 on CI, so a runner of a larger size
        runs more files at once. The runner of today (Standard_D2as_v6, 2
        vCPUs) runs 1.
    #>
    param([Parameter(Mandatory)][int]$Processors, [Parameter(Mandatory)][bool]$OnCi)
    $most = if ($OnCi) { 32 } else { 6 }
    [int][Math]::Max(1, [Math]::Min($most, [Math]::Floor($Processors / 2)))
}

function Split-VmfTestGroups {
    <#
    .SYNOPSIS
        Share files between groups so each group's total weight is as even as
        it can be: the heaviest file first, each to the lightest group so far.
    .OUTPUTS
        An array of arrays of paths, one per group, no group empty unless
        there are fewer files than groups.
    #>
    param([Parameter(Mandatory)][hashtable]$Weights, [Parameter(Mandatory)][int]$Count)
    $bins = @(for ($i = 0; $i -lt $Count; $i++) { [pscustomobject]@{ Total = 0.0; Files = [System.Collections.Generic.List[string]]::new() } })
    foreach ($entry in ($Weights.GetEnumerator() | Sort-Object { $_.Value } -Descending)) {
        $lightest = $bins | Sort-Object Total | Select-Object -First 1
        $lightest.Files.Add($entry.Key)
        $lightest.Total += [double]$entry.Value
    }
    , @($bins | Where-Object { $_.Files.Count } | ForEach-Object { , @($_.Files) })
}

# ---------------------------------------------------------------- shares
# CI-SHARD-1: CI runs the files as several jobs, one share each, and every job
# works out the whole split for itself. So the split must come out the same on
# every runner, from what every runner has: the commit's files.
#
# NOT the timing history the groups above are balanced on. That is kept in
# each machine's own temp folder, so two runners hold two histories, would
# make two splits, and a file would run twice or not at all - with every job
# green. Size is what every runner sees alike. Measured 2026-10-17 against the
# timing history of a full local run: the heaviest of three shares by size
# took 1% longer than an even third, by name in turn 2%, by the history
# itself 0.1%.
#
# CI-SHARD-MEASURE-1: the shares are now balanced on MEASURED seconds, kept in
# the repository (tests/test-timings.json), so every runner reads the same
# numbers. Size split the files unevenly: main run 39158910940 on the pool
# runners gave the three shares 548, 417 and 332 seconds of Pester. Size
# stays the weight only when the file names no test file of this run.
#
# CI-FASTER-RUNNERS-1: share 1 runs the gates before its tests, so it starts
# the split behind by their measured seconds (firstShard in the same file),
# and the split works for any number of shares CI's matrix gives.
#
# Everything here is exact and has one order: weights are whole numbers, ties
# go to the name in ordinal order (never the machine's language settings), and
# a file is named by its path from the test folder with forward slashes.

function Get-VmfShardWeight {
    <#
    .SYNOPSIS
        A test file's weight for the split: its size in bytes, carriage
        returns not counted - so a CRLF checkout weighs the same as an LF one.
    #>
    param([Parameter(Mandatory)][string]$Path)
    # Latin-1 maps each byte to one character, so this counts bytes exactly.
    $text = [System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($Path))
    [long]$text.Replace("`r", '').Length
}

function Get-VmfShardKey {
    <#
    .SYNOPSIS
        A test file's name for the split: its path from the test folder, with
        forward slashes, the same on every runner whatever folder it checks
        out into.
    #>
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$File)
    [System.IO.Path]::GetRelativePath($Root, $File).Replace('\', '/')
}

function Read-VmfTestTimings {
    <#
    .SYNOPSIS
        The measured time of each test file, in whole milliseconds, by its
        key (Get-VmfShardKey). An empty table when there is no file. A file
        that cannot be read stops the run: every share would stop the same
        way, so no file runs twice or never.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $ms = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $ms }
    $data = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path) | ConvertFrom-Json
    if (-not $data.seconds) { throw "The timings file '$Path' has no 'seconds' object." }
    foreach ($prop in $data.seconds.PSObject.Properties) {
        $value = [double]$prop.Value
        if ($value -lt 0) { throw "The timings file '$Path' gives $($prop.Name) a time below zero." }
        $ms[[string]$prop.Name] = [long][Math]::Round($value * 1000)
    }
    $ms
}

function Read-VmfFirstShardAllowance {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: how far share 1 starts behind the others, in
        whole milliseconds - the measured seconds of the steps that ci.yml
        runs in share 1 only (the gates), kept as firstShard in the timings
        file, times the groups the measured run ran its tests in. 0 when there
        is no file or no firstShard. A firstShard that cannot be read stops
        the run, the same on every share.
    .DESCRIPTION
        Measured on main run 46004848735 (2026-11-27): share 1 ran its gates
        for 383 s and then its tests, and took 27.5 minutes against 14.6 to
        15.2 for the other three. The gates run one after another and the
        tests in groups at once, so the gates take the time of that many
        groups of test seconds.

        The group count comes from the FILE (firstShard.groups, written by
        tools/Update-VmfTestTimings.ps1 from the measured run), never from
        the runner: every share must make the same split from the commit
        alone, and runners of two sizes under one label run shares in
        different group counts (review of CI-FASTER-RUNNERS-1).
    #>
    param([Parameter(Mandatory)][string]$Path)
    (Read-VmfFirstShard -Path $Path).HeadStartMs
}

function Read-VmfFirstShard {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: the firstShard of the timings file - the gates'
        milliseconds, the groups of the measured run (1 when the file names
        none), and the head start, their product. CI-JS-TESTS-LINUX-1: a gate
        named in -ExcludeSteps runs in another job, so its seconds leave the
        gates.
    #>
    param([Parameter(Mandatory)][string]$Path, [string[]]$ExcludeSteps = @())
    $none = [pscustomobject]@{ GatesMs = [long]0; Groups = 1; HeadStartMs = [long]0 }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $none }
    $data = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path) | ConvertFrom-Json
    if ($data.PSObject.Properties.Name -notcontains 'firstShard') { return $none }
    $first = $data.firstShard
    if (-not $first -or $first.PSObject.Properties.Name -notcontains 'seconds') { throw "The timings file '$Path' has a firstShard with no 'seconds'." }
    $value = [double]$first.seconds
    if ($value -lt 0) { throw "The timings file '$Path' gives firstShard a time below zero." }
    $groups = 1
    if ($first.PSObject.Properties.Name -contains 'groups') {
        $groups = [int]$first.groups
        if ($groups -lt 1) { throw "The timings file '$Path' gives firstShard $($first.groups) groups; give 1 or more." }
    }
    foreach ($name in @($ExcludeSteps | Where-Object { $_ })) {
        if ($first.steps -and $first.steps.PSObject.Properties.Name -contains $name) { $value -= [double]$first.steps.$name }
    }
    $value = [Math]::Max(0.0, $value)
    $gatesMs = [long][Math]::Round($value * 1000)
    [pscustomobject]@{ GatesMs = $gatesMs; Groups = $groups; HeadStartMs = $gatesMs * $groups }
}

function Get-VmfShardWeights {
    <#
    .SYNOPSIS
        Each file's weight for the split: its measured milliseconds, and the
        median of the measured files of this run for a file with no time yet
        (the lower of the two middle values when the count is even, so it
        stays a whole number). When no file of this run has a time, every
        weight is the size (Get-VmfShardWeight), as before.
    #>
    param([Parameter(Mandatory)][hashtable]$Sizes, [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Measured)
    $known = [System.Collections.Generic.List[long]]::new()
    foreach ($key in $Sizes.Keys) { if ($Measured.ContainsKey($key)) { $known.Add([long]$Measured[$key]) } }
    if ($known.Count -eq 0) { return @{} + $Sizes }
    $known.Sort()
    $median = $known[[int][Math]::Floor(($known.Count - 1) / 2)]
    $weights = @{}
    foreach ($key in $Sizes.Keys) { $weights[$key] = if ($Measured.ContainsKey($key)) { [long]$Measured[$key] } else { $median } }
    $weights
}

function Split-VmfTestShards {
    <#
    .SYNOPSIS
        Share files between shards: the heaviest first, each to the lightest
        shard so far, the lower-numbered shard on a tie. CI-FASTER-RUNNERS-1:
        shard 1 starts at FirstShardMs, the time of its gates, so it gets that
        much less of the tests.
    .OUTPUTS
        An array of exactly Count arrays of keys. A shard is empty only when
        there are fewer files than shards, or, for shard 1, when its gates
        take longer than the share the files would give it.
    #>
    param([Parameter(Mandatory)][hashtable]$Weights, [Parameter(Mandatory)][int]$Count, [long]$FirstShardMs = 0)
    $files = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $Weights.Keys) { $files.Add([pscustomobject]@{ Name = [string]$key; Weight = [long]$Weights[$key] }) }
    # The names are unique, so this order is total: the result never depends
    # on the order the table hands its keys out, which differs per process.
    $files.Sort([System.Comparison[object]] {
            param($a, $b)
            $byWeight = $b.Weight.CompareTo($a.Weight)
            if ($byWeight -ne 0) { return $byWeight }
            [string]::CompareOrdinal($a.Name, $b.Name)
        })
    $totals = [long[]]::new($Count)
    $totals[0] = [Math]::Max([long]0, $FirstShardMs)
    $shards = @(for ($i = 0; $i -lt $Count; $i++) { , [System.Collections.Generic.List[string]]::new() })
    foreach ($file in $files) {
        $lightest = 0
        for ($i = 1; $i -lt $Count; $i++) { if ($totals[$i] -lt $totals[$lightest]) { $lightest = $i } }
        $shards[$lightest].Add($file.Name)
        $totals[$lightest] += $file.Weight
    }
    , @(foreach ($shard in $shards) { $names = $shard.ToArray(); [Array]::Sort($names, [System.StringComparer]::Ordinal); , $names })
}

function Get-VmfSplitId {
    <#
    .SYNOPSIS
        A short fingerprint of the whole split. Every share of one commit
        prints it, so a person can see the jobs agreed.
    #>
    param([Parameter(Mandatory)][object[]]$Shards)
    $lines = for ($i = 0; $i -lt $Shards.Count; $i++) { foreach ($name in @($Shards[$i])) { "$i`t$name" } }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes((@($lines) -join "`n"))
    ([System.Security.Cryptography.SHA256]::HashData($bytes) | ForEach-Object { $_.ToString('x2') }) -join '' | ForEach-Object { $_.Substring(0, 12) }
}

# ---------------------------------------------------------------- judging a run
function Get-VmfFirstLines {
    <#
    .SYNOPSIS
        The first four lines of an error message that are not blank.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    @([string]$Text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 4)
}

function ConvertTo-VmfGroupResult {
    <#
    .SYNOPSIS
        What one group's Pester run found, as plain data for the parent: the
        counts, every failure with its reason, the run's own verdict, and the
        seconds of each file.
    .DESCRIPTION
        TEST-DISCOVERY-DROP-1: a Describe that throws part way through
        discovery leaves its container's Result Passed and its FailedCount 0;
        the error is only in the container's ErrorRecord. So a container with
        ANY error record is a failure, and the run's own Result and failed
        container count travel with the result, for the parent to judge too.
    #>
    param([Parameter(Mandatory)]$Result)
    [ordered]@{
        passed  = $Result.PassedCount
        failed  = $Result.FailedCount
        skipped = $Result.SkippedCount
        # TEST-DISCOVERY-DROP-1: Pester's own verdict on the run. The parent
        # fails a group whose verdict is Failed even when nothing below names
        # why, so a case Pester reports in a new way is never green.
        run     = [ordered]@{ result = [string]$Result.Result; failedContainers = [int]$Result.FailedContainersCount }
        # TIMING-CHECKS-RETRY-ALONE-1: with the file each test is in, so a
        # TimeBound file that failed can run again (Get-VmfTimeBoundRetryFiles).
        tests   = @($Result.Failed | ForEach-Object {
                [ordered]@{ name = $_.ExpandedPath; why = Get-VmfFirstLines ([string]$_.ErrorRecord.Exception.Message); file = [string]$_.Block.BlockContainer.Item } })
        # TIMING-CHECKS-RETRY-ALONE-1: each test that passed, by name and file,
        # so the second run of a file forgives a failed test only when THAT
        # test passed. A count per file forgave a test that was skipped on the
        # second run while a test beside it passed (review of this item).
        passedTests = @($Result.Passed | ForEach-Object {
                [ordered]@{ name = [string]$_.ExpandedPath; file = [string]$_.Block.BlockContainer.Item } })
        # A file whose discovery or set-up threw has no failed TEST to show,
        # and would otherwise pass unnoticed. TEST-DISCOVERY-DROP-1: that
        # includes a file whose container says Passed but holds an error -
        # Pester ran the tests it found before the throw, and lost the rest.
        files   = @($Result.Containers | Where-Object { ($_.Result -eq 'Failed' -or @($_.ErrorRecord).Count) -and $_.FailedCount -eq 0 } | ForEach-Object {
                $kind = if ($_.PassedCount -eq 0) { 'unread' } elseif ($_.Result -ne 'Failed') { 'partial' } else { 'setup' }
                [ordered]@{ name = [string]$_.Item; kind = $kind; why = Get-VmfFirstLines ([string](@($_.ErrorRecord)[0].Exception.Message)) } })
        # REVIEW-1: a BeforeAll or AfterAll that throws. Pester marks the tests
        # under a failed BeforeAll failed with an EMPTY error, and keeps the
        # reason on the block - so without this a set-up failure printed its
        # tests' names and never why.
        blocks  = @($Result.FailedBlocks | ForEach-Object {
                [ordered]@{ name = [string]$_.ExpandedPath; why = Get-VmfFirstLines ([string](@($_.ErrorRecord)[0].Exception.Message)) } })
        # And a file-level BeforeAll or AfterAll, which sits on the container
        # even when some of its tests also failed.
        fileErrors = @($Result.Containers | Where-Object { @($_.ErrorRecord).Count -and $_.FailedCount -gt 0 } | ForEach-Object {
                [ordered]@{ name = [string]$_.Item; why = Get-VmfFirstLines ([string](@($_.ErrorRecord)[0].Exception.Message)) } })
        # CI-SHARD-MEASURE-1: discovery too - a file that builds its cases
        # while it is discovered spends that time before its tests run.
        seconds = @($Result.Containers | ForEach-Object { [ordered]@{ file = [string]$_.Item; s = [math]::Round(($_.Duration + $_.DiscoveryDuration).TotalSeconds, 2) } })
    }
}

function Measure-VmfGroupResult {
    <#
    .SYNOPSIS
        The parent's verdict on one group's result (read back from JSON):
        the counts to add up, and each failure to print with its reason.
    .DESCRIPTION
        A failed file counts as one failure. A failed block or a file-level
        error is a reason only: the tests it failed are counted already. And
        TEST-DISCOVERY-DROP-1: a group that Pester calls Failed, or that has
        a failed container, is a failure even when nothing else names one -
        and so is a result with no run record, which cannot be judged.
    #>
    param([Parameter(Mandatory)]$Group, [Parameter(Mandatory)][string]$Label)
    $failures = [System.Collections.Generic.List[object]]::new()
    $failed = [int]$Group.failed
    foreach ($t in @($Group.tests)) { if ($t) { $failures.Add($t) } }
    foreach ($f in @($Group.files)) {
        if (-not $f) { continue }
        $leaf = Split-Path ([string]$f.name) -Leaf
        $name = switch ([string]$f.kind) {
            'unread'  { "could not run: $leaf" }
            'partial' { "some tests did not run, Pester stopped while it read $leaf" }
            default   { "set-up or clean-up failed in $leaf" }
        }
        $failures.Add([pscustomobject]@{ name = $name; why = $f.why }); $failed++
    }
    foreach ($b in @($Group.blocks)) { if ($b) { $failures.Add([pscustomobject]@{ name = "set-up or clean-up failed: $($b.name)"; why = $b.why }) } }
    foreach ($f in @($Group.fileErrors)) { if ($f) { $failures.Add([pscustomobject]@{ name = "set-up or clean-up failed in $(Split-Path ([string]$f.name) -Leaf)"; why = $f.why }) } }
    if (-not $Group.run) {
        $failures.Add([pscustomobject]@{ name = "$Label gave a result with no run record, so the run cannot be judged"; why = @() }); $failed++
    }
    elseif ($failed -eq 0 -and ([string]$Group.run.result -eq 'Failed' -or [int]$Group.run.failedContainers -gt 0)) {
        $failures.Add([pscustomobject]@{
                name = "$Label`: Pester gave the result $($Group.run.result) with $([int]$Group.run.failedContainers) failed container(s), and named no failed test or file"
                why = @() }); $failed++
    }
    [pscustomobject]@{ Passed = [int]$Group.passed; Failed = $failed; Skipped = [int]$Group.skipped; Failures = @($failures) }
}

# ---------------------------------------------------------------- a timing test that failed
# TIMING-CHECKS-RETRY-ALONE-1: A TEST THAT BOUNDS A TIME AND FAILS RUNS AGAIN,
# ONCE, ALONE. Main CI went red at random for five days on tests tagged
# TimeBound, on busy shared runners, with nothing broken: main run
# 49581524264, "a wall clock that moves back 12 seconds adds no try", read
# 10205 ms on a bound of 8000 while the count of tries it checks passed. A
# file whose TimeBound test failed in the group alone runs again, once, in a
# group alone. If every test of it passes, the run passes and each first
# failure is a warning, with its name and its message (the measured value). If
# it fails again, the run fails as before: a rule that is broken fails twice.
# What is never run again: a failure in the groups at once (no test there is
# tagged TimeBound), and a set-up, discovery or run failure of the group alone
# - none of those is a time that a busy runner made late. A rule assertion in
# a TimeBound test (a count of tries) gets the second run too: a failure
# message does not say which kind of assertion failed.

function Test-VmfGroupOnlyTestFailures {
    <#
    .SYNOPSIS
        True when a group result can be judged and every failure in it is a
        failed test with a known file: it has a run record, no file, block or
        file-level error, no test with no file, and no Failed verdict from
        Pester with no failed test named.
    #>
    param([AllowNull()]$Group)
    if (-not $Group -or -not $Group.run) { return $false }
    if (@($Group.files | Where-Object { $_ }).Count -or @($Group.blocks | Where-Object { $_ }).Count -or @($Group.fileErrors | Where-Object { $_ }).Count) { return $false }
    $tests = @($Group.tests | Where-Object { $_ })
    if (@($tests | Where-Object { -not [string]$_.file }).Count) { return $false }
    if ($tests.Count -eq 0 -and ([string]$Group.run.result -eq 'Failed' -or [int]$Group.run.failedContainers -gt 0)) { return $false }
    $true
}

function Get-VmfTimeBoundRetryFiles {
    <#
    .SYNOPSIS
        TIMING-CHECKS-RETRY-ALONE-1: the files the group alone runs again: each
        file with a failed test, once, in ordinal order (one path each, so a caller wraps the call in @()). None when the group
        alone ended with no result, or has a failure that is not a failed test
        of a known file (Test-VmfGroupOnlyTestFailures).
    #>
    param([AllowNull()]$Group)
    if (-not (Test-VmfGroupOnlyTestFailures -Group $Group)) { return }
    $files = [string[]]@($Group.tests | Where-Object { $_ } | ForEach-Object { [string]$_.file } | Select-Object -Unique)
    [Array]::Sort($files, [System.StringComparer]::Ordinal)
    $files
}

function Resolve-VmfTimeBoundRetry {
    <#
    .SYNOPSIS
        TIMING-CHECKS-RETRY-ALONE-1: what the second run of the files decides.
    .DESCRIPTION
        A file passed again when the second run can be judged with only test
        failures (Test-VmfGroupOnlyTestFailures), no test of the file failed,
        and each test of the file that failed the first time is, by its name,
        among the tests that passed the second time (a test that was skipped
        or not run is not forgiven). Every other file failed again, and so
        does every file when the second run ended with no result.
    .OUTPUTS
        Passed: the files that passed again. FailedAgain: the others.
        Warnings: the first failures of the files that passed again. Again:
        the second failures of the files that failed again.
    #>
    param([Parameter(Mandatory)]$First, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Files, [AllowNull()]$Again)
    $judged = Test-VmfGroupOnlyTestFailures -Group $Again
    $passed = [System.Collections.Generic.List[string]]::new()
    $failedAgain = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $Files) {
        $firstNames = @($First.tests | Where-Object { $_ -and [string]$_.file -eq $file } | ForEach-Object { [string]$_.name })
        $ok = $false
        if ($judged) {
            $againFailures = @($Again.tests | Where-Object { $_ -and [string]$_.file -eq $file }).Count
            $passedNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Again.passedTests | Where-Object { $_ -and [string]$_.file -eq $file } | ForEach-Object { [string]$_.name }), [System.StringComparer]::Ordinal)
            $missing = @($firstNames | Where-Object { -not $passedNames.Contains($_) })
            $ok = $firstNames.Count -gt 0 -and $againFailures -eq 0 -and $missing.Count -eq 0
        }
        if ($ok) { $passed.Add($file) } else { $failedAgain.Add($file) }
    }
    [pscustomobject]@{
        Passed      = $passed.ToArray()
        FailedAgain = $failedAgain.ToArray()
        Warnings    = @($First.tests | Where-Object { $_ -and $passed.Contains([string]$_.file) })
        Again       = @(if ($Again) { $Again.tests | Where-Object { $_ -and $failedAgain.Contains([string]$_.file) } })
    }
}

# ---------------------------------------------------------------- one group
if ($GroupFile) {
    Import-Module Pester -RequiredVersion $PesterVersion -Force
    $files = @(Get-Content $GroupFile | Where-Object { $_ })
    $config = New-PesterConfiguration
    $config.Run.Path = $files
    $config.Run.PassThru = $true
    $config.Output.Verbosity = 'None'
    # SUITE-SPEED-1, measured 2026-11-02 (docs/research/suite-speed-2026-11-02.md):
    # Pester makes and deletes a key under HKCU\Software\Pester for every test
    # file. That one shared key wears with each cycle, and several Pester
    # processes writing it at once made each call take 0.4-1.5 s - the local
    # suite went from about 17 minutes to 50-60. No test here uses
    # TestRegistry, so turning it off removes no coverage: 9.7 minutes, every
    # test passing. CI has one process per runner and never saw it.
    $config.TestRegistry.Enabled = $false
    # TIMING-TESTS-SWEEP-1: the tests tagged TimeBound run only in the group
    # alone. The value is in the environment too, so a test can say which
    # group it ran in.
    if ($Phase -eq 'serial') { $config.Filter.Tag = $script:VmfTimeBoundTag }
    else { $config.Filter.ExcludeTag = $script:VmfTimeBoundTag }
    $env:VMF_TEST_PHASE = $Phase
    $result = Invoke-Pester -Configuration $config
    ConvertTo-VmfGroupResult -Result $result | ConvertTo-Json -Depth 6 | Set-Content $ResultFile -Encoding utf8
    exit 0
}

# ---------------------------------------------------------------- the parent
if ($Groups -lt 1) { $Groups = Get-VmfDefaultGroups -Processors ([Environment]::ProcessorCount) -OnCi ([bool]$env:GITHUB_ACTIONS) }
$allFiles = if (Test-Path $TestPath -PathType Leaf) { @((Resolve-Path $TestPath).Path) }
            else { @(Get-ChildItem $TestPath -Filter '*.Tests.ps1' -Recurse | ForEach-Object FullName) }
if (-not $allFiles.Count) { throw "No test files under '$TestPath'." }
$suiteCount = $allFiles.Count
$shardNote = ''
if ($PSBoundParameters.ContainsKey('Shard') -or $PSBoundParameters.ContainsKey('ShardCount')) {
    if (-not $ShardCount) { throw 'Give -ShardCount with -Shard.' }
    if ($Shard -lt 1 -or $Shard -gt $ShardCount) { throw "Give -Shard from 1 to $ShardCount." }
    $shardRoot = if (Test-Path $TestPath -PathType Leaf) { Split-Path (Resolve-Path $TestPath).Path -Parent } else { (Resolve-Path $TestPath).Path }
    $byKey = @{}
    $sizes = @{}
    foreach ($file in $allFiles) {
        $key = Get-VmfShardKey -Root $shardRoot -File $file
        $byKey[$key] = $file
        $sizes[$key] = Get-VmfShardWeight -Path $file
    }
    $measured = Read-VmfTestTimings -Path $TimingsFile
    $shardWeights = Get-VmfShardWeights -Sizes $sizes -Measured $measured
    $byTime = @($sizes.Keys | Where-Object { $measured.ContainsKey($_) }).Count
    # CI-FASTER-RUNNERS-1: share 1 runs the gates first, so it starts behind
    # by their measured time. Only a split by measured time uses it: a split
    # by size has no seconds to add it to.
    # The head start comes from the timings file alone - the gates' seconds
    # times the groups the MEASURED run used - never from this runner's
    # -Groups: the split must be the same on every share, and runners of two
    # sizes under one label run shares in different group counts (review of
    # CI-FASTER-RUNNERS-1: 154 of 635 files ran twice or never). -Groups
    # changes only how fast this share runs its files.
    $firstShard = if ($byTime) { Read-VmfFirstShard -Path $TimingsFile -ExcludeSteps $ExcludeGateSteps } else { [pscustomobject]@{ GatesMs = [long]0; Groups = 1; HeadStartMs = [long]0 } }
    $gatesMs = $firstShard.GatesMs
    $firstShardMs = $firstShard.HeadStartMs
    $shards = Split-VmfTestShards -Weights $shardWeights -Count $ShardCount -FirstShardMs $firstShardMs
    $splitId = Get-VmfSplitId -Shards $shards
    # Written before any test runs, so a share whose tests fail still says
    # which split it ran.
    if ($GitHubOutputName -and $env:GITHUB_OUTPUT) { [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, "$GitHubOutputName=$splitId`n") }
    $allFiles = @($shards[$Shard - 1] | ForEach-Object { $byKey[$_] })
    if (-not $allFiles.Count) {
        # Its gates take longer than a share of the tests: every file runs in
        # another share, so this share has nothing to run and nothing to fail.
        # With no head start shard 1 is never empty (it takes the heaviest
        # file first), so "$firstShardMs -gt 0" only says why it can be.
        # The line names the split: "CI result" compares every share's.
        if ($Shard -eq 1 -and $firstShardMs -gt 0) {
            Write-Host ("Shard 1 of {0} runs no test files: its gates take about {1} s, and the other shares run all {2} files (split {3})." -f $ShardCount, [Math]::Round($gatesMs / 1000), $suiteCount, $splitId)
            exit 0
        }
        throw "Shard $Shard of $ShardCount has no test files: there are only $suiteCount."
    }
    $basis = if ($byTime) {
        $predicted = [long]0; foreach ($key in $shards[$Shard - 1]) { $predicted += $shardWeights[$key] }
        $gates = if ($Shard -eq 1 -and $gatesMs -gt 0) { ", after about $([Math]::Round($gatesMs / 1000)) s of gates" } else { '' }
        "by measured time: $byTime of $suiteCount files measured, about $([Math]::Round($predicted / 1000)) s$gates"
    }
    else { 'by size: no file has a measured time' }
    $shardNote = "shard $Shard of $ShardCount (split $splitId, $basis), "
}

$history = Join-Path ([System.IO.Path]::GetTempPath()) 'vmf-test-seconds.json'
$known = @{}
if (Test-Path $history) {
    try { (Get-Content $history -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $known[$_.Name] = [double]$_.Value } } catch { $known = @{} }
}
$weights = @{}
foreach ($file in $allFiles) {
    $leaf = Split-Path $file -Leaf
    $weights[$file] = if ($known.ContainsKey($leaf)) { $known[$leaf] } else { (Get-Item $file).Length / 10000.0 }
}

$count = [Math]::Min($Groups, $allFiles.Count)
$split = Split-VmfTestGroups -Weights $weights -Count $count

# CI-BICEP-RESTORE-1: THE REGISTRY MODULES, BEFORE THE FLOOR BELOW CLOSES THE
# NETWORK. A test that runs `az bicep build` can read a br/public module only
# from this machine's Bicep cache, and a new machine has none (main CI run
# 39158910940). In CI the pin step restored them and failed if it could not,
# so this runs only for a person's run, and only when a test file in it builds
# a template. A test process that runs this tool has the floor already
# (VMF_TEST_AZURE_GUARD), so it never tries. A failure is a warning: a machine
# that is offline may still have the cache.
$needsBicep = @($allFiles | Where-Object { [System.IO.File]::ReadAllText($_) -match 'az bicep build' }).Count -gt 0
if (-not $env:GITHUB_ACTIONS -and -not $env:VMF_TEST_AZURE_GUARD -and $needsBicep) {
    if (Get-Command az -ErrorAction SilentlyContinue) {
        $null = & (Join-Path $PSScriptRoot 'Restore-VmfBicepModules.ps1') -BestEffort
    }
    else { Write-Warning 'az is not installed, so the registry modules of the templates were not restored. A test that compiles a template can fail with BCP192.' }
}
# SUITE-TEMP-1: ONE FOLDER FOR EVERY TEST SCRATCH FILE. The tests use more than
# 200 temp folder names of their own, and a real-time scanner checks each file
# they write. Each group's process gets its own temp folder under
# <temp>\vmf-tests\run-<id>, so a scanner can leave test scratch alone with ONE
# narrow exclusion rather than a wildcard over the whole temp folder. A process
# a test starts inherits it. The run removes the folder when it ends; a run
# that was killed leaves one, and the next run removes any older than a day.
# A day is far longer than a suite (about 18 minutes), so a run in another
# worktree never loses a folder it is still using. A run folder's time changes
# only when a group folder is added, so a suite that ran for over a day - a
# machine asleep mid-run - could lose it.
$scratchRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'vmf-tests'
Get-ChildItem $scratchRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
$work = Join-Path $scratchRoot "run-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
New-Item -ItemType Directory -Path $work -Force | Out-Null

$started = Get-Date

# TEST-AZURE-GUARD-1: A SECOND FLOOR, AT THE PROCESS. Unit tests must never
# reach Azure (hard rule 8), and on 2026-10-10 a gap in the Pester guard sent
# reads and one PUT there, signed in as the person running the tests. So every
# test process gets HTTP proxy settings that point at 0.0.0.0, which .NET
# refuses as a target at once: whatever the mocks do, a request fails before it
# leaves the machine. MEASURED 2026-10-11: Az PowerShell's own traffic - the
# endpoint lookup, the Entra token, the request - all goes through these
# settings. The person's saved Az context is never read or changed, so there
# is no sign-out and nothing to put back. Loopback stays direct, for a test
# that talks to its own machine.
#
# Set only while the processes start - a child copies the environment when it
# starts - and the caller's own values are put back at once. Both spellings:
# Linux treats them as two variables and some clients read only the lower-case
# one; on Windows they are one variable, read before anything is set.
#
# TEST-AZURE-GUARD-2: and VMF_TEST_AZURE_GUARD. A worker that a test starts
# (worker.ps1) is a new process that no Pester mock reaches; it inherits this
# value and loads the guard's stand-ins before the module. One spelling only:
# the product reads it, not an HTTP client.
$floor = [ordered]@{
    HTTP_PROXY = 'http://0.0.0.0:9'; HTTPS_PROXY = 'http://0.0.0.0:9'; ALL_PROXY = 'http://0.0.0.0:9'
    NO_PROXY = 'localhost,127.0.0.1,::1'
    VMF_TEST_AZURE_GUARD = '1'
}
$floorNames = @($floor.Keys) + @($floor.Keys | Where-Object { $_ -like '*_PROXY' } | ForEach-Object { $_.ToLowerInvariant() })
# SUITE-TEMP-1: Windows reads TMP then TEMP, Linux and macOS read TMPDIR.
$tempNames = @('TMP', 'TEMP', 'TMPDIR')
$floorNames += $tempNames
$callerValues = @{}
foreach ($name in $floorNames) { $callerValues[$name] = [Environment]::GetEnvironmentVariable($name) }
# One group's process, with the floor above and a temp folder of its own. The
# caller's own values are put back as soon as the process has started.
function Start-VmfTestGroup {
    param([Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][string[]]$Files, [Parameter(Mandatory)][string]$GroupPhase, [Parameter(Mandatory)][string]$Label)
    $groupFile = Join-Path $work "group-$Index.txt"
    $resultFile = Join-Path $work "result-$Index.json"
    Set-Content $groupFile $Files
    $groupTemp = Join-Path $work "temp-$Index"
    New-Item -ItemType Directory -Path $groupTemp | Out-Null
    try {
        foreach ($name in $floorNames) { if ($name -notin $tempNames) { [Environment]::SetEnvironmentVariable($name, $floor[$name.ToUpperInvariant()]) } }
        foreach ($name in $tempNames) { [Environment]::SetEnvironmentVariable($name, $groupTemp) }
        $argsList = @('-NoProfile', '-NonInteractive', '-File', $PSCommandPath, '-GroupFile', $groupFile, '-ResultFile', $resultFile, '-PesterVersion', $PesterVersion, '-Phase', $GroupPhase)
        [pscustomobject]@{
            Index = $Index; ResultFile = $resultFile; Files = $Files.Count; Label = $Label; TimedOut = $false; StillRunning = $false; Paths = $Files
            Process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $argsList -NoNewWindow -PassThru `
                -RedirectStandardOutput (Join-Path $work "out-$Index.txt") -RedirectStandardError (Join-Path $work "err-$Index.txt")
        }
    }
    finally {
        foreach ($name in $floorNames) { [Environment]::SetEnvironmentVariable($name, $callerValues[$name]) }
    }
}
$procs = @(for ($i = 0; $i -lt $split.Count; $i++) {
        Start-VmfTestGroup -Index $i -Files @($split[$i]) -GroupPhase 'parallel' -Label "group $($i + 1) ($(@($split[$i]).Count) files)"
    })
$fileNote = if ($shardNote) { "$($allFiles.Count) of $suiteCount" } else { "$($allFiles.Count)" }
Write-Host ("Pester {0}: {1}{2} test files in {3} groups at once..." -f $PesterVersion, $shardNote, $fileNote, $procs.Count) -ForegroundColor Cyan
Wait-VmfTestGroups -Group $procs -LimitMinutes $GroupLimitMinutes

# TIMING-TESTS-SWEEP-1: then the tests tagged TimeBound, in one group alone.
# Every file whose text names the tag, in any case (Pester reads a tag in any
# case), goes to it: a file it reads in vain costs one discovery, and a file
# it missed would lose its tests in silence.
$alone = $null
$timeBoundFiles = @($allFiles | Where-Object { [System.IO.File]::ReadAllText($_) -match "\b$($script:VmfTimeBoundTag)\b" })
if ($timeBoundFiles.Count) {
    Write-Host ("Tests that bound a time: {0} test files, in one group alone after the others..." -f $timeBoundFiles.Count) -ForegroundColor Cyan
    $alone = Start-VmfTestGroup -Index $procs.Count -Files $timeBoundFiles -GroupPhase 'serial' -Label "the group alone ($($timeBoundFiles.Count) files)"
    Wait-VmfTestGroups -Group @($alone) -LimitMinutes $GroupLimitMinutes
    $procs += $alone
}

# TIMING-CHECKS-RETRY-ALONE-1: each file whose TimeBound test failed in the
# group alone runs again, once, in a group alone (Get-VmfTimeBoundRetryFiles).
# The second run is not in $procs: its counts and seconds are not added, and
# Resolve-VmfTimeBoundRetry decides what its first failures become.
$retry = $null
# TEST-SILENT-CARRY-ON-1: no second run after a group alone that was stopped
# at the limit, even when it wrote a result first: a hang is not a timing
# flake, and a second run could use the whole limit again. It fails as it is.
if ($alone -and -not $alone.TimedOut -and (Test-Path $alone.ResultFile)) {
    $aloneResult = Get-Content $alone.ResultFile -Raw | ConvertFrom-Json
    $retryFiles = @(Get-VmfTimeBoundRetryFiles -Group $aloneResult)
    if ($retryFiles.Count) {
        $fileWord = if ($retryFiles.Count -eq 1) { 'test file runs' } else { 'test files run' }
        Write-Host ("A test that bounds a time failed. {0} {1} again, once, alone..." -f $retryFiles.Count, $fileWord) -ForegroundColor Yellow
        $again = Start-VmfTestGroup -Index $procs.Count -Files $retryFiles -GroupPhase 'serial' -Label "the group alone, run again ($($retryFiles.Count) files)"
        Wait-VmfTestGroups -Group @($again) -LimitMinutes $GroupLimitMinutes
        $againResult = if (Test-Path $again.ResultFile) { Get-Content $again.ResultFile -Raw | ConvertFrom-Json } else { $null }
        # TEST-SILENT-CARRY-ON-1: a second run stopped at the limit forgives
        # nothing, even when it wrote a passing result before it hung.
        if ($again.TimedOut) { $againResult = $null }
        $retry = Resolve-VmfTimeBoundRetry -First $aloneResult -Files $retryFiles -Again $againResult
        if ($again.TimedOut) {
            $err = Get-Content (Join-Path $work "err-$($again.Index).txt") -Raw -ErrorAction SilentlyContinue
            $retryCrash = Get-VmfGroupLimitFailure -Group $again -LimitMinutes $GroupLimitMinutes -ErrorText "$err"
        }
        elseif (-not $againResult) {
            # The second run ended with no result (its process stopped): say
            # so, with the start of its error output, beside the first failures.
            $err = Get-Content (Join-Path $work "err-$($again.Index).txt") -Raw -ErrorAction SilentlyContinue
            $retryCrash = [pscustomobject]@{ name = "$($again.Label) ended without a result, so every file it ran fails"; why = @("$err".Trim() -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 4) }
        }
    }
}

$passed = 0; $failed = 0; $skipped = 0
$failures = [System.Collections.Generic.List[object]]::new()
# A file with tests in both phases has one time: the sum of both.
$fileTotals = [ordered]@{}
foreach ($g in $procs) {
    if ($g.TimedOut) {
        # TEST-SILENT-CARRY-ON-1: stopped at the limit (Wait-VmfTestGroups),
        # with or without a result: a failure of every file in it.
        $err = (Get-Content (Join-Path $work "err-$($g.Index).txt") -Raw -ErrorAction SilentlyContinue)
        $failures.Add((Get-VmfGroupLimitFailure -Group $g -LimitMinutes $GroupLimitMinutes -ErrorText "$err"))
        $failed++
        continue
    }
    if (-not (Test-Path $g.ResultFile)) {
        # A group that died without a result is a failure of every file in it,
        # never a silent pass. TEST-SILENT-CARRY-ON-1: "$err", not [string]$err:
        # Get-Content -Raw of an empty or missing file gives AutomationNull, and
        # [string] of it is $null (measured on PowerShell 7.6), so .Trim()
        # threw, and a group that died with no error output stopped the tool
        # with no total. The same in the two other places that read err-<n>.txt.
        $err = (Get-Content (Join-Path $work "err-$($g.Index).txt") -Raw -ErrorAction SilentlyContinue)
        $failures.Add([pscustomobject]@{ name = "$($g.Label) ended without a result"; why = @("$err".Trim() -split "`r?`n" | Select-Object -First 4) })
        $failed++
        continue
    }
    $r = Get-Content $g.ResultFile -Raw | ConvertFrom-Json
    $verdict = Measure-VmfGroupResult -Group $r -Label $g.Label
    $groupFailures = @($verdict.Failures)
    $groupFailed = $verdict.Failed; $groupPassed = $verdict.Passed
    if ($retry -and $g -eq $alone) {
        # TIMING-CHECKS-RETRY-ALONE-1: a test of a file that passed again is a
        # warning, not a failure, and counts as passed. A file that failed
        # again keeps its failures, and its second failures are added beside
        # them as reasons (not counted twice).
        $pardoned = @($groupFailures | Where-Object { $_.file -and $retry.Passed -contains [string]$_.file })
        $groupFailures = @($groupFailures | Where-Object { -not ($_.file -and $retry.Passed -contains [string]$_.file) })
        $groupFailed -= $pardoned.Count; $groupPassed += $pardoned.Count
        foreach ($t in @($retry.Again)) { $groupFailures += [pscustomobject]@{ name = "$($t.name) (run again alone: it failed again)"; why = $t.why } }
        if ($retryCrash) { $groupFailures += $retryCrash }
    }
    $passed += $groupPassed; $failed += $groupFailed; $skipped += $verdict.Skipped
    foreach ($t in $groupFailures) { $failures.Add($t) }
    foreach ($s in @($r.seconds)) { $fileTotals[[string]$s.file] = [double]$fileTotals[[string]$s.file] + [double]$s.s }
}
$seconds = @{}
$fileSeconds = [System.Collections.Generic.List[object]]::new()
foreach ($file in $fileTotals.Keys) {
    $s = [math]::Round($fileTotals[$file], 2)
    $seconds[(Split-Path $file -Leaf)] = $s
    $fileSeconds.Add([pscustomobject]@{ file = $file; s = $s })
}

# Remember this run's times, so the next one balances its groups on them.
try { $merged = @{} + $known; foreach ($k in $seconds.Keys) { $merged[$k] = $seconds[$k] }; $merged | ConvertTo-Json | Set-Content $history -Encoding utf8 } catch { }
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue

# CI-SHARD-MEASURE-1: each file's seconds, one line each, for
# tools/Update-VmfTestTimings.ps1 to read from a CI log or a saved output. In
# a CI log the lines fold into one group, so they do not hide the result.
if ($ShowTimings -or $shardNote) {
    $timingRoot = if (Test-Path $TestPath -PathType Leaf) { Split-Path (Resolve-Path $TestPath).Path -Parent } else { (Resolve-Path $TestPath).Path }
    if ($env:GITHUB_ACTIONS) { Write-Host '::group::Seconds of each test file' }
    foreach ($s in @($fileSeconds | Sort-Object { [string]$_.file })) {
        $key = Get-VmfShardKey -Root $timingRoot -File ([string]$s.file)
        Write-Host ('vmf-test-seconds {0} {1}' -f ([double]$s.s).ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture), $key)
    }
    if ($env:GITHUB_ACTIONS) { Write-Host '::endgroup::' }
}

$elapsed = [math]::Round(((Get-Date) - $started).TotalSeconds)
Write-Host ''
$colour = if ($failed) { 'Red' } else { 'Green' }
Write-Host ("{0} passed, {1} failed, {2} skipped ({3} groups, {4}s)" -f $passed, $failed, $skipped, $split.Count, $elapsed) -ForegroundColor $colour
# TIMING-CHECKS-RETRY-ALONE-1: each first failure of a file that passed again,
# with its name and its message, so a time that came close to its bound is
# seen and a bound that is too near gets an item. In GitHub Actions also an
# annotation (on the run's page) and a table in the job summary.
$warnings = @(if ($retry) { $retry.Warnings })
if ($warnings.Count) {
    $testWord = if ($warnings.Count -eq 1) { 'test' } else { 'tests' }
    Write-Host ("WARNING: {0} {1} that bounds a time failed, then passed when its file ran again alone. The run does not fail for it." -f $warnings.Count, $testWord) -ForegroundColor Yellow
    foreach ($w in $warnings) {
        $leaf = Split-Path ([string]$w.file) -Leaf
        Write-Host ("  TIMING {0} ({1})" -f $w.name, $leaf) -ForegroundColor Yellow
        foreach ($line in @($w.why)) { Write-Host ("       {0}" -f ([string]$line).Trim()) -ForegroundColor DarkYellow }
        if ($env:GITHUB_ACTIONS) {
            # A workflow command takes one line: the message lines are joined,
            # and the characters the command reads are escaped.
            $message = ("{0} ({1}): {2}" -f $w.name, $leaf, ((@($w.why) | ForEach-Object { ([string]$_).Trim() }) -join ' ')).Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
            Write-Host ("::warning title=A timing test passed only when run again::{0}" -f $message)
        }
    }
    if ($env:GITHUB_STEP_SUMMARY) {
        $rows = foreach ($w in $warnings) {
            $cells = @([string]$w.name, (Split-Path ([string]$w.file) -Leaf), ((@($w.why) | ForEach-Object { ([string]$_).Trim() }) -join ' ')) | ForEach-Object { $_.Replace('|', '\|') }
            "| $($cells -join ' | ') |"
        }
        $table = @('', '### A timing test failed once, then passed when run again alone', '', '| Test | File | First failure |', '|---|---|---|') + @($rows) + @('')
        [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, (($table -join "`n") + "`n"))
    }
}
foreach ($t in $failures) {
    Write-Host ("  FAIL {0}" -f $t.name) -ForegroundColor Red
    foreach ($line in @($t.why)) { Write-Host ("       {0}" -f ([string]$line).Trim()) -ForegroundColor DarkRed }
}
if ($failed) { exit 1 }
# REVIEW-1: said, not left to the caller's last native exit code.
exit 0
