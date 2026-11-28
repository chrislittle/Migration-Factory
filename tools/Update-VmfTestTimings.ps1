<#
.SYNOPSIS
    CI-SHARD-MEASURE-1: write tests/test-timings.json - the measured seconds
    of each test file, which CI's shares are balanced on - from the Pester
    output of a CI run or of a run on this machine.
.DESCRIPTION
    tools/Invoke-VmfPesterParallel.ps1 writes one line for each test file it
    ran, "vmf-test-seconds <seconds> <file>": always for a share (-Shard), and
    for a full run with -ShowTimings. This tool reads those lines and writes
    the timings file.

    A file this measurement did not run keeps the time the file already
    gives it. A file that is no longer in the test folder is removed. The
    file is never written by a CI run: CI only reads it, so every share of a
    run sees the same numbers.

    Measure on the CI runners when you can (-RunId): those are the machines
    the shares run on. A run on this machine works too, but its groups run at
    the same time and share the processor, so its times are larger and less
    even.

    CI-FASTER-RUNNERS-1: with -RunId it also writes firstShard - the seconds
    of each step that ci.yml runs in share 1 only (the gates, the steps of the
    job "checks" with "if: matrix.shard == 1"), read from share 1 of the run,
    and their sum, and the groups share 1 ran its tests in (read from its
    log). The split gives share 1 seconds x groups less of the tests. A gate
    the run did not have keeps the time the file gives it; a step ci.yml no
    longer runs in share 1 is removed. -LogPath keeps the gates the file has,
    less the steps ci.yml no longer runs in share 1.
.PARAMETER RunId
    A GitHub Actions run of ci.yml. The tool reads the log of each of its
    "Gates and unit tests n of m" jobs with gh (CI-FOUR-SHARES-1 named them so).
.PARAMETER LogPath
    Saved output of tools/Invoke-VmfPesterParallel.ps1 (or saved CI job
    logs), instead of -RunId.
.PARAMETER Source
    What the file says the times were measured on, for -LogPath. Default
    'saved Pester output'. With -RunId it is 'CI run <id>'.
.PARAMETER TestRoot
    The test folder the file names are relative to. Default tests/unit.
.PARAMETER OutPath
    Default tests/test-timings.json.
.PARAMETER WorkflowPath
    The workflow whose share 1 steps are the gates. Default
    .github/workflows/ci.yml.
.EXAMPLE
    ./tools/Update-VmfTestTimings.ps1 -RunId 39158910940
.EXAMPLE
    ./tools/Invoke-VmfPesterParallel.ps1 -ShowTimings *> pester.log
    ./tools/Update-VmfTestTimings.ps1 -LogPath pester.log
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Run')][long]$RunId,
    [Parameter(Mandatory, ParameterSetName = 'Log')][string[]]$LogPath,
    [Parameter(ParameterSetName = 'Log')][string]$Source = 'saved Pester output',
    [Parameter()][string]$TestRoot = (Join-Path $PSScriptRoot '..' 'tests' 'unit'),
    [Parameter()][string]$OutPath = (Join-Path $PSScriptRoot '..' 'tests' 'test-timings.json'),
    [Parameter()][string]$WorkflowPath = (Join-Path $PSScriptRoot '..' '.github' 'workflows' 'ci.yml')
)

$ErrorActionPreference = 'Stop'

function Get-VmfTimingLines {
    <#
    .SYNOPSIS
        The seconds of each test file named in a text, by file. A CI log puts
        a time stamp before each line, so the line may start anywhere. A file
        named twice keeps its larger time.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $found = @{}
    foreach ($m in [regex]::Matches($Text, '(?m)vmf-test-seconds (\d+(?:\.\d+)?) (\S+\.Tests\.ps1)\s*$')) {
        $value = [double]::Parse($m.Groups[1].Value, [System.Globalization.CultureInfo]::InvariantCulture)
        $key = $m.Groups[2].Value
        if (-not $found.ContainsKey($key) -or $found[$key] -lt $value) { $found[$key] = $value }
    }
    $found
}

function Get-VmfFirstShardSteps {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: the names of the steps the workflow runs in share
        1 only - the steps of the job "checks" whose block holds
        "if: matrix.shard == 1" - in their order.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$WorkflowText)
    $inChecks = $false; $step = $null
    foreach ($line in ($WorkflowText -replace "`r`n", "`n" -split "`n")) {
        if ($line -match '^  ([A-Za-z0-9_-]+):\s*$') { $inChecks = ($matches[1] -eq 'checks'); $step = $null; continue }
        if ($line -match '^\S') { $inChecks = $false; $step = $null; continue }
        if (-not $inChecks) { continue }
        if ($line -match '^      - name: (.+?)\s*$') { $step = $matches[1]; continue }
        if ($line -match '^      - ') { $step = $null; continue }
        if ($step -and $line -match '^        if: matrix\.shard == 1( && [^\r\n]+)?\s*$') { $step; $step = $null }
    }
}

function Get-VmfRunFirstShardSeconds {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: the seconds of each named step in share 1 of a
        run ("Gates and unit tests 1 of n"), from the step's start and end. A
        step that failed still took its time; a step the job does not have,
        or that did not run, is not measured.
    #>
    param([Parameter(Mandatory)][object[]]$Jobs, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Steps)
    $first = @($Jobs | Where-Object { "$($_.name)" -match '^Gates and unit tests 1 of \d+' })
    if ($first.Count -ne 1) { throw "The run has $($first.Count) jobs named 'Gates and unit tests 1 of n', not one." }
    $found = @{}
    foreach ($s in @($first[0].steps)) {
        if ($Steps -notcontains "$($s.name)") { continue }
        if ("$($s.conclusion)" -notin 'success', 'failure' -or -not $s.startedAt -or -not $s.completedAt) { continue }
        $started = [datetimeoffset]::Parse("$($s.startedAt)", [cultureinfo]::InvariantCulture)
        $ended = [datetimeoffset]::Parse("$($s.completedAt)", [cultureinfo]::InvariantCulture)
        $found["$($s.name)"] = [Math]::Max(0.0, ($ended - $started).TotalSeconds)
    }
    $found
}

function Merge-VmfFirstShardSeconds {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: the new firstShard - each gate of the workflow,
        in its order, with its measured time, or the time it had when this
        run did not measure it - and their sum, and the groups share 1 ran
        its tests in (-Groups when this run measured it, else -OldGroups,
        else 1). Nothing when no gate has a time.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Old,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Measured,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Steps,
        [int]$Groups = 0,
        [int]$OldGroups = 0
    )
    # Not $steps: names ignore case, and that is the [string[]] parameter.
    $byStep = [ordered]@{}
    foreach ($name in $Steps) {
        if ($Measured.ContainsKey($name)) { $byStep[$name] = [Math]::Round([double]$Measured[$name], 1) }
        elseif ($Old.ContainsKey($name)) { $byStep[$name] = [double]$Old[$name] }
    }
    if ($byStep.Count -eq 0) { return $null }
    $sum = 0.0; foreach ($v in $byStep.Values) { $sum += [double]$v }
    $groupCount = if ($Groups -ge 1) { $Groups } elseif ($OldGroups -ge 1) { $OldGroups } else { 1 }
    [ordered]@{
        about   = 'CI-FASTER-RUNNERS-1: the seconds of the steps ci.yml runs in share 1 only (the gates), and the groups share 1 ran its tests in. The split gives share 1 seconds x groups less of the tests.'
        seconds = [Math]::Round($sum, 1)
        groups  = $groupCount
        steps   = $byStep
    }
}

function Get-VmfLogGroups {
    <#
    .SYNOPSIS
        CI-FASTER-RUNNERS-1: the number of groups a share ran its test files
        in, from its log ("... test files in N groups at once"). Nothing when
        the log has no such line.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $m = [regex]::Match($Text, 'test files in (\d+) groups at once')
    if ($m.Success) { [int]$m.Groups[1].Value }
}

function Get-VmfRunJobs {
    <#
    .SYNOPSIS
        The jobs of one CI run, with their steps, read with gh.
    #>
    param([Parameter(Mandatory)][long]$Id)
    $jobs = & gh run view $Id --json jobs | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "gh could not read run $Id (exit $LASTEXITCODE)." }
    @($jobs.jobs)
}

function Get-VmfRunPesterLogs {
    <#
    .SYNOPSIS
        The log text of each "Gates and unit tests n of m" job of one CI run,
        read with gh, with the job's name.
    #>
    param([Parameter(Mandatory)][long]$Id, [Parameter(Mandatory)][object[]]$Jobs)
    $pester = @($Jobs | Where-Object { $_.name -match '^Gates and unit tests \d+ of \d+' })
    if (-not $pester.Count) { throw "Run $Id has no 'Gates and unit tests n of m' job." }
    foreach ($job in $pester) {
        if ($job.status -ne 'completed' -or ($job.conclusion -ne 'success' -and $job.conclusion -ne 'failure')) {
            throw "The job '$($job.name)' of run $Id is '$($job.status) $($job.conclusion)': read a run whose Pester jobs ended."
        }
        # The job's own log, which GitHub gives as soon as the job ends - "gh
        # run view --log" gives nothing until the whole run ends.
        $text = (& gh api --allow-escape-sequences "repos/{owner}/{repo}/actions/jobs/$($job.databaseId)/logs") -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "gh could not read the log of '$($job.name)' (exit $LASTEXITCODE)." }
        [pscustomobject]@{ Name = "$($job.name)"; Text = $text }
    }
}

function Merge-VmfTestTimings {
    <#
    .SYNOPSIS
        The new timings: measured files get their new time, other files keep
        the time they had, and a file not in the test folder now is removed.
        Ordered by name, ordinal, so the file changes only where a time does.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable]$Old,
        [Parameter(Mandatory)][hashtable]$Measured,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Present
    )
    $merged = @{}
    foreach ($key in $Present) {
        if ($Measured.ContainsKey($key)) { $merged[$key] = [Math]::Round([double]$Measured[$key], 1) }
        elseif ($Old.ContainsKey($key)) { $merged[$key] = [double]$Old[$key] }
    }
    $names = [string[]]@($merged.Keys)
    [Array]::Sort($names, [System.StringComparer]::Ordinal)
    $ordered = [ordered]@{}
    foreach ($name in $names) { $ordered[$name] = $merged[$name] }
    $ordered
}

$runJobs = if ($PSCmdlet.ParameterSetName -eq 'Run') { @(Get-VmfRunJobs -Id $RunId) } else { @() }
$runLogs = if ($PSCmdlet.ParameterSetName -eq 'Run') { @(Get-VmfRunPesterLogs -Id $RunId -Jobs $runJobs) } else { @() }
$texts = if ($PSCmdlet.ParameterSetName -eq 'Run') { @($runLogs | ForEach-Object { $_.Text }) }
         else { @($LogPath | ForEach-Object { [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $_).Path) }) }
$measured = @{}
foreach ($text in $texts) {
    $lines = Get-VmfTimingLines -Text $text
    foreach ($key in $lines.Keys) { if (-not $measured.ContainsKey($key) -or $measured[$key] -lt $lines[$key]) { $measured[$key] = $lines[$key] } }
}
if (-not $measured.Count) {
    throw 'The output names no test file time (no "vmf-test-seconds" line). Give a share run, or a run with -ShowTimings.'
}

$root = (Resolve-Path -LiteralPath $TestRoot).Path
$present = @(Get-ChildItem -LiteralPath $root -Filter '*.Tests.ps1' -Recurse -File |
    ForEach-Object { [System.IO.Path]::GetRelativePath($root, $_.FullName).Replace('\', '/') })
$old = @{}
$oldGates = @{}
$oldGroups = 0
if (Test-Path -LiteralPath $OutPath -PathType Leaf) {
    $data = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $OutPath).Path) | ConvertFrom-Json
    foreach ($prop in @($data.seconds.PSObject.Properties)) { $old[[string]$prop.Name] = [double]$prop.Value }
    if ($data.PSObject.Properties.Name -contains 'firstShard' -and $data.firstShard.steps -is [pscustomobject]) {
        foreach ($prop in @($data.firstShard.steps.PSObject.Properties)) { $oldGates[[string]$prop.Name] = [double]$prop.Value }
        if ($data.firstShard.PSObject.Properties.Name -contains 'groups') { $oldGroups = [int]$data.firstShard.groups }
    }
}
$seconds = Merge-VmfTestTimings -Old $old -Measured $measured -Present $present
# CI-FASTER-RUNNERS-1: the gates of share 1, as the workflow names them now.
$gateSteps = @(Get-VmfFirstShardSteps -WorkflowText ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $WorkflowPath).Path)))
$gateMeasured = if ($runJobs.Count) { Get-VmfRunFirstShardSeconds -Jobs $runJobs -Steps $gateSteps } else { @{} }
foreach ($gate in $gateSteps) {
    if ($runJobs.Count -and -not $gateMeasured.ContainsKey($gate)) { Write-Warning "Share 1 of run $RunId has no measured step '$gate'; it keeps the time the file gives it." }
}
# The groups share 1 ran its tests in, from its own log: the head start is
# the gates' seconds times that many groups, the same on every share.
$shareOneLog = @($runLogs | Where-Object { $_.Name -match '^Gates and unit tests 1 of \d+' })[0]
$groupsMeasured = if ($shareOneLog) { Get-VmfLogGroups -Text $shareOneLog.Text } else { $null }
if ($runLogs.Count -and -not $groupsMeasured) { Write-Warning "The log of share 1 of run $RunId names no group count; firstShard keeps the count the file gives it." }
$firstShard = Merge-VmfFirstShardSeconds -Old $oldGates -Measured $gateMeasured -Steps $gateSteps -Groups ([int]$groupsMeasured) -OldGroups $oldGroups
$source = if ($PSCmdlet.ParameterSetName -eq 'Run') { "CI run $RunId" } else { $Source }
$out = [ordered]@{
    about    = 'CI-SHARD-MEASURE-1: the seconds of each test file, which CI splits the tests by. Written by tools/Update-VmfTestTimings.ps1; CI only reads it.'
    measured = [DateTime]::UtcNow.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    source   = $source
    seconds  = $seconds
}
if ($firstShard) { $out.firstShard = $firstShard }
$json = ($out | ConvertTo-Json -Depth 4) -replace "`r`n", "`n"
$fullOut = [System.IO.Path]::GetFullPath($OutPath)
[System.IO.File]::WriteAllText($fullOut, $json + "`n", [System.Text.UTF8Encoding]::new($false))
$measuredHere = @($present | Where-Object { $measured.ContainsKey($_) }).Count
Write-Host ('{0}: {1} test files measured ({2}), {3} kept from before, {4} with no time.' -f $fullOut, $measuredHere, $source, (@($seconds.Keys).Count - $measuredHere), ($present.Count - @($seconds.Keys).Count))
if ($firstShard) { Write-Host ('Share 1 runs {0} gate steps first, about {1} s, and its tests in {2} groups: the split gives it that much less of the tests.' -f $firstShard.steps.Count, $firstShard.seconds, $firstShard.groups) }