#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# LINUX-TEST-STOP-NO-LIMIT-1: the Linux tests of the guest HTTP limits sent
# TERM to a test server or a call and then waited with no limit, so one that
# ignored TERM held the Linux CI job until the job's own limit. They now stop
# a process through tests/linux/stop-limit.sh: TERM, a wait with a limit on a
# clock that only moves forward, KILL, a second wait with a limit.
#
# tests/linux/stop-limit.test.sh RUNS the helper and the stop lines lifted
# from the tests that use it; CI's Linux job runs it, and this file runs it
# under the test bash (WSL here, Git's bash in CI's Windows jobs). It has no
# near bound: each case runs under a limit far above its correct time, and a
# wait with no limit never ends, so that limit ends it.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:tsBash = Get-VmfTestBash
}

BeforeAll {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    $script:linuxDir = Join-Path $script:repoRoot 'tests' 'linux'
}

# TimeBound: the cases of stop-limit.test.sh wait on real processes, with a
# TERM limit of 4 s after each mark; a stall longer than that fails a correct
# stop, so a failed run gets its one second run alone.
Describe 'LINUX-TEST-STOP-NO-LIMIT-1: a Linux test stops what it started with a limit on each wait' -Tag 'TimeBound' -Skip:(-not $script:tsBash) {
    BeforeAll {
        $bash = Get-VmfTestBash
        $script:tsGit = $bash.Kind -eq 'git'
        $raw = Invoke-VmfTestBash -ArgumentList @((ConvertTo-VmfTestBashPath (Join-Path $script:linuxDir 'stop-limit.test.sh'))) -TimeoutSeconds 600 2>&1
        $script:tsExit = $LASTEXITCODE
        $script:tsText = @($raw | ForEach-Object { "$_" }) -join "`n"
        $script:tsPass = @($script:tsText -split "`n" | Where-Object { $_ -match '^PASS: ' } | ForEach-Object { $_.Substring(6) })
    }

    It 'the Linux test ends with no failure' {
        @($script:tsText -split "`n" | Where-Object { $_ -match '^FAIL' }) | Should -BeNullOrEmpty -Because $script:tsText
        $script:tsExit | Should -Be 0 -Because $script:tsText
        $script:tsText | Should -Match '(?m)^all passed$' -Because $script:tsText
    }

    It 'each case of the helper ran and passed' {
        foreach ($case in @(
                'a process that ends on TERM is stopped with TERM'
                'a process that ignores TERM is killed'
                'a clock that does not move: the waits end after their tries'
                'no clock: the waits end after their tries'
                'stop_server of guest-http-limit.test.sh ends with a server that ignores TERM'
                'stop_server of package-manager-limit.test.sh ends with a server that ignores TERM'
                'the EXIT trap of guest-http-limit.test.sh ends a server that ignores TERM'
                'the EXIT trap of package-manager-limit.test.sh ends a server that ignores TERM'
                'a process id that names another process gets no KILL'
                'bounded: a call is stopped near its limit'
                'bounded: a call that ends by itself is not killed')) {
            $script:tsPass | Should -Contain $case -Because $script:tsText
        }
        @($script:tsPass | Where-Object { $_ -like 'a process that does not end is reported, and each wait ends on the clock*' }).Count | Should -Be 1 -Because $script:tsText
    }

    It 'every process under the one stopped gets the TERM, and the KILL, where the test bash has pgrep' {
        if ($script:tsGit) { Set-ItResult -Skipped -Because 'Git''s bash has no pgrep; CI''s Linux job and WSL run these cases' ; return }
        $script:tsPass | Should -Contain 'a child that ignores TERM is killed with its subshell' -Because $script:tsText
        $script:tsPass | Should -Contain 'a child that ends on TERM gets the TERM' -Because $script:tsText
        $script:tsPass | Should -Contain 'a grandchild is stopped with the process above it' -Because $script:tsText
        $script:tsPass | Should -Contain 'a child started after the first read of the tree is stopped too' -Because $script:tsText
        $script:tsPass | Should -Contain 'a child found after the TERM gets the TERM' -Because $script:tsText
        $script:tsPass | Should -Contain 'a child of a new member that ends on TERM is stopped too' -Because $script:tsText
        $script:tsPass | Should -Contain 'bounded: a call that ignores TERM is killed' -Because $script:tsText
    }
}

# The shell wait in each form that `help wait` lists (wait [-fn] [-p var]
# [id ...]): with an id, a job (%1), -n, -f, -p, --, or none; behind a
# prefix that runs it (builtin, command, eval, in backticks or $( )); and
# with a redirect written with no space (wait>/dev/null). A wait with no
# limit, in any of these forms, held the Linux CI job. A wait in a word
# (ts_wait_gone, wait_file) or in a sentence ("each wait ends") is not one.
Describe 'LINUX-TEST-STOP-NO-LIMIT-1: no Linux test calls the shell wait, in any form or behind any prefix, except through ts_stop' {
    BeforeAll {
        # A call of the shell wait: the word wait where a command starts (or
        # after a prefix that runs a command, or a quote after eval), then
        # the end of the command, an argument or a redirect.
        $script:waitCall = '(?m)(?:^|[;&|({!`]|\$\(|\b(?:then|do|else|elif|if|while|until|time|builtin|command|eval|exec|nohup)\b)[ \t]*[''"]?wait(?=[ \t;&|)<>`''"]|$)'
        # The stand-in package managers of package-manager-limit.test.sh wait
        # for their own child; the bound of the test stops them, child and all.
        $script:waitAllowed = 'echo $! > "$FAKE_CHILD"; wait; exit 0'
    }

    It 'the gate finds <Line>' -ForEach @(
        @{ Line = 'wait $p' }
        @{ Line = 'wait "$p"' }
        @{ Line = 'wait ${p}' }
        @{ Line = 'wait $!' }
        @{ Line = 'wait -- "$p"' }
        @{ Line = 'wait -n' }
        @{ Line = 'wait -n "$a" "$b"' }
        @{ Line = 'wait -f "$p"' }
        @{ Line = 'wait -p done_id -n' }
        @{ Line = 'wait %1' }
        @{ Line = 'wait' }
        @{ Line = 'kill "$p"; wait' }
        @{ Line = 'kill "$p" && wait "$p"' }
        @{ Line = 'if wait "$p"; then echo ok; fi' }
        @{ Line = '( wait )' }
        @{ Line = 'for k in $a; do wait "$k"; done' }
        @{ Line = '    wait "$SRV" 2>/dev/null' }
        @{ Line = 'builtin wait "$p"' }
        @{ Line = 'command wait "$p"' }
        @{ Line = 'eval wait "$p"' }
        @{ Line = 'eval "wait $p"' }
        @{ Line = 'x=`wait "$p"`' }
        @{ Line = 'x=$(wait "$p")' }
        @{ Line = 'wait>/dev/null' }
        @{ Line = 'wait 2>/dev/null' }
        @{ Line = 'wait<&-' }
    ) {
        $Line | Should -Match $script:waitCall
    }

    It 'the gate does not find <Line>' -ForEach @(
        @{ Line = 'ts_wait_gone 1000 "$p"' }
        @{ Line = 'wait_file "$f" || exit 1' }
        @{ Line = 'gh_wait_port "$work/port" "$SRV"' }
        @{ Line = 'echo "each wait ends at its limit"' }
        @{ Line = 'waited=1' }
        @{ Line = 'await "$p"' }
        @{ Line = 'echo "the command waits for it"' }
        @{ Line = 'command -v wait_file' }
    ) {
        $Line | Should -Not -Match $script:waitCall
    }

    It 'no Linux test file calls the shell wait: each stop goes through ts_stop' {
        # The helper's own wait reaps a process only when no process has its
        # id any more.
        $files = @(Get-ChildItem $script:linuxDir -Filter '*.sh' | Where-Object Name -ne 'stop-limit.sh')
        $files.Count | Should -BeGreaterThan 3
        foreach ($file in $files) {
            $code = ((Get-VmfCodeOnly -Path $file.FullName) -replace "`r", '').Replace($script:waitAllowed, '')
            $hits = @([regex]::Matches($code, $script:waitCall) | ForEach-Object { $code.Substring($_.Index, [math]::Min(60, $code.Length - $_.Index)) })
            $hits | Should -BeNullOrEmpty -Because "$($file.Name) must stop a process through ts_stop, whose waits have a limit"
        }
    }

    It 'the helper calls the shell wait once: the reap, only when no process has the id' {
        $code = (Get-VmfCodeOnly -Path (Join-Path $script:linuxDir 'stop-limit.sh')) -replace "`r", ''
        @([regex]::Matches($code, $script:waitCall)).Count | Should -Be 1
        $code | Should -Match 'kill -0 "\$pid" 2>/dev/null \|\| wait "\$pid"'
    }
}
