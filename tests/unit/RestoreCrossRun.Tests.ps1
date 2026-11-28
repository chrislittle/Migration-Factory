#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# RESTORE-CROSS-RUN-1: a restore in an older migration while a newer one holds
# the machine.
#
# A lease lives UNDER a migration, so it fences the jobs of one migration only
# (RESTORE-ONE-AT-A-TIME-1). Between migrations the fence is the store-wide
# machine claim (RUN-CLAIM-1). A machine migrated in migration A is released at
# the end of A's wave; migration B can then claim it and move it. A's panel
# still offers Restore this machine, Rebuild this machine and Finish, and each
# took only A's lease - so both jobs could stop the machine and change its
# disks at the same time.
#
# Decided 2026-10-23: refuse them while another live migration holds
# the claim - a safety block for a case nobody has seen. Allowed again once
# that migration no longer holds it (released, or its migration is gone). The
# engine refuses before anything changes, and the service before a job starts.
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    Import-Module (Join-Path $script:repoRoot 'src' 'VmMigrationFactory' 'VmMigrationFactory.psd1') -Force
    Import-Module (Join-Path $script:repoRoot 'src' 'facade' 'FacadeCore' 'FacadeCore.psd1') -Force
    . (Join-Path $PSScriptRoot '_AzureGuard.ps1')
    . (Join-Path $PSScriptRoot '_RecordVersion.ps1')
    . (Join-Path $PSScriptRoot '_RecordShape.ps1')
    Block-VmfAzureCalls -TestFile $PSCommandPath
    # RESTORE-PERM-CHECK-1: the permission check of Restore this machine is not under test here (RestorePermCheck.Tests.ps1).
    Mock -ModuleName VmMigrationFactory Get-VmfRestorePermissionStop { $null }
    # OLD-VERSION-READERS-REMOVE-4: every disk made from a copy is read back and its key compared, so the fake Azure answers the read.
    Mock -ModuleName VmMigrationFactory Get-VmfManagedDiskFacts { [pscustomobject]@{ id = $DiskId; encryptionType = 'EncryptionAtRestWithPlatformKey'; diskEncryptionSetId = $null } }

    $script:SUB = '/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute'
    $global:XrVm = "$script:SUB/virtualMachines/app01"

    # One store with two migrations: run-old (the machine's record, its copy)
    # and run-new (a newer migration of the same machine).
    function Global:XrNewStore {
        param([ValidateSet('copy', 'stranded', 'swapLeft')][string]$Shape = 'copy')
        $store = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-xr-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $store | Out-Null
        $global:XrStore = $store
        $global:XrOld = Join-Path $store 'run-old'
        $global:XrNew = Join-Path $store 'run-new'
        & (Get-Module VmMigrationFactory) { param($old, $new, $vmId, $sub, $shape)
            Initialize-VmfRun -RunPath $old -RunId 'run-old' | Out-Null
            Initialize-VmfRun -RunPath $new -RunId 'run-new' | Out-Null
            New-VmfStateDoc -RunPath $old -RunId 'run-old' -VmId $vmId -Wave 'lab-1' | Out-Null
            $doc = Read-VmfStateDoc -RunPath $old -VmId $vmId
            $doc | Add-Member -NotePropertyName safety -NotePropertyValue ([pscustomobject]@{
                snapshotId = "$sub/snapshots/app01-snap"; cloneVmId = $null }) -Force
            $doc.state = 'MIGRATED'
            if ($shape -eq 'stranded') {
                $doc | Add-Member -NotePropertyName captured -NotePropertyValue ([pscustomobject]@{
                    vmConfig = [pscustomobject]@{
                        name = 'app01'; osType = 'Windows'; location = 'centralus'
                        size = 'Standard_D2ds_v4'; controller = 'SCSI'
                        osDisk = [pscustomobject]@{ name = 'app01-osdisk'; managedDiskId = "$sub/disks/app01-osdisk"; deleteOption = 'Delete'; skuName = 'Premium_LRS' }
                        dataDisks = @(); nics = @()
                    } }) -Force
                $doc.state = 'FAILED_NEEDS_ATTENTION'
            }
            if ($shape -eq 'swapLeft') {
                $doc | Add-Member -NotePropertyName swapPending -NotePropertyValue ([pscustomobject]@{ kept = @();
                    kind = 'restore'; leftUtc = '2026-10-23T10:00:00Z'; error = 'OperationNotAllowed: the disk is in use'; usedBy = ''
                    swaps = @([pscustomobject]@{ lun = 0; name = 'app01-data0'; oldDiskId = "$sub/disks/app01-data0"; diskId = "$sub/disks/app01-data0-new"; diskName = 'app01-data0-new'; caching = 'None'; instantAccess = $false })
                    swapped = @() }) -Force
            }
            $null = Add-VmfTestMachineCapture $doc 'app01' "$sub/disks/app01-osdisk"
            $null = Complete-VmfTestCapture $doc
            Write-VmfStateDoc -RunPath $old -Document $doc
            $plan = [ordered]@{ schemaVersion = 1; entries = @([ordered]@{
                schemaVersion = (Get-VmfTestPlanEntryVersion); vmId = $vmId; wave = 'lab-1'; ring = 'lab'
                assessment = [ordered]@{ location = 'centralus' }
                target = [ordered]@{ size = 'Standard_D2s_v6' }; path = 'A'; policy = [ordered]@{} }) }
            Write-VmfStoreJson -RunPath $old -RelPath 'plan.json' -Document $plan -Depth 24
        } $global:XrOld $global:XrNew $global:XrVm $script:SUB $Shape
        $store
    }
    # The newer migration claims the machine, the way its wave's worker does.
    function Global:XrClaim([string]$RunPath, [string]$RunId) {
        $r = & (Get-Module VmMigrationFactory) { param($rp, $v, $id) New-VmfVmClaim -RunPath $rp -VmId $v -RunId $id } $RunPath $global:XrVm $RunId
        if (-not $r.Granted) { throw "the test could not claim the machine: $($r.Detail)" }
    }
    function Global:XrRelease([string]$RunPath, [string]$RunId) {
        $null = & (Get-Module VmMigrationFactory) { param($rp, $v, $id) Remove-VmfVmClaim -RunPath $rp -VmId $v -RunId $id } $RunPath $global:XrVm $RunId
    }
    function Global:XrLeaseHolder {
        $l = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfLeaseInfo -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        if ($l) { [string]$l.workerId } else { '' }
    }
    # RESTORE-CROSS-RUN-2: the machine's claim as it is stored, or $null.
    function Global:XrClaimDoc {
        & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
    }
    # The wave worker of the newer migration, as it looks for its next machine.
    function Global:XrNewWaveTakes {
        $plan = [pscustomobject]@{ entries = @([pscustomobject]@{ vmId = $global:XrVm; wave = 'lab-1'; path = 'A'; assessment = [pscustomobject]@{} }) }
        & (Get-Module VmMigrationFactory) { param($rp, $p) Get-VmfNextWaveVm -RunPath $rp -Plan $p -Wave 'lab-1' -WorkerId 'worker-new-1' } $global:XrNew $plan
    }
    function Global:XrNewLeaseHolder {
        $l = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfLeaseInfo -RunPath $rp -VmId $v } $global:XrNew $global:XrVm
        if ($l) { [string]$l.workerId } else { '' }
    }
    function Global:XrEvents([string]$Step) {
        @(& (Get-Module VmMigrationFactory) { param($rp) @(Read-VmfEvents -RunPath $rp) } $global:XrOld |
            Where-Object { $_.step -eq $Step -and $_.outcome -eq 'start' })
    }

    function Script:MockRestoreOps {
        Mock -ModuleName VmMigrationFactory Get-VmfOsDiskInfo {
            [pscustomobject]@{ name = 'app01-osdisk'; id = '/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/disks/app01-osdisk'
                               resourceGroup = 'rg-lab'; location = 'centralus'; skuName = 'Premium_LRS'; sizeGB = 128 }
        }
        Mock -ModuleName VmMigrationFactory Get-VmfDataDiskInfo { @() }
        Mock -ModuleName VmMigrationFactory New-VmfDiskFromSnapshot {
            "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/disks/$DiskName"
        }
        Mock -ModuleName VmMigrationFactory Set-VmfVmOsDisk { }
        Mock -ModuleName VmMigrationFactory Remove-VmfManagedDisk { }
        Mock -ModuleName VmMigrationFactory Use-VmfSubscriptionContext { 'previous-context' }
        Mock -ModuleName VmMigrationFactory Restore-VmfSubscriptionContext { }
        Mock -ModuleName VmMigrationFactory Stop-VmfVmDeallocated { }
        Mock -ModuleName VmMigrationFactory Start-VmfVm { }
        Mock -ModuleName VmMigrationFactory Wait-VmfVmAgentReady { }
        Mock -ModuleName VmMigrationFactory Get-VmfDeleteBlockingLocks { , @() }
        Mock -ModuleName VmMigrationFactory Get-VmfVmSize { 'Standard_D2s_v6' }
    }
    function Script:MockRebuildOps {
        Mock -ModuleName VmMigrationFactory Use-VmfSubscriptionContext { 'previous-context' }
        Mock -ModuleName VmMigrationFactory Restore-VmfSubscriptionContext { }
        Mock -ModuleName VmMigrationFactory Test-VmfVmExists { $false }
        Mock -ModuleName VmMigrationFactory Start-VmfVm { }
        Mock -ModuleName VmMigrationFactory Wait-VmfVmAgentReady { }
        Mock -ModuleName VmMigrationFactory Get-VmfVmSize { 'Standard_D2ds_v4' }
        Mock -ModuleName VmMigrationFactory Restore-VmfCapturedAcceleratedNetworking { }
        Mock -ModuleName VmMigrationFactory Restore-VmfCapturedDiskTypes { @() }
        Mock -ModuleName VmMigrationFactory Assert-VmfSizeTakesKeptDisks { }
        Mock -ModuleName VmMigrationFactory Get-VmfPutBackRetirementCheck { $null }
    }
    function Script:MockFinishOps {
        Mock -ModuleName VmMigrationFactory Use-VmfSubscriptionContext { 'previous-context' }
        Mock -ModuleName VmMigrationFactory Restore-VmfSubscriptionContext { }
        Mock -ModuleName VmMigrationFactory Get-VmfDataDiskInfo { @() }
        Mock -ModuleName VmMigrationFactory Stop-VmfVmDeallocated { }
        Mock -ModuleName VmMigrationFactory Start-VmfVm { }
    }
    function Script:CleanUp {
        & (Get-Module VmMigrationFactory) { $script:VmfMachineLeaseToken = $null; $script:VmfOpHeartbeat = $null }
        if ($global:XrStore -and (Test-Path $global:XrStore)) { Remove-Item $global:XrStore -Recurse -Force }
    }
}

AfterAll {
    Remove-Variable XrVm, XrStore, XrOld, XrNew -Scope Global -ErrorAction SilentlyContinue
    Remove-Item 'function:\XrNewStore', 'function:\XrClaim', 'function:\XrRelease', 'function:\XrLeaseHolder', 'function:\XrEvents',
        'function:\XrClaimDoc', 'function:\XrNewWaveTakes', 'function:\XrNewLeaseHolder' -ErrorAction SilentlyContinue
    Remove-Variable XrKill -Scope Global -ErrorAction SilentlyContinue
}

Describe 'RESTORE-CROSS-RUN-1: the question - does another live migration hold the machine?' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }

    It 'names the other migration while it holds the machine' {
        XrClaim $global:XrNew 'run-new'
        $why = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        $why | Should -BeLike "The migration 'run-new' holds 'app01' now*one migration at a time*"
        $why | Should -BeLike '*Try again after that migration migrates it, or skips or stops it with no change on it, or after you delete that migration.'
    }

    It 'no refusal when <Case>' -ForEach @(
        @{ Case = 'nothing holds the machine'; Setup = { } }
        @{ Case = 'this migration holds it'; Setup = { XrClaim $global:XrOld 'run-old' } }
        @{ Case = 'the other migration released it (its wave ended)'; Setup = { XrClaim $global:XrNew 'run-new'; XrRelease $global:XrNew 'run-new' } }
        @{ Case = 'the other migration is gone (deleted)'; Setup = { XrClaim $global:XrNew 'run-new'; Remove-Item $global:XrNew -Recurse -Force } }) {
        & $Setup
        $why = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        $why | Should -BeNullOrEmpty
    }

    It 'finds the claim whatever the letter case of the ID' {
        XrClaim $global:XrNew 'run-new'
        $why = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrOld $global:XrVm.ToUpperInvariant()
        $why | Should -BeLike "The migration 'run-new' holds*"
    }

    It 'a claim with no migration path recorded is read as alive: unknown never lets two migrations change one machine' {
        & (Get-Module VmMigrationFactory) { param($rp, $v)
            $scope = Get-VmfClaimScopePath -RunPath $rp
            Write-VmfStoreJson -RunPath $scope -RelPath (Get-VmfClaimRelPath -VmId $v) -Document ([ordered]@{ schemaVersion = 1; vmId = $v; runId = 'run-older-code' })
        } $global:XrOld $global:XrVm
        $why = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        $why | Should -BeLike "The migration 'run-older-code' holds*"
    }

    It 'a migration whose own id cannot be read is not the holder: the claim of another live migration still refuses' {
        XrClaim $global:XrNew 'run-new'
        Remove-Item (Join-Path $global:XrOld 'run.json') -Force
        $why = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        $why | Should -BeLike "The migration 'run-new' holds*"
    }

    It 'the lease is not taken when the claim refuses, so nothing is left to release' {
        XrClaim $global:XrNew 'run-new'
        { & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-1' } $global:XrOld $global:XrVm } |
            Should -Throw "The migration 'run-new' holds 'app01' now*"
        XrLeaseHolder | Should -Be ''
    }
}

Describe 'RESTORE-CROSS-RUN-1: Restore this machine (Restore-VmfVm) in the older migration' {
    BeforeEach { XrNewStore | Out-Null; Script:MockRestoreOps }
    AfterEach { Script:CleanUp }

    It 'is refused before any Azure call and before its start line while a newer migration holds the machine' {
        XrClaim $global:XrNew 'run-new'
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false } |
            Should -Throw "*The migration 'run-new' holds 'app01' now*"
        Should -Invoke -ModuleName VmMigrationFactory Get-VmfOsDiskInfo -Times 0 -Exactly
        Should -Invoke -ModuleName VmMigrationFactory Stop-VmfVmDeallocated -Times 0 -Exactly
        Should -Invoke -ModuleName VmMigrationFactory New-VmfDiskFromSnapshot -Times 0 -Exactly
        (XrEvents 'restore').Count | Should -Be 0 -Because 'with no start line the page never opens a restore'
        XrLeaseHolder | Should -Be ''
        Should -Invoke -ModuleName VmMigrationFactory Restore-VmfSubscriptionContext -Times 1 -Exactly
    }

    It 'runs again once the newer migration released the machine' {
        XrClaim $global:XrNew 'run-new'
        XrRelease $global:XrNew 'run-new'
        $r = Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-2' -Confirm:$false
        $r.RestoredFromSnapshotId | Should -Match 'app01-snap'
        Should -Invoke -ModuleName VmMigrationFactory Stop-VmfVmDeallocated -Times 1 -Exactly
    }

    It 'runs when the migration that held the claim is gone (Test-VmfClaimHolderAlive)' {
        XrClaim $global:XrNew 'run-new'
        Remove-Item $global:XrNew -Recurse -Force
        $r = Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-3' -Confirm:$false
        $r.RestoredFromSnapshotId | Should -Match 'app01-snap'
    }

    It 'runs while its own migration holds the claim' {
        XrClaim $global:XrOld 'run-old'
        $r = Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-4' -Confirm:$false
        $r.RestoredFromSnapshotId | Should -Match 'app01-snap'
    }

    # RESTORE-CROSS-RUN-2 rewrote this test: the restore holds the claim from
    # before its first change, so a newer migration's ordinary claim is refused
    # now (the Describe below). Only a person who takes the claim over on
    # purpose (-Force) can still take the machine in that time - and the fence
    # before the stop still stops the restore then.
    It 'stops before the stop when a newer migration takes the claim over on purpose while the restore made its disks' {
        Mock -ModuleName VmMigrationFactory New-VmfDiskFromSnapshot {
            $r = & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-new' -Force -TakenBy 'operator@example.com' } $global:XrNew $global:XrVm
            if (-not $r.Granted) { throw "the test could not take the claim over: $($r.Detail)" }
            "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/disks/$DiskName"
        }
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-5' -Confirm:$false 3>$null } |
            Should -Throw "*before it changed the machine*The migration 'run-new' holds 'app01' now*"
        Should -Invoke -ModuleName VmMigrationFactory Stop-VmfVmDeallocated -Times 0 -Exactly
        XrLeaseHolder | Should -Be '' -Because 'the refusal releases the restore''s own hold'
        (XrClaimDoc).runId | Should -Be 'run-new' -Because 'the restore gives back only its own claim, never the claim another migration took'
    }
}

# REBUILD-REMOVE-RECOVER-1: removed with Rebuild this machine (Restore-VmfVmShell).

Describe 'RESTORE-CROSS-RUN-1: Finish the restore (Complete-VmfDataDiskSwap) in the older migration' {
    BeforeEach { XrNewStore -Shape swapLeft | Out-Null; Script:MockFinishOps }
    AfterEach { Script:CleanUp }

    It 'is refused before any Azure call and before its start line while a newer migration holds the machine' {
        XrClaim $global:XrNew 'run-new'
        { Complete-VmfDataDiskSwap -RunPath $global:XrOld -VmId $global:XrVm -FinishedBy 'operator@example.com' -CorrelationId 'op-1' -Confirm:$false } |
            Should -Throw "*The migration 'run-new' holds 'app01' now*"
        Should -Invoke -ModuleName VmMigrationFactory Get-VmfDataDiskInfo -Times 0 -Exactly
        Should -Invoke -ModuleName VmMigrationFactory Stop-VmfVmDeallocated -Times 0 -Exactly
        (XrEvents 'finish').Count | Should -Be 0
        XrLeaseHolder | Should -Be ''
    }

    It 'goes past the fence once the newer migration released the machine' {
        XrClaim $global:XrNew 'run-new'
        XrRelease $global:XrNew 'run-new'
        # The mocked machine has no disk on LUN 0, and the disk that waits for
        # it does not exist (RESTORE-EMPTY-LUN-1: Finish attaches only a disk
        # that exists), so Finish refuses on its own rule - after its start
        # line, which proves the fence let it in.
        Mock -ModuleName VmMigrationFactory Get-VmfManagedDiskAttachment { [pscustomobject]@{ Exists = $false; ManagedBy = ''; SourceResourceId = '' } }
        { Complete-VmfDataDiskSwap -RunPath $global:XrOld -VmId $global:XrVm -FinishedBy 'operator@example.com' -CorrelationId 'op-2' -Confirm:$false } |
            Should -Throw '*LUN 0*'
        (XrEvents 'finish').Count | Should -Be 1
        Should -Invoke -ModuleName VmMigrationFactory Get-VmfDataDiskInfo -Times 1 -Exactly
    }
}

Describe 'RESTORE-CROSS-RUN-1: the service refuses before a job starts' {
    BeforeAll {
        $script:op = [pscustomobject]@{ Identity = 'operator@example.com'; Roles = @('Vmf.Operator') }
    }
    BeforeEach {
        XrNewStore | Out-Null
        [Environment]::SetEnvironmentVariable('VMF_STORE_PATH', $global:XrStore)
        [Environment]::SetEnvironmentVariable('VMF_ENGINE_JOB_ID', '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/jobs/engine')
        Mock -ModuleName FacadeCore Get-VmfFacadeEngineJob {
            [pscustomobject]@{ properties = [pscustomobject]@{ template = [pscustomobject]@{ containers = @([pscustomobject]@{
                name = 'engine'; image = 'acr/vmf-engine:dev'; resources = [pscustomobject]@{ cpu = 1; memory = '2Gi' }; env = @() }) } } }
        }
        Mock -ModuleName FacadeCore Assert-VmfFacadeNotBeingDeleted { }
        Mock -ModuleName FacadeCore Test-VmfFacadeEngineRunning { $false }
        Mock -ModuleName FacadeCore Invoke-AzRestMethod { throw 'reached the engine start' }
    }
    AfterEach {
        Script:CleanUp
        [Environment]::SetEnvironmentVariable('VMF_ENGINE_JOB_ID', $null)
        [Environment]::SetEnvironmentVariable('VMF_STORE_PATH', $null)
    }

    It 'refuses a <Operation> in the older migration while a newer one holds the machine, and the dialog names it' -ForEach @(
        @{ Operation = 'restore' }, @{ Operation = 'finish' }) {
        XrClaim $global:XrNew 'run-new'
        { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation $Operation -RunId 'run-old' -Note 'n' -VmId $global:XrVm } |
            Should -Throw "400: The migration 'run-new' holds 'app01' now*"
    }

    It 'lets a <Operation> through once the newer migration no longer holds the machine' -ForEach @(
        @{ Operation = 'restore' }, @{ Operation = 'finish' }) {
        XrClaim $global:XrNew 'run-new'
        XrRelease $global:XrNew 'run-new'
        { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation $Operation -RunId 'run-old' -Note 'n' -VmId $global:XrVm } |
            Should -Throw 'reached the engine start'
    }

    It 'lets a restore through while its own migration holds the machine' {
        XrClaim $global:XrOld 'run-old'
        { Invoke-VmfFacadeStartEngine -Principal $script:op -Operation 'restore' -RunId 'run-old' -Note 'n' -VmId $global:XrVm } |
            Should -Throw 'reached the engine start'
    }
}

# RESTORE-CROSS-RUN-2: a job that changes the machine HOLDS the claim.
#
# RESTORE-CROSS-RUN-1 made a restore ASK the claim, at its start and at its last
# fence before the stop. But a migrated machine's claim was given back when it
# settled, and the restore took only a lease under its own migration, which no
# other migration reads. So in the minutes after that fence - the stop, the
# disk swaps, the start - a wave worker of another migration found the claim
# free, took the machine and moved it (the audit ran this race with the
# product's own code, STORE-4). Now each job that can change the machine takes
# the claim for its migration before its first change, and gives it back when
# it ends, by the record (Remove-VmfPutBackVmClaim).
Describe 'RESTORE-CROSS-RUN-2: the two-migration race the audit ran' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }

    It 'a wave of another migration takes nothing while a restore holds a migrated machine, and takes it after the restore ends' {
        (XrClaimDoc) | Should -BeNullOrEmpty -Because 'migration A gave back its claim when the machine was migrated'
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder (Get-VmfMachineLeaseHolder -Kind 'restore' -CorrelationId 'op-restore-1') } $global:XrOld $global:XrVm
        & (Get-Module VmMigrationFactory) { param($t) Assert-VmfMachineLeaseHeld -Token $t } $token
        $claim = XrClaimDoc
        $claim.runId | Should -Be 'run-old'
        $claim.heldFor | Should -Be 'restore:op-restore-1'

        XrNewWaveTakes | Should -BeNullOrEmpty -Because 'the claim of migration A refuses the worker of migration B'
        XrNewLeaseHolder | Should -Be '' -Because 'B never takes a lease on a machine it could not claim'
        (XrClaimDoc).runId | Should -Be 'run-old'
        $line = @(& (Get-Module VmMigrationFactory) { param($rp) @(Read-VmfEvents -RunPath $rp -Step 'claim') } $global:XrNew)[-1]
        $line.detail | Should -Be "'app01' is part of the migration 'run-old'. Restore this machine of that migration works on the machine now. Try again after Restore this machine ends there. A machine can only be in one migration at a time."

        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
        (XrClaimDoc) | Should -BeNullOrEmpty -Because 'the machine is migrated again, so the restore gives the claim back'
        XrNewWaveTakes | Should -Not -BeNullOrEmpty
        (XrClaimDoc).runId | Should -Be 'run-new'
    }

    It 'the start check and Choose the machines of the other migration name the machine as held while the restore holds it' {
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder (Get-VmfMachineLeaseHolder -Kind 'restore' -CorrelationId 'op-1') } $global:XrOld $global:XrVm
        $gate = & (Get-Module VmMigrationFactory) { param($rp, $v) Test-VmfVmClaims -RunPath $rp -Entries @([pscustomobject]@{ vmId = $v }) -RunId 'run-new' } $global:XrNew $global:XrVm
        $gate.Pass | Should -BeFalse
        $gate.Detail | Should -BeLike "*app01 (in 'run-old', held by Restore this machine)*"
        $held = @(& (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfHeldMachines -RunPath $rp -VmIds @($v) -RunId 'run-new' } $global:XrNew $global:XrVm)
        $held.Count | Should -Be 1
        $held[0].heldBy | Should -Be 'run-old'
        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Test-VmfVmClaims -RunPath $rp -Entries @([pscustomobject]@{ vmId = $v }) -RunId 'run-new' } $global:XrNew $global:XrVm).Pass | Should -BeTrue
    }
}

Describe 'RESTORE-CROSS-RUN-2: which jobs hold the claim (one table, a decision for each kind)' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }

    It 'every kind of job that holds a machine the way a restore does has a decision' {
        $m = Get-Module VmMigrationFactory
        $kinds = @(& $m { @($script:VmfPutBackHolderActions.Keys) })
        $table = & $m { $script:VmfPutBackClaimKinds }
        $kinds.Count | Should -BeGreaterThan 0
        foreach ($k in $kinds) { $table.Contains($k) | Should -BeTrue -Because "the kind '$k' needs a decision" }
        @($table.Keys).Count | Should -Be $kinds.Count
    }

    It 'a job of the kind <Kind> takes the claim: <Takes>' -ForEach @(
        @{ Kind = 'restore'; Takes = $true }
        @{ Kind = 'finishrestore'; Takes = $true }
        @{ Kind = 'finishrollback'; Takes = $true }
        @{ Kind = 'powerback'; Takes = $true }
        @{ Kind = 'checkvolumes'; Takes = $true }
        @{ Kind = 'deleteearlier'; Takes = $false }
        @{ Kind = 'deletemade'; Takes = $false }) {
        $holder = & (Get-Module VmMigrationFactory) { param($k) Get-VmfMachineLeaseHolder -Kind $k -CorrelationId 'op-1' } $Kind
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v, $h) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder $h } $global:XrOld $global:XrVm $holder
        if ($Takes) { (XrClaimDoc).heldFor | Should -Be $holder } else { (XrClaimDoc) | Should -BeNullOrEmpty }
        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
        (XrClaimDoc) | Should -BeNullOrEmpty
    }
}

Describe 'RESTORE-CROSS-RUN-2: the claim is taken after the lease, and refused cleanly' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }

    It 'a claim another migration takes between the first check and the claim refuses the job, and its new lease goes' {
        XrClaim $global:XrNew 'run-new'
        # The first check, before the lease, saw a free machine.
        Mock -ModuleName VmMigrationFactory Get-VmfOtherRunClaimRefusal { $null }
        { & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-1' } $global:XrOld $global:XrVm } |
            Should -Throw "*'app01' is already part of the run 'run-new'*"
        XrLeaseHolder | Should -Be ''
        (XrClaimDoc).runId | Should -Be 'run-new'
    }

    It 'a migration whose own id cannot be read takes no claim and no lease' {
        Remove-Item (Join-Path $global:XrOld 'run.json') -Force
        { & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-1' } $global:XrOld $global:XrVm } |
            Should -Throw "*The id of this migration could not be read, so the product did not take 'app01'*"
        XrLeaseHolder | Should -Be ''
        (XrClaimDoc) | Should -BeNullOrEmpty
    }

    It 'the last fence takes the claim again when it went missing' {
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-1' } $global:XrOld $global:XrVm
        XrRelease $global:XrOld 'run-old'
        (XrClaimDoc) | Should -BeNullOrEmpty
        & (Get-Module VmMigrationFactory) { param($t) Assert-VmfMachineLeaseHeld -Token $t } $token
        (XrClaimDoc).heldFor | Should -Be 'restore:op-1'
        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
    }

    It 'the last fence refuses when another migration took the claim over on purpose' {
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:op-1' } $global:XrOld $global:XrVm
        $null = & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-new' -Force -TakenBy 'operator@example.com' } $global:XrNew $global:XrVm
        { & (Get-Module VmMigrationFactory) { param($t) Assert-VmfMachineLeaseHeld -Token $t } $token } | Should -Throw "The migration 'run-new' holds 'app01' now*"
        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
        (XrClaimDoc).runId | Should -Be 'run-new'
    }
}

Describe 'RESTORE-CROSS-RUN-2: Restore this machine holds the claim for its whole change window' {
    BeforeEach { XrNewStore | Out-Null; Script:MockRestoreOps }
    AfterEach { Script:CleanUp }

    It 'holds it from before the first disk it makes, through the stop, the swap and the start, and gives it back at the end' {
        $global:XrSeen = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName VmMigrationFactory New-VmfDiskFromSnapshot {
            $global:XrSeen.Add("make:$((XrClaimDoc).heldFor)")
            "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/disks/$DiskName"
        }
        Mock -ModuleName VmMigrationFactory Stop-VmfVmDeallocated { $global:XrSeen.Add("stop:$([bool](XrNewWaveTakes))") }
        Mock -ModuleName VmMigrationFactory Set-VmfVmOsDisk { $global:XrSeen.Add("swap:$([bool](XrNewWaveTakes))") }
        Mock -ModuleName VmMigrationFactory Start-VmfVm { $global:XrSeen.Add("start:$((XrClaimDoc).runId)") }
        $r = Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false
        $r.RestoredFromSnapshotId | Should -Match 'app01-snap'
        @($global:XrSeen | Where-Object { $_ -like 'make:*' })[0] | Should -Be 'make:restore:op-1'
        $global:XrSeen | Should -Contain 'stop:False'
        $global:XrSeen | Should -Contain 'swap:False'
        $global:XrSeen | Should -Contain 'start:run-old'
        XrNewLeaseHolder | Should -Be ''
        (XrClaimDoc) | Should -BeNullOrEmpty -Because 'the machine is migrated and restored, so the restore gives its claim back'
        XrNewWaveTakes | Should -Not -BeNullOrEmpty
        Remove-Variable XrSeen -Scope Global
    }

    It 'gives the claim back when it stops before it changed the machine' {
        Mock -ModuleName VmMigrationFactory New-VmfDiskFromSnapshot { throw 'OperationNotAllowed: the disk create was refused' }
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false } | Should -Throw '*before it changed the machine*'
        (XrClaimDoc) | Should -BeNullOrEmpty
        XrLeaseHolder | Should -Be ''
    }

    It 'gives the claim back when Azure refuses the OS disk swap and the machine runs again on its disk' {
        Mock -ModuleName VmMigrationFactory Set-VmfVmOsDisk { throw 'OperationNotAllowed: the swap was refused' }
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false 3>$null } | Should -Throw '*The restore did not complete*'
        (XrClaimDoc) | Should -BeNullOrEmpty
    }

    It 'a restore that stops part way and keeps the safety copies keeps the claim, and the next restore that finishes gives it back (RESTORE-STRANDED-CLAIM-1)' {
        # An earlier restore of the migrated machine left it stopped on disks
        # from two moments (held). This restore stops part way too.
        & (Get-Module VmMigrationFactory) { param($rp, $v)
            $d = Read-VmfStateDoc -RunPath $rp -VmId $v
            $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject][ordered]@{
                    kind = 'restore'; operationId = 'op-0'; startedUtc = '2026-11-25T10:00:00Z'; startedBy = 'operator@example.com'; note = ''
                    options = [pscustomobject]@{ from = 'prepared'; diskNaming = 'preserve'; acceptPreserveRisk = $true; snapshotId = $null }
                    stamp = '202611251000'; phase = 'osSwapped'; phaseUtc = '2026-11-25T10:05:00Z'; resumes = 0; before = $null
                    powerAtStart = 'PowerState/running'
                    ended = [pscustomobject]@{ utc = '2026-11-25T10:06:00Z'; outcome = 'fail'; why = 'Azure refused the OS disk under the old name.' }
                    held = [pscustomobject]@{ operationId = 'op-0'; sinceUtc = '2026-11-25T10:06:00Z'; why = 'Azure refused the OS disk under the old name.' } })
            Write-VmfStateDoc -RunPath $rp -Document $d } $global:XrOld $global:XrVm
        Mock -ModuleName VmMigrationFactory Set-VmfVmOsDisk { throw 'OperationNotAllowed: the swap was refused' }
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false 3>$null } | Should -Throw '*left stopped*'
        (XrClaimDoc).runId | Should -Be 'run-old' -Because 'the machine is part way, and another migration would take its first copy of it'
        XrNewWaveTakes | Should -BeNullOrEmpty
        $why = & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrNew $global:XrVm
        # Review of RESTORE-CROSS-RUN-2: the restore has ended, so the words
        # never say to wait for it - the record keeps the claim, and the
        # machine is restored in that migration first.
        $why | Should -Be "The migration 'run-old' holds 'app01' now, and a machine can be in one migration at a time. That migration keeps the machine, because the machine is not as it was before. Restore the machine in the migration 'run-old' first."
        # The end-of-wave pass, a timer and Stop this migration keep it too.
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfSettledVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm).Released | Should -Not -BeTrue
        (XrClaimDoc).runId | Should -Be 'run-old'

        Mock -ModuleName VmMigrationFactory Set-VmfVmOsDisk { }
        Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-2' -Confirm:$false 3>$null | Out-Null
        (XrClaimDoc) | Should -BeNullOrEmpty
        XrNewWaveTakes | Should -Not -BeNullOrEmpty
    }

    It 'a restore of a machine another migration holds is refused before any change, and takes no claim' {
        XrClaim $global:XrNew 'run-new'
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false } | Should -Throw "*The migration 'run-new' holds 'app01' now*"
        Should -Invoke -ModuleName VmMigrationFactory New-VmfDiskFromSnapshot -Times 0 -Exactly
        (XrClaimDoc).runId | Should -Be 'run-new'
        (XrClaimDoc).heldFor | Should -BeNullOrEmpty
    }

    It 'a restore is never refused by its own migration''s claim, and a failed machine keeps the claim of its wave' {
        & (Get-Module VmMigrationFactory) { param($rp, $v)
            $d = Read-VmfStateDoc -RunPath $rp -VmId $v; $d.state = 'FAILED_ROLLED_BACK'; Write-VmfStateDoc -RunPath $rp -Document $d } $global:XrOld $global:XrVm
        XrClaim $global:XrOld 'run-old'
        $r = Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-1' -Confirm:$false
        $r.RestoredFromSnapshotId | Should -Match 'app01-snap'
        (XrClaimDoc).runId | Should -Be 'run-old' -Because 'a machine that failed stays part of its migration, as before'
        (XrClaimDoc).heldFor | Should -BeNullOrEmpty
    }
}

Describe 'RESTORE-CROSS-RUN-2: a restore whose job is killed keeps the claim, and its resume gives it back (rule 4)' {
    BeforeEach {
        XrNewStore | Out-Null; Script:MockRestoreOps
        $global:XrKill = $true
        # The job dies at the stop: no catch and no finally runs.
        Mock -ModuleName VmMigrationFactory Stop-VmfVmDeallocated { if ($global:XrKill) { throw 'the engine job was killed' } }
        Mock -ModuleName VmMigrationFactory Close-VmfPutBackJob -ParameterFilter { $global:XrKill } { }
        Mock -ModuleName VmMigrationFactory Exit-VmfMachineLease -ParameterFilter { $global:XrKill } { }
    }
    AfterEach { $global:XrKill = $false; Script:CleanUp }

    It 'another migration is refused while the job is dead, Stop this migration keeps the claim, and the resume ends with the claim given back' {
        { Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-k' -Confirm:$false 3>$null } | Should -Throw '*killed*'
        # A new process: nothing of the dead job is left in memory.
        & (Get-Module VmMigrationFactory) { $script:VmfMachineLeaseToken = $null; $script:VmfOpHeartbeat = $null }
        $global:XrKill = $false
        (XrClaimDoc).heldFor | Should -Be 'restore:op-k'
        XrNewWaveTakes | Should -BeNullOrEmpty
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfSettledVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm).Released | Should -Not -BeTrue
        Stop-VmfRun -RunPath $global:XrOld -Reason 'closing' -StoppedBy 'operator@example.com' -Force -Confirm:$false | Out-Null
        (XrClaimDoc).runId | Should -Be 'run-old' -Because 'the restore has not ended: the machine can be part way'
        XrNewWaveTakes | Should -BeNullOrEmpty

        $r = Restore-VmfVm -RunPath $global:XrOld -VmId $global:XrVm -CorrelationId 'op-k' -Resume -Confirm:$false 3>$null
        $r.RestoredFromSnapshotId | Should -Match 'app01-snap'
        (XrClaimDoc) | Should -BeNullOrEmpty
        XrNewWaveTakes | Should -Not -BeNullOrEmpty
    }
}

Describe 'RESTORE-CROSS-RUN-2: what a job that held the machine gives back when it ends (Remove-VmfPutBackVmClaim)' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }
    BeforeAll {
        function script:XrSet([string]$State, [scriptblock]$Change = { }) {
            & (Get-Module VmMigrationFactory) { param($rp, $v, $s, $c)
                $d = Read-VmfStateDoc -RunPath $rp -VmId $v; $d.state = $s; & $c $d; Write-VmfStateDoc -RunPath $rp -Document $d } $global:XrOld $global:XrVm $State $Change
        }
        function script:XrClaimFor([string]$RunPath, [string]$RunId, [string]$HeldFor) {
            $r = & (Get-Module VmMigrationFactory) { param($rp, $v, $id, $h)
                if ($h) { New-VmfVmClaim -RunPath $rp -VmId $v -RunId $id -HeldFor $h } else { New-VmfVmClaim -RunPath $rp -VmId $v -RunId $id } } $RunPath $global:XrVm $RunId $HeldFor
            if (-not $r.Granted) { throw $r.Detail }
        }
        function script:XrGiveBack {
            & (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfPutBackVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        }
    }

    It '<Case>: given back <Released>' -ForEach @(
        @{ Case = 'a migrated machine whose claim the job took'; State = 'MIGRATED'; HeldFor = 'restore:op-1'; Released = $true }
        @{ Case = 'a migrated machine whose wave claim was not given back yet'; State = 'MIGRATED'; HeldFor = ''; Released = $true }
        @{ Case = 'a machine left out whose claim the job took'; State = 'SKIPPED'; HeldFor = 'restore:powerback:op-1'; Released = $true }
        @{ Case = 'a rolled back machine whose claim the job took (its migration had given it back)'; State = 'FAILED_ROLLED_BACK'; HeldFor = 'restore:op-1'; Released = $true }
        @{ Case = 'a rolled back machine that its wave still holds'; State = 'FAILED_ROLLED_BACK'; HeldFor = ''; Released = $false }
        @{ Case = 'a machine that waits for a decision, held by its wave'; State = 'NEEDS_DECISION'; HeldFor = ''; Released = $false }
        @{ Case = 'a claim held for a wave worker'; State = 'FAILED_ROLLED_BACK'; HeldFor = 'worker-1'; Released = $false }) {
        XrSet $State
        XrClaimFor $global:XrOld 'run-old' $HeldFor
        $null = XrGiveBack
        if ($Released) { (XrClaimDoc) | Should -BeNullOrEmpty } else { (XrClaimDoc).runId | Should -Be 'run-old' }
    }

    It 'keeps the claim of a migrated machine while <Case>' -ForEach @(
        @{ Case = 'a restore has not ended (its job stopped)'; Change = { param($d) $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; operationId = 'op-1'; phase = 'stopped' }) } }
        @{ Case = 'a restore left it part way (held)'; Change = { param($d) $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; operationId = 'op-1'; phase = 'osSwapped'; ended = [pscustomobject]@{ outcome = 'fail' }; held = [pscustomobject]@{ operationId = 'op-1' } }) } }
        @{ Case = 'the service gave up on a restore'; Change = { param($d) $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; operationId = 'op-1'; phase = 'stopped'; ended = [pscustomobject]@{ outcome = 'fail'; reason = 'gaveUp' } }) } }
        @{ Case = 'a data disk swap is left'; Change = { param($d) $d | Add-Member -NotePropertyName swapPending -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; swaps = @() }) } }) {
        XrSet 'MIGRATED' $Change
        XrClaimFor $global:XrOld 'run-old' 'restore:op-1'
        $null = XrGiveBack
        (XrClaimDoc).runId | Should -Be 'run-old'
    }

    It 'a restore that ended with an answer and left nothing part way gives the claim back' {
        XrSet 'MIGRATED' { param($d) $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; operationId = 'op-1'; phase = 'made'; ended = [pscustomobject]@{ outcome = 'fail' } }) }
        XrClaimFor $global:XrOld 'run-old' 'restore:op-1'
        $null = XrGiveBack
        (XrClaimDoc) | Should -BeNullOrEmpty
    }

    It 'never gives back the claim of another migration' {
        XrSet 'MIGRATED'
        XrClaimFor $global:XrNew 'run-new' 'restore:op-9'
        $null = XrGiveBack
        (XrClaimDoc).runId | Should -Be 'run-new'
    }
}

Describe 'RESTORE-CROSS-RUN-2: the other releases keep a claim a live job holds' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }

    It 'the settled-claim release (the end of a wave, a timer) keeps it while a power return holds the machine' {
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder (Get-VmfMachineLeaseHolder -Kind 'powerback' -CorrelationId 'op-1') } $global:XrOld $global:XrVm
        $r = & (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfSettledVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        $r.Released | Should -BeFalse
        $r.Detail | Should -Be 'a job of this migration works on the machine now, so this migration keeps it until that job ends'
        (XrClaimDoc).runId | Should -Be 'run-old'
        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
        (XrClaimDoc) | Should -BeNullOrEmpty
    }

    It 'the settled-claim release still gives back a migrated machine whose wave worker hold is all that is left' {
        XrClaim $global:XrOld 'run-old'
        $null = & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfLease -RunPath $rp -VmId $v -WorkerId 'worker-1' } $global:XrOld $global:XrVm
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfSettledVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm).Released | Should -BeTrue
    }
}

# Review of RESTORE-CROSS-RUN-2 (fix round): heldFor can outlive the job that
# wrote it. The words, the claim gates and a wave all read what holds the
# machine NOW, from the holder's own run.
Describe 'RESTORE-CROSS-RUN-2 review: the words say what holds the machine now' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }
    BeforeAll {
        function script:XrHeldClaim([string]$HeldFor) {
            $r = & (Get-Module VmMigrationFactory) { param($rp, $v, $h) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor $h } $global:XrOld $global:XrVm $HeldFor
            if (-not $r.Granted) { throw $r.Detail }
        }
        function script:XrSetDoc([scriptblock]$Change) {
            & (Get-Module VmMigrationFactory) { param($rp, $v, $c) $d = Read-VmfStateDoc -RunPath $rp -VmId $v; & $c $d; Write-VmfStateDoc -RunPath $rp -Document $d } $global:XrOld $global:XrVm $Change
        }
        function script:XrWhy { & (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrNew $global:XrVm }
    }

    It 'a restore whose job stopped part way: the service starts it again, so wait until it ends' {
        XrSetDoc { param($d) $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; operationId = 'op-1'; phase = 'stopped' }) }
        XrHeldClaim 'restore:op-1'
        XrWhy | Should -Be "The migration 'run-old' holds 'app01' now, and a machine can be in one migration at a time. The job of Restore this machine in that migration stopped part way, and the service starts it again. Try again after Restore this machine ends there."
        XrNewWaveTakes | Should -BeNullOrEmpty
    }

    It 'a power return that holds the machine now: wait until it ends' {
        $token = & (Get-Module VmMigrationFactory) { param($rp, $v) Enter-VmfMachineLease -RunPath $rp -VmId $v -Holder 'restore:powerback:op-1' } $global:XrOld $global:XrVm
        XrWhy | Should -BeLike '*Return to the power state of that migration works on the machine now. Try again after Return to the power state ends there.'
        & (Get-Module VmMigrationFactory) { param($t) Exit-VmfMachineLease -Token $t } $token
    }
}

Describe 'RESTORE-CROSS-RUN-2 review: a claim a put-back job is done with frees the machine' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }
    BeforeAll {
        function script:XrHeldClaim([string]$HeldFor) {
            $r = & (Get-Module VmMigrationFactory) { param($rp, $v, $h) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor $h } $global:XrOld $global:XrVm $HeldFor
            if (-not $r.Granted) { throw $r.Detail }
        }
        function script:XrSetDoc([scriptblock]$Change) {
            & (Get-Module VmMigrationFactory) { param($rp, $v, $c) $d = Read-VmfStateDoc -RunPath $rp -VmId $v; & $c $d; Write-VmfStateDoc -RunPath $rp -Document $d } $global:XrOld $global:XrVm $Change
        }
        function script:XrOldLease([string]$Holder, [int]$AgeSeconds) {
            & (Get-Module VmMigrationFactory) { param($rp, $v, $h, $age)
                $when = (Get-Date).ToUniversalTime().AddSeconds(-$age).ToString('o')
                Write-VmfStoreJson -RunPath $rp -RelPath (Get-VmfLeaseRelPath -VmId $v) -Document ([ordered]@{ schemaVersion = 1; vmId = $v; workerId = $h; acquiredUtc = $when; heartbeatUtc = $when }) } $global:XrOld $global:XrVm $Holder $AgeSeconds
        }
        function script:XrNewTakes { & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-new' } $global:XrNew $global:XrVm }
    }

    It 'a job that stopped before it gave the claim back, with no hold left: another migration takes the machine, and the claim says from whom' {
        XrHeldClaim 'restore:powerback:op-1'
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Test-VmfVmClaims -RunPath $rp -Entries @([pscustomobject]@{ vmId = $v }) -RunId 'run-new' } $global:XrNew $global:XrVm).Pass | Should -BeTrue
        $r = XrNewTakes
        $r.Granted | Should -BeTrue
        $r.Detail | Should -BeLike "*the job 'restore:powerback:op-1' of the run 'run-old' that held this machine ended*"
        (XrClaimDoc).runId | Should -Be 'run-new'
        (XrClaimDoc).takenFrom | Should -Be 'run-old'
    }

    It 'a hold of that job older than the limit is a job that stopped: the machine is free' {
        XrHeldClaim 'restore:powerback:op-1'
        XrOldLease 'restore:powerback:op-1' 3600
        (XrNewTakes).Granted | Should -BeTrue
    }

    It 'the claim still holds the machine while <Case>' -ForEach @(
        @{ Case = 'the hold of the job is live'; Setup = { XrOldLease 'restore:powerback:op-1' 5 } }
        @{ Case = 'the record keeps the claim (a restore left the machine part way)'; Setup = { XrSetDoc { param($d) $d | Add-Member -NotePropertyName putBackJob -Force -NotePropertyValue ([pscustomobject]@{ kind = 'restore'; operationId = 'op-1'; phase = 'osSwapped'; ended = [pscustomobject]@{ outcome = 'fail' }; held = [pscustomobject]@{ operationId = 'op-1' } }) } } }
        @{ Case = 'a wave of that migration works on the machine (its state is not final)'; Setup = { XrSetDoc { param($d) $d.state = 'PRECHECK' } } }
        @{ Case = 'the machine has no record in that migration'; Setup = { Remove-Item (Join-Path $global:XrOld 'state') -Recurse -Force } }) {
        XrHeldClaim 'restore:powerback:op-1'
        & $Setup
        (XrNewTakes).Granted | Should -BeFalse
        (XrClaimDoc).runId | Should -Be 'run-old'
    }

    It 'a hold that cannot be read counts as held: the claim stays (the release and the gate)' {
        XrHeldClaim 'restore:powerback:op-1'
        Mock -ModuleName VmMigrationFactory Get-VmfLeaseInfo { throw 'the store did not answer' }
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfSettledVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm).Released | Should -BeFalse
        (XrClaimDoc).runId | Should -Be 'run-old'
        (XrNewTakes).Granted | Should -BeFalse
    }
}

Describe 'RESTORE-CROSS-RUN-2 review: heldFor names the job that holds the claim now' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp }

    It 'a wave of the same migration that takes the claim clears the mark, so the end of a put-back job keeps the wave''s claim' {
        & (Get-Module VmMigrationFactory) { param($rp, $v)
            $d = Read-VmfStateDoc -RunPath $rp -VmId $v; $d.state = 'FAILED_ROLLED_BACK'; Write-VmfStateDoc -RunPath $rp -Document $d
            $null = New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor 'restore:op-1'
            $null = New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' } $global:XrOld $global:XrVm
        (XrClaimDoc).heldFor | Should -BeNullOrEmpty
        $null = & (Get-Module VmMigrationFactory) { param($rp, $v) Remove-VmfPutBackVmClaim -RunPath $rp -VmId $v } $global:XrOld $global:XrVm
        (XrClaimDoc).runId | Should -Be 'run-old' -Because 'the claim is the wave''s now, and the machine failed'
    }

    It 'a put-back job that finds the mark of an earlier one puts its own; one that finds a wave''s claim leaves it the wave''s' {
        $m = Get-Module VmMigrationFactory
        & $m { param($rp, $v) $null = New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor 'restore:op-1'; $null = New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor 'restore:op-2' } $global:XrOld $global:XrVm
        (XrClaimDoc).heldFor | Should -Be 'restore:op-2'
        XrRelease $global:XrOld 'run-old'
        & $m { param($rp, $v) $null = New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old'; $null = New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor 'restore:op-3' } $global:XrOld $global:XrVm
        (XrClaimDoc).heldFor | Should -BeNullOrEmpty
    }
}

Describe 'RESTORE-CROSS-RUN-2 review: Finish the restore asks for the claim again before it stops the machine' {
    BeforeEach { XrNewStore -Shape swapLeft | Out-Null; Script:MockFinishOps }
    AfterEach { Script:CleanUp }

    It 'stops before the stop, with nothing changed, when another migration took the claim over on purpose' {
        Mock -ModuleName VmMigrationFactory Get-VmfDataDiskInfo {
            $null = & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-new' -Force -TakenBy 'operator@example.com' } $global:XrNew $global:XrVm
            @([pscustomobject]@{ lun = 0; id = '/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/disks/app01-data0'; name = 'app01-data0' })
        }
        { Complete-VmfDataDiskSwap -RunPath $global:XrOld -VmId $global:XrVm -FinishedBy 'operator@example.com' -CorrelationId 'op-1' -Confirm:$false } |
            Should -Throw "*The migration 'run-new' holds 'app01' now*Nothing is changed: the machine is as it was before*"
        Should -Invoke -ModuleName VmMigrationFactory Stop-VmfVmDeallocated -Times 0 -Exactly
        (XrClaimDoc).runId | Should -Be 'run-new'
    }

    It 'goes on to the stop while it holds the claim' {
        Mock -ModuleName VmMigrationFactory Get-VmfDataDiskInfo {
            @([pscustomobject]@{ lun = 0; id = '/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/rg-lab/providers/Microsoft.Compute/disks/app01-data0'; name = 'app01-data0' })
        }
        { Complete-VmfDataDiskSwap -RunPath $global:XrOld -VmId $global:XrVm -FinishedBy 'operator@example.com' -CorrelationId 'op-1' -Confirm:$false 3>$null } | Should -Throw
        Should -Invoke -ModuleName VmMigrationFactory Stop-VmfVmDeallocated -Times 1 -Exactly
    }
}

Describe 'RESTORE-CROSS-RUN-2 review 2: open markers of a job that starts again keep a claim, and a lost write is judged again' {
    BeforeEach { XrNewStore | Out-Null }
    AfterEach { Script:CleanUp; Remove-Variable XrLostOnce -Scope Global -ErrorAction SilentlyContinue }
    BeforeAll {
        function script:XrStaleClaim {
            # A claim a Check the volumes took; its job is gone (no hold) and the
            # machine is migrated.
            $r = & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' -HeldFor 'restore:checkvolumes:op-1' } $global:XrOld $global:XrVm
            if (-not $r.Granted) { throw $r.Detail }
        }
        function script:XrNewTakes { & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-new' } $global:XrNew $global:XrVm }
    }

    It 'a Check the volumes that started the machine and stopped before the return keeps the claim (its job starts again)' {
        XrStaleClaim
        & (Get-Module VmMigrationFactory) { param($rp, $v)
            $d = Read-VmfStateDoc -RunPath $rp -VmId $v
            $d.captured | Add-Member -NotePropertyName volumesCheckPower -Force -NotePropertyValue ([pscustomobject]@{ status = 'started'; power = 'PowerState/deallocated'; startedUtc = '2026-11-26T10:00:00Z' })
            Write-VmfStateDoc -RunPath $rp -Document $d } $global:XrOld $global:XrVm
        (XrNewTakes).Granted | Should -BeFalse
        (XrClaimDoc).runId | Should -Be 'run-old'
        # Review 3: the words say the check starts again - never "restore".
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrNew $global:XrVm) | Should -Be "The migration 'run-old' holds 'app01' now, and a machine can be in one migration at a time. Check the volumes in the migration 'run-old' started the machine and stopped before it ended. The service starts the check again. Try again after the check ends."
    }

    It 'a power state that is owed keeps the claim (Return to the power state acts on it)' {
        XrStaleClaim
        & (Get-Module VmMigrationFactory) { param($rp, $v)
            Add-VmfStateTransition -RunPath $rp -VmId $v -NewState 'MIGRATED' -Outcome fail -MachineState 'changed' -PowerNotPutBack 'PowerState/deallocated' -Detail 'Azure did not deallocate the machine.' | Out-Null } $global:XrOld $global:XrVm
        (XrNewTakes).Granted | Should -BeFalse
        (XrClaimDoc).runId | Should -Be 'run-old'
        # Review 3: the words name Return to the power state - never "restore".
        (& (Get-Module VmMigrationFactory) { param($rp, $v) Get-VmfOtherRunClaimRefusal -RunPath $rp -VmId $v } $global:XrNew $global:XrVm) | Should -Be "The migration 'run-old' holds 'app01' now, and a machine can be in one migration at a time. The migration 'run-old' did not return the machine to its power state. Use Return to the power state in that migration, then try again."
    }

    It 'with neither marker the same claim is done with, and another migration takes it' {
        XrStaleClaim
        (XrNewTakes).Granted | Should -BeTrue
    }

    It 'a write of the mark that loses to another migration is judged again: this migration is refused, never told it holds the machine' {
        XrStaleClaim
        # Between this run's read and its write, migration B takes the claim
        # that was done with.
        Mock -ModuleName VmMigrationFactory Write-VmfStoreTextIfVersion -ParameterFilter { -not $global:XrLostOnce -and $RelPath -like '*.claim' } {
            $global:XrLostOnce = $true
            $b = [ordered]@{ schemaVersion = 1; vmId = $global:XrVm; runId = 'run-new'; runPath = $global:XrNew; claimedUtc = '2026-11-26T10:00:00Z'; takenFrom = 'run-old'; takenBy = 'automatic'; heldFor = $null }
            & (Get-Module VmMigrationFactory) { param($rp, $rel, $d) Write-VmfStoreJson -RunPath $rp -RelPath $rel -Document $d } $RunPath $RelPath $b
            $false
        }
        $r = & (Get-Module VmMigrationFactory) { param($rp, $v) New-VmfVmClaim -RunPath $rp -VmId $v -RunId 'run-old' } $global:XrOld $global:XrVm
        $global:XrLostOnce | Should -BeTrue -Because 'the write of the mark was made, and lost'
        $r.Granted | Should -BeFalse
        $r.HeldBy | Should -Be 'run-new'
        (XrClaimDoc).runId | Should -Be 'run-new'
    }
}