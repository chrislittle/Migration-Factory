#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# SCHED-1: a scheduled wave is a recorded decision, not a hidden timer. These
# tests pin the properties that make it safe: it is visible, it is cancellable,
# and it never becomes a way around sign-off.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    # TEST-1: anything this file forgets to mock must fail as a TEST error,
    # not quietly reach real Azure. Placed before the file's own mocks so
    # those still win where they exist.
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    . (Join-Path $PSScriptRoot '_RecordVersion.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath

    function Script:NewSchedRun {
        $rp = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-sch-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        InModuleScope VmMigrationFactory -Parameters @{ rp = $rp } {
            Initialize-VmfRun -RunPath $rp -RunId 'sch-test' | Out-Null
        }
        $rp
    }
}

Describe 'Set-VmfWaveSchedule - starting a wave later' {
    BeforeEach { $script:run = Script:NewSchedRun }
    AfterEach { if (Test-Path $script:run) { Remove-Item $script:run -Recurse -Force } }

    It 'records who scheduled it, when it runs, and why' {
        $at = (Get-Date).ToUniversalTime().AddHours(8)
        $s = Set-VmfWaveSchedule -RunPath $script:run -Wave 'prod-1' -RunAtUtc $at `
            -ScheduledBy 'lead@example.com' -Note 'friday change window'
        $s.wave | Should -Be 'prod-1'
        $s.scheduledBy | Should -Be 'lead@example.com'
        # MACHINES-AT-ONCE-RANGE-1: the wave starts at its own number, read when it starts.
        $s.PSObject.Properties['throttle'] | Should -BeNullOrEmpty
        $s.state | Should -Be 'pending'
        ([datetime]::Parse($s.runAtUtc)).ToUniversalTime().Hour | Should -Be $at.Hour
        $events = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:run } { Read-VmfEvents -RunPath $rp }
        ($events | Where-Object { $_.step -eq 'schedule' -and $_.detail -match 'friday change window' }) | Should -Not -BeNullOrEmpty
    }

    It 'refuses a time that has already passed' {
        { Set-VmfWaveSchedule -RunPath $script:run -Wave 'prod-1' -RunAtUtc (Get-Date).AddHours(-1) -Note 'x' } |
            Should -Throw '*already in the past*'
    }

    It 'is visible to anything that reads the run' {
        Set-VmfWaveSchedule -RunPath $script:run -Wave 'prod-1' -RunAtUtc (Get-Date).AddHours(2) -Note 'x' | Out-Null
        Set-VmfWaveSchedule -RunPath $script:run -Wave 'prod-2' -RunAtUtc (Get-Date).AddHours(3) -Note 'y' | Out-Null
        @(Get-VmfWaveSchedule -RunPath $script:run).Count | Should -Be 2
        @(Get-VmfWaveSchedule -RunPath $script:run -Wave 'prod-1').Count | Should -Be 1
    }

    It 'can be cancelled before it fires, and the cancellation is recorded too' {
        Set-VmfWaveSchedule -RunPath $script:run -Wave 'prod-1' -RunAtUtc (Get-Date).AddHours(2) -Note 'x' | Out-Null
        $c = Remove-VmfWaveSchedule -RunPath $script:run -Wave 'prod-1' -CancelledBy 'lead@example.com' -Note 'window moved'
        $c.Cancelled | Should -BeTrue
        @(Get-VmfWaveSchedule -RunPath $script:run).Count | Should -Be 0
        $events = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:run } { Read-VmfEvents -RunPath $rp }
        ($events | Where-Object { $_.detail -match 'cancelled by lead@example.com' }) | Should -Not -BeNullOrEmpty
    }

    It 'cancelling something that was never scheduled says so' {
        { Remove-VmfWaveSchedule -RunPath $script:run -Wave 'ghost' } | Should -Throw '*No schedule*'
    }

    It 'only releases schedules whose time has actually come' {
        Set-VmfWaveSchedule -RunPath $script:run -Wave 'soon' -RunAtUtc (Get-Date).AddMinutes(30) -Note 'x' | Out-Null
        Set-VmfWaveSchedule -RunPath $script:run -Wave 'later' -RunAtUtc (Get-Date).AddHours(6) -Note 'y' | Out-Null
        # SCHEDULE-START-ONCE-1: the schedule pass reads the due schedules
        # through Get-VmfScheduleStep (Get-VmfDueWaveSchedule was used by
        # nothing after that, and was removed).
        $due = InModuleScope VmMigrationFactory -Parameters @{ rp = $script:run } { param($rp) @(Get-VmfScheduleStep -RunPath $rp -AsOf (Get-Date).ToUniversalTime().AddHours(1)) }
        @($due).Count | Should -Be 1
        @($due)[0].Wave | Should -Be 'soon'
        @($due)[0].Step | Should -Be 'due'
        # nothing is due yet at the moment of scheduling
        @(InModuleScope VmMigrationFactory -Parameters @{ rp = $script:run } { param($rp) @(Get-VmfScheduleStep -RunPath $rp -AsOf (Get-Date).ToUniversalTime()) }).Count | Should -Be 0
    }

    It 'scheduling is NOT approving - the sign-off gate stays ahead of it' {
        # The engine refuses an unapproved wave whoever asks, so a schedule
        # cannot be used to slip past sign-off. Proven by the approval gate's
        # own tests; asserted here as the contract this feature relies on.
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:run } {
            Set-VmfWaveSchedule -RunPath $rp -Wave 'prod-1' -RunAtUtc (Get-Date).AddHours(1) -Note 'x' | Out-Null
            # a schedule document must never carry anything approval-shaped
            $doc = Read-VmfStoreJson -RunPath $rp -RelPath 'schedules/prod-1.json' -Depth 8
            $doc.PSObject.Properties.Name | Should -Not -Contain 'approvedBy'
            $doc.PSObject.Properties.Name | Should -Not -Contain 'planHash'
            Test-VmfStoreItem -RunPath $rp -RelPath 'approvals/prod-1.json' | Should -BeFalse
        }
    }
}


Describe 'Maintenance windows (SCHED-1 / arch section 9)' {
    BeforeAll {
        function Global:Entry { param([string]$Path = 'A') [pscustomobject]@{ schemaVersion = (Get-VmfTestPlanEntryVersion); vmId = "/vm/$([guid]::NewGuid())"; wave = 'w'; path = $Path } }
    }
    AfterAll { Remove-Item 'function:\Entry' -ErrorAction SilentlyContinue }

    It 'estimates from published expectations when the run has no history yet' {
        InModuleScope VmMigrationFactory {
            # six resizes, three at a time -> two rounds of ~10 min, plus safety
            $e = Get-VmfWaveDurationEstimate -Entries @(1..6 | ForEach-Object { [pscustomobject]@{ path = 'A' } }) -Throttle 3
            $e.Machines | Should -Be 6
            $e.EstimateMinutes | Should -Be 25    # (6 * 10 / 3) * 1.25
            $e.BasedOn | Should -Match 'expected times'
        }
    }

    It 'rebuilds are estimated higher than resizes - a wave of one is not a wave of the other' {
        InModuleScope VmMigrationFactory {
            $a = Get-VmfWaveDurationEstimate -Entries @([pscustomobject]@{ path = 'A' }) -Throttle 1
            $b = Get-VmfWaveDurationEstimate -Entries @([pscustomobject]@{ path = 'B' }) -Throttle 1
            $b.EstimateMinutes | Should -BeGreaterThan $a.EstimateMinutes
        }
    }

    It 'prefers what THIS run has actually done over any table' {
        InModuleScope VmMigrationFactory {
            # a machine that really took 60 minutes should outweigh the 10-minute default
            $docs = @([pscustomobject]@{ state = 'MIGRATED'; path = 'A'; history = @(
                [pscustomobject]@{ durationSec = 3600 }) })
            $e = Get-VmfWaveDurationEstimate -Entries @([pscustomobject]@{ path = 'A' }) -StateDocs $docs -Throttle 1
            $e.EstimateMinutes | Should -Be 75    # 60 * 1.25
            $e.BasedOn | Should -Match 'already done'
        }
    }

    It 'refuses a wave that will not fit, and says why in numbers' {
        # SCHEDULE-WINDOW-LATE-START-1: the check reads the clock; here the
        # window starts now, so the whole window is left.
        $script:now = [datetime]::UtcNow
        $rp = Script:NewSchedRun
        try {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $rp } {
                Write-VmfStoreJson -RunPath $rp -RelPath 'plan.json' -Depth 24 -Document ([ordered]@{
                    schemaVersion = 1
                    entries = @(1..10 | ForEach-Object { [ordered]@{ schemaVersion = (Get-VmfTestPlanEntryVersion); vmId = "/vm/$_"; wave = 'prod-1'; path = 'A'; policy = [ordered]@{ throttle = 5 } } })
                })
            }
            $tight = Test-VmfWaveWindow -RunPath $rp -PlanPath (Join-Path $rp 'plan.json') -Wave 'prod-1' -WindowMinutes 20 `
                -WindowStartUtc $script:now -NowUtc $script:now
            $tight.Fits | Should -BeFalse
            $tight.Reason | Should -Match '20 minute window'
            $tight.Reason | Should -Match 'split the wave' -Because 'a refusal should say what to do about it'

            $roomy = Test-VmfWaveWindow -RunPath $rp -PlanPath (Join-Path $rp 'plan.json') -Wave 'prod-1' -WindowMinutes 600 `
                -WindowStartUtc $script:now -NowUtc $script:now
            $roomy.Fits | Should -BeTrue
            $roomy.EstimateMinutes | Should -BeLessOrEqual 600
        }
        finally { Remove-Item $rp -Recurse -Force }
    }
}

# SCHEDULE-WINDOW-LATE-START-1 (CODE-AUDIT-1 wave 2, FACADE-1): the window
# check compared the estimate with the window's LENGTH and read no clock, so a
# wave due at 02:00 with a 60 minute window passed it at noon and started in
# business hours. The check now takes the window start, its length and the
# current time, and compares the estimate with the time LEFT.
Describe 'SCHEDULE-WINDOW-LATE-START-1: the window check reads the clock' {
    BeforeAll {
        # One machine, 5 at once: about 13 minutes (10 minutes, safety 1.25).
        $script:rpw = Script:NewSchedRun
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:rpw } {
            param($rp)
            Write-VmfStoreJson -RunPath $rp -RelPath 'plan.json' -Depth 24 -Document ([ordered]@{
                schemaVersion = 1
                entries = @([ordered]@{ schemaVersion = (Get-VmfTestPlanEntryVersion); vmId = '/vm/1'; wave = 'w1'; path = 'A'; policy = [ordered]@{ throttle = 5 } }) })
        }
        $script:start = [datetime]::new(2026, 11, 26, 2, 0, 0, [System.DateTimeKind]::Utc)
        $script:Fit = { param([double]$MinutesAfterStart, [int]$Window = 60)
            Test-VmfWaveWindow -RunPath $script:rpw -PlanPath (Join-Path $script:rpw 'plan.json') -Wave 'w1' -WindowMinutes $Window `
                -WindowStartUtc $script:start -NowUtc $script:start.AddMinutes($MinutesAfterStart)
        }
        $script:estimate = (& $script:Fit 0).EstimateMinutes
    }
    AfterAll { if (Test-Path $script:rpw) { Remove-Item $script:rpw -Recurse -Force } }

    It 'the estimate the cases are built on is shorter than the window' {
        $script:estimate | Should -Be 13
    }

    It 'at the start of the window the whole window is left, and the wave fits' {
        $fit = & $script:Fit 0
        $fit.Fits | Should -BeTrue
        $fit.Code | Should -BeExactly 'fits'
        $fit.MinutesLeft | Should -Be 60
        $fit.Ended | Should -BeFalse
        $fit.WindowEndUtc | Should -Be $script:start.AddMinutes(60)
    }

    It 'before the window starts, the whole window is left: the time left counts from the window start' {
        $fit = & $script:Fit -10
        $fit.Fits | Should -BeTrue
        $fit.MinutesLeft | Should -Be 60
    }

    It 'inside the window, with the estimate exactly the time left: it fits' {
        $fit = & $script:Fit (60 - $script:estimate)
        $fit.Fits | Should -BeTrue
        $fit.MinutesLeft | Should -Be $script:estimate
    }

    It 'one minute later the estimate is longer than the time left: it does not fit' {
        $fit = & $script:Fit (60 - $script:estimate + 1)
        $fit.Fits | Should -BeFalse
        $fit.Code | Should -BeExactly 'longerThanTimeLeft'
        $fit.Ended | Should -BeFalse
        $fit.Reason | Should -BeExactly "about 13 minutes for 1 machines, longer than the 12 minutes left in the 60 minute window, which ends at 2026-11-26 03:00 UTC"
    }

    It 'in the last minute of the window it does not fit' {
        $fit = & $script:Fit 59
        $fit.Fits | Should -BeFalse
        $fit.Code | Should -BeExactly 'longerThanTimeLeft'
    }

    It 'one minute after the window ended: ended, and it does not fit' {
        $fit = & $script:Fit 61
        $fit.Fits | Should -BeFalse
        $fit.Ended | Should -BeTrue
        $fit.Code | Should -BeExactly 'ended'
        $fit.MinutesLeft | Should -Be 0
        $fit.Reason | Should -BeExactly 'the 60 minute window ended at 2026-11-26 03:00 UTC'
    }

    It 'at the end of the window exactly: ended' {
        (& $script:Fit 60).Code | Should -BeExactly 'ended'
    }

    It 'ten hours after the start (the audit case): ended, though the estimate is shorter than the window' {
        $fit = & $script:Fit 600
        $fit.EstimateMinutes | Should -BeLessThan 60 -Because 'on the length alone the wave fits'
        $fit.Fits | Should -BeFalse
        $fit.Code | Should -BeExactly 'ended'
    }

    It 'a window shorter than the estimate does not fit at its start, with the advice for the length' {
        $fit = & $script:Fit 0 -Window 10
        $fit.Fits | Should -BeFalse
        $fit.Code | Should -BeExactly 'longerThanWindow'
        $fit.Reason | Should -Match 'split the wave'
    }

    It 'the clock is a parameter the caller must give, with the window start' {
        $cmd = Get-Command Test-VmfWaveWindow
        foreach ($name in 'WindowStartUtc', 'NowUtc') {
            $cmd.Parameters[$name].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -Contain $true
        }
    }
}

Describe 'SCHEDULE-WINDOW-LATE-START-1: the start line says the real start time when the start is late' {
    It 'a start up to 10 minutes after the time is a start at its scheduled time; a later one names the time' {
        InModuleScope VmMigrationFactory {
            $sched = [pscustomobject]@{ runAtUtc = '2026-11-26T02:00:00.0000000Z' }
            $at = [datetime]::new(2026, 11, 26, 2, 0, 0, [System.DateTimeKind]::Utc)
            Get-VmfScheduledStartWhen -Schedule $sched -StartedUtc $at.AddMinutes(-1) | Should -BeExactly 'at its scheduled time'
            Get-VmfScheduledStartWhen -Schedule $sched -StartedUtc $at.AddMinutes(4) | Should -BeExactly 'at its scheduled time'
            Get-VmfScheduledStartWhen -Schedule $sched -StartedUtc $at.AddMinutes(10) | Should -BeExactly 'at its scheduled time'
            Get-VmfScheduledStartWhen -Schedule $sched -StartedUtc $at.AddMinutes(11) | Should -BeExactly 'at 2026-11-26 02:11 UTC, 11 minutes after its scheduled time'
            Get-VmfScheduledStartWhen -Schedule $sched -StartedUtc $at.AddHours(10) | Should -BeExactly 'at 2026-11-26 12:00 UTC, 600 minutes after its scheduled time'
            # A date value, as ConvertFrom-Json without -DateKind String gives it.
            Get-VmfScheduledStartWhen -Schedule ([pscustomobject]@{ runAtUtc = $at }) -StartedUtc $at.AddMinutes(30) | Should -BeExactly 'at 2026-11-26 02:30 UTC, 30 minutes after its scheduled time'
        }
    }
}
Describe 'SCHEDULE-WINDOW-LATE-START-1 review: the way out of a held schedule' {
    It 'a new start time always; Cancel then Start this wave only when no signed-off plan starts the wave' {
        InModuleScope VmMigrationFactory {
            Get-VmfScheduleHeldWayOut -Covered | Should -BeExactly 'To start it, select Set a new start time on the wave.'
            Get-VmfScheduleHeldWayOut | Should -BeExactly 'To start it, select Set a new start time on the wave. To start it now, select Cancel the scheduled start, then select Start this wave.'
        }
    }

    It 'a plan that nobody signed off does not start a wave by itself' {
        $rp = Script:NewSchedRun
        try {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $rp } {
                param($rp)
                Write-VmfStoreJson -RunPath $rp -RelPath 'plan.json' -Depth 24 -Document ([ordered]@{
                    schemaVersion = 1
                    entries = @([ordered]@{ schemaVersion = (Get-VmfTestPlanEntryVersion); vmId = '/vm/1'; wave = 'w1'; path = 'A'; policy = [ordered]@{ requireApproval = $false } }) })
                Test-VmfPlanStartsWaveUnscheduled -RunPath $rp -PlanText (Read-VmfTextDocument -Path (Join-Path $rp 'plan.json')) -Wave 'w1' | Should -BeFalse
                Test-VmfPlanStartsWaveUnscheduled -RunPath $rp -PlanText '' -Wave 'w1' | Should -BeFalse
            }
        }
        finally { Remove-Item $rp -Recurse -Force }
    }
}
Describe 'SCHEDULE-WINDOW-LATE-START-1 review: the service and the page decide "the plan starts this wave" from one list' {
    It 'Test-VmfPlanStartsWaveUnscheduled gives each case of tests/fixtures/plan-starts-wave.json' {
        $cases = @((Get-Content (Join-Path $PSScriptRoot '..' 'fixtures' 'plan-starts-wave.json') -Raw | ConvertFrom-Json).cases)
        $cases.Count | Should -BeGreaterThan 0
        $asked = 0
        foreach ($c in $cases) {
            # The plan's own two reads, as each case gives them.
            Mock -ModuleName VmMigrationFactory Test-VmfPlanRunConsent { @{ Pass = [bool]$c.signedOff; ExactPlan = [bool]$c.exactPlan } }.GetNewClosure()
            Mock -ModuleName VmMigrationFactory Test-VmfPlanRunWaveSigned { if ($c.waveApprovalCurrent) { $null } else { [pscustomobject]@{ Code = 'signOffOutOfDate' } } }.GetNewClosure()
            # Nothing is read from this folder: both reads are the case's own.
            $got = InModuleScope VmMigrationFactory -Parameters @{ rp = (Join-Path $TestDrive 'none') } { param($rp) Test-VmfPlanStartsWaveUnscheduled -RunPath $rp -PlanText '{"entries":[]}' -Wave 'w1' }
            $got | Should -Be ([bool]$c.startsWave) -Because $c.name
            $asked++
        }
        $asked | Should -Be $cases.Count
    }
}