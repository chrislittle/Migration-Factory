#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

# DOC-1: the architecture document lives in the repository, and says nothing
# about code that is not there.
#
# Found 2026-09-26: the published document was far from the code. Its last full
# revision was a month old, it named six functions that never existed or were
# renamed, and a second copy (docs/architecture-artifact.html) sat in the
# repository a month staler still. The document now lives here, is published
# from this file, and the same rule the decision-flow map lives under (DOC-2)
# applies: a named function must exist.

BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    $script:docPath = Join-Path $script:repoRoot 'docs' 'architecture' 'architecture.html'
    $script:doc = Get-Content $script:docPath -Raw
    $script:functions = @(Get-ChildItem (Join-Path $script:repoRoot 'src') -Recurse -Include '*.ps1', '*.psm1' |
        ForEach-Object { [regex]::Matches((Get-Content $_.FullName -Raw), '(?m)^\s*function\s+([A-Za-z]+-Vmf[A-Za-z0-9]+)') } |
        ForEach-Object { $_.Groups[1].Value }) | Sort-Object -Unique
    $script:namePattern = '\b([A-Z][a-z]+-Vmf[A-Za-z0-9]+)\b'
}

Describe 'DOC-1: one architecture document, in the repository' {

    It 'is here' {
        Test-Path $script:docPath | Should -BeTrue
    }

    It 'and the stale second copy is gone' {
        Test-Path (Join-Path $script:repoRoot 'docs' 'architecture-artifact.html') | Should -BeFalse
    }

    # PUBLIC-SYNC-1: CLAUDE.md is an agent file and does not ship to the public repository.
    It 'CLAUDE.md names this file as the one to change' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot '..' '..' 'CLAUDE.md'))) {
        (Get-Content (Join-Path $script:repoRoot 'CLAUDE.md') -Raw) | Should -Match 'docs/architecture/architecture\.html'
    }
}

Describe 'DOC-1: every function the document names exists' {

    It 'found the functions in src/ to check against' {
        @($script:functions).Count | Should -BeGreaterThan 200
    }

    It 'found names in the document, so this cannot pass by reading nothing' {
        @([regex]::Matches($script:doc, $script:namePattern)).Count | Should -BeGreaterThan 20
    }

    It 'no name is of a function that is not there' {
        $named = @([regex]::Matches($script:doc, $script:namePattern) | ForEach-Object { $_.Groups[1].Value }) | Sort-Object -Unique
        $missing = @($named | Where-Object {
                $_ -notin $script:functions -and -not (Test-Path (Join-Path $script:repoRoot 'tools' "$_.ps1"))
            })
        $missing -join ', ' | Should -BeNullOrEmpty -Because 'a document describing code that does not exist is worse than none - it manufactures confidence'
    }
}

# ARCH-REWRITE-1 (2026-11-26): the document had become 408 KB citing 406 work
# items, and said built work was "not yet implemented" long after it shipped.
# Two rules keep it straight: every work item it cites is a real item, and a
# sentence that says something is not built names an item that is still OPEN -
# so when that item closes, this fails until the sentence is updated.
# PUBLIC-SYNC-1: docs/backlog does not ship to the public repository, so there
# these checks are skipped.
Describe 'ARCH-REWRITE-1: the work items the document names are real, and unbuilt work names an open item' {

    BeforeAll {
        $script:backlogDir = Join-Path $script:repoRoot 'docs' 'backlog'
        $script:hasBacklog = Test-Path $script:backlogDir
        $script:idPattern = '\b[A-Z][A-Z0-9]*(?:-[A-Z0-9]+)*-[0-9]+\b'
        $script:itemState = @{}
        if ($script:hasBacklog) {
            foreach ($f in Get-ChildItem $script:backlogDir -Filter '*.md') {
                $text = [System.IO.File]::ReadAllText($f.FullName)
                $m = [regex]::Match($text, '(?m)^# ([A-Z][A-Z0-9]*(?:-[A-Z0-9]+)*-[0-9]+):')
                if ($m.Success) { $script:itemState[$m.Groups[1].Value] = [bool]($text -match '(?m)^\*\*OPEN') }
            }
            $ledger = Join-Path $script:repoRoot 'docs' 'backlog.md'
            $script:ledgerIds = if (Test-Path $ledger) { @([regex]::Matches([System.IO.File]::ReadAllText($ledger), $script:idPattern) | ForEach-Object Value) } else { @() }
        }
        $body = $script:doc.Substring([Math]::Max(0, $script:doc.IndexOf('<header')))
        # Each paragraph, list item and table cell, as text.
        $script:units = @([regex]::Matches($body, '(?s)<(p|li|td)\b[^>]*>.*?</\1>') | ForEach-Object {
                ($_.Value -replace '<[^>]+>', ' ' -replace '&[a-z]+;', ' ' -replace '\s+', ' ').Trim() })
        # Standard names with the same shape as an item ID are not items.
        $notItems = @('SHA-256', 'SHA-1', 'TLS-1', 'UTF-8', 'ISO-8601', 'X-509', 'ASD-STE100')
        $script:cited = @([regex]::Matches(($script:units -join ' '), $script:idPattern) | ForEach-Object Value | Where-Object { $_ -notin $notItems }) | Sort-Object -Unique
        # Words that mean the work is not built - not the product's own
        # "a power state is owed".
        $script:unbuilt = '(?i)\b(not (yet )?(built|implemented)|not built yet|in a later (release|version)|after 1\.0|is planned|planned for|not yet (proven|run|measured))\b'
    }

    It 'read the backlog and the document, so this cannot pass by reading nothing' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot '..' '..' 'docs' 'backlog'))) {
        $script:itemState.Count | Should -BeGreaterThan 500
        $script:units.Count | Should -BeGreaterThan 100
        $script:cited.Count | Should -BeGreaterThan 5
    }

    It 'every work item the document cites exists' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot '..' '..' 'docs' 'backlog'))) {
        $missing = @($script:cited | Where-Object { -not $script:itemState.ContainsKey($_) -and $_ -notin $script:ledgerIds })
        $missing -join ', ' | Should -BeNullOrEmpty -Because 'a work item the document names must be one a reader can open'
    }

    It 'a sentence that says something is not built names a work item that is still open' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot '..' '..' 'docs' 'backlog'))) {
        $bad = @($script:units | Where-Object { $_ -match $script:unbuilt } | Where-Object {
                $open = @([regex]::Matches($_, $script:idPattern) | ForEach-Object Value | Where-Object { $script:itemState[$_] })
                $open.Count -eq 0
            })
        $bad -join ' | ' | Should -BeNullOrEmpty -Because 'unbuilt work lives in an open item; the document points to it, and is updated when it closes'
    }
}
