#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# GUEST-PACKAGE-MANAGER-LIMIT-1: the package managers that kernel-update.sh
# starts (apt-get update and install, dnf, yum, zypper, tdnf, and the RHUI
# client update before them) download from the machine's repositories, and
# none had a limit for the whole download. apt's Acquire::http::Timeout is
# for idle time; the timeout of dnf and of yum 3 is for the connection, and
# their minrate (1000 bytes a second by default) ends only a slower transfer;
# zypper's transfer_timeout is, by libzypp's maintainer docs, time with no
# data with a cap of one hour for each transfer; tdnf sets no time limit
# unless a repository sets one. A repository or a proxy that sends one byte
# now and then held the script until Azure ended the Run Command (90 minutes).
#
# Now every package manager call goes through pm_limited, under timeout,
# with ONE limit for all of them (PM_LIMIT). These tests:
#   - run tests/linux/package-manager-limit.test.sh, which RUNS a copy of the
#     script with a limit of a few seconds against stand-ins of each package
#     manager that never end, and the real apt-get (when the test bash has
#     it) against tests/linux/http-stall-server.pl. Only under WSL or a
#     Linux bash: Git's bash, which CI's Windows jobs use, has no python3
#     (the runner image installs none) and starts each process slowly, and
#     CI's Linux job runs the same file itself;
#   - hold that no package manager is called outside pm_limited;
#   - hold the two numbers: the limit and the wait before KILL;
#   - read what the engine does with the answer: the existing failure
#     (kernelUpdateFailed), with the machine rolled back, and the detail that
#     names the limit.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:pmBash = Get-VmfTestBash
    $script:pmGitBash = [bool]($script:pmBash -and $script:pmBash.Kind -eq 'git')
    $script:pmHasApt = $false
    if ($script:pmBash -and -not $script:pmGitBash) {
        # A probe that reads nothing (a slow first start of WSL was seen once)
        # is asked again, so a test bash that has the tools never skips.
        $probe = 'echo probe; command -v apt-get >/dev/null && command -v perl >/dev/null && echo apt'
        $tools = ''
        foreach ($try in 1..3) {
            $tools = "$(Invoke-VmfTestBash -ArgumentList @('-c', $probe) 2>$null)"
            if ($tools -match 'probe') { break }
        }
        $script:pmHasApt = $tools -match '\bapt\b'
    }
}

BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    $script:scriptPath = Join-Path $script:repoRoot 'src' 'guest' 'linux' 'kernel-update.sh'
    $script:linuxTest = Join-Path $script:repoRoot 'tests' 'linux' 'package-manager-limit.test.sh'
}

Describe 'GUEST-PACKAGE-MANAGER-LIMIT-1: where the Linux test runs' {
    # Only under Git's bash, the shell of CI's Windows jobs: a skip with its reason.
    if ($script:pmGitBash) {
        It 'runs under WSL or a Linux bash; under Git''s bash CI''s Linux job runs it' {
            Set-ItResult -Skipped -Because 'Git''s bash has no python3 and starts each process slowly; CI''s Linux job runs tests/linux/package-manager-limit.test.sh'
        }
    }
}

# TimeBound (TIMING-TESTS-SWEEP-2): the Linux test holds each call to a window
# of 4.7 s to 8.5 s on a limit of 6 s, a near bound on a real clock, so these
# tests run in the group alone, after the groups that run at once.
Describe 'GUEST-PACKAGE-MANAGER-LIMIT-1: the package managers of the kernel update end at one limit' -Tag TimeBound -Skip:(-not $script:pmBash -or $script:pmGitBash) {
    BeforeAll {
        # One run of the Linux test; each It reads its lines. The variables of
        # BeforeDiscovery are not seen here, so ask the test bash again: the
        # real apt-get cases run where it has apt-get and perl.
        $probe = 'echo probe; command -v apt-get >/dev/null && command -v perl >/dev/null && echo apt'
        $tools = ''
        foreach ($try in 1..3) {
            $tools = "$(Invoke-VmfTestBash -ArgumentList @('-c', $probe) 2>$null)"
            if ($tools -match 'probe') { break }
        }
        $vars = @{}
        if ($tools -notmatch '\bapt\b') { $vars['VMF_PM_LIMIT_NO_APT'] = '1' }
        $raw = Invoke-VmfTestBash -ArgumentList @((ConvertTo-VmfTestBashPath $script:linuxTest)) -Environment $vars 2>&1
        $script:pmExit = $LASTEXITCODE
        $script:pmText = @($raw | ForEach-Object { "$_" }) -join "`n"
        $script:pmPass = @($script:pmText -split "`n" | Where-Object { $_ -match '^PASS: ' } | ForEach-Object { $_.Substring(6) })
    }

    It 'the Linux test ends with no failure' {
        @($script:pmText -split "`n" | Where-Object { $_ -match '^FAIL' }) | Should -BeNullOrEmpty -Because $script:pmText
        $script:pmExit | Should -Be 0 -Because $script:pmText
    }

    It '<Name>' -ForEach @(
        @{ Name = 'apt-get update that never ends' },
        @{ Name = 'apt-get install does not run after the limit' },
        @{ Name = 'the error starts with the package manager and the limit' },
        @{ Name = 'apt-get install that never ends' },
        @{ Name = 'dnf upgrade that never ends' },
        @{ Name = 'dnf upgrade ran' },
        @{ Name = 'dnf install that never ends' },
        @{ Name = 'yum update that never ends' },
        @{ Name = 'yum update ran' },
        @{ Name = 'zypper update that never ends' },
        @{ Name = 'tdnf install that never ends' },
        @{ Name = 'RHUI client update that never ends' },
        @{ Name = "the check 'rhui client' names the limit" },
        @{ Name = 'the kernel update does not run after the limit stopped the RHUI client update' },
        @{ Name = 'apt-get install after a slow update gets only the time that is left' },
        @{ Name = 'apt-get install ran after the slow update' },
        @{ Name = 'dnf after a slow RHUI client update gets only the time that is left' },
        @{ Name = 'apt-get that ignores TERM is killed' },
        @{ Name = 'apt-get install with a child process that never ends' },
        @{ Name = 'the child process of the package manager stops at the limit' },
        @{ Name = 'pm_limited starts nothing when the time is up (0 s ago)' },
        @{ Name = 'pm_limited starts nothing when the time is up (3 s ago)' },
        @{ Name = 'fail124 keeps its own words' },
        @{ Name = 'fail100 keeps its own words' }) {
        @($script:pmPass | Where-Object { $_ -eq $Name -or $_.StartsWith("$Name (") }) | Should -HaveCount 1 -Because $script:pmText
    }

    It 'the real apt-get <Name>' -Skip:(-not $script:pmHasApt) -ForEach @(
        @{ Name = 'against a repository that sends one byte each 0.2 s ends at the limit'; Line = 'real apt-get against a repository that sends one byte each 0.2 s' },
        @{ Name = 'that fails at once keeps its own words'; Line = 'real apt-get, a fast failure keeps its own words' }) {
        @($script:pmPass | Where-Object { $_.StartsWith("$Line (") }) | Should -HaveCount 1 -Because $script:pmText
    }
}

Describe 'GUEST-PACKAGE-MANAGER-LIMIT-1: the script' {
    It 'calls no package manager outside pm_limited' {
        # Code only, so a comment is not a call. A command in any position: the
        # start of a line, after ; | & && || ( { ! $( or a backtick, after if,
        # then, do, else, elif, while, until, exec, env, command or sudo.
        # `command -v <name>` reads only, and pm_limited itself is the one way
        # to start one. The label of a case arm (`apt-get)`) is not a call.
        $code = (Get-VmfCodeOnly -Path $script:scriptPath) -replace "`r", ''
        $code = [regex]::Replace($code, '(?ms)^pm_limited\(\) \{.*?^\}', '')
        $pm = '(?:apt-get|apt|aptitude|dnf|yum|zypper|tdnf|microdnf|"\$PM"|\$PM)'
        $label = '^\s*[A-Za-z_*|-]+\)'
        $call = '(?:^|\$\(|`|[;|&(!{]|\b(?:if|then|do|else|elif|while|until|exec|env|nohup|command|sudo|time)\s)\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:\S*/)?' + $pm + '(?:\s|$|\))'
        $bad = @($code -split "`n" | ForEach-Object { $_ -replace $label, '' } | Where-Object { $_ -match $call -and $_ -notmatch 'command -v' } | ForEach-Object { $_.Trim() })
        $bad | Should -BeNullOrEmpty
        # And the calls are there: the guard reads the script it means.
        @([regex]::Matches($code, 'pm_limited (?:apt-get|dnf|yum|zypper|tdnf|"\$PM") ')).Count | Should -Be 11
    }

    It 'the guard catches a package manager called directly' {
        # The same pattern, given lines that call one: each must be found.
        $pm = '(?:apt-get|apt|aptitude|dnf|yum|zypper|tdnf|microdnf|"\$PM"|\$PM)'
        $label = '^\s*[A-Za-z_*|-]+\)'
        $call = '(?:^|\$\(|`|[;|&(!{]|\b(?:if|then|do|else|elif|while|until|exec|env|nohup|command|sudo|time)\s)\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:\S*/)?' + $pm + '(?:\s|$|\))'
        foreach ($line in @('apt-get update', '    dnf -y upgrade "$PKG" >>"$LOG" 2>&1', 'if "$PM" update -y x; then',
                'x && yum -y install k', 'out=$(zypper --non-interactive install k)', '/usr/bin/tdnf -y install k', '    apt-get) apt-get update ;;')) {
            ($line -replace $label, '') | Should -Match $call -Because $line
        }
        foreach ($line in @('if ! command -v "$PM" >/dev/null 2>&1; then', 'pm_limited dnf -y upgrade "$PKG"', 'add_check "package manager" "INFO" "$PM"', '        apt-get)')) {
            (($line -replace $label, '') -match $call -and $line -notmatch 'command -v') | Should -BeFalse -Because $line
        }
    }

    It 'the limit is 2700 seconds (45 minutes), and KILL comes 30 seconds after TERM' {
        $code = (Get-VmfCodeOnly -Path $script:scriptPath) -replace "`r", ''
        $code | Should -Match '(?m)^PM_LIMIT=2700$'
        $code | Should -Match '(?m)^PM_KILL_AFTER=30$'

    }

    It 'the limit is one for the whole script: pm_limited sets the end time once' {
        $code = (Get-VmfCodeOnly -Path $script:scriptPath) -replace "`r", ''
        $body = [regex]::Match($code, '(?ms)^pm_limited\(\) \{.*?^\}').Value
        $body | Should -Not -BeNullOrEmpty
        $body | Should -Match '\[ -n "\$PM_DEADLINE" \] \|\| PM_DEADLINE='
        $body | Should -Match 'timeout -k "\$PM_KILL_AFTER" "\$left"'
    }
}

Describe 'GUEST-PACKAGE-MANAGER-LIMIT-1: what the engine does with a limit' {
    It 'a limit reached is the existing failure: the machine goes back from the first safety copy, and the detail names the limit' {
        $err = 'apt-get did not end in 45 minutes, the time limit of the package manager for the kernel update. The product stopped apt-get. The last lines of the log: Get:1 http://azure.archive.ubuntu.com/ubuntu jammy InRelease'
        $doc = [pscustomobject]@{
            schema = 'vmf.guest/2'; script = 'kernel-update.sh'; version = '1.4.0'; os = 'Ubuntu 22.04'; result = 'BLOCKED'
            checks = @(
                [pscustomobject]@{ name = 'kernel before'; status = 'INFO'; detail = '5.15.0-1019-azure' },
                [pscustomobject]@{ name = 'package manager ran'; status = 'INFO'; detail = 'yes' },
                [pscustomobject]@{ name = 'package manager'; status = 'INFO'; detail = 'apt-get' },
                [pscustomobject]@{ name = 'kernel package'; status = 'INFO'; detail = 'linux-azure' },
                [pscustomobject]@{ name = 'package manager time limit'; status = 'INFO'; detail = '45 minutes' },
                [pscustomobject]@{ name = 'package manager output'; status = 'WARN'; detail = 'The time limit of 45 minutes was reached.' })
            facts = [pscustomobject]@{ os = 'Linux'; kernelVersion = '5.15.0-1019-azure' }
            warnings = @(); error = $err
        }
        $o = InModuleScope VmMigrationFactory -Parameters @{ D = $doc } { param($D) Get-VmfKernelUpdateOutcome -GuestOutput $D }
        $o.Restart | Should -BeFalse
        $o.Changed | Should -BeTrue -Because 'a package manager stopped in the middle may have changed the machine, so it goes back'
        $o.Detail | Should -Be "The kernel could not be updated. $err"
    }
}
