# TEST-NODE-CALL-LIMIT-1 (2026-12-16): how a Pester test runs node and reads its
# lines and exit code. A test that needs the process itself (JsTestHang)
# calls Invoke-VmfBoundedProcess with node.
# Dot-source it, then:
#
#   $r = Invoke-VmfNode -What <what the call is for> -ArgumentList <string[]>
#            [-Node <path to node>] [-TimeoutSeconds <n>]
#
# It gives one object:
#   ExitCode     node's exit code
#   Lines        stdout lines, then stderr lines, for a caller that read
#                `& node ... 2>&1`. That mixed the two in the order node
#                wrote them; no caller here reads the order of its lines.
#   OutputLines  stdout lines only: the lines `& node ...` gave before
#   Output       stdout as one string; Error the same for stderr
#   Seconds      from the start to the exit
#
# It throws, with -What and the arguments in the message, when node did not
# end in TimeoutSeconds (node and every process it started are then killed),
# and when node ended but a process it started held its output open.
#
# Why: six test files ran page code with `& $script:node ...` and no limit.
# A node call that hung held its test group until the runner stopped the
# group at 45 minutes, and the failure named the group's files, not the call.
# Here the call ends at its limit and the failure names it.
#
# The limit, 60 s: the whole of each file that runs node took 0.4 s to 3.2 s
# (tests/test-timings.json, measured in CI 2026-11-27), and one node start
# on a cold CI machine took over 3 s (CHILD-PROCESS-LIMIT-1). 60 s is far above both.
#
# It uses tests/unit/_BoundedProcess.ps1 for the start, the wait and the kill,
# and keeps no copy of it. It reads nothing the public copy leaves out.

. (Join-Path $PSScriptRoot '_BoundedProcess.ps1')

function Invoke-VmfNode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$What,
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [string]$Node,
        [ValidateRange(0.001, 3600)][double]$TimeoutSeconds = 60
    )
    if (-not $Node) { $Node = (Get-Command node -ErrorAction SilentlyContinue)?.Source }
    if (-not $Node) { throw "node is not found, so this call cannot run: $What" }

    $call = "$What (node $($ArgumentList -join ' '))"
    # The folder of the test, as `& node` had: PowerShell starts a program in
    # its current file system location, not in the process's own folder.
    $here = (Get-Location -PSProvider FileSystem).ProviderPath
    $r = Invoke-VmfBoundedProcess -FilePath $Node -ArgumentList $ArgumentList -TimeoutSeconds $TimeoutSeconds -WorkingDirectory $here
    if ($r.TimedOut) {
        throw "node did not end in $TimeoutSeconds s and was stopped: $call`n$($r.Text)"
    }
    if ($null -eq $r.Output -or $null -eq $r.Error) {
        throw "node ended, but a process it started held its output open: $call`n$($r.Text)"
    }

    # The lines PowerShell gave for a native command: one for each line, with
    # no empty last line for the last line break.
    $split = {
        param([string]$Text)
        if ($Text.Length -eq 0) { return }
        $parts = [regex]::Split($Text, '\r?\n')
        $last = $parts.Count - 1
        if ($parts[$last] -eq '') { $last-- }
        for ($i = 0; $i -le $last; $i++) { $parts[$i] }
    }
    $out = @(& $split $r.Output)
    $err = @(& $split $r.Error)
    [pscustomobject]@{
        ExitCode    = $r.ExitCode
        Lines       = $out + $err
        OutputLines = $out
        Output      = $r.Output
        Error       = $r.Error
        Seconds     = $r.Seconds
    }
}
