#!/usr/bin/env bash
# tests/test_resume_flow.sh — --resume from the command line to the wizard, and what
# has to survive on the target disk for it to work (chimeraos#6)
#
# No disk is touched: device names do not exist here, umount and mount are stubs.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _CHIMERA_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=1 TMPDIR="${T}"
: > "${LOG_FILE}"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}
assert_contains() {
    if [[ "$3" == *"$2"* ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — '$2' not in: ${3:0:300}"; (( FAIL++ )) || true
    fi
}

# _installer <commands> — install.sh with its functions, but without main: the last
# line of the script is replaced, so everything above it is the real thing.
_installer() {
    { sed '$d' "${SCRIPT_DIR}/install.sh"; echo "$1"; } > "${T}/install-under-test.sh"
    # SCRIPT_DIR is computed from the location of the script
    sed -i "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|" "${T}/install-under-test.sh"
    shift
    bash "${T}/install-under-test.sh" "$@" 2>&1 < /dev/null
}
assert_eq "the last line of install.sh is the call this test replaces" 'main "$@"' "$(tail -1 "${SCRIPT_DIR}/install.sh")"

echo "=== --resume does not overwrite the user's file ==="
echo "mine" > "${T}/mine.conf"
rc=0; out=$(bash "${SCRIPT_DIR}/install.sh" --resume --config "${T}/mine.conf" 2>&1 < /dev/null) || rc=$?
assert_eq "--resume with --config is refused" "1 mine" "${rc} $(cat "${T}/mine.conf")"
assert_contains "…with a reason" "cannot be combined with --config" "${out}"

echo "=== What main does with the result of the scan ==="
# _main <code of the scan> <found partition> [more stubs] — the real main in resume
# mode. The disk was /dev/sda when the config was written and it is /dev/sdb now.
_main() {
    _installer "${ACCOUNT-USERNAME=jan ROOT_PASSWORD_HASH=r USER_PASSWORD_HASH=u}; is_root() { ${ROOT:-true}; }; init_dialog() { :; }; ensure_dependencies() { :; }
        detect_esp() { ESP_PARTITIONS=(/dev/sdb1); }
        detect_installed_oses() { declare -gA DETECTED_OSES=(${OSES:-}); serialize_detected_oses; }
        try_resume_from_disk() {
            RESUME_PROBLEM='Several found.' RESUME_FOUND_PARTITION=$2 RESUME_FOUND_FSTYPE=ext4
            mkdir -p \"\${CHECKPOINT_DIR}\"; touch \"\${CHECKPOINT_DIR}/disks\"; echo \"DATA IN \${CHECKPOINT_DIR}\"
            printf '%s\\n' TARGET_DISK=/dev/sda ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 SWAP_TYPE=zram > \"\${CONFIG_FILE}\"; return $1; }
        infer_config_from_partition() { [[ -z \"\${INFER_FAILS:-}\" ]] || return 1; ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 TARGET_DISK=/dev/sda SWAP_TYPE=zram; }
        lsblk() { [[ \"\$1\" != -nsrpo ]] || echo \"\$(_partition_to_disk \"\${*: -1}\") disk\"; }
        cryptsetup() { return 4; }; dialog_msgbox() { return 1; }; run_wizard() { echo WIZARD; TARGET_DISK=\${WIZARD_DISK:-/dev/sdc}; ROOT_PARTITION=\${WIZARD_ROOT:-}; }; release_mountpoint() { :; }
        screen_progress() { echo \"SCHEME \${PARTITION_SCHEME:-} reuse=\${ESP_REUSE:-} windows=\${WINDOWS_DETECTED:-0} swap=\${SWAP_TYPE:-}\"; echo \"PROGRESS \${MODE} root=\${ROOT_PARTITION:-} esp=\${ESP_PARTITION:-} disk=\${TARGET_DISK} \$(command ls \"\${CHECKPOINT_DIR}\" 2>/dev/null) config=\$(grep -c ESP_PARTITION=./dev/sdb1 \"\${CONFIG_FILE}\")\"; }
        run_post_install() { :; }; ${3:-} main" --resume || echo "CODE $?"
}
_progress() { grep -o 'PROGRESS.*' <<< "$1" || true; }
# dialog_msgbox answers Esc all along: on a window that only informs it is no error
out=$(_main 0 /dev/sdb2)
assert_eq "config found: goes on with the names of today" "PROGRESS resume root=/dev/sdb2 esp=/dev/sdb1 disk=/dev/sdb disks config=1" "$(_progress "${out}")"
out=$(_main 1 /dev/sdb2)
assert_eq "config worked out: the same" "PROGRESS resume root=/dev/sdb2 esp=/dev/sdb1 disk=/dev/sdb disks config=1" "$(_progress "${out}")"
out=$(_main 0 /dev/sdb7)
assert_contains "config of another partition: stop" "CODE 1" "${out}"
assert_eq "…without going on" "" "$(_progress "${out}")"
assert_contains "…with a reason" "does not match the disks" "${out}"
dir=$(sed -n 's/^DATA IN //p' <<< "${out}")
assert_contains "what was copied off the disk lies in a directory of its own" "${T}/chimera-resume-data." "${dir}"
assert_eq "…which does not outlive the run" "no" "$([[ -e "${dir%/*}" ]] && echo yes || echo no)"
assert_eq "…and the usual places stay empty" "" "$(command ls -d "${CHECKPOINT_DIR}" "${CONFIG_FILE}" 2>/dev/null || true)"
out=$(INFER_FAILS=1 WIZARD_DISK=/dev/sdb WIZARD_ROOT=/dev/sdb2 _main 1 /dev/sdb2)
assert_contains "wizard, that partition kept: still a resume" "PROGRESS resume root=/dev/sdb2" "${out}"
out=$(INFER_FAILS=1 _main 1 /dev/sdb2 "NON_INTERACTIVE=1;")
assert_contains "wizard with nobody to fill it in: stop, with a reason" "nobody to ask. Nothing was changed" "${out}"
assert_eq "…without opening it" "0" "$(grep -c 'WIZARD\|PROGRESS' <<< "${out}" || true)"
out=$(INFER_FAILS=1 _main 1 /dev/sdb2)
assert_eq "wizard, another disk: a new installation without the old checkpoints" "PROGRESS full root= esp= disk=/dev/sdc" \
    "$(_progress "${out}" | sed 's/esp=[^ ]*/esp=/; s/  *config=.*//')"
# The one that could not be looked into can be the right one, so it is said where the
# user is about to say yes
_shows='RESUME_UNREADABLE=/dev/sda7; dialog_msgbox() { echo "BOX $2"; };'
assert_contains "a partition that cannot be mounted is named before going on" "cannot be mounted: /dev/sda7" "$(_main 0 /dev/sdb2 "${_shows}" | grep BOX)"
assert_contains "…also when the config is worked out" "cannot be mounted: /dev/sda7" "$(_main 1 /dev/sdb2 "${_shows}" | grep BOX)"
assert_contains "a subvolume that is left out is said there too, by its place" "will not be mounted: /srv" \
    "$(_main 1 /dev/sdb2 "${_shows} infer_config_from_partition() { SUBVOLUMES_LEFT_ALONE=' /srv'; ROOT_PARTITION=/dev/sdb2 ESP_PARTITION=/dev/sdb1 TARGET_DISK=/dev/sdb; };" | grep BOX)"
assert_contains "…also before the wizard" "will not be mounted: /srv" \
    "$(_main 1 /dev/sdb2 "${_shows} infer_config_from_partition() { SUBVOLUMES_LEFT_ALONE=' /srv'; return 1; };" | grep BOX)"
assert_contains "…or filled in with the wizard" "cannot be mounted: /dev/sda7" "$(INFER_FAILS=1 _main 1 /dev/sdb2 "${_shows}" | grep BOX)"
# The config is lost and Windows is on the same disk, next to the root. The auto scheme
# would have erased it, so this is a dual-boot; without that GRUB does not look for it.
_scheme() { grep -o 'SCHEME.*' <<< "$1" || true; }
_infers='infer_config_from_partition() { ROOT_PARTITION=/dev/sdb2 ESP_PARTITION=/dev/sdb1 TARGET_DISK=/dev/sdb; RESUME_HAS_CONFIG=0; _infer_partition_scheme; };'
out=$(OSES="[/dev/sdb3]=Windows [/dev/sdb2]=Chimera" _main 1 /dev/sdb2 "${_infers}")
assert_eq "worked out next to another system on the same disk: dual-boot" "SCHEME dual-boot reuse=yes windows=1 swap=zram" "$(_scheme "${out}")"
out=$(OSES="[/dev/sdb2]=Chimera" _main 1 /dev/sdb2 "${_infers}")
assert_eq "…the half-installed system is not another system" "SCHEME auto reuse= windows=0 swap=zram" "$(_scheme "${out}")"
out=$(OSES="[/dev/sdc3]=Windows" _main 1 /dev/sdb2 "${_infers}")
assert_eq "…and one on another disk says nothing about this one" "SCHEME auto reuse= windows=1 swap=zram" "$(_scheme "${out}")"
# The accounts phase stops without a password, and every --resume came to the same place again
_asks='NON_INTERACTIVE=0; has_terminal() { :; }; screen_user_config() { echo ASKED; USERNAME=ewa ROOT_PASSWORD_HASH=r USER_PASSWORD_HASH=u; };'
_order() { grep -oE 'ASKED|PROGRESS' <<< "$1" | paste -sd' ' - || true; }
assert_eq "worked out, and nobody knows the passwords: asked before going on" "ASKED PROGRESS" "$(_order "$(ACCOUNT=: _main 1 /dev/sdb2 "${_asks}")")"
assert_eq "…the same with a config that has none" "ASKED PROGRESS" "$(_order "$(ACCOUNT=: _main 0 /dev/sdb2 "${_asks}")")"
assert_eq "…the accounts are made already: not asked" "PROGRESS" "$(_order "$(ACCOUNT=: _main 1 /dev/sdb2 "${_asks} infer_config_from_partition() { touch \"\${CHECKPOINT_DIR}/users\"; ROOT_PARTITION=/dev/sdb2 ESP_PARTITION=/dev/sdb1 TARGET_DISK=/dev/sdb SWAP_TYPE=zram; };")")"
assert_contains "…nobody to ask: stops with the reason" "nobody could log in" "$(ACCOUNT=: _main 1 /dev/sdb2)"
# Before the fstab phase nothing names the swap partition this installation has made. Taken for
# zram, it lay there unused.
_disk() { echo 'infer_config_from_partition() { ROOT_PARTITION=/dev/sdb2 ESP_PARTITION=/dev/sdb1 TARGET_DISK=/dev/sdb; }; lsblk() { case "$*" in
    -nsrpo*) echo "$(_partition_to_disk "${*: -1}") disk" ;;
    *PATH,TYPE,FSTYPE*) printf "%s\n" "/dev/sdb disk" "/dev/sdb1 part vfat" "/dev/sdb2 part ext4" '"$1"' ;;
    *PATH,FSTYPE*) printf "%s\n" "/dev/sdb1 vfat" "/dev/sdb2 ext4" '"$2"' ;; esac; };'; }
assert_contains "a swap partition next to our root and ESP, and nothing else: it is used" "swap=partition" "$(_main 1 /dev/sdb2 "$(_disk '"/dev/sdb3 part swap"' '"/dev/sdb3 swap"')")"
assert_contains "…next to somebody else's partition: it may be theirs" "swap=zram" "$(_main 1 /dev/sdb2 "$(_disk '"/dev/sdb3 part swap" "/dev/sdb4 part ntfs"' '"/dev/sdb3 swap"')")"
assert_contains "…there is none: what the wizard offers first" "swap=zram" "$(_main 1 /dev/sdb2 "$(_disk '' '')")"
rm -f "${CONFIG_FILE}"
out=$(_main 2 "")
assert_contains "nothing found: stop" "No interrupted installation was found" "${out}"
assert_eq "…and no wizard: --resume does not lead to partitioning" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"
out=$(ROOT=false _main 0 /dev/sdb2)
assert_contains "not root: said before anything is looked for" "Must run as root" "${out}"
assert_eq "…and nothing is" "0" "$(grep -c 'DATA IN' <<< "${out}" || true)"
out=$(_main 3 "")
assert_contains "no answer: stop with the reason" "Several found. Nothing was changed" "${out}"
assert_eq "…no wizard either" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"

echo "=== A dry run leaves a real installation alone ==="
mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/disks"; echo "real" > "${CONFIG_FILE}"
out=$(_installer 'run_configuration_wizard() { config_save "${CONFIG_FILE}"; }
    screen_progress() { checkpoint_clear; checkpoint_set preflight; echo "MP ${MOUNTPOINT}"; }
    run_post_install() { :; }; main' --dry-run)
assert_eq "checkpoints and config are as they were" "disks real" "$(command ls "${CHECKPOINT_DIR}") $(cat "${CONFIG_FILE}")"
assert_eq "it works in a directory of its own" "0" "$(grep -c "MP ${MOUNTPOINT}\$" <<< "${out}" || true)"
assert_eq "…and removes it" "" "$(find "${T}" -maxdepth 1 -name 'chimera-dry-run.*')"
rm -rf "${CHECKPOINT_DIR}" "${CONFIG_FILE}"

# ---------------------------------------------------------------------------
for _m in constants logging utils resume dialog config hardware disk bootstrap preset; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/summary.sh"
umount() { echo "umount ${*: -1}" >> "${T}/umounts"; }
swapoff() { :; }
cryptsetup() { return 4; }
unset SWAP_TYPE SWAP_PARTITION

echo "=== The resume data survives the bootstrap ==="
source "${TUI_DIR}/progress.sh"
# The target is emptied before the bootstrap, and by then it holds the checkpoints,
# the config and the log. Without the log directory the next message ended the run.
_bootstrap() {
    (
        rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}"/{tmp,home,usr/old}; : > "${T}/umounts"
        export PROC_MOUNTS="${T}/mounts"
        printf '%s\n' "/dev/zz2 ${MOUNTPOINT} btrfs rw 0 0" "/dev/zz2 ${MOUNTPOINT}/home btrfs rw 0 0" > "${PROC_MOUNTS}"
        # umount takes the line away, unless it is told to fail
        umount() { echo "umount ${*: -1}" >> "${T}/umounts"; [[ -n "${STUCK:-}" ]] || sed -i "\\| ${*: -1} |d" "${PROC_MOUNTS}"; }
        LOG_FILE="${T}/outer.log" CHECKPOINT_DIR="${T}/cp"; echo "before" > "${LOG_FILE}"
        mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/disks"; for v in ${LATER:-}; do touch "${CHECKPOINT_DIR}/${v}"; done
        mountpoint() { [[ "${*: -1}" == "${MOUNTPOINT}" ]]; }; get_uuid() { echo "uuid"; }; has_network() { return 0; }
        mount_filesystems() { echo "mount_filesystems" >> "${T}/umounts"; }
        chimera-bootstrap() {
            if [[ "$1" == -h ]]; then echo "${HELP-  -f       Force installation}"; return 0; fi
            if [[ "$1" == -f ]]; then shift; elif [[ -n "$(find "$1" ! -type d)" ]]; then echo "NOT EMPTY" >> "${T}/umounts"; fi
            [[ -z "${NET_DOWN:-}" ]] || return 1
            echo "bootstrap" >> "${T}/umounts"; mkdir -p "${MOUNTPOINT}/usr/lib"; touch "${MOUNTPOINT}/usr/lib/os-release"; }
        log_relocate_to_target; checkpoint_migrate_to_target; _save_config_to_target
        bootstrap_install; checkpoint_set bootstrap; einfo "after"
    ) >/dev/null 2>&1 && echo "done" || echo "died"
}
assert_eq "something stays mounted: stop before deleting through it" "died yes" "$(STUCK=1 _bootstrap) $([[ -e "${MOUNTPOINT}/usr/old" ]] && echo yes || echo no)"
rm -rf "${T}"/*-stash.*
assert_eq "the phase gets to its end" "done" "$(_bootstrap)"
NET_DOWN=1 _bootstrap >/dev/null
assert_eq "the network fails in the middle: --resume still has what it needs" "disks yes" \
    "$(command ls "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" | paste -sd' ' -) $([[ -s "${MOUNTPOINT}${CONFIG_ON_TARGET}" ]] && echo yes || echo no)"
LATER="bootstrap kernel users" _bootstrap >/dev/null
assert_eq "phases whose work was just deleted are to run again" "bootstrap disks" "$(command ls "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" | paste -sd' ' -)"
HELP="" _bootstrap >/dev/null
assert_eq "an older chimera-bootstrap gets an empty target, the data comes back after it" "umount ${MOUNTPOINT}/home|bootstrap|mount_filesystems disks" \
    "$(paste -sd'|' "${T}/umounts") $(command ls "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" | grep -x disks)"
_bootstrap >/dev/null
assert_eq "no copy is left in /tmp" "" "$(find "${T}" -maxdepth 1 -name '*-stash.*')"
assert_eq "checkpoints and config are on the target" "bootstrap disks yes" \
    "$(command ls "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" | paste -sd' ' -) $([[ -s "${MOUNTPOINT}${CONFIG_ON_TARGET}" ]] && echo yes || echo no)"
assert_eq "the log goes on, with what was in it before" "1 1" \
    "$(grep -c '^before' "${MOUNTPOINT}/var/log/chimera-installer.log") $(grep -c 'after' "${MOUNTPOINT}/var/log/chimera-installer.log")"
assert_eq "leftovers of an earlier attempt do not" "no" "$([[ -e "${MOUNTPOINT}/usr/old" ]] && echo yes || echo no)"
assert_eq "what the cleanup has unmounted (@home) is mounted again before the bootstrap" \
    "umount ${MOUNTPOINT}/home|mount_filesystems|bootstrap" "$(paste -sd'|' "${T}/umounts")"

echo "=== unmount_filesystems does unmount ==="
_unmount() {
    ( export PROC_MOUNTS="${T}/mounts"; : > "${T}/umounts"
      printf '%s\n' "/dev/zz2 ${MOUNTPOINT} ext4 rw 0 0" "/dev/zz1 ${MOUNTPOINT}/efi vfat rw 0 0" "/dev/zz9 /other ext4 rw 0 0" > "${PROC_MOUNTS}"
      unmount_filesystems >/dev/null 2>&1; paste -sd'|' "${T}/umounts" )
}
assert_eq "nested first, the root last, nothing else" "umount ${MOUNTPOINT}/efi|umount ${MOUNTPOINT}" "$(_unmount)"
# Under set -e, as in install.sh: the log goes away together with the target
set +e; ( set -e; LOG_FILE="${T}/gone/var/log/x.log"; _unmount >/dev/null; einfo "still here" ) > /dev/null 2>"${T}/err"; rc=$?; set -e
assert_eq "messages after that do not end the run, although their log is gone" "0 1" "${rc} $(grep -c 'still here' "${T}/err" || true)"
_other_root() { ( mountpoint() { return 0; }; findmnt() { echo "/dev/zz7[/@]"; }; ROOT_PARTITION=/dev/zz2 FILESYSTEM=ext4; mount_filesystems ) 2>&1 || echo "CODE $?"; }
assert_contains "a root of another disk left at the mount point is not taken for ours" "CODE 1" "$(_other_root)"
assert_contains "…and it says which" "holds '/dev/zz7'" "$(_other_root)"

echo "=== What is mounted, on a live system without findmnt ==="
_no_findmnt() { ( command() { [[ "$*" == "-v findmnt" ]] && return 1; builtin command "$@"; }; export PROC_MOUNTS="${T}/mounts"
    printf '%s\n' "tmpfs / tmpfs rw 0 0" "/dev/zz2 ${MOUNTPOINT} ext4 rw 0 0" > "${PROC_MOUNTS}"; _mounted_root_device ); }
assert_eq "read from /proc/mounts" "/dev/zz2" "$(_no_findmnt)"

echo "=== Wizard opened by --resume: disk screen (chimeraos#6) ==="
# _screen <answers...> — one pass; prints the questions, then the result
_screen() {
    (
        ANSWERS="${T}/answers"; printf '%s\n' "$@" > "${ANSWERS}"; : > "${T}/said"
        _next() { head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { echo "menu:$1" >> "${T}/said"; [[ "$1" != *ESP* ]] || printf '%s\n' "${@:2}" > "${T}/esps"; _next; }
        dialog_inputbox() { echo "type:$1" >> "${T}/said"; _next; }
        dialog_msgbox() { echo "box:$1" >> "${T}/said"; }
        dialog_yesno() { echo "ask:$1" >> "${T}/said"; }
        lsblk() { if [[ "$1" == -nsrpo ]]; then echo "$(_partition_to_disk "${*: -1}") disk"; elif [[ "$*" == "-lnpo PATH,FSTYPE "* ]]; then printf '%s swap\n' ${SWAPS:-}
                  elif [[ "$*" == "-lnpo PATH,TYPE,FSTYPE "* ]]; then printf '%s\n' "/dev/dysk disk" "/dev/dysk1 part vfat" "/dev/dysk5 part ext4" ${FOREIGN:+"/dev/dysk4 part ${FOREIGN}"} ${SWAPS:+"${SWAPS} part swap"}; fi; }
        _get_partition_info_for_dialog() { part_items=(/dev/dysk2 "x"); declare -gA DANGEROUS_PARTITIONS=(); }
        AVAILABLE_DISKS=("dysk|60G|test|sata" "stary|60G|test|sata") LINUX_DETECTED=1 WINDOWS_DETECTED=0 LIVE_MEDIUM_DISK=""
        RESUME_FSTAB="${FSTAB:-}"; declare -gA DETECTED_OSES=(); if [[ -n "${OS_ON:-}" ]]; then DETECTED_OSES["${OS_ON}"]=Windows; fi
        read -ra ESP_PARTITIONS <<< "${ESPS:-}"; unset PARTITION_SCHEME ESP_REUSE SHRINK_PARTITION
        ROOT_PARTITION="${RESUME_FOUND_PARTITION:-}" ESP_PARTITION="${READ_ESP:-}" SWAP_PARTITION="${READ_SWAP:-}" ROOT_UUID=old
        _LUKS_PASSPHRASE=old
        disk_get_free_space_mib() { echo 999999; }
        SWAP_TYPE="${READ_TYPE:-}" SWAP_SIZE_MIB=""; [[ -n "${SWAP_TYPE}" ]] || unset SWAP_TYPE
        resume_remember; if [[ -n "${PRESET_TYPE:-}" ]]; then SWAP_TYPE="${PRESET_TYPE}" SWAP_SIZE_MIB=7; fi
        while [[ -s "${ANSWERS}" ]]; do
            before=$(wc -l < "${ANSWERS}"); rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
            [[ $(wc -l < "${ANSWERS}") -lt ${before} ]] || break
        done
        if [[ -n "${SHOW_SWAP:-}" ]]; then echo "${SWAP_TYPE:-unknown}:${SWAP_PARTITION:-}${SWAP_SIZE_MIB:+ ${SWAP_SIZE_MIB}}"; exit 0; fi
        echo "$(paste -sd'|' "${T}/said") => rc=${rc} ${PARTITION_SCHEME:-} esp=${ESP_PARTITION:-} root=${ROOT_PARTITION:-} swap=${SWAP_PARTITION:-} uuid=${ROOT_UUID:-}${_LUKS_PASSPHRASE:+ passphrase}"
    )
}
export RESUME_FOUND_PARTITION=/dev/dysk5
assert_eq "the disk it was found on: goes on with that partition, asks for no scheme" \
    "menu:Select Target Disk|box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5 swap=/dev/dysk3 uuid=old passphrase" \
    "$(READ_ESP=/dev/dysk1 READ_SWAP=/dev/dysk3 _screen /dev/dysk)"
assert_contains "next to Windows on the same disk: dual-boot, or GRUB would not list it" "=> rc=0 dual-boot esp=/dev/dysk1 root=/dev/dysk5" \
    "$(OS_ON=/dev/dysk4 READ_ESP=/dev/dysk1 _screen /dev/dysk)"
assert_contains "the half-installed system itself is not another one" "=> rc=0 auto esp=/dev/dysk1" "$(OS_ON=/dev/dysk5 READ_ESP=/dev/dysk1 _screen /dev/dysk)"
assert_contains "a system on another disk says nothing about how this one was divided" "=> rc=0 auto esp=/dev/dysk1" "$(OS_ON=/dev/stary4 READ_ESP=/dev/dysk1 _screen /dev/dysk)"
_read_swap() { SHOW_SWAP=1 READ_ESP=/dev/dysk1 _screen /dev/dysk; }
assert_eq "swap known from fstab: a preset does not change it" "partition:/dev/dysk3" "$(READ_TYPE=partition READ_SWAP=/dev/dysk3 PRESET_TYPE=file _read_swap)"
assert_eq "swap not known, a swap partition on a disk that was only ours: it was asked for" "partition:/dev/dysk3" "$(SWAPS=/dev/dysk3 _read_swap)"
assert_eq "…next to an encrypted partition it can be of the system in there" "unknown:" "$(FOREIGN=crypto_LUKS SWAPS=/dev/dysk3 _read_swap)"
assert_eq "…next to another system nobody knows whose it is" "unknown:" "$(SWAPS=/dev/dysk3 OS_ON=/dev/dysk4 _read_swap)"
assert_eq "no swap partition: still not known, the screen asks" "unknown:" "$(_read_swap)"
assert_eq "the only ESP of the disk is taken when nothing says which" \
    "menu:Select Target Disk|box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5 swap= uuid=old passphrase" \
    "$(ESPS="/dev/dysk1 /dev/inny1" _screen /dev/dysk)"
assert_eq "fstab names one that is not connected: not replaced by another" \
    "menu:Select Target Disk|box:ESP Not Connected => rc=1  esp= root=/dev/dysk5 swap= uuid=old passphrase" \
    "$(ESPS=/dev/dysk1 FSTAB='UUID=GONE /boot/efi vfat x 0 2' _screen /dev/dysk)"
assert_eq "an ESP on another disk means dual-boot" \
    "menu:Select Target Disk|menu:Which ESP Does This Installation Use?|box:Resuming => rc=0 dual-boot esp=/dev/inny1 root=/dev/dysk5 swap= uuid=old passphrase" \
    "$(ESPS=/dev/inny1 _screen /dev/dysk /dev/inny1)"
assert_eq "another disk: asks, and nothing of the old installation is left" \
    "menu:Select Target Disk|ask:Different Disk|menu:Partition Scheme|ask:WARNING: Data Destruction => rc=0 auto esp= root= swap= uuid=" \
    "$(READ_ESP=/dev/dysk1 READ_SWAP=/dev/dysk3 _screen /dev/stary auto)"
assert_contains "another disk by mistake, then the right one: still resumes" \
    "box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5 swap=/dev/dysk3" \
    "$(READ_ESP=/dev/dysk1 READ_SWAP=/dev/dysk3 _screen /dev/stary auto /dev/dysk)"
# The old disk was promised to stay as it is, so its ESP is never taken silently
out=$(WINDOWS_ESP=/dev/dysk1 ESPS="/dev/dysk1 /dev/stary1" _screen /dev/stary dual-boot /dev/stary1 new)
assert_eq "another disk chosen, Windows ESP on the old one: asks which" "1" "$(grep -c 'menu:Select ESP' <<< "${out}" || true)"
assert_eq "…and says what would happen" "1" "$(grep -c 'INTERRUPTED installation will be replaced' "${T}/esps" || true)"
unset RESUME_FOUND_PARTITION
assert_eq "without --resume nothing changes: Windows ESP is taken without a question" "0" \
    "$(grep -c 'menu:Select ESP\|Different Disk\|Resuming' <<< "$(WINDOWS_ESP=/dev/dysk1 ESPS=/dev/dysk1 _screen /dev/dysk dual-boot new)" || true)"

echo "=== Summary when an installation is being continued ==="
# _summary <found partition> — the questions asked, then the filesystem it ends with
_summary() {
    (
        RESUME_FOUND_PARTITION="$1" RESUME_FOUND_FSTYPE=xfs ROOT_PARTITION=/dev/dysk5 TARGET_DISK=/dev/dysk
        PARTITION_SCHEME=auto FILESYSTEM=ext4; declare -A DETECTED_OSES=()
        validate_config() { :; }; LUKS_ENABLED=no; dialog_gauge() { cat >/dev/null; }; sleep() { :; }
        dialog_msgbox() { echo "$1" >> "${T}/said"; }; dialog_yesno() { echo "ask: $1" >> "${T}/said"; }
        dialog_inputbox() { echo "type: $1" >> "${T}/said"; echo YES; }
        : > "${T}/said"; screen_summary >/dev/null 2>&1; echo "$(paste -sd'|' "${T}/said") ${FILESYSTEM}"
    )
}
assert_eq "no talk of erasing, and the filesystem that is on the disk" "Installation Summary|ask: Resume Installation xfs" "$(_summary /dev/dysk5)"
assert_eq "a new installation is confirmed as before" "Installation Summary|WARNING|type: Confirm Installation ext4" "$(_summary "")"


echo "=== --install with a file that has no passwords ==="
# A preset has none unless asked for. The disk would be erased and nobody could log in.
printf '%s\n' "KEYMAP='pl'" "USERNAME='jan'" > "${T}/preset.conf"
# _account <file> <what the screen for the account does> [options] — how far it gets, and the file after it
_account() {
    { _installer 'take_lock() { :; }; init_dialog() { :; }; run_post_install() { :; }; dialog_msgbox() { :; }; is_root() { :; }; has_terminal() { [[ -z "${ALONE:-}" ]]; }
        screen_user_config() { echo ASKED; '"$2"'; }
        screen_progress() { echo "STARTS ${USERNAME:-nobody} ${ROOT_PASSWORD_HASH:-none} ${USER_PASSWORD_HASH:-none}"; }; main "$@"' --install --config "$1" "${@:3}" || true; } |
        grep -oE 'ASKED|STARTS .*|no account in it|Nothing was changed' | paste -sd' ' -
}
ANSWERS="USERNAME=ewa ROOT_PASSWORD_HASH='\$6\$r' USER_PASSWORD_HASH='\$6\$u'"
_ask() { NON_INTERACTIVE=0 _account "$@"; }
assert_eq "asked before the disk is touched, and it goes on with the answers" 'ASKED STARTS ewa $6$r $6$u' "$(_ask "${T}/preset.conf" "${ANSWERS}")"
assert_eq "…which are not written into the preset" "0" "$(grep -c PASSWORD "${T}/preset.conf" || true)"
assert_eq "…given up: nothing happens" "ASKED Nothing was changed" "$(_ask "${T}/preset.conf" "return 1")"
assert_eq "…Enter in the empty fields is no answer: asked again" 'ASKED ASKED STARTS ewa $6$r $6$u' \
    "$(_ask "${T}/preset.conf" 'if [[ -e "'"${T}"'/again" ]]; then '"${ANSWERS}"'; else touch "'"${T}"'/again"; USERNAME=ewa; fi')"
assert_eq "…but not for ever: a password that cannot be made is no reason to ask again and again" "ASKED ASKED ASKED Nothing was changed" "$(_ask "${T}/preset.conf" :)"
assert_eq "no terminal, so every question would answer itself: stops" "no account in it Nothing was changed" "$(ALONE=1 _ask "${T}/preset.conf" :)"
# What lies in /tmp is not about this disk, and is deleted a moment later
mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/users"
assert_eq "a checkpoint left by another run does not answer for it" "no account in it Nothing was changed" "$(_account "${T}/preset.conf" : --non-interactive)"
rm -f "${CHECKPOINT_DIR}/users"
assert_eq "nobody to ask: stops" "no account in it Nothing was changed" "$(_account "${T}/preset.conf" : --non-interactive)"
printf '%s\n' "ROOT_PASSWORD_HASH='\$6\$a'" "USER_PASSWORD_HASH='\$6\$b'" >> "${T}/preset.conf"
assert_eq "all there: no question" 'STARTS jan $6$a $6$b' "$(_ask "${T}/preset.conf" :)"
echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
