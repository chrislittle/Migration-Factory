# RESTORE-ONE-AT-A-TIME-1: one restore of a machine at a time.
#
# A second click, or two people, started two engine jobs for one machine. Each
# stopped it, made disks from the copy and swapped them in, and one could start
# the machine while the other swapped its disks. The service now refuses the
# second start (Invoke-VmfFacadeStartEngine), but two starts can pass it
# together - so the engine holds the machine itself, with the lease a wave
# worker takes (Leases.ps1): the same file, under the run, created by the
# store's exclusive create. One holder wins; a wave worker and a restore fence
# each other through it too.
#
# The holder is 'restore:<operation id>' - the id the engine puts on
# the start line and on its own fail line (RESTORE-END-LOST-1).
# PUTBACK-BUSY-WORDS-1: every job that holds a machine the way a restore does
# names its own kind ($script:VmfPutBackHolderActions), so a refusal names the
# job. Each kind is read as a restore's hold everywhere: it ends by itself, it
# is taken over when its job died, and it is never a wave worker's.
# HOLD-KIND-MIXED-DEPLOY-1: the kind goes AFTER 'restore:' -
# 'restore:<kind>:<operation id>' - and a restore keeps 'restore:<operation
# id>'. An engine and pages of version 1.1.0 know only 'restore:' holders, and
# during `azd up` they can run beside this version: so every hold this version
# writes reads to them as a restore's hold (taken over when its job died,
# never a wave worker's), and a hold they write reads here as a restore.
#
#   Every exit releases it (Exit-VmfMachineLease, in the caller's finally).
#   A restore that dies stops its heartbeat, and its hold ends by
#     itself after $script:VmfMachineLeaseTimeoutSeconds - the limit the wave
#     watchdog uses, so the two never disagree about who is alive. The next
#     restore takes it over in one step: only the text it judged
#     expired is removed.
#   A WAVE WORKER'S hold is never taken over, expired or not (RESTORE-MID-MOVE-1,
#     decision of 2026-10-19: a retry must work, and nothing may assume that
#     a worker died). The wave's own resume and rollback own a machine it started; the
#     wave watchdog removes a dead worker's hold and resumes the machine, and
#     Stop this migration removes it and closes the machine out.
#   A RESUME of the same restore names the same operation id, and takes its own
#     hold over at once: a stopped restore that is started again is not locked
#     out by the hold it left. RESTORE-END-JOB-1: the service's timer resumes
#     a restore whose job stopped (its checkpoint, putBackJob, is
#     on the machine's record), and passes its operation id.
#
# The heartbeat is the hook every Azure call already renews a wave worker's
# lease through ($script:VmfOpHeartbeat, in Invoke-VmfAzOperation). Unlike a
# worker's, it NEVER throws: once the machine is stopped, the restore finishes
# its change window - a lost hold must never leave a machine stopped (a wave
# worker can stop mid-state because the next holder resumes it; a restore is
# resumed only when its job has stopped, RESTORE-END-JOB-1). The fence is
# asked instead, by name, at the last point where nothing has changed
# (Assert-VmfMachineLeaseHeld).

# The wave watchdog's limit: Start-VmfWave and Stop-VmfRun -LeaseTimeoutSeconds.
$script:VmfMachineLeaseTimeoutSeconds = 900
# As the wave worker's heartbeat (Invoke-VmfStateMachine): small calls in a row
# do not each write the store.
$script:VmfMachineLeaseRenewSeconds = 25
# The hold this process has now. The engine runs ONE operation per container,
# so one is enough - the same reason Use-VmfSubscriptionContext may be
# process-wide.
$script:VmfMachineLeaseToken = $null

# PUTBACK-BUSY-WORDS-1: each kind of job that holds a machine the way a restore
# does, and the action a person starts it with - the words the dashboard's
# button shows. The order is the order the help.js twin lists them in
# (PUTBACK_HOLDER, machineHold).
$script:VmfPutBackHolderActions = [ordered]@{
    restore        = 'Restore this machine'
    finishrestore  = 'Finish the restore'
    finishrollback = 'Finish the rollback'
    powerback      = 'Return to the power state'
    deleteearlier  = 'Delete these disks'
    deletemade     = 'Delete these disks now'
    checkvolumes   = 'Check the volumes'
}
# RESTORE-CROSS-RUN-2: which kinds of job HOLD the machine's store-wide claim
# while they run - a decision for each kind, held by a test
# (RestoreCrossRun.Tests.ps1). A lease fences the jobs of one migration only,
# and a migrated machine's claim was given back when it settled: so a wave of
# another migration took the machine while a restore stopped it and swapped
# its disks (audit STORE-4). A kind that can change the machine takes the claim
# for its migration before its first change (Enter-VmfMachineLease) and gives
# it back when it ends, by the record (Exit-VmfMachineLease).
$script:VmfPutBackClaimKinds = [ordered]@{
    restore        = $true    # stops the machine, swaps its disks, starts it
    finishrestore  = $true    # swaps the data disks that are left, starts it
    finishrollback = $true    # the same, after a rollback
    powerback      = $true    # starts or stops the machine
    checkvolumes   = $true    # starts a machine that is off, runs a guest script, puts it back
    deleteearlier  = $false   # deletes disks that are not on the machine; the machine is not changed
    deletemade     = $false   # the same
}
# The kinds whose job the service's timer starts again when it stops
# (RESTORE-END-JOB-1, FINISH-END-JOB-1, VOLUMES-CHECK-JOB-STOP-1). A person
# starts the others again.
$script:VmfPutBackResumedKinds = @('restore', 'finishrestore', 'finishrollback', 'checkvolumes')

function Get-VmfMachineLeaseHolder {
    <#
    .SYNOPSIS
        The holder name a job takes a machine under, with a new id when the
        caller has none: 'restore:<operation id>' for a restore, and
        'restore:<kind>:<operation id>' for another job
        (HOLD-KIND-MIXED-DEPLOY-1). PUTBACK-BUSY-WORDS-1: the kinds are the
        keys of $script:VmfPutBackHolderActions.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('restore', 'finishrestore', 'finishrollback', 'powerback', 'deleteearlier', 'deletemade', 'checkvolumes')][string]$Kind,
        [Parameter()][AllowEmptyString()][string]$CorrelationId
    )
    $id = if ($CorrelationId) { $CorrelationId } else { [guid]::NewGuid().ToString() }
    if ($Kind -eq 'restore') { "restore:$id" } else { "restore:${Kind}:$id" }
}

function Get-VmfPutBackHolderKind {
    <#
    .SYNOPSIS
        PUTBACK-BUSY-WORDS-1: the kind of a put-back holder ('restore',
        'powerback', ...), or $null for a wave worker. Pure.
    .DESCRIPTION
        HOLD-KIND-MIXED-DEPLOY-1: a put-back holder starts 'restore:', as
        version 1.1.0 reads it. 'restore:<kind>:<id>' with a known kind is
        that job; any other 'restore:<id>' is a restore.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$WorkerId)
    if (-not $WorkerId -or $WorkerId -notmatch '^restore:') { return $null }
    if ($WorkerId -match '^restore:([a-z]+):') {
        $kind = $Matches[1].ToLowerInvariant()
        if ($kind -ne 'restore' -and $script:VmfPutBackHolderActions.Contains($kind)) { return $kind }
    }
    'restore'
}

function Test-VmfPutBackLeaseHolder {
    <#
    .SYNOPSIS
        Is this lease held by a restore, or by another job that holds a
        machine the way a restore does - not by a wave worker?
        Every reader of leases/ that means "a wave is working" asks this.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$WorkerId)
    [bool](Get-VmfPutBackHolderKind -WorkerId $WorkerId)
}

function Get-VmfMachineJobRefusal {
    <#
    .SYNOPSIS
        PUTBACK-BUSY-WORDS-1: the sentence that refuses a job while another
        job works on the machine, with the name of that job's action. One copy:
        the engine refuses with it (Format-VmfMachineLeaseRefusal), and the
        service refuses with it for the operation Azure lists. Pure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string]$VmName
    )
    "The product runs $Action on '$VmName'. Wait until that job ends, then try again."
}

function Get-VmfOperationJobAction {
    <#
    .SYNOPSIS
        PUTBACK-BUSY-WORDS-1: the action of an engine operation that works on
        one machine - for the service, which names the operation Azure lists.
        A finish is named by the put-back it finishes, from the machine's
        record (its job, else its swap record). Pure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter()][AllowNull()]$Doc
    )
    if ($Operation -eq 'finish') {
        $job = Get-VmfPutBackJob -Doc $Doc
        if ($job -and [string](Get-VmfRecordField -Object $job -Name 'kind') -eq 'finish') { return (Get-VmfPutBackJobWords -Job $job) }
        $sp = Get-VmfSwapPending -Doc $Doc
        if ($sp) { return (Get-VmfFinishActionName -Kind $(if ([string]$sp.kind -eq 'restore') { 'restore' } else { 'rollback' })) }
        return "$(Get-VmfFinishActionName -Kind 'rollback') or $(Get-VmfFinishActionName -Kind 'restore')"
    }
    if ($script:VmfPutBackHolderActions.Contains($Operation)) { return [string]$script:VmfPutBackHolderActions[$Operation] }
    $null
}

function Get-VmfLeaseHolderWords {
    <#
    .SYNOPSIS
        "held by a worker", "held by a restore" or "held by the job of
        <action>" - for a refusal that names what holds a machine.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter()][AllowNull()]$Lease)
    $holder = if ($Lease) { [string]$Lease.workerId } else { '' }
    $kind = Get-VmfPutBackHolderKind -WorkerId $holder
    if ($kind -eq 'restore') { 'held by a restore' }
    elseif ($kind) { "held by the job of $($script:VmfPutBackHolderActions[$kind])" }
    else { 'held by a worker' }
}

function Get-VmfReapedLeaseWords {
    <#
    .SYNOPSIS
        What the wave watchdog says when it removes an expired lease. A wave
        worker's machine is resumed by the wave; a restore, a finish and a
        check of the volumes are resumed by the service's timer
        (RESTORE-END-JOB-1), never by the wave; a person starts the others
        again (PUTBACK-BUSY-WORDS-1).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Lease)
    $holder = [string]$Lease.workerId
    $kind = Get-VmfPutBackHolderKind -WorkerId $holder
    if ($kind) {
        $action = $script:VmfPutBackHolderActions[$kind]
        $who = if ($kind -in $script:VmfPutBackResumedKinds) { 'The service starts it again by itself, from the last step it saved.' } else { "You can start $action again." }
        return "Removed the expired hold of $action ('$holder'). That job stopped, and the wave does not resume it. $who"
    }
    "reaped expired lease of $holder - VM will be resumed"
}

function Test-VmfMachineLeaseExpired {
    <#
    .SYNOPSIS
        Is this lease's heartbeat older than the limit? A heartbeat that cannot
        be read is NOT expired: unknown never frees a machine for a second job.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]$Lease,
        [Parameter()][int]$TimeoutSeconds = $script:VmfMachineLeaseTimeoutSeconds
    )
    $hb = $Lease.heartbeatUtc
    # ConvertFrom-Json turns the time into a date value; a store read may not.
    $when = if ($hb -is [datetime]) { $hb.ToUniversalTime() }
            else {
                $parsed = [datetime]::MinValue
                $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
                if (-not [datetime]::TryParse([string]$hb, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $false }
                $parsed
            }
    $when -lt (Get-Date).ToUniversalTime().AddSeconds(-$TimeoutSeconds)
}

function Get-VmfMachineHold {
    <#
    .SYNOPSIS
        WAVE-RUNNING-LEASE-1: does this machine keep its wave running, and
        why? 'none', 'working' or 'endedHold'. Pure.
    .DESCRIPTION
        ONE rule, twinned in the pages (VmfHelp.machineHold, help.js) and held
        to tests/fixtures/machine-hold.json in both languages:
          working    a lease is held - a wave worker, a restore -
                     or the stored state is not final. PLANNED counts: a
                     worker writes it when it TAKES the machine (WAVE-MIX-2).
          endedHold  a WAVE WORKER's lease older than the limit, on a machine
                     whose stored state is final: the worker stopped after the
                     move ended. The service's timer removes that hold at its
                     next check (STALE-WAVE-HOLD-1, Get-VmfEndedWaveHolds asks
                     this rule), or the wave's watchdog if the wave runs.
          none       no lease, and no state document or a final one.
        Both 'working' and 'endedHold' keep the wave running: the engine
        refuses an edit and a release of it (Get-VmfWaveRunningDetail). A
        heartbeat that cannot be read is not old (Test-VmfMachineLeaseExpired),
        and the hold of a restore is that job's own, whatever its
        age (RESTORE-END-JOB-1 starts it again).
    .PARAMETER State
        The state DOCUMENT's state, or '' when the machine has none.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()][AllowEmptyString()][string]$State,
        [Parameter()][AllowNull()]$Lease,
        [Parameter()][int]$TimeoutSeconds = $script:VmfMachineLeaseTimeoutSeconds
    )
    $final = [bool]$State -and $State -in $script:VmfTerminalStates
    if ($Lease) {
        if ($final -and -not (Test-VmfPutBackLeaseHolder -WorkerId ([string]$Lease.workerId)) -and
            (Test-VmfMachineLeaseExpired -Lease $Lease -TimeoutSeconds $TimeoutSeconds)) { return 'endedHold' }
        return 'working'
    }
    if ($State -and -not $final) { return 'working' }
    'none'
}

function Test-VmfMachineHeldNow {
    <#
    .SYNOPSIS
        MADE-DISK-RECORD-1: does a live hold stand on this machine now - a
        restore or a wave worker? A hold older than the limit is a
        job that died, and is not. A hold that cannot be read counts as held:
        unknown never frees a machine's disks for a delete.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][string]$VmId
    )
    try { $lease = Get-VmfLeaseInfo -RunPath $RunPath -VmId $VmId }
    catch { return $true }
    [bool]($lease -and -not (Test-VmfMachineLeaseExpired -Lease $lease))
}

function Format-VmfMachineLeaseRefusal {
    <#
    .SYNOPSIS
        The sentence that says who holds the machine. One copy: the engine
        refuses with it, and the service refuses with it before a job starts.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]$Lease,
        [Parameter(Mandatory)][string]$VmName
    )
    $holder = [string]$Lease.workerId
    if (-not (Test-VmfPutBackLeaseHolder -WorkerId $holder)) {
        # RESTORE-MID-MOVE-1: a wave worker's hold does not end by itself for
        # a restore - the wave resumes the machine, or Stop this migration
        # removes the hold.
        return "A wave migrates '$VmName' now. Wait until the wave ends, then try again. To get the machine back now, use Stop this migration, then restore the machine."
    }
    # PUTBACK-BUSY-WORDS-1: the job's own action, never "a restore" for a job
    # that is not one.
    $action = $script:VmfPutBackHolderActions[(Get-VmfPutBackHolderKind -WorkerId $holder)]
    "$(Get-VmfMachineJobRefusal -Action $action -VmName $VmName) If that job stopped, try again after $([int]($script:VmfMachineLeaseTimeoutSeconds / 60)) minutes."
}

function Get-VmfMachineLeaseRefusal {
    <#
    .SYNOPSIS
        The service's question before it starts a restore: does a
        live hold stand on this machine? The refusal sentence, or $null.
    .DESCRIPTION
        A restore's hold older than the limit is a job that
        died, and is not a refusal - the engine takes it over. A wave worker's
        hold is a refusal, expired or not (RESTORE-MID-MOVE-1). The engine
        asks again in any case.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][string]$VmId
    )
    # VMID-CASE-1: the lease is named from the ID as the record spells it.
    $recorded = Resolve-VmfRecordedVmId -RunPath $RunPath -VmId $VmId
    # RESTORE-CROSS-RUN-1: another live migration that holds the machine's
    # claim refuses it too - a lease fences only the jobs of this migration.
    $claimRefusal = Get-VmfOtherRunClaimRefusal -RunPath $RunPath -VmId $recorded
    if ($claimRefusal) { return $claimRefusal }
    $lease = Get-VmfLeaseInfo -RunPath $RunPath -VmId $recorded
    if (-not $lease) { return $null }
    if ((Test-VmfPutBackLeaseHolder -WorkerId ([string]$lease.workerId)) -and (Test-VmfMachineLeaseExpired -Lease $lease)) { return $null }
    Format-VmfMachineLeaseRefusal -Lease $lease -VmName ($recorded -split '/')[-1]
}

function Enter-VmfMachineLease {
    <#
    .SYNOPSIS
        Take the machine for a restore, or throw the sentence that
        says who has it. Sets the heartbeat every Azure call renews it through.
    .DESCRIPTION
        RESTORE-CROSS-RUN-2: a job whose kind can change the machine
        ($script:VmfPutBackClaimKinds) also takes the machine's store-wide
        claim for its migration, after the lease and before it returns - so
        before the job's first change. The lease comes first: inside one
        migration only the lease holder reaches the claim. A claim its own
        migration holds is no refusal (New-VmfVmClaim: already held). A claim
        another live migration holds refuses the job, and the lease this call
        made is given back. A resume names the same holder, so it finds its
        own claim.
    .OUTPUTS
        The token Exit-VmfMachineLease takes: RunPath, VmId, Holder,
        PreviousHook, Last, Warned, HoldsClaim.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][string]$VmId,
        [Parameter(Mandatory)][string]$Holder,
        [Parameter()][int]$TimeoutSeconds = $script:VmfMachineLeaseTimeoutSeconds
    )
    # RESTORE-CROSS-RUN-1: a lease fences the jobs of ONE migration; the claim
    # fences migrations. While another live migration holds the machine, this
    # job is refused before it takes the lease, so nothing is left to release.
    $claimRefusal = Get-VmfOtherRunClaimRefusal -RunPath $RunPath -VmId $VmId
    if ($claimRefusal) { throw $claimRefusal }
    $rel = Get-VmfLeaseRelPath -VmId $VmId
    $vmName = ($VmId -split '/')[-1]
    $taken = $false
    $created = $false
    $held = $null
    # Three tries: a hold released, or an expired one removed, between the
    # create and the read is tried again; nothing else loops.
    foreach ($try in 1..3) {
        if (New-VmfLease -RunPath $RunPath -VmId $VmId -WorkerId $Holder) { $taken = $true; $created = $true; break }
        $text = Read-VmfStoreText -RunPath $RunPath -RelPath $rel
        if ($null -eq $text) { continue }
        $held = $text | ConvertFrom-Json -Depth 6
        # Ordinal: the operation id is the engine's own, and a looser match
        # could only let a second job in.
        if ([string]::Equals([string]$held.workerId, $Holder, [System.StringComparison]::Ordinal)) {
            # The SAME restore, started again: its own hold, renewed.
            # LEASE-HEARTBEAT-RACE-1: a renewal that loses to a takeover in
            # between is tried again, so the refusal names the new holder.
            try { Update-VmfLeaseHeartbeat -RunPath $RunPath -VmId $VmId -WorkerId $Holder }
            catch {
                if ([string]$_.Exception.Message -match 'abandon this VM') { $held = $null; continue }
                throw
            }
            $taken = $true
            break
        }
        # RESTORE-MID-MOVE-1: only the hold of a restore is taken
        # over. A wave worker's is refused below, expired or not.
        if ((Test-VmfPutBackLeaseHolder -WorkerId ([string]$held.workerId)) -and (Test-VmfMachineLeaseExpired -Lease $held -TimeoutSeconds $TimeoutSeconds)) {
            # A job that died. Removed only as it was judged: a heartbeat that
            # lands between the read and the removal keeps it, and two jobs
            # that both judged it expired cannot both remove a fresh hold.
            Write-Warning "The hold of '$($held.workerId)' on '$vmName' is older than $TimeoutSeconds seconds, so its job stopped. This job takes the machine."
            $null = Remove-VmfStoreItemIfVersion -RunPath $RunPath -RelPath $rel -ExpectedVersion (Get-VmfDocumentVersion -Text $text)
            continue
        }
        throw (Format-VmfMachineLeaseRefusal -Lease $held -VmName $vmName)
    }
    if (-not $taken) {
        if ($held) { throw (Format-VmfMachineLeaseRefusal -Lease $held -VmName $vmName) }
        throw "Another job takes '$vmName' now. Wait until it ends, then try again."
    }
    # RESTORE-CROSS-RUN-2: the claim, for a job that can change the machine.
    $holdsClaim = Test-VmfPutBackClaimKind -Holder $Holder
    if ($holdsClaim) {
        $claimRefusal = Request-VmfPutBackVmClaim -RunPath $RunPath -VmId $VmId -Holder $Holder
        if ($claimRefusal) {
            # Only the hold this call made goes: a resume keeps the hold its
            # first job left, as before.
            if ($created) {
                try { Remove-VmfLease -RunPath $RunPath -VmId $VmId -WorkerId $Holder }
                catch { Write-Warning "The hold on '$vmName' could not be released: $($_.Exception.Message). It ends by itself after $TimeoutSeconds seconds." }
            }
            throw $claimRefusal
        }
    }
    $token = [pscustomobject]@{
        RunPath      = $RunPath
        VmId         = $VmId
        Holder       = $Holder
        PreviousHook = $script:VmfOpHeartbeat
        Last         = Get-Date
        Warned       = $false
        HoldsClaim   = $holdsClaim
    }
    $script:VmfMachineLeaseToken = $token
    # A scriptblock written here runs in this module, so the hook can call
    # the private function below from Invoke-VmfAzOperation.
    $script:VmfOpHeartbeat = { Invoke-VmfMachineLeaseHeartbeat }
    $token
}

function Invoke-VmfMachineLeaseHeartbeat {
    <#
    .SYNOPSIS
        Renew this process's hold. Never throws (see the head of this file):
        a hold another job has is left alone and said once as a warning; a
        hold somebody removed is taken back.
    #>
    [CmdletBinding()]
    param()
    $t = $script:VmfMachineLeaseToken
    if (-not $t) { return }
    if (((Get-Date) - $t.Last).TotalSeconds -lt $script:VmfMachineLeaseRenewSeconds) { return }
    $t.Last = Get-Date
    try {
        $held = Get-VmfLeaseInfo -RunPath $t.RunPath -VmId $t.VmId
        if ($held -and [string]::Equals([string]$held.workerId, $t.Holder, [System.StringComparison]::Ordinal)) {
            Update-VmfLeaseHeartbeat -RunPath $t.RunPath -VmId $t.VmId -WorkerId $t.Holder
            return
        }
        if (-not $held -and (New-VmfLease -RunPath $t.RunPath -VmId $t.VmId -WorkerId $t.Holder)) { return }
        $who = if ($held) { [string]$held.workerId } else { 'another job' }
        if (-not $t.Warned) {
            $t.Warned = $true
            Write-Warning "The hold on '$(($t.VmId -split '/')[-1])' is now '$who', not '$($t.Holder)'. This job finishes what it started, so the machine is not left part done."
        }
    }
    catch {
        if (-not $t.Warned) {
            $t.Warned = $true
            Write-Warning "The hold on '$(($t.VmId -split '/')[-1])' could not be renewed: $($_.Exception.Message)"
        }
    }
}

function Assert-VmfMachineLeaseHeld {
    <#
    .SYNOPSIS
        The fence, at the last point where nothing has changed: this job still
        holds the machine, or it throws the sentence that says who does.
    #>
    [CmdletBinding()]
    param([Parameter()][AllowNull()]$Token)
    if (-not $Token) { return }
    $vmName = ($Token.VmId -split '/')[-1]
    # RESTORE-CROSS-RUN-1: asked again here, as the lease is - a newer
    # migration may have claimed the machine since the job started.
    $claimRefusal = Get-VmfOtherRunClaimRefusal -RunPath $Token.RunPath -VmId $Token.VmId
    if ($claimRefusal) { throw $claimRefusal }
    $held = Get-VmfLeaseInfo -RunPath $Token.RunPath -VmId $Token.VmId
    $ours = $held -and [string]::Equals([string]$held.workerId, $Token.Holder, [System.StringComparison]::Ordinal)
    if (-not $ours -and -not $held -and (New-VmfLease -RunPath $Token.RunPath -VmId $Token.VmId -WorkerId $Token.Holder)) { $ours = $true }
    if (-not $ours) {
        if (-not $held) { $held = Get-VmfLeaseInfo -RunPath $Token.RunPath -VmId $Token.VmId }
        if ($held) { throw (Format-VmfMachineLeaseRefusal -Lease $held -VmName $vmName) }
        throw "Another job takes '$vmName' now. Wait until it ends, then try again."
    }
    # RESTORE-CROSS-RUN-2: the claim the job took at its start, asked again
    # (and taken again if a release removed it) - the job changes the machine
    # after this point.
    if (Get-VmfRecordField -Object $Token -Name 'HoldsClaim') {
        $lost = Request-VmfPutBackVmClaim -RunPath $Token.RunPath -VmId $Token.VmId -Holder $Token.Holder
        if ($lost) { throw $lost }
    }
}

function Test-VmfPutBackClaimKind {
    <#
    .SYNOPSIS
        RESTORE-CROSS-RUN-2: does the job this holder names hold the machine's
        claim ($script:VmfPutBackClaimKinds)? A wave worker's holder, or a kind
        the table does not decide, does not. Pure.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter()][AllowNull()][AllowEmptyString()][string]$Holder)
    $kind = Get-VmfPutBackHolderKind -WorkerId $Holder
    [bool]($kind -and $script:VmfPutBackClaimKinds.Contains($kind) -and $script:VmfPutBackClaimKinds[$kind])
}

function Request-VmfPutBackVmClaim {
    <#
    .SYNOPSIS
        RESTORE-CROSS-RUN-2: take the machine's claim for this job's migration
        (New-VmfVmClaim -HeldFor), or give the sentence that refuses the job.
        $null when this migration holds the claim now.
    .DESCRIPTION
        The migration is named by run.json's id, as a wave takes its claims
        (Get-VmfNextWaveVm). A run whose own id cannot be read takes no claim:
        unknown never lets two migrations change one machine. A refusal names
        the migration that holds the machine, in the words of
        Get-VmfOtherRunClaimRefusal when it still sees it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][string]$VmId,
        [Parameter(Mandatory)][string]$Holder
    )
    $vmName = ($VmId -split '/')[-1]
    $run = Read-VmfStoreJson -RunPath $RunPath -RelPath 'run.json' -Depth 6
    $runId = if ($run) { [string]$run.runId } else { '' }
    if (-not $runId) { return "The id of this migration could not be read, so the product did not take '$vmName'. Nothing on the machine changed." }
    $claim = New-VmfVmClaim -RunPath $RunPath -VmId $VmId -RunId $runId -HeldFor $Holder
    if ($claim.Granted) { return $null }
    $words = Get-VmfOtherRunClaimRefusal -RunPath $RunPath -VmId $VmId
    if ($words) { return $words }
    [string]$claim.Detail
}

function Exit-VmfMachineLease {
    <#
    .SYNOPSIS
        Release this job's hold and put the earlier heartbeat hook back. Only
        its own hold is removed; a release never throws, because it runs in a
        finally and must not replace the reason the job ended.
    .DESCRIPTION
        RESTORE-CROSS-RUN-2: a job that holds the machine's claim gives it
        back first, by the record (Remove-VmfPutBackVmClaim), while it still
        holds the machine - every caller calls this in its finally, after the
        job's own record is written or marked ended, so the claim follows
        where the job left the machine.
    #>
    [CmdletBinding()]
    param([Parameter()][AllowNull()]$Token)
    if (-not $Token) { return }
    if (Get-VmfRecordField -Object $Token -Name 'HoldsClaim') {
        # Never throws.
        $null = Remove-VmfPutBackVmClaim -RunPath $Token.RunPath -VmId $Token.VmId
    }
    try {
        $held = Get-VmfLeaseInfo -RunPath $Token.RunPath -VmId $Token.VmId
        if ($held -and [string]::Equals([string]$held.workerId, $Token.Holder, [System.StringComparison]::Ordinal)) {
            Remove-VmfLease -RunPath $Token.RunPath -VmId $Token.VmId -WorkerId $Token.Holder
        }
        elseif ($held) {
            Write-Warning "The hold on '$(($Token.VmId -split '/')[-1])' is '$($held.workerId)' now, so this job left it in place."
        }
    }
    catch {
        Write-Warning "The hold on '$(($Token.VmId -split '/')[-1])' could not be released: $($_.Exception.Message). It ends by itself after $($script:VmfMachineLeaseTimeoutSeconds) seconds."
    }
    finally {
        if ($script:VmfMachineLeaseToken -eq $Token) { $script:VmfMachineLeaseToken = $null }
        $script:VmfOpHeartbeat = $Token.PreviousHook
    }
}
