#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    # TEST-1: anything this file forgets to mock must fail as a TEST error,
    # not quietly reach real Azure. Placed before the file's own mocks so
    # those still win where they exist.
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    # TEST-SILENT-CARRY-ON-1: Wait-VmfThreadJobStarted, the one way a test
    # fails on a thread job that did not start; and the bounded child process
    # of the nested run below.
    . (Join-Path $PSScriptRoot '_LimitWatch.ps1')
    . (Join-Path $PSScriptRoot '_BoundedProcess.ps1')

    # Az cmdlets are not installed in CI; define global stubs so Pester can mock them.
    function Global:Get-AzVM { param($ResourceGroupName, $Name, [switch]$Status) throw 'stub' }
    function Global:Stop-AzVM { param($ResourceGroupName, $Name, [switch]$Force) throw 'stub' }
    function Global:Get-AzDisk { param($ResourceGroupName, $DiskName) throw 'stub' }
    function Global:Update-AzDisk { throw 'stub' }
    function Global:Get-AzComputeResourceSku { param($Location) throw 'stub' }
    function Global:Get-AzCapacityReservation { param($ResourceGroupName, $ReservationGroupName, $Name) throw 'stub' }
    function Global:Update-AzVM { param($ResourceGroupName, $VM, $CapacityReservationGroupId) throw 'stub' }
    function Global:Invoke-AzRestMethod { param($Method, $Path, $Payload) throw 'stub' }
    function Global:Remove-AzCapacityReservation { param($ResourceGroupName, $ReservationGroupName, $Name) throw 'stub' }
    function Global:Remove-AzCapacityReservationGroup { param($ResourceGroupName, $Name) throw 'stub' }
    # KERNEL-UPDATE-EDGES-1: Run Command takes -AsJob, as the real cmdlet does.
    # A stand-in only where there is no Az.Compute cmdlet (CI) or an earlier
    # file left a stand-in without -AsJob; that one is put back after.
    $script:runCommandBefore = Get-Command Invoke-AzVMRunCommand -ErrorAction SilentlyContinue
    $script:addedRunCommandStub = -not $script:runCommandBefore -or
        ($script:runCommandBefore.CommandType -eq 'Function' -and -not $script:runCommandBefore.Parameters.ContainsKey('AsJob'))
    if ($script:addedRunCommandStub) {
        function Global:Invoke-AzVMRunCommand { param($ResourceGroupName, $VMName, $CommandId, $ScriptString, $Parameter, [switch]$AsJob) throw 'stub' }
    }
    # TEST-AZURE-GUARD-1: the guard comes AFTER the stand-ins above, so its mocks and this file's own take the same shape.
    Block-VmfAzureCalls -TestFile $PSCommandPath
    # ODCR-SUB-1: capacity calls pin themselves to a subscription context.
    Mock -ModuleName VmMigrationFactory Get-VmfAzContextForSubscription { [pscustomobject]@{ Name = 'test-ctx' } }
}

AfterAll {
    Remove-Item -Path 'function:\Get-AzVM', 'function:\Stop-AzVM', 'function:\Get-AzDisk',
        'function:\Update-AzDisk', 'function:\Get-AzComputeResourceSku',
        'function:\Get-AzCapacityReservation', 'function:\Remove-AzCapacityReservation',
        'function:\Remove-AzCapacityReservationGroup', 'function:\Update-AzVM',
        'function:\Invoke-AzRestMethod' -ErrorAction SilentlyContinue
    if ($script:addedRunCommandStub) {
        Remove-Item -Path 'function:\Invoke-AzVMRunCommand' -ErrorAction SilentlyContinue
        if ($script:runCommandBefore -and $script:runCommandBefore.CommandType -eq 'Function') {
            Set-Item -Path 'function:\global:Invoke-AzVMRunCommand' -Value $script:runCommandBefore.ScriptBlock
        }
    }
}

Describe 'azureops Az-cmdlet parameter contract' {
    # REH-1 found Remove-AzCapacityReservation -Force failing at runtime: mocks
    # accept ANY parameters, so a misspelled/nonexistent Az parameter survives
    # unit tests and dies on real Azure. This test validates every literal
    # -Parameter used on an Az* call in azureops against the INSTALLED module
    # metadata. Skips per-cmdlet when Az isn't installed (CI has only stubs -
    # the contract bites on dev machines, where lab drills run).
    It 'every Az* call in azureops uses only parameters the installed cmdlet exposes' {
        $azureopsDir = Join-Path $PSScriptRoot '..' '..' 'src' 'VmMigrationFactory' 'Private' 'azureops'
        $violations = [System.Collections.Generic.List[string]]::new()
        $checked = 0
        foreach ($file in Get-ChildItem $azureopsDir -Filter '*.ps1') {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
            $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
                Where-Object { $_.GetCommandName() -match '^\w+-Az[A-Z]' }
            foreach ($call in $calls) {
                $name = $call.GetCommandName()
                $cmd = Get-Command $name -ErrorAction SilentlyContinue
                if (-not $cmd -or $cmd.CommandType -eq 'Function') { continue }   # Az absent or stubbed
                $checked++
                $params = $call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] }
                foreach ($p in $params) {
                    # exact or unambiguous-prefix match, PowerShell binding semantics
                    $paramMatches = @($cmd.Parameters.Keys | Where-Object { $_ -like "$($p.ParameterName)*" })
                    if ($paramMatches.Count -eq 0) {
                        $violations.Add("$($file.Name):$($p.Extent.StartLineNumber) $name -$($p.ParameterName)")
                    }
                }
            }
        }
        if ($checked -eq 0) { Set-ItResult -Skipped -Because 'Az modules not installed (CI)' }
        $violations -join '; ' | Should -BeNullOrEmpty
    }
}

Describe 'module error semantics (REH-1: preference inheritance breaks at module boundaries)' {
    # The rehearsal recorded a claim as RELEASED although the Azure delete
    # 409'd: the caller's $ErrorActionPreference = 'Stop' does NOT cross the
    # module boundary, so the Az cmdlet's non-terminating error printed and
    # execution continued to the success bookkeeping. The module must pin
    # Stop in its own session state - a failed Az call is never a success.
    It 'module session state runs with ErrorActionPreference Stop' {
        InModuleScope VmMigrationFactory { $ErrorActionPreference } | Should -Be 'Stop'
    }

    It 'a NON-terminating error from a callee terminates module execution' {
        # Simulates the real Az-cmdlet shape: a callee that WRITES an error
        # (non-terminating) instead of throwing. Under the module's pinned
        # Stop preference this must terminate, never fall through to the
        # code after the call (the success bookkeeping in the real bug).
        InModuleScope VmMigrationFactory {
            function Test-VmfEapProbe {
                [CmdletBinding()] param()
                Write-Error 'simulated 409: still referenced'
                'reached-after-error'
            }
            { Test-VmfEapProbe } | Should -Throw '*still referenced*'
        }
    }
}

Describe 'Set-VmfVmCapacityReservationGroup (REH-1: disassociation must actually take effect)' {
    # Hand-building CapacityReservationProfile($null) is dropped by the ARM
    # serializer: Update-AzVM returned OK and the VM stayed associated. The
    # function must use Update-AzVM -CapacityReservationGroupId (both
    # directions) and VERIFY the resulting association state.
    BeforeEach {
        $script:vmAssoc = '/s/rg/p/crg/g1'   # simulated current association
        Mock -ModuleName VmMigrationFactory Get-AzVM {
            [pscustomobject]@{
                Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm1'
                CapacityReservation = if ($script:vmAssoc) {
                    [pscustomobject]@{ CapacityReservationGroup = [pscustomobject]@{ Id = $script:vmAssoc } }
                } else { $null }
            }
        }
        Mock -ModuleName VmMigrationFactory Clear-VmfDiskPerfProperties { $Vm }
    }

    It 'disassociates via a raw PATCH carrying an explicit JSON null, and verifies' {
        Mock -ModuleName VmMigrationFactory Invoke-AzRestMethod {
            $script:vmAssoc = $null   # honest fake: applies the change
            [pscustomobject]@{ StatusCode = 200; Content = '' }
        }
        Mock -ModuleName VmMigrationFactory Update-AzVM { throw 'must not be used for disassociation' }
        InModuleScope VmMigrationFactory {
            Set-VmfVmCapacityReservationGroup -ResourceGroupName 'rg' -Name 'vm1' -GroupId $null
        }
        Should -Invoke -ModuleName VmMigrationFactory Invoke-AzRestMethod -Times 1 -Exactly `
            -ParameterFilter { $Method -eq 'PATCH' -and $Payload -match '"capacityReservationGroup":\{"id":null\}' }
    }

    It 'throws when the association state does not change (silent-serializer guard)' {
        Mock -ModuleName VmMigrationFactory Invoke-AzRestMethod {
            [pscustomobject]@{ StatusCode = 200; Content = '' }   # 200 but nothing applied - the REH-1 lie
        }
        InModuleScope VmMigrationFactory {
            { Set-VmfVmCapacityReservationGroup -ResourceGroupName 'rg' -Name 'vm1' -GroupId $null } |
                Should -Throw '*did not take effect*'
        }
    }

    It 'associates to a group id and verifies' {
        $script:vmAssoc = $null
        Mock -ModuleName VmMigrationFactory Update-AzVM {
            $script:vmAssoc = $CapacityReservationGroupId
            [pscustomobject]@{ StatusCode = 'OK' }
        }
        InModuleScope VmMigrationFactory {
            Set-VmfVmCapacityReservationGroup -ResourceGroupName 'rg' -Name 'vm1' -GroupId '/s/rg/p/crg/g2'
        }
        Should -Invoke -ModuleName VmMigrationFactory Update-AzVM -Times 1 -Exactly `
            -ParameterFilter { $CapacityReservationGroupId -eq '/s/rg/p/crg/g2' }
    }
}

Describe 'Remove-VmfCapacityReservation (REH-1: disassociation is eventually consistent)' {
    # The wave rehearsal hit a 409 "still referenced by VM" deleting a
    # reservation immediately after the disassociation PATCHes returned:
    # the reference clears asynchronously. Delete must wait until the
    # reservation reports zero VM references.
    It 'polls until the reservation is unreferenced, THEN deletes' {
        $script:polls = 0
        Mock -ModuleName VmMigrationFactory Get-AzCapacityReservation {
            if ($Name) {
                $script:polls++
                [pscustomobject]@{
                    Name = $Name
                    VirtualMachinesAssociated = if ($script:polls -lt 3) { @(@{ Id = '/vm1' }) } else { @() }
                }
            }
            else { @() }   # group-level listing after delete: empty -> group removed
        }
        Mock -ModuleName VmMigrationFactory Remove-AzCapacityReservation { }
        Mock -ModuleName VmMigrationFactory Remove-AzCapacityReservationGroup { }

        InModuleScope VmMigrationFactory {
            Remove-VmfCapacityReservation -ResourceGroupName 'rg' -GroupName 'g' -ReservationName 'r' -SubscriptionId '00000000-0000-0000-0000-000000000000' -PollSeconds 0
        }
        $script:polls | Should -BeGreaterOrEqual 3
        Should -Invoke -ModuleName VmMigrationFactory Remove-AzCapacityReservation -Times 1 -Exactly
    }

    It 'throws when references never clear within the timeout' {
        Mock -ModuleName VmMigrationFactory Get-AzCapacityReservation {
            [pscustomobject]@{ Name = 'r'; VirtualMachinesAssociated = @(@{ Id = '/vm1' }) }
        }
        Mock -ModuleName VmMigrationFactory Remove-AzCapacityReservation { }
        InModuleScope VmMigrationFactory {
            { Remove-VmfCapacityReservation -ResourceGroupName 'rg' -GroupName 'g' -ReservationName 'r' -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -PollSeconds 0 -UnreferencedTimeoutSeconds 0 } | Should -Throw '*still referenced*'
        }
        Should -Invoke -ModuleName VmMigrationFactory Remove-AzCapacityReservation -Times 0 -Exactly
    }
}

Describe 'Get-VmfCapacityReservationGroupVmIds (RESERVATION-JOIN-RACE-1: Release reads the machines from Azure)' {
    # SAFETY-2 (tests/lab/Invoke-SafetyDrill.ps1) measured that
    # Get-AzCapacityReservation gives VirtualMachinesAssociated empty, so the
    # read is the group's REST GET, in the shape ARM answers.
    # RESERVATION-GROUP-READ-1: the GET has NO $expand. The read first sent
    # $expand=virtualMachinesAssociated, and ARM refused it every time with
    # HTTP 400 "The request URL is not valid" (lab, 2026-11-26): the Learn page
    # of Capacity Reservation Groups - Get (api-version 2024-07-01) lists
    # instanceView as the only $expand value. The plain GET (az capacity
    # reservation group show) named the machines in the group on the same lab.
    # This test pinned the refused address before, so it is rewritten to the
    # address Azure answers.
    BeforeAll {
        $script:groupId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-app/providers/Microsoft.Compute/capacityReservationGroups/g1'
        $script:vmA = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/RG-A/providers/Microsoft.Compute/virtualMachines/vm1'
        $script:vmB = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.Compute/virtualMachines/vm2'
    }

    It 'gives the id of each machine in the group, from the plain GET with no $expand' {
        $body = @{ name = 'g1'; id = $script:groupId; location = 'centralus'
            properties = @{ capacityReservations = @(@{ id = "$($script:groupId)/capacityReservations/d2s_v6" })
                            virtualMachinesAssociated = @(@{ id = $script:vmA }, @{ id = $script:vmB }) } } | ConvertTo-Json -Depth 8
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest { [pscustomobject]@{ StatusCode = 200; Content = $body } }
        $ids = InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g }
        @($ids) | Should -Be @($script:vmA, $script:vmB)
        Should -Invoke -ModuleName VmMigrationFactory Invoke-VmfArmRequest -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'GET' -and $Path -eq ($script:groupId + '?api-version=2024-07-01')
        }
    }

    It 'sends no $expand value that the Learn page does not list for this GET (instanceView is the only one)' {
        $script:sentPath = $null
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest {
            $script:sentPath = $Path
            [pscustomobject]@{ StatusCode = 200; Content = '{"name":"g1","properties":{}}' }
        }
        $null = InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g }
        $query = ($script:sentPath -split '\?', 2)[1]
        $expand = @($query -split '&' | Where-Object { $_ -like '$expand=*' } | ForEach-Object { $_.Substring(8) })
        @($expand | Where-Object { $_ -ne 'instanceView' }) | Should -BeNullOrEmpty
    }

    It 'gives none when the group holds no machine and ARM leaves the property out - never 1' {
        $body = @{ name = 'g1'; id = $script:groupId; properties = @{ capacityReservations = @() } } | ConvertTo-Json -Depth 8
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest { [pscustomobject]@{ StatusCode = 200; Content = $body } }
        $ids = InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g }
        @($ids).Count | Should -Be 0
    }

    It 'counts only entries with an id' {
        $body = '{"name":"g1","properties":{"virtualMachinesAssociated":[null,{},{"id":""},{"id":"' + $script:vmB + '"}]}}'
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest { [pscustomobject]@{ StatusCode = 200; Content = $body } }
        $ids = InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g }
        @($ids) | Should -Be @($script:vmB)
    }

    It 'gives none only when Azure says the group is not there' {
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest {
            [pscustomobject]@{ StatusCode = 404; Content = '{"error":{"code":"ResourceNotFound","message":"The Resource was not found."}}' }
        }
        $ids = InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g }
        @($ids).Count | Should -Be 0
    }

    It 'throws on any other answer: a failed read is never "no machines"' {
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest {
            [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"no"}}' }
        }
        { InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g } } |
            Should -Throw '*HTTP 403*'
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest {
            [pscustomobject]@{ StatusCode = 404; Content = '{"error":{"code":"InvalidApiVersionParameter","message":"no"}}' }
        }
        { InModuleScope VmMigrationFactory -Parameters @{ g = $script:groupId } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g } } |
            Should -Throw '*HTTP 404*'
    }

    It 'refuses an id that is not a whole capacity reservation group id, and asks Azure nothing' {
        Mock -ModuleName VmMigrationFactory Invoke-VmfArmRequest { throw 'must not be called' }
        { InModuleScope VmMigrationFactory -Parameters @{ g = "$($script:groupId)/capacityReservations/d2s_v6" } { param($g) Get-VmfCapacityReservationGroupVmIds -GroupId $g } } |
            Should -Throw '*capacity reservation group*'
        Should -Invoke -ModuleName VmMigrationFactory Invoke-VmfArmRequest -Times 0 -Exactly
    }
}
Describe 'Invoke-VmfAzOperation' {

    It 'returns the operation result on first success' {
        InModuleScope VmMigrationFactory {
            Invoke-VmfAzOperation -Name 'test' -Operation { 42 } | Should -Be 42
        }
    }

    It 'retries transient (429) failures then succeeds' {
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            $result = Invoke-VmfAzOperation -Name 'test' -BaseDelayMs 1 -Operation {
                $script:calls++
                if ($script:calls -lt 3) { throw 'Response status code 429 (TooManyRequests)' }
                'done'
            }
            $result | Should -Be 'done'
            $script:calls | Should -Be 3
        }
    }

    It 'does NOT retry non-transient errors' {
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            {
                Invoke-VmfAzOperation -Name 'test' -BaseDelayMs 1 -Operation {
                    $script:calls++
                    throw 'AuthorizationFailed: does not have permission'
                }
            } | Should -Throw '*AuthorizationFailed*'
            $script:calls | Should -Be 1
        }
    }

    It 'gives up after MaxAttempts on persistent throttling' {
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            {
                Invoke-VmfAzOperation -Name 'test' -MaxAttempts 3 -BaseDelayMs 1 -Operation {
                    $script:calls++
                    throw 'throttled: Response status code 429'
                }
            } | Should -Throw '*429*'
            $script:calls | Should -Be 3
        }
    }

    # S3-7 live finding: a state that runs several 60s guest commands renews
    # its lease only between STATES, so the watchdog falsely reaped a healthy
    # worker mid-GUEST_PREP. Every ARM call flows through this wrapper, so the
    # wrapper is where in-step lease renewal lives.
    It 'invokes the module heartbeat hook before each operation (S3-7)' {
        InModuleScope VmMigrationFactory {
            $script:beats = 0
            $script:VmfOpHeartbeat = { $script:beats++ }
            try {
                Invoke-VmfAzOperation -Name 'test' -Operation { 'x' } | Out-Null
                Invoke-VmfAzOperation -Name 'test' -Operation { 'y' } | Out-Null
                $script:beats | Should -Be 2
            }
            finally { $script:VmfOpHeartbeat = $null }
        }
    }

    It 'a lost lease thrown by the heartbeat hook aborts immediately - never retried as transient (S3-7)' {
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            $script:VmfOpHeartbeat = { throw "Lease for 'vm' is held by 'worker-2', not 'worker-1' - abandon this VM." }
            try {
                {
                    Invoke-VmfAzOperation -Name 'test' -BaseDelayMs 1 -Operation { $script:calls++; 'x' }
                } | Should -Throw '*abandon this VM*'
                $script:calls | Should -Be 0
            }
            finally { $script:VmfOpHeartbeat = $null }
        }
    }

    It 'logs ok/retry/fail events when RunPath is provided' {
        InModuleScope VmMigrationFactory {
            $rp = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-aztest-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            New-Item -ItemType Directory -Path $rp -Force | Out-Null
            try {
                $script:calls = 0
                Invoke-VmfAzOperation -Name 'op' -RunPath $rp -VmId 'vm1' -BaseDelayMs 1 -Operation {
                    $script:calls++
                    if ($script:calls -lt 2) { throw '429 throttled' }
                    'ok'
                } | Out-Null
                $events = Read-VmfEvents -RunPath $rp
                @($events | Where-Object outcome -eq 'retry').Count | Should -Be 1
                @($events | Where-Object outcome -eq 'ok').Count | Should -Be 1
            }
            finally { Remove-Item $rp -Recurse -Force }
        }
    }

    # STEP-LOG-1 (review): the "ok" line was inside the operation's try. A line
    # that could not be written landed in the catch, which read a store error
    # that looks transient (503, a timeout) as Azure's - and ran the operation,
    # which had already succeeded, AGAIN.
    It 'STEP-LOG-1: the "ok" line cannot be written - the operation that succeeded is not run again, and its result comes back' {
        Mock -ModuleName VmMigrationFactory Write-Warning { }
        Mock -ModuleName VmMigrationFactory Write-VmfEvent -ParameterFilter { $Outcome -eq 'ok' } { throw 'The remote server returned an error: (503) Server Unavailable.' }
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            $result = Invoke-VmfAzOperation -Name 'resize' -RunPath (Join-Path ([System.IO.Path]::GetTempPath()) 'vmf-no-store') -VmId 'vm1' -BaseDelayMs 1 -Operation {
                $script:calls++
                'resized'
            }
            $result | Should -Be 'resized'
            $script:calls | Should -Be 1 -Because 'the resize was done; a line that was not written is not a reason to resize again'
        }
        Should -Invoke -ModuleName VmMigrationFactory Write-Warning -ParameterFilter { $Message -match 'azureops:resize ok' } -Times 1 -Exactly
    }

    It 'STEP-LOG-1: the "fail" line cannot be written - the Azure error is the one that comes back' {
        Mock -ModuleName VmMigrationFactory Write-Warning { }
        Mock -ModuleName VmMigrationFactory Write-VmfEvent -ParameterFilter { $Outcome -eq 'fail' } { throw 'The store did not answer.' }
        InModuleScope VmMigrationFactory {
            { Invoke-VmfAzOperation -Name 'resize' -RunPath (Join-Path ([System.IO.Path]::GetTempPath()) 'vmf-no-store') -VmId 'vm1' -BaseDelayMs 1 -Operation {
                    throw 'AuthorizationFailed: does not have permission'
                } } | Should -Throw '*AuthorizationFailed*'
        }
    }

    It 'STEP-LOG-1 (second review): the "retry" line cannot be written - the retry still runs and the result comes back' {
        Mock -ModuleName VmMigrationFactory Write-Warning { }
        Mock -ModuleName VmMigrationFactory Write-VmfEvent -ParameterFilter { $Outcome -eq 'retry' } { throw 'The store did not answer.' }
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            $result = Invoke-VmfAzOperation -Name 'resize' -RunPath (Join-Path ([System.IO.Path]::GetTempPath()) 'vmf-no-store') -VmId 'vm1' -BaseDelayMs 1 -Operation {
                $script:calls++
                if ($script:calls -lt 2) { throw 'Response status code 429 (TooManyRequests)' }
                'resized'
            }
            $result | Should -Be 'resized'
            $script:calls | Should -Be 2
        }
        Should -Invoke -ModuleName VmMigrationFactory Write-VmfEvent -ParameterFilter { $Outcome -eq 'retry' } -Times 1 -Exactly
    }

    It 'STEP-LOG-1 (second review): a lost lease at the "ok" line is never read as a transient Azure error - the operation that succeeded is not run again' {
        # The machine's id holds "503"; inside the operation's try the
        # catch read that as transient and ran the operation again.
        Mock -ModuleName VmMigrationFactory Write-VmfEvent -ParameterFilter { $Outcome -eq 'ok' } { throw "Lease for 'vm-503' is held by 'worker-2' - abandon this VM." }
        InModuleScope VmMigrationFactory {
            $script:calls = 0
            { Invoke-VmfAzOperation -Name 'resize' -RunPath (Join-Path ([System.IO.Path]::GetTempPath()) 'vmf-no-store') -VmId 'vm-503' -BaseDelayMs 1 -Operation {
                    $script:calls++
                    'resized'
                } } | Should -Throw '*abandon this VM*'
            $script:calls | Should -Be 1 -Because 'the resize was done; a lost lease stops the worker, it never resizes again'
        }
    }
}

Describe 'Get-VmfVmCapture' {
    It 'captures a full VM config as a JSON-safe structure' {
        InModuleScope VmMigrationFactory {
            $vm = [pscustomobject]@{
                Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm1'
                Name = 'vm1'; Location = 'centralus'
                HardwareProfile = [pscustomobject]@{ VmSize = 'Standard_E8bds_v5' }
                StorageProfile = [pscustomobject]@{
                    DiskControllerType = 'SCSI'
                    OsDisk = [pscustomobject]@{
                        OsType = 'Windows'; Name = 'vm1-os'
                        ManagedDisk = [pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/disks/vm1-os' }
                        DeleteOption = 'Delete'
                    }
                    DataDisks = @(
                        [pscustomobject]@{ Name = 'dd0'; Lun = 0; Caching = 'ReadOnly'; DiskSizeGB = 512
                            ManagedDisk = [pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Compute/disks/dd0'; StorageAccountType = 'PremiumV2_LRS' }
                            DeleteOption = 'Detach' }
                    )
                    ImageReference = [pscustomobject]@{ Publisher = 'MicrosoftWindowsServer'; Offer = 'WindowsServer'; Sku = '2022-datacenter-g2' }
                }
                NetworkProfile = [pscustomobject]@{
                    NetworkInterfaces = @([pscustomobject]@{ Id = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Network/networkInterfaces/nic1'; Primary = $true })
                }
                Zones = @('2'); Tags = @{ env = 'prod' }
                LicenseType = 'Windows_Server'
                AvailabilitySetReference = $null; ProximityPlacementGroup = $null
                Priority = 'Regular'; Identity = $null; AdditionalCapabilities = $null
                DiagnosticsProfile = [pscustomobject]@{
                    BootDiagnostics = [pscustomobject]@{ Enabled = $true; StorageUri = $null }
                }
            }
            $cap = Get-VmfVmCapture -Vm $vm
            $cap.size | Should -Be 'Standard_E8bds_v5'
            $cap.controller | Should -Be 'SCSI'
            $cap.osDisk.name | Should -Be 'vm1-os'
            @($cap.dataDisks).Count | Should -Be 1
            @($cap.dataDisks)[0].lun | Should -Be 0
            # SAFETY-ALL-1: a put-back makes the disk again, and needs its type.
            @($cap.dataDisks)[0].skuName | Should -Be 'PremiumV2_LRS'
            @($cap.nics)[0].primary | Should -BeTrue
            $cap.zones | Should -Be @('2')
            $cap.tags.env | Should -Be 'prod'
            $cap.bootDiagnostics.enabled | Should -BeTrue
            $cap.imageReference.sku | Should -Be '2022-datacenter-g2'
            # survives a JSON round trip (state-doc requirement)
            $rt = $cap | ConvertTo-Json -Depth 12 | ConvertFrom-Json
            $rt.osDisk.managedDiskId | Should -Be $cap.osDisk.managedDiskId
        }
    }
}

Describe 'Stop-VmfVmDeallocated' {
    It 'returns immediately when already deallocated (no Stop-AzVM call)' {
        Mock -ModuleName VmMigrationFactory Get-AzVM {
            [pscustomobject]@{ Statuses = @([pscustomobject]@{ Code = 'PowerState/deallocated' }) }
        }
        Mock -ModuleName VmMigrationFactory Stop-AzVM { throw 'should not be called' }
        InModuleScope VmMigrationFactory {
            { Stop-VmfVmDeallocated -ResourceGroupName 'rg' -Name 'vm1' -TimeoutSeconds 5 -PollIntervalSeconds 1 } |
                Should -Not -Throw
        }
        Should -Invoke -ModuleName VmMigrationFactory Stop-AzVM -Times 0
    }

    It 'stops then polls until deallocated' {
        $script:pollCount = 0
        Mock -ModuleName VmMigrationFactory Get-AzVM {
            $script:pollCount++
            $state = if ($script:pollCount -ge 3) { 'PowerState/deallocated' } else { 'PowerState/running' }
            [pscustomobject]@{ Statuses = @([pscustomobject]@{ Code = $state }) }
        }
        Mock -ModuleName VmMigrationFactory Stop-AzVM { $null }
        InModuleScope VmMigrationFactory {
            { Stop-VmfVmDeallocated -ResourceGroupName 'rg' -Name 'vm1' -TimeoutSeconds 30 -PollIntervalSeconds 0 } |
                Should -Not -Throw
        }
        Should -Invoke -ModuleName VmMigrationFactory Stop-AzVM -Times 1 -Exactly
    }

    It 'throws on timeout' {
        Mock -ModuleName VmMigrationFactory Get-AzVM {
            [pscustomobject]@{ Statuses = @([pscustomobject]@{ Code = 'PowerState/running' }) }
        }
        Mock -ModuleName VmMigrationFactory Stop-AzVM { $null }
        InModuleScope VmMigrationFactory {
            { Stop-VmfVmDeallocated -ResourceGroupName 'rg' -Name 'vm1' -TimeoutSeconds 1 -PollIntervalSeconds 0 } |
                Should -Throw '*did not reach*'
        }
    }
}

Describe 'Set-VmfOsDiskControllerTypes' {
    It 'skips the update when the capability already matches' {
        Mock -ModuleName VmMigrationFactory Get-AzDisk {
            [pscustomobject]@{ SupportedCapabilities = [pscustomobject]@{ DiskControllerTypes = 'SCSI, NVMe' } }
        }
        Mock -ModuleName VmMigrationFactory Update-AzDisk { throw 'should not be called' }
        InModuleScope VmMigrationFactory {
            { Set-VmfOsDiskControllerTypes -DiskResourceGroup 'rg' -DiskName 'd1' -ControllerTypes 'SCSI, NVMe' } |
                Should -Not -Throw
        }
        Should -Invoke -ModuleName VmMigrationFactory Update-AzDisk -Times 0
    }

    It 'updates and verifies provisioning state' {
        Mock -ModuleName VmMigrationFactory Get-AzDisk {
            [pscustomobject]@{ SupportedCapabilities = [pscustomobject]@{ DiskControllerTypes = $null } }
        }
        Mock -ModuleName VmMigrationFactory Update-AzDisk {
            [pscustomobject]@{ ProvisioningState = 'Succeeded' }
        }
        InModuleScope VmMigrationFactory {
            { Set-VmfOsDiskControllerTypes -DiskResourceGroup 'rg' -DiskName 'd1' -ControllerTypes 'SCSI, NVMe' } |
                Should -Not -Throw
        }
        Should -Invoke -ModuleName VmMigrationFactory Update-AzDisk -Times 1 -Exactly
    }

    It 'throws when the update does not succeed' {
        Mock -ModuleName VmMigrationFactory Get-AzDisk {
            [pscustomobject]@{ SupportedCapabilities = [pscustomobject]@{ DiskControllerTypes = $null } }
        }
        Mock -ModuleName VmMigrationFactory Update-AzDisk {
            [pscustomobject]@{ ProvisioningState = 'Failed' }
        }
        InModuleScope VmMigrationFactory {
            { Set-VmfOsDiskControllerTypes -DiskResourceGroup 'rg' -DiskName 'd1' -ControllerTypes 'SCSI, NVMe' } |
                Should -Throw '*provisioning state*'
        }
    }
}

Describe 'Get-VmfSkuCatalog' {
    It 'fetches once per location and caches' {
        Mock -ModuleName VmMigrationFactory Get-AzComputeResourceSku {
            @([pscustomobject]@{ Name = 'Standard_D2s_v6'; ResourceType = 'virtualMachines' })
        }
        InModuleScope VmMigrationFactory {
            $script:VmfSkuCache = $null
            (Get-VmfSkuCatalog -Location 'centralus').Name | Should -Contain 'Standard_D2s_v6'
            Get-VmfSkuCatalog -Location 'centralus' | Out-Null
            Get-VmfSkuCatalog -Location 'CentralUS' | Out-Null   # case-insensitive cache hit
        }
        Should -Invoke -ModuleName VmMigrationFactory Get-AzComputeResourceSku -Times 1 -Exactly
    }

    It '-Refresh bypasses the cache' {
        Mock -ModuleName VmMigrationFactory Get-AzComputeResourceSku {
            @([pscustomobject]@{ Name = 'Standard_D2s_v6'; ResourceType = 'virtualMachines' })
        }
        InModuleScope VmMigrationFactory {
            $script:VmfSkuCache = $null
            Get-VmfSkuCatalog -Location 'eastus2' | Out-Null
            Get-VmfSkuCatalog -Location 'eastus2' -Refresh | Out-Null
        }
        Should -Invoke -ModuleName VmMigrationFactory Get-AzComputeResourceSku -Times 2 -Exactly
    }
}

Describe 'ConvertTo-VmfTagTable (P1-6 regression)' {
    It 'converts a JSON-round-tripped PSCustomObject to Hashtable[string,string]' {
        InModuleScope VmMigrationFactory {
            # exactly what a capture looks like after the state-store round trip
            $roundTripped = (@{ tags = @{ project = 'vmf'; purpose = 'lab' } } | ConvertTo-Json | ConvertFrom-Json).tags
            $roundTripped | Should -BeOfType [pscustomobject]
            $table = ConvertTo-VmfTagTable -Tags $roundTripped
            # MUST be a real generic Dictionary - the VM config Tags property is
            # IDictionary[string,string] and PowerShell won't convert Hashtable to it
            $table.GetType().FullName | Should -Match 'Dictionary`2'
            $table['project'] | Should -Be 'vmf'
            $table['purpose'] | Should -Be 'lab'
            $table.Count | Should -Be 2
            # assignable to the generic interface (what the VM config setter needs)
            { [System.Collections.Generic.IDictionary[string, string]]$i = $table; $i.Count } | Should -Not -Throw
        }
    }
    It 'converts hashtables and handles null' {
        InModuleScope VmMigrationFactory {
            (ConvertTo-VmfTagTable -Tags @{ a = 'b' })['a'] | Should -Be 'b'
            (ConvertTo-VmfTagTable -Tags $null).Count | Should -Be 0
        }
    }
}

# KERNEL-UPDATE-EDGES-1, edge 2: a Run Command is ONE Azure call, and the
# kernel update script can run for as long as Run Command allows: Microsoft's
# Run Command page, Restrictions: "The maximum time a script can run is 90
# minutes." The wave watchdog takes a machine whose lease heartbeat is older
# than 900 seconds (Start-VmfWave -LeaseTimeoutSeconds), so a long script
# with no heartbeat gave the machine to a second worker while the first still
# waited - and the page also says "You can run one script at a time." The
# call now runs as Az's own background job, and the heartbeat ticks while it
# waits, as it does in every other long wait (EVAL-H1).
Describe 'Invoke-VmfRunCommand: the lease is renewed while the guest script runs' {
    BeforeAll {
        # A job that gives a Run Command answer, or throws, when the wait has
        # read its clock (Get-VmfRunCommandElapsedMs) $Reads times; at once
        # with 0. -Never: it never answers, and only a stop or a removal ends it.
        # MAIN-RED-TIMING-1: the job ended after a time on the real clock
        # (2.5 s), so the count of clock reads, which these tests assert, was
        # the count of 40 ms polls that fit in 2.5 s: on a busy CI runner 3
        # where the test needed 9 (main run 49442423148, share 1). The end of
        # the job now comes from the clock the wait reads, so the count is the
        # same on any machine.
        function Global:New-RcJob([int]$Reads = 0, [string]$Message = '{"result":"PASS"}', [string]$Throw, [switch]$Never) {
            $gate = [System.Threading.ManualResetEventSlim]::new($false)
            $j = Start-ThreadJob -ArgumentList $gate, $Message, $Throw -ScriptBlock {
                param($gate, $msg, $err)
                # Short steps, so a stop ends it between two of them. A test
                # that never lets the job end fails at 120 s; it never hangs.
                $guard = [System.Diagnostics.Stopwatch]::StartNew()
                while (-not $gate.Wait(20)) {
                    if ($guard.ElapsedMilliseconds -gt 120000) { throw 'New-RcJob: the test never let this job answer.' }
                }
                if ($err) { throw $err }
                [pscustomobject]@{ Value = @([pscustomobject]@{ Message = $msg }) }
            }
            $global:RcJobs.Add($j)
            # TEST-SILENT-CARRY-ON-1: Step-RcClock counts reads only for a
            # job that runs, so a job that never started gave the wait no
            # answer, and the exact counts below failed with no word of why.
            # A job not started in the limit now fails the test by name. The
            # fault is also kept: this runs inside a stand-in of Azure, whose
            # caller may read the throw as Azure's and send the call again.
            try { $null = Wait-VmfThreadJobStarted -Job $j -LimitMs $global:RcStartLimitMs -What 'The stand-in Run Command job (New-RcJob)' }
            catch { $global:RcHelperFaults.Add($_.Exception.Message); throw }
            $entry = [pscustomobject]@{ Job = $j; Gate = $gate; Reads = $Reads; Count = 0; Never = [bool]$Never }
            $global:RcPending.Add($entry)
            if (-not $Never -and $Reads -le 0) { Complete-RcJob $entry }
            $j
        }
        # Lets the job answer, and waits until it has: the next poll of the
        # wait then finds it finished, so the wait reads the clock no more.
        function Global:Complete-RcJob($Entry) {
            $Entry.Gate.Set()
            # TEST-SILENT-CARRY-ON-1: a job that did not end in the limit
            # fails the test here. Before, the entry was removed all the same,
            # and the next poll read the clock again for a count it did not own.
            if (-not $Entry.Job.Finished.WaitOne([int]$global:RcEndLimitMs)) {
                $msg = 'Complete-RcJob: the stand-in Run Command job did not end in {0} s after the test let it answer: the counts after this are not the counts of the wait.' -f ($global:RcEndLimitMs / 1000)
                $global:RcHelperFaults.Add($msg)
                throw $msg
            }
            $null = $global:RcPending.Remove($Entry)
        }
        # One read of the clock of a wait: it counts for the oldest job that
        # still runs (the waits come one after another), and that job answers
        # at its last read. Each stand-in of Get-VmfRunCommandElapsedMs calls it.
        function Global:Step-RcClock {
            $entry = @($global:RcPending | Where-Object { -not $_.Never -and $_.Job.State -eq 'Running' }) | Select-Object -First 1
            if (-not $entry) { return }
            $entry.Count++
            if ($entry.Count -ge $entry.Reads) { Complete-RcJob $entry }
        }
        # TEST-SILENT-CARRY-ON-1: a job that never starts: a real Job,
        # NotStarted for ever, whose Finished is never set.
        if (-not ('VmfRcStuckJob' -as [type])) {
            Add-Type -TypeDefinition @'
public sealed class VmfRcStuckJob : System.Management.Automation.Job
{
    public VmfRcStuckJob() : base("stuck", "stuck") { }
    public override string StatusMessage { get { return ""; } }
    public override bool HasMoreData { get { return false; } }
    public override string Location { get { return ""; } }
    public override void StopJob() { }
}
'@
        }
        $script:rcLimitAtLoad = InModuleScope VmMigrationFactory { $script:VmfRunCommandAnswerLimitMs }
        $script:rcPollAtLoad = InModuleScope VmMigrationFactory { $script:VmfRunCommandPollMs }
        $script:rcTestFile = Join-Path $PSScriptRoot 'AzureOps.Tests.ps1'
    }
    AfterAll {
        Remove-Item 'function:\New-RcJob', 'function:\Complete-RcJob', 'function:\Step-RcClock' -ErrorAction SilentlyContinue
        Remove-Variable -Scope Global -Name RcStartLimitMs, RcEndLimitMs, RcHelperFaults -ErrorAction SilentlyContinue
    }
    BeforeEach {
        $global:RcJobs = [System.Collections.Generic.List[object]]::new()
        $global:RcPending = [System.Collections.Generic.List[object]]::new()
        # TEST-SILENT-CARRY-ON-1: the limits of the stand-in job, and each
        # fault of New-RcJob or Complete-RcJob, which AfterEach fails on.
        $global:RcStartLimitMs = 30000
        $global:RcEndLimitMs = 30000
        $global:RcHelperFaults = [System.Collections.Generic.List[string]]::new()
        InModuleScope VmMigrationFactory { $script:VmfRunCommandPollMs = 40; $script:VmfRunCommandAnswerLimitMs = 20000; $script:rcBeats = 0 }
        # The real clock of the wait, and each read counts for the job.
        Mock -ModuleName VmMigrationFactory Get-VmfRunCommandElapsedMs { Step-RcClock; $Clock.ElapsedMilliseconds }
    }
    AfterEach {
        InModuleScope VmMigrationFactory {
            $script:VmfRunCommandPollMs = 15000; $script:VmfRunCommandAnswerLimitMs = 5700000; $script:VmfOpHeartbeat = $null
        }
        foreach ($j in $global:RcJobs) { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue }
        # A fault that the wait or its caller caught still fails the test.
        @($global:RcHelperFaults) | Should -BeNullOrEmpty -Because 'the stand-in Run Command job must start, and end when the test lets it'
    }

    It 'the wait outlasts the 90 minutes of Run Command, and the heartbeat ticks well inside the 900-second lease' {
        $script:rcLimitAtLoad | Should -Be 5700000 -Because '95 minutes: Azure ends the script after 90'
        $script:rcPollAtLoad | Should -Be 15000
        $lease = InModuleScope VmMigrationFactory { $script:VmfMachineLeaseTimeoutSeconds }
        ($script:rcPollAtLoad / 1000) | Should -BeLessThan ($lease / 10)
    }

    # MAIN-RED-TIMING-1: the counts below are exact only when the job has
    # ended by the time its last read returns: else the next poll reads the
    # clock again on a busy machine.
    It 'the stand-in job answers at its last read of the clock, and has ended when that read returns' {
        $j = New-RcJob -Reads 2 -Message 'the answer'
        Step-RcClock
        $j.State | Should -Be 'Running' -Because 'one read of two'
        Step-RcClock
        $j.State | Should -Be 'Completed'
        $j.Finished.WaitOne(0) | Should -BeTrue
        (Receive-Job -Job $j).Value[0].Message | Should -Be 'the answer'
        $now = New-RcJob -Message 'at once'
        $now.State | Should -Be 'Completed' -Because 'a job with no reads has answered before the wait starts'
    }

    # TEST-SILENT-CARRY-ON-1: a stand-in job that did not start, or did not
    # end when the test let it, fails the test by name (VmfRcStuckJob, made
    # in BeforeAll, never starts and never ends).
    It 'New-RcJob fails, by name, when its job does not start, and keeps the fault' {
        Mock Start-ThreadJob { [VmfRcStuckJob]::new() }
        $global:RcStartLimitMs = 100
        { New-RcJob -Reads 2 } | Should -Throw '*The stand-in Run Command job (New-RcJob) did not start*'
        $global:RcHelperFaults.Count | Should -Be 1 -Because 'a caller that catches the throw must not hide it'
        $global:RcHelperFaults.Clear()
    }

    # TEST-SILENT-CARRY-ON-1, review of this item: the check in AfterEach
    # had no test of its own (the two tests above clear the faults before
    # it), so its removal failed nothing. This test is there only in the
    # nested run below, which sets VMF_RC_FAULT_PROBE: a fault that the
    # test caught must still fail it, through AfterEach.
    if ($env:VMF_RC_FAULT_PROBE -eq '1') {
        It 'fault probe: a helper fault that the test caught' {
            Mock Start-ThreadJob { [VmfRcStuckJob]::new() }
            $global:RcStartLimitMs = 100
            try { $null = New-RcJob -Reads 2 } catch { $null = $_ }
        }
    }

    It 'a helper fault that the test caught fails the test, through AfterEach' {
        # By version, as the test runner loads it: a module loaded from its
        # .psm1 path has no version, so the version line at the top of this
        # file loaded the newest Pester beside it, and the nested run found
        # no test.
        $pester = [string]((Get-Module Pester | Sort-Object Version -Descending | Select-Object -First 1).Version)
        $file = $script:rcTestFile -replace "'", "''"
        Test-Path -LiteralPath $script:rcTestFile | Should -BeTrue
        $command = @"
`$env:VMF_RC_FAULT_PROBE = '1'
Import-Module Pester -RequiredVersion '$pester'
`$c = New-PesterConfiguration
`$c.Run.Path = '$file'
`$c.Run.PassThru = `$true
`$c.Filter.FullName = '*fault probe*'
`$c.Output.Verbosity = 'None'
`$r = Invoke-Pester -Configuration `$c
[Console]::Out.WriteLine('VMF-PROBE ' + `$r.PassedCount + ' ' + `$r.FailedCount)
foreach (`$t in `$r.Failed) { [Console]::Out.WriteLine('VMF-PROBE-FAIL ' + ((`$t.ErrorRecord | ForEach-Object { `$_.Exception.Message }) -join ' | ')) }
"@
        $run = Invoke-VmfBoundedProcess -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $command) -TimeoutSeconds 300
        $run.TimedOut | Should -BeFalse -Because $run.Text
        $run.Text | Should -Match 'VMF-PROBE 0 1' -Because $run.Text
        $run.Text | Should -Match 'VMF-PROBE-FAIL .*the stand-in Run Command job must start' -Because $run.Text
        $run.Text | Should -Match 'did not start' -Because 'the failure gives the fault'
    }

    It 'Complete-RcJob fails, by name, when the job does not end, and keeps the fault' {
        $entry = [pscustomobject]@{ Job = [VmfRcStuckJob]::new(); Gate = [System.Threading.ManualResetEventSlim]::new($false); Reads = 1; Count = 0; Never = $false }
        $global:RcPending.Add($entry)
        $global:RcEndLimitMs = 100
        { Complete-RcJob $entry } | Should -Throw '*did not end in 0.1 s*'
        $global:RcHelperFaults.Count | Should -Be 1
        $global:RcHelperFaults.Clear()
    }

    It 'sends the call as a job and renews the lease while the script runs, then gives the answer' {
        Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand { New-RcJob -Reads 4 -Message '{"result":"FIXED"}' }
        InModuleScope VmMigrationFactory {
            $script:VmfOpHeartbeat = { $script:rcBeats++ }
            $out = Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo'
            $out | Should -Be '{"result":"FIXED"}'
            $script:rcBeats | Should -Be 4 -Because 'the job answers at the 4th read of the clock, one read in each poll, after the renewal'
        }
        Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly -ParameterFilter { $AsJob }
        @(Get-Job -Id $global:RcJobs[0].Id -ErrorAction SilentlyContinue).Count | Should -Be 0 -Because 'the job is removed'
    }

    It 'a lost lease while the script runs stops the wait at once, and the job is removed' {
        Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand { New-RcJob -Never }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        InModuleScope VmMigrationFactory {
            $script:VmfOpHeartbeat = { throw "Lease for 'vm-a' is held by 'worker-2', not 'worker-1' - abandon this VM." }
            { Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' } |
                Should -Throw '*abandon this VM*'
        }
        $clock.ElapsedMilliseconds | Should -BeLessThan 10000
        @(Get-Job -Id $global:RcJobs[0].Id -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'a script with no answer at the limit is stopped, and the error is not read as temporary (no second run)' {
        Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand { New-RcJob -Never }
        Mock -ModuleName VmMigrationFactory Stop-Job { Microsoft.PowerShell.Core\Stop-Job -Job $Job }
        InModuleScope VmMigrationFactory {
            $script:VmfRunCommandAnswerLimitMs = 300
            $err = $null
            try { Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' } catch { $err = $_ }
            $err | Should -Not -BeNullOrEmpty
            $err.Exception.Message | Should -Match "Run Command on 'vm-a' gave no answer"
            (Get-VmfTransientVerdict -ErrorInfo (Resolve-VmfOperationError -ErrorRecord $err)).Transient | Should -BeFalse
        }
        Should -Invoke -ModuleName VmMigrationFactory Stop-Job -Times 1 -Exactly
        @(Get-Job -Id $global:RcJobs[0].Id -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'an error of the call reaches the caller as it was' {
        Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand { New-RcJob -Reads 0 -Throw 'Conflict: Run command extension execution is in progress.' }
        InModuleScope VmMigrationFactory {
            { Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' } |
                Should -Throw '*Run command extension execution is in progress*'
        }
    }

    # KERNEL-UPDATE-EDGES-1 review: the heartbeat runs INSIDE the operation of
    # Invoke-VmfAzOperation. A store error from it (a 503) was read as an Azure
    # fault, and Run Command was sent AGAIN while the first script still ran in
    # the machine; a lost lease was retried too. These go through the runner
    # the engine uses, not Invoke-VmfRunCommand alone.
    Context 'through Invoke-VmfGuestScriptOnVm and Invoke-VmfAzOperation' {
        BeforeEach {
            $script:grp = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-rcl-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            $script:gvm = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.Compute/virtualMachines/vm-a'
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                Initialize-VmfRun -RunPath $rp -RunId 'rcl' | Out-Null
                New-VmfStateDoc -RunPath $rp -RunId 'rcl' -VmId $id | Out-Null
            }
            Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand {
                New-RcJob -Reads 6 -Message '{"schema":"vmf.guest/2","script":"x","version":"1.0.0","result":"READY","checks":[{"name":"a","status":"INFO"}]}'
            }
        }
        AfterEach { if ($script:grp -and (Test-Path $script:grp)) { [System.IO.Directory]::Delete($script:grp, $true) } }

        It 'a store error from the heartbeat does not end the wait, and Run Command is sent once' {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                # The first renewal in the wait meets a store that does not answer.
                $script:VmfOpHeartbeat = {
                    $script:rcBeats++
                    if ($script:rcBeats -eq 2) { throw 'Response status code does not indicate success: 503 (Service Unavailable). The operation timed out.' }
                }
                $doc = Invoke-VmfGuestScriptOnVm -ScriptName 'mana-check.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp
                $doc.result | Should -Be 'READY'
                $script:rcBeats | Should -Be 7 -Because 'one renewal before the call, and one in each of the 6 polls until the job answered: the wait went on renewing after the store error'
            }
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly
        }

        It 'a lost lease while a changing script runs: no second Run Command and no neutral script' {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $script:VmfOpHeartbeat = {
                    $script:rcBeats++
                    # The retry reads the whole error, inner errors too, and a
                    # lost lease found after a store fault can carry the
                    # fault's 503: the lost lease must win over it. It throws once:
                    # the wrapper must not count on the next renewal to stop a retry.
                    if ($script:rcBeats -eq 2) {
                        throw [System.Exception]::new("Lease for 'vm-a' is held by 'worker-2', not 'worker-1' - abandon this VM.",
                            [System.Net.Http.HttpRequestException]::new('Status: 503 (Service Unavailable)'))
                    }
                }
                { Invoke-VmfGuestScriptOnVm -ScriptName 'kernel-update.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp } |
                    Should -Throw '*abandon this VM*'
            }
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly
        }
    }
    # RUNCOMMAND-PROGRESS-LINE-1: a kernel update ran 26 min 47 s in the lab,
    # and the machine row and the activity said "Preparing 25m ago" and nothing
    # else, which reads as a machine that is stuck. Run Command gives its
    # output only at the end, so the line says only what the product knows:
    # which script it sent and how long ago. One line every 5 minutes, the
    # first at 5. The clock is Get-VmfRunCommandElapsedMs, mocked here: each
    # read is one minute later, up to a cap.
    Context 'a line in the activity every 5 minutes while the script runs' {
        BeforeEach {
            # One count of minutes for each stopwatch: each wait has its own
            # clock. $global:RcTick is the most reads of any one clock.
            $global:RcTick = 0
            $global:RcTicks = @{}
            # MAIN-RED-TIMING-1: the job of a script answers at this read of the
            # clock of its wait, never at a time on the real clock.
            $global:RcReadsToAnswer = 12
            $global:RcClockCap = 630000
            # The limit at its real value: the mocked clock counts minutes.
            InModuleScope VmMigrationFactory { $script:VmfRunCommandAnswerLimitMs = 5700000 }
            Mock -ModuleName VmMigrationFactory Get-VmfRunCommandElapsedMs {
                Step-RcClock
                $k = [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($Clock)
                $global:RcTicks[$k] = 1 + [int]$global:RcTicks[$k]
                $global:RcTick = [math]::Max($global:RcTick, $global:RcTicks[$k])
                [math]::Min($global:RcTicks[$k] * 60000, $global:RcClockCap)
            }
            $script:grp = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-rcp-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            $script:gvm = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-a/providers/Microsoft.Compute/virtualMachines/vm-a'
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                Initialize-VmfRun -RunPath $rp -RunId 'rcp' | Out-Null
                New-VmfStateDoc -RunPath $rp -RunId 'rcp' -VmId $id | Out-Null
            }
            # The neutral script after a changing script (RUNCMD-REPLAY-1)
            # answers at once, so its wait writes no line.
            Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand {
                $reads = if ($ScriptString -match 'neutral-mark') { 0 } else { $global:RcReadsToAnswer }
                New-RcJob -Reads $reads -Message '{"schema":"vmf.guest/2","script":"x","version":"1.0.0","result":"READY","checks":[{"name":"a","status":"INFO"}]}'
            }
            function Global:Get-RcWaitLines([string]$RunPath) {
                @(InModuleScope VmMigrationFactory -Parameters @{ rp = $RunPath } { param($rp) Read-VmfEvents -RunPath $rp -Step 'guestWait' })
            }
        }
        AfterEach {
            if ($script:grp -and (Test-Path $script:grp)) { [System.IO.Directory]::Delete($script:grp, $true) }
            Remove-Item 'function:\Get-RcWaitLines' -ErrorAction SilentlyContinue
        }

        It 'the line comes every 5 minutes: 300000 ms' {
            InModuleScope VmMigrationFactory { $script:VmfRunCommandProgressMs } | Should -Be 300000
        }

        It 'a kernel update past 10 minutes gives exactly 2 lines, at 5 and 10 minutes, that name the kernel update' {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $doc = Invoke-VmfGuestScriptOnVm -ScriptName 'kernel-update.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp
                $doc.result | Should -Be 'READY'
            }
            $lines = Get-RcWaitLines $script:grp
            $lines.Count | Should -Be 2
            $lines[0].detail | Should -BeExactly 'The product sent the kernel update to the machine 5 minutes ago. It waits for the result from Run Command.'
            $lines[1].detail | Should -BeExactly 'The product sent the kernel update to the machine 10 minutes ago. It waits for the result from Run Command.'
            foreach ($l in $lines) {
                $l.outcome | Should -Be 'info'
                $l.vmId | Should -Be $script:gvm
            }
            $global:RcTick | Should -Be $global:RcReadsToAnswer -Because 'the job answers at the 12th read of the clock: past 10.5 minutes, where it stays, so no third line came'
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly -ParameterFilter { $ScriptString -match 'kernel' -and $ScriptString -notmatch 'neutral-mark' }
        }

        # Review: a poll that comes late (the clock jumps from 4 to 16 minutes)
        # writes one line with the real minutes, and the next line is at the
        # next 5-minute mark after it (20), not one line for each mark missed.
        It 'a clock that jumps from 4 to 16 minutes gives one line at 16, and the next at 20' {
            Mock -ModuleName VmMigrationFactory Get-VmfRunCommandElapsedMs {
                Step-RcClock
                $k = [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($Clock)
                $global:RcTicks[$k] = 1 + [int]$global:RcTicks[$k]
                $global:RcTick = [math]::Max($global:RcTick, $global:RcTicks[$k])
                $n = $global:RcTicks[$k]
                if ($n -le 2) { 240000 } elseif ($n -le 6) { 960000 } else { 1200000 }
            }
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $null = Invoke-VmfGuestScriptOnVm -ScriptName 'mana-check.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp
            }
            $lines = Get-RcWaitLines $script:grp
            $global:RcTick | Should -Be $global:RcReadsToAnswer -Because 'the job answers at the 12th read: the wait read the clock past the jump to 20 minutes'
            @($lines | ForEach-Object { $_.detail }) | Should -Be @(
                'The product sent a script to the machine 16 minutes ago. It waits for the result from Run Command.',
                'The product sent a script to the machine 20 minutes ago. It waits for the result from Run Command.')
        }

        It 'each script with an operator name gets its own words' {
            InModuleScope VmMigrationFactory {
                $named = @{
                    'kernel-update.sh'  = 'the kernel update'
                    'Set-NvmeReady.ps1' = 'the NVMe preparation of the operating system'
                    'nvme-fix.sh'       = 'the NVMe preparation of the operating system'
                }
                @($script:VmfGuestScriptPurpose.Keys).Count | Should -Be $named.Count
                foreach ($s in $named.Keys) {
                    (Get-VmfGuestWaitLine -ScriptName $s -Kind elapsed -Value 5).Detail |
                        Should -BeExactly "The product sent $($named[$s]) to the machine 5 minutes ago. It waits for the result from Run Command." -Because $s
                    (Get-VmfGuestWaitLine -ScriptName $s -Kind renewFailed -Value 'x').Detail |
                        Should -BeExactly "The product could not renew the hold of the worker on this machine. It tries again while it waits for the result of $($named[$s]). The run store said: x" -Because $s
                }
                # Each name is a script the manifest lists, so a renamed script cannot lose its words.
                foreach ($s in $named.Keys) { (Get-VmfGuestScript -Name $s).Name | Should -Be $s }
            }
        }

        It 'a script with no operator name gets the fixed sentence' {
            $global:RcClockCap = 330000
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $null = Invoke-VmfGuestScriptOnVm -ScriptName 'mana-check.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp
            }
            $lines = Get-RcWaitLines $script:grp
            $lines.Count | Should -Be 1
            $lines[0].detail | Should -BeExactly 'The product sent a script to the machine 5 minutes ago. It waits for the result from Run Command.'
        }

        It 'no line before 5 minutes' {
            $global:RcClockCap = 299999
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $null = Invoke-VmfGuestScriptOnVm -ScriptName 'kernel-update.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp
            }
            (Get-RcWaitLines $script:grp).Count | Should -Be 0
            $global:RcTick | Should -Be $global:RcReadsToAnswer -Because 'the wait read the clock until the job answered, past 5 minutes'
        }

        It 'the clock that writes the lines is the clock of the 95-minute limit' {
            $global:RcClockCap = 5700000
            Mock -ModuleName VmMigrationFactory Get-VmfRunCommandElapsedMs { 5700000 }
            Mock -ModuleName VmMigrationFactory Stop-Job { Microsoft.PowerShell.Core\Stop-Job -Job $Job }
            InModuleScope VmMigrationFactory {
                { Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' } |
                    Should -Throw "*Run Command on 'vm-a' gave no answer*"
            }
        }

        # KERNEL-UPDATE-EDGES-1 review note: a renewal error that is not a lost
        # lease did not end the wait, and was written nowhere. Now one line
        # says so when a streak of failures starts, and one when the renewal
        # works again - never one for each 15-second poll.
        It 'a renewal that fails gives one line for each streak of failures, and one line when it works again' {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $script:VmfOpHeartbeat = {
                    $script:rcBeats++
                    if ($script:rcBeats -in 2, 3, 4, 7) { throw 'Response status code does not indicate success: 503 (Service Unavailable).' }
                }
                $doc = Invoke-VmfGuestScriptOnVm -ScriptName 'kernel-update.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp
                $doc.result | Should -Be 'READY'
                $script:rcBeats | Should -Be 14 -Because 'one renewal before each of the two calls, and one in each of the 12 polls of the kernel update'
            }
            $all = Get-RcWaitLines $script:grp
            $failed = @($all | Where-Object { $_.outcome -eq 'warn' })
            $back = @($all | Where-Object { $_.outcome -eq 'info' -and $_.detail -match 'renewed' })
            $failed.Count | Should -Be 2 -Because 'two streaks: polls 2 to 4, and poll 7'
            $failed[0].detail | Should -BeExactly ('The product could not renew the hold of the worker on this machine. ' +
                'It tries again while it waits for the result of the kernel update. The run store said: Response status code does not indicate success: 503 (Service Unavailable).')
            $back.Count | Should -Be 2
            $back[0].detail | Should -BeExactly 'The product renewed the hold of the worker on this machine again, after 3 renewals that failed.'
            $back[1].detail | Should -BeExactly 'The product renewed the hold of the worker on this machine again, after 1 renewal that failed.'
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly -ParameterFilter { $ScriptString -match 'kernel' -and $ScriptString -notmatch 'neutral-mark' }
        }

        It 'a lost lease still ends the wait at once, with no line about a renewal' {
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                # The renewal before the call works; the first one in the wait finds the lease lost.
                $script:VmfOpHeartbeat = {
                    $script:rcBeats++
                    if ($script:rcBeats -ge 2) { throw "Lease for 'vm-a' is held by 'worker-2', not 'worker-1' - abandon this VM." }
                }
                { Invoke-VmfGuestScriptOnVm -ScriptName 'kernel-update.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp } |
                    Should -Throw '*abandon this VM*'
            }
            @(Get-RcWaitLines $script:grp | Where-Object { $_.outcome -eq 'warn' }).Count | Should -Be 0
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly
        }

        It 'an error of the caller''s line does not end the wait, and a lost lease from it does' {
            InModuleScope VmMigrationFactory {
                $script:rcCalls = 0
                $out = Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' `
                    -OnWait { param($Kind, $Value) $script:rcCalls++; throw 'Response status code does not indicate success: 503 (Service Unavailable).' }
                $out | Should -Match '"READY"'
                $script:rcCalls | Should -Be 2 -Because 'the lines at 5 and 10 minutes were both asked for'
                # Review: output of the caller never becomes the answer.
                $out = Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' `
                    -OnWait { param($Kind, $Value) 'output of the caller' }
                $out | Should -BeExactly '{"schema":"vmf.guest/2","script":"x","version":"1.0.0","result":"READY","checks":[{"name":"a","status":"INFO"}]}'                # The wait itself gives one object, the answer: Invoke-VmfRunCommand
                # above reads .Value through member enumeration, which hides an
                # extra object.
                $got = @(Wait-VmfRunCommandAnswer -Answer (New-RcJob -Reads $global:RcReadsToAnswer -Message 'the answer') -Name 'vm-a' `
                    -OnWait { param($Kind, $Value) 'output of the caller' })
                $got.Count | Should -Be 1
                $got[0].Value[0].Message | Should -BeExactly 'the answer'

                { Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' `
                    -OnWait { param($Kind, $Value) throw "Lease for 'vm-a' is held by 'worker-2', not 'worker-1' - abandon this VM." } } |
                    Should -Throw '*abandon this VM*'
            }
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 3 -Exactly
        }

        It 'a line that cannot be written does not end the wait, and Run Command is sent once' {
            Mock -ModuleName VmMigrationFactory Write-VmfEvent { throw 'Response status code does not indicate success: 503 (Service Unavailable).' } -ParameterFilter { $Step -eq 'guestWait' }
            InModuleScope VmMigrationFactory -Parameters @{ rp = $script:grp; id = $script:gvm } {
                param($rp, $id)
                $doc = Invoke-VmfGuestScriptOnVm -ScriptName 'kernel-update.sh' -ResourceGroupName 'rg-a' -VmName 'vm-a' -VmId $id -RunPath $rp -WarningAction SilentlyContinue
                $doc.result | Should -Be 'READY'
            }
            Should -Invoke -ModuleName VmMigrationFactory Write-VmfEvent -Times 2 -Exactly -ParameterFilter { $Step -eq 'guestWait' }
            Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly -ParameterFilter { $ScriptString -match 'kernel' -and $ScriptString -notmatch 'neutral-mark' }
        }
    }

    It 'a command with no -AsJob is called as it is' {
        Mock -ModuleName VmMigrationFactory Test-VmfCommandCanRunAsJob { $false }
        Mock -ModuleName VmMigrationFactory Invoke-AzVMRunCommand { [pscustomobject]@{ Value = @([pscustomobject]@{ Message = 'direct' }) } }
        InModuleScope VmMigrationFactory {
            Invoke-VmfRunCommand -ResourceGroupName 'rg-a' -Name 'vm-a' -CommandId RunShellScript -ScriptString 'echo' | Should -Be 'direct'
        }
        Should -Invoke -ModuleName VmMigrationFactory Invoke-AzVMRunCommand -Times 1 -Exactly -ParameterFilter { -not $AsJob }
    }
}
