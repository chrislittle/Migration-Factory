#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# BICEP-NOTICE-TEST-1, CHILD-PROCESS-LIMIT-1: tests/unit/_BicepBuild.ps1 is the
# one way a test compiles a Bicep template. These run it with a stand-in az (a
# batch file, the shape of az.cmd), so they hold the rules on every day, not
# only on a day when a new Bicep release is out and the real az warns.

BeforeAll {
    . (Join-Path $PSScriptRoot '_BicepBuild.ps1')
}

Describe 'BICEP-NOTICE-TEST-1: the template build reads the template from stdout only' -Skip:(-not $IsWindows) {
    It 'a release notice on stderr does not reach the template, and the message keeps it' {
        $fake = Join-Path $TestDrive 'az-warns.cmd'
        [System.IO.File]::WriteAllText($fake, "@echo off`r`necho WARNING: A new Bicep release is available 1>&2`r`necho {`"a`": 1}`r`n")
        $build = Invoke-VmfBicepBuild -File 'x.bicep' -Az $fake
        $build.Code | Should -Be 0 -Because $build.Message
        $build.Template.a | Should -Be 1 -Because "the template is parsed from stdout only: $($build.Message)"
        $build.TemplateText | Should -Not -Match 'WARNING' -Because 'the text of the template is stdout only'
        $build.Message | Should -Match 'A new Bicep release' -Because 'stderr goes in the message'
    }

    It 'the message never holds the template, so a check that reads it as the template fails' {
        $fake = Join-Path $TestDrive 'az-clean.cmd'
        [System.IO.File]::WriteAllText($fake, "@echo off`r`necho {`"marker`": `"in-the-template`"}`r`n")
        $build = Invoke-VmfBicepBuild -File 'x.bicep' -Az $fake
        $build.Template.marker | Should -Be 'in-the-template'
        $build.TemplateText | Should -Match 'in-the-template'
        $build.Message | Should -Not -Match 'in-the-template'
    }

    It 'stdout that is not a template gives no template, and the message says why' {
        $fake = Join-Path $TestDrive 'az-bad.cmd'
        [System.IO.File]::WriteAllText($fake, "@echo off`r`necho this is not a template`r`necho Error BCP018: something 1>&2`r`nexit /b 1`r`n")
        $build = Invoke-VmfBicepBuild -File 'x.bicep' -Az $fake
        $build.Code | Should -Be 1
        $build.Template | Should -BeNullOrEmpty
        $build.TemplateText | Should -BeNullOrEmpty
        $build.Message | Should -Match 'stdout is not a template'
        $build.Message | Should -Match 'BCP018'
    }

    It 'a build that does not end is killed at its limit, and the message says so' -Tag 'TimeBound' {
        $fake = Join-Path $TestDrive 'az-hangs.cmd'
        [System.IO.File]::WriteAllText($fake, "@echo off`r`nping -n 600 127.0.0.1 >nul`r`n")
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $build = Invoke-VmfBicepBuild -File 'x.bicep' -Az $fake -LimitSeconds 3
        $clock.Stop()
        $build.Code | Should -BeNullOrEmpty -Because 'a build that was killed has no exit code of its own'
        $build.Template | Should -BeNullOrEmpty
        $build.Message | Should -Match 'az bicep build did not end in 3 seconds and was killed'
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 60 -Because 'the call ends at the limit, not when the stand-in ends'
    }
}
