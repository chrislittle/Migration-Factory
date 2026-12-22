#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# TEST-JS-HANG-1, 2026-11-03. A dashboard behaviour test that awaits a promise
# that never settles, with nothing else waiting (no timer, no socket), lets node
# run out of work and end - with exit code 0, before the harness's run() prints
# its summary or sets the exit code. Every failure recorded before it is lost,
# and tools/Invoke-VmfJsTests.ps1 read only the exit code, so the file passed.
#
# Found twice: PERF-ONE-LIMIT-1's mutation "a failed read keeps its slot" made a
# page's load wait forever, and QUOTA-FILED-WORDS-1's first Request test awaited
# a send while the boot DOM's setTimeout never fired. Both ended with no output
# and exit code 0.
#
# These run real node against small test files written to TestDrive, each
# loading the real tests/js/_harness.js.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    $script:harness  = (Join-Path $script:repoRoot 'tests' 'js' '_harness.js') -replace '\\', '/'
    $script:runner   = Join-Path $script:repoRoot 'tools' 'Invoke-VmfJsTests.ps1'
    $script:node     = (Get-Command node -ErrorAction SilentlyContinue)?.Source
    . (Join-Path $PSScriptRoot '_BoundedProcess.ps1')

    # A test file that loads the real harness. $body is the file's tests.
    function New-HangFixture([string]$Folder, [string]$Name, [string]$Body) {
        $null = New-Item -ItemType Directory -Path $Folder -Force
        $file = Join-Path $Folder $Name
        $text = "'use strict';`nconst HARNESS = '$($script:harness)';`nconst { test, eq, run } = require(HARNESS);`n$Body`n"
        [System.IO.File]::WriteAllText($file, $text)
        $file
    }

    # Run one file in node; the exit code and the whole output. Bounded
    # (TEST-JS-TIMER-HANG-1): a harness that lost its time limit must fail
    # this file, not stop it. Code is 'did not end' when it was stopped.
    function Invoke-HangFixture([string]$File, [int]$Seconds = 60) {
        Invoke-Bounded $script:node @($File) $Seconds
    }

    # The runner, in its own pwsh, bounded the same way: a runner that lost
    # its limit, or reads one pipe to its end before it starts the limit,
    # must fail these tests, not stop this file. Code is the runner's exit
    # code (1 when it throws); Text holds its output and its error.
    function Invoke-RunnerBounded([string]$Folder, [int]$Limit) {
        $shell = [System.Environment]::ProcessPath
        Invoke-Bounded $shell @('-NoProfile', '-NonInteractive', '-File', $script:runner, '-Path', $Folder, '-TimeoutSeconds', "$Limit") ($Limit + 90)
    }

    # TEST-JS-HANG-CHILD-FLAKE-1: a runner test that reads a file its stand-in
    # writes (a process id) runs the runner through this. The stand-in writes
    # the file after node starts, and on a new CI runner node once started too
    # slowly to write it inside the limit. So while the file is missing (or
    # holds no process id), this runs again with the next, longer limit; it
    # never runs again because a check failed. A run that wrote the file gives
    # Written, the ProcessId, the Limit it ran with and the runner's Result.
    # When no run wrote it, Message says so: the test fails on that, never on
    # "Cannot find path", and never passes on a file that was not written.
    function Invoke-RunnerUntilWritten {
        param(
            [string]$Folder,
            [string]$Name,
            [int[]]$Limits,
            [scriptblock]$Run = { param($Folder, $Limit) Invoke-RunnerBounded $Folder $Limit }
        )
        $file = Join-Path $Folder $Name
        $result = $null
        foreach ($limit in $Limits) {
            # A file an earlier run left proves nothing about this run.
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $result = & $Run $Folder $limit
            $watch.Stop()
            $text = if (Test-Path -LiteralPath $file) { [System.IO.File]::ReadAllText($file).Trim() } else { '' }
            if ($text -match '^\d+$') {
                return [pscustomobject]@{ Written = $true; ProcessId = [int]$text; Limit = $limit; Seconds = $watch.Elapsed.TotalSeconds; Result = $result; Message = $null }
            }
        }
        $message = "the stand-in file did not write $Name in any run (limits $($Limits -join ', ') seconds): node did not start in time, or the runner stopped the file before it wrote, so this test measured nothing. The last output says which. Last output: $($result.Text)"
        [pscustomobject]@{ Written = $false; ProcessId = $null; Limit = $null; Seconds = $null; Result = $result; Message = $message }
    }

    # TEST-JS-HANG-LATE-STOP-1: did the runner stop the hung file near its
    # limit, and not at the harness limit (limit + 90 s) or later? The slack
    # covers the start of pwsh and node and the stop of the process tree. One
    # function, so the runner test and the tests of a late stop use the same line.
    function Test-StoppedInTime([double]$Seconds, [int]$Limit, [int]$SlackSeconds = 36) {
        $Seconds -lt ($Limit + $SlackSeconds)
    }

    # The stand-in's line that writes a process id to $Name. It writes a
    # temporary file and renames it, so a stand-in stopped in the middle
    # leaves no file, never an empty one.
    function Get-WriteIdLine([string]$Name, [string]$Value) {
        "{ const fs = require('fs'), path = require('path'); const t = path.join(__dirname, '$Name.tmp'); fs.writeFileSync(t, String($Value)); fs.renameSync(t, path.join(__dirname, '$Name')); }"
    }

    # CHILD-PROCESS-LIMIT-1: through the shared helper (_BoundedProcess.ps1),
    # which kills the whole tree at the limit and bounds the pipe reads: a
    # process a broken runner left running inherits and holds these pipes.
    # Code is 'did not end' when it was stopped.
    function Invoke-Bounded([string]$Exe, [string[]]$Arguments, [int]$Seconds) {
        $r = Invoke-VmfBoundedProcess -FilePath $Exe -ArgumentList $Arguments -TimeoutSeconds $Seconds
        [pscustomobject]@{ Code = $(if ($r.TimedOut) { 'did not end' } else { $r.ExitCode }); Text = $r.Text }
    }
}

Describe 'TEST-JS-HANG-1: a test that never finishes fails its file' {
    It 'needs node, and does not skip when it is missing' {
        $script:node | Should -Not -BeNullOrEmpty -Because 'a check that quietly does not run is worse than no check'
    }

    It 'a test that awaits a promise that never settles ends the file with exit code 1 and names that test' {
        $file = New-HangFixture (Join-Path $TestDrive 'hang') 'hang.test.js' @'
test('first, passes', () => { eq(1, 1); });
test('second, never ends', async () => { await new Promise(() => {}); });
test('third, never reached', () => { eq(1, 1); });
run('hang');
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 1 -Because "node ran out of work inside a test. Output: $($r.Text)"
        $r.Text | Should -Match 'second, never ends' -Because 'the line must say which test did not finish'
        $r.Text | Should -Match 'did not finish'
        $r.Text | Should -Not -Match 'third, never reached' -Because 'only the test that was running is named'
    }

    It 'a failure recorded before the hang is still printed' {
        $file = New-HangFixture (Join-Path $TestDrive 'hangfail') 'hangfail.test.js' @'
test('fails first', () => { eq(1, 2, 'one'); });
test('then waits forever', async () => { await new Promise(() => {}); });
run('hangfail');
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'fails first'
        $r.Text | Should -Match 'one: got 1, wanted 2'
        $r.Text | Should -Match 'then waits forever'
    }

    It 'a file that never calls run() fails, because none of its tests ran' {
        $file = New-HangFixture (Join-Path $TestDrive 'norun') 'norun.test.js' @'
test('never run', () => { eq(1, 1); });
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 1 -Because "no test ran. Output: $($r.Text)"
        $r.Text | Should -Match 'run\(\)'
    }

    It 'a test that waits on a timer and then finishes still passes' {
        $file = New-HangFixture (Join-Path $TestDrive 'timer') 'timer.test.js' @'
test('waits 20 ms', async () => { await new Promise(r => setTimeout(r, 20)); eq(1, 1); });
test('then passes', () => { eq(2, 2); });
run('timer');
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 0 -Because "every test finished. Output: $($r.Text)"
        $r.Text | Should -Match 'timer: 2/2 passed'
        $r.Text | Should -Not -Match 'did not finish'
    }

    It 'a failing test still ends the file with exit code 1 and the summary' {
        $file = New-HangFixture (Join-Path $TestDrive 'fail') 'fail.test.js' @'
test('fails', () => { eq('a', 'b', 'letter'); });
run('fail');
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'fail: 0/1 passed, 1 FAILED'
        $r.Text | Should -Not -Match 'did not finish'
    }
}

Describe 'TEST-JS-HANG-1: the runner fails a file that printed no summary' {
    It 'a file that ends with exit code 0 and no "N/M passed" line fails the run, and the run names it' {
        $folder = Join-Path $TestDrive 'silent'
        $null = New-HangFixture $folder 'good.test.js' @'
test('passes', () => { eq(1, 1); });
run('good');
'@
        $null = New-Item -ItemType Directory -Path $folder -Force
        [System.IO.File]::WriteAllText((Join-Path $folder 'silent.test.js'), "'use strict';`n// ends with exit code 0 and says nothing`n")
        $err = $null
        try { $null = & $script:runner -Path $folder } catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty -Because 'a file that printed no summary did not prove that its tests ran'
        "$err" | Should -Match 'silent\.test\.js'
        "$err" | Should -Not -Match 'good\.test\.js'
    }

    It 'a file that ran no test fails the run, though it printed "0/0 passed"' {
        $folder = Join-Path $TestDrive 'empty'
        $null = New-HangFixture $folder 'empty.test.js' @"
run('empty');
"@
        $err = $null
        try { $null = & $script:runner -Path $folder } catch { $err = $_ }
        "$err" | Should -Match 'empty\.test\.js' -Because 'a file with no test proves nothing'
    }
    It 'a file that printed its summary and then ended with exit code 1 fails the run' {
        # Code after run() that throws, or exits 1, is a failure, whatever the
        # summary said.
        $folder = Join-Path $TestDrive 'lateexit'
        $null = New-HangFixture $folder 'late.test.js' @"
test('passes', () => { eq(1, 1); });
run('late').then(() => { process.exit(1); });
"@
        $err = $null
        try { $null = & $script:runner -Path $folder } catch { $err = $_ }
        "$err" | Should -Match 'late\.test\.js \(exit code 1\)'
    }
    It 'a file whose summary line is there passes the run' {
        $folder = Join-Path $TestDrive 'clean'
        $null = New-HangFixture $folder 'a.test.js' @'
test('passes', () => { eq(1, 1); });
run('a');
'@
        $null = New-HangFixture $folder 'b.test.js' @'
test('passes too', () => { eq(2, 2); });
run('b');
'@
        $result = & $script:runner -Path $folder | Select-Object -Last 1
        $result.Files | Should -Be 2
    }

    It 'a file that fails is named in the run''s error' {
        $folder = Join-Path $TestDrive 'named'
        $null = New-HangFixture $folder 'ok.test.js' @'
test('passes', () => { eq(1, 1); });
run('ok');
'@
        $null = New-HangFixture $folder 'broken.test.js' @'
test('fails', () => { eq(1, 2); });
run('broken');
'@
        $err = $null
        try { $null = & $script:runner -Path $folder } catch { $err = $_ }
        "$err" | Should -Match 'broken\.test\.js'
        "$err" | Should -Not -Match 'ok\.test\.js'
    }
}

# TEST-JS-TIMER-HANG-1, 2026-11-07. The beforeExit guard above comes only when
# node has nothing left to do. A test that awaits a promise that never settles
# while a timer repeats (setInterval, or a page's poll) never gets there: node
# runs forever, the CI gates job stops at its own limit with no line that names
# the file, and every builder on this PC waits behind the suite lock.
# So the runner gives each file a time limit, and the harness gives each test
# one; each failure names what did not end.
Describe 'TEST-JS-TIMER-HANG-1: the runner stops a file that does not end' {
    BeforeAll {
        # The runner limits these tests try, in turn, while the stand-in file
        # is missing (Invoke-RunnerUntilWritten).
        $script:busyLimits = @(4, 16, 64)
        $script:busyOutLimits = @(3, 12, 48)
        # A test that waits forever while a repeating timer keeps node busy.
        # CHILD-PROCESS-LIMIT-1: its own test limit is above every runner
        # limit above. With the harness default (60 s) the harness stopped the
        # test first on the 64 s try, the file then ended, and the line "did
        # not end in 64 seconds" that the test reads was never printed.
        $script:busyHang = @'
require(HARNESS).testLimit(600);
test('first, passes', () => { eq(1, 1); });
test('waits forever while a timer repeats', async () => { setInterval(() => {}, 50); await new Promise(() => {}); });
run('busy');
'@
    }

    It 'fails the file with "did not end in N seconds", names it, stops it, and still runs the next file' {
        $folder = Join-Path $TestDrive 'busy'
        $null = New-HangFixture $folder 'a-busy.test.js' ((Get-WriteIdLine 'pid.txt' 'process.pid') + "`n" + $script:busyHang)
        $null = New-HangFixture $folder 'b-after.test.js' @'
test('passes', () => { eq(1, 1); });
run('after');
'@
        # CHILD-PROCESS-LIMIT-1: the stand-in can live 600 s (its own test
        # limit), so the stop of a node a broken runner left is in a finally,
        # and runs when an assertion fails too.
        $w = $null
        try {
            $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'pid.txt' -Limits $script:busyLimits
            $w.Written | Should -BeTrue -Because $w.Message
            $r = $w.Result
            $limit = $w.Limit
            $r.Code | Should -Be 1 -Because "a file that never ended did not prove its tests. Output: $($r.Text)"
            $r.Text | Should -Match "a-busy\.test\.js \(did not end in $limit seconds\)"
            $r.Text | Should -Match '(?<!\d)1 JavaScript test file\(s\) failed' -Because 'the file is counted once'
            $r.Text | Should -Not -Match 'b-after\.test\.js \(' -Because 'the file after it ended and passed'
            $r.Text | Should -Match 'after: 1/1 passed' -Because 'the run goes on to the next file'
            Test-StoppedInTime -Seconds $w.Seconds -Limit $limit | Should -BeTrue -Because "the run took $($w.Seconds) s and the limit was $limit seconds, not the harness limit or none"
            Get-Process -Id $w.ProcessId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the runner stops the node process it gave up on'
        }
        finally {
            if ($w -and $w.Written) { Stop-Process -Id $w.ProcessId -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'prints what the file wrote before it was stopped, and the line that says it was stopped' {
        $folder = Join-Path $TestDrive 'busyout'
        # The line is printed before pid.txt is written, so a written pid.txt
        # means the line was printed (node writes to a pipe synchronously).
        $null = New-HangFixture $folder 'busy.test.js' ("console.log('written before the wait');`n" + (Get-WriteIdLine 'pid.txt' 'process.pid') + "`n" + $script:busyHang)
        $w = $null
        try {
            $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'pid.txt' -Limits $script:busyOutLimits
            $w.Written | Should -BeTrue -Because $w.Message
            $r = $w.Result
            $r.Text | Should -Match 'written before the wait'
            $r.Text | Should -Match "busy\.test\.js: did not end in $($w.Limit) seconds"
        }
        finally {
            # Only a broken runner leaves it; the stand-in can live 600 s.
            if ($w -and $w.Written) { Stop-Process -Id $w.ProcessId -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'stops the processes the file started as well' {
        # Detached: on Windows a child that is not detached shares node's job
        # object and ends with node anyway, which would prove nothing here.
        $folder = Join-Path $TestDrive 'busychild'
        $null = New-HangFixture $folder 'parent.test.js' (@'
const cp = require('child_process');
const child = cp.spawn(process.execPath, ['-e', 'setInterval(() => {}, 50)'], { stdio: 'ignore', detached: true });
'@ + "`n" + (Get-WriteIdLine 'child.txt' 'child.pid') + "`n" + 'setInterval(() => {}, 50);')
        $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'child.txt' -Limits @(3, 12, 48)
        $w.Written | Should -BeTrue -Because $w.Message
        $childPid = $w.ProcessId
        $alive = Get-Process -Id $childPid -ErrorAction SilentlyContinue
        if ($alive) { Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue }
        $alive | Should -BeNullOrEmpty -Because 'a process the file started must not outlive the run'
    }

    It 'a file that writes a lot to stderr and to stdout ends, and passes' {
        # Both pipes are read at the same time; one read after the other
        # leaves node waiting on a full pipe.
        $folder = Join-Path $TestDrive 'loud'
        $null = New-HangFixture $folder 'loud.test.js' @'
const chunk = 'x'.repeat(1023) + '\n';
for (let i = 0; i < 1024; i++) { process.stderr.write(chunk); }
for (let i = 0; i < 1024; i++) { process.stdout.write(chunk); }
test('passes', () => { eq(1, 1); });
run('loud');
'@
        # CHILD-PROCESS-LIMIT-1: a test that must pass gets a wide limit; a
        # cold node start took over 3 s in CI.
        $r = Invoke-RunnerBounded $folder 60
        $r.Code | Should -Be 0 -Because 'the file ended and passed'
        @($r.Text -split '\r?\n' | Where-Object { $_ -match '^x{1023}$' }).Count | Should -Be 2048 -Because 'every line of both streams is printed'
    }

    It 'the busy stand-in''s own test limit is above every runner limit these tests try, so the runner stops it first' {
        $script:busyHang | Should -Match '(?m)^require\(HARNESS\)\.testLimit\((\d+)\);$'
        $null = $script:busyHang -match '(?m)^require\(HARNESS\)\.testLimit\((\d+)\);$'
        $own = [int]$Matches[1]
        foreach ($limit in @($script:busyLimits) + @($script:busyOutLimits)) {
            $own | Should -BeGreaterThan $limit -Because "with a lower limit the harness, not the runner, stops the test on the try of $limit s"
        }
    }

    It 'a file that ends inside the limit passes as before' {
        $folder = Join-Path $TestDrive 'quick'
        $null = New-HangFixture $folder 'quick.test.js' @'
test('waits 200 ms', async () => { await new Promise(r => setTimeout(r, 200)); eq(1, 1); });
run('quick');
'@
        $r = Invoke-RunnerBounded $folder 60
        $r.Code | Should -Be 0 -Because "the file ended inside the limit. Output: $($r.Text)"
        $r.Text | Should -Match 'quick: 1/1 passed'
    }

    It 'the default limit is well above the slowest file (about 25 seconds, measured 2026-11-07)' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:runner, [ref]$null, [ref]$null)
        $param = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'TimeoutSeconds' }
        $param | Should -Not -BeNullOrEmpty
        $default = [int]$param.DefaultValue.SafeGetValue()
        $default | Should -BeGreaterOrEqual 120 -Because 'a slow runner must not fail a file that works'
        $default | Should -BeLessOrEqual 600 -Because 'the CI gates job stops at 20 minutes, with no line that names the file'
    }
}

# TEST-JS-HANG-CHILD-FLAKE-1, 2026-12-07. The three runner tests above read a
# file (pid.txt, child.txt) that their stand-in writes after node starts. On a
# new CI runner node once started too slowly to write it inside the 3-second
# limit, and the test failed with "Cannot find path", which said nothing. The
# guard runs again with a longer limit only while the file is missing, and
# fails with a plain message when it never comes. These drive the guard with a
# stand-in run, so they do not depend on how fast node starts.
Describe 'TEST-JS-HANG-CHILD-FLAKE-1: a runner test reads its file only after the stand-in wrote it' {
    It 'runs again with the next limit while the file is missing, and stops at the first run that wrote it' {
        $folder = Join-Path $TestDrive 'guard-late'
        $null = New-Item -ItemType Directory -Path $folder -Force
        $script:guardCalls = [System.Collections.Generic.List[int]]::new()
        $fake = { param($Folder, $Limit)
            $script:guardCalls.Add($Limit)
            # The first run is stopped before the stand-in writes; the second writes.
            if ($script:guardCalls.Count -ge 2) { [System.IO.File]::WriteAllText((Join-Path $Folder 'pid.txt'), '4242') }
            [pscustomobject]@{ Code = 1; Text = "run $($script:guardCalls.Count)" }
        }
        $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'pid.txt' -Limits @(3, 12, 48) -Run $fake
        $w.Written | Should -BeTrue
        $w.ProcessId | Should -Be 4242
        $w.Limit | Should -Be 12 -Because 'the limit of the run that wrote the file is the one the test checks against'
        $w.Result.Text | Should -Be 'run 2'
        @($script:guardCalls) | Should -Be @(3, 12) -Because 'no run after the file came'
    }

    It 'does not use a file an earlier run left: it removes the file before each run' {
        $folder = Join-Path $TestDrive 'guard-stale'
        $null = New-Item -ItemType Directory -Path $folder -Force
        [System.IO.File]::WriteAllText((Join-Path $folder 'child.txt'), '777')
        $fake = { param($Folder, $Limit) [pscustomobject]@{ Code = 1; Text = 'wrote nothing' } }
        $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'child.txt' -Limits @(3) -Run $fake
        $w.Written | Should -BeFalse -Because 'the file came from before the run, so this run proved nothing'
    }

    It 'when no run writes the file, names both causes it cannot tell apart, with the limits and the last output' {
        $folder = Join-Path $TestDrive 'guard-never'
        $null = New-Item -ItemType Directory -Path $folder -Force
        $script:guardCalls = [System.Collections.Generic.List[int]]::new()
        $fake = { param($Folder, $Limit) $script:guardCalls.Add($Limit); [pscustomobject]@{ Code = 1; Text = 'stand-in output 7f3' } }
        $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'child.txt' -Limits @(3, 12) -Run $fake
        $w.Written | Should -BeFalse
        @($script:guardCalls) | Should -Be @(3, 12) -Because 'every limit is tried once, and no more'
        $w.Message | Should -Match 'did not write child\.txt'
        $w.Message | Should -Match 'did not start in time, or the runner stopped the file before it wrote'
        $w.Message | Should -Match '3, 12 seconds'
        $w.Message | Should -Match 'stand-in output 7f3' -Because 'the runner output of the last run is in the message'
        $w.Message | Should -Not -Match 'Cannot find path'
    }

    It 'a file that holds no process id counts as not written' {
        # A spawn that failed gives child.pid undefined, so the file says "undefined";
        # [int] of an empty file is 0, which is a process that is always alive.
        foreach ($bad in @('undefined', '', '12 34')) {
            $folder = Join-Path $TestDrive ('guard-bad-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $folder -Force
            $fake = [scriptblock]::Create("param(`$Folder, `$Limit) [System.IO.File]::WriteAllText((Join-Path `$Folder 'child.txt'), '$bad'); [pscustomobject]@{ Code = 1; Text = '' }")
            $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'child.txt' -Limits @(3) -Run $fake
            $w.Written | Should -BeFalse -Because "the file said '$bad'"
        }
    }
}

# TEST-JS-HANG-LATE-STOP-1, 2026-12-07. The runner test above checks that the
# runner stopped the hung file near its limit. The review of
# TEST-JS-HANG-CHILD-FLAKE-1 set the measured time to 0 and every test still
# passed: no test had a run that stopped the file late. These drive the time
# check with a stand-in run that takes longer than its limit, with a small
# slack so the test stays fast.
Describe 'TEST-JS-HANG-LATE-STOP-1: the time check fails a runner that stops a hung file late' {
    It 'a run that stops the file after its limit and the slack fails the check' {
        $folder = Join-Path $TestDrive 'late-stop'
        $null = New-Item -ItemType Directory -Path $folder -Force
        # Writes its process id at once, then stops the file 2.5 s into a 1 s limit.
        $fake = { param($Folder, $Limit)
            [System.IO.File]::WriteAllText((Join-Path $Folder 'pid.txt'), '4242')
            Start-Sleep -Milliseconds 2500
            [pscustomobject]@{ Code = 1; Text = 'stopped late' }
        }
        $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'pid.txt' -Limits @(1) -Run $fake
        $w.Written | Should -BeTrue
        $w.Seconds | Should -BeGreaterOrEqual 2 -Because 'the guard measures the time of the run that wrote the file'
        Test-StoppedInTime -Seconds $w.Seconds -Limit $w.Limit -SlackSeconds 1 | Should -BeFalse -Because "the run took $($w.Seconds) s for a limit of 1 s and a slack of 1 s"
    }

    It 'a run that stops the file inside its limit and the slack passes the check' {
        $folder = Join-Path $TestDrive 'on-time-stop'
        $null = New-Item -ItemType Directory -Path $folder -Force
        $fake = { param($Folder, $Limit)
            [System.IO.File]::WriteAllText((Join-Path $Folder 'pid.txt'), '4242')
            [pscustomobject]@{ Code = 1; Text = 'stopped on time' }
        }
        $w = Invoke-RunnerUntilWritten -Folder $folder -Name 'pid.txt' -Limits @(1) -Run $fake
        $w.Written | Should -BeTrue
        Test-StoppedInTime -Seconds $w.Seconds -Limit $w.Limit -SlackSeconds 1 | Should -BeTrue -Because "the run took $($w.Seconds) s"
    }

    It 'the default slack is the 36 seconds the real runner test allows' {
        Test-StoppedInTime -Seconds 39.9 -Limit 4 | Should -BeTrue
        Test-StoppedInTime -Seconds 40 -Limit 4 | Should -BeFalse -Because 'the limit is 4 s and the default slack 36 s'
    }
}

Describe 'TEST-JS-TIMER-HANG-1: the harness stops a test that does not end' {
    It 'a test that waits forever while a timer repeats fails with its name, and the next test still runs' {
        $file = New-HangFixture (Join-Path $TestDrive 'limit') 'limit.test.js' @'
const { testLimit } = require(HARNESS);
testLimit(1);
test('fails first', () => { eq(1, 2, 'one'); });
test('waits forever while a timer repeats', async () => { setInterval(() => {}, 50); await new Promise(() => {}); });
test('then passes', () => { eq(1, 1); });
run('limit');
'@
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-HangFixture $file
        $sw.Stop()
        $r.Code | Should -Be 1 -Because "a test did not end. Output: $($r.Text)"
        $r.Text | Should -Match 'limit: 1/3 passed, 2 FAILED'
        $r.Text | Should -Match 'waits forever while a timer repeats\s+did not end in 1 seconds'
        $r.Text | Should -Match 'one: got 1, wanted 2' -Because 'a failure recorded before it is still printed'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 30
    }

    It 'the limit runs on node''s own clock, when a file puts a fake setTimeout on the global object' {
        # Several files fake setTimeout to control a page's clock.
        $file = New-HangFixture (Join-Path $TestDrive 'fakeclock') 'fakeclock.test.js' @'
const { testLimit } = require(HARNESS);
testLimit(1);
const realInterval = setInterval;
global.setTimeout = () => ({ unref() {} });
global.clearTimeout = () => {};
test('waits forever while a timer repeats', async () => { realInterval(() => {}, 50); await new Promise(() => {}); });
run('fakeclock');
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'waits forever while a timer repeats\s+did not end in 1 seconds' -Because "Output: $($r.Text)"
    }

    It 'a test that ends after its limit is not counted as passed when it ends' {
        $file = New-HangFixture (Join-Path $TestDrive 'late') 'late.test.js' @'
const { testLimit } = require(HARNESS);
testLimit(2);
// The first ends at 3 s, while the second (2 s to 3.5 s) runs.
test('ends after its limit', async () => { await new Promise(r => setTimeout(r, 3000)); });
test('waits while the late one ends', async () => { await new Promise(r => setTimeout(r, 1500)); });
run('late');
'@
        $r = Invoke-HangFixture $file
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'late: 1/2 passed, 1 FAILED' -Because "the late test failed once and must not also pass. Output: $($r.Text)"
    }

    It 'the default limit for one test is well above the slowest test (about 1 second, measured 2026-11-07)' {
        . (Join-Path $script:repoRoot 'tests' 'unit' '_CodeOnly.ps1')
        $code = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'tests' 'js' '_harness.js')
        $code | Should -Match 'let testLimitMs = (\d+) \* 1000;'
        $null = $code -match 'let testLimitMs = (\d+) \* 1000;'
        [int]$Matches[1] | Should -BeGreaterOrEqual 30 -Because 'a slow runner must not fail a test that works'
        [int]$Matches[1] | Should -BeLessThan 120 -Because 'the limit for one test must come before the runner limit for its file, so the line names the test'
    }
}
