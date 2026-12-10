# MELLANOX-DRIVER-READ-1 (2026-12-09): the Mellanox driver of a Linux machine,
# read before the move and judged against the target size.
#
# Microsoft's MANA overview (accelerated-networking-mana-overview, Compatibility):
# "VMs run on hardware with both Mellanox and MANA NICs, so existing mlx4 and
# mlx5 support still needs to be present." The accelerated networking overview
# names the Linux drivers of those adapters: mlx4_core and mlx5_core. Before
# this item the product asked only for the MANA driver before the move, so a
# kernel with MANA and no Mellanox driver could land on a Mellanox host, get no
# virtual function, wait 15 minutes at Verifying and roll back.
#
# Guests report facts, the engine judges: mana-check.sh reports which of the
# two drivers the running kernel has (the mellanoxDrivers fact, vmf.guest/8),
# and these functions judge it against the target. Unknown is never a pass and
# never a stop: it is said in a line, and Verifying checks the adapter after
# the move as before.

$script:VmfMellanoxDrivers = @('mlx4_core', 'mlx5_core')

function Get-VmfMellanoxDriverPresence {
    <#
    .SYNOPSIS
        Does the running Linux kernel have a Mellanox driver? 'present',
        'absent' or 'unknown'. Pure.
    .DESCRIPTION
        Reads the mellanoxDrivers fact of mana-check.sh: the drivers among
        mlx4_core and mlx5_core that modinfo or modules.builtin shows,
        separated by one space; 'none' when both were read and neither is
        there; 'unknown' when the script could not tell. 'present' only when
        every word is one of the two drivers, and 'absent' only for 'none'.
        No fact (an answer of vmf.guest/7 or before), no answer, any other
        word, and Windows are 'unknown': the Windows path does not read a
        Linux kernel.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()][AllowNull()]$GuestOutput,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Os
    )
    if ($Os -match '(?i)windows') { return 'unknown' }
    if (-not ($GuestOutput -and $GuestOutput.PSObject.Properties['facts'] -and $GuestOutput.facts -and
              $GuestOutput.facts.PSObject.Properties['mellanoxDrivers'])) { return 'unknown' }
    $value = ([string]$GuestOutput.facts.mellanoxDrivers).Trim()
    if ($value -ceq 'none') { return 'absent' }
    $words = @($value -split '\s+' | Where-Object { $_ })
    if ($words.Count -eq 0) { return 'unknown' }
    foreach ($w in $words) { if ($script:VmfMellanoxDrivers -cnotcontains $w) { return 'unknown' } }
    'present'
}

function Get-VmfMellanoxDriverVerdict {
    <#
    .SYNOPSIS
        Does the move stop because the kernel has no Mellanox driver? Pure.
    .DESCRIPTION
        Judged against the TARGET, never against the adapter the machine has
        now (DRIVER-1). The question applies only when all of these are true:
          - the machine runs Linux;
          - the target size can give the Mellanox adapter
            (Test-VmfTargetMayUseMellanox), or its name cannot be read - an
            unknown size is never a no;
          - accelerated networking is on after the move. AMD v5 with it off
            gives no virtual function (measured 2026-11-06), so no driver is
            needed there.
        Then 'absent' stops the machine, 'present' and 'unknown' write a line
        and the move goes on.
    .OUTPUTS
        @{ Stop; Presence; Line; Detail }. Line is the step line to write, or
        empty. Detail is the stop text when Stop is true.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter()][AllowNull()]$GuestOutput,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$Os,
        [Parameter()][AllowNull()][AllowEmptyString()][string]$SizeName,
        [Parameter()][bool]$AcceleratedNetworkingAfter
    )
    $presence = Get-VmfMellanoxDriverPresence -GuestOutput $GuestOutput -Os $Os
    $out = @{ Stop = $false; Presence = $presence; Line = ''; Detail = '' }
    if ($Os -notmatch '(?i)linux') { return $out }
    if (-not $AcceleratedNetworkingAfter) { return $out }
    if ((Test-VmfTargetMayUseMellanox -SizeName $SizeName) -eq $false) { return $out }

    $size = if ([string]::IsNullOrWhiteSpace($SizeName)) { 'the target size' } else { $SizeName }
    switch ($presence) {
        'present' {
            $found = @(([string]$GuestOutput.facts.mellanoxDrivers).Trim() -split '\s+' | Where-Object { $_ })
            $names = if ($found.Count -gt 1) { "the Mellanox drivers $($found -join ' and ')" } else { "the Mellanox driver $($found[0])" }
            $out.Line = "The kernel has $names, so accelerated networking can work on a Mellanox host of $size."
        }
        'absent' {
            $kernel = if ($GuestOutput.facts.PSObject.Properties['kernelVersion'] -and [string]$GuestOutput.facts.kernelVersion) { "The kernel $([string]$GuestOutput.facts.kernelVersion)" } else { 'The kernel of the machine' }
            $out.Stop = $true
            $out.Detail = ("$size can give the Mellanox adapter, and accelerated networking is on after the move. " +
                "$kernel has no mlx4_core driver and no mlx5_core driver. " +
                'Microsoft says that existing mlx4 and mlx5 support must be present on these sizes. ' +
                'On a Mellanox host, accelerated networking does not work without one of these drivers. ' +
                'A start on a MANA host does not prove it: a later start can put the machine on a Mellanox host.')
        }
        default {
            $out.Line = ('The product could not read whether the kernel has a Mellanox driver, mlx4_core or mlx5_core. ' +
                'The move goes on, and Verifying checks the accelerated networking adapter after the move.')
        }
    }
    $out
}
