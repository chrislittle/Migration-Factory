function Test-VmfWaveWindow {
    <#
    .SYNOPSIS
        SCHED-1 / arch section 9: would this wave finish inside its
        maintenance window, starting now? Answered before it starts, not
        discovered halfway.
    .DESCRIPTION
        A wave that overruns its change window is worse than one that never
        started: machines are mid-migration when the window closes. So a
        scheduled wave carrying a window is checked first, and refused with
        the numbers if it will not fit.

        SCHEDULE-WINDOW-LATE-START-1 (CODE-AUDIT-1 wave 2, FACADE-1): the
        window is a time on the clock - it starts at WindowStartUtc (the
        schedule's start time) and lasts WindowMinutes - and the estimate is
        compared with the time LEFT at NowUtc. Before, it was compared with
        the window's length alone, with no clock, so a wave due at 02:00 with
        a 60 minute window passed at noon, and its machines were stopped and
        resized in business hours. The window start, its length and the
        current time come from the caller, from one clock, so a test can give
        each one.

        Returns the verdict AND the reasoning, so the answer can be shown to
        a person rather than just enforced. Code says which case it is:
        fits, ended (no time left), longerThanWindow (the estimate is longer
        than the whole window), longerThanTimeLeft.
    .EXAMPLE
        Test-VmfWaveWindow -RunPath .\run1 -PlanPath .\run1\plan.json -Wave prod-1 -WindowMinutes 240 -WindowStartUtc $runAt -NowUtc (Get-Date).ToUniversalTime()
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][string]$PlanPath,
        [Parameter(Mandatory)][string]$Wave,
        [Parameter(Mandatory)][int]$WindowMinutes,
        # When the window starts: the schedule's start time.
        [Parameter(Mandatory)][datetime]$WindowStartUtc,
        # The time the start would begin: the caller's clock.
        [Parameter(Mandatory)][datetime]$NowUtc
    )

    $plan = Read-VmfPlanFile -Path $PlanPath -Depth 24
    $entries = @(@($plan.entries) | Where-Object { [string]$_.wave -eq $Wave -and $_.path -eq 'A' })
    if (-not $entries.Count) { throw "Wave '$Wave' has no machines to migrate." }

    $docs = @(Get-VmfStoreNames -RunPath $RunPath -Folder 'state' -Extension '.json' |
        ForEach-Object { Read-VmfStoreJson -RunPath $RunPath -RelPath "state/$_" })

    # MACHINES-AT-ONCE-RANGE-1: the wave's own number, read when the check
    # runs - never a number a schedule kept from when it was made.
    $throttle = Get-VmfWaveThrottle -Entries @(@($plan.entries) | Where-Object { [string]$_.wave -eq $Wave })
    $estimate = Get-VmfWaveDurationEstimate -Entries $entries -StateDocs $docs -Throttle $throttle

    # The time left: from now (or from the window start, when that is later)
    # to the end of the window. At the end exactly, nothing is left.
    $start = $WindowStartUtc.ToUniversalTime()
    $end = $start.AddMinutes($WindowMinutes)
    $now = $NowUtc.ToUniversalTime()
    $from = if ($now -gt $start) { $now } else { $start }
    $left = ($end - $from).TotalMinutes
    $ended = $left -le 0
    $minutesLeft = [int][math]::Max(0, [math]::Floor($left))
    # Said in UTC, by name: the activity shows the time as written, and the
    # wave card shows local time.
    $endText = "$($end.ToString('yyyy-MM-dd HH:mm')) UTC"
    $about = "about $($estimate.EstimateMinutes) minutes for $($estimate.Machines) machines"

    $code = if ($ended) { 'ended' }
            elseif ($estimate.EstimateMinutes -gt $WindowMinutes) { 'longerThanWindow' }
            elseif ($estimate.EstimateMinutes -gt $left) { 'longerThanTimeLeft' }
            else { 'fits' }

    [pscustomobject]@{
        Wave            = $Wave
        Fits            = ($code -eq 'fits')
        Code            = $code
        Ended           = $ended
        WindowMinutes   = $WindowMinutes
        WindowStartUtc  = $start
        WindowEndUtc    = $end
        MinutesLeft     = $minutesLeft
        EstimateMinutes = $estimate.EstimateMinutes
        Machines        = $estimate.Machines
        Throttle        = $estimate.Throttle
        BasedOn         = $estimate.BasedOn
        Reason          = $(switch ($code) {
            'ended' { "the $WindowMinutes minute window ended at $endText" }
            'longerThanWindow' { "$about, longer than the $WindowMinutes minute window - start it in a longer window, raise how many run at once, or split the wave" }
            'longerThanTimeLeft' { "$about, longer than the $minutesLeft minutes left in the $WindowMinutes minute window, which ends at $endText" }
            default { "$about, inside the $minutesLeft minutes left in the $WindowMinutes minute window" }
        })
    }
}
