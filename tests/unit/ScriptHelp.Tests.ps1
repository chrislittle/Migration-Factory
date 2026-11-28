# SCRIPT-HELP-BLANK-LINE-1: a script's comment-based help is read by Get-Help
# only when no "#Requires" line sits directly above it. Two scripts had the
# line right above their help, so Get-Help showed nothing (an agent running
# the CI build found it on 2026-11-27). A blank line between them is enough.

BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
    $script:requires = '#' + 'Requires'
    $script:scripts = @(foreach ($dir in 'tools', 'infra', 'lab', 'docker', 'src') {
        $path = Join-Path $script:root $dir
        if (Test-Path $path) { Get-ChildItem -Path $path -Recurse -File -Filter '*.ps1' }
    })
}

Describe 'SCRIPT-HELP-BLANK-LINE-1: no script hides its help under a #Requires line' {
    It 'reads scripts, so this cannot pass by reading nothing' {
        $script:scripts.Count | Should -BeGreaterThan 50
    }

    It 'has no script whose help block starts on the line right after a #Requires line' {
        $bad = foreach ($f in $script:scripts) {
            $lines = [System.IO.File]::ReadAllLines($f.FullName)
            for ($i = 0; $i -lt $lines.Count - 1; $i++) {
                if ($lines[$i].TrimStart().StartsWith($script:requires) -and $lines[$i + 1].TrimStart().StartsWith('<#')) {
                    $f.FullName.Substring($script:root.Length + 1)
                    break
                }
            }
        }
        @($bad) | Should -BeNullOrEmpty -Because 'Get-Help does not read a help block that sits directly under a #Requires line; put a blank line between them'
    }

    It 'shows the help of every script that has a help block (Get-Help reads a synopsis)' {
        $unread = foreach ($f in $script:scripts) {
            $head = [System.IO.File]::ReadAllText($f.FullName)
            if ($head -notmatch '(?m)^\s*\.SYNOPSIS') { continue }
            $s = (Get-Help $f.FullName).Synopsis
            if (-not $s -or $s -match '^\s*\S+\.ps1\s*\[') { $f.FullName.Substring($script:root.Length + 1) }
        }
        @($unread) | Should -BeNullOrEmpty -Because 'a script that has a help block must show it through Get-Help'
    }
}
