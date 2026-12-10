#!/bin/bash
# nvme-fix.sh - Linux NVMe preparation (VmMigrationFactory). Idempotent.
# Fixes: nvme driver into initrd/initramfs, nvme_core.io_timeout=240 (grubby on
# each boot entry, else /etc/default/grub; an EFI grub.cfg that only loads
# another grub.cfg is never written - NVME-FIX-EFI-GRUB-STUB-1),
# fstab /dev/sd* and azure-scsi paths rewritten to UUID (with backup), and,
# where LVM uses a devices file, a one-time start task that finds each
# physical volume on its NVMe device ID (VOLUMES-ONLINE-1).
# Emits ONE JSON object per schemas/guest-output.schema.json.
# result: FIXED | NO_CHANGE | BLOCKED
VMF_VERSION="1.3.0"
SCRIPT_NAME="nvme-fix.sh"

CHECKS="[]"
CHANGED=0
BLOCKED_MSG=""

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\n\r'; }

add_check() { # name status detail
    local n s d
    n=$(json_escape "$1"); s=$(json_escape "$2"); d=$(json_escape "$3")
    CHECKS=$(printf '%s' "$CHECKS" | sed 's/\]$//')
    if [ "$CHECKS" = "[" ]; then
        CHECKS="[{\"name\":\"$n\",\"status\":\"$s\",\"detail\":\"$d\"}]"
    else
        CHECKS="$CHECKS,{\"name\":\"$n\",\"status\":\"$s\",\"detail\":\"$d\"}]"
    fi
    [ "$2" = "FIXED" ] && CHANGED=1
    [ "$2" = "FAIL" ] && BLOCKED_MSG="$1: $3"
}

emit() {
    local os
    os=$(json_escape "$DISTRO_PRETTY")
    printf '{"schema":"vmf.guest/2","script":"%s","version":"%s","os":"%s","result":"%s","checks":%s,"warnings":[]' \
        "$SCRIPT_NAME" "$VMF_VERSION" "$os" "$1" "$CHECKS"
    if [ -n "$2" ]; then printf ',"error":"%s"' "$(json_escape "$2")"; fi
    printf '}\n'
}

DISTRO="unknown"; DISTRO_PRETTY="unknown"
if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO="$ID"; DISTRO_PRETTY="${PRETTY_NAME:-$ID}"
fi
add_check "distro" "INFO" "$DISTRO_PRETTY"

# --- ADE guard: refuse to prep an ADE-encrypted VM ---
if [ -d /var/lib/azure_disk_encryption_config ] && [ -n "$(ls -A /var/lib/azure_disk_encryption_config 2>/dev/null)" ]; then
    add_check "azure disk encryption" "FAIL" "ADE config present - NVMe unsupported with ADE"
    emit "BLOCKED" "$BLOCKED_MSG"
    exit 0
fi

# --- 1. NVMe driver in initrd/initramfs ---
in_initrd() {
    case "$DISTRO" in
        ubuntu|debian) lsinitramfs /boot/initrd.img-* 2>/dev/null | grep -q nvme ;;
        *) lsinitrd 2>/dev/null | grep -q nvme ;;
    esac
}
builtin_nvme() { grep -qs "CONFIG_BLK_DEV_NVME=y" "/boot/config-$(uname -r)"; }

if in_initrd || builtin_nvme; then
    add_check "nvme in initrd" "PASS" ""
else
    case "$DISTRO" in
        ubuntu|debian)
            update-initramfs -u -k all >/dev/null 2>&1
            if in_initrd; then add_check "nvme in initrd" "FIXED" "update-initramfs"; else add_check "nvme in initrd" "FAIL" "update-initramfs did not add nvme"; fi ;;
        rhel|centos|rocky|almalinux|sles|suse|ol|fedora)
            mkdir -p /etc/dracut.conf.d
            echo 'add_drivers+=" nvme nvme-core "' > /etc/dracut.conf.d/vmf-nvme.conf
            dracut -f >/dev/null 2>&1
            if in_initrd; then add_check "nvme in initrd" "FIXED" "dracut add_drivers"; else add_check "nvme in initrd" "FAIL" "dracut did not add nvme"; fi ;;
        *)
            add_check "nvme in initrd" "FAIL" "unsupported distro '$DISTRO'" ;;
    esac
fi

# --- 2. nvme_core.io_timeout=240 ---
# >>> vmf-grub-arg
# NVME-FIX-EFI-GRUB-STUB-1: the same text in nvme-check.sh and nvme-fix.sh -
# a test holds the copies equal. On Red Hat 8 and 9 and their rebuilds, each
# kernel has its own boot entry in /boot/loader/entries (Boot Loader
# Specification), with its own kernel arguments, and grubby reads and changes
# them. Oracle Linux 9 (docs.oracle.com, "About the GRUB 2 Bootloader"):
# "Persistent kernel command-line changes must be made with grubby.
# Regenerating /boot/grub2/grub.cfg from /etc/default/grub won't apply those
# changes." The tests run under a folder of their own; on a machine it is empty.
GRUB_ROOT="${VMF_TEST_ROOT:-}"
# yes when grubby is on the machine and the machine has a boot entry file.
vmf_grub_bls() {
    command -v grubby >/dev/null 2>&1 || { echo no; return 0; }
    if ls "$GRUB_ROOT"/boot/loader/entries/*.conf >/dev/null 2>&1; then echo yes; else echo no; fi
}
# "<entries> <entries without nvme_core.io_timeout=240>", from grubby.
vmf_grub_arg_count() {
    local args all without
    args=$(grubby --info=ALL 2>/dev/null | grep '^args=')
    all=$(printf '%s\n' "$args" | grep -c '^args=')
    without=$(printf '%s\n' "$args" | grep '^args=' | grep -E -v -c '[" ]nvme_core\.io_timeout=240([" ]|$)')
    echo "$all $without"
}
# <<< vmf-grub-arg

# NVME-FIX-EFI-GRUB-STUB-1, measured in the lab 2026-12-09 (Oracle Linux 9.7,
# Generation 2): this step wrote a full configuration over
# /boot/efi/EFI/redhat/grub.cfg. On Red Hat 9 and its rebuilds that file only
# finds /boot/grub2/grub.cfg and loads it (Oracle Linux 9: "an initial
# configuration file at /boot/efi/EFI/redhat/grub.cfg is used to help direct
# GRUB 2 to the correct device and location of the main GRUB2 configuration
# file"). With the full file there, GRUB read its environment from the EFI
# system partition, found none, lost saved_entry, started entry 0 - an old
# kernel that was gone - and stopped at the menu. The grub2 package of Red Hat
# 9 refuses that write only for /boot/efi/EFI/redhat on Red Hat itself, so it
# does not protect Oracle Linux. SUSE also writes a file that only loads
# another grub.cfg.
# full: the file has a menu (menuentry, submenu or blscfg). stub: no menu, and
# it loads another grub.cfg (configfile or source). other: neither. This step
# makes a full file again, and never changes a stub or an other.
vmf_grub_cfg_kind() {
    if grep -Eqs '^[[:space:]]*(menuentry|submenu|blscfg)([[:space:]]|$)' "$1"; then echo full
    elif grep -Eqs '^[[:space:]]*(configfile|source)[[:space:]].*grub\.cfg' "$1"; then echo stub
    else echo other; fi
}
vmf_sum() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" 2>/dev/null | cut -d' ' -f1
    else cksum "$1" 2>/dev/null | cut -d' ' -f1-2; fi
}
# The default boot kernel (grubby), else the saved_entry of the GRUB
# environment block, else nothing: not read.
vmf_default_kernel() {
    if command -v grubby >/dev/null 2>&1; then grubby --default-kernel 2>/dev/null | head -n 1; return 0; fi
    local env
    for env in "$GRUB_ROOT/boot/grub2/grubenv" "$GRUB_ROOT/boot/grub/grubenv"; do
        if [ -f "$env" ]; then sed -n 's/^saved_entry=//p' "$env" | head -n 1; return 0; fi
    done
}
ESP_CFGS=(); ESP_KINDS=(); ESP_SUMS=()
for efi_cfg in "$GRUB_ROOT"/boot/efi/EFI/*/grub.cfg; do
    [ -f "$efi_cfg" ] || continue
    ESP_CFGS+=("$efi_cfg"); ESP_KINDS+=("$(vmf_grub_cfg_kind "$efi_cfg")"); ESP_SUMS+=("$(vmf_sum "$efi_cfg")")
done
DEFAULT_BEFORE=$(vmf_default_kernel)
IO_ARG="nvme_core.io_timeout=240"
GRUB_DEFAULT_FILE="$GRUB_ROOT/etc/default/grub"
# Adds the argument to /etc/default/grub, for the kernels installed later and
# a later grub2-mkconfig. Prints added, there, failed or none (no file).
vmf_grub_default_add() {
    [ -f "$GRUB_DEFAULT_FILE" ] || { echo none; return 0; }
    if grep -qs "$IO_ARG" "$GRUB_DEFAULT_FILE"; then echo there; return 0; fi
    [ -e "$GRUB_DEFAULT_FILE.vmf-bak" ] || cp "$GRUB_DEFAULT_FILE" "$GRUB_DEFAULT_FILE.vmf-bak"
    if grep -q '^GRUB_CMDLINE_LINUX=' "$GRUB_DEFAULT_FILE"; then
        sed -i 's/^GRUB_CMDLINE_LINUX="/GRUB_CMDLINE_LINUX="nvme_core.io_timeout=240 /' "$GRUB_DEFAULT_FILE"
    else
        sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="/GRUB_CMDLINE_LINUX_DEFAULT="nvme_core.io_timeout=240 /' "$GRUB_DEFAULT_FILE"
    fi
    if grep -qs "$IO_ARG" "$GRUB_DEFAULT_FILE"; then echo added; else echo failed; fi
}

if [ "$(vmf_grub_bls)" = "yes" ]; then
    # Boot entry files: grubby adds the argument to each entry, and no
    # configuration file is made again.
    read -r bls_all bls_without <<< "$(vmf_grub_arg_count)"
    if [ "$bls_all" -eq 0 ]; then
        add_check "nvme_core.io_timeout" "FAIL" "grubby --info=ALL shows no boot entry"
    elif [ "$bls_without" -eq 0 ]; then
        add_check "nvme_core.io_timeout" "PASS" "already 240 in each of the $bls_all boot entries"
    else
        grubby --update-kernel=ALL --args="$IO_ARG" >/dev/null 2>&1
        read -r bls_all2 bls_without2 <<< "$(vmf_grub_arg_count)"
        if [ "$bls_all2" -gt 0 ] && [ "$bls_without2" -eq 0 ]; then
            default_note=""
            case "$(vmf_grub_default_add)" in
                added) default_note=" The product also added it to /etc/default/grub (backup: grub.vmf-bak)." ;;
                failed) default_note=" The product could not add it to /etc/default/grub." ;;
            esac
            add_check "nvme_core.io_timeout" "FIXED" "grubby added $IO_ARG to $bls_without of the $bls_all boot entries.$default_note"
        else
            add_check "nvme_core.io_timeout" "FAIL" "grubby did not add $IO_ARG: $bls_without2 of the $bls_all2 boot entries do not have it"
        fi
    fi
elif grep -qs "$IO_ARG" "$GRUB_DEFAULT_FILE" "$GRUB_ROOT/etc/grub.conf" "$GRUB_ROOT/boot/grub/grub.cfg" "$GRUB_ROOT/boot/grub2/grub.cfg" "$GRUB_ROOT/proc/cmdline" 2>/dev/null; then
    add_check "nvme_core.io_timeout" "PASS" "already 240"
elif [ -f "$GRUB_DEFAULT_FILE" ]; then
    added=$(vmf_grub_default_add)
    if command -v update-grub >/dev/null 2>&1; then update-grub >/dev/null 2>&1
    elif command -v grub2-mkconfig >/dev/null 2>&1; then
        [ -f "$GRUB_ROOT/boot/grub2/grub.cfg" ] && grub2-mkconfig -o "$GRUB_ROOT/boot/grub2/grub.cfg" >/dev/null 2>&1
        for i in "${!ESP_CFGS[@]}"; do
            [ "${ESP_KINDS[$i]}" = "full" ] && grub2-mkconfig -o "${ESP_CFGS[$i]}" >/dev/null 2>&1
        done
    fi
    if [ "$added" = "added" ]; then
        add_check "nvme_core.io_timeout" "FIXED" "added to grub cmdline (backup: grub.vmf-bak)"
    else
        add_check "nvme_core.io_timeout" "FAIL" "sed edit did not take"
    fi
else
    add_check "nvme_core.io_timeout" "FAIL" "no /etc/default/grub found"
fi

# Each grub.cfg on the EFI system partition that this step does not make
# again (a stub or an other) is the same as before this step. Each file is
# named with what it is.
esp_kept=""; esp_changed=""
for i in "${!ESP_CFGS[@]}"; do
    [ "${ESP_KINDS[$i]}" = "full" ] && continue
    shown="${ESP_CFGS[$i]#"$GRUB_ROOT"}"
    if [ "${ESP_KINDS[$i]}" = "stub" ]; then shown="$shown, which only loads another grub.cfg"
    else shown="$shown, which has no GRUB menu and loads no other grub.cfg"; fi
    if [ "$(vmf_sum "${ESP_CFGS[$i]}")" = "${ESP_SUMS[$i]}" ]; then esp_kept="${esp_kept:+$esp_kept; }$shown"
    else esp_changed="${esp_changed:+$esp_changed; }$shown"; fi
done
if [ -n "$esp_changed" ]; then
    add_check "EFI grub.cfg" "FAIL" "The preparation changed $esp_changed."
elif [ -n "$esp_kept" ]; then
    add_check "EFI grub.cfg" "PASS" "unchanged: $esp_kept."
fi

# The default boot kernel is the same as before this step: the kernel that an
# operator set, or that kernel-update.sh set for Update the kernel.
DEFAULT_AFTER=$(vmf_default_kernel)
if [ -z "$DEFAULT_BEFORE" ]; then
    add_check "default boot kernel" "INFO" "not read"
elif [ -z "$DEFAULT_AFTER" ]; then
    add_check "default boot kernel" "INFO" "not read after the preparation (before: $DEFAULT_BEFORE)"
elif [ "$DEFAULT_AFTER" = "$DEFAULT_BEFORE" ]; then
    add_check "default boot kernel" "PASS" "$DEFAULT_BEFORE, the same as before the preparation"
elif command -v grubby >/dev/null 2>&1 && grubby --set-default "$DEFAULT_BEFORE" >/dev/null 2>&1 && [ "$(vmf_default_kernel)" = "$DEFAULT_BEFORE" ]; then
    add_check "default boot kernel" "FIXED" "The preparation changed the default boot kernel to $DEFAULT_AFTER. grubby set $DEFAULT_BEFORE again."
else
    add_check "default boot kernel" "FAIL" "The preparation changed the default boot kernel from $DEFAULT_BEFORE to $DEFAULT_AFTER."
fi

# --- 3. fstab: rewrite fragile device names to UUID ---
# FSTAB is under the tests' own folder when they run (VMF_TEST_ROOT), so a
# test never reads or writes the fstab of the host. On a machine it is /etc/fstab.
FSTAB="${VMF_TEST_ROOT:-}/etc/fstab"
if grep -Eqs '^[^#]*(/dev/sd[a-z][0-9]*|/dev/disk/azure/scsi[0-9]*/lun[0-9]*)' "$FSTAB"; then
    cp "$FSTAB" "$FSTAB.vmf-bak"
    fixed=0; skipped=0
    tmp=$(mktemp)
    while IFS= read -r line; do
        case "$line" in
            \#*|"") echo "$line" >> "$tmp"; continue ;;
        esac
        device=$(echo "$line" | awk '{print $1}')
        if echo "$device" | grep -Eq '^/dev/sd[a-z][0-9]*$|^/dev/disk/azure/scsi[0-9]*/lun[0-9]*'; then
            uuid=$(blkid -s UUID -o value "$device" 2>/dev/null)
            if [ -n "$uuid" ]; then
                echo "$line" | sed "s|$device|UUID=$uuid|" >> "$tmp"; fixed=$((fixed+1))
            else
                echo "$line" >> "$tmp"; skipped=$((skipped+1))
            fi
        else
            echo "$line" >> "$tmp"
        fi
    done < "$FSTAB"
    mv "$tmp" "$FSTAB"
    chmod 644 "$FSTAB"
    if [ "$skipped" -gt 0 ]; then
        add_check "fstab UUID rewrite" "FAIL" "$fixed rewritten, $skipped device(s) had no resolvable UUID (backup: fstab.vmf-bak)"
    else
        add_check "fstab UUID rewrite" "FIXED" "$fixed entr(y/ies) rewritten to UUID (backup: fstab.vmf-bak)"
    fi
else
    add_check "fstab device names" "PASS" "no fragile SCSI references"
fi

# --- 4. LVM devices file: a one-time task for the first start on NVMe ---
# VOLUMES-ONLINE-1, found in the final lab 2026-11-13 (Oracle Linux 9.7): the
# devices file names each physical volume by its device ID, and on NVMe the
# same disk has another one, so LVM did not use the PV and /var/crash was not
# mounted. The NVMe device ID does not exist until the machine starts on its
# new size, so nothing can be written for it now. A task installed here runs
# at that start - after the root file system is writable, before fstab is
# mounted - finds each PV on its new device (lvmdevices --update --refresh,
# or --delpvid and --adddev on an older lvm2), activates the volume groups and
# removes itself, after one start whatever it found. The devices file is copied
# once, before its first change. To undo it:
# systemctl disable vmf-lvm-devices-refresh.service, then delete the two files.
# >>> vmf-lvm-facts
# VOLUMES-ONLINE-1: the same text in every guest script that has it - a test
# holds every copy equal. lvmdevices(8): with use_devicesfile=1 and the file
# present, LVM uses only the devices the file lists, each by a device ID
# (sys_wwid first). A disk made from a snapshot, and the same disk on NVMe,
# has another device ID, so LVM does not use its physical volume: pvs shows
# nothing, and fstab cannot mount a volume of that volume group.
vmf_lvm_devfile() {
    if [ -n "${VMF_LVM_DEVICES_FILE:-}" ]; then printf '%s' "$VMF_LVM_DEVICES_FILE"; return 0; fi
    local name
    name=$(lvmconfig --typeconfig full --valuesonly devices/devicesfile 2>/dev/null | tr -d '" ')
    [ -n "$name" ] || name="system.devices"
    printf '/etc/lvm/devices/%s' "$name"
}
# yes, no, or nolvm.
vmf_lvm_inuse() {
    command -v pvs >/dev/null 2>&1 || { echo nolvm; return 0; }
    local v
    v=$(lvmconfig --typeconfig full --valuesonly devices/use_devicesfile 2>/dev/null | tr -d '" ')
    if [ "$v" = "1" ] && [ -f "$(vmf_lvm_devfile)" ]; then echo yes; else echo no; fi
}
# The PVID of each physical volume the devices file lists.
vmf_lvm_file_pvids() {
    grep -o 'PVID=[^ ]*' "$(vmf_lvm_devfile)" 2>/dev/null | sed 's/^PVID=//' | grep -v -x -F 'none' | grep . | sort -u
}
# The PVID of each physical volume LVM uses now.
vmf_lvm_seen_pvids() {
    pvs --noheadings -o pv_uuid 2>/dev/null | tr -d ' -' | grep . | sort -u
}
# Each PVID the devices file lists that LVM does not use now.
vmf_lvm_missing() {
    local seen id
    seen=$(vmf_lvm_seen_pvids)
    for id in $(vmf_lvm_file_pvids); do
        printf '%s\n' "$seen" | grep -qx "$id" || printf '%s\n' "$id"
    done
}
# The fact, in the words the engine reads (Get-VmfLvmDevicesFileFact).
vmf_lvm_fact() {
    local total missing count
    case "$(vmf_lvm_inuse)" in
        nolvm) echo "LVM is not installed"; return 0 ;;
        no) echo "not in use"; return 0 ;;
    esac
    total=$(vmf_lvm_file_pvids | grep -c .)
    missing=$(vmf_lvm_missing | tr '\n' ' ' | sed 's/ *$//')
    if [ -z "$missing" ]; then
        echo "in use ($(vmf_lvm_devfile)): $total physical volume(s), every one found"
    else
        count=$(vmf_lvm_missing | grep -c .)
        echo "in use ($(vmf_lvm_devfile)): $total physical volume(s), $count not found: $missing"
    fi
}
# <<< vmf-lvm-facts
# >>> vmf-lvm-task
# VOLUMES-ONLINE-V5-1: the same text in nvme-fix.sh (a move to NVMe) and
# lvm-devices-task.sh (a move to v5 or Bsv2) - a test holds them equal.
# The tests install under a folder of their own. On a machine it is empty.
LVM_TASK="${VMF_TEST_ROOT:-}/usr/local/sbin/vmf-lvm-devices-refresh.sh"
LVM_UNIT="${VMF_TEST_ROOT:-}/etc/systemd/system/vmf-lvm-devices-refresh.service"
if [ "$(vmf_lvm_inuse)" = "yes" ] && [ -n "$(vmf_lvm_file_pvids)" ]; then
    lvm_had=0
    [ -f "$LVM_UNIT" ] && [ -f "$LVM_TASK" ] && lvm_had=1
    mkdir -p "$(dirname "$LVM_TASK")" "$(dirname "$LVM_UNIT")"
    cat > "$LVM_TASK" <<'LVMTASKEOF'
#!/bin/bash
# Installed by VmMigrationFactory (VOLUMES-ONLINE-1). Runs once, at the first
# start after the move: it finds each LVM physical volume
# of the devices file on its new device ID, activates the volume groups, and
# removes itself - also when a PV is still not found, which the journal (tag
# vmf-lvm-devices-refresh) names.
set -u
UNIT="vmf-lvm-devices-refresh.service"
log() { logger -t vmf-lvm-devices-refresh "$1" 2>/dev/null || true; }
# >>> vmf-lvm-facts
# VOLUMES-ONLINE-1: the same text in every guest script that has it - a test
# holds every copy equal. lvmdevices(8): with use_devicesfile=1 and the file
# present, LVM uses only the devices the file lists, each by a device ID
# (sys_wwid first). A disk made from a snapshot, and the same disk on NVMe,
# has another device ID, so LVM does not use its physical volume: pvs shows
# nothing, and fstab cannot mount a volume of that volume group.
vmf_lvm_devfile() {
    if [ -n "${VMF_LVM_DEVICES_FILE:-}" ]; then printf '%s' "$VMF_LVM_DEVICES_FILE"; return 0; fi
    local name
    name=$(lvmconfig --typeconfig full --valuesonly devices/devicesfile 2>/dev/null | tr -d '" ')
    [ -n "$name" ] || name="system.devices"
    printf '/etc/lvm/devices/%s' "$name"
}
# yes, no, or nolvm.
vmf_lvm_inuse() {
    command -v pvs >/dev/null 2>&1 || { echo nolvm; return 0; }
    local v
    v=$(lvmconfig --typeconfig full --valuesonly devices/use_devicesfile 2>/dev/null | tr -d '" ')
    if [ "$v" = "1" ] && [ -f "$(vmf_lvm_devfile)" ]; then echo yes; else echo no; fi
}
# The PVID of each physical volume the devices file lists.
vmf_lvm_file_pvids() {
    grep -o 'PVID=[^ ]*' "$(vmf_lvm_devfile)" 2>/dev/null | sed 's/^PVID=//' | grep -v -x -F 'none' | grep . | sort -u
}
# The PVID of each physical volume LVM uses now.
vmf_lvm_seen_pvids() {
    pvs --noheadings -o pv_uuid 2>/dev/null | tr -d ' -' | grep . | sort -u
}
# Each PVID the devices file lists that LVM does not use now.
vmf_lvm_missing() {
    local seen id
    seen=$(vmf_lvm_seen_pvids)
    for id in $(vmf_lvm_file_pvids); do
        printf '%s\n' "$seen" | grep -qx "$id" || printf '%s\n' "$id"
    done
}
# The fact, in the words the engine reads (Get-VmfLvmDevicesFileFact).
vmf_lvm_fact() {
    local total missing count
    case "$(vmf_lvm_inuse)" in
        nolvm) echo "LVM is not installed"; return 0 ;;
        no) echo "not in use"; return 0 ;;
    esac
    total=$(vmf_lvm_file_pvids | grep -c .)
    missing=$(vmf_lvm_missing | tr '\n' ' ' | sed 's/ *$//')
    if [ -z "$missing" ]; then
        echo "in use ($(vmf_lvm_devfile)): $total physical volume(s), every one found"
    else
        count=$(vmf_lvm_missing | grep -c .)
        echo "in use ($(vmf_lvm_devfile)): $total physical volume(s), $count not found: $missing"
    fi
}
# <<< vmf-lvm-facts
# >>> vmf-lvm-refresh
# VOLUMES-ONLINE-1: the same text in every guest script that has it - a test
# holds every copy equal. lvmdevices(8): "lvmdevices --update --refresh"
# finds each physical volume of the devices file on its new device, by its
# PVID. An lvm2 with no --refresh (before 2.03.23), or a PV the refresh does
# not find: --delpvid takes out the entry with the old device ID, and --adddev
# adds the device that holds that PV now. Only a PVID the file lists is ever
# added, so a disk the file kept out stays out. The file is copied once, to
# <file>.vmf-bak, before the first change; a copy that is there is kept.
# Prints none, refresh, adddev or failed.
vmf_lvm_refresh() {
    local f how pvid dev
    f=$(vmf_lvm_devfile)
    if [ -z "$(vmf_lvm_missing)" ]; then echo none; return 0; fi
    [ -e "$f.vmf-bak" ] || cp -p "$f" "$f.vmf-bak" 2>/dev/null
    how=failed
    if lvmdevices --help 2>&1 | grep -q -- '--refresh'; then
        lvmdevices --update --refresh >/dev/null 2>&1
        [ -z "$(vmf_lvm_missing)" ] && how=refresh
    fi
    if [ "$how" = failed ]; then
        for pvid in $(vmf_lvm_missing); do
            dev=$(pvs --devicesfile "" --noheadings -o pv_name,pv_uuid 2>/dev/null | awk -v want="$pvid" '{ u = $2; gsub(/-/, "", u); if (u == want) { print $1; exit } }')
            [ -n "$dev" ] || continue
            lvmdevices --delpvid "$pvid" >/dev/null 2>&1
            lvmdevices --adddev "$dev" >/dev/null 2>&1
        done
        [ -z "$(vmf_lvm_missing)" ] && how=adddev
    fi
    echo "$how"
}
# <<< vmf-lvm-refresh
HOW=none
if [ "$(vmf_lvm_inuse)" = "yes" ]; then
    # The disks must be known to udev before LVM looks for them.
    if command -v udevadm >/dev/null 2>&1; then udevadm settle --timeout=60 >/dev/null 2>&1; fi
    HOW=$(vmf_lvm_refresh)
    log "devices file $(vmf_lvm_devfile): $HOW"
    # -aay is the activation a start does: it keeps auto_activation_volume_list.
    vgchange -aay >/dev/null 2>&1
fi
# Once only: a start that ran the refresh ends the task, whatever it found.
# A PV still not found is left for Verifying, which finds the volume not
# mounted and rolls the move back. What stays: the copy <file>.vmf-bak and
# this line in the journal.
if [ "$HOW" = "failed" ]; then
    log "not found on any device: $(vmf_lvm_missing | tr '\n' ' '). The devices file and its copy <file>.vmf-bak stay as they are."
fi
systemctl disable "$UNIT" >/dev/null 2>&1
rm -f "${VMF_TEST_ROOT:-}/etc/systemd/system/$UNIT" "$0"
log "done, and removed itself"
exit 0
LVMTASKEOF
    chmod 755 "$LVM_TASK"
    cat > "$LVM_UNIT" <<'LVMUNITEOF'
[Unit]
Description=Find the LVM physical volumes on their new device IDs once, after the move (VmMigrationFactory)
DefaultDependencies=no
After=systemd-remount-fs.service systemd-udev-trigger.service
Before=local-fs-pre.target
Wants=local-fs-pre.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vmf-lvm-devices-refresh.sh
TimeoutStartSec=180

[Install]
WantedBy=sysinit.target
LVMUNITEOF
    if systemctl enable vmf-lvm-devices-refresh.service >/dev/null 2>&1; then
        if [ "$lvm_had" -eq 1 ]; then
            add_check "lvm devices file" "PASS" "vmf-lvm-devices-refresh.service is installed and enabled ($(vmf_lvm_fact))"
        else
            add_check "lvm devices file" "FIXED" "The product installed vmf-lvm-devices-refresh.service. At the first start after the move, the task finds each physical volume by its new device ID. Then the task removes itself. $(vmf_lvm_fact)."
        fi
    else
        add_check "lvm devices file" "FAIL" "The product could not enable vmf-lvm-devices-refresh.service. $(vmf_lvm_fact)."
    fi
else
    add_check "lvm devices file" "PASS" "$(vmf_lvm_fact)"
fi
# <<< vmf-lvm-task
if [ -n "$BLOCKED_MSG" ]; then emit "BLOCKED" "$BLOCKED_MSG"
elif [ "$CHANGED" -eq 1 ]; then emit "FIXED"
else emit "NO_CHANGE"; fi
exit 0
