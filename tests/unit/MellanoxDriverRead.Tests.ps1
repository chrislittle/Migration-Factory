#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# MELLANOX-DRIVER-READ-1, 2026-12-09. Microsoft's MANA overview
# (accelerated-networking-mana-overview.md, Compatibility): "VMs run on
# hardware with both Mellanox and MANA NICs, so existing mlx4 and mlx5 support
# still needs to be present." Before the move, mana-check.sh asked only
# `modinfo mana`; mlx4/mlx5 were read only as the fabric a running virtual
# function uses. So a kernel with MANA and no Mellanox driver passed Preparing,
# landed on a Mellanox host, got no virtual function, waited 15 minutes at
# Verifying and was rolled back.
#
# Now the guest reports which Mellanox drivers the running kernel has, as a
# fact (mellanoxDrivers, vmf.guest/8), read with modinfo and modules.builtin
# as MANA-BUILTIN-READ-1 reads MANA. The engine judges it against the target:
# the sizes whose pages list ConnectX (mellanoxProcessors in
# target-families.json). A definite "none" with accelerated networking on
# after the move stops in Preparing, before any change, with
# mellanoxDriverMissing. Unknown is a line, never a pass and never a stop.

BeforeDiscovery {
    $script:mdBashFound = [bool](@(@(Get-Command bash -All -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object Source) +
        @(if ($env:ProgramFiles) { Join-Path $env:ProgramFiles 'Git' 'bin' 'bash.exe' }) |
        Where-Object { $_ -and (Test-Path $_) -and $_ -notmatch 'WindowsApps|System32' }).Count)
}
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    . (Join-Path $PSScriptRoot '_RecordVersion.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')
    . (Join-Path $PSScriptRoot '_TestBash.ps1')

    # One answer of mana-check.sh. -Mlx $null leaves the fact out, as a guest
    # output of vmf.guest/7 or before has it.
    function Global:MdOut {
        param($Mlx = 'mlx5_core', [string]$Kernel = '6.8.0-1041-azure')
        $f = [ordered]@{ os = 'Linux'; kernelVersion = $Kernel; distroId = 'ubuntu'; distroVersion = '24.04'; fabric = 'none' }
        if ($PSBoundParameters.ContainsKey('Mlx') -and $null -eq $Mlx) { } else { $f.mellanoxDrivers = $Mlx }
        [pscustomobject]@{ schema = 'vmf.guest/8'; script = 'mana-check.sh'; version = '1.5.0'; os = 'Ubuntu 24.04'; result = 'READY'; warnings = @()
            checks = @([pscustomobject]@{ name = 'mana module available'; status = 'PASS'; detail = 'modinfo mana' }); facts = [pscustomobject]$f }
    }
    function Global:MdNics([bool]$PrimaryOn = $true) {
        , @([pscustomobject]@{ id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Network/networkInterfaces/nic0'; primary = $true; acceleratedNetworking = $PrimaryOn })
    }
    function Global:MdPlan([string]$Size = 'Standard_D2ds_v5', [string]$Controller = 'SCSI', [string]$Os = 'Linux', [string]$An = '', [string]$Gen = 'V1') {
        $policy = [ordered]@{ onDriverBelowFloor = 'stop'; onDDataFound = 'stop' }
        if ($An) { $policy.acceleratedNetworking = $An }
        [pscustomobject]@{
            schemaVersion = (Get-VmfTestPlanEntryVersion)
            vmId = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/mlxvm'
            wave = 'w1'
            assessment = [pscustomobject]@{ classification = 'ReadyAfterPrep'; gen = $Gen; os = $Os
                sourceSize = 'Standard_D2s_v4'; sourceDiskArch = 'scsi-temp'; platformManaged = $false }
            target = [pscustomobject]@{ size = $Size; diskArch = 'scsi-temp'; controller = $Controller }
            path = 'A'
            policy = [pscustomobject]$policy
        }
    }
}
AfterAll { Remove-Item 'function:\MdOut', 'function:\MdNics', 'function:\MdPlan' -ErrorAction SilentlyContinue }

Describe 'MELLANOX-DRIVER-READ-1: which targets can give the Mellanox adapter, from target-families.json' {

    It '<Size> can give the Mellanox adapter: <Can>' -ForEach @(
        # The size pages list "NetVSC, ConnectX, MANA" (Intel v5, Bsv2) or
        # "NetVSC, ConnectX" (AMD v5, AMD v6). Intel v6 and every v7 page list
        # "NetVSC, MANA".
        @{ Size = 'Standard_D2ds_v5'; Can = $true }
        @{ Size = 'Standard_E4s_v5'; Can = $true }
        @{ Size = 'Standard_D2as_v5'; Can = $true }
        @{ Size = 'Standard_E2ads_v5'; Can = $true }
        @{ Size = 'Standard_D2as_v6'; Can = $true }
        @{ Size = 'Standard_E4ads_v6'; Can = $true }
        @{ Size = 'Standard_B2s_v2'; Can = $true }
        @{ Size = 'Standard_D2ds_v6'; Can = $false }
        @{ Size = 'Standard_E4s_v6'; Can = $false }
        @{ Size = 'Standard_D2ds_v7'; Can = $false }
        @{ Size = 'Standard_D2as_v7'; Can = $false }
    ) {
        InModuleScope VmMigrationFactory -Parameters @{ s = $Size } { param($s) Test-VmfTargetMayUseMellanox -SizeName $s } | Should -Be $Can
    }

    It 'a size whose name cannot be read is not known: <Size>' -ForEach @(@{ Size = '' }, @{ Size = 'Standard_Q9_v9' }) {
        InModuleScope VmMigrationFactory -Parameters @{ s = $Size } { param($s) Test-VmfTargetMayUseMellanox -SizeName $s } | Should -BeNullOrEmpty
    }

    It 'the data names the processors on each target series, and its sources quote ConnectX' {
        $doc = Get-Content (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'data' 'target-families.json') -Raw | ConvertFrom-Json
        @($doc.generations.v5.mellanoxProcessors) | Should -Be @('Intel', 'AMD')
        @($doc.generations.v6.mellanoxProcessors) | Should -Be @('AMD')
        $doc.generations.v7.PSObject.Properties.Name | Should -Contain 'mellanoxProcessors'
        @($doc.generations.v7.mellanoxProcessors).Count | Should -Be 0
        @($doc.burstableTargets.series[0].traits.mellanoxProcessors) | Should -Be @('Intel')
        $src = @($doc.sources | Where-Object { [string]$_.says -match 'MELLANOX-DRIVER-READ-1' })
        $src.Count | Should -BeGreaterThan 0
        ($src.says -join ' ') | Should -Match 'ConnectX'
    }
}

Describe 'MELLANOX-DRIVER-READ-1: the engine reads the fact the guest reported' {

    It '<Mlx> reads as <Presence>' -ForEach @(
        @{ Mlx = 'mlx5_core'; Presence = 'present' }
        @{ Mlx = 'mlx4_core'; Presence = 'present' }
        @{ Mlx = 'mlx4_core mlx5_core'; Presence = 'present' }
        @{ Mlx = 'none'; Presence = 'absent' }
        @{ Mlx = 'unknown'; Presence = 'unknown' }
        @{ Mlx = ''; Presence = 'unknown' }
        @{ Mlx = 'mlx9_fake'; Presence = 'unknown' }
    ) {
        InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx $Mlx) } { param($o) Get-VmfMellanoxDriverPresence -GuestOutput $o -Os 'Linux' } | Should -Be $Presence
    }

    It 'no fact at all (an answer of vmf.guest/7) and no answer are unknown, never absent' {
        InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx $null) } { param($o)
            $o.facts.PSObject.Properties.Name | Should -Not -Contain 'mellanoxDrivers'
            Get-VmfMellanoxDriverPresence -GuestOutput $o -Os 'Linux' | Should -Be 'unknown'
            Get-VmfMellanoxDriverPresence -GuestOutput $null -Os 'Linux' | Should -Be 'unknown'
        }
    }

    It 'Windows is always unknown: the Windows path does not read the Linux kernel' {
        InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'none') } { param($o) Get-VmfMellanoxDriverPresence -GuestOutput $o -Os 'Windows' } | Should -Be 'unknown'
    }
}

Describe 'MELLANOX-DRIVER-READ-1: the judgement against the target' {

    It 'none, on a size that can give Mellanox, with accelerated networking on after the move: a stop that names both drivers, the kernel and the size' {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'none' -Kernel '6.8.0-9999-custom') } { param($o)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Linux' -SizeName 'Standard_D2ds_v5' -AcceleratedNetworkingAfter $true }
        $v.Stop | Should -BeTrue
        $v.Presence | Should -Be 'absent'
        $v.Detail | Should -Match 'Standard_D2ds_v5'
        $v.Detail | Should -Match '6\.8\.0-9999-custom'
        $v.Detail | Should -Match 'mlx4_core'
        $v.Detail | Should -Match 'mlx5_core'
        $v.Detail | Should -Match 'Mellanox'
    }

    It 'none on <Size>, which cannot give Mellanox: no stop and no line' -ForEach @(@{ Size = 'Standard_D2ds_v6' }, @{ Size = 'Standard_D2as_v7' }) {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'none'); s = $Size } { param($o, $s)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Linux' -SizeName $s -AcceleratedNetworkingAfter $true }
        $v.Stop | Should -BeFalse
        $v.Line | Should -BeNullOrEmpty
    }

    It 'none on AMD v5 with accelerated networking off after the move: no stop (AMD v5 gives no virtual function then)' {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'none') } { param($o)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Linux' -SizeName 'Standard_D2as_v5' -AcceleratedNetworkingAfter $false }
        $v.Stop | Should -BeFalse
        $v.Line | Should -BeNullOrEmpty
    }

    It 'none on a size whose name cannot be read: a stop, because an unknown size is never a no' {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'none') } { param($o)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Linux' -SizeName 'Standard_Q9_v9' -AcceleratedNetworkingAfter $true }
        $v.Stop | Should -BeTrue
    }

    It 'unknown: no stop, and a line that says the product could not read it' {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'unknown') } { param($o)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Linux' -SizeName 'Standard_D2ds_v5' -AcceleratedNetworkingAfter $true }
        $v.Stop | Should -BeFalse
        $v.Presence | Should -Be 'unknown'
        $v.Line | Should -Match 'could not read'
        $v.Line | Should -Match 'Verifying'
    }

    It 'present: no stop, and a line that names the driver' {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'mlx5_core') } { param($o)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Linux' -SizeName 'Standard_D2ds_v5' -AcceleratedNetworkingAfter $true }
        $v.Stop | Should -BeFalse
        $v.Line | Should -Match 'mlx5_core'
    }

    It 'Windows: no stop and no line, whatever the fact says' {
        $v = InModuleScope VmMigrationFactory -Parameters @{ o = (Global:MdOut -Mlx 'none') } { param($o)
            Get-VmfMellanoxDriverVerdict -GuestOutput $o -Os 'Windows' -SizeName 'Standard_D2ds_v5' -AcceleratedNetworkingAfter $true }
        $v.Stop | Should -BeFalse
        $v.Line | Should -BeNullOrEmpty
    }
}

Describe 'MELLANOX-DRIVER-READ-1: Preparing stops the machine before any change' {
    BeforeEach {
        $script:runPath = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-mlx-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:runPath } { Initialize-VmfRun -RunPath $rp -RunId 'mlx-test' | Out-Null }
        $global:mdScripts = [System.Collections.Generic.List[string]]::new()
        $global:mdMlx = 'none'
        Mock -ModuleName VmMigrationFactory Start-VmfVm { }
        Mock -ModuleName VmMigrationFactory Invoke-VmfGuestScriptOnVm {
            $global:mdScripts.Add($ScriptName)
            if ($ScriptName -eq 'mana-check.sh') { return (Global:MdOut -Mlx $global:mdMlx) }
            $facts = [pscustomobject]@{ os = 'Linux'; kernelVersion = '6.8.0-1041-azure'; distroId = 'ubuntu'; distroVersion = '24.04' }
            [pscustomobject]@{ schema = 'vmf.guest/2'; script = $ScriptName; version = '1'; os = 'x'; result = 'READY'; warnings = @(); checks = @(); facts = $facts }
        }
        function Global:MdPrep([string]$Size = 'Standard_D2ds_v5', [string]$Controller = 'SCSI', [string]$Gen = 'V1', [string]$An = '', [bool]$PrimaryOn = $true) {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:runPath; plan = (Global:MdPlan -Size $Size -Controller $Controller -Gen $Gen -An $An); on = $PrimaryOn } { param($rp, $plan, $on)
                $ctx = New-VmfContext -PlanEntry $plan -RunPath $rp -RunId 'mlx-test'
                New-VmfStateDoc -RunPath $rp -RunId 'mlx-test' -VmId $ctx.VmId | Out-Null
                Save-VmfCapturedFacts -Context $ctx -Facts @{ vmConfig = @{ nics = (Global:MdNics $on) } }
                Invoke-VmfStepGuestPrep -Context $ctx
            }
        }
        $global:mdLines = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName VmMigrationFactory Write-VmfStepLine { if ($Step -eq 'driverCheck') { $global:mdLines.Add([string]$Detail) } }
        function Global:MdLines { @($global:mdLines) }
    }
    AfterEach {
        if (Test-Path $script:runPath) { Remove-Item $script:runPath -Recurse -Force }
        Remove-Variable mdScripts, mdMlx, mdLines -Scope Global -ErrorAction SilentlyContinue
        Remove-Item 'function:\MdPrep', 'function:\MdLines' -ErrorAction SilentlyContinue
    }

    It 'Intel v5, no Mellanox driver: NEEDS_DECISION with mellanoxDriverMissing, untouched, and no script that changes the guest ran' {
        $r = Global:MdPrep
        $r.Next | Should -Be 'NEEDS_DECISION'
        $r.Reason | Should -Be 'mellanoxDriverMissing'
        $r.MachineState | Should -Be 'untouched'
        $r.Detail | Should -Match 'mlx5_core'
        $r.Detail | Should -Match 'Nothing on the machine changed\.'
        $global:mdScripts | Should -Not -Contain 'lvm-devices-task.sh'
        $global:mdScripts | Should -Not -Contain 'nvme-check.sh'
    }

    It 'Intel v5, with mlx5_core: the move goes on, with a line that names the driver' {
        $global:mdMlx = 'mlx5_core'
        (Global:MdPrep).Next | Should -Be 'STOPPED'
        (Global:MdLines) -join ' || ' | Should -Match 'mlx5_core'
    }

    It 'Intel v5, not read (no fact): the move goes on, and the line says the product could not read it' {
        $global:mdMlx = $null
        (Global:MdPrep).Next | Should -Be 'STOPPED'
        (Global:MdLines) -join ' || ' | Should -Match 'could not read whether the kernel has a Mellanox driver'
    }

    It 'Intel v6, no Mellanox driver: not stopped for it, because Intel v6 gives MANA only' {
        $r = Global:MdPrep -Size 'Standard_D2ds_v6' -Controller 'NVMe' -Gen 'V2'
        $r.Reason | Should -Not -Be 'mellanoxDriverMissing'
        (Global:MdLines) -join ' || ' | Should -Not -Match 'Mellanox'
    }

    It 'AMD v6, no Mellanox driver: NEEDS_DECISION with mellanoxDriverMissing' {
        $r = Global:MdPrep -Size 'Standard_D2as_v6' -Controller 'NVMe' -Gen 'V2'
        $r.Reason | Should -Be 'mellanoxDriverMissing'
        $r.MachineState | Should -Be 'untouched'
    }

    It 'AMD v5, accelerated networking off after the move, no Mellanox driver: not stopped for it, and no Mellanox line' {
        # AMD v5 with accelerated networking off gives no virtual function
        # (measured 2026-11-06), so no Mellanox driver is needed there.
        $r = Global:MdPrep -Size 'Standard_D2as_v5' -An 'ensureOff' -PrimaryOn $false
        $r.Reason | Should -Not -Be 'mellanoxDriverMissing'
        $r.Next | Should -Be 'STOPPED'
        (Global:MdLines) -join ' || ' | Should -Not -Match 'Mellanox'
    }

    It 'AMD v5, accelerated networking on after the move, no Mellanox driver: NEEDS_DECISION with mellanoxDriverMissing' {
        # The twin of the case above: only accelerated networking differs.
        $r = Global:MdPrep -Size 'Standard_D2as_v5' -An 'ensureOn' -PrimaryOn $true
        $r.Reason | Should -Be 'mellanoxDriverMissing'
    }

    It 'after a script changed the guest in this attempt: the stop is not called untouched, so the engine rolls the machine back' {
        Mock -ModuleName VmMigrationFactory Test-VmfGuestChangedThisAttempt { $true }
        $r = Global:MdPrep
        $r.Reason | Should -Be 'mellanoxDriverMissing'
        $r.MachineState | Should -Not -Be 'untouched'
        $r.Detail | Should -Not -Match 'Nothing on the machine changed'
    }
}

Describe 'MELLANOX-DRIVER-READ-1: Starting, after a start on the new size, holds the machine to the same rule' {
    BeforeEach {
        $script:runPath = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-mlxs-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        InModuleScope VmMigrationFactory -Parameters @{ rp = $script:runPath } { Initialize-VmfRun -RunPath $rp -RunId 'mlxs-test' | Out-Null }
        $global:mdMlx = 'none'
        Mock -ModuleName VmMigrationFactory Invoke-VmfGuestScriptOnVm {
            if ($ScriptName -eq 'mana-check.sh') { return (Global:MdOut -Mlx $global:mdMlx) }
            [pscustomobject]@{ schema = 'vmf.guest/2'; script = $ScriptName; version = '1'; os = 'x'; result = 'READY'; warnings = @(); checks = @(); facts = [pscustomobject]@{ os = 'Linux' } }
        }
        Mock -ModuleName VmMigrationFactory Get-VmfClusterNodeVerdict { @{ Verdict = 'not-a-node'; Detail = 'The machine is not a cluster node.' } }
        Mock -ModuleName VmMigrationFactory Get-VmfSriovUnmanagedVerdict { @{ Verdict = 'set'; Detail = 'The setting is there.' } }
        function Global:MdStart([string]$Size = 'Standard_D2ds_v5', [string]$Policy = 'ensureOn', [bool]$Fabric = $true) {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:runPath; plan = (Global:MdPlan -Size $Size); pol = $Policy; fab = $Fabric } { param($rp, $plan, $pol, $fab)
                $ctx = New-VmfContext -PlanEntry $plan -RunPath $rp -RunId 'mlxs-test'
                New-VmfStateDoc -RunPath $rp -RunId 'mlxs-test' -VmId $ctx.VmId | Out-Null
                Save-VmfCapturedFacts -Context $ctx -Facts @{ acceleratedNetworking = @{ policy = $pol; expectFabric = $fab; manaDriver = 'present'; detail = '' } }
                Get-VmfChecksAfterStartStop -Context $ctx
            }
        }
    }
    AfterEach {
        if (Test-Path $script:runPath) { Remove-Item $script:runPath -Recurse -Force }
        Remove-Variable mdMlx -Scope Global -ErrorAction SilentlyContinue
        Remove-Item 'function:\MdStart' -ErrorAction SilentlyContinue
    }

    It 'no Mellanox driver: the machine is rolled back, with mellanoxDriverMissing' {
        $r = Global:MdStart
        $r.RollBack | Should -BeTrue
        $r.Reason | Should -Be 'mellanoxDriverMissing'
        $r.Detail | Should -Match 'rolls the machine back'
        $r.Detail | Should -Match 'later start can put the machine on a Mellanox host'
    }

    It 'AMD v5, accelerated networking off as Preparing decided it, no Mellanox driver: no stop' {
        Global:MdStart -Size 'Standard_D2as_v5' -Policy 'ensureOff' -Fabric $false | Should -BeNullOrEmpty
    }

    It 'AMD v5, accelerated networking on as Preparing decided it, no Mellanox driver: rolled back' {
        (Global:MdStart -Size 'Standard_D2as_v5').Reason | Should -Be 'mellanoxDriverMissing'
    }

    It 'with mlx4_core: no stop' {
        $global:mdMlx = 'mlx4_core'
        Global:MdStart | Should -BeNullOrEmpty
    }
}

Describe 'MELLANOX-DRIVER-READ-1: the words and the contract' {

    It 'the stop reason names the driver, says the machine is untouched or rolled back, and can be tried again after the fix' {
        $table = Get-Content (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'data' 'stop-reasons.json') -Raw | ConvertFrom-Json
        $r = @($table.reasons | Where-Object code -eq 'mellanoxDriverMissing')
        $r.Count | Should -Be 1
        $r[0].title | Should -Match 'Mellanox'
        $r[0].meaning | Should -Match 'mlx4_core'
        $r[0].meaning | Should -Match 'mlx5_core'
        $r[0].whatToDo | Should -Match 'mlx5_core'
        $r[0].machine | Should -Be 'untouched'
        $r[0].machineVaries | Should -BeTrue
        $r[0].retry | Should -Be 'afterFix'
        # Starting rolls back a machine that was resized and started: the meaning
        # must not say the machine stops before the move, and says why a start
        # on a MANA host is still rolled back.
        $r[0].meaning | Should -Not -Match 'before the move|before anything'
        $r[0].meaning | Should -Match 'so the move stops'
        $r[0].meaning | Should -Match 'later start can put it on a Mellanox host'
    }

    It 'the guest contract declares mellanoxDrivers, and the reader takes vmf.guest/8' {
        $schema = Get-Content (Join-Path $script:repoRoot 'schemas' 'guest-output.schema.json') -Raw | ConvertFrom-Json
        @($schema.properties.schema.enum) | Should -Contain 'vmf.guest/8'
        $schema.properties.facts.properties.mellanoxDrivers.type | Should -Be 'string'
        $v8 = '{"schema":"vmf.guest/8","script":"mana-check.sh","version":"1.5.0","result":"READY","checks":[],"facts":{"mellanoxDrivers":"mlx4_core mlx5_core"}}'
        (ConvertFrom-VmfGuestOutput -RawOutput $v8).facts.mellanoxDrivers | Should -Be 'mlx4_core mlx5_core'
        Test-Json -Json $v8 -SchemaFile (Join-Path $script:repoRoot 'schemas' 'guest-output.schema.json') -ErrorAction Stop | Should -BeTrue
        $notes = Get-Content (Join-Path $script:repoRoot 'docs' 'schema-migrations.md') -Raw
        $notes | Should -Match 'guest-output vmf\.guest/7 -> vmf\.guest/8 \(2026-12-09, MELLANOX-DRIVER-READ-1\)'
    }
}

Describe 'MELLANOX-DRIVER-READ-1: mana-check.sh, run here with stand-ins' {
    BeforeAll {
        $script:mdBash = @(@(Get-Command bash -All -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object Source) +
            @(if ($env:ProgramFiles) { Join-Path $env:ProgramFiles 'Git' 'bin' 'bash.exe' }) |
            Where-Object { $_ -and (Test-Path $_) -and $_ -notmatch 'WindowsApps|System32' }) | Select-Object -First 1
        # SHELL-STANDIN-LIMIT-1: this bash runs through Invoke-VmfTestBash,
        # with its time limit; the same bash and the same path form as before.
        $script:mdBashChoice = if ($script:mdBash) { Select-VmfTestBash -OnWindows ([bool]$IsWindows) -Want 'git' -GitBash $script:mdBash -NativeBash $script:mdBash }
        # Runs the script with a fake root. -Modinfo names the modules the
        # modinfo stand-in finds; -ModinfoExit is its exit code for any other
        # (127 is the shell's code for a command that is not there).
        # -Builtin is the modules.builtin of the running kernel ($null: no file;
        # untyped, because a [string] parameter turns $null into an empty string).
        function Global:MdRunScript {
            param([string[]]$Modinfo = @(), [int]$ModinfoExit = 1, $Builtin = $null)
            $kernel = '6.8.0-1041-azure'
            $work = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-md-sh-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            $null = New-Item -ItemType Directory -Path (Join-Path $work 'bin'), (Join-Path $work 'root' 'etc') -Force
            try {
                [System.IO.File]::WriteAllText((Join-Path $work 'root' 'etc' 'os-release'), "ID=ubuntu`nVERSION_ID=`"24.04`"`nPRETTY_NAME=`"Ubuntu 24.04`"`n")
                if ($null -ne $Builtin) {
                    $dir = Join-Path $work 'root' 'lib' 'modules' $kernel
                    $null = New-Item -ItemType Directory -Path $dir -Force
                    [System.IO.File]::WriteAllText((Join-Path $dir 'modules.builtin'), $Builtin)
                }
                $found = ($Modinfo | ForEach-Object { "'$_'" }) -join ' '
                $modinfo = "#!/bin/bash`nlast=`"`${*: -1}`"`nfor m in $found; do if [ `"`$last`" = `"`$m`" ]; then echo `"/lib/modules/$kernel/kernel/`$m.ko`"; exit 0; fi; done`nexit $ModinfoExit`n"
                [System.IO.File]::WriteAllText((Join-Path $work 'bin' 'modinfo'), $modinfo)
                [System.IO.File]::WriteAllText((Join-Path $work 'bin' 'uname'), "#!/bin/bash`necho $kernel`n")
                foreach ($tool in 'lsmod', 'ethtool', 'curl', 'wget', 'dpkg-query') {
                    [System.IO.File]::WriteAllText((Join-Path $work 'bin' $tool), "#!/bin/bash`nexit 1`n")
                }
                $u = { param($w) ConvertTo-VmfTestBashPath -Path $w -Kind $(if ($IsWindows) { 'git' } else { 'native' }) }
                $unixBin = & $u (Join-Path $work 'bin')
                $unixRoot = & $u (Join-Path $work 'root')
                $unixScript = & $u (Join-Path $script:repoRoot 'src' 'guest' 'linux' 'mana-check.sh')
                $out = Invoke-VmfTestBash -Bash $script:mdBashChoice -ArgumentList @('-c', "chmod +x '$unixBin'/*; PATH='$($unixBin):/usr/bin:/bin' VMF_TEST_ROOT='$unixRoot' bash '$unixScript'")
                ($out | Out-String).Trim()
            }
            finally { [System.IO.Directory]::Delete($work, $true) }
        }
    }
    AfterAll { Remove-Item 'function:\MdRunScript' -ErrorAction SilentlyContinue }

    It 'modinfo finds mlx5_core: mlx5_core, in one object of the contract (vmf.guest/8)' -Skip:(-not $script:mdBashFound) {
        $json = MdRunScript -Modinfo 'mana', 'mlx5_core' -Builtin "kernel/drivers/net/hyperv/hv_netvsc.ko`n"
        Test-Json -Json $json -SchemaFile (Join-Path $script:repoRoot 'schemas' 'guest-output.schema.json') -ErrorAction Stop | Should -BeTrue
        $doc = ConvertFrom-VmfGuestOutput -RawOutput $json
        $doc.schema | Should -Be 'vmf.guest/8'
        $doc.facts.mellanoxDrivers | Should -Be 'mlx5_core'
        @($doc.checks | Where-Object name -eq 'mellanox drivers').status | Should -Be 'INFO'
    }

    It 'built into the kernel (modules.builtin), modinfo finds neither: both, in a fixed order' -Skip:(-not $script:mdBashFound) {
        $json = MdRunScript -Builtin "kernel/drivers/net/ethernet/mellanox/mlx5/core/mlx5_core.ko`r`nkernel/drivers/net/ethernet/mellanox/mlx4/mlx4_core.ko`n"
        (ConvertFrom-VmfGuestOutput -RawOutput $json).facts.mellanoxDrivers | Should -Be 'mlx4_core mlx5_core'
    }

    It 'modinfo answers for neither, and modules.builtin lists neither: none' -Skip:(-not $script:mdBashFound) {
        $json = MdRunScript -Modinfo 'mana' -Builtin "kernel/drivers/net/ethernet/mellanox/mlx5/core/mlx5_corefake.ko`nkernel/drivers/net/ethernet/microsoft/mana/mana.ko`n"
        (ConvertFrom-VmfGuestOutput -RawOutput $json).facts.mellanoxDrivers | Should -Be 'none'
    }

    It 'no modules.builtin, and modinfo finds neither: unknown, never none (an older modinfo does not report a built-in driver)' -Skip:(-not $script:mdBashFound) {
        $json = MdRunScript -Modinfo 'mana'
        (ConvertFrom-VmfGuestOutput -RawOutput $json).facts.mellanoxDrivers | Should -Be 'unknown'
    }

    It 'no modinfo command (exit 127), and modules.builtin lists neither: unknown, never none' -Skip:(-not $script:mdBashFound) {
        $json = MdRunScript -ModinfoExit 127 -Builtin "kernel/drivers/net/hyperv/hv_netvsc.ko`n"
        (ConvertFrom-VmfGuestOutput -RawOutput $json).facts.mellanoxDrivers | Should -Be 'unknown'
    }
}
