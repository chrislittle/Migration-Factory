#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# TEST-NODE-CALL-LIMIT-1: tests/unit/_BoundedNode.ps1 runs node with a time
# limit for a Pester test that reads node's lines and exit code. Before it,
# RetryDisplay, ScopeWording, SharedReport, DashboardParses,
# HoldKindMixedDeploy and OutputEscape ran node with `& $script:node ...` and
# no limit: a node call that hung held its test group for 45 minutes, and the
# failure named the group, not the call. (A test that needs the process
# itself, as JsTestHang does, calls Invoke-VmfBoundedProcess with node.)
#
# These tests show the wrapper on a real node: the lines and the exit code as
# the callers read them before, an argument with spaces and quotes, a call
# that does not end in its limit, and a check that no test file starts node
# directly in the forms that check names.

BeforeDiscovery {
    $script:hasNode = $null -ne (Get-Command node -ErrorAction SilentlyContinue)
}

BeforeAll {
    . (Join-Path $PSScriptRoot '_BoundedNode.ps1')
    $script:testsRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

    # True when the text of the program a call starts names node: the name or
    # a path that ends in node or node.exe, a variable whose name holds node
    # ($node, $script:node), or `Get-Command node`. It reads only the program,
    # never the arguments. Out of its reach: a variable named otherwise
    # (`& $exe`) and node inside another program's command line (bash -c).
    function Test-NodeProgram([string]$Text) {
        $t = $Text.Trim().Trim([char[]]@([char]39, [char]34))
        ($t -match '(?i)(^|[\\/])node(\.exe)?$') -or
        ($t -match '(?i)^\$[\w:]*node\w*$') -or
        ($t -match '(?i)Get-Command\s+(-Name\s+)?\W?node\b')
    }

    # Every place in a PowerShell text that starts node directly: a command
    # whose program is node (`node x`, `C:\tools\node.exe x`, `& $script:node x`,
    # `. $node x`), Start-Process whose program is node, and
    # [Diagnostics.Process]::Start or ProcessStartInfo::new with node.
    function Find-DirectNodeStart {
        param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Ast)
        @($Ast.FindAll({
                param($n)
                if ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) {
                    $type = $n.Expression.Extent.Text
                    $member = $n.Member.Extent.Text
                    $isStart = ($type -match '(?i)^\[(System\.)?Diagnostics\.Process\]$' -and $member -eq 'Start') -or
                        ($type -match '(?i)^\[(System\.)?Diagnostics\.ProcessStartInfo\]$' -and $member -eq 'new')
                    return ($isStart -and $n.Arguments.Count -gt 0 -and (Test-NodeProgram $n.Arguments[0].Extent.Text))
                }
                if ($n -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
                if (Test-NodeProgram $n.CommandElements[0].Extent.Text) { return $true }
                if ($n.GetCommandName() -eq 'Start-Process') {
                    # The program: the value of -FilePath, or the first value
                    # that follows no parameter.
                    $els = $n.CommandElements
                    for ($i = 1; $i -lt $els.Count; $i++) {
                        $e = $els[$i]
                        if ($e -is [System.Management.Automation.Language.CommandParameterAst]) {
                            if ($e.ParameterName -match '^(?i)(FilePath|f|PSPath|Path)$') {
                                $v = if ($e.Argument) { $e.Argument } elseif ($i + 1 -lt $els.Count) { $els[$i + 1] } else { $null }
                                return ($null -ne $v -and (Test-NodeProgram $v.Extent.Text))
                            }
                            # Skip the value of another parameter; a switch has none.
                            if (-not $e.Argument -and $e.ParameterName -notmatch '^(?i)(Wait|NoNewWindow|PassThru|UseNewEnvironment|LoadUserProfile|WhatIf|Confirm)$') { $i++ }
                            continue
                        }
                        return (Test-NodeProgram $e.Extent.Text)
                    }
                }
                $false
            }, $true))
    }
}

Describe 'TEST-NODE-CALL-LIMIT-1: Invoke-VmfNode' {
    It 'node is here, so these tests run' {
        Get-Command node -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty -Because 'node is on every CI runner, and a check that quietly does not run proves nothing'
    }

    It 'gives the exit code, stdout lines then stderr lines, and stdout alone' -Skip:(-not $script:hasNode) {
        $js = 'console.log("out one"); console.error("err one"); console.log("out two"); process.exitCode = 3;'
        $r = Invoke-VmfNode -What 'the lines test' -ArgumentList @('-e', $js)
        $r.ExitCode | Should -Be 3
        $r.OutputLines | Should -Be @('out one', 'out two')
        $r.Lines | Should -Be @('out one', 'out two', 'err one') -Because 'the callers read `2>&1` as one list of lines'
    }

    It 'gives no lines, not one empty line, when node writes nothing' -Skip:(-not $script:hasNode) {
        $r = Invoke-VmfNode -What 'the silent test' -ArgumentList @('-e', '0')
        $r.ExitCode | Should -Be 0
        @($r.Lines).Count | Should -Be 0
        @($r.OutputLines).Count | Should -Be 0
    }

    It 'passes an argument with spaces and quotes to node whole' -Skip:(-not $script:hasNode) {
        $arg = 'two words "quoted" and ''single'''
        $r = Invoke-VmfNode -What 'the argument test' -ArgumentList @('-e', 'console.log(process.argv[1])', $arg)
        $r.ExitCode | Should -Be 0
        $r.OutputLines | Should -Be @($arg)
    }

    It 'stops a node call that does not end at its limit, and names the call' -Skip:(-not $script:hasNode) {
        # The script ends by itself 8 s after node starts, with exit code 7.
        # With the limit of 2 s, the wrapper stops it at 2 s (counted from
        # before the start) and throws "did not end". With no limit, or a
        # limit 10 times longer than asked, it ends at 8 s with code 7 and no
        # throw, so this test fails and never waits for ever. A slow start
        # moves only node's end later, never the wrapper's stop.
        $js = 'setInterval(() => {}, 1000); setTimeout(() => process.exit(7), 8000);'
        { Invoke-VmfNode -What 'the call that never ends' -ArgumentList @('-e', $js) -TimeoutSeconds 2 } |
            Should -Throw -ExpectedMessage 'node did not end in 2 s and was stopped: the call that never ends (node -e *'
    }

    It 'starts node in the current location of the test, as `& node` did' -Skip:(-not $script:hasNode) {
        # PowerShell starts a native program in its current location; a .NET
        # start uses the process folder, which Set-Location does not move.
        $folder = Join-Path $TestDrive 'here'
        $null = New-Item -ItemType Directory -Path $folder
        Push-Location $folder
        try {
            [Environment]::CurrentDirectory | Should -Not -Be $folder -Because 'else this test cannot tell the two apart'
            $r = Invoke-VmfNode -What 'the folder test' -ArgumentList @('-e', 'console.log(process.cwd())')
        }
        finally { Pop-Location }
        $r.OutputLines | Should -Be @((Get-Item $folder).FullName)
    }

    It 'throws, and names the call, when node ended but a process it started holds its output open' -Skip:(-not $script:hasNode) {
        # node starts a second node that keeps node's stdout and stderr for
        # 30 s, writes its id, and ends. The pipes stay open after the exit;
        # the wrapper waits 10 s for them and then says so.
        $idFile = Join-Path $TestDrive 'held.txt'
        $js = "const c = require('child_process').spawn(process.execPath, ['-e', 'setTimeout(() => {}, 30000)'], { stdio: 'inherit', detached: true }); require('fs').writeFileSync(process.argv[1], String(c.pid)); c.unref();"
        try {
            { Invoke-VmfNode -What 'the call whose child holds the pipes' -ArgumentList @('-e', $js, $idFile) } |
                Should -Throw -ExpectedMessage 'node ended, but a process it started held its output open: the call whose child holds the pipes (node -e *'
        }
        finally {
            if (Test-Path -LiteralPath $idFile) {
                try { [System.Diagnostics.Process]::GetProcessById([int](Get-Content -LiteralPath $idFile -Raw)).Kill($true) } catch { $null = $_ }
            }
        }
    }

    It 'the limit is 60 s when the caller gives none' {
        $info = (Get-Command Invoke-VmfNode).Parameters['TimeoutSeconds']
        $ast = (Get-Command Invoke-VmfNode).ScriptBlock.Ast
        $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'TimeoutSeconds' }
        $info | Should -Not -BeNullOrEmpty
        $param.DefaultValue.Extent.Text | Should -Be '60'
    }
}

Describe 'TEST-NODE-CALL-LIMIT-1: no test starts node with no limit' {
    It 'the check finds the direct start of node in: <_>' -ForEach @(
        '$a = & $script:node $tmp 2>&1'
        '$b = & $node --check $f'
        '$c = node -e $js 2>&1'
        '$d = & (Get-Command node).Source x'
        '$e = node.exe x'
        'C:\tools\node.exe script.js'
        '& ''C:\Program Files\nodejs\node.exe'' x'
        '. $script:node x'
        'Start-Process node -ArgumentList x'
        'Start-Process -FilePath $script:node -ArgumentList x'
        'Start-Process -Wait node -ArgumentList x'
        '[System.Diagnostics.Process]::Start(''node'', ''x'')'
        '[Diagnostics.Process]::Start($script:node, ''x'')'
        '$i = [System.Diagnostics.ProcessStartInfo]::new($node)'
    ) {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($_, [ref]$null, [ref]$null)
        @(Find-DirectNodeStart -Ast $ast).Count | Should -Be 1
    }

    It 'the check passes: <_>' -ForEach @(
        '. (Join-Path $PSScriptRoot ''_BoundedNode.ps1'')'
        '$r = Invoke-VmfNode -What x -ArgumentList @($tmp) -Node $script:node'
        '$script:node = (Get-Command node).Source'
        'Start-Process pwsh -ArgumentList ''-Command'', ''Write-Output node'''
        'Start-Process -FilePath pwsh -ArgumentList node'
        'Write-Output node'
        '& pwsh -NoProfile -Command ''node x'''
        '$r = Invoke-VmfBoundedProcess -FilePath $script:node -ArgumentList @(''x'') -TimeoutSeconds 5'
        '[System.Diagnostics.Process]::Start(''pwsh'', ''node'')'
    ) {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($_, [ref]$null, [ref]$null)
        @(Find-DirectNodeStart -Ast $ast).Count | Should -Be 0
    }

    It 'no test file starts node in a form the check names (a variable named otherwise and bash -c are out of its reach)' {
        $files = @(Get-ChildItem $script:testsRoot -Recurse -File -Include '*.ps1', '*.psm1')
        $files.Count | Should -BeGreaterThan 100
        $found = foreach ($f in $files) {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            foreach ($c in (Find-DirectNodeStart -Ast $ast)) {
                '{0}:{1}: {2}' -f [System.IO.Path]::GetRelativePath($script:testsRoot, $f.FullName), $c.Extent.StartLineNumber, $c.Extent.Text
            }
        }
        @($found) | Should -BeNullOrEmpty -Because "a node call with no limit holds its test group until the runner stops it: $(@($found) -join '; ')"
    }
}
