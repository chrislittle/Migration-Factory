#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# TEST-BASH-WSL-1 (2026-11-15): the tests for the helper every shell
# test runs bash through (tests/unit/_TestBash.ps1). On a Windows PC a start
# of Git's bash takes up to 2.4 s, so the helper takes WSL bash there - and a
# wrong path or a variable that does not cross into WSL would make every shell
# test test nothing, or fail for a reason that is not the script's.
BeforeDiscovery {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:testBash = Get-VmfTestBash
}

BeforeAll {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:testBash = Get-VmfTestBash
}

Describe 'TEST-BASH-WSL-1: a Windows path in the form that bash reads' {

    It 'WSL reads a drive path under its mount root, with the drive letter in lower case' {
        ConvertTo-VmfTestBashPath -Path 'C:\dev-work\wt\tests' -Kind wsl -MountRoot '/mnt/' | Should -BeExactly '/mnt/c/dev-work/wt/tests'
        ConvertTo-VmfTestBashPath -Path 'D:/x y/z.sh' -Kind wsl -MountRoot '/mnt/' | Should -BeExactly '/mnt/d/x y/z.sh'
        ConvertTo-VmfTestBashPath -Path 'C:\' -Kind wsl -MountRoot '/mnt/' | Should -BeExactly '/mnt/c/'
        ConvertTo-VmfTestBashPath -Path 'C:' -Kind wsl -MountRoot '/mnt/' | Should -BeExactly '/mnt/c/'
    }

    It 'WSL uses the mount root the probe found, not a fixed one' {
        ConvertTo-VmfTestBashPath -Path 'C:\a\b' -Kind wsl -MountRoot '/' | Should -BeExactly '/c/a/b'
        ConvertTo-VmfTestBashPath -Path 'C:\a\b' -Kind wsl -MountRoot '/win' | Should -BeExactly '/win/c/a/b'
    }

    It 'Git''s bash reads /c/x/y, a form that never goes through its /tmp mount' {
        ConvertTo-VmfTestBashPath -Path 'C:\Users\x\AppData\Local\Temp\vmf-1\bin' -Kind git | Should -BeExactly '/c/Users/x/AppData/Local/Temp/vmf-1/bin'
    }

    It 'a native bash gets the path unchanged' {
        ConvertTo-VmfTestBashPath -Path '/tmp/vmf-1/bin' -Kind native | Should -BeExactly '/tmp/vmf-1/bin'
    }

    It 'a path that is already a bash path, or relative, keeps its words and gets forward slashes' {
        ConvertTo-VmfTestBashPath -Path '/mnt/c/x' -Kind wsl -MountRoot '/mnt/' | Should -BeExactly '/mnt/c/x'
        ConvertTo-VmfTestBashPath -Path 'linux\neutral-mark.sh' -Kind git | Should -BeExactly 'linux/neutral-mark.sh'
    }

    It 'a UNC path is refused: no bash form reads it the same way' {
        { ConvertTo-VmfTestBashPath -Path '\\server\share\x' -Kind wsl -MountRoot '/mnt/' } | Should -Throw '*UNC*'
    }
}

Describe 'AN-TRAFFIC-VERIFY-FLAKY-1: no unit test gives bash a path that cygpath made' {
    # MEASURED 2026-11-28: Git's bash mounts /tmp on the temp folder of the
    # FIRST of its processes that is alive, and every later process uses that
    # mount while any of them lives. The suite gives each group of test files
    # its own temp folder (SUITE-TEMP-1). So `cygpath -u` of a path under the
    # temp folder can give /tmp/<rest> in one process, and the next bash, which
    # started while another group's bash was alive, reads /tmp/<rest> in the
    # temp folder of that group: the stand-ins are not found, and the script
    # under test reads "unknown" or has no systemctl. ConvertTo-VmfTestBashPath
    # gives /c/<rest>, which no mount changes.
    BeforeAll {
        # ON-DEMAND-RUNNERS-1: the files in the folders below tests/unit too
        # (tests/unit/OnDemandRunners was the first).
        $script:cygpathFiles = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File -Recurse | Where-Object Name -ne 'TestBash.Tests.ps1')
    }

    It 'ON-DEMAND-RUNNERS-1: it reads the files in the folders below tests/unit' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot 'OnDemandRunners'))) {
        $below = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'OnDemandRunners')) + [System.IO.Path]::DirectorySeparatorChar
        @($script:cygpathFiles | Where-Object { $_.FullName.StartsWith($below, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -BeGreaterThan 10
    }

    It 'no file in tests/unit runs cygpath' {
        . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
        $files = $script:cygpathFiles
        $files.Count | Should -BeGreaterThan 100 -Because 'the check reads the unit test files, not an empty folder'
        $users = @($files | Where-Object { (Get-VmfCodeOnly -Path $_.FullName) -match '\bcygpath\b' } | ForEach-Object Name)
        $users | Should -BeNullOrEmpty -Because 'a path for bash goes through ConvertTo-VmfTestBashPath (tests/unit/_TestBash.ps1)'
    }
}

Describe 'TEST-BASH-WSL-1: the probe of WSL' {

    It 'reads the mount root from a probe of a user that is not root' {
        ConvertFrom-VmfWslProbe -Text "5.3.9(1)-release|1000|/mnt/c/`n" | Should -BeExactly '/mnt/'
        ConvertFrom-VmfWslProbe -Text "5.1.16(1)-release|1000|/c/" | Should -BeExactly '/'
    }

    It 'refuses root: the guest scripts would change the distribution' {
        ConvertFrom-VmfWslProbe -Text '5.3.9(1)-release|0|/mnt/c/' | Should -BeNullOrEmpty
    }

    It 'refuses an answer that is not the probe line (no distribution, no bash, no wslpath)' {
        ConvertFrom-VmfWslProbe -Text '' | Should -BeNullOrEmpty
        ConvertFrom-VmfWslProbe -Text $null | Should -BeNullOrEmpty
        ConvertFrom-VmfWslProbe -Text 'Windows Subsystem for Linux has no installed distributions.' | Should -BeNullOrEmpty
        ConvertFrom-VmfWslProbe -Text '|1000|/mnt/c/' | Should -BeNullOrEmpty
        ConvertFrom-VmfWslProbe -Text '5.3.9(1)-release|1000|' | Should -BeNullOrEmpty
    }
}

Describe 'TEST-BASH-WSL-1: which bash' {

    BeforeAll {
        $script:sel = @{ GitBash = 'C:\Program Files\Git\bin\bash.exe'; WslExe = 'C:\Windows\System32\wsl.exe'; WslMountRoot = '/mnt/' }
    }

    It 'Linux uses its own bash, as before, whatever else is set' {
        $b = Select-VmfTestBash -OnWindows $false -NativeBash '/usr/bin/bash' -Want 'wsl' -InCi $true
        $b.Kind | Should -Be 'native'
        $b.Exe | Should -Be '/usr/bin/bash'
        @($b.Prefix).Count | Should -Be 0
        Select-VmfTestBash -OnWindows $false -NativeBash '' | Should -BeNullOrEmpty
    }

    It 'Windows with WSL bash, on a PC: WSL, started as wsl.exe -e bash' {
        $b = Select-VmfTestBash -OnWindows $true -InCi $false @script:sel
        $b.Kind | Should -Be 'wsl'
        $b.Exe | Should -Be 'C:\Windows\System32\wsl.exe'
        @($b.Prefix) | Should -Be @('-e', 'bash')
        $b.MountRoot | Should -Be '/mnt/'
    }

    It 'Windows with no usable WSL: Git''s bash, as before' {
        $b = Select-VmfTestBash -OnWindows $true -InCi $false -GitBash $script:sel.GitBash -WslExe $script:sel.WslExe -WslMountRoot ''
        $b.Kind | Should -Be 'git'
        $b.Exe | Should -Be $script:sel.GitBash
        @($b.Prefix).Count | Should -Be 0
    }

    It 'GitHub Actions on Windows: Git''s bash, as before, even with WSL there' {
        (Select-VmfTestBash -OnWindows $true -InCi $true @script:sel).Kind | Should -Be 'git'
    }

    It 'VMF_TEST_BASH forces one, and a forced one that is absent is no bash (the test skips)' {
        (Select-VmfTestBash -OnWindows $true -InCi $false -Want 'git' @script:sel).Kind | Should -Be 'git'
        (Select-VmfTestBash -OnWindows $true -InCi $true -Want 'WSL' @script:sel).Kind | Should -Be 'wsl'
        Select-VmfTestBash -OnWindows $true -InCi $false -Want 'wsl' -GitBash $script:sel.GitBash | Should -BeNullOrEmpty
    }

    It 'no bash at all is $null' {
        Select-VmfTestBash -OnWindows $true -InCi $false | Should -BeNullOrEmpty
    }

    It 'Get-VmfTestBash asks the probe once a session, and asks again when VMF_TEST_BASH changes' {
        $saved = $global:VmfTestBashChoice
        $savedWant = $env:VMF_TEST_BASH
        try {
            $global:VmfTestBashChoice = @{ Key = "|$("$env:GITHUB_ACTIONS" -eq 'true')"; Value = 'cached' }
            $env:VMF_TEST_BASH = ''
            Get-VmfTestBash | Should -Be 'cached'
            $env:VMF_TEST_BASH = 'none-such'
            Get-VmfTestBash | Should -Not -Be 'cached'
        }
        finally { $global:VmfTestBashChoice = $saved; $env:VMF_TEST_BASH = $savedWant }
    }
}

Describe 'TEST-BASH-WSL-1: a script run through the helper' -Skip:(-not $script:testBash) {

    It 'gets the variables the test sets, and the test''s own variables are put back after it' {
        $env:VMF_TBW_KEEP = 'before'
        try {
            $out = Invoke-VmfTestBash -ArgumentList @('-c', 'printf "%s|%s|%s" "$VMF_TBW_ONE" "$VMF_TBW_TWO" "$VMF_TBW_KEEP"') -Environment @{ VMF_TBW_ONE = 'a b'; VMF_TBW_TWO = "x'y"; VMF_TBW_KEEP = 'during' }
            ($out -join "`n") | Should -BeExactly "a b|x'y|during"
            $env:VMF_TBW_KEEP | Should -Be 'before'
            $env:VMF_TBW_ONE | Should -BeNullOrEmpty
        }
        finally { Remove-Item env:VMF_TBW_KEEP -ErrorAction SilentlyContinue }
    }

    It 'WSLENV is as it was after the call' {
        $saved = $env:WSLENV
        $null = Invoke-VmfTestBash -ArgumentList @('-c', 'true') -Environment @{ VMF_TBW_ONE = '1' }
        $env:WSLENV | Should -Be $saved
    }

    It 'gives back the script''s exit code, and its stderr apart from stdout' {
        $out = Invoke-VmfTestBash -ArgumentList @('-c', 'echo out; echo err >&2; exit 7') 2>$null
        $LASTEXITCODE | Should -Be 7
        @($out) | Should -Be @('out')
    }

    It 'runs a script at a converted path, with an argument that holds a space' {
        $dir = Join-Path $TestDrive 'a b'
        $null = New-Item -ItemType Directory -Path $dir
        $file = Join-Path $dir 's.sh'
        [System.IO.File]::WriteAllText($file, "#!/bin/bash`nprintf '%s' `"`$1`"`n")
        $out = Invoke-VmfTestBash -ArgumentList @((ConvertTo-VmfTestBashPath -Path $file), 'one two')
        ($out -join '') | Should -BeExactly 'one two'
        $LASTEXITCODE | Should -Be 0
    }

    It 'a file the test writes is read back by bash at the converted path, and bash writes where the test reads' {
        $in = Join-Path $TestDrive 'in.txt'
        [System.IO.File]::WriteAllText($in, "line`n")
        $outFile = Join-Path $TestDrive 'out.txt'
        $null = Invoke-VmfTestBash -ArgumentList @('-c', 'cat "$IN" > "$OUT"') -Environment @{ IN = (ConvertTo-VmfTestBashPath -Path $in); OUT = (ConvertTo-VmfTestBashPath -Path $outFile) }
        [System.IO.File]::ReadAllText($outFile) | Should -BeExactly "line`n"
    }
}

# SHELL-STANDIN-LIMIT-1: every call of the test bash has a time limit. Before,
# Invoke-VmfTestBash started bash with `& $Bash.Exe` and waited for ever: a
# bash that hung held the test file, its CI share and every builder waiting
# for a suite slot, and no line named bash. The call now goes through
# Invoke-VmfBoundedProcess (tests/unit/_BoundedProcess.ps1), and gives back
# what the native call gave: stdout lines, stderr on the error stream, and
# $LASTEXITCODE.
Describe 'SHELL-STANDIN-LIMIT-1: a call of the test bash has a fixed time limit' -Skip:(-not $script:testBash) {

    # 60 seconds of sleep against a limit of 2: with no limit the call ends
    # after 60 seconds with no error, and fails both assertions.
    It 'a bash that does not end in its limit is stopped, and the call says the limit' -Tag 'TimeBound' {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = $null
        try { $null = Invoke-VmfTestBash -ArgumentList @('-c', 'sleep 60') -TimeoutSeconds 2 } catch { $err = $_.Exception.Message }
        $clock.Stop()
        $err | Should -BeLike 'SHELL-STANDIN-LIMIT-1: the test bash did not end in 2 seconds, and it was stopped.*'
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 40 -Because 'the call ends at its limit, not when the sleep of 60 seconds ends'
    }
    # bash ends at once, but leaves a sleep of 40 seconds in the background.
    # Under Git's bash (measured) and, not measured, a Linux bash the sleep holds the output pipe open: the
    # native call waited for it, and this call reads for 10 seconds, then
    # says so. Under WSL, wsl.exe ends with bash and the pipe closes
    # (measured), so the call gives the output at once.
    It 'a bash that leaves a process holding its output open: the call says so after 10 seconds, not 40' -Tag 'TimeBound' {
        # The sleep writes its process id, in the process table of this bash,
        # and the finally stops it there, also when an assertion fails: under
        # Git's bash it outlives bash and the kill of its tree
        # (TEST-BASH-KILL-ORPHAN-1).
        $pidFile = Join-Path $TestDrive ('held-{0}.pid' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $pidUnix = ConvertTo-VmfTestBashPath -Path $pidFile -Kind $script:testBash.Kind -MountRoot $script:testBash.MountRoot
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $err = $null
        $out = $null
        try {
            try { $out = Invoke-VmfTestBash -ArgumentList @('-c', "sleep 40 & echo `$! > '$pidUnix'; echo started") } catch { $err = $_.Exception.Message }
            $clock.Stop()
            if ($script:testBash.Kind -ne 'wsl') {
                $err | Should -BeLike 'SHELL-STANDIN-LIMIT-1: the test bash ended, but a process it started kept its output open.*'
            }
            else {
                $err | Should -BeNullOrEmpty
                @($out) | Should -Be @('started')
            }
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 32 -Because 'the read of the output has a limit of 10 seconds'
        }
        finally {
            if (Test-Path -LiteralPath $pidFile) {
                $held = ([System.IO.File]::ReadAllText($pidFile)).Trim()
                if ($held -match '^[0-9]+$') { $null = Invoke-VmfTestBash -ArgumentList @('-c', "kill -KILL $held 2>/dev/null; true") -TimeoutSeconds 30 }
            }
        }
    }


    It 'a call that gives no limit has one of 300 seconds' {
        $param = @((Get-Command Invoke-VmfTestBash).ScriptBlock.Ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.ParameterAst] -and $a.Name.VariablePath.UserPath -eq 'TimeoutSeconds' }, $true))
        $param.Count | Should -Be 1
        $param[0].DefaultValue.Extent.Text | Should -Be '300'
    }

    It 'stderr is on the error stream as before: 2>&1 keeps it, and ErrorActionPreference Stop does not stop on it' {
        $ErrorActionPreference = 'Stop'
        $all = @(Invoke-VmfTestBash -ArgumentList @('-c', 'echo out; echo err >&2; exit 3') 2>&1)
        $LASTEXITCODE | Should -Be 3
        @($all | Where-Object { $_ -is [string] }) | Should -Be @('out')
        @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) | Should -Be @('err')
    }

    It 'stdout comes back line by line, as the native call gave it: a blank line kept, no line for the last line break' {
        $out = @(Invoke-VmfTestBash -ArgumentList @('-c', 'printf "a\n\nb\n"'))
        $out | Should -Be @('a', '', 'b')
        $out = @(Invoke-VmfTestBash -ArgumentList @('-c', 'printf "a\r\nb"'))
        $out | Should -Be @('a', 'b')
        $out = Invoke-VmfTestBash -ArgumentList @('-c', 'true')
        $out | Should -BeNullOrEmpty
    }

    It 'a variable given an empty value is not set in bash, as before' {
        $env:VMF_TBW_EMPTY = 'outside'
        try {
            $out = Invoke-VmfTestBash -ArgumentList @('-c', 'printf "[%s]" "${VMF_TBW_EMPTY-unset}"') -Environment @{ VMF_TBW_EMPTY = '' }
            ($out -join '') | Should -BeExactly '[unset]'
            $env:VMF_TBW_EMPTY | Should -Be 'outside'
        }
        finally { Remove-Item env:VMF_TBW_EMPTY -ErrorAction SilentlyContinue }
    }
}

# TEST-BASH-KILL-ORPHAN-1: the caller path. Invoke-VmfTestBash with Git's bash
# at its limit: before, the sleep that bash had started stayed after the kill.
Describe 'TEST-BASH-KILL-ORPHAN-1: Invoke-VmfTestBash at its limit leaves no process of Git''s bash' -Skip:(-not ($IsWindows -and (Get-VmfGitBashPath))) {
    It 'the call says the limit, and the sleep that bash started is gone' {
        $git = Select-VmfTestBash -OnWindows $true -Want 'git' -GitBash (Get-VmfGitBashPath)
        $token = [string](Get-Random -Minimum 1000000 -Maximum 9999999)
        $mark = Join-Path $TestDrive "started-$token"
        $markBash = ConvertTo-VmfTestBashPath -Path $mark -Kind $git.Kind -MountRoot $git.MountRoot
        try {
            $err = $null
            try { $null = Invoke-VmfTestBash -Bash $git -ArgumentList @('-c', "sleep $token & echo `$! > '$markBash'; wait") -TimeoutSeconds 8 } catch { $err = $_.Exception.Message }
            $err | Should -BeLike 'SHELL-STANDIN-LIMIT-1: the test bash did not end in 8 seconds, and it was stopped.*'
            Test-Path -LiteralPath $mark | Should -BeTrue -Because 'bash started the sleep before the limit, or this measured nothing'
            $left = @()
            for ($i = 0; $i -lt 50; $i++) {
                $left = @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%$token%'" | Where-Object { $_.CommandLine -notmatch 'Win32_Process' })
                if ($left.Count -eq 0) { break }
                [System.Threading.Thread]::Sleep(200)
            }
            ($left | ForEach-Object { "$($_.ProcessId) $($_.CommandLine)" }) -join '; ' | Should -BeNullOrEmpty -Because 'the kill at the limit ends every process that bash started'
        }
        finally {
            Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%$token%'" | Where-Object { $_.ProcessId -ne $PID } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        }
    }
}
