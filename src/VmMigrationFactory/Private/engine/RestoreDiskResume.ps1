# RESTORE-END-JOB-1: the delete a restore that resumes may have done already.
#
# OLD-REBUILD-RESTORE-READERS-1: this file held the refusal of a restore that
# an earlier version would have done by a rebuild. No flow of this version
# rebuilds a machine, and nothing is public before 1.0, so no record holds
# such a machine; the refusal is gone, and the file is named for what it
# keeps.
function Remove-VmfDiskForResume {
    <#
    .SYNOPSIS
        RESTORE-END-JOB-1: a delete that a stopped job may have done already.
        The disk is read by its resource id first: gone is done; attached to
        -OnMachine is kept; attached to anything else is refused. Otherwise it
        is deleted.
    .DESCRIPTION
        RESTORE-RESUME-SAME-COPY-1 (audit ROLLBACK-3): the copy a disk was made
        from never tells the disk the machine had from the disk made under its
        name. After a rollback, or an earlier restore from the same copy, the
        disk the machine had was made from that copy too, and the old test kept
        it - so the restore swapped it back on as the restored disk. Keeping
        the names, the caller asks this only after its own osOnTemp checkpoint
        and before its own originalRemoved: the disk the machine had is
        detached then, and the only disk under the name that can be on the
        machine is the one this job made and swapped on after the original was
        deleted (-OnMachine). A disk this job made and did not swap on is
        deleted too, and made again.
    .OUTPUTS
        $true when it deleted the disk, $false when there was nothing to do.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][string]$VmId,
        [Parameter(Mandatory)][string]$DiskId,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$DiskName,
        # The machine's resource id: a disk attached to it is kept.
        [Parameter()][AllowEmptyString()][string]$OnMachine = '',
        # The name of the delete in the run's log: the page has words for each.
        [Parameter()][ValidateSet('restore:removeOriginal', 'restore:removeTemp')][string]$RemoveOp = 'restore:removeOriginal'
    )
    $disk = Invoke-VmfAzOperation -Name 'restore:readDataDisk' -RunPath $RunPath -VmId $VmId -Operation { Get-VmfManagedDiskAttachment -DiskId $DiskId }
    if (-not $disk.Exists) { return $false }
    if ($OnMachine -and [string]$disk.ManagedBy -ieq $OnMachine) { return $false }
    if ([string]$disk.ManagedBy) { throw "The disk '$DiskName' is attached to '$($disk.ManagedBy)', so the product does not delete it." }
    Invoke-VmfAzOperation -Name $RemoveOp -RunPath $RunPath -VmId $VmId -Operation {
        Remove-VmfManagedDisk -ResourceGroupName $ResourceGroupName -DiskName $DiskName
    } | Out-Null
    $true
}
