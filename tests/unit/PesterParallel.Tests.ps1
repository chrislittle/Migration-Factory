#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# CI-SPEED-3: the suite runs as groups of test files at once, and nothing a
# group finds may be lost on the way back.
#
# Pester 5 runs file after file on one core. On a Windows PC the suite used
# one of 16 threads while its set-up, per file, was most of the wall clock. The
# tool splits the files into groups, runs each in its own process, and adds the
# results up. What must hold: every failing test is reported with its message,
# a file that cannot even be read is a failure, and the exit code says so.

BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    $script:tool = Join-Path $script:repoRoot 'tools' 'Invoke-VmfPesterParallel.ps1'

    # The splitter, lifted out of the tool without running the tool.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:tool, [ref]$null, [ref]$null)
    $fn = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Split-VmfTestGroups' }, $true) | Select-Object -First 1
    . ([scriptblock]::Create($fn.Extent.Text))

    function Global:NewSuite([hashtable]$Files) {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-par-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($name in $Files.Keys) { Set-Content (Join-Path $dir $name) $Files[$name] }
        $dir
    }
    # TEST-SILENT-CARRY-ON-1: every nested pwsh run of this file goes through
    # the shared bounded helper (_BoundedProcess.ps1). A run started with `&`
    # had no limit, so a nested tool that hung held this file, its share of
    # CI and every suite slot, with no line that named it. The arguments are
    # as `&` took them (a simple function: -NoProfile reaches $args as text);
    # the answer is the text the run wrote, stdout then stderr, and
    # $LASTEXITCODE is its exit code, as after `&`. A run that does not end in
    # the limit is killed with its children, and the test fails with its text.
    . (Join-Path $PSScriptRoot '_BoundedProcess.ps1')
    $global:PpChildLimitSeconds = 600
    function Global:Invoke-PpChild {
        $childArgs = @($args | ForEach-Object { [string]$_ })
        $r = Invoke-VmfBoundedProcess -FilePath (Get-Process -Id $PID).Path -ArgumentList $childArgs `
            -TimeoutSeconds $global:PpChildLimitSeconds -WorkingDirectory (Get-Location).ProviderPath
        if ($r.TimedOut) {
            throw ("The nested run 'pwsh {0}' did not end in {1} s, so it was stopped with its children. It wrote: {2}" -f ($childArgs -join ' '), $global:PpChildLimitSeconds, $r.Text)
        }
        $global:LASTEXITCODE = $r.ExitCode
        $r.Text
    }
    function Global:RunTool([string]$Dir, [int]$Groups) {
        $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $Dir -Groups $Groups
        [pscustomobject]@{ Text = $out; Code = $LASTEXITCODE }
    }
}
AfterAll {
    Remove-Item 'function:\NewSuite', 'function:\RunTool', 'function:\Invoke-PpChild' -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name PpChildLimitSeconds -ErrorAction SilentlyContinue
}

Describe 'CI-SPEED-3: how the files are shared out' {

    It 'every file lands in exactly one group' {
        $w = @{}; 1..20 | ForEach-Object { $w["f$_"] = $_ }
        $groups = Split-VmfTestGroups -Weights $w -Count 4
        @($groups).Count | Should -Be 4
        $all = @($groups | ForEach-Object { $_ })
        $all.Count | Should -Be 20
        @($all | Sort-Object -Unique).Count | Should -Be 20
    }

    It 'the groups come out close in total weight' {
        $w = @{}; 1..20 | ForEach-Object { $w["f$_"] = $_ }
        $totals = @(Split-VmfTestGroups -Weights $w -Count 4 | ForEach-Object { ($_ | ForEach-Object { $w[$_] } | Measure-Object -Sum).Sum })
        (($totals | Measure-Object -Maximum).Maximum - ($totals | Measure-Object -Minimum).Minimum) | Should -BeLessOrEqual 2
    }

    It 'fewer files than groups gives no empty group' {
        $groups = Split-VmfTestGroups -Weights @{ a = 1; b = 2 } -Count 6
        @($groups).Count | Should -Be 2
    }
}

Describe 'CI-SPEED-3: nothing a group finds is lost' {

    It 'a suite that passes: the counts add up across groups, and the exit code is 0' {
        $dir = NewSuite @{
            'One.Tests.ps1' = "Describe 'one' { It 'a' { 1 | Should -Be 1 }; It 'b' { 2 | Should -Be 2 } }"
            'Two.Tests.ps1' = "Describe 'two' { It 'c' { 3 | Should -Be 3 } }"
            'Three.Tests.ps1' = "Describe 'three' { It 'd' { 4 | Should -Be 4 } }"
        }
        try {
            $r = RunTool $dir 2
            $r.Code | Should -Be 0
            $r.Text | Should -Match '4 passed, 0 failed'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'a failing test and a file that cannot be read are both reported, with why, and the exit code is 1' {
        $dir = NewSuite @{
            'Good.Tests.ps1' = "Describe 'good' { It 'passes' { 1 | Should -Be 1 } }"
            'Bad.Tests.ps1' = "Describe 'bad' { It 'says one is two' { 1 | Should -Be 2 } }"
            'Broken.Tests.ps1' = "throw 'this file cannot be read'`nDescribe 'never' { It 'x' { } }"
        }
        try {
            $r = RunTool $dir 3
            $r.Code | Should -Be 1
            $r.Text | Should -Match '1 passed, 2 failed'
            $r.Text | Should -Match 'FAIL bad\.says one is two'
            $r.Text | Should -Match 'Expected 2, but got 1'
            $r.Text | Should -Match 'could not run: Broken\.Tests\.ps1'
            $r.Text | Should -Match 'this file cannot be read'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }
}

Describe 'REVIEW-1: a set-up or clean-up failure says why' {

    It 'a BeforeAll that throws prints its reason, not only its tests'' names' {
        $dir = NewSuite @{
            'Setup.Tests.ps1' = "Describe 'setup' { BeforeAll { throw 'the set-up broke here' }; It 'x' { 1 | Should -Be 1 } }"
        }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 1
            $r.Text | Should -Match 'the set-up broke here'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'an AfterAll that throws prints its reason, and does not call the file unread' {
        $dir = NewSuite @{
            'Teardown.Tests.ps1' = "Describe 'teardown' { It 'x' { 1 | Should -Be 1 }; AfterAll { throw 'the clean-up broke here' } }"
        }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 1
            $r.Text | Should -Match 'the clean-up broke here'
            $r.Text | Should -Not -Match 'could not run'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }
}
# TEST-AZURE-GUARD-1: A SECOND FLOOR, AT THE PROCESS. The Pester guard is the
# first; a gap in it on 2026-10-10 sent unit tests to Azure with the signed-in
# identity of the machine running them. So every test process the runner
# starts sends HTTP to a proxy address that cannot be connected to. MEASURED
# 2026-10-11 against a local listener standing in as the proxy: Az PowerShell's
# own traffic - the endpoint lookup, the token from Entra, the request itself -
# all asked the proxy. The person's saved Az context is never touched: no
# sign-out, nothing to put back.
Describe 'TEST-AZURE-GUARD-1: a test process cannot reach Azure, whatever the mocks do' {

    BeforeAll {
        $script:floorDir = NewSuite @{
            'Floor.Tests.ps1' = @'
Describe 'floor' {
    It 'floor: Azure Resource Manager goes to the dead proxy' {
        [System.Net.Http.HttpClient]::DefaultProxy.GetProxy([uri]'https://management.azure.com/').Authority | Should -Be '0.0.0.0:9'
    }
    It 'floor: the Entra sign-in goes to the dead proxy' {
        [System.Net.Http.HttpClient]::DefaultProxy.GetProxy([uri]'https://login.microsoftonline.com/').Authority | Should -Be '0.0.0.0:9'
    }
    It 'floor: a real request fails at the proxy and leaves the machine with nothing' {
        { Invoke-WebRequest -Uri 'https://example.invalid/' -TimeoutSec 5 } | Should -Throw '*0.0.0.0*'
    }
    It 'floor: a test that talks to its own machine still can' {
        [System.Net.Http.HttpClient]::DefaultProxy.IsBypassed([uri]'http://127.0.0.1:8080/') | Should -BeTrue
        [System.Net.Http.HttpClient]::DefaultProxy.IsBypassed([uri]'http://localhost:8080/') | Should -BeTrue
    }
}
'@
        }
        # The caller has its own proxy settings. They must not reach the tests,
        # and they must be exactly as they were after the run.
        $probe = @'
$env:HTTPS_PROXY = 'http://proxy.example.com:8080'
$env:NO_PROXY = '.example.com'
$env:HTTP_PROXY = $null
$env:ALL_PROXY = $null
$env:VMF_TEST_AZURE_GUARD = $null
& $args[0] -TestPath $args[1] -Groups 1 | Out-Null
'exit=' + $LASTEXITCODE
'HTTPS_PROXY=' + $env:HTTPS_PROXY
'NO_PROXY=' + $env:NO_PROXY
'HTTP_PROXY=' + [string]$env:HTTP_PROXY
'ALL_PROXY=' + [string]$env:ALL_PROXY
'VMF_TEST_AZURE_GUARD=' + [string]$env:VMF_TEST_AZURE_GUARD
'@
        $probeFile = Join-Path $script:floorDir 'probe.ps1'
        Set-Content $probeFile $probe
        $script:floorRun = Invoke-PpChild -NoProfile -File $probeFile $script:tool $script:floorDir
        $script:floorText = (RunTool $script:floorDir 1).Text
    }
    AfterAll { if ($script:floorDir) { Remove-Item $script:floorDir -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'every request to Azure from a test process goes to an address that cannot be connected to' {
        $script:floorText | Should -Match '4 passed, 0 failed' -Because $script:floorText
    }

    It 'the floor wins over a proxy the caller set, and the tests still ran' {
        $script:floorRun | Should -Match 'exit=0' -Because $script:floorRun
    }

    It 'and the caller''s own settings are exactly as they were afterwards' {
        $script:floorRun | Should -Match 'HTTPS_PROXY=http://proxy\.example\.com:8080'
        $script:floorRun | Should -Match 'NO_PROXY=\.example\.com'
        $script:floorRun | Should -Match '(?m)^HTTP_PROXY=\s*$'
        $script:floorRun | Should -Match '(?m)^ALL_PROXY=\s*$'
        # TEST-AZURE-GUARD-2: the worker guard's value is for test processes only.
        $script:floorRun | Should -Match '(?m)^VMF_TEST_AZURE_GUARD=\s*$'
    }

    It 'the local runner sends one file through the same processes, so the floor is there too' {
        $runner = Get-Content (Join-Path $script:repoRoot 'tools' 'Invoke-VmfTests.ps1') -Raw
        . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
        $code = Get-VmfCodeOnly -Language PowerShell -Text $runner
        $code | Should -Not -Match 'Invoke-Pester\b' -Because 'a run in the caller''s own process has no floor'
    }
}

# SUITE-TEMP-1: every test process writes its scratch files under ONE folder,
# <temp>\vmf-tests, so a scanner can exclude test scratch with one narrow entry
# instead of a wildcard over the whole temp folder. The tests use more than 200
# folder names of their own; the runner points each group's temp folder there,
# so no test file changes, and a process a test starts inherits it.
Describe 'SUITE-TEMP-1: test scratch files go under one folder' {

    BeforeAll {
        $script:callerTemp = NewSuite @{}
        # Doubled for the single-quoted string it goes into, and put in by a
        # script block so a '$' in the path is not read as a group reference.
        $seen = $script:callerTemp -replace "'", "''"
        $body = @'
Describe 'where' {
    It 'records its temp folder and its child''s' {
        $mine = [System.IO.Path]::GetTempPath()
        $child = & (Get-Process -Id $PID).Path -NoProfile -Command '[System.IO.Path]::GetTempPath()'
        Set-Content (Join-Path '__SEEN_DIR__' ('seen-' + [guid]::NewGuid().ToString('N') + '.txt')) @($mine, $child)
        Test-Path $mine | Should -BeTrue
    }
}
'@ -creplace '__SEEN_DIR__', { $seen }
        $script:tempSuite = NewSuite @{ 'WhereA.Tests.ps1' = $body; 'WhereB.Tests.ps1' = $body }
        $probe = @'
$env:TEMP = $args[2]; $env:TMP = $args[2]; $env:TMPDIR = $args[2]
& $args[0] -TestPath $args[1] -Groups 2 | Out-Null
'exit=' + $LASTEXITCODE
'TEMP=' + $env:TEMP
'TMP=' + $env:TMP
'TMPDIR=' + $env:TMPDIR
'LEFT=' + @(Get-ChildItem (Join-Path $args[2] 'vmf-tests') -Force -ErrorAction SilentlyContinue).Count
'@
        $probeFile = Join-Path $script:callerTemp 'probe.ps1'
        Set-Content $probeFile $probe
        $script:tempRun = Invoke-PpChild -NoProfile -File $probeFile $script:tool $script:tempSuite $script:callerTemp
        $script:seenFiles = @(Get-ChildItem $script:callerTemp -Filter 'seen-*.txt')
        $script:scratchRoot = [System.IO.Path]::GetFullPath((Join-Path $script:callerTemp 'vmf-tests')) + [System.IO.Path]::DirectorySeparatorChar
    }
    AfterAll {
        foreach ($dir in $script:callerTemp, $script:tempSuite) { if ($dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue } }
    }

    It 'both groups ran and passed' {
        $script:tempRun | Should -Match 'exit=0' -Because $script:tempRun
        $script:seenFiles.Count | Should -Be 2 -Because $script:tempRun
    }

    It 'each test process has its temp folder under <temp>\vmf-tests' {
        $script:seenFiles.Count | Should -Be 2
        foreach ($file in $script:seenFiles) {
            $mine = (Get-Content $file.FullName)[0]
            $mine.StartsWith($script:scratchRoot, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue -Because "'$mine' is not under '$($script:scratchRoot)'"
        }
    }

    It 'a process a test starts inherits the same temp folder' {
        $script:seenFiles.Count | Should -Be 2
        foreach ($file in $script:seenFiles) {
            $lines = @(Get-Content $file.FullName)
            $lines[1] | Should -Be $lines[0]
        }
    }

    It 'each group has its own temp folder' {
        $folders = @($script:seenFiles | ForEach-Object { (Get-Content $_.FullName)[0] } | Sort-Object -Unique)
        $folders.Count | Should -Be 2
    }

    It 'the run removes its scratch files, and the caller''s temp settings are as they were' {
        $script:tempRun | Should -Match '(?m)^LEFT=0\s*$' -Because $script:tempRun
        $expected = [regex]::Escape($script:callerTemp)
        $script:tempRun | Should -Match "(?m)^TEMP=$expected\s*$"
        $script:tempRun | Should -Match "(?m)^TMP=$expected\s*$"
        $script:tempRun | Should -Match "(?m)^TMPDIR=$expected\s*$"
    }
}

# SUITE-TEMP-1: a run that was killed leaves its folder. The next run removes
# one older than a day - and never one that is newer, which may belong to a
# suite running now in another worktree - and nothing outside vmf-tests.
Describe 'SUITE-TEMP-1: a run removes only day-old run folders' {

    BeforeAll {
        $script:oldTemp = NewSuite @{}
        $root = Join-Path $script:oldTemp 'vmf-tests'
        foreach ($name in 'run-old', 'run-new', 'keep-old') { New-Item -ItemType Directory -Path (Join-Path $root $name) -Force | Out-Null }
        (Get-Item (Join-Path $root 'run-old')).LastWriteTime = (Get-Date).AddDays(-2)
        (Get-Item (Join-Path $root 'keep-old')).LastWriteTime = (Get-Date).AddDays(-2)
        $outside = Join-Path $script:oldTemp 'run-outside'
        New-Item -ItemType Directory -Path $outside | Out-Null
        (Get-Item $outside).LastWriteTime = (Get-Date).AddDays(-2)
        $script:oldSuite = NewSuite @{ 'Tiny.Tests.ps1' = "Describe 'tiny' { It 'a' { 1 | Should -Be 1 } }" }
        $probe = @'
$env:TEMP = $args[2]; $env:TMP = $args[2]; $env:TMPDIR = $args[2]
& $args[0] -TestPath $args[1] -Groups 1 | Out-Null
'exit=' + $LASTEXITCODE
'@
        $probeFile = Join-Path $script:oldTemp 'probe.ps1'
        Set-Content $probeFile $probe
        $script:oldRun = Invoke-PpChild -NoProfile -File $probeFile $script:tool $script:oldSuite $script:oldTemp
        $script:oldRoot = $root
    }
    AfterAll {
        foreach ($dir in $script:oldTemp, $script:oldSuite) { if ($dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue } }
    }

    It 'the run passed' {
        $script:oldRun | Should -Match 'exit=0' -Because $script:oldRun
    }

    It 'a run folder older than a day is removed' {
        Test-Path (Join-Path $script:oldRoot 'run-old') | Should -BeFalse
    }

    It 'a newer run folder stays' {
        Test-Path (Join-Path $script:oldRoot 'run-new') | Should -BeTrue
    }

    It 'an old folder that is not a run folder stays, and so does an old run folder outside vmf-tests' {
        Test-Path (Join-Path $script:oldRoot 'keep-old') | Should -BeTrue
        Test-Path (Join-Path $script:oldTemp 'run-outside') | Should -BeTrue
    }
}

# CI-SHARD-1: CI runs the unit tests as several jobs, one share of the files
# each, on as many runners as there are. Each job computes the whole split for
# itself and runs its own share, so every job of one commit MUST compute the
# same split - or a file runs twice, or not at all, and the run is green.
#
# That rules out the timing history this tool balances its groups on: it is
# kept in each machine's temp folder, so two runners hold two histories and
# would make two splits. The share is decided by the file's size with carriage
# returns not counted (so a checkout with CRLF line endings weighs the same as
# one with LF), its path from the test folder with forward slashes, and an
# ordinal name order for every tie - all the same on every runner.
Describe 'CI-SHARD-1: every file runs in exactly one share, on every runner' {

    BeforeAll {
        $toolAst = [System.Management.Automation.Language.Parser]::ParseFile($script:tool, [ref]$null, [ref]$null)
        foreach ($name in 'Split-VmfTestShards', 'Get-VmfShardWeight', 'Get-VmfShardKey', 'Get-VmfSplitId') {
            $def = $toolAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $name }, $true) | Select-Object -First 1
            $def | Should -Not -BeNullOrEmpty -Because "the tool defines $name"
            . ([scriptblock]::Create($def.Extent.Text))
        }
        $script:unitDir = Join-Path $script:repoRoot 'tests' 'unit'
        $script:unitWeights = @{}
        foreach ($file in Get-ChildItem $script:unitDir -Filter '*.Tests.ps1' -Recurse) {
            $script:unitWeights[(Get-VmfShardKey -Root $script:unitDir -File $file.FullName)] = Get-VmfShardWeight -Path $file.FullName
        }
    }

    It 'the real suite: every test file is in exactly one of <Count> shares, and none is missing' -ForEach @(@{ Count = 2 }, @{ Count = 3 }, @{ Count = 4 }) {
        $shards = Split-VmfTestShards -Weights $script:unitWeights -Count $Count
        $shards.Count | Should -Be $Count
        $all = @($shards | ForEach-Object { $_ })
        $all.Count | Should -Be $script:unitWeights.Count
        @($all | Sort-Object -Unique).Count | Should -Be $script:unitWeights.Count
        foreach ($key in $script:unitWeights.Keys) { $all | Should -Contain $key }
        foreach ($s in $shards) { @($s).Count | Should -BeGreaterThan 0 }
    }

    It 'the real suite: the shares differ in weight by no more than the heaviest file' {
        $shards = Split-VmfTestShards -Weights $script:unitWeights -Count 3
        $totals = @($shards | ForEach-Object { ($_ | ForEach-Object { $script:unitWeights[$_] } | Measure-Object -Sum).Sum })
        $totals.Count | Should -Be 3
        $heaviest = ($script:unitWeights.Values | Measure-Object -Maximum).Maximum
        (($totals | Measure-Object -Maximum).Maximum - ($totals | Measure-Object -Minimum).Minimum) | Should -BeLessOrEqual $heaviest
    }

    It 'files of equal weight give the same shares, whatever order they were added in' {
        $names = 1..12 | ForEach-Object { "F$_.Tests.ps1" }
        $forward = @{}; foreach ($n in $names) { $forward[$n] = 100 }
        $backward = @{}; foreach ($n in ($names | Sort-Object -Descending)) { $backward[$n] = 100 }
        $a = Split-VmfTestShards -Weights $forward -Count 3
        $b = Split-VmfTestShards -Weights $backward -Count 3
        (Get-VmfSplitId -Shards $a) | Should -Be (Get-VmfSplitId -Shards $b)
        for ($i = 0; $i -lt 3; $i++) { (@($a[$i]) -join ',') | Should -Be (@($b[$i]) -join ',') }
    }

    It 'names compare by their characters, not by the machine''s language settings' {
        # An ordinal order puts 'B' before 'a'; a culture order does not.
        $a = Split-VmfTestShards -Weights @{ 'a.Tests.ps1' = 5; 'B.Tests.ps1' = 5 } -Count 1
        @($a[0]) -join ',' | Should -Be 'B.Tests.ps1,a.Tests.ps1'
        # And a tie in weight goes by that same order, which decides the share.
        $b = Split-VmfTestShards -Weights @{ 'a.Tests.ps1' = 5; 'B.Tests.ps1' = 5; 'c.Tests.ps1' = 5 } -Count 2
        @($b[0]) -join ',' | Should -Be 'B.Tests.ps1,c.Tests.ps1'
        @($b[1]) -join ',' | Should -Be 'a.Tests.ps1'
    }

    It 'a file checked out with CRLF line endings weighs the same as with LF' {
        $dir = NewSuite @{}
        try {
            $lf = Join-Path $dir 'lf.txt'; $crlf = Join-Path $dir 'crlf.txt'
            [System.IO.File]::WriteAllText($lf, "one`ntwo`nthree`n")
            [System.IO.File]::WriteAllText($crlf, "one`r`ntwo`r`nthree`r`n")
            Get-VmfShardWeight -Path $crlf | Should -Be (Get-VmfShardWeight -Path $lf)
            Get-VmfShardWeight -Path $lf | Should -Be 14
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'a file''s key is its path from the test folder, with forward slashes' {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) 'suite-root'
        Get-VmfShardKey -Root $root -File (Join-Path $root 'sub' 'X.Tests.ps1') | Should -Be 'sub/X.Tests.ps1'
        Get-VmfShardKey -Root $root -File (Join-Path $root 'Y.Tests.ps1') | Should -Be 'Y.Tests.ps1'
    }
}

# The same promise end to end: three runs of the tool, one per share, each
# with a DIFFERENT timing history in its temp folder - as three runners have -
# and one test file added since any history was written. Each test file writes
# a line when it runs, so a file that ran twice or never shows.
Describe 'CI-SHARD-1: three shares on three machines run each file once' {

    BeforeAll {
        $script:shardMarks = NewSuite @{}
        $marks = $script:shardMarks -replace "'", "''"
        $files = @{}
        # Sizes differ, so the split by size is not the split by name.
        $sizes = @{ Alpha = 1; Bravo = 9; Charlie = 3; Delta = 7; Echo = 2; Foxtrot = 6; Golf = 4; Hotel = 8; NewOne = 5 }
        foreach ($name in $sizes.Keys) {
            $pad = '#' + ('x' * (200 * $sizes[$name]))
            $files["$name.Tests.ps1"] = ("$pad`nDescribe '$name' { It 'runs' { Add-Content (Join-Path '__MARKS__' '$name.ran') 'ran' } }" -creplace '__MARKS__', { $marks })
        }
        $script:shardSuite = NewSuite $files
        # Three histories that disagree with the sizes and with each other. A
        # split balanced on them would differ between the three runs. NewOne
        # is in none of them: it was added after the last run.
        $histories = @(
            @{ 'Alpha.Tests.ps1' = 90; 'Bravo.Tests.ps1' = 1; 'Charlie.Tests.ps1' = 70; 'Delta.Tests.ps1' = 2; 'Echo.Tests.ps1' = 80; 'Foxtrot.Tests.ps1' = 3; 'Golf.Tests.ps1' = 60; 'Hotel.Tests.ps1' = 4 }
            @{ 'Alpha.Tests.ps1' = 5; 'Bravo.Tests.ps1' = 50; 'Charlie.Tests.ps1' = 5; 'Delta.Tests.ps1' = 50; 'Echo.Tests.ps1' = 5; 'Foxtrot.Tests.ps1' = 50; 'Golf.Tests.ps1' = 5; 'Hotel.Tests.ps1' = 50 }
            @{}
        )
        $probe = @'
$env:TEMP = $args[2]; $env:TMP = $args[2]; $env:TMPDIR = $args[2]
& $args[0] -TestPath $args[1] -Groups 1 -Shard $args[3] -ShardCount 3
'exit=' + $LASTEXITCODE
'@
        $script:shardRuns = @()
        for ($i = 0; $i -lt 3; $i++) {
            $temp = NewSuite @{}
            if ($histories[$i].Count) { $histories[$i] | ConvertTo-Json | Set-Content (Join-Path $temp 'vmf-test-seconds.json') }
            $probeFile = Join-Path $temp 'probe.ps1'
            Set-Content $probeFile $probe
            $script:shardRuns += (Invoke-PpChild -NoProfile -File $probeFile $script:tool $script:shardSuite $temp ($i + 1))
            Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue
        }
        $script:shardNames = @($sizes.Keys)
    }
    AfterAll {
        foreach ($dir in $script:shardMarks, $script:shardSuite) { if ($dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue } }
    }

    It 'each share ran and passed' {
        foreach ($run in $script:shardRuns) { $run | Should -Match 'exit=0' -Because $run }
    }

    It 'every test file ran exactly once across the three shares, the new file too' {
        foreach ($name in $script:shardNames) {
            $mark = Join-Path $script:shardMarks "$name.ran"
            Test-Path $mark | Should -BeTrue -Because "$name ran in no share: $($script:shardRuns -join ' | ')"
            @(Get-Content $mark).Count | Should -Be 1 -Because "$name ran in more than one share"
        }
    }

    It 'each share says which share it is, and all three name the same split' {
        $ids = for ($i = 0; $i -lt 3; $i++) {
            $script:shardRuns[$i] | Should -Match "shard $($i + 1) of 3"
            [regex]::Match($script:shardRuns[$i], 'split ([0-9a-f]{12})').Groups[1].Value
        }
        $ids[0] | Should -Not -BeNullOrEmpty
        @($ids | Sort-Object -Unique).Count | Should -Be 1
    }
}

# ON-DEMAND-RUNNERS-1: the tests of the on-demand CI runners sit in a folder of
# their own under tests/unit (tests/unit/OnDemandRunners), the first test
# folder below it. They must run in a person's run and in CI's shares as every
# other test file does: the tool finds test files in the folders below the
# test folder, and a file's key for the split and the timings file is its path
# from the test folder ('OnDemandRunners/Config.Tests.ps1').
Describe 'ON-DEMAND-RUNNERS-1: a test file in a folder below the test folder runs, once' {

    BeforeAll {
        $script:subMarks = NewSuite @{}
        $marks = $script:subMarks -replace "'", "''"
        $body = { param($name) ("Describe '$name' { It 'runs' { Add-Content (Join-Path '__MARKS__' '$name.ran') 'ran' } }" -creplace '__MARKS__', { $marks }) }
        $script:subSuite = NewSuite @{ 'Top.Tests.ps1' = (& $body 'Top'); 'Other.Tests.ps1' = (& $body 'Other') }
        $below = Join-Path $script:subSuite 'Below'
        New-Item -ItemType Directory -Path $below | Out-Null
        Set-Content (Join-Path $below 'Deep.Tests.ps1') (& $body 'Deep')
        # A file that is not a test file, in the folder below, is not run.
        Set-Content (Join-Path $below '_Helper.ps1') (& $body 'Helper')

        # A person's run: no share.
        $script:subLocal = RunTool -Dir $script:subSuite -Groups 2
        $script:subLocalMarks = @{}
        foreach ($name in 'Top', 'Other', 'Deep', 'Helper') {
            $mark = Join-Path $script:subMarks "$name.ran"
            $script:subLocalMarks[$name] = if (Test-Path $mark) { @(Get-Content $mark).Count } else { 0 }
            Remove-Item $mark -ErrorAction SilentlyContinue
        }
        # CI: three shares, each in its own process.
        $script:subShards = @(for ($i = 1; $i -le 3; $i++) {
                Invoke-PpChild -NoProfile -File $script:tool -TestPath $script:subSuite -Groups 1 -Shard $i -ShardCount 3
            })
    }
    AfterAll {
        foreach ($dir in $script:subMarks, $script:subSuite) { if ($dir) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue } }
    }

    It 'a person''s run runs the file in the folder below, and the files beside it, each once' {
        $script:subLocal.Code | Should -Be 0 -Because $script:subLocal.Text
        $script:subLocal.Text | Should -Match '3 test files'
        $script:subLocalMarks['Deep'] | Should -Be 1 -Because $script:subLocal.Text
        $script:subLocalMarks['Top'] | Should -Be 1
        $script:subLocalMarks['Other'] | Should -Be 1
        $script:subLocalMarks['Helper'] | Should -Be 0 -Because 'only a *.Tests.ps1 file is a test file'
    }

    It 'three shares run each file once, the file in the folder below too' {
        foreach ($run in $script:subShards) { $run | Should -Match 'passed, 0 failed' -Because $run }
        foreach ($name in 'Top', 'Other', 'Deep') {
            $mark = Join-Path $script:subMarks "$name.ran"
            Test-Path $mark | Should -BeTrue -Because "$name ran in no share: $($script:subShards -join ' | ')"
            @(Get-Content $mark).Count | Should -Be 1 -Because "$name ran in more than one share"
        }
        Test-Path (Join-Path $script:subMarks 'Helper.ran') | Should -BeFalse
    }

    It 'a share names the file in the folder below by its path from the test folder' {
        $line = @($script:subShards | ForEach-Object { [regex]::Matches($_, '(?m)^vmf-test-seconds \S+ (?<key>\S+)\s*$') } | ForEach-Object { $_.Groups['key'].Value })
        $line | Should -Contain 'Below/Deep.Tests.ps1'
        $line | Should -Contain 'Top.Tests.ps1'
        @($line).Count | Should -Be 3
    }
}

Describe 'ON-DEMAND-RUNNERS-1: CI''s split of the real suite runs each test of the on-demand CI runners once' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot 'OnDemandRunners'))) {

    BeforeAll {
        $toolAst = [System.Management.Automation.Language.Parser]::ParseFile($script:tool, [ref]$null, [ref]$null)
        foreach ($name in 'Read-VmfTestTimings', 'Get-VmfShardWeights', 'Read-VmfFirstShard', 'Split-VmfTestShards', 'Get-VmfShardWeight', 'Get-VmfShardKey') {
            $def = $toolAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $name }, $true) | Select-Object -First 1
            $def | Should -Not -BeNullOrEmpty -Because "the tool defines $name"
            . ([scriptblock]::Create($def.Extent.Text))
        }
        $script:odrUnit = Join-Path $script:repoRoot 'tests' 'unit'
        $script:odrTimings = Join-Path $script:repoRoot 'tests' 'test-timings.json'
        # The files as the tool finds them (the parent's own Get-ChildItem).
        $script:odrSizes = @{}
        foreach ($file in Get-ChildItem $script:odrUnit -Filter '*.Tests.ps1' -Recurse) {
            $script:odrSizes[(Get-VmfShardKey -Root $script:odrUnit -File $file.FullName)] = Get-VmfShardWeight -Path $file.FullName
        }
        $script:odrKeys = @($script:odrSizes.Keys | Where-Object { $_.StartsWith('OnDemandRunners/', [System.StringComparison]::Ordinal) } | Sort-Object)
        $script:odrWeights = Get-VmfShardWeights -Sizes $script:odrSizes -Measured (Read-VmfTestTimings -Path $script:odrTimings)
        $script:odrHead = (Read-VmfFirstShard -Path $script:odrTimings).HeadStartMs
    }

    It 'the suite has the test files of the on-demand CI runners, by their path from tests/unit' {
        $expected = @(Get-ChildItem (Join-Path $PSScriptRoot 'OnDemandRunners') -Filter '*.Tests.ps1' | ForEach-Object { "OnDemandRunners/$($_.Name)" } | Sort-Object)
        $expected.Count | Should -BeGreaterThan 10
        ($script:odrKeys -join ',') | Should -Be ($expected -join ',')
    }

    It 'at <Count> shares, each of them is in exactly one share' -ForEach @(@{ Count = 2 }, @{ Count = 4 }, @{ Count = 9 }) {
        $shards = Split-VmfTestShards -Weights $script:odrWeights -Count $Count -FirstShardMs $script:odrHead
        $all = @($shards | ForEach-Object { $_ })
        foreach ($key in $script:odrKeys) {
            @($all | Where-Object { $_ -ceq $key }).Count | Should -Be 1 -Because "$key must run in exactly one of $Count shares"
        }
        $all.Count | Should -Be $script:odrSizes.Count
    }
}
Describe 'CI-SHARD-1: a share that cannot run fails' {

    BeforeAll {
        $script:smallSuite = NewSuite @{
            'One.Tests.ps1' = "Describe 'one' { It 'a' { 1 | Should -Be 1 } }"
            'Two.Tests.ps1' = "Describe 'two' { It 'b' { 1 | Should -Be 1 } }"
        }
    }
    AfterAll { if ($script:smallSuite) { Remove-Item $script:smallSuite -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'a share with no files fails and says so, rather than passing with nothing run' {
        $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $script:smallSuite -Shard 3 -ShardCount 3
        $LASTEXITCODE | Should -Not -Be 0
        $out | Should -Match 'Shard 3 of 3 has no test files'
    }

    It 'a share number past the count fails' {
        $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $script:smallSuite -Shard 3 -ShardCount 2
        $LASTEXITCODE | Should -Not -Be 0
        $out | Should -Match 'Give -Shard from 1 to 2\.'
    }

    It 'a share number with no count fails' {
        $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $script:smallSuite -Shard 1
        $LASTEXITCODE | Should -Not -Be 0
        $out | Should -Match 'Give -ShardCount with -Shard\.'
    }

    It 'the local runner passes a share through, to run one CI job''s files' {
        . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
        $code = Get-VmfCodeOnly -Language PowerShell -Text (Get-Content (Join-Path $script:repoRoot 'tools' 'Invoke-VmfTests.ps1') -Raw)
        $code | Should -Match '\[int\]\$Shard\b'
        $code | Should -Match '\[int\]\$ShardCount\b'
        $code | Should -Match 'Invoke-VmfPesterParallel\.ps1[^\r\n]*@shardArgs'
    }
}

# TEST-DISCOVERY-DROP-1: A FILE THAT THROWS WHILE PESTER READS IT IS A FAILURE.
# MEASURED on Pester 5.7.1, 2026-10-24: a Describe whose body throws part way
# through discovery - two It blocks joined on one line, so the first It gets
# the second as an extra argument - runs the tests found before the throw. The
# run's Result is Failed and FailedContainersCount is 1, but the CONTAINER's
# Result is Passed, its FailedCount is 0, and the error sits only in its
# ErrorRecord. The tool looked for a Failed container or a failed test, found
# neither, and printed "N passed, 0 failed" with exit code 0: tests vanished,
# locally and in CI. The fixtures are written to a temp folder at test time, so
# the suite itself never discovers them.
Describe 'TEST-DISCOVERY-DROP-1: a file that throws while Pester reads it fails the run' {

    BeforeAll {
        $toolAst = [System.Management.Automation.Language.Parser]::ParseFile($script:tool, [ref]$null, [ref]$null)
        foreach ($name in 'ConvertTo-VmfGroupResult', 'Measure-VmfGroupResult', 'Get-VmfFirstLines') {
            $def = $toolAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $name }, $true) | Select-Object -First 1
            $def | Should -Not -BeNullOrEmpty -Because "the tool defines $name"
            . ([scriptblock]::Create($def.Extent.Text))
        }
        # The defect exactly as RESTORE-END-JOB-1 met it: one It ends and the
        # next starts on the same line. The file parses.
        $script:joinedIt = @'
Describe 'joined' {
    It 'one' { 1 | Should -Be 1 }
    It 'two' { 1 | Should -Be 1 }    It 'three' { 1 | Should -Be 1 }
    It 'four' { 1 | Should -Be 1 }
}
'@
        # A stand-in for what Invoke-Pester returns: only the properties the
        # tool reads.
        function Global:FakeRun {
            param([string]$Result = 'Passed', [int]$FailedContainers = 0, [object[]]$Containers = @(), [int]$Passed = 0)
            [pscustomobject]@{
                Result = $Result; FailedContainersCount = $FailedContainers
                PassedCount = $Passed; FailedCount = 0; SkippedCount = 0
                Failed = @(); FailedBlocks = @(); Containers = $Containers
            }
        }
        function Global:FakeContainer {
            param([string]$Item, [string]$Result, [int]$Passed = 0, [int]$Failed = 0, [string[]]$Errors = @())
            [pscustomobject]@{
                Item = $Item; Result = $Result; PassedCount = $Passed; FailedCount = $Failed
                ErrorRecord = @($Errors | ForEach-Object { [System.Management.Automation.ErrorRecord]::new([System.Exception]::new($_), 'x', 'NotSpecified', $null) })
                Duration = [timespan]::Zero; DiscoveryDuration = [timespan]::Zero
            }
        }
        # Through JSON, as the parent reads a group's result file.
        function Global:RoundTrip($Out) { $Out | ConvertTo-Json -Depth 6 | ConvertFrom-Json }
    }
    AfterAll { Remove-Item 'function:\FakeRun', 'function:\FakeContainer', 'function:\RoundTrip' -ErrorAction SilentlyContinue }

    It 'two It blocks on one line: the run fails, and names the file and the error' {
        $dir = NewSuite @{ 'Joined.Tests.ps1' = $script:joinedIt }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 1 -Because $r.Text
            $r.Text | Should -Match 'some tests did not run, Pester stopped while it read Joined\.Tests\.ps1' -Because $r.Text
            $r.Text | Should -Match "A positional parameter cannot be found that accepts argument 'It'" -Because $r.Text
            $r.Text | Should -Match '1 passed, 1 failed' -Because $r.Text
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'and beside a file that passes, in the same group, the run still fails' {
        $dir = NewSuite @{
            'Joined.Tests.ps1' = $script:joinedIt
            'Fine.Tests.ps1'   = "Describe 'fine' { It 'a' { 1 | Should -Be 1 }; It 'b' { 1 | Should -Be 1 } }"
        }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 1 -Because $r.Text
            $r.Text | Should -Match 'Joined\.Tests\.ps1' -Because $r.Text
            $r.Text | Should -Not -Match 'Fine\.Tests\.ps1' -Because 'the file that passed is not a failure'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'a Describe that throws before any test is found: the run fails, and names the file and the error' {
        $dir = NewSuite @{ 'NoTests.Tests.ps1' = "Describe 'none' { throw 'discovery broke here'; It 'x' { 1 | Should -Be 1 } }" }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 1 -Because $r.Text
            $r.Text | Should -Match 'could not run: NoTests\.Tests\.ps1' -Because $r.Text
            $r.Text | Should -Match 'discovery broke here' -Because $r.Text
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'a BeforeAll at the top of the file that throws: the run fails, and says why' {
        $dir = NewSuite @{ 'TopSetup.Tests.ps1' = "BeforeAll { throw 'the file set-up broke' }`nDescribe 'top' { It 'x' { 1 | Should -Be 1 } }" }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 1 -Because $r.Text
            $r.Text | Should -Match 'TopSetup\.Tests\.ps1' -Because $r.Text
            $r.Text | Should -Match 'the file set-up broke' -Because $r.Text
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'a container with an error and no test counted, whose Result is Passed, is a failure with its file and error' {
        $run = FakeRun -Result 'Failed' -FailedContainers 1 -Containers @(
            FakeContainer -Item 'C:\t\Odd.Tests.ps1' -Result 'Passed' -Errors @("first line of why`nsecond line")
        )
        $out = ConvertTo-VmfGroupResult -Result $run
        @($out.files).Count | Should -Be 1
        $out.files[0].name | Should -Be 'C:\t\Odd.Tests.ps1'
        $out.files[0].why[0] | Should -Be 'first line of why'
        $m = Measure-VmfGroupResult -Group (RoundTrip $out) -Label 'group 1'
        $m.Failed | Should -Be 1
        ($m.Failures | ForEach-Object name) -join '|' | Should -Match 'Odd\.Tests\.ps1'
    }

    It 'a container that passed with no error is not a failure' {
        $run = FakeRun -Result 'Passed' -Passed 2 -Containers @(FakeContainer -Item 'C:\t\Good.Tests.ps1' -Result 'Passed' -Passed 2)
        $m = Measure-VmfGroupResult -Group (RoundTrip (ConvertTo-VmfGroupResult -Result $run)) -Label 'group 1'
        $m.Failed | Should -Be 0
        @($m.Failures).Count | Should -Be 0
        $m.Passed | Should -Be 2
    }

    It 'the group result keeps the run''s own Result and failed container count' {
        $out = ConvertTo-VmfGroupResult -Result (FakeRun -Result 'Failed' -FailedContainers 3)
        $out.run.result | Should -Be 'Failed'
        $out.run.failedContainers | Should -Be 3
    }

    It 'a run whose Result is Failed with no failed test, file or block is still a failure' {
        $m = Measure-VmfGroupResult -Group (RoundTrip (ConvertTo-VmfGroupResult -Result (FakeRun -Result 'Failed'))) -Label 'group 2 (5 files)'
        $m.Failed | Should -Be 1
        $m.Failures[0].name | Should -Match 'group 2 \(5 files\)'
        $m.Failures[0].name | Should -Match 'Pester gave the result Failed'
    }

    It 'a run with a failed container and no failed test, file or block is still a failure' {
        $m = Measure-VmfGroupResult -Group (RoundTrip (ConvertTo-VmfGroupResult -Result (FakeRun -Result 'Passed' -FailedContainers 1))) -Label 'group 1'
        $m.Failed | Should -Be 1
        $m.Failures[0].name | Should -Match '1 failed container'
    }

    It 'a group result with no run record is a failure, never a pass' {
        $m = Measure-VmfGroupResult -Group ([pscustomobject]@{ passed = 3; failed = 0; skipped = 0 }) -Label 'group 1'
        $m.Failed | Should -Be 1
        $m.Failures[0].name | Should -Match 'no run record'
    }

    It 'the first lines of an error, blank lines left out, at most four' {
        @(Get-VmfFirstLines "`none`n`ntwo`r`nthree`nfour`nfive") -join '|' | Should -Be 'one|two|three|four'
    }
}

Describe 'CI-SPEED-3: CI and the local runner use it' {

    # PUBLIC-SYNC-1: this tests this repository's own CI workflows, which run on its
    # own runners (on-demand-runners/). Neither ships;
    # the public workflows are different files, so there this is skipped.
    It 'the CI Pester step runs the suite through the tool, on the pinned version' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot '..' '..' 'on-demand-runners' 'config' 'runners.json'))) {
        $ci = Get-Content (Join-Path $script:repoRoot '.github' 'workflows' 'ci.yml') -Raw
        $step = [regex]::Match($ci, "(?s)- name: Pester unit tests\s*\n(.*?)(?=\n\s*- name: |\n  [a-z-]+:\s*\n|\z)").Groups[1].Value
        $step | Should -Match 'Invoke-VmfPesterParallel\.ps1'
        $pinnedPester = ((Get-Content (Join-Path $script:repoRoot 'infra' 'part-versions.json') -Raw | ConvertFrom-Json).parts | Where-Object key -eq 'psgallery:Pester').version
        $pinnedPester | Should -Match '^\d+\.\d+\.\d+$'
        $step | Should -Match "PesterVersion '$([regex]::Escape($pinnedPester))'"
    }

    It 'SUITE-SPEED-1: every Pester run the tools start has TestRegistry off, and no test uses it' {
        . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
        foreach ($t in 'Invoke-VmfPesterParallel.ps1', 'Invoke-VmfMutationSweep.ps1') {
            $code = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'tools' $t)
            $code | Should -Match '\.TestRegistry\.Enabled\s*=\s*\$false' -Because "$t must not make a registry key per test file"
            $code | Should -Not -Match 'Invoke-Pester\s+-Path' -Because "$t must pass a configuration, so the setting applies"
        }
        $uses = @(Get-ChildItem (Join-Path $script:repoRoot 'tests') -Recurse -Filter '*.ps1' |
            Where-Object { $_.Name -ne 'PesterParallel.Tests.ps1' } |
            Where-Object { (Get-VmfCodeOnly -Path $_.FullName) -match 'TestRegistry' })
        $uses.Count | Should -Be 0 -Because 'a test that needs TestRegistry must turn it on itself, and none does'
    }

    It 'the local runner uses it for a folder' {
        $runner = Get-Content (Join-Path $script:repoRoot 'tools' 'Invoke-VmfTests.ps1') -Raw
        $runner | Should -Match 'Invoke-VmfPesterParallel\.ps1'
    }

    # CI-PUBLIC-COPY-SUITE-1: CI on main runs the suite of the public copy in
    # shares, through tools/Export-VmfPublicRelease.ps1, which runs this
    # runner. The share and the job output reach the tool unchanged, so the
    # job "CI result" can compare the split ids of the shares.
    It 'the local runner hands the share, the count and the job output name to the tool, and only those it was given' {
        $sandbox = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-runner-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Path (Join-Path $sandbox 'tools') -Force | Out-Null
        try {
            Copy-Item (Join-Path $script:repoRoot 'tools' 'Invoke-VmfTests.ps1') (Join-Path $sandbox 'tools')
            Set-Content (Join-Path $sandbox 'tools' 'Invoke-VmfPesterParallel.ps1') @'
param($TestPath, $PesterVersion, $Shard, $ShardCount, $GitHubOutputName)
"CALLED bound=[$((@($PSBoundParameters.Keys) | Sort-Object) -join ',')] TestPath=$TestPath Shard=$Shard ShardCount=$ShardCount Output=$GitHubOutputName"
'@
            $runner = Join-Path $sandbox 'tools' 'Invoke-VmfTests.ps1'
            $out = Invoke-PpChild -NoProfile -File $runner -TestsOnly -Shard 2 -ShardCount 4 -GitHubOutputName split_2
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match ([regex]::Escape('CALLED bound=[GitHubOutputName,PesterVersion,Shard,ShardCount,TestPath] TestPath=tests/unit Shard=2 ShardCount=4 Output=split_2'))
            $out = Invoke-PpChild -NoProfile -File $runner -TestsOnly
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match ([regex]::Escape('CALLED bound=[PesterVersion,TestPath] TestPath=tests/unit Shard= ShardCount= Output='))
        }
        finally { Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# TIMING-TESTS-SWEEP-1: a test that bounds a real wait and needs a near bound
# (a limit and a short slack) is tagged TimeBound. It runs in ONE group alone,
# after every other group has ended, so no other group shares the processors
# with it. CI's small runners ran 4 groups at once, and on 2026-12-12 and -13
# such tests failed main and pull request runs with nothing broken.
Describe 'TIMING-TESTS-SWEEP-1: the tests that bound a time run in one group alone, after the others' {

    BeforeAll {
        # Each test writes one file per run: its name, the group it ran in, its
        # process and when it started and ended (Stopwatch timestamps).
        $script:tbMarks = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-tb-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $script:tbMarks | Out-Null
        # TEST-SILENT-CARRY-ON-1: the times are Stopwatch.GetTimestamp(), the
        # monotonic clock every process on the machine shares; the wall clock
        # can step between two processes' marks. A test given a -peer says it
        # started (a .started file), then waits, at most 60 s, until its peer
        # says so too, and records whether it saw it. Each group starts its
        # own pwsh and Pester, and on a cold runner one group started more
        # than the 1.5 s sleep after the other, so "the groups ran at once"
        # failed with nothing broken. Now two groups that run at once always
        # see each other, and two that run one after the other never do.
        $mark = {
            param($name, $sleep, $peer)
            $code = @'
$s = [System.Diagnostics.Stopwatch]::GetTimestamp()
Set-Content -LiteralPath (Join-Path '__MARKS__' '__NAME__.started') 'started'
$saw = ''
if ('__PEER__') {
    $w = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath (Join-Path '__MARKS__' '__PEER__.started')) -and $w.ElapsedMilliseconds -lt 60000) { Start-Sleep -Milliseconds 50 }
    $saw = [string](Test-Path -LiteralPath (Join-Path '__MARKS__' '__PEER__.started'))
}
Start-Sleep -Milliseconds __SLEEP__
Set-Content -LiteralPath (Join-Path '__MARKS__' ('__NAME__-' + [guid]::NewGuid().ToString('N') + '.txt')) ('__NAME__|' + $env:VMF_TEST_PHASE + '|' + $PID + '|' + $s + '|' + [System.Diagnostics.Stopwatch]::GetTimestamp() + '|' + $saw)
'@
            $code.Replace('__MARKS__', $script:tbMarks).Replace('__NAME__', $name).Replace('__PEER__', [string]$peer).Replace('__SLEEP__', [string]$sleep)
        }
        $script:tbSuite = NewSuite @{
            'SlowOne.Tests.ps1' = "Describe 'slow one' { It 'p1' { $(& $mark 'p1' 1500 'p2') } }"
            'SlowTwo.Tests.ps1' = "Describe 'slow two' { It 'p2' { $(& $mark 'p2' 1500 'p1') } }"
            'Mixed.Tests.ps1'   = "Describe 'mixed' { It 'plain' { $(& $mark 'plain' 1000) }; It 'bound' -Tag 'TimeBound' { $(& $mark 'bound' 1000) } }"
            'Whole.Tests.ps1'   = "Describe 'whole' -Tag TimeBound { It 'w1' { $(& $mark 'w1' 10) } }"
            # Pester reads a tag in any case, so the tool must too.
            'Lower.Tests.ps1'   = "Describe 'lower' { It 'l1' -Tag timebound { $(& $mark 'l1' 10) } }"
        }
        $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $script:tbSuite -Groups 5 -ShowTimings
        $script:tbRun = [pscustomobject]@{ Text = $out; Code = $LASTEXITCODE }
        $script:tbRows = @(Get-ChildItem $script:tbMarks -Filter '*.txt' | ForEach-Object {
                $f = (Get-Content -LiteralPath $_.FullName -Raw).Trim() -split '\|'
                [pscustomobject]@{ Name = $f[0]; Phase = $f[1]; ProcessId = [int]$f[2]; Start = [long]$f[3]; End = [long]$f[4]; Saw = $f[5] } })
        $script:tbRow = { param($name) @($script:tbRows | Where-Object Name -eq $name) }
    }
    AfterAll {
        foreach ($d in $script:tbMarks, $script:tbSuite) { if ($d) { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue } }
    }

    It 'every test runs exactly once, and the counts add up across both phases' {
        $script:tbRun.Code | Should -Be 0 -Because $script:tbRun.Text
        $script:tbRun.Text | Should -Match '6 passed, 0 failed, 0 skipped'
        foreach ($name in 'p1', 'p2', 'plain', 'bound', 'w1', 'l1') {
            @(& $script:tbRow $name).Count | Should -Be 1 -Because "$name runs once: $($script:tbRun.Text)"
        }
    }

    It 'a test tagged TimeBound, on its It or on its Describe, runs in the group alone; every other test in the groups at once' {
        foreach ($name in 'bound', 'w1', 'l1') { (& $script:tbRow $name)[0].Phase | Should -Be 'serial' }
        foreach ($name in 'p1', 'p2', 'plain') { (& $script:tbRow $name)[0].Phase | Should -Be 'parallel' }
        foreach ($name in 'w1', 'l1') { (& $script:tbRow $name)[0].ProcessId | Should -Be (& $script:tbRow 'bound')[0].ProcessId -Because 'one group runs every such test' }
        foreach ($name in 'p1', 'p2', 'plain') {
            (& $script:tbRow $name)[0].ProcessId | Should -Not -Be (& $script:tbRow 'bound')[0].ProcessId
        }
    }

    It 'the group alone starts only after every other group has ended' {
        $lastEnd = ($script:tbRows | Where-Object Phase -eq 'parallel' | Measure-Object -Property End -Maximum).Maximum
        foreach ($name in 'bound', 'w1', 'l1') {
            (& $script:tbRow $name)[0].Start | Should -BeGreaterThan $lastEnd -Because "$name must not run beside another group"
        }
        # A group for each file: the two slow files ran at once, else this
        # run proves nothing about groups that overlap.
        $p1 = (& $script:tbRow 'p1')[0]; $p2 = (& $script:tbRow 'p2')[0]
        $p1.Saw | Should -Be 'True' -Because 'p1 saw p2 start while it waited: the groups ran at once'
        $p2.Saw | Should -Be 'True' -Because 'p2 saw p1 start while it waited: the groups ran at once'
        ($p1.Start -lt $p2.End -and $p2.Start -lt $p1.End) | Should -BeTrue -Because 'the groups ran at once'
    }

    It 'the output says how many files ran in the group alone' {
        $script:tbRun.Text | Should -Match 'Tests that bound a time: 3 test files, in one group alone after the others'
    }

    It 'a file with tests in both phases has one time: the sum of both' {
        $lines = @([regex]::Matches($script:tbRun.Text, '(?m)^vmf-test-seconds (\S+) Mixed\.Tests\.ps1\s*$'))
        $lines.Count | Should -Be 1 -Because $script:tbRun.Text
        [double]::Parse($lines[0].Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture) | Should -BeGreaterOrEqual 2 -Because 'each phase slept 1 s in it'
    }

    It 'a TimeBound test that fails is reported with why, and the run fails' {
        $dir = NewSuite @{
            'Fine.Tests.ps1' = "Describe 'fine' { It 'a' { 1 | Should -Be 1 } }"
            'Late.Tests.ps1' = "Describe 'late' { It 'b' { 1 | Should -Be 1 }; It 'ends late' -Tag TimeBound { 9 | Should -BeLessThan 2 } }"
        }
        try {
            $r = RunTool $dir 2
            $r.Code | Should -Be 1 -Because $r.Text
            $r.Text | Should -Match '2 passed, 1 failed'
            $r.Text | Should -Match 'FAIL late\.ends late'
            $r.Text | Should -Match 'Expected the actual value to be less than 2, but got 9'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }

    It 'a run with no TimeBound test starts no group alone' {
        $dir = NewSuite @{ 'Plain.Tests.ps1' = "Describe 'plain' { It 'a' { 1 | Should -Be 1 } }" }
        try {
            $r = RunTool $dir 1
            $r.Code | Should -Be 0 -Because $r.Text
            $r.Text | Should -Match '1 passed, 0 failed'
            $r.Text | Should -Not -Match 'Tests that bound a time'
        }
        finally { Remove-Item $dir -Recurse -Force }
    }
}

# TIMING-CHECKS-RETRY-ALONE-1: A TEST THAT BOUNDS A TIME AND FAILS RUNS AGAIN,
# ONCE, ALONE. Main CI went red at random for five days on tests tagged
# TimeBound, on busy shared runners, with nothing broken (main run
# 49581524264: a bound of 8000 ms read 10205, while the rule the test checks
# passed). A file whose TimeBound test failed in the group alone runs again,
# once, in a group alone. If it passes, the run passes and the first failure
# is a warning, with its name and its message. If it fails again, the run
# fails as before. Any other failure is never run again, and nor is a
# set-up or discovery failure of the group alone.
Describe 'TIMING-CHECKS-RETRY-ALONE-1: a timing test that fails runs again once, alone' {

    BeforeAll {
        $toolAst = [System.Management.Automation.Language.Parser]::ParseFile($script:tool, [ref]$null, [ref]$null)
        foreach ($name in 'ConvertTo-VmfGroupResult', 'Get-VmfFirstLines', 'Test-VmfGroupOnlyTestFailures', 'Get-VmfTimeBoundRetryFiles', 'Resolve-VmfTimeBoundRetry') {
            $def = $toolAst.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $name }, $true) | Select-Object -First 1
            $def | Should -Not -BeNullOrEmpty -Because "the tool defines $name"
            . ([scriptblock]::Create($def.Extent.Text))
        }
        # Stand-ins for what Invoke-Pester returns: only what the tool reads.
        function Global:TrFailedTest([string]$File, [string]$Name, [string]$Why) {
            [pscustomobject]@{
                ExpandedPath = $Name
                ErrorRecord  = [System.Management.Automation.ErrorRecord]::new([System.Exception]::new($Why), 'x', 'NotSpecified', $null)
                Block        = [pscustomobject]@{ BlockContainer = [pscustomobject]@{ Item = $File } }
            }
        }
        function Global:TrContainer([string]$File, [int]$Passed = 0, [int]$Failed = 0, [string[]]$Errors = @(), [string]$Result = '') {
            if (-not $Result) { $Result = if ($Failed -or $Errors.Count) { 'Failed' } else { 'Passed' } }
            [pscustomobject]@{
                Item = $File; Result = $Result; PassedCount = $Passed; FailedCount = $Failed; SkippedCount = 0
                ErrorRecord = @($Errors | ForEach-Object { [System.Management.Automation.ErrorRecord]::new([System.Exception]::new($_), 'x', 'NotSpecified', $null) })
                Duration = [timespan]::Zero; DiscoveryDuration = [timespan]::Zero
            }
        }
        function Global:TrPassedTest([string]$File, [string]$Name) {
            [pscustomobject]@{ ExpandedPath = $Name; Block = [pscustomobject]@{ BlockContainer = [pscustomobject]@{ Item = $File } } }
        }
        # A group result as the parent reads it: made by the tool's own
        # ConvertTo-VmfGroupResult, then through JSON.
        function Global:TrGroup([object[]]$Containers = @(), [object[]]$Failed = @(), [string]$Result = '', [object[]]$FailedBlocks = @(), [object[]]$Passed = @()) {
            $c = @($Containers)
            if (-not $Result) { $Result = if (@($Failed).Count -or @($c | Where-Object Result -eq 'Failed').Count) { 'Failed' } else { 'Passed' } }
            $run = [pscustomobject]@{
                Result = $Result; FailedContainersCount = @($c | Where-Object Result -eq 'Failed').Count
                PassedCount = [int](($c | Measure-Object PassedCount -Sum).Sum); FailedCount = @($Failed).Count; SkippedCount = 0
                Failed = @($Failed); Passed = @($Passed); FailedBlocks = @($FailedBlocks); Containers = $c
            }
            ConvertTo-VmfGroupResult -Result $run | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        }
        $script:trA = 'C:\t\A.Tests.ps1'; $script:trB = 'C:\t\B.Tests.ps1'
        $script:trAllPassed = @((TrPassedTest $script:trA 'a.ends in its limit'), (TrPassedTest $script:trB 'b.one ends in its limit'), (TrPassedTest $script:trB 'b.two ends in its limit'))
        $script:trFirst = TrGroup -Containers @((TrContainer $script:trA -Passed 1 -Failed 1), (TrContainer $script:trB -Passed 2 -Failed 2)) -Failed @(
            (TrFailedTest $script:trB 'b.one ends in its limit' 'Expected the actual value to be less than 8000, but got 10205.'),
            (TrFailedTest $script:trA 'a.ends in its limit' 'Expected the actual value to be less than 2000, but got 3050.'),
            (TrFailedTest $script:trB 'b.two ends in its limit' 'Expected the actual value to be less than 6000, but got 9312.'))

        # One end-to-end run of the tool, with no GitHub Actions values, so a
        # run of this file in CI writes nothing to the CI run's own summary.
        function Global:TrRun([string]$Dir, [hashtable]$Env = @{}) {
            $names = @('GITHUB_ACTIONS', 'GITHUB_STEP_SUMMARY') + @($Env.Keys)
            $saved = @{}; foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
            try {
                foreach ($n in 'GITHUB_ACTIONS', 'GITHUB_STEP_SUMMARY') { [Environment]::SetEnvironmentVariable($n, $null) }
                foreach ($n in $Env.Keys) { [Environment]::SetEnvironmentVariable($n, $Env[$n]) }
                $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $Dir -Groups 2
                [pscustomobject]@{ Text = $out; Code = $LASTEXITCODE }
            }
            finally { foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) } }
        }
        # A test that writes one mark each time it runs, and fails on its
        # first run only when -FirstFails, or on every run when -AlwaysFails.
        function Global:TrTest([string]$Marks, [string]$Name, [string]$Tag = '', [switch]$FirstFails, [switch]$AlwaysFails) {
            $tagText = if ($Tag) { " -Tag $Tag" } else { '' }
            $ms = if ($AlwaysFails) { '10205' } elseif ($FirstFails) { 'if ($before -eq 0) { 10205 } else { 300 }' } else { '300' }
            $body = @'
It '__NAME__'__TAG__ {
        $before = @(Get-ChildItem -LiteralPath '__MARKS__' -Filter '__NAME__-*').Count
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('__NAME__-' + [guid]::NewGuid().ToString('N'))) 'ran'
        $ms = __MS__
        $ms | Should -BeLessThan 8000
    }
'@
            $marksText = $Marks -replace "'", "''"
            $body.Replace('__NAME__', $Name).Replace('__TAG__', $tagText).Replace('__MARKS__', $marksText).Replace('__MS__', $ms)
        }
        function Global:TrRuns([string]$Marks, [string]$Name) { @(Get-ChildItem -LiteralPath $Marks -Filter "$Name-*").Count }
    }
    AfterAll { Remove-Item 'function:\TrFailedTest', 'function:\TrPassedTest', 'function:\TrContainer', 'function:\TrGroup', 'function:\TrRun', 'function:\TrTest', 'function:\TrRuns' -ErrorAction SilentlyContinue }

    Context 'which files run again' {

        It 'each file with a failed test runs again, once each, in name order' {
            @(Get-VmfTimeBoundRetryFiles -Group $script:trFirst) | Should -Be @($script:trA, $script:trB)
        }

        It 'a group alone that passed runs nothing again' {
            $g = TrGroup -Containers @(TrContainer $script:trA -Passed 3)
            @(Get-VmfTimeBoundRetryFiles -Group $g).Count | Should -Be 0
        }

        It 'a group alone that ended with no result, or with no run record, runs nothing again' {
            @(Get-VmfTimeBoundRetryFiles -Group $null).Count | Should -Be 0
            @(Get-VmfTimeBoundRetryFiles -Group ([pscustomobject]@{ passed = 0; failed = 1; tests = @([pscustomobject]@{ name = 'x'; why = @(); file = $script:trA }) })).Count | Should -Be 0
        }

        It 'a set-up or discovery failure in the group alone runs nothing again, not even a timing failure beside it' {
            $setup = TrGroup -Containers @((TrContainer $script:trA -Passed 1 -Failed 1), (TrContainer $script:trB -Errors @('the set-up broke'))) -Failed @(
                TrFailedTest $script:trA 'a.ends in its limit' 'Expected the actual value to be less than 2000, but got 3050.')
            @($setup.files).Count | Should -Be 1 -Because 'the stand-in makes a file failure'
            @(Get-VmfTimeBoundRetryFiles -Group $setup).Count | Should -Be 0
            $fileError = TrGroup -Containers @(TrContainer $script:trA -Passed 0 -Failed 1 -Errors @('the clean-up broke')) -Failed @(
                TrFailedTest $script:trA 'a.ends in its limit' 'Expected the actual value to be less than 2000, but got 3050.')
            @($fileError.fileErrors).Count | Should -Be 1
            @(Get-VmfTimeBoundRetryFiles -Group $fileError).Count | Should -Be 0
            $block = TrGroup -Containers @(TrContainer $script:trA -Failed 1) -Failed @(TrFailedTest $script:trA 'a.x' '') -FailedBlocks @(
                [pscustomobject]@{ ExpandedPath = 'a'; ErrorRecord = @([System.Management.Automation.ErrorRecord]::new([System.Exception]::new('BeforeAll broke'), 'x', 'NotSpecified', $null)) })
            @($block.blocks).Count | Should -Be 1
            @(Get-VmfTimeBoundRetryFiles -Group $block).Count | Should -Be 0
        }

        It 'a failed test whose file is not known runs nothing again' {
            $g = TrGroup -Containers @(TrContainer $script:trA -Failed 1) -Failed @(TrFailedTest '' 'a.x' 'Expected 1, but got 2.')
            @(Get-VmfTimeBoundRetryFiles -Group $g).Count | Should -Be 0
        }

        It 'a run that Pester calls Failed with no failed test named runs nothing again' {
            $g = TrGroup -Containers @(TrContainer $script:trA -Passed 1) -Result 'Failed'
            @(Get-VmfTimeBoundRetryFiles -Group $g).Count | Should -Be 0
        }

        It 'the group result names the file of each failed test, and each passed test by name and file' {
            $script:trFirst.tests[0].file | Should -Be $script:trB
            $g = TrGroup -Containers @(TrContainer $script:trA -Passed 1) -Passed @(TrPassedTest $script:trA 'a.ends in its limit')
            @($g.passedTests).Count | Should -Be 1
            $g.passedTests[0].name | Should -Be 'a.ends in its limit'
            $g.passedTests[0].file | Should -Be $script:trA
        }
    }

    Context 'what the second run decides' {

        It 'a file that passes when run again: its first failures become warnings, with the name and the message' {
            $again = TrGroup -Containers @((TrContainer $script:trA -Passed 2), (TrContainer $script:trB -Passed 4)) -Passed $script:trAllPassed
            $r = Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $again
            @($r.Passed) | Should -Be @($script:trA, $script:trB)
            @($r.FailedAgain).Count | Should -Be 0
            @($r.Warnings).Count | Should -Be 3
            @($r.Warnings | Where-Object file -eq $script:trB | ForEach-Object name) | Should -Be @('b.one ends in its limit', 'b.two ends in its limit')
            @(($r.Warnings | Where-Object name -eq 'b.one ends in its limit').why) | Should -Be @('Expected the actual value to be less than 8000, but got 10205.')
        }

        It 'a file that fails again blocks; a file beside it that passed again does not' {
            $again = TrGroup -Containers @((TrContainer $script:trA -Passed 2), (TrContainer $script:trB -Passed 3 -Failed 1)) -Passed $script:trAllPassed -Failed @(
                TrFailedTest $script:trB 'b.one ends in its limit' 'Expected the actual value to be less than 8000, but got 9100.')
            $r = Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $again
            @($r.Passed) | Should -Be @($script:trA)
            @($r.FailedAgain) | Should -Be @($script:trB)
            @($r.Warnings | ForEach-Object file | Sort-Object -Unique) | Should -Be @($script:trA)
            @($r.Again).Count | Should -Be 1
            @($r.Again[0].why) | Should -Be @('Expected the actual value to be less than 8000, but got 9100.')
        }

        It 'a second run that ended with no result: every file fails again' {
            $r = Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $null
            @($r.Passed).Count | Should -Be 0
            @($r.FailedAgain) | Should -Be @($script:trA, $script:trB)
            @($r.Warnings).Count | Should -Be 0
        }

        It 'a failed test that was skipped or not run the second time, while a test beside it passed: the file fails again' {
            # Review of this item: B has many passed tests the second time, but
            # not 'b.two ends in its limit', which failed the first time.
            $again = TrGroup -Containers @((TrContainer $script:trA -Passed 2), (TrContainer $script:trB -Passed 4)) -Passed @(
                (TrPassedTest $script:trA 'a.ends in its limit'), (TrPassedTest $script:trB 'b.one ends in its limit'),
                (TrPassedTest $script:trB 'b.other'), (TrPassedTest $script:trB 'b.another'), (TrPassedTest $script:trB 'b.more'))
            $r = Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $again
            @($r.Passed) | Should -Be @($script:trA)
            @($r.FailedAgain) | Should -Be @($script:trB) -Because 'b.two did not pass when run again'
        }

        It 'a test of the same name in another file does not forgive it' {
            $again = TrGroup -Containers @(TrContainer $script:trA -Passed 3) -Passed @(
                (TrPassedTest $script:trA 'a.ends in its limit'), (TrPassedTest $script:trA 'b.one ends in its limit'), (TrPassedTest $script:trA 'b.two ends in its limit'))
            $r = Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $again
            @($r.FailedAgain) | Should -Be @($script:trB)
        }

        It 'a second run with a set-up failure, or a run Pester calls Failed with no test named: every file fails again' {
            $setup = TrGroup -Containers @((TrContainer $script:trA -Passed 2), (TrContainer $script:trB -Passed 4), (TrContainer 'C:\t\C.Tests.ps1' -Errors @('the set-up broke'))) -Passed $script:trAllPassed
            @((Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $setup).Passed).Count | Should -Be 0
            $odd = TrGroup -Containers @((TrContainer $script:trA -Passed 2), (TrContainer $script:trB -Passed 4)) -Result 'Failed' -Passed $script:trAllPassed
            @((Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $odd).Passed).Count | Should -Be 0
            $norecord = TrGroup -Containers @((TrContainer $script:trA -Passed 2), (TrContainer $script:trB -Passed 4)) -Passed $script:trAllPassed
            $norecord.PSObject.Properties.Remove('run')
            @((Resolve-VmfTimeBoundRetry -First $script:trFirst -Files @($script:trA, $script:trB) -Again $norecord).Passed).Count | Should -Be 0 -Because 'a result with no run record cannot be judged'
        }
    }

    Context 'the whole run' {

        BeforeEach {
            $script:trMarks = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-tr-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            New-Item -ItemType Directory -Path $script:trMarks | Out-Null
        }
        AfterEach { Remove-Item $script:trMarks -Recurse -Force -ErrorAction SilentlyContinue }

        It 'a TimeBound test that fails once and passes when run again: the run passes, and says so as a warning with its name and the value' {
            $dir = NewSuite @{
                'Flaky.Tests.ps1' = "Describe 'flaky' {`n    $(TrTest $script:trMarks 'flakybound' -Tag TimeBound -FirstFails)`n}"
                'Calm.Tests.ps1'  = "Describe 'calm' {`n    $(TrTest $script:trMarks 'calmbound' -Tag TimeBound)`n    $(TrTest $script:trMarks 'plain')`n}"
            }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 0 -Because $r.Text
                TrRuns $script:trMarks 'flakybound' | Should -Be 2 -Because 'it runs again once'
                TrRuns $script:trMarks 'calmbound' | Should -Be 1 -Because 'only the file that failed runs again'
                TrRuns $script:trMarks 'plain' | Should -Be 1
                $r.Text | Should -Match '3 passed, 0 failed'
                $r.Text | Should -Match 'A test that bounds a time failed\. 1 test file runs again, once, alone'
                $r.Text | Should -Match 'WARNING: 1 test that bounds a time failed, then passed when its file ran again alone'
                $r.Text | Should -Match 'TIMING flaky\.flakybound \(Flaky\.Tests\.ps1\)'
                $r.Text | Should -Match 'Expected the actual value to be less than 8000, but got 10205'
                $r.Text | Should -Not -Match '(?m)^\s*FAIL '
                $r.Text | Should -Not -Match '::warning' -Because 'outside GitHub Actions there is no annotation'
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        It 'a TimeBound test that fails again: the run fails, and says it failed twice' {
            $dir = NewSuite @{ 'Late.Tests.ps1' = "Describe 'late' {`n    $(TrTest $script:trMarks 'latebound' -Tag TimeBound -AlwaysFails)`n}" }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                TrRuns $script:trMarks 'latebound' | Should -Be 2
                $r.Text | Should -Match '0 passed, 1 failed'
                $r.Text | Should -Match 'FAIL late\.latebound'
                $r.Text | Should -Match 'FAIL late\.latebound \(run again alone: it failed again\)'
                $r.Text | Should -Not -Match 'WARNING: '
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        It 'a failure of a test that is not tagged TimeBound never runs again, and fails the run' {
            $dir = NewSuite @{ 'Plain.Tests.ps1' = "Describe 'plain' {`n    $(TrTest $script:trMarks 'plainflaky' -FirstFails)`n}" }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                TrRuns $script:trMarks 'plainflaky' | Should -Be 1 -Because 'only a test that bounds a time runs again'
                $r.Text | Should -Match 'FAIL plain\.plainflaky'
                $r.Text | Should -Not -Match 'runs again'
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        It 'a set-up failure in the group alone never runs again, and fails the run' {
            $marks = $script:trMarks -replace "'", "''"
            $body = @'
Describe 'setup' -Tag TimeBound {
    BeforeAll {
        $before = @(Get-ChildItem -LiteralPath '__MARKS__' -Filter 'setupbound-*').Count
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('setupbound-' + [guid]::NewGuid().ToString('N'))) 'ran'
        if ($before -eq 0) { throw 'the set-up broke' }
    }
    It 'x' { 1 | Should -Be 1 }
}
'@
            $dir = NewSuite @{ 'Setup.Tests.ps1' = $body.Replace('__MARKS__', $marks) }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                TrRuns $script:trMarks 'setupbound' | Should -Be 1
                $r.Text | Should -Match 'the set-up broke'
                $r.Text | Should -Not -Match 'runs again'
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        # Review of this item: the count of passed tests in the file forgave a
        # failed test that was skipped the second time, beside one that passed.
        It 'a TimeBound test that fails, then is skipped when run again while a test beside it passes: the run fails' {
            $marks = $script:trMarks -replace "'", "''"
            $body = @'
Describe 'skip' {
    It 'a' -Tag TimeBound {
        $before = @(Get-ChildItem -LiteralPath '__MARKS__' -Filter 'skipbound-*').Count
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('skipbound-' + [guid]::NewGuid().ToString('N'))) 'ran'
        if ($before -gt 0) { Set-ItResult -Skipped -Because 'the second run skips it'; return }
        10205 | Should -BeLessThan 8000
    }
    It 'b' -Tag TimeBound { 1 | Should -Be 1 }
}
'@
            $dir = NewSuite @{ 'Skip.Tests.ps1' = $body.Replace('__MARKS__', $marks) }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                TrRuns $script:trMarks 'skipbound' | Should -Be 2 -Because 'it ran again once'
                $r.Text | Should -Match 'FAIL skip\.a'
                $r.Text | Should -Not -Match 'WARNING: '
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        It 'a second run that ends with no result: the run fails, and says the second run ended without a result, with its error output' {
            $marks = $script:trMarks -replace "'", "''"
            $body = @'
Describe 'crash' {
    It 'a' -Tag TimeBound {
        $before = @(Get-ChildItem -LiteralPath '__MARKS__' -Filter 'crashbound-*').Count
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('crashbound-' + [guid]::NewGuid().ToString('N'))) 'ran'
        if ($before -gt 0) { [Console]::Error.WriteLine('the second run broke here'); [Environment]::Exit(3) }
        10205 | Should -BeLessThan 8000
    }
}
'@
            $dir = NewSuite @{ 'Crash.Tests.ps1' = $body.Replace('__MARKS__', $marks) }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                TrRuns $script:trMarks 'crashbound' | Should -Be 2
                $r.Text | Should -Match 'FAIL crash\.a'
                $r.Text | Should -Match 'FAIL the group alone, run again \(1 files\) ended without a result, so every file it ran fails'
                $r.Text | Should -Match 'the second run broke here'
                $r.Text | Should -Not -Match 'WARNING: '
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        # TEST-SILENT-CARRY-ON-1: a run that ends with no result and writes no
        # error output. The tool read the empty error file as $null and threw,
        # so it stopped with no total and no line that named the group.
        It 'a second run that ends with no result and no error output: the run fails, and says so' {
            $marks = $script:trMarks -replace "'", "''"
            $body = @'
Describe 'quiet' {
    It 'a' -Tag TimeBound {
        $before = @(Get-ChildItem -LiteralPath '__MARKS__' -Filter 'quietbound-*').Count
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('quietbound-' + [guid]::NewGuid().ToString('N'))) 'ran'
        if ($before -gt 0) { [Environment]::Exit(3) }
        10205 | Should -BeLessThan 8000
    }
}
'@
            $dir = NewSuite @{ 'Quiet.Tests.ps1' = $body.Replace('__MARKS__', $marks) }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                TrRuns $script:trMarks 'quietbound' | Should -Be 2
                $r.Text | Should -Match 'FAIL the group alone, run again \(1 files\) ended without a result, so every file it ran fails'
                $r.Text | Should -Not -Match 'null-valued'
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        It 'a group at once that ends with no result and no error output: the run fails, and names the group' {
            $dir = NewSuite @{ 'Quiet.Tests.ps1' = "Describe 'quiet' { It 'a' { [Environment]::Exit(0) } }" }
            try {
                $r = TrRun $dir
                $r.Code | Should -Be 1 -Because $r.Text
                $r.Text | Should -Match 'FAIL group 1 \(1 files\) ended without a result'
                $r.Text | Should -Not -Match 'null-valued'
            }
            finally { Remove-Item $dir -Recurse -Force }
        }

        It 'in GitHub Actions the warning is an annotation, and a line in the job summary' {
            $dir = NewSuite @{ 'Flaky.Tests.ps1' = "Describe 'flaky' {`n    $(TrTest $script:trMarks 'ghbound' -Tag TimeBound -FirstFails)`n}" }
            $summary = Join-Path $script:trMarks 'summary.md'
            try {
                $r = TrRun $dir @{ GITHUB_ACTIONS = 'true'; GITHUB_STEP_SUMMARY = $summary }
                $r.Code | Should -Be 0 -Because $r.Text
                $r.Text | Should -Match '(?m)^::warning title=A timing test passed only when run again::flaky\.ghbound \(Flaky\.Tests\.ps1\): Expected the actual value to be less than 8000, but got 10205'
                Test-Path -LiteralPath $summary | Should -BeTrue
                $text = Get-Content -LiteralPath $summary -Raw
                $text | Should -Match 'A timing test failed once, then passed when run again alone'
                $text | Should -Match '\| flaky\.ghbound \| Flaky\.Tests\.ps1 \| Expected the actual value to be less than 8000, but got 10205\. \|'
            }
            finally { Remove-Item $dir -Recurse -Force }
        }
    }
}

# TEST-SILENT-CARRY-ON-1: no wait of the tool or of these tests is without a
# limit. The tool waited for each group with WaitForExit() and no limit, and
# these tests started the tool with `&`: a test that hung held the CI job to
# its own time limit, with no line that named the group or the run.
Describe 'TEST-SILENT-CARRY-ON-1: the waits on a group, and on a nested run, have a limit' {

    BeforeAll {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:tool, [ref]$null, [ref]$null)
        foreach ($name in 'Wait-VmfTestGroups', 'Get-VmfGroupLimitFailure') {
            $fn = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $name }, $true) | Select-Object -First 1
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        $script:toolAst = $ast
        # A stand-in of a group's process. It records each limit asked and
        # each kill. One that ends answers at once. One that does not end
        # uses up the whole time it is asked for, as a real wait does: a
        # stand-in that answered at once let a phase limit that each group
        # got in full pass (review of this item). -StaysAfterKill: the kill
        # does not end it either (-KillThrows: the kill also throws). -Clock: a
        # stand-in clock for Wait-VmfTestGroups that the wait moves forward.
        $script:newStandIn = {
            param([bool]$Ends, [switch]$StaysAfterKill, [switch]$KillThrows, [int]$Id = 4242, [object]$Clock)
            $p = [pscustomobject]@{ Id = $Id; Clock = $Clock; Ends = $Ends; Stays = [bool]$StaysAfterKill; Throws = [bool]$KillThrows; Asked = [System.Collections.Generic.List[int]]::new(); Killed = [System.Collections.Generic.List[bool]]::new() }
            $p | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
                param([int]$ms)
                $this.Asked.Add($ms)
                if ($this.Ends) { return $true }
                # With a stand-in clock (-Clock), the wait moves that clock by exactly
                # the time asked, and no real time passes.
                if ($this.Clock) { $this.Clock.ElapsedMilliseconds += $ms } else { [System.Threading.Thread]::Sleep($ms) }
                $false
            }
            $p | Add-Member -MemberType ScriptMethod -Name Kill -Value {
                param([bool]$tree)
                $this.Killed.Add($tree)
                if (-not $this.Stays) { $this.Ends = $true }
                if ($this.Throws) { throw [System.InvalidOperationException]::new('the stand-in kill failed') }
            }
            [pscustomobject]@{ Label = 'g'; TimedOut = $false; StillRunning = $false; Paths = @('C:\t\G.Tests.ps1'); Process = $p }
        }
    }

    It 'a group that ends in the limit is not stopped' {
        $g = & $script:newStandIn $true
        Wait-VmfTestGroups -Group @($g) -LimitMinutes 1
        $g.TimedOut | Should -BeFalse
        $g.Process.Killed.Count | Should -Be 0
        $g.Process.Asked.Count | Should -Be 1
        $g.Process.Asked[0] | Should -BeGreaterThan 55000 -Because 'the wait asks for what is left of 60 s'
        $g.Process.Asked[0] | Should -BeLessOrEqual 60000
    }

    It 'a group that does not end is stopped with its children and marked; the others are still waited for' {
        $hung = & $script:newStandIn $false
        $fine = & $script:newStandIn $true
        Wait-VmfTestGroups -Group @($hung, $fine) -LimitMinutes 0.01
        $hung.TimedOut | Should -BeTrue
        $hung.StillRunning | Should -BeFalse -Because 'it ended after the kill'
        @($hung.Process.Killed) | Should -Be @($true) -Because 'the whole process tree is stopped'
        $hung.Process.Asked[0] | Should -BeLessOrEqual 600
        $fine.TimedOut | Should -BeFalse
        $fine.Process.Killed.Count | Should -Be 0
        $fine.Process.Asked.Count | Should -Be 1
    }

    # Review of this item: each group got the whole limit in turn, and no
    # test failed, because the stand-in answered at once. One limit for the
    # phase: a second group that does not end gets only what is left.
    It 'the limit is one for the phase: a second group that does not end is asked for only what is left of it' {
        # A stand-in clock that only the waits move: on the real Stopwatch, a
        # pause of 600 ms before the first read failed correct code (review).
        $clock = [pscustomobject]@{ ElapsedMilliseconds = [long]0 }
        $first = & $script:newStandIn $false -Clock $clock
        $second = & $script:newStandIn $false -Clock $clock
        Wait-VmfTestGroups -Group @($first, $second) -LimitMinutes 0.01 -Clock $clock
        $first.Process.Asked[0] | Should -Be 600 -Because 'the phase had just started'
        $second.Process.Asked[0] | Should -Be 0 -Because 'the first group used up the 600 ms of the phase'
        $first.TimedOut | Should -BeTrue
        $second.TimedOut | Should -BeTrue
    }

    # Review of this item: a kill that threw was hidden, and a process that
    # was still there after it was read as stopped.
    It 'a group still there after the kill is said, with its process id; the groups after it are still waited for' {
        $stays = & $script:newStandIn $false -StaysAfterKill -KillThrows -Id 9911
        $fine = & $script:newStandIn $true
        Wait-VmfTestGroups -Group @($stays, $fine) -LimitMinutes 0.01
        $stays.TimedOut | Should -BeTrue
        $stays.StillRunning | Should -BeTrue -Because 'the wait after the kill did not see it end'
        $fine.Process.Asked.Count | Should -Be 1 -Because 'the other results are kept'
        $fine.TimedOut | Should -BeFalse
        $f = Get-VmfGroupLimitFailure -Group $stays -LimitMinutes 0.01 -ErrorText "line one`n`nline two"
        $f.name | Should -Be 'g did not end in 0.01 minutes, so it was stopped, and every file it ran fails. Its process 9911 was still there 10 s after the kill, and may still run'
        @($f.why) | Should -Be @('Files: G.Tests.ps1', 'line one', 'line two')
    }

    It 'a kill that throws on a process that then ends is not said as still running' {
        $ended = & $script:newStandIn $false -KillThrows
        Wait-VmfTestGroups -Group @($ended) -LimitMinutes 0.01
        $ended.TimedOut | Should -BeTrue
        $ended.StillRunning | Should -BeFalse
        $f = Get-VmfGroupLimitFailure -Group $ended -LimitMinutes 0.01 -ErrorText ''
        $f.name | Should -Not -Match 'may still run'
        @($f.why) | Should -Be @('Files: G.Tests.ps1')
    }

    It 'every wait of the tool on a group goes through Wait-VmfTestGroups: no WaitForExit with no limit' {
        $bare = @($script:toolAst.FindAll({
                    $args[0] -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                    $args[0].Member.Extent.Text -eq 'WaitForExit' -and @($args[0].Arguments).Count -eq 0 }, $true))
        $bare.Count | Should -Be 0 -Because ('a wait with no limit: ' + (($bare | ForEach-Object { "line $($_.Extent.StartLineNumber)" }) -join ', '))
        $calls = @($script:toolAst.FindAll({
                    $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -eq 'Wait-VmfTestGroups' }, $true))
        $calls.Count | Should -Be 3 -Because 'the groups at once, the group alone and its run again'
    }

    # Tagged TimeBound: the group must reach the test inside the 12 s limit.
    It 'a test that hangs is stopped at the limit, the run fails and names its group, and the process is gone' -Tag TimeBound {
        $hungPids = @()
        $pidFile = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-hang-$([guid]::NewGuid().ToString('N').Substring(0, 8)).txt"
        $body = @'
Describe 'hang' {
    It 'never ends' {
        $info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($a in '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 600') { $info.ArgumentList.Add($a) }
        $info.UseShellExecute = $false
        $child = [System.Diagnostics.Process]::Start($info)
        Set-Content -LiteralPath '__PIDFILE__' "$PID $($child.Id)"
        Start-Sleep -Seconds 600
    }
}
'@
        $dir = NewSuite @{ 'Fine.Tests.ps1' = "Describe 'fine' { It 'a' { 1 | Should -Be 1 } }"; 'Hang.Tests.ps1' = $body.Replace('__PIDFILE__', $pidFile) }
        $saved = $global:PpChildLimitSeconds
        try {
            # 12 s: far more than a group takes to start Pester and reach the
            # test; a nested run that the limit does not stop fails at 300 s.
            $global:PpChildLimitSeconds = 300
            $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $dir -Groups 2 -GroupLimitMinutes 0.2
            $LASTEXITCODE | Should -Be 1 -Because $out
            $out | Should -Match 'did not end in 0\.2 minutes, so it was stopped, and every file it ran fails'
            $out | Should -Match 'Files: Hang\.Tests\.ps1' -Because 'the failure names the files of the group'
            $out | Should -Match '1 passed, 1 failed' -Because $out
            Test-Path -LiteralPath $pidFile | Should -BeTrue -Because 'the test reached its sleep before the limit'
            # The group's process, and the child its test started.
            $hungPids = @((Get-Content -LiteralPath $pidFile -Raw).Trim() -split ' ' | ForEach-Object { [int]$_ })
            $hungPids.Count | Should -Be 2
            $gone = [System.Diagnostics.Stopwatch]::StartNew()
            while ((Get-Process -Id $hungPids -ErrorAction SilentlyContinue) -and $gone.ElapsedMilliseconds -lt 30000) { Start-Sleep -Milliseconds 100 }
            Get-Process -Id $hungPids[0] -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the group was stopped'
            Get-Process -Id $hungPids[1] -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the group was stopped with its children'
        }
        finally {
            $global:PpChildLimitSeconds = $saved
            foreach ($id in $hungPids) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
        }
    }

    # Review of this item: the group alone and its run again are each held
    # to the limit too (a caller that passed 1440 minutes failed no test).
    # Each test writes its result, then holds its process open with a
    # thread that is not a background thread, as a hang after the result
    # would: the run passes only if the limit stops the group. 30 s: far
    # more than a group takes to start Pester and run one test; a run that
    # the limit does not stop fails at 150 s.
    Context 'the group alone and its run again are held to the limit' {

        BeforeAll {
            # Pester runs the test; then the process cannot end for 600 s.
            $script:holdOpen = @'
Add-Type -TypeDefinition 'public static class VmfHoldOpen { public static void Go() { var t = new System.Threading.Thread(() => System.Threading.Thread.Sleep(600000)); t.IsBackground = false; t.Start(); } }'
[VmfHoldOpen]::Go()
'@
        }
        BeforeEach {
            $script:hoMarks = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-ho-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            New-Item -ItemType Directory -Path $script:hoMarks | Out-Null
            $script:hoSaved = $global:PpChildLimitSeconds
            $global:PpChildLimitSeconds = 150
        }
        AfterEach {
            $global:PpChildLimitSeconds = $script:hoSaved
            Remove-Item $script:hoMarks -Recurse -Force -ErrorAction SilentlyContinue
        }

        It 'a group alone that writes a failed result and then does not end fails the run at the limit, and does not run again' -Tag TimeBound {
            $marks = $script:hoMarks -replace "'", "''"
            $body = @'
Describe 'held' {
    It 'a' -Tag TimeBound {
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('heldbound-' + [guid]::NewGuid().ToString('N'))) 'ran'
        __HOLD__
        10205 | Should -BeLessThan 8000
    }
}
'@
            $dir = NewSuite @{ 'Held.Tests.ps1' = $body.Replace('__MARKS__', $marks).Replace('__HOLD__', $script:holdOpen) }
            try {
                $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $dir -Groups 2 -GroupLimitMinutes 0.5
                $LASTEXITCODE | Should -Be 1 -Because $out
                @(Get-ChildItem -LiteralPath $script:hoMarks -Filter 'heldbound-*').Count | Should -Be 1 -Because 'a group alone stopped at the limit is not run again'
                $out | Should -Match 'FAIL the group alone \(1 files\) did not end in 0\.5 minutes, so it was stopped, and every file it ran fails'
                $out | Should -Not -Match 'run again \(|runs again, once'
            }
            finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
        }

        It 'a run again that writes a passing result and then does not end forgives nothing, and fails the run at the limit' -Tag TimeBound {
            $marks = $script:hoMarks -replace "'", "''"
            $body = @'
Describe 'late' {
    It 'a' -Tag TimeBound {
        $before = @(Get-ChildItem -LiteralPath '__MARKS__' -Filter 'latebound-*').Count
        Set-Content -LiteralPath (Join-Path '__MARKS__' ('latebound-' + [guid]::NewGuid().ToString('N'))) 'ran'
        if ($before -gt 0) {
            __HOLD__
            300 | Should -BeLessThan 8000
        }
        else { 10205 | Should -BeLessThan 8000 }
    }
}
'@
            $dir = NewSuite @{ 'Late.Tests.ps1' = $body.Replace('__MARKS__', $marks).Replace('__HOLD__', $script:holdOpen) }
            try {
                $out = Invoke-PpChild -NoProfile -File $script:tool -TestPath $dir -Groups 2 -GroupLimitMinutes 0.5
                $LASTEXITCODE | Should -Be 1 -Because $out
                @(Get-ChildItem -LiteralPath $script:hoMarks -Filter 'latebound-*').Count | Should -Be 2 -Because 'the first run failed, and the test ran again'
                $out | Should -Match 'FAIL late\.a'
                $out | Should -Match 'FAIL the group alone, run again \(1 files\) did not end in 0\.5 minutes, so it was stopped, and every file it ran fails'
                $out | Should -Not -Match 'passed only when run again'
                $out | Should -Not -Match 'WARNING: '
            }
            finally { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    It 'a nested run of these tests that does not end is stopped, and the test fails with its text' {
        $saved = $global:PpChildLimitSeconds
        try {
            $global:PpChildLimitSeconds = 3
            { Invoke-PpChild -NoProfile -Command 'Write-Output started; Start-Sleep -Seconds 600' } |
                Should -Throw '*did not end in 3 s, so it was stopped with its children*'
        }
        finally { $global:PpChildLimitSeconds = $saved }
    }
}
