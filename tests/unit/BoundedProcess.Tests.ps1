#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# CHILD-PROCESS-LIMIT-1: tests/unit/_BoundedProcess.ps1 is the one way a test
# starts a program and waits for it. These run real pwsh children, so each
# rule is shown on a real process: the exit code and both pipes, arguments
# that hold a space or a quote, the kill of the whole tree at the limit, a
# pipe that a left process holds open, and a test stopped during the wait.

BeforeAll {
    . (Join-Path $PSScriptRoot '_BoundedProcess.ps1')
    $script:pwsh = [Environment]::ProcessPath

    # A small script file for a child pwsh; its path.
    function New-ChildScript([string]$Name, [string]$Body) {
        $file = Join-Path $TestDrive $Name
        [System.IO.File]::WriteAllText($file, $Body)
        $file
    }

    # Waits, by count, for a process to be gone; true when it is gone.
    function Wait-Gone([int]$Id) {
        for ($i = 0; $i -lt 100; $i++) {
            try { $null = [System.Diagnostics.Process]::GetProcessById($Id) } catch { return $true }
            [System.Threading.Thread]::Sleep(100)
        }
        $false
    }

    # Reads the process ids a child wrote ("<child> <grandchild>"), or @().
    function Read-Ids([string]$File) {
        if (-not (Test-Path -LiteralPath $File)) { return @() }
        $t = [System.IO.File]::ReadAllText($File).Trim()
        if ($t -notmatch '^\d+ \d+$') { return @() }
        @($t -split ' ' | ForEach-Object { [int]$_ })
    }

    function Stop-Ids([int[]]$Ids) {
        foreach ($id in $Ids) { try { [System.Diagnostics.Process]::GetProcessById($id).Kill($true) } catch { $null = $_ } }
    }

    # A child that starts a grandchild, writes both ids to $IdFile (through a
    # temporary file and a rename, so a half-written file is never read), and
    # then sleeps. With -Leave it ends at once instead, and the grandchild,
    # which holds the child's stdout, stays.
    function New-TreeScript([string]$IdFile, [switch]$Leave) {
        $q = $IdFile -replace "'", "''"
        $end = if ($Leave) { 'exit 0' } else { 'Start-Sleep -Seconds 600' }
        New-ChildScript ("tree-{0}.ps1" -f [guid]::NewGuid().ToString('n').Substring(0, 8)) @"
`$g = [System.Diagnostics.Process]::Start('$($script:pwsh -replace "'", "''")', '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 600')
[System.IO.File]::WriteAllText('$q.tmp', "`$PID `$(`$g.Id)")
[System.IO.File]::Move('$q.tmp', '$q')
$end
"@
    }
}

Describe 'CHILD-PROCESS-LIMIT-1: Invoke-VmfBoundedProcess' {

    It 'reads both pipes at once: a program that fills stderr before it writes stdout still ends' {
        # About 1 MB on stderr is far more than a pipe holds. A helper that
        # reads stderr only after stdout ended, or after the exit, leaves the
        # program blocked on its stderr write, and the call ends at the limit.
        $file = New-ChildScript 'fills-stderr.ps1' "[Console]::Error.Write([string]::new([char]'e', 1048576)); [Console]::Out.Write('out-after'); exit 0"
        $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file) -TimeoutSeconds 120
        $r.TimedOut | Should -BeFalse -Because 'the program must not block on a full stderr pipe'
        $r.ExitCode | Should -Be 0
        $r.Output | Should -BeExactly 'out-after'
        $r.Error.Length | Should -Be 1048576
        ($r.Error -replace 'e', '') | Should -BeExactly ''
    }

    It 'starts the program inside the try, so a stop during the start reaches the finally' {
        # A stop that lands inside Process.Start cannot be timed in a test
        # without a race, so this reads the helper's own syntax tree: the
        # Start call sits in the try body, and no static Process.Start is left.
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '_BoundedProcess.ps1'), [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-VmfBoundedProcess' }, $true)
        $calls = @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'Start' }, $true))
        $calls.Count | Should -Be 1 -Because 'one Start of the program'
        $calls[0].Static | Should -BeFalse -Because 'a static Process.Start gives the object only after the start'
        # The try whose finally kills the program; exactly one try has a finally,
        # so a second small try around the start cannot stand in for it.
        $tries = @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally }, $true))
        $tries.Count | Should -Be 1 -Because 'one try with a finally guards the program'
        $try = $tries[0]
        # TEST-BASH-KILL-ORPHAN-1: the finally kills through the one stop
        # function, which ends the job and then the tree.
        $try.Finally.Extent.Text | Should -Match 'Stop-VmfBoundedProcessTree' -Because 'that finally is the one that kills the program'
        $stop = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Stop-VmfBoundedProcessTree' }, $true)
        $stop.Body.Extent.Text | Should -Match '\.Kill\(\$true\)' -Because 'the stop function kills the tree'
        $stop.Body.Extent.Text | Should -Match '\[VmfTestJobObject\]::Terminate\(' -Because 'and the job'
        $inTry = $calls[0].Extent.StartOffset -ge $try.Body.Extent.StartOffset -and $calls[0].Extent.EndOffset -le $try.Body.Extent.EndOffset
        $inTry | Should -BeTrue -Because 'the Start call must be inside the try that the finally guards'
    }
    It 'gives the exit code, stdout and stderr of a program that ends' {
        $file = New-ChildScript 'ends.ps1' "[Console]::Out.Write('out-text'); [Console]::Error.Write('err-text'); exit 7"
        $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file) -TimeoutSeconds 120
        $r.TimedOut | Should -BeFalse -Because $r.Text
        $r.ExitCode | Should -Be 7
        $r.Output | Should -Be 'out-text'
        $r.Error | Should -Be 'err-text'
        $r.Text | Should -Be "out-text`nerr-text"
        $r.ProcessId | Should -BeGreaterThan 0
    }

    It 'passes each argument whole, with its spaces and quotes' {
        $file = New-ChildScript 'args.ps1' "[Console]::Out.Write((`$args | ForEach-Object { '[' + `$_ + ']' }) -join '')"
        $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file, 'a b', 'c"d', '') -TimeoutSeconds 120
        $r.ExitCode | Should -Be 0 -Because $r.Text
        $r.Output | Should -Be '[a b][c"d][]'
    }

    It 'sets and removes the variables it is given, for the program only' {
        $file = New-ChildScript 'env.ps1' "[Console]::Out.Write(`"`$env:VMF_BP_SET|`$([string]::IsNullOrEmpty(`$env:VMF_BP_GONE))`")"
        $env:VMF_BP_GONE = 'here'
        try {
            $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file) -TimeoutSeconds 120 -Environment @{ VMF_BP_SET = 'x y'; VMF_BP_GONE = $null }
        }
        finally { Remove-Item Env:VMF_BP_GONE -ErrorAction SilentlyContinue }
        $r.Output | Should -Be 'x y|True' -Because $r.Text
        $env:VMF_BP_SET | Should -BeNullOrEmpty -Because 'the test process keeps its own variables'
    }

    It 'refuses a limit of 0' {
        { Invoke-VmfBoundedProcess -FilePath $script:pwsh -TimeoutSeconds 0 } | Should -Throw
    }

    It 'kills the program and the process it started at the limit, and says it timed out' -Tag 'TimeBound' {
        # The limit is the thing tested, so the test needs both processes
        # alive before it. While the id file is missing (pwsh started too
        # slowly on a cold machine), it runs again with a longer limit; it
        # never runs again because a check failed.
        $ids = @()
        $r = $null
        $limit = 0
        try {
            foreach ($limit in 5, 20, 60) {
                $idFile = Join-Path $TestDrive ("ids-{0}.txt" -f $limit)
                $file = New-TreeScript $idFile
                $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file) -TimeoutSeconds $limit -DrainSeconds 10
                $ids = Read-Ids $idFile
                if ($ids.Count -eq 2) { break }
            }
            $ids.Count | Should -Be 2 -Because "the child never wrote its ids, so this measured nothing. Last output: $($r.Text)"
            $r.TimedOut | Should -BeTrue
            $r.ExitCode | Should -BeNullOrEmpty -Because 'a program that was killed has no exit code of its own'
            $r.ProcessId | Should -Be $ids[0]
            Wait-Gone $ids[0] | Should -BeTrue -Because 'the program is killed at the limit'
            Wait-Gone $ids[1] | Should -BeTrue -Because 'the process the program started is killed with it'
            $r.Text | Should -Not -Match 'not read' -Because 'the tree was killed at the limit, so no process held the pipes and both were read to their end'
            $r.Seconds | Should -BeGreaterOrEqual $limit -Because 'it waits the whole limit'
            $r.Seconds | Should -BeLessThan ($limit + 15) -Because "it ends near the limit of $limit s, not when the program's sleep of 600 s ends"
        }
        finally { Stop-Ids $ids }
    }

    It 'a process the program left holding its output does not hold the call: the read ends after DrainSeconds' -Tag 'TimeBound' {
        $idFile = Join-Path $TestDrive 'left.txt'
        $file = New-TreeScript $idFile -Leave
        $ids = @()
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file) -TimeoutSeconds 120 -DrainSeconds 2
            $clock.Stop()
            $ids = Read-Ids $idFile
            $ids.Count | Should -Be 2 -Because $r.Text
            $r.TimedOut | Should -BeFalse
            $r.ExitCode | Should -Be 0
            $r.Output | Should -BeNullOrEmpty -Because 'the grandchild still holds stdout open, so the read did not end'
            $r.Text | Should -Match 'not read: the pipe stayed open'
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 40 -Because 'the call does not wait for the 600 s sleep of the process that holds the pipe'
        }
        finally { Stop-Ids $ids }
    }

    It 'a test stopped during the wait leaves no process running' {
        $idFile = Join-Path $TestDrive 'stopped.txt'
        $file = New-TreeScript $idFile
        $ps = [powershell]::Create()
        $ids = @()
        try {
            $null = $ps.AddScript(". '$((Join-Path $PSScriptRoot '_BoundedProcess.ps1') -replace "'", "''")'").AddStatement()
            $null = $ps.AddCommand('Invoke-VmfBoundedProcess').AddParameter('FilePath', $script:pwsh).AddParameter('ArgumentList', @('-NoProfile', '-NonInteractive', '-File', $file)).AddParameter('TimeoutSeconds', 600)
            $handle = $ps.BeginInvoke()
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            while ($clock.Elapsed.TotalSeconds -lt 90 -and (Read-Ids $idFile).Count -ne 2) { [System.Threading.Thread]::Sleep(100) }
            $ids = Read-Ids $idFile
            $ids.Count | Should -Be 2 -Because 'the child must be running before the stop'
            $stop = $ps.BeginStop($null, $null)
            $stop.AsyncWaitHandle.WaitOne(30000) | Should -BeTrue -Because 'the wait takes short steps, so a stop ends it'
            $handle.IsCompleted | Should -BeTrue
            Wait-Gone $ids[0] | Should -BeTrue -Because 'the finally kills the program when the test is stopped'
            Wait-Gone $ids[1] | Should -BeTrue -Because 'and the process it started'
        }
        finally {
            Stop-Ids $ids
            $ps.Dispose()
        }
    }
}

# TEST-BASH-KILL-ORPHAN-1: under Git's bash, Process.Kill($true) at the limit
# left a process that bash had started running (measured: a foreground, a
# background and a subshell sleep each stayed). Cygwin starts a new Windows
# process at each fork and exec, so the Windows tree the kill reads no longer
# holds it. On Windows the program now runs in a job object, made suspended
# and run only after it joined, and the kill at the limit ends every process
# in the job. Each case finds what is left by a number no other process has
# in its command line, read from the process list after the kill.
Describe 'TEST-BASH-KILL-ORPHAN-1: at the limit, no process that Git''s bash started is left' -Skip:(-not ($IsWindows -and (& { . (Join-Path $PSScriptRoot '_TestBash.ps1'); Get-VmfGitBashPath }))) {
    BeforeAll {
        . (Join-Path $PSScriptRoot '_TestBash.ps1')
        $script:gitBash = Get-VmfGitBashPath
        # The processes whose command line holds the number; a forked bash
        # keeps the command line of its parent, so a left subshell shows too.
        function Get-Left([string]$Token) {
            @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%$Token%'" | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -notmatch 'Win32_Process' })
        }
        # Waits, by count, for none to be left; gives what is still there.
        function Wait-NoneLeft([string]$Token) {
            $left = @()
            for ($i = 0; $i -lt 50; $i++) {
                $left = Get-Left $Token
                if ($left.Count -eq 0) { return @() }
                [System.Threading.Thread]::Sleep(200)
            }
            $left
        }
        # A path in the form Git's bash reads.
        function ConvertTo-GitPath([string]$Path) { ConvertTo-VmfTestBashPath -Path $Path -Kind 'git' }
    }

    It 'a <Name> sleep that bash started ends with bash at the limit' -ForEach @(
        @{ Name = 'foreground'; Command = 'echo $$ > ''{1}''; sleep {0}; echo done' }
        @{ Name = 'background'; Command = 'sleep {0} & echo $! > ''{1}''; wait' }
        @{ Name = 'subshell'; Command = '( echo $BASHPID > ''{1}''; sleep {0}; echo x ); echo done' }
    ) {
        $token = [string](Get-Random -Minimum 1000000 -Maximum 9999999)
        $mark = Join-Path $TestDrive "started-$token"
        try {
            $r = Invoke-VmfBoundedProcess -FilePath $script:gitBash -ArgumentList @('-c', ($Command -f $token, (ConvertTo-GitPath $mark))) -TimeoutSeconds 8 -DrainSeconds 5
            $r.TimedOut | Should -BeTrue -Because $r.Text
            Test-Path -LiteralPath $mark | Should -BeTrue -Because 'bash started the process before the limit, or this measured nothing'
            $left = Wait-NoneLeft $token
            ($left | ForEach-Object { "$($_.ProcessId) $($_.CommandLine)" }) -join '; ' | Should -BeNullOrEmpty -Because 'the kill at the limit ends every process that bash started'
        }
        finally { Get-Left $token | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
    }

    It 'the program joins the job before it runs its first instruction' {
        # No window is left between the start and the join: the program is
        # made suspended, and it was still suspended when it joined. With
        # Process.Start it ran up to 2 ms before the join (measured), and a
        # fork in that time was outside the job.
        foreach ($run in 1..3) {
            $r = Invoke-VmfBoundedProcess -FilePath $script:gitBash -ArgumentList @('-c', 'sleep 0 & wait; echo ok') -TimeoutSeconds 30
            $r.ExitCode | Should -Be 0 -Because $r.Text
            $r.InJob | Should -BeTrue -Because 'the program joined the job'
            $r.JoinedBeforeRun | Should -BeTrue -Because 'the program was suspended when it joined, so nothing it started ran outside the job'
        }
    }

    It 'with no job (<Fault>), the program still runs, a warning says so, and the tree kill still ends it at the limit' -ForEach @(
        @{ Fault = 'create' }
        @{ Fault = 'assign' }
    ) {
        # The program writes before it waits: a program made suspended and
        # never resumed writes nothing.
        $VmfBoundedProcessJobFault = $Fault
        $warnings = $null
        $cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
        $r = Invoke-VmfBoundedProcess -FilePath $cmd -ArgumentList @('/c', 'echo ran& ping -n 60 127.0.0.1 >nul') -TimeoutSeconds 8 -DrainSeconds 5 -WarningVariable warnings -WarningAction SilentlyContinue
        $r.TimedOut | Should -BeTrue -Because $r.Text
        $r.Output | Should -Match '(?m)^ran\s*$' -Because 'the program ran before the limit'
        $r.InJob | Should -BeFalse
        $r.JoinedBeforeRun | Should -BeFalse
        @($warnings).Count | Should -Be 1
        "$($warnings[0])" | Should -BeLike '*runs outside a job object*kill ends only its process tree*' -Because 'the fallback is said, not silent'
        Wait-Gone $r.ProcessId | Should -BeTrue -Because 'the tree kill still ends the program'
    }

    It 'with a job, no warning is written' {
        $warnings = $null
        $r = Invoke-VmfBoundedProcess -FilePath $script:gitBash -ArgumentList @('-c', 'exit 0') -TimeoutSeconds 30 -WarningVariable warnings
        $r.InJob | Should -BeTrue
        @($warnings).Count | Should -Be 0
    }

    It 'a throw between the start and the second reader closes both pipe handles and ends the program' {
        $VmfBoundedProcessJobFault = 'reader'
        $token = [string](Get-Random -Minimum 1000000 -Maximum 9999999)
        $caught = $null
        try {
            try { $null = Invoke-VmfBoundedProcess -FilePath $script:gitBash -ArgumentList @('-c', "sleep $token") -TimeoutSeconds 30 }
            catch { $caught = $_.Exception }
            $left = Wait-NoneLeft $token
            ($left | ForEach-Object { "$($_.ProcessId) $($_.CommandLine)" }) -join '; ' | Should -BeNullOrEmpty -Because 'the program, still suspended, is killed'
        }
        finally { Get-Left $token | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
        $caught | Should -Not -BeNullOrEmpty -Because 'the test made the second reader fail'
        $spawn = $caught.Data['spawn']
        $spawn | Should -Not -BeNullOrEmpty
        $spawn.StdOut.IsClosed | Should -BeTrue -Because 'the finally closes the stdout pipe'
        $spawn.StdErr.IsClosed | Should -BeTrue -Because 'the finally closes the stderr pipe, which no reader held yet'

    }

    It 'a program that is not there: the error names it and gives the reason Windows gave' {
        $name = 'vmf-no-such-program-' + (Get-Random)
        $caught = $null
        try { $null = Invoke-VmfBoundedProcess -FilePath $name -TimeoutSeconds 10 } catch { $caught = $_.Exception }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Message | Should -BeLike "*$name*"
        $caught.Message | Should -BeLike ('*' + [System.ComponentModel.Win32Exception]::new(2).Message + '*') -Because 'the reason Windows gave is in the text, as Process.Start gives it'
    }

    It 'the start in the job and Process.Start give the program the same arguments, variables and folder (<Name>)' -ForEach @(
        @{ Name = 'a script'; Bare = $false }
        @{ Name = 'a bare program name'; Bare = $true }
    ) {
        # The start in the job is built by hand; the fault 'create' takes
        # Process.Start. One child, run both ways, must answer the same.
        $env:VMF_BP_GONE2 = 'here'
        try {
            $answers = foreach ($fault in $null, 'create') {
                $VmfBoundedProcessJobFault = $fault
                if ($Bare) {
                    $r = Invoke-VmfBoundedProcess -FilePath 'where' -ArgumentList @('cmd') -TimeoutSeconds 60 -WarningAction SilentlyContinue
                }
                else {
                    $file = New-ChildScript 'same.ps1' "[Console]::Out.Write(((`$args | ForEach-Object { '[' + `$_ + ']' }) -join '') + '|' + `$env:VMF_BP_SET2 + '|' + [string]::IsNullOrEmpty(`$env:VMF_BP_GONE2) + '|' + (Get-Location).Path + '|' + [char]0xFC)"
                    $r = Invoke-VmfBoundedProcess -FilePath $script:pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $file, 'C:\x y\', 'a\"b', 'tail\\', '', 'q "x" \') -WorkingDirectory $TestDrive -Environment @{ VMF_BP_SET2 = 'x y'; VMF_BP_GONE2 = $null } -TimeoutSeconds 120 -WarningAction SilentlyContinue
                }
                $r.ExitCode | Should -Be 0 -Because $r.Text
                $r.InJob | Should -Be ($null -eq $fault)
                $r.Output
            }
        }
        finally { Remove-Item Env:VMF_BP_GONE2 -ErrorAction SilentlyContinue }
        $answers[0] | Should -BeExactly $answers[1]
        if ($Bare) { $answers[0] | Should -Match '(?im)\\cmd\.exe\s*$' }
        # The last field is a letter outside ASCII: the child writes it in its
        # own console code page, so only the two starts are compared there.
        else { $answers[0].Substring(0, $answers[0].LastIndexOf('|')) | Should -BeExactly ('[C:\x y\][a\"b][tail\\][][q "x" \]|x y|True|' + $TestDrive) }
    }

    It 'each start closes its handles: 30 starts leave no job, thread or pipe handle open' {
        # A handle left open for each start (the job, the thread, a pipe)
        # grows the handle count of this process by 30 or more.
        $cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
        foreach ($i in 1..3) { $null = Invoke-VmfBoundedProcess -FilePath $cmd -ArgumentList @('/c', 'exit 0') -TimeoutSeconds 30 }
        [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
        $before = [System.Diagnostics.Process]::GetCurrentProcess().HandleCount
        foreach ($i in 1..30) {
            $r = Invoke-VmfBoundedProcess -FilePath $cmd -ArgumentList @('/c', 'exit 0') -TimeoutSeconds 30
            $r.InJob | Should -BeTrue
        }
        [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect()
        $after = [System.Diagnostics.Process]::GetCurrentProcess().HandleCount
        ($after - $before) | Should -BeLessThan 15 -Because "handles before: $before, after: $after"
    }

    It 'a test stopped during the wait leaves no process that Git''s bash started' {
        # The finally path: the same job kill as at the limit.
        $token = [string](Get-Random -Minimum 1000000 -Maximum 9999999)
        $mark = Join-Path $TestDrive "stopped-$token"
        $ps = [powershell]::Create()
        try {
            $null = $ps.AddScript(". '$((Join-Path $PSScriptRoot '_BoundedProcess.ps1') -replace "'", "''")'").AddStatement()
            $null = $ps.AddCommand('Invoke-VmfBoundedProcess').AddParameter('FilePath', $script:gitBash).AddParameter('ArgumentList', @('-c', "sleep $token & echo `$! > '$(ConvertTo-GitPath $mark)'; wait")).AddParameter('TimeoutSeconds', 600)
            $handle = $ps.BeginInvoke()
            for ($i = 0; $i -lt 900 -and -not (Test-Path -LiteralPath $mark); $i++) { [System.Threading.Thread]::Sleep(100) }
            Test-Path -LiteralPath $mark | Should -BeTrue -Because 'bash must have started the sleep before the stop'
            $stop = $ps.BeginStop($null, $null)
            $stop.AsyncWaitHandle.WaitOne(30000) | Should -BeTrue -Because 'the wait takes short steps, so a stop ends it'
            $handle.IsCompleted | Should -BeTrue
            $left = Wait-NoneLeft $token
            ($left | ForEach-Object { "$($_.ProcessId) $($_.CommandLine)" }) -join '; ' | Should -BeNullOrEmpty -Because 'the finally ends every process that bash started'
        }
        finally {
            Get-Left $token | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            $ps.Dispose()
        }
    }

    It 'a program that ends by itself is not killed: what it left running keeps running' {
        # The job ends its processes only at the limit or when the test is
        # stopped, as the tree kill did, and closing the job handle ends
        # nothing. A program that ends by itself and leaves a process (a
        # server a test started on purpose) keeps it.
        $token = [string](Get-Random -Minimum 1000000 -Maximum 9999999)
        try {
            $r = Invoke-VmfBoundedProcess -FilePath $script:gitBash -ArgumentList @('-c', "sleep $token > /dev/null 2>&1 < /dev/null & echo started") -TimeoutSeconds 60 -DrainSeconds 5
            $r.TimedOut | Should -BeFalse -Because $r.Text
            $r.ExitCode | Should -Be 0 -Because $r.Text
            [System.Threading.Thread]::Sleep(1000)
            @(Get-Left $token).Count | Should -BeGreaterThan 0 -Because 'only the limit or a stop of the test kills the job'
        }
        finally { Get-Left $token | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
    }
}
