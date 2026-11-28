#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# PUTBACK-BUSY-WORDS-1: a refusal names the job that holds the machine.
#
# Six engine operations hold a machine the way a restore does: Restore this
# machine, Finish the restore or Finish the rollback, Return to the power
# state, Delete these disks, Delete these disks now and Check the volumes.
# Each took the hold 'restore:<operation id>', so while Delete these disks ran,
# a restore was refused with "A restore of '<machine>' runs now" - a job nobody
# started. The service said "The engine works on this machine now", which named
# no job at all.
#
# Now each job holds the machine under its own kind ('<kind>:<operation id>'),
# every reader still reads each kind as a put-back (never as a wave worker),
# and both refusals name the action:
#   the engine   "The product runs <action> on '<machine>'. ..."
#   the service  the same sentence, for the operation Azure lists.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    Import-Module (Join-Path $script:repoRoot 'src' 'facade' 'FacadeCore' 'FacadeCore.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    . (Join-Path $PSScriptRoot '_CodeOnly.ps1')

    $script:VMID = '/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/virtualMachines/app01'
    $global:PbwVm = $script:VMID
    $script:jobId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/jobs/engine'

    # Each holder kind, the action a person starts it with, and the cmdlet that takes it.
    $script:kinds = [ordered]@{
        restore        = 'Restore this machine'
        finishrestore  = 'Finish the restore'
        finishrollback = 'Finish the rollback'
        powerback      = 'Return to the power state'
        deleteearlier  = 'Delete these disks'
        deletemade     = 'Delete these disks now'
        checkvolumes   = 'Check the volumes'
    }

    # HOLD-KIND-MIXED-DEPLOY-1: the holder of a kind - 'restore:<id>', or 'restore:<kind>:<id>'.
    function Global:PbwH([string]$Kind, [string]$Id) { if ($Kind -eq 'restore') { "restore:$Id" } else { "restore:${Kind}:$Id" } }

    function Script:NewPbwRun {
        $rp = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-pbw-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        InModuleScope VmMigrationFactory -Parameters @{ rp = $rp; vmId = $script:VMID } {
            Initialize-VmfRun -RunPath $rp -RunId 'run-x' | Out-Null
            New-VmfStateDoc -RunPath $rp -RunId 'run-x' -VmId $vmId -Wave 'lab-1' | Out-Null
            $doc = Read-VmfStateDoc -RunPath $rp -VmId $vmId
            $doc.state = 'MIGRATED'
            Write-VmfStateDoc -RunPath $rp -Document $doc
        }
        $global:PbwRun = $rp
        $rp
    }
    function Global:PbwSetLease([string]$Holder, [int]$AgeSeconds = 0) {
        & (Get-Module VmMigrationFactory) { param($rp, $v, $h, $age)
            $when = (Get-Date).ToUniversalTime().AddSeconds(-$age).ToString('o')
            Write-VmfStoreJson -RunPath $rp -RelPath (Get-VmfLeaseRelPath -VmId $v) -Document ([ordered]@{ vmId = $v; workerId = $h; acquiredUtc = $when; heartbeatUtc = $when })
        } $global:PbwRun $global:PbwVm $Holder $AgeSeconds
    }
    function Global:PbwLeaseHolder {
        $l = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfLeaseInfo -RunPath $rp -VmId $v } $global:PbwRun $global:PbwVm
        if ($l) { [string]$l.workerId } else { '' }
    }
    # One engine execution as ARM lists it.
    function Global:PbwExec([string]$Op, [string]$Vm, [string]$Status = 'Running') {
        $envs = @(@{ name = 'VMF_OPERATION'; value = $Op }, @{ name = 'VMF_RUN_ID'; value = 'run-x' }, @{ name = 'VMF_VM_ID'; value = $Vm })
        @{ name = "exec-$Op"; properties = @{ status = $Status; template = @{ containers = @(@{ env = $envs }) } } } |
            ConvertTo-Json -Depth 10 | ConvertFrom-Json
    }
}

AfterAll {
    Remove-Variable PbwRun, PbwVm, PbwExecs -Scope Global -ErrorAction SilentlyContinue
    Remove-Item 'function:\PbwSetLease', 'function:\PbwLeaseHolder', 'function:\PbwExec', 'function:\PbwH' -ErrorAction SilentlyContinue
}

Describe 'PUTBACK-BUSY-WORDS-1: each job holds the machine under its own kind' {
    It 'Get-VmfMachineLeaseHolder takes each kind, and only these' {
        $set = @(InModuleScope VmMigrationFactory { (Get-Command Get-VmfMachineLeaseHolder).Parameters['Kind'].Attributes |
            Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } | ForEach-Object ValidValues })
        @($set | Sort-Object) | Should -Be @($script:kinds.Keys | Sort-Object)
        foreach ($k in $script:kinds.Keys) {
            InModuleScope VmMigrationFactory -Parameters @{ k = $k } { Get-VmfMachineLeaseHolder -Kind $k -CorrelationId 'op-1' } | Should -Be (PbwH $k 'op-1')
        }
    }

    It 'the engine table of actions is the one the set lists' {
        $table = InModuleScope VmMigrationFactory { $script:VmfPutBackHolderActions }
        @($table.Keys) | Should -Be @($script:kinds.Keys)
        foreach ($k in $script:kinds.Keys) { $table[$k] | Should -Be $script:kinds[$k] }
    }

    It 'every kind is a put-back hold, never a wave worker''s: <_>' -ForEach @('restore', 'finishrestore', 'finishrollback', 'powerback', 'deleteearlier', 'deletemade', 'checkvolumes') {
        InModuleScope VmMigrationFactory -Parameters @{ h = (PbwH $_ 'op-1') } { Test-VmfPutBackLeaseHolder -WorkerId $h } | Should -BeTrue
    }

    It 'a wave worker, a removed kind and a kind as a part of a name are not' -ForEach @('run-x-w1', 'rebuild:op-1', 'xpowerback:op-1', 'powerback', 'powerback:op-1', '') {
        InModuleScope VmMigrationFactory -Parameters @{ h = $_ } { Test-VmfPutBackLeaseHolder -WorkerId $h } | Should -BeFalse
    }

    It '<File> takes the machine under the kind <Kind>' -ForEach @(
        @{ File = 'Restore-VmfVm.ps1'; Kind = "'restore'" }
        @{ File = 'Restore-VmfMachinePower.ps1'; Kind = "'powerback'" }
        @{ File = 'Remove-VmfRestoreEarlierDisks.ps1'; Kind = "'deleteearlier'" }
        @{ File = 'Remove-VmfMadeDisks.ps1'; Kind = "'deletemade'" }
        @{ File = 'Invoke-VmfVolumesCheck.ps1'; Kind = "'checkvolumes'" }
        @{ File = 'Complete-VmfDataDiskSwap.ps1'; Kind = '"finish$kind"' }) {
        $code = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'Public' $File)
        $code | Should -Match ([regex]::Escape("Get-VmfMachineLeaseHolder -Kind $Kind "))
    }

    It 'Finish names the kind of the put-back it finishes: restore or rollback' {
        $code = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'Public' 'Complete-VmfDataDiskSwap.ps1')
        # $kind is 'restore' or 'rollback' (from the swap record or the job), set before the hold is taken.
        $code.IndexOf('$kind = if ($sp)') | Should -BeGreaterThan -1
        $code.IndexOf('$kind = if ($sp)') | Should -BeLessThan $code.IndexOf('Get-VmfMachineLeaseHolder')
    }
}

Describe 'PUTBACK-BUSY-WORDS-1: the engine refusal names the job' {
    BeforeEach { Script:NewPbwRun | Out-Null }
    AfterEach {
        InModuleScope VmMigrationFactory { $script:VmfMachineLeaseToken = $null; $script:VmfOpHeartbeat = $null }
        if ($global:PbwRun -and (Test-Path $global:PbwRun)) { Remove-Item $global:PbwRun -Recurse -Force }
    }

    It 'while <Kind> holds the machine, a restore is refused with the name of that action' -ForEach @(
        @{ Kind = 'restore'; Action = 'Restore this machine' }
        @{ Kind = 'finishrestore'; Action = 'Finish the restore' }
        @{ Kind = 'finishrollback'; Action = 'Finish the rollback' }
        @{ Kind = 'powerback'; Action = 'Return to the power state' }
        @{ Kind = 'deleteearlier'; Action = 'Delete these disks' }
        @{ Kind = 'deletemade'; Action = 'Delete these disks now' }
        @{ Kind = 'checkvolumes'; Action = 'Check the volumes' }) {
        PbwSetLease (PbwH $Kind 'op-1')
        $err = $null
        try { InModuleScope VmMigrationFactory -Parameters @{ rp = $global:PbwRun; v = $global:PbwVm } { Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-2' } }
        catch { $err = $_.Exception.Message }
        $err | Should -Be "The product runs $Action on 'app01'. Wait until that job ends, then try again. If that job stopped, try again after 15 minutes."
        PbwLeaseHolder | Should -Be (PbwH $Kind 'op-1') -Because 'a refusal never touches the hold of the other job'
    }

    It 'a job that is not a restore is never called a restore: <_>' -ForEach @('powerback', 'deleteearlier', 'deletemade', 'checkvolumes', 'finishrollback') {
        $w = InModuleScope VmMigrationFactory -Parameters @{ h = (PbwH $_ 'op-1') } { Format-VmfMachineLeaseRefusal -Lease ([pscustomobject]@{ workerId = $h }) -VmName 'app01' }
        $w | Should -Not -Match '(?i)restore'
    }

    It 'the service asks the same refusal before a job starts (Get-VmfMachineLeaseRefusal)' {
        PbwSetLease 'restore:deletemade:op-1'
        InModuleScope VmMigrationFactory -Parameters @{ rp = $global:PbwRun; v = $global:PbwVm } { Get-VmfMachineLeaseRefusal -RunPath $rp -VmId $v } |
            Should -BeLike "The product runs Delete these disks now on 'app01'.*"
    }

    It 'kill-resume: the hold of a <_> whose job died ends by itself, as a restore''s does' -ForEach @('powerback', 'deleteearlier', 'deletemade', 'checkvolumes', 'finishrestore') {
        PbwSetLease (PbwH $_ 'dead') -AgeSeconds 901
        (InModuleScope VmMigrationFactory -Parameters @{ rp = $global:PbwRun; v = $global:PbwVm } { Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-2' 3>$null }).Holder | Should -Be 'restore:op-2'
        PbwLeaseHolder | Should -Be 'restore:op-2'
    }

    It 'kill-resume: a resume of the same <_> takes its own hold over' -ForEach @('powerback', 'deleteearlier', 'deletemade', 'checkvolumes', 'finishrollback') {
        PbwSetLease (PbwH $_ 'op-1') -AgeSeconds 300
        (InModuleScope VmMigrationFactory -Parameters @{ rp = $global:PbwRun; v = $global:PbwVm; h = (PbwH $_ 'op-1') } { Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder $h }).Holder | Should -Be (PbwH $_ 'op-1')
    }
}

Describe 'PUTBACK-BUSY-WORDS-1: every other sentence about a hold names the job' {
    It 'Get-VmfLeaseHolderWords: a restore, the job of another action, a worker' {
        InModuleScope VmMigrationFactory { Get-VmfLeaseHolderWords -Lease ([pscustomobject]@{ workerId = 'restore:op-1' }) } | Should -Be 'held by a restore'
        InModuleScope VmMigrationFactory { Get-VmfLeaseHolderWords -Lease ([pscustomobject]@{ workerId = 'restore:powerback:op-1' }) } | Should -Be 'held by the job of Return to the power state'
        InModuleScope VmMigrationFactory { Get-VmfLeaseHolderWords -Lease ([pscustomobject]@{ workerId = 'restore:deletemade:op-1' }) } | Should -Be 'held by the job of Delete these disks now'
        InModuleScope VmMigrationFactory { Get-VmfLeaseHolderWords -Lease ([pscustomobject]@{ workerId = 'run-x-w1' }) } | Should -Be 'held by a worker'
    }

    It 'the wave watchdog names the action of a hold it removes, and who starts it again: <Kind>' -ForEach @(
        @{ Kind = 'restore'; Action = 'Restore this machine'; Service = $true }
        @{ Kind = 'finishrestore'; Action = 'Finish the restore'; Service = $true }
        @{ Kind = 'finishrollback'; Action = 'Finish the rollback'; Service = $true }
        @{ Kind = 'checkvolumes'; Action = 'Check the volumes'; Service = $true }
        @{ Kind = 'powerback'; Action = 'Return to the power state'; Service = $false }
        @{ Kind = 'deleteearlier'; Action = 'Delete these disks'; Service = $false }
        @{ Kind = 'deletemade'; Action = 'Delete these disks now'; Service = $false }) {
        $w = InModuleScope VmMigrationFactory -Parameters @{ h = (PbwH $Kind 'op-1') } { Get-VmfReapedLeaseWords -Lease ([pscustomobject]@{ workerId = $h; vmId = 'x' }) }
        $w | Should -BeLike "Removed the expired hold of $Action ('$(PbwH $Kind 'op-1')'). That job stopped, and the wave does not resume it.*"
        if ($Service) { $w | Should -Match 'The service starts it again by itself, from the last step it saved\.$' }
        else { $w | Should -Match "You can start $Action again\.$"; $w | Should -Not -Match 'service starts' }
    }

    It 'a wave waits for a put-back of any kind as for a restore, never as for a wave: <_>' -ForEach @('powerback', 'deleteearlier', 'deletemade', 'checkvolumes', 'finishrestore') {
        $hold = InModuleScope VmMigrationFactory -Parameters @{ h = (PbwH $_ 'op-1') } {
            Get-VmfResumeLeaseHold -Plan ([pscustomobject]@{ entries = @() }) -Wave 'w1' -Leases @([pscustomobject]@{ vmId = 'x'; workerId = $h })
        }
        $hold.HoldBy | Should -Be 'restore'
    }

    It 'the pages read every kind as a put-back (help.js machineHold): each holder starts restore:' {
        # HOLD-KIND-MIXED-DEPLOY-1: the pattern of the pages is /^restore:/,
        # and every kind's holder starts with it.
        $js = Get-VmfCodeOnly -Path (Join-Path $script:repoRoot 'src' 'dashboard' 'help.js')
        $js | Should -Match ([regex]::Escape("const putBack = /^restore:/.test(String(lease.workerId ?? ''));"))
        foreach ($k in $script:kinds.Keys) { (PbwH $k 'op-1') | Should -Match '^restore:' }
    }

    It 'the lease contract names each kind' {
        $schema = Get-Content (Join-Path $script:repoRoot 'schemas' 'lease.schema.json') -Raw | ConvertFrom-Json
        foreach ($k in $script:kinds.Keys) { $schema.properties.workerId.description | Should -Match ([regex]::Escape($(if ($k -eq 'restore') { "'restore:<operation id>'" } else { "'restore:${k}:" }))) }
    }
}

Describe 'PUTBACK-BUSY-WORDS-1: the service names the operation Azure lists' {
    BeforeAll {
        $script:op = [pscustomobject]@{ Identity = 'operator@example.com'; Roles = @('Vmf.Operator') }
    }
    BeforeEach {
        $script:store = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-pbw-store-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $script:store | Out-Null
        $global:PbwRun = Join-Path $script:store 'run-x'
        InModuleScope VmMigrationFactory -Parameters @{ rp = $global:PbwRun; vmId = $global:PbwVm } {
            Initialize-VmfRun -RunPath $rp -RunId 'run-x' | Out-Null
            New-VmfStateDoc -RunPath $rp -RunId 'run-x' -VmId $vmId -Wave 'lab-1' | Out-Null
            $doc = Read-VmfStateDoc -RunPath $rp -VmId $vmId
            $doc.state = 'MIGRATED'
            Write-VmfStateDoc -RunPath $rp -Document $doc
        }
        [Environment]::SetEnvironmentVariable('VMF_STORE_PATH', $script:store)
        [Environment]::SetEnvironmentVariable('VMF_ENGINE_JOB_ID', $script:jobId)
        Mock -ModuleName FacadeCore Get-VmfFacadeEngineJob {
            [pscustomobject]@{ properties = [pscustomobject]@{ template = [pscustomobject]@{ containers = @([pscustomobject]@{
                name = 'engine'; image = 'acr/vmf-engine:dev'; resources = [pscustomobject]@{ cpu = 1; memory = '2Gi' }; env = @() }) } } }
        }
        Mock -ModuleName FacadeCore Assert-VmfFacadeNotBeingDeleted { }
        Mock -ModuleName FacadeCore Invoke-AzRestMethod { throw 'reached the engine start' }
        $global:PbwExecs = @()
        Mock -ModuleName VmMigrationFactory Get-VmfArmList -ParameterFilter { $Path -like '*/executions?*' } {
            @{ Ok = $true; Items = @($global:PbwExecs); StatusCode = 200; Content = $null }
        }
    }
    AfterEach {
        if ($script:store -and (Test-Path $script:store)) { Remove-Item $script:store -Recurse -Force }
        [Environment]::SetEnvironmentVariable('VMF_ENGINE_JOB_ID', $null)
        [Environment]::SetEnvironmentVariable('VMF_STORE_PATH', $null)
    }

    It 'refuses a restore while Azure lists <Op> of the machine, and names that action' -ForEach @(
        @{ Op = 'restore'; Action = 'Restore this machine' }
        @{ Op = 'deleteearlier'; Action = 'Delete these disks' }
        @{ Op = 'deletemade'; Action = 'Delete these disks now' }
        @{ Op = 'checkvolumes'; Action = 'Check the volumes' }) {
        $global:PbwExecs = @(PbwExec -Op $Op -Vm $global:PbwVm)
        $err = $null
        try { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation 'restore' -RunId 'run-x' -Note 'n' -VmId $global:PbwVm } catch { $err = $_.Exception.Message }
        $err | Should -Be "400: The product runs $Action on 'app01'. Wait until that job ends, then try again."
    }

    It 'a finish is named by the put-back it finishes, from the machine''s record: <Finishes>' -ForEach @(
        @{ Finishes = 'restore'; Action = 'Finish the restore' }
        @{ Finishes = 'rollback'; Action = 'Finish the rollback' }) {
        InModuleScope VmMigrationFactory -Parameters @{ rp = $global:PbwRun; vmId = $global:PbwVm; f = $Finishes } {
            $doc = Read-VmfStateDoc -RunPath $rp -VmId $vmId
            $doc | Add-Member -NotePropertyName putBackJob -NotePropertyValue ([pscustomobject][ordered]@{
                kind = 'finish'; operationId = 'op-f'; startedBy = 'operator@example.com'; phase = 'started'; resumes = 0
                options = [pscustomobject]@{ finishes = $f } }) -Force
            Write-VmfStateDoc -RunPath $rp -Document $doc
        }
        $global:PbwExecs = @(PbwExec -Op 'finish' -Vm $global:PbwVm)
        $err = $null
        try { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation 'deletemade' -RunId 'run-x' -VmId $global:PbwVm } catch { $err = $_.Exception.Message }
        $err | Should -Be "400: The product runs $Action on 'app01'. Wait until that job ends, then try again."
    }

    It 'a finish with no job record yet is named from the swap record: <Kind>' -ForEach @(
        @{ Kind = 'restore'; Action = 'Finish the restore' }
        @{ Kind = 'rollback'; Action = 'Finish the rollback' }) {
        InModuleScope VmMigrationFactory -Parameters @{ k = $Kind } {
            Get-VmfOperationJobAction -Operation 'finish' -Doc ([pscustomobject]@{ swapPending = [pscustomobject]@{ kind = $k; swaps = @() } })
        } | Should -Be $Action
    }

    It 'a finish whose record cannot say which is named as a finish, and as no restore' {
        $global:PbwExecs = @(PbwExec -Op 'finish' -Vm $global:PbwVm)
        $err = $null
        try { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation 'deletemade' -RunId 'run-x' -VmId $global:PbwVm } catch { $err = $_.Exception.Message }
        $err | Should -Be "400: The product runs Finish the rollback or Finish the restore on 'app01'. Wait until that job ends, then try again."
    }

    It 'a job of another machine, or one that ended, refuses nothing' {
        $global:PbwExecs = @((PbwExec -Op 'deleteearlier' -Vm ($global:PbwVm -replace 'app01$', 'app02')), (PbwExec -Op 'restore' -Vm $global:PbwVm -Status 'Succeeded'))
        { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation 'restore' -RunId 'run-x' -Note 'n' -VmId $global:PbwVm } | Should -Throw 'reached the engine start'
    }

    It 'one listing of the executions answers it: the refusal does not ask Azure again' {
        $global:PbwExecs = @(PbwExec -Op 'checkvolumes' -Vm $global:PbwVm)
        { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation 'restore' -RunId 'run-x' -Note 'n' -VmId $global:PbwVm } | Should -Throw '400: The product runs Check the volumes*'
        Should -Invoke -ModuleName VmMigrationFactory Get-VmfArmList -Times 1 -Exactly -ParameterFilter { $Path -like '*/executions?*' }
    }
}
