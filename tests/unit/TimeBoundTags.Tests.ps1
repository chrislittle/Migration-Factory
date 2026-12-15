#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
<#
TIMING-TESTS-SWEEP-1: a time bound in a test is one of two kinds.

  1. A guard against a wait with no limit. Its bound is far from the correct
     time, so a slow runner cannot reach it, and the wait with no limit still
     fails it (it never ends, and the test's own outer limit ends it).
  2. A near bound: a limit and a short slack (a control timer of
     tests/unit/_LimitWatch.ps1, a thread pool held by VmfPoolStarver, a few
     hundred ms over a limit). Such a test is tagged TimeBound, and
     tools/Invoke-VmfPesterParallel.ps1 runs it in one group alone, after the
     groups that run at once.

Tests with near bounds failed CI for three days in December 2026 on runners
that run 4 groups at once, each time with nothing broken (main run 49022295659:
a 2 s limit ended at 3.05 s). Each fix then fixed only the test in front of
it. These checks make the choice for every test that has such a bound.
#>
BeforeAll {
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    $script:unit = $PSScriptRoot
    $script:js = Join-Path $PSScriptRoot '..' 'js'

    # Kind 1 with a plain Stopwatch: each a guard against a wait with no
    # limit, with its bound and the time of the wait it guards. A new test
    # with a Stopwatch and an upper bound goes here, with its numbers, or is
    # tagged TimeBound.
    $script:noLimitGuards = @{
        'AzureOps.Tests.ps1|a lost lease while the script runs stops the wait at once, and the job is removed'                = 'bound 10 s; the job never answers, so the wait with no stop runs to its limit of 20 s'
        'JsTestHang.Tests.ps1|a test that waits forever while a timer repeats fails with its name, and the next test still runs' = 'bound 30 s; the test with no limit never ends'
        'PlanWriteRace.Tests.ps1|a folder that is gone is a change, said at once - not ten seconds of waiting'                 = 'bound 6 s; the wait for the lock is 10 s'
        'RollbackCapacity.Tests.ps1|stops waiting at once when Azure reports a failed start newer than the request, and names the code' = 'bound 10 s; the wait to the start limit is 30 s'
    }

    # Tests that use the control timer or hold the thread pool, and bound no
    # real end: each with why. They run in the groups at once.
    $script:notNear = @{
        'LimitWatch.Tests.ps1|a request that ends before its limit fails'                                 = 'checks the arithmetic of the helper on a time it gives itself'
        'LimitWatch.Tests.ps1|the time past each control is summed over limits that ran one after another' = 'the ends are the control times plus fixed numbers'
        'LimitWatch.Tests.ps1|a watch with no time it ended is not a pass'                                 = 'checks a refusal, no time'
        'StoreCallStarved.Tests.ps1|records the most work the pool had waiting during the service call'    = 'holds the pool and counts the work waiting, no time'
    }

    # An upper bound on a duration that a helper or the script under test
    # measured (`$r.Ms | Should -BeLessThan 6500`): no clock call is in the
    # It, so the Stopwatch rule cannot see it. The bound is on a name that
    # says a time: .Ms, .ms, .<name>Ms, $<name>Ms, $<name>Seconds, .Elapsed...,
    # .TotalSeconds, .TotalMilliseconds, and .Held (the milliseconds a test
    # server held a request). Match it with -cmatch: in any case '.Items'
    # ends in 'ms'.
    $script:durationBound = '(\.(Ms|ms|Held|Elapsed\w*|TotalSeconds|TotalMilliseconds)\b|\.\w+Ms\b|\$\w+Ms\b|\$\w+Seconds\b|\$(ms|elapsed)\b)[^|\r\n]*\|\s*Should\s+-BeLess(Than|OrEqual)\b'

    # A bound on a time in a page test: the time since a mark, less than N ms.
    $script:jsBound = '(?:Date|performance)\.now\(\)\s*-\s*[A-Za-z_]\w*\s*<=?\s*(\d+)'

    # Near bounds with no text shape: a count of tries made on a real clock,
    # or a window that a bash test holds and the It reads (the bound is in the
    # bash file, which these checks do not read). Each is tagged; the check
    # below holds the tag.
    $script:nearNoShape = @{
        'GuestImdsMonotonicClock.Tests.ps1|a clock set 60 seconds forward after the first try does not end the tries' = 'at least 2 tries in 4 s, 2 s apart'
        'GuestImdsMonotonicClock.Tests.ps1|a clock set 12 seconds back after the first try does not add tries'       = 'at least 2 tries in 4 s, 2 s apart'
        'GuestPackageManagerLimit.Tests.ps1|the Linux test ends with no failure'                                      = 'package-manager-limit.test.sh: each call ends 4.7 s to 8.5 s after it starts, on a limit of 6 s'
    }

    # Tests with such a bound that is not on a wait: each with why.
    $script:notAWait = @{
        'CallTimings.Tests.ps1|counts each read as a store call, one token, and the batch''s wall time once'                  = 'compares two recorded times with each other'
        'PerfTelemetryHung.Tests.ps1|the limit is 100 seconds, well inside the five-minute limit of the service'             = 'a configured limit, not a measured time'
        'SchedulePass.Tests.ps1|a scheduled wave whose time has not come: the run waits in the record until that time'      = 'the difference of two stored times'
        'StoreRequestTimeout.Tests.ps1|two requests with no answer end inside the 90 seconds a pass keeps after its budget'  = 'configured limits, not a measured time'
    }


    # Each It of a file's text, with its code (no comments) and whether it or
    # a block around it has the tag TimeBound, in any case, as Pester reads it.
    function Get-TbIt {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$File)
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'It' }, $true)
        foreach ($call in $calls) {
            $tagged = $false
            $node = $call
            while ($node) {
                if ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in 'It', 'Describe', 'Context') {
                    $elements = @($node.CommandElements)
                    for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                        if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$i].ParameterName -eq 'Tag' -and
                            $elements[$i + 1].Extent.Text -match '\bTimeBound\b') { $tagged = $true }
                    }
                }
                $node = $node.Parent
            }
            [pscustomobject]@{
                File   = $File
                Name   = [string]$call.CommandElements[1].SafeGetValue()
                Line   = $call.Extent.StartLineNumber
                Code   = Get-VmfCodeOnly -Language PowerShell -Text $call.Extent.Text
                Tagged = $tagged
            }
        }
    }

    # Every test file under tests/unit. This file names the patterns it looks
    # for, so it is not read.
    $script:its = foreach ($file in Get-ChildItem $script:unit -Filter '*.Tests.ps1' -Recurse | Where-Object { $_.FullName -ne $PSCommandPath }) {
        Get-TbIt -Text ([System.IO.File]::ReadAllText($file.FullName)) -File $file.Name
    }
}

Describe 'TIMING-TESTS-SWEEP-1: every near time bound runs in the group alone' {

    It 'the checks read the tests (a check that finds nothing cannot fail)' {
        @($script:its).Count | Should -BeGreaterThan 1000
        @($script:its | Where-Object Tagged).Count | Should -BeGreaterThan 10
    }

    It 'every test that bounds an end with the control timer, or holds the thread pool, is tagged TimeBound' {
        $near = @($script:its | Where-Object { $_.Code -match '\[VmfLimitWatch\]::new|Assert-VmfEndedAtLimit|\[VmfPoolStarver\]::Starve' })
        $near.Count | Should -BeGreaterThan 10 -Because 'these tests exist (19 in the public copy, which leaves out the CI runners)'
        $untagged = @($near | Where-Object { -not $_.Tagged -and -not $script:notNear.ContainsKey("$($_.File)|$($_.Name)") } | ForEach-Object { "$($_.File):$($_.Line) $($_.Name)" })
        $untagged | Should -BeNullOrEmpty -Because 'a near bound beside other groups fails on a busy runner with nothing broken'
    }

    It 'every test with a Stopwatch and an upper bound is tagged TimeBound, or is a listed guard against a wait with no limit' {
        $bounded = @($script:its | Where-Object { $_.Code -match 'Stopwatch\]::StartNew' -and $_.Code -match 'Should -BeLess(Than|OrEqual)' })
        $bounded.Count | Should -BeGreaterThan 10 -Because 'these tests exist'
        $neither = @($bounded | Where-Object { -not $_.Tagged -and -not $script:noLimitGuards.ContainsKey("$($_.File)|$($_.Name)") } |
                ForEach-Object { "$($_.File):$($_.Line) $($_.Name)" })
        $neither | Should -BeNullOrEmpty -Because 'each time bound is either a wide guard against no limit, or a near bound in the group alone'
    }

    It 'every test with an upper bound on a duration that a helper or a script measured is tagged TimeBound, or is listed' {
        $bounded = @($script:its | Where-Object { $_.Code -cmatch $script:durationBound })
        $bounded.Count | Should -BeGreaterThan 5 -Because 'these tests exist'
        $neither = @($bounded | Where-Object {
                $key = "$($_.File)|$($_.Name)"
                -not $_.Tagged -and -not $script:noLimitGuards.ContainsKey($key) -and -not $script:notAWait.ContainsKey($key)
            } | ForEach-Object { "$($_.File):$($_.Line) $($_.Name)" })
        $neither | Should -BeNullOrEmpty -Because 'a bound on a measured time with no clock call in the It is still a near bound when it sits near its time'
    }

    It 'the duration rule sees each shape of a measured time, and not a count or a list' {
        $text = @'
Describe 'shapes' {
    It 'a' { $r.Ms | Should -BeLessThan 6500 }
    It 'b' { [int]$x.Run.Doc.ms | Should -BeLessThan 8000 }
    It 'c' { $global:SbdAgain[0].AtMs | Should -BeLessThan 1600 }
    It 'd' { $closedMs | Should -BeLessThan 2000 }
    It 'e' { $sw.Elapsed.TotalSeconds | Should -BeLessThan 3 }
    It 'f' { $clock.ElapsedMilliseconds | Should -BeLessOrEqual 10 }
    It 'j' { $r.Held[0] | Should -BeLessThan 6000 }
    It 'g' { $r.Items.Count | Should -BeLessThan 4 }
    It 'h' { $r.Tries | Should -BeLessOrEqual 4 }
    It 'i' { $r.Ms | Should -BeGreaterThan 100 }
}
'@
        $found = @(Get-TbIt -Text $text -File 'sample')
        ($found | Where-Object { $_.Code -cmatch $script:durationBound }).Name | Should -Be @('a', 'b', 'c', 'd', 'e', 'f', 'j')
    }

    It 'the page rule sees a bound on Date.now and on performance.now, and not a count' {
        $js = "ok(Date.now() - t0 < 600); ok(performance.now() - start <= 700); ok(list.length < 800);"
        @([regex]::Matches($js, $script:jsBound) | ForEach-Object { $_.Groups[1].Value }) | Should -Be @('600', '700')
    }

    It 'a listed near bound with no text shape is tagged TimeBound' {
        foreach ($key in $script:nearNoShape.Keys) {
            $file, $name = $key -split '\|', 2
            $found = @($script:its | Where-Object { $_.File -eq $file -and $_.Name -eq $name })
            $found.Count | Should -Be 1 -Because "$key is a test"
            $found[0].Tagged | Should -BeTrue -Because "$key bounds a real end: $($script:nearNoShape[$key])"
        }
    }

    It 'a test listed as bounding no wait is still a test, still has the bound, and is not tagged' {
        foreach ($key in $script:notAWait.Keys) {
            $file, $name = $key -split '\|', 2
            $found = @($script:its | Where-Object { $_.File -eq $file -and $_.Name -eq $name })
            $found.Count | Should -Be 1 -Because "$key is a test"
            $found[0].Tagged | Should -BeFalse
            $found[0].Code | Should -MatchExactly $script:durationBound -Because "$key still has the bound"
        }
    }

    It 'a listed guard against a wait with no limit is not tagged, and is still a test' {
        foreach ($key in $script:noLimitGuards.Keys) {
            $file, $name = $key -split '\|', 2
            $found = @($script:its | Where-Object { $_.File -eq $file -and $_.Name -eq $name })
            $found.Count | Should -Be 1 -Because "$key is a test"
            $found[0].Tagged | Should -BeFalse -Because "$key has a wide bound, so it runs in the groups at once"
            $found[0].Code | Should -Match 'Stopwatch\]::StartNew' -Because "$key still bounds its time"
        }
    }

    It 'a test listed as bounding no real end is still a test, and is not tagged' {
        foreach ($key in $script:notNear.Keys) {
            $file, $name = $key -split '\|', 2
            $found = @($script:its | Where-Object { $_.File -eq $file -and $_.Name -eq $name })
            $found.Count | Should -Be 1 -Because "$key is a test"
            $found[0].Tagged | Should -BeFalse -Because "$key runs in the groups at once"
        }
    }

    It 'a tag on the It, the Context or the Describe counts, in any case; another tag does not' {
        $text = @"
Describe 'd' -Tag TimeBound { It 'on the Describe' { } }
Describe 'e' { Context 'c' -Tag 'timebound', 'Other' { It 'on the Context' { } } }
Describe 'f' { It 'on the It' -Tag @('TimeBound') { } ; It 'other tag' -Tag 'Slow' { } ; It 'no tag' { } }
"@
        $found = @(Get-TbIt -Text $text -File 'sample')
        ($found | Where-Object Tagged).Name | Should -Be @('on the Describe', 'on the Context', 'on the It')
        ($found | Where-Object { -not $_.Tagged }).Name | Should -Be @('other tag', 'no tag')
    }

    It 'a page test bound on Date.now or performance.now is wide: 5 seconds or more' {
        # The page tests have no group alone, so each of their time bounds is
        # a guard against a wait with no limit, far from its correct time.
        $found = 0
        foreach ($file in Get-ChildItem $script:js -Filter '*.test.js') {
            $code = Get-VmfCodeOnly -Path $file.FullName -Language CStyle
            foreach ($m in [regex]::Matches($code, $script:jsBound)) {
                $found++
                [int]$m.Groups[1].Value | Should -BeGreaterOrEqual 5000 -Because "$($file.Name): $($m.Value)"
            }
        }
        $found | Should -BeGreaterThan 1 -Because 'these bounds exist'
    }
}
