#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# NVME-FIX-EFI-GRUB-STUB-1 (lab, 2026-12-09, Oracle Linux 9.7, Generation 2,
# D2s_v5 -> D2s_v6 with Update the kernel). Step 2 of nvme-fix.sh ran
# grub2-mkconfig -o on every /boot/efi/EFI/*/grub.cfg. On Red Hat 9 and its
# rebuilds that file only loads /boot/grub2/grub.cfg; with a full
# configuration written over it, GRUB read its environment from the EFI system
# partition, lost saved_entry, started entry 0 (a kernel that was gone) and
# stopped at the menu. The move rolled back.
#
# This file runs step 2 of nvme-fix.sh (and the twin reading of nvme-check.sh)
# under bash, in a folder of its own (VMF_TEST_ROOT), with stand-ins for
# grubby and grub2-mkconfig. The other nvme-fix.sh tests are about its LVM
# task (VolumesOnline.Tests.ps1); nothing tested the grub step before.
BeforeDiscovery {
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:bash = Get-VmfTestBash
}
BeforeAll {
    $script:repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..'))
    . (Join-Path $PSScriptRoot '_TestBash.ps1')
    $script:bash = Get-VmfTestBash
    $script:linux = Join-Path $script:repoRoot 'src' 'guest' 'linux'
    $script:schemaFile = Join-Path $script:repoRoot 'schemas' 'guest-output.schema.json'

    # The ESP file of Red Hat 9 and its rebuilds (the shape grub2-common
    # writes: find the /boot file system, set prefix, load its grub.cfg).
    $script:rhStub = @(
        'search --no-floppy --root-dev-only --fs-uuid --set=dev 00000000-0000-4000-8000-000000000001'
        'set prefix=($dev)/grub2'
        'export $prefix'
        'configfile $prefix/grub.cfg'
    )
    # The ESP file SUSE writes.
    $script:suseStub = @(
        'set btrfs_relative_path="yes"'
        'search --fs-uuid --set=root 00000000-0000-4000-8000-000000000002'
        'set prefix=(${root})/boot/grub2'
        'source "${prefix}/grub.cfg"'
    )
    # A full configuration, as Red Hat 8 keeps on the ESP.
    $script:fullCfg = @(
        '### BEGIN /etc/grub.d/10_linux ###'
        'insmod part_gpt'
        'blscfg'
        '### END /etc/grub.d/10_linux ###'
    )
    $script:defaultGrub = @(
        'GRUB_TIMEOUT=1'
        'GRUB_CMDLINE_LINUX="console=tty1 console=ttyS0,115200n8 rootdelay=300"'
        'GRUB_ENABLE_BLSCFG=true'
    )

    $script:stubs = [ordered]@{
        lsinitrd     = "#!/bin/bash`necho nvme`n"
        lsinitramfs  = "#!/bin/bash`necho nvme`n"
        logger       = "#!/bin/bash`nexit 0`n"
        # blkid -s UUID -o value <device>: one placeholder UUID for any device.
        blkid        = "#!/bin/bash`necho 00000000-0000-4000-8000-0000000000aa`n"
        # grubby on boot entry files: --info=ALL shows each entry's options as
        # args, --update-kernel=ALL --args adds to every entry, and the default
        # boot kernel is the file state/default. The VMF_STUB_* switches make
        # it misbehave the ways a test needs.
        grubby       = @'
#!/bin/bash
S="$VMF_STUB_STATE"; E="$VMF_TEST_ROOT/boot/loader/entries"
echo "grubby $*" >> "$S/calls"
case "$1" in
  --info=ALL)
    [ "${VMF_STUB_INFO_EMPTY:-0}" = 1 ] && exit 0
    i=0
    for f in "$E"/*.conf; do
      [ -f "$f" ] || continue
      echo "index=$i"; echo "kernel=\"$(sed -n 's/^linux //p' "$f")\""; echo "args=\"$(sed -n 's/^options //p' "$f")\""
      i=$((i+1))
    done ;;
  --default-kernel) cat "$S/default" 2>/dev/null ;;
  --set-default)
    [ "${VMF_STUB_SETDEFAULT_FAILS:-0}" = 1 ] && exit 1
    printf '%s\n' "$2" > "$S/default" ;;
  --update-kernel=ALL)
    [ "${VMF_STUB_ARGS_FAIL:-0}" = 1 ] && exit 1
    a="${2#--args=}"
    for f in "$E"/*.conf; do sed -i "s|^options |options $a |" "$f"; done
    [ "${VMF_STUB_CLEARS_DEFAULT:-0}" = 1 ] && : > "$S/default"
    [ "${VMF_STUB_MOVES_DEFAULT:-0}" = 1 ] && echo "/boot/vmlinuz-6.12.0-202.76.4.2.el9uek.x86_64" > "$S/default"
    if [ "${VMF_STUB_TOUCH_ESP:-0}" = 1 ]; then for c in "$VMF_TEST_ROOT"/boot/efi/EFI/*/grub.cfg; do echo "# changed" >> "$c"; done; fi ;;
esac
exit 0
'@
        # grub2-mkconfig -o <file>: writes a full configuration there.
        'grub2-mkconfig' = @'
#!/bin/bash
echo "grub2-mkconfig $*" >> "$VMF_STUB_STATE/calls"
[ "$1" = "-o" ] && printf '### generated\nmenuentry "x" {\n}\n' > "$2"
exit 0
'@
    }

    function Script:NgUnix([string]$Path) { ConvertTo-VmfTestBashPath -Path $Path }
    function Script:NgWrite([string]$Path, [string[]]$Lines) {
        $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
        [System.IO.File]::WriteAllText($Path, ((@($Lines) -join "`n") + "`n"))
    }

    # One work folder: bin (the stand-ins), state, and root (the machine).
    # -Bls gives two boot entry files and puts grubby on the PATH.
    function Script:NgWork {
        param([switch]$Bls, [string[]]$Esp, [string]$EspDir = 'redhat', [string[]]$Options = @('ro rootdelay=300', 'ro rootdelay=300'),
              [string[]]$DefaultGrub = $script:defaultGrub, [switch]$Grub2Cfg, [string]$Default = '/boot/vmlinuz-6.12.0-209.119.7.el9uek.x86_64')
        $work = Join-Path ([System.IO.Path]::GetTempPath()) "vmf-ng-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        foreach ($d in 'bin', 'state', 'root') { $null = New-Item -ItemType Directory -Path (Join-Path $work $d) -Force }
        foreach ($k in $script:stubs.Keys) {
            if ($k -eq 'grubby' -and -not $Bls) { continue }
            [System.IO.File]::WriteAllText((Join-Path $work 'bin' $k), ($script:stubs[$k] -replace "`r", ''))
        }
        [System.IO.File]::WriteAllText((Join-Path $work 'state' 'calls'), '')
        if ($Bls) {
            [System.IO.File]::WriteAllText((Join-Path $work 'state' 'default'), "$Default`n")
            $kernels = @('6.12.0-209.119.7.el9uek.x86_64', '5.15.0-316.196.4.el9uek.x86_64')
            for ($i = 0; $i -lt 2; $i++) {
                Script:NgWrite (Join-Path $work 'root' 'boot' 'loader' 'entries' "m-$($kernels[$i]).conf") @("title Oracle Linux Server ($($kernels[$i]))", "linux /vmlinuz-$($kernels[$i])", "options $($Options[$i])")
            }
        }
        if ($DefaultGrub) { Script:NgWrite (Join-Path $work 'root' 'etc' 'default' 'grub') $DefaultGrub }
        if ($Grub2Cfg) { Script:NgWrite (Join-Path $work 'root' 'boot' 'grub2' 'grub.cfg') $script:fullCfg }
        if ($Esp) { Script:NgWrite (Join-Path $work 'root' 'boot' 'efi' 'EFI' $EspDir 'grub.cfg') $Esp }
        $work
    }

    function Script:NgRun {
        param([string]$Work, [string]$Script = 'nvme-fix.sh', [hashtable]$Env = @{})
        $bin = Script:NgUnix (Join-Path $Work 'bin')
        $all = @{ VMF_STUB_STATE = (Script:NgUnix (Join-Path $Work 'state')); VMF_TEST_ROOT = (Script:NgUnix (Join-Path $Work 'root')) }
        foreach ($k in $Env.Keys) { $all[$k] = $Env[$k] }
        $envWords = ($all.Keys | Sort-Object | ForEach-Object { "$_='$($all[$_])'" }) -join ' '
        $unixScript = Script:NgUnix (Join-Path $script:linux $Script)
        $out = Invoke-VmfTestBash -ArgumentList @('-c', "chmod +x '$bin'/*; PATH='$($bin):'`$PATH $envWords bash '$unixScript' 2>/dev/null")
        $json = ($out | Out-String).Trim()
        Test-Json -Json $json -SchemaFile $script:schemaFile -ErrorAction Stop | Should -BeTrue
        $json | ConvertFrom-Json
    }
    function Script:NgCheck($Doc, [string]$Name) { @($Doc.checks | Where-Object { $_.name -eq $Name }) | Select-Object -First 1 }
    function Script:NgText([string]$Work, [string[]]$Rel) { [System.IO.File]::ReadAllText((Join-Path $Work (Join-Path @Rel))) }
    function Script:NgEsp([string]$Work, [string]$Dir = 'redhat') { Script:NgText $Work @('root', 'boot', 'efi', 'EFI', $Dir, 'grub.cfg') }
    function Script:NgCalls([string]$Work) { Script:NgText $Work @('state', 'calls') }
    function Script:NgEntries([string]$Work) {
        @(Get-ChildItem (Join-Path $Work 'root' 'boot' 'loader' 'entries') -Filter '*.conf' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) })
    }
}

Describe 'NVME-FIX-EFI-GRUB-STUB-1: nvme-fix.sh adds nvme_core.io_timeout=240 without a change to the EFI grub.cfg or the default boot kernel' -Skip:(-not $script:bash) {
    AfterEach { if ($script:work -and (Test-Path $script:work)) { [System.IO.Directory]::Delete($script:work, $true) } }

    It 'Red Hat 9 family: grubby adds the argument to each boot entry, nothing runs grub2-mkconfig, and the ESP stub is the same byte for byte' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub -Grub2Cfg
        $before = Script:NgEsp $script:work
        $doc = Script:NgRun $script:work
        Script:NgEsp $script:work | Should -BeExactly $before
        $calls = Script:NgCalls $script:work
        $calls | Should -Not -Match 'grub2-mkconfig' -Because 'Oracle Linux 9: regenerating grub.cfg does not apply the change, and the ESP file must stay a stub'
        $calls | Should -Match 'grubby --update-kernel=ALL --args=nvme_core\.io_timeout=240'
        foreach ($e in Script:NgEntries $script:work) { $e | Should -Match '(?m)^options nvme_core\.io_timeout=240 ' }
        $c = Script:NgCheck $doc 'nvme_core.io_timeout'
        $c.status | Should -Be 'FIXED'
        $c.detail | Should -Match '2 of the 2 boot entries'
        (Script:NgCheck $doc 'EFI grub.cfg').status | Should -Be 'PASS'
        (Script:NgCheck $doc 'EFI grub.cfg').detail | Should -Match '/boot/efi/EFI/redhat/grub\.cfg'
        (Script:NgCheck $doc 'EFI grub.cfg').detail | Should -Not -Match 'vmf-ng-' -Because 'the path is the one on the machine'
        (Script:NgCheck $doc 'EFI grub.cfg').detail | Should -Match 'grub\.cfg, which only loads another grub\.cfg'
        $d = Script:NgCheck $doc 'default boot kernel'
        $d.status | Should -Be 'PASS'
        $d.detail | Should -Match '6\.12\.0-209\.119\.7'
        (Script:NgText $script:work @('state', 'default')).Trim() | Should -Be '/boot/vmlinuz-6.12.0-209.119.7.el9uek.x86_64'
        Script:NgText $script:work @('root', 'etc', 'default', 'grub') | Should -Match 'GRUB_CMDLINE_LINUX="nvme_core\.io_timeout=240 console=tty1'
        $doc.result | Should -Not -Be 'BLOCKED'
    }

    It 'run again, it changes nothing and says each entry has the argument' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $null = Script:NgRun $script:work
        [System.IO.File]::WriteAllText((Join-Path $script:work 'state' 'calls'), '')
        $doc = Script:NgRun $script:work
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'PASS'
        (Script:NgCheck $doc 'nvme_core.io_timeout').detail | Should -Match 'each of the 2 boot entries'
        Script:NgCalls $script:work | Should -Not -Match 'update-kernel'
        foreach ($e in Script:NgEntries $script:work) { ([regex]::Matches($e, 'nvme_core\.io_timeout=240')).Count | Should -Be 1 }
    }

    It 'the argument in /etc/default/grub alone is not enough on boot entry files: grubby adds it to the entries' {
        # The reading before this fix said "already 240" from /etc/default/grub
        # while no boot entry had it.
        $script:work = Script:NgWork -Bls -Esp $script:rhStub -DefaultGrub @('GRUB_CMDLINE_LINUX="nvme_core.io_timeout=240 console=tty1"')
        $doc = Script:NgRun $script:work
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'FIXED'
        foreach ($e in Script:NgEntries $script:work) { $e | Should -Match 'nvme_core\.io_timeout=240' }
        ([regex]::Matches((Script:NgText $script:work @('root', 'etc', 'default', 'grub')), 'nvme_core\.io_timeout=240')).Count | Should -Be 1
    }

    It 'one entry without the argument: grubby runs and the check counts that entry' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub -Options @('ro nvme_core.io_timeout=240', 'ro')
        $doc = Script:NgRun $script:work
        (Script:NgCheck $doc 'nvme_core.io_timeout').detail | Should -Match '1 of the 2 boot entries'
    }

    It 'a value that only starts with 240 is not 240' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub -Options @('ro nvme_core.io_timeout=2400', 'ro nvme_core.io_timeout=240')
        $doc = Script:NgRun $script:work
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'FIXED'
    }

    It 'grubby does not add the argument: the check fails and the preparation is BLOCKED' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $doc = Script:NgRun $script:work -Env @{ VMF_STUB_ARGS_FAIL = '1' }
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'FAIL'
        (Script:NgCheck $doc 'nvme_core.io_timeout').detail | Should -Match '2 of the 2 boot entries do not have it'
        $doc.result | Should -Be 'BLOCKED'
    }

    It 'the default boot kernel changes during the step: grubby sets it again, and the check says so' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $doc = Script:NgRun $script:work -Env @{ VMF_STUB_MOVES_DEFAULT = '1' }
        $d = Script:NgCheck $doc 'default boot kernel'
        $d.status | Should -Be 'FIXED'
        $d.detail | Should -Match '6\.12\.0-202\.76\.4\.2'
        (Script:NgText $script:work @('state', 'default')).Trim() | Should -Be '/boot/vmlinuz-6.12.0-209.119.7.el9uek.x86_64'
    }

    It 'the default boot kernel changes and cannot be set again: the check fails and the preparation is BLOCKED' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $doc = Script:NgRun $script:work -Env @{ VMF_STUB_MOVES_DEFAULT = '1'; VMF_STUB_SETDEFAULT_FAILS = '1' }
        $d = Script:NgCheck $doc 'default boot kernel'
        $d.status | Should -Be 'FAIL'
        $d.detail | Should -Match 'from /boot/vmlinuz-6\.12\.0-209\.119\.7\.el9uek\.x86_64 to /boot/vmlinuz-6\.12\.0-202\.76\.4\.2'
        $doc.result | Should -Be 'BLOCKED'
    }

    It 'grubby shows no boot entry: the check fails, never "already 240"' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $doc = Script:NgRun $script:work -Env @{ VMF_STUB_INFO_EMPTY = '1' }
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'FAIL'
        (Script:NgCheck $doc 'nvme_core.io_timeout').detail | Should -Match 'no boot entry'
        $doc.result | Should -Be 'BLOCKED'
    }

    It 'no default boot kernel is read: the check says not read, never a pass' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub -Default ''
        $doc = Script:NgRun $script:work
        $d = Script:NgCheck $doc 'default boot kernel'
        $d.status | Should -Be 'INFO'
        $d.detail | Should -Be 'not read'
    }

    It 'the default boot kernel is not read after the step: the check says not read, never a change' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $doc = Script:NgRun $script:work -Env @{ VMF_STUB_CLEARS_DEFAULT = '1' }
        $d = Script:NgCheck $doc 'default boot kernel'
        $d.status | Should -Be 'INFO'
        $d.detail | Should -Match '^not read after the preparation'
        $d.detail | Should -Match '6\.12\.0-209\.119\.7'
        Script:NgCalls $script:work | Should -Not -Match 'set-default'
    }

    It 'the fstab the step reads and rewrites is the one under the test folder, never the host file' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        Script:NgWrite (Join-Path $script:work 'root' 'etc' 'fstab') @('/dev/sda1 /data xfs defaults,nofail 0 2')
        $doc = Script:NgRun $script:work
        (Script:NgCheck $doc 'fstab UUID rewrite').status | Should -Be 'FIXED'
        Script:NgText $script:work @('root', 'etc', 'fstab') | Should -Match '^UUID=00000000-0000-4000-8000-0000000000aa /data '
        Test-Path (Join-Path $script:work 'root' 'etc' 'fstab.vmf-bak') | Should -BeTrue
    }

    It 'anything changes the ESP stub during the step: the check fails and the preparation is BLOCKED' {
        $script:work = Script:NgWork -Bls -Esp $script:rhStub
        $doc = Script:NgRun $script:work -Env @{ VMF_STUB_TOUCH_ESP = '1' }
        $e = Script:NgCheck $doc 'EFI grub.cfg'
        $e.status | Should -Be 'FAIL'
        $e.detail | Should -Match '/boot/efi/EFI/redhat/grub\.cfg'
        $doc.result | Should -Be 'BLOCKED'
    }

    It 'no grubby (SUSE): grub2-mkconfig makes /boot/grub2/grub.cfg again, and the SUSE stub on the ESP is the same' {
        $script:work = Script:NgWork -Esp $script:suseStub -EspDir 'sles' -Grub2Cfg
        $before = Script:NgEsp $script:work 'sles'
        $doc = Script:NgRun $script:work
        Script:NgEsp $script:work 'sles' | Should -BeExactly $before
        $calls = Script:NgCalls $script:work
        $calls | Should -Match 'grub2-mkconfig -o \S*/boot/grub2/grub\.cfg'
        $calls | Should -Not -Match 'grub2-mkconfig -o \S*/boot/efi/'
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'FIXED'
        (Script:NgCheck $doc 'EFI grub.cfg').status | Should -Be 'PASS'
        (Script:NgCheck $doc 'EFI grub.cfg').detail | Should -Match '/boot/efi/EFI/sles/grub\.cfg'
    }

    It 'no grubby, and the ESP file is a full configuration: grub2-mkconfig makes it again, as before' {
        $script:work = Script:NgWork -Esp $script:fullCfg -Grub2Cfg
        $doc = Script:NgRun $script:work
        Script:NgCalls $script:work | Should -Match 'grub2-mkconfig -o \S*/boot/efi/EFI/redhat/grub\.cfg'
        Script:NgEsp $script:work | Should -Match '### generated'
        Script:NgCheck $doc 'EFI grub.cfg' | Should -BeNullOrEmpty -Because 'a full file is made again on purpose'
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'FIXED'
    }

    It 'no grubby, and an ESP file that is neither a menu nor a stub: it is left as it is' {
        $script:work = Script:NgWork -Esp @('set timeout=5') -Grub2Cfg
        $before = Script:NgEsp $script:work
        $doc = Script:NgRun $script:work
        Script:NgEsp $script:work | Should -BeExactly $before
        Script:NgCalls $script:work | Should -Not -Match 'grub2-mkconfig -o \S*/boot/efi/'
        (Script:NgCheck $doc 'EFI grub.cfg').status | Should -Be 'PASS'
        (Script:NgCheck $doc 'EFI grub.cfg').detail | Should -Match 'which has no GRUB menu'
        (Script:NgCheck $doc 'EFI grub.cfg').detail | Should -Not -Match 'loads another' -Because 'each kind of file has its own words'
    }

    It 'no grubby and no grubenv: the default boot kernel is not read' {
        $script:work = Script:NgWork -Esp $script:suseStub -EspDir 'sles' -Grub2Cfg
        $doc = Script:NgRun $script:work
        (Script:NgCheck $doc 'default boot kernel').status | Should -Be 'INFO'
    }

    It 'no grubby: the saved_entry of the GRUB environment block is the default, and it is unchanged' {
        $script:work = Script:NgWork -Esp $script:suseStub -EspDir 'sles' -Grub2Cfg
        Script:NgWrite (Join-Path $script:work 'root' 'boot' 'grub2' 'grubenv') @('# GRUB Environment Block', 'saved_entry=SLES 15-SP6', '#####')
        $doc = Script:NgRun $script:work
        $d = Script:NgCheck $doc 'default boot kernel'
        $d.status | Should -Be 'PASS'
        $d.detail | Should -Match 'SLES 15-SP6'
    }
}

Describe 'NVME-FIX-EFI-GRUB-STUB-1: nvme-check.sh reads the argument where the machine keeps it' -Skip:(-not $script:bash) {
    AfterEach { if ($script:work -and (Test-Path $script:work)) { [System.IO.Directory]::Delete($script:work, $true) } }

    It 'boot entry files without the argument fail the reading, even when /etc/default/grub has it' {
        $script:work = Script:NgWork -Bls -DefaultGrub @('GRUB_CMDLINE_LINUX="nvme_core.io_timeout=240"')
        $doc = Script:NgRun $script:work -Script 'nvme-check.sh'
        $c = Script:NgCheck $doc 'nvme_core.io_timeout'
        $c.status | Should -Be 'FAIL'
        $c.detail | Should -Match '2 of the 2 boot entries'
    }

    It 'grubby shows no boot entry: the reading fails, never a pass' {
        $script:work = Script:NgWork -Bls
        $doc = Script:NgRun $script:work -Script 'nvme-check.sh' -Env @{ VMF_STUB_INFO_EMPTY = '1' }
        $c = Script:NgCheck $doc 'nvme_core.io_timeout'
        $c.status | Should -Be 'FAIL'
        $c.detail | Should -Match 'no boot entry'
    }

    It 'every boot entry with the argument passes the reading' {
        $script:work = Script:NgWork -Bls -Options @('ro nvme_core.io_timeout=240', 'nvme_core.io_timeout=240 ro')
        $doc = Script:NgRun $script:work -Script 'nvme-check.sh'
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'PASS'
    }

    It 'no grubby: /etc/default/grub with the argument passes, as before' {
        $script:work = Script:NgWork -DefaultGrub @('GRUB_CMDLINE_LINUX="nvme_core.io_timeout=240"')
        $doc = Script:NgRun $script:work -Script 'nvme-check.sh'
        (Script:NgCheck $doc 'nvme_core.io_timeout').status | Should -Be 'PASS'
    }
}

Describe 'NVME-FIX-EFI-GRUB-STUB-1: the shared grub block is the same in each script' {
    It 'nvme-check.sh and nvme-fix.sh hold one copy each, equal' {
        $blocks = foreach ($s in 'nvme-check.sh', 'nvme-fix.sh') {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:linux $s)) -replace "`r", ''
            $m = [regex]::Matches($text, '(?s)# >>> vmf-grub-arg\n.*?# <<< vmf-grub-arg')
            $m.Count | Should -Be 1 -Because "$s holds the block once"
            $m[0].Value
        }
        $blocks[0] | Should -BeExactly $blocks[1]
    }
}
