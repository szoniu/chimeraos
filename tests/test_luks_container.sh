#!/usr/bin/env bash
# tests/test_luks_container.sh — whose LUKS container is it (void#45, void#46)
#
# An old header on the partition must not be opened instead of formatted, and an open
# mapping of our name on another disk must never be formatted. Commands are stubs.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _CHIMERA_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=1
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config disk; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/disk_select.sh"
# Not /dev/mapper: this machine may have a cryptroot of its own
MAPPER_DIR="${T}/mapper"; mkdir -p "${MAPPER_DIR}" "${T}/busy"; : > "${T}/busy/${LUKS_NAME}"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

blkid() { echo crypto_LUKS; }                       # a header everywhere
lsblk() { if [[ "$1" == -nsrpo ]]; then echo "$(_partition_to_disk "${*: -1}") disk"; fi; }
# The open container of our name: on partition ${ON}, or none
cryptsetup() { echo "cryptsetup $*" >> "${T}/done"; [[ "$1" == status && -n "${ON:-}" ]] || return 4; printf '  device:  %s\n' "${ON}"; }

echo "=== An old header on the partition (void#45) ==="
_plan() {
    ( TARGET_DISK=/dev/dysk PARTITION_SCHEME="$1" ROOT_PARTITION="${2:-}" ESP_PARTITION=/dev/dysk1 FILESYSTEM=ext4 SWAP_TYPE=none LUKS_ENABLED=yes
      LUKS_PARTITION="${3:-}"; unset SHRINK_PARTITION
      if [[ "$1" == auto ]]; then disk_plan_auto; else disk_plan_dualboot; fi >/dev/null 2>&1
      printf '%s\n' "${DISK_ACTIONS[@]}" | sed 's/.*|||//' | awk '/^cryptsetup/ { print $2 } /^mkfs.ext4/ { print $1, $NF } /^bash/ { print }' | paste -sd'|'; echo "on ${LUKS_PARTITION}" ) | paste -sd' '
}
assert_eq "whole disk: a new container" "luksFormat|luksOpen|mkfs.ext4 /dev/mapper/cryptroot on /dev/dysk2" "$(_plan auto)"
assert_eq "dual-boot on an existing partition: a new container too" "luksFormat|luksOpen|mkfs.ext4 /dev/mapper/cryptroot on /dev/dysk5" "$(_plan dual-boot /dev/dysk5)"
assert_eq "…also when the config names the mapping from an earlier attempt" "luksFormat|luksOpen|mkfs.ext4 /dev/mapper/cryptroot on /dev/dysk5" \
    "$(_plan dual-boot /dev/mapper/cryptroot /dev/dysk5)"
assert_eq "…but without the partition it stops while nothing is planned" "stopped" \
    "$( ( TARGET_DISK=/dev/dysk PARTITION_SCHEME=dual-boot ROOT_PARTITION=/dev/mapper/cryptroot ESP_PARTITION=/dev/dysk1 FILESYSTEM=ext4 LUKS_ENABLED=yes
          unset LUKS_PARTITION SHRINK_PARTITION; disk_plan_dualboot ) >/dev/null 2>&1 && echo planned || echo stopped )"
# It used to be opened, so a wrong passphrase saved it by luck. Now it is formatted
# like anything else — after typing ERASE.
_dangerous() {
    ( lsblk() { printf '%s\n' "dysk 60G" "dysk1 1G vfat" "dysk2 20G crypto_LUKS" "dysk3 20G ext4 dane" "dysk4 9G LVM2_member"; }
      declare -A DETECTED_OSES=(); declare -a part_items=()
      _get_partition_info_for_dialog /dev/dysk /dev/dysk1
      printf '%s\n' "${!DANGEROUS_PARTITIONS[@]}" | sort | paste -sd' ' )
}
assert_eq "choosing an encrypted partition or LVM takes typing ERASE" "/dev/dysk2 /dev/dysk4" "$(_dangerous)"

echo "=== Our name, somebody else's container (void#46) ==="
_ours() { ( ON="$1" PARTITION_SCHEME="$2" LUKS_PARTITION="${3:-}" TARGET_DISK=/dev/dysk; if _mapping_is_ours; then echo ours; else echo theirs; fi ); }
assert_eq "whole disk, container on it" "ours" "$(_ours /dev/dysk2 auto)"
assert_eq "whole disk, container on another one" "theirs" "$(_ours /dev/inny2 auto)"
assert_eq "…whose name begins like ours" "theirs" "$(_ours /dev/dyskb2 auto)"
assert_eq "dual-boot, the partition being replaced" "ours" "$(_ours /dev/dysk5 dual-boot /dev/dysk5)"
assert_eq "dual-boot without encryption, over a container left open by an earlier attempt" "ours" "$(ROOT_PARTITION=/dev/dysk5 _ours /dev/dysk5 dual-boot)"
assert_eq "dual-boot, another system on the same disk" "theirs" "$(_ours /dev/dysk3 dual-boot /dev/dysk5)"
assert_eq "nothing is open" "theirs" "$(_ours "" auto)"

_busy() { ( MAPPER_DIR="${T}/busy" LUKS_ENABLED="$1" ON=/dev/inny2; _refuse_busy_mapping ) >/dev/null 2>"${T}/err" && echo goes on || echo stops; }
assert_eq "the name is taken: stop before anything is written" "stops 1" "$(_busy yes) $(grep -c 'in use by another disk (/dev/inny2)' "${T}/err")"
assert_eq "no encryption chosen: not our business" "goes on" "$(_busy no)"
assert_eq "the name is free" "goes on" "$( ( LUKS_ENABLED=yes; _refuse_busy_mapping ) >/dev/null 2>&1 && echo goes on || echo stops )"
# The real disk_execute_plan: nothing of the plan may run
out=$( ( MAPPER_DIR="${T}/busy" LUKS_ENABLED=yes ON=/dev/inny2 TARGET_DISK=/dev/dysk PARTITION_SCHEME=auto FILESYSTEM=ext4 SWAP_TYPE=none
         cleanup_target_disk() { echo cleanup; }; release_mountpoint() { :; }; try() { echo "RUN $1"; }
         disk_execute_plan ) 2>/dev/null || echo stopped )
assert_eq "the plan stops after the cleanup" "cleanup stopped" "$(grep -v INFO <<< "${out}" | paste -sd' ')"
# An open mapping is a block device. Any will do: it is only looked at, cryptsetup is a stub.
NODE=$(find /dev -type b 2>/dev/null | head -1) || true
if [[ -b "${NODE:-}" ]]; then
    mkdir -p "${T}/open"; ln -s "${NODE}" "${T}/open/${LUKS_NAME}"
    _open() { ( MAPPER_DIR="${T}/open" LUKS_ENABLED=yes LUKS_PARTITION="${NODE}" ON="$1"; : > "${T}/done"
                if luks_open_for_resume >/dev/null 2>&1; then echo "accepted"; else echo "refused"; fi; grep -c 'cryptsetup open' "${T}/done" ) | paste -sd' '; }
    assert_eq "--resume: an open mapping on our partition is taken" "accepted 0" "$(_open "${NODE}")"
    assert_eq "--resume: one of the same name elsewhere is not" "refused 0" "$(_open /dev/inny2)"
else
    echo "  SKIP: no block device on this machine"
fi

echo "=== The exit trap ==="
_trap() {
    { sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"; echo 'mountpoint() { return 1; }; luks_close() { echo CLOSED; }; RESUME_FOUND_PARTITION=/dev/mapper/cryptroot'; echo "$1; exit 1"; } > "${T}/trap.sh"
    bash "${T}/trap.sh" 2>/dev/null </dev/null | grep -c CLOSED || true
}
assert_eq "a container this run has opened is closed" "1" "$(_trap '_LUKS_OPENED=1')"
assert_eq "one that was open before is not" "0" "$(_trap ':')"

echo "=== A mistyped passphrase ==="
# _types <answers...> — the code wants a block device; nothing here opens it
BLK=$(command lsblk -dnpo NAME 2>/dev/null | head -1) || true
if [[ -b "${BLK:-}" ]]; then
    _types() {
        ( LUKS_NAME=no-such-name LUKS_ENABLED=yes LUKS_PARTITION="${BLK}" _LUKS_PASSPHRASE="${KNOWN:-}"; printf '%s\n' "$@" > "${T}/answers"; : > "${T}/tried"
          dialog_passwordbox() { head -1 "${T}/answers"; sed -i 1d "${T}/answers"; }
          cryptsetup() { local p; p=$(cat); echo "${p}" >> "${T}/tried"; [[ "${p}" == good ]]; }
          if luks_open_for_resume >/dev/null 2>&1; then echo "opened"; else echo "gave up"; fi; paste -sd, "${T}/tried" ) | paste -sd' '
    }
    assert_eq "asks again" "opened bad,good" "$(_types bad good)"
    assert_eq "…three times at most" "gave up a,b,c" "$(_types a b c good)"
    assert_eq "one known from the scan is not asked about" "gave up old" "$(KNOWN=old _types good)"
else
    echo "  SKIP: no block device on this machine"
fi

echo "=== Only our container is closed ==="
_closes() {
    ( ON="$1" LUKS_ENABLED=yes LUKS_PARTITION=/dev/dysk2 SWAP_TYPE=none; export PROC_MOUNTS=/dev/null
      findmnt() { echo "${MOUNTED_FROM:-}"; }; luks_close() { echo "close ${1:-cryptroot}"; }
      unmount_filesystems 2>/dev/null )
}
assert_eq "ours" "close cryptroot" "$(_closes /dev/dysk2)"
assert_eq "the same name on another disk stays open" "" "$(_closes /dev/inny2)"
assert_eq "mounted from a container of an earlier attempt: that one" "close cryptroot" "$(MOUNTED_FROM=/dev/mapper/cryptroot _closes /dev/inny2)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
