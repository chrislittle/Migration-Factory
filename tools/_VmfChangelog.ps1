# RELEASE-NOTES-AUTO-1: read one version's section of the changelog, the notes
# a release publishes. Dot-sourced by tools/Publish-VmfRelease.ps1 and by the
# step of each Release workflow that checks the notes before anything is
# tagged. The public repository has it at its root as CHANGELOG.md; the private
# repository keeps it with the other files the export copies over their twins.

function Get-VmfChangelogSection {
    <#
    .SYNOPSIS
        The notes of one version: the text under "## <version>" up to the next
        "## " heading, without the heading.
    .DESCRIPTION
        Unknown is its own answer, never "no notes": a file that is not there,
        a version with no section, a version with two, or a section with no
        text each throw, and the release publishes nothing.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Version
    )
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "The version '$Version' is not three numbers." }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "There is no changelog at $Path, so the release has no notes. Write the notes of $Version in it and merge them first."
    }
    $lines = @([System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath($Path)) -replace "`r`n", "`n" -split "`n")
    $heading = '^## ' + [regex]::Escape($Version) + '(\s|$)'
    $at = @(for ($k = 0; $k -lt $lines.Count; $k++) { if ($lines[$k] -match $heading) { $k } })
    if ($at.Count -eq 0) {
        throw "$Path has no section '## $Version', so the release has no notes. Write the notes of $Version and merge them first."
    }
    if ($at.Count -gt 1) { throw "$Path has $($at.Count) sections '## $Version'. A version has one." }
    $body = [System.Collections.Generic.List[string]]::new()
    for ($k = $at[0] + 1; $k -lt $lines.Count -and $lines[$k] -notmatch '^## '; $k++) { $body.Add($lines[$k]) }
    $text = ($body -join "`n").Trim()
    if (-not $text) { throw "The section '## $Version' of $Path has no text, so the release has no notes." }
    $text
}
