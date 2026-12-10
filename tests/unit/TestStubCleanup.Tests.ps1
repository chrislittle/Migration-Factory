#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# TEST-STUB-1: a stand-in for `az` that one test file defines must be gone
# before the next file runs.
#
# `Remove-Item function:global:az` removes NOTHING, and says nothing: the
# ID-ADDRESS-1 review measured it on 2026-09-28. Three cleanups used that form,
# so a stand-in stayed loaded and answered the `az` calls of the files that ran
# after it. A test with no stand-in of its own got a made-up answer, not a failure.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    $script:testFiles = @(Get-ChildItem (Join-Path $script:repoRoot 'tests') -Recurse -Filter '*.ps1' |
        Where-Object { $_.FullName -ne $PSCommandPath })
    # Remove-Item and its aliases, as a whole word.
    $script:removeVerb = '(?<![\w-])(Remove-Item|ri|rm|del)\s'
    # The code without comments, with a backtick line continuation joined, so
    # a path on the next line is seen with its command.
    function script:CodeOf($file) { (Get-VmfCodeOnly -Path $file.FullName) -replace '`\r?\n\s*', ' ' }
}

Describe 'TEST-STUB-1: a stand-in function is removed in the form that removes it' {
    It 'PowerShell still ignores the function:global: form, which is why this file exists' {
        function global:VmfStubProbe { 'stub' }
        try {
            Remove-Item function:global:VmfStubProbe -ErrorAction SilentlyContinue
            [bool](Get-Command VmfStubProbe -CommandType Function -ErrorAction SilentlyContinue) | Should -BeTrue
            Remove-Item function:VmfStubProbe
            [bool](Get-Command VmfStubProbe -CommandType Function -ErrorAction SilentlyContinue) | Should -BeFalse
        }
        finally { Remove-Item function:VmfStubProbe -ErrorAction SilentlyContinue }
    }

    It 'no test file removes a function through function:global:' {
        $found = foreach ($file in $script:testFiles) {
            $code = CodeOf $file
            if ($code -match "(?i)$script:removeVerb[^\r\n]*function:[\\/]?global:") { $file.Name }
        }
        @($found) | Should -BeNullOrEmpty
    }

    It 'every global az or azd stand-in is matched by a removal that works' {
        # Counted, not just found: one working removal in a file must not
        # excuse a second stand-in in the same file.
        $missing = foreach ($file in $script:testFiles) {
            $code = CodeOf $file
            foreach ($name in 'az', 'azd') {
                $defined = ([regex]::Matches($code, "(?i)function\s+global:$name\s*[\(\{]")).Count
                $removed = ([regex]::Matches($code, "(?i)$script:removeVerb[^\r\n]*'?function:[\\/]?$name(?=['\s,]|$)", 'Multiline')).Count
                if ($removed -lt $defined) { "$($file.Name): $name defined $defined, removed $removed" }
            }
        }
        @($missing) | Should -BeNullOrEmpty
    }

    It 'the checks see the other spellings of a removal' {
        # Mutation guard for the two patterns above.
        $probe = "function global:az { }`nri ``" + "`n    'function:\az'"
        $code = $probe -replace '`\r?\n\s*', ' '
        ([regex]::Matches($code, "(?i)$script:removeVerb[^\r\n]*'?function:[\\/]?az(?=['\s,]|$)", 'Multiline')).Count | Should -Be 1
        "Remove-Item 'function:\az-helper'" -match "(?i)$script:removeVerb[^\r\n]*'?function:[\\/]?az(?=['\s,]|$)" | Should -BeFalse
    }
}

# ON-DEMAND-RUNNERS-1: an environment variable is the same kind of leak as a
# stand-in. ScalerServices.Tests.ps1 set IDENTITY_ENDPOINT and IDENTITY_HEADER
# and left them set; a later file in the same test process then saw a managed
# identity endpoint, and the engine's worker refused its test seams
# (ClaimKeptAfterWave.Tests.ps1 failed 2 tests after it). The rule, read from
# each file's syntax tree (strings and comments do not count): every
# environment variable a file sets is also read in it (saved, to put back) or
# named in an Env: path (removed). It covers the tests of the on-demand CI
# runners; older files are ENV-LEAK-CHECK-ALL-1.
Describe 'ON-DEMAND-RUNNERS-1: a test file puts back each environment variable it sets' {
    BeforeAll {
        function script:Get-VmfEnvLeak {
            param([string]$Text, [string]$Name = 'probe')
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
            $isEnv = { param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.DriveName -eq 'env' }
            $set = [ordered]@{}
            $back = @{}
            foreach ($v in $ast.FindAll($isEnv, $true)) {
                $key = $v.VariablePath.UserPath.Substring(4).ToUpperInvariant()
                $parent = $v.Parent
                if ($parent -is [System.Management.Automation.Language.AssignmentStatementAst] -and [object]::ReferenceEquals($parent.Left, $v)) {
                    if (-not $set.Contains($key)) { $set[$key] = $v.Extent.StartLineNumber }
                }
                else { $back[$key] = $true }
            }
            foreach ($s in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
                foreach ($m in [regex]::Matches($s.Value, '(?i)(?<![\w$])env:\\?(?<n>[A-Za-z_][A-Za-z0-9_]*)')) { $back[$m.Groups['n'].Value.ToUpperInvariant()] = $true }
            }
            foreach ($key in $set.Keys) { if (-not $back.ContainsKey($key)) { "$Name`:$($set[$key]) sets `$env:$key and never saves or removes it" } }
        }
    }

    It 'the check finds a variable set and left, and passes one saved or removed' {
        @(Get-VmfEnvLeak "It 'x' { `$env:IDENTITY_ENDPOINT = 'http://localhost' }").Count | Should -Be 1
        @(Get-VmfEnvLeak "`$old = `$env:X; try { `$env:X = 'a' } finally { `$env:X = `$old }").Count | Should -Be 0
        @(Get-VmfEnvLeak "`$env:Y = 'a'; Remove-Item Env:Y").Count | Should -Be 0
        @(Get-VmfEnvLeak "`$env:Y = 'a'; Remove-Item 'env:\Y'").Count | Should -Be 0
        # A child script in a string sets its own process's variable: not read.
        @(Get-VmfEnvLeak "`$child = '`$env:Z = 1'").Count | Should -Be 0
        # Another variable's put-back does not excuse this one.
        @(Get-VmfEnvLeak "`$env:A = 1; `$env:B = 1; Remove-Item Env:A").Count | Should -Be 1
    }

    It 'no test of the on-demand CI runners leaves an environment variable set' -Skip:(-not (Test-Path (Join-Path $PSScriptRoot 'OnDemandRunners'))) {
        $files = @(Get-ChildItem (Join-Path $PSScriptRoot 'OnDemandRunners') -Recurse -Filter '*.ps1')
        $files.Count | Should -BeGreaterThan 10
        $leaks = foreach ($file in $files) { Get-VmfEnvLeak -Text ([System.IO.File]::ReadAllText($file.FullName)) -Name $file.Name }
        @($leaks) | Should -BeNullOrEmpty
    }
}