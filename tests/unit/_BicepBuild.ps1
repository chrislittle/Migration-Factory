# BICEP-NOTICE-TEST-1 (2026-12-16): the ONE way a test compiles a Bicep
# template with `az bicep build`. Dot-source it, then:
#
#   $b = Invoke-VmfBicepBuild -File <template.bicep> [-Az <az program>] [-LimitSeconds <n>]
#
# It gives one object:
#   Code          az's exit code; $null when az is not found or was killed
#   Template      the compiled template, parsed from stdout ONLY; $null when
#                 stdout is not a template
#   TemplateText  the stdout text that parsed into Template; $null when
#                 Template is $null. Use it for text matches of the template.
#   Message       for a -Because: the exit code, a kill at the limit, stderr,
#                 and the start of stdout when it did not parse. It never holds
#                 the template, so a check that reads it as the template fails
#                 on every day, not only on the day a notice is on stderr.
#
# Why: on the day a new Bicep release is out, Azure CLI writes "WARNING: A new
# Bicep release is available" to stderr. Tests that ran `az bicep build ...
# --stdout 2>&1` joined it to the template, and the JSON read failed (seven
# tests on 2026-11-07, and again on 2026-12-16). The runner images turn the
# version check off, so CI never saw it. Each test file had its own copy of
# the build, and each copy let the caller pick stdout or the joined text; a
# caller that picked the joined text passed on every day with no notice.
#
# The build runs through Invoke-VmfBoundedProcess (CHILD-PROCESS-LIMIT-1), so
# a build that does not end is killed at the limit with its process tree.

. (Join-Path $PSScriptRoot '_BoundedProcess.ps1')

function Invoke-VmfBicepBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$File,
        [string]$Az,
        [ValidateRange(1, 3600)][int]$LimitSeconds = 300
    )
    $program = if ($Az) { $Az } else { (Get-Command az -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    if (-not $program) {
        return [pscustomobject]@{ Code = $null; Template = $null; TemplateText = $null; Message = 'az is not on PATH.' }
    }
    $r = Invoke-VmfBoundedProcess -FilePath $program -ArgumentList @('bicep', 'build', '--file', $File, '--stdout') -TimeoutSeconds $LimitSeconds
    $lines = [System.Collections.Generic.List[string]]::new()
    if ($r.TimedOut) { $lines.Add("az bicep build did not end in $LimitSeconds seconds and was killed.") }
    else { $lines.Add("az bicep build ended with exit code $($r.ExitCode).") }
    if ($r.Error) { $lines.Add("stderr: $($r.Error.Trim())") }

    $template = $null
    $templateText = $null
    if ($r.Output) {
        try {
            $template = $r.Output | ConvertFrom-Json -Depth 100 -ErrorAction Stop
            $templateText = $r.Output
        }
        catch {
            $head = $r.Output.Substring(0, [math]::Min(500, $r.Output.Length))
            $lines.Add("stdout is not a template ($($_.Exception.Message)): $head")
        }
    }
    else { $lines.Add('stdout is empty.') }

    [pscustomobject]@{
        Code         = if ($r.TimedOut) { $null } else { $r.ExitCode }
        Template     = $template
        TemplateText = $templateText
        Message      = $lines -join "`n"
    }
}
