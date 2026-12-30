#!/usr/bin/env bash
# tests/test_efi_entry.sh — the firmware has to be told about THIS partition (void#57)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/bootloader.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

mkdir -p "${T}/sys/class/block/vdz1"; echo 1 > "${T}/sys/class/block/vdz1/partition"
# _grub <what efibootmgr lists> — what the GRUB phase asks of the firmware, or says
_grub() {
    ( export SYSFS="${T}/sys"; ESP_PARTITION=/dev/vdz1 ENTRIES="$1" LUKS_ENABLED=no PARTITION_SCHEME=auto
      blkid() { [[ -n "${NO_UUID:-}" ]] || echo "${UUID:-new-uuid}"; }
      whole_disk_of() { echo /dev/vdz; }; mountpoint() { return 0; }; apk_install() { :; }
      chroot_exec() {
          case "$1" in
              "efibootmgr -v") printf '%s\n' "${ENTRIES}" ;;
              grub-install*|efibootmgr*) echo "$1" >&3 ;;
          esac
      }
      try() { shift; "$@"; }; ewarn() { echo "WARN $*" >&3; }
      _install_grub ) 3>&1 >/dev/null 2>&1 | tail -n +2
}
OLD='Boot0002* chimera	HD(1,GPT,old-uuid,0x800,0x100000)/\EFI\chimera\grubx64.efi'
NEW='Boot0002* chimera	HD(1,GPT,NEW-UUID,0x800,0x100000)/\EFI\chimera\grubx64.efi'
OTHER='Boot0003* debian	HD(1,GPT,new-uuid,0x800,0x100000)/\EFI\debian\shimx64.efi'
ADD="efibootmgr -q -c -d '/dev/vdz' -p 1 -L chimera -l '\\EFI\\chimera\\grubx64.efi'"

echo "=== The entry of the firmware, right after grub-install ==="
# GRUB 2.16 looks at the path of the loader only. After an earlier installation on the same
# computer it says "already registered", and the finished system does not start.
assert_eq "left by an earlier installation: one more is added, none deleted" "${ADD}" "$(_grub "${OLD}")"
assert_eq "it is there: nothing to do" "" "$(_grub "${OLD}"$'\n'"${NEW}")"
assert_eq "…switched off: the firmware does not try it" "${ADD}" "$(_grub "${NEW/\* / }")"
assert_eq "…not in the order: the same" "${ADD}" "$(_grub $'BootOrder: 0003,0000\n'"${NEW}")"
assert_eq "…in the order" "" "$(_grub $'BootOrder: 0003,0002\n'"${NEW}")"
# An ESP on a disk with an MBR: blkid and efibootmgr write it each in its own way
MBR='Boot0002* chimera	HD(1,MBR,0x1a2b3c4d,0x800,0x100000)/\EFI\chimera\grubx64.efi'
assert_eq "on a disk with an MBR it is found as well, not added every time" "" "$(UUID=1a2b3c4d-01 _grub "${MBR}")"
assert_eq "…the one of another partition is not it" "${ADD}" "$(UUID=1a2b3c4d-02 _grub "${MBR}")"
assert_eq "another system on the same ESP is not ours" "${ADD}" "$(_grub "${OTHER}")"
assert_eq "it cannot be checked: a warning, no guessing" "WARN Cannot check" "$(NO_UUID=1 _grub "${OLD}" | cut -c1-17)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
