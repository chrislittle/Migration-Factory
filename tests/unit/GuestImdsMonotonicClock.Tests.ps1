#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# GUEST-IMDS-LINUX-WALL-CLOCK-1, 2026-12-14. imds-check.sh asks the Instance
# Metadata Service in tries for up to 70 seconds, and counted the 70 seconds
# on the wall clock (date +%s). The check runs after the move, when time sync
# can still set the clock. A clock set forward ended the tries early, the
# script said imdsReached=no, and the validation rolled the machine back. A
# clock set back added tries past 70 seconds.
#
# These tests RUN the whole script, with:
#   - a curl stand-in that fails at once (no request leaves the machine), so
#     every try gets no answer and the loop runs to its limit;
#   - a date stand-in that steps the clock after its first call: 60 seconds
#     forward, or 12 seconds back;
#   - the limit of 70 seconds made 4 seconds, by the same sed the other
#     tests of this script use (`-ge 70 ]`). The tries stay 2 seconds apart.
# With 4 seconds and 2 seconds between tries the script makes 3 tries. The
# tests assert on the count of tries, not on milliseconds
# (writing-tests/timing-and-threads.md): forward, at least 2 (the wall clock
# gives 1); back, at most 4 (the wall clock gives about 9).
BeforeDiscovery {
    # TEST-BASH-WSL-1: the -Skip is read at discovery.
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:imdsBash = Get-VmfTestBash
}

BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    . (Join-Path $PSScriptRoot '_TestBash.ps1')

    # Runs a copy of imds-check.sh with the stand-ins, and returns the tries
    # it says it made (from "no answer after N tries") and its whole output.
    function Invoke-ImdsClockStep {
        param([Parameter(Mandatory)][int]$Step, [Parameter(Mandatory)][string]$Name)
        $dir = Join-Path $TestDrive $Name
        $bin = Join-Path $dir 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        $lf = { param($path, $text) [System.IO.File]::WriteAllText($path, ($text -replace "`r`n", "`n")) }
        # curl: no answer, at once. Exit 7 is curl's "failed to connect".
        & $lf (Join-Path $bin 'curl') @'
#!/bin/bash
exit 7
'@
        # date: the real time on its first call; the real time plus the step
        # on every later call. Any other form goes to the real date.
        & $lf (Join-Path $bin 'date') @'
#!/bin/bash
real=/usr/bin/date; [ -x "$real" ] || real=/bin/date
if [ "$1" != "+%s" ]; then exec "$real" "$@"; fi
n=0; [ -f "$VMF_DATE_STATE" ] && n=$(cat "$VMF_DATE_STATE")
echo $((n + 1)) > "$VMF_DATE_STATE"
if [ "$n" -eq 0 ]; then "$real" +%s; else echo $(( $("$real" +%s) + VMF_DATE_STEP )); fi
'@
        & $lf (Join-Path $dir 'run.sh') @'
#!/bin/bash
chmod +x "$VMF_BIN/curl" "$VMF_BIN/date"
sed -e 's#-ge 70 \]#-ge 4 ]#' "$VMF_SCRIPT" > "$VMF_DIR/copy.sh"
grep -q -- '-ge 4 ]' "$VMF_DIR/copy.sh" || { echo "NOT APPLIED: the limit of 70 seconds"; exit 3; }
# A loop that never ends (a start and a check on two clocks) fails the
# test here, not by hanging the run: the fixed script ends in about 5 s.
PATH="$VMF_BIN:$PATH" timeout 40 bash "$VMF_DIR/copy.sh" || echo "copy.sh exit $?"
'@
        $vars = @{
            VMF_BIN        = ConvertTo-VmfTestBashPath $bin
            VMF_DIR        = ConvertTo-VmfTestBashPath $dir
            VMF_SCRIPT     = ConvertTo-VmfTestBashPath (Join-Path $script:repoRoot 'src' 'guest' 'linux' 'imds-check.sh')
            VMF_DATE_STATE = ConvertTo-VmfTestBashPath (Join-Path $dir 'date-calls')
            VMF_DATE_STEP  = "$Step"
        }
        $out = (Invoke-VmfTestBash -ArgumentList @((ConvertTo-VmfTestBashPath (Join-Path $dir 'run.sh'))) -Environment $vars 2>&1) -join "`n"
        $tries = if ($out -match 'no answer after (\d+) tries') { [int]$matches[1] } else { -1 }
        [pscustomobject]@{ Tries = $tries; Output = $out }
    }
}

Describe 'imds-check.sh counts its tries on a clock that only moves forward (GUEST-IMDS-LINUX-WALL-CLOCK-1)' {
    # TIMING-TESTS-SWEEP-1: the count of tries is a time bound. The script
    # tries for 4 s on the real clock, 2 s apart, so one try of bash that
    # takes more than 2 s on a busy runner gives one try. Both tests run in
    # the group alone (TimeBound).
    It 'a clock set 60 seconds forward after the first try does not end the tries' -Tag 'TimeBound' -Skip:(-not $script:imdsBash) {
        $r = Invoke-ImdsClockStep -Step 60 -Name 'forward'
        $r.Output | Should -Match '"imdsReached":"no"' -Because $r.Output
        $r.Tries | Should -BeGreaterOrEqual 2 -Because "the tries run their whole limit; output: $($r.Output)"
    }

    It 'a clock set 12 seconds back after the first try does not add tries' -Tag 'TimeBound' -Skip:(-not $script:imdsBash) {
        $r = Invoke-ImdsClockStep -Step -12 -Name 'back'
        $r.Output | Should -Match '"imdsReached":"no"' -Because $r.Output
        $r.Tries | Should -BeGreaterOrEqual 2 -Because $r.Output
        $r.Tries | Should -BeLessOrEqual 4 -Because "4 seconds with tries 2 seconds apart is 3 tries; output: $($r.Output)"
    }
}
