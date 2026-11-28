#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# ENGINE-WORD-REFUSALS-1: the service's sentences say "the product", as the
# manual does (DOC-4: outside the technical chapter, the manual never says
# "the engine").
#
# Six 400 refusals of the web service said "the engine", for example "The
# engine works on this migration now. Delete it when that job ends.", so the
# manual could not quote the sentence the page shows (DISCARD-BUSY-JOBS-1 wrote
# "the page gives the reason" in its place). The activity lines the service
# writes ("The engine started it again") had the same word.
#
# "engine" stays where it names a part: the engine job (the Container Apps job
# in Azure), an engine container, the engine image and environment, and the
# step names in the activity log ('engine', 'engine:<operation>').
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    Import-Module (Join-Path $script:repoRoot 'src' 'facade' 'FacadeCore' 'FacadeCore.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')

    # Each string the service's code holds, with the parts that name a part of
    # the product taken out.
    # The service is FacadeCore.psm1 and the scripts of its functions and timers
    # (src/facade/app): a timer's activity line reaches the page too.
    function Script:ServiceStrings {
        $files = @(Get-Item (Join-Path $script:repoRoot 'src' 'facade' 'FacadeCore' 'FacadeCore.psm1')) +
            @(Get-ChildItem (Join-Path $script:repoRoot 'src' 'facade' 'app') -Recurse -Include '*.ps1', '*.psm1')
        foreach ($file in $files) {
            $code = Get-VmfCodeOnly -Path $file.FullName
            $tokens = $null; $errs = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errs)
            $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) |
                ForEach-Object { [pscustomobject]@{ Line = "$($file.Name):$($_.Extent.StartLineNumber)"; Text = [string]$_.Value } }
        }
    }
    $script:partNames = '(?i)\bengine (job|jobs|container|containers|image|environment|executions|version|grant|grants|identity|workers)\b|\bhosted engine\b|^engine(:[$\w*]+)?$|VMF_ENGINE'

    # ENGINE-WORD-PAGES-1: each string literal of the engine module.
    function Script:ModuleStrings {
        Get-ChildItem (Join-Path $script:repoRoot 'src' 'VmMigrationFactory') -Recurse -Include '*.ps1', '*.psm1' | ForEach-Object {
            $file = $_
            $code = Get-VmfCodeOnly -Path $file.FullName
            $tokens = $null; $errs = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($code, [ref]$tokens, [ref]$errs)
            $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) |
                ForEach-Object { [pscustomobject]@{ Where = "$($file.Name):$($_.Extent.StartLineNumber)"; Text = [string]$_.Value } }
        }
    }
    # ENGINE-WORD-PAGES-1: each sentence the dashboard's scripts hold - a quoted
    # string with a space in it, from the code with its comments removed.
    function Script:PageSentences {
        Get-ChildItem (Join-Path $script:repoRoot 'src' 'dashboard') -Filter '*.js' | ForEach-Object {
            $file = $_
            $code = Get-VmfCodeOnly -Path $file.FullName
            foreach ($m in [regex]::Matches($code, "'((?:[^'\\\n]|\\.)*)'")) {
                $s = $m.Groups[1].Value
                if ($s -match '\s') { [pscustomobject]@{ Where = $file.Name; Text = $s } }
            }
        }
    }
}

Describe 'ENGINE-WORD-REFUSALS-1: the service says "the product"' {
    It 'no string of the service says "engine" except as the name of a part' {
        $bad = @(Script:ServiceStrings | Where-Object { ($_.Text -replace $script:partNames, '') -match '(?i)\bengine\b' } |
            ForEach-Object { "line $($_.Line): $($_.Text)" })
        $bad | Should -BeNullOrEmpty -Because 'the manual says "the product" (DOC-4), so the page must say it too'
    }

    It 'the check finds a sentence that says the engine (it is not empty)' {
        # The rule above, on a sentence it must refuse and on the parts it keeps.
        ('The engine works on this machine now.' -replace $script:partNames, '') | Should -Match '(?i)\bengine\b'
        ('Engine start failed: HTTP 409' -replace $script:partNames, '') | Should -Match '(?i)\bengine\b'
        ('Could not read the engine job: HTTP 500' -replace $script:partNames, '') | Should -Not -Match '(?i)\bengine\b'
        ('engine:discard' -replace $script:partNames, '') | Should -Not -Match '(?i)\bengine\b'
        @(Script:ServiceStrings).Count | Should -BeGreaterThan 100
    }

    It 'Delete this migration is refused with the product''s words while a job works on the migration' {
        $code = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'src' 'facade' 'FacadeCore' 'FacadeCore.psm1')
        $code | Should -Match ([regex]::Escape("'400: The product works on this migration now. Delete it when that job ends.'"))
    }
}

Describe 'ENGINE-WORD-PAGES-1: the pages and the engine module say "the product"' {
    It 'no sentence of the dashboard says "engine" except as the name of a part' {
        $bad = @(Script:PageSentences | Where-Object { ($_.Text -replace $script:partNames, '') -match '(?i)\bengine\b' } | ForEach-Object { "$($_.Where): $($_.Text)" })
        $bad | Should -BeNullOrEmpty -Because 'the manual says "the product" (DOC-4), so the page must say it too'
    }

    It 'no string of the engine module says "engine" except as the name of a part' {
        $bad = @(Script:ModuleStrings | Where-Object { ($_.Text -replace $script:partNames, '') -match '(?i)\bengine\b' } | ForEach-Object { "$($_.Where): $($_.Text.Substring(0, [math]::Min(120, $_.Text.Length)))" })
        $bad | Should -BeNullOrEmpty -Because 'its activity lines and refusals reach the page'
    }

    It 'the readers are not empty, and keep a part name' {
        @(Script:PageSentences).Count | Should -BeGreaterThan 500
        @(Script:ModuleStrings).Count | Should -BeGreaterThan 2000
        ('The engine grant is removed.' -replace $script:partNames, '') | Should -Not -Match '(?i)\bengine\b'
        ('The engine wrote the report' -replace $script:partNames, '') | Should -Match '(?i)\bengine\b'
        ('engine:*' -replace $script:partNames, '') | Should -Not -Match '(?i)\bengine\b'
    }
}
