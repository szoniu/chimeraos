#!/usr/bin/env bash
# tests/test_hibernation.sh — A hibernated system comes back, or the desktop does not offer it
#
# elogind sees a swap partition and offers hibernation. Without resume= the start does not know
# where the saved session lies, and the computer did not go to sleep (measured on 2026-12-31).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE=/dev/null
T=$(mktemp -d); trap 'rm -rf "${T}"' EXIT
export MOUNTPOINT="${T}/target"
for lib in constants logging utils disk bootloader; do
    # shellcheck source=/dev/null
    source "${LIB_DIR}/${lib}.sh"
done

PASS=0 FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# The commands of the target run here, with its /etc in a directory of our own: a new one for
# every call, so nothing has to be deleted
_new_root() { mktemp -d -p "${T}"; }
chroot_exec() { ( cd "${R}" && bash -c "$(sed "s|/etc/|${R}/etc/|g; s|/boot/|${R}/boot/|g" <<< "$*")" ); }
grub-install() { :; }; update-grub() { :; }; bootctl() { :; }; gen-systemd-boot() { :; }
# The sed of Chimera is the one of BSD: after -i it takes the next word for a suffix, and fails
sed() { if [[ "$1" == "-i" ]]; then echo "extra characters at the end of d command" >&2; return 1; fi; command sed "$@"; }
export -f grub-install update-grub bootctl gen-systemd-boot sed
apk_install() { :; }; apk_install_if_available() { :; }; mountpoint() { return 0; }; try() { shift; "$@"; }
_ensure_efi_entry() { :; }; make_initramfs() { :; }; check_initramfs() { :; }
# /dev/zz3 is our swap, /dev/zz9 a partition nobody can find at the start
blkid() { [[ "$*" == "-s UUID -o value /dev/zz3" ]] && echo swap-uuid; }

# _grub <SWAP_TYPE> <SWAP_PARTITION> [LUKS_ENABLED] — What the kernel gets, read the way update-grub does
_grub() {
    local R; R=$(_new_root); mkdir -p "${R}/etc" "${R}/boot"
    SWAP_TYPE="$1" SWAP_PARTITION="$2" LUKS_ENABLED="${3:-no}" ESP_PARTITION=/dev/zz1 PARTITION_SCHEME=auto _install_grub >/dev/null 2>&1
    ( unset GRUB_CMDLINE_LINUX; source "${R}/etc/default/grub"; echo "${GRUB_CMDLINE_LINUX:-}" )
}

echo "=== GRUB ==="
assert_eq "a swap partition of our own: the start looks there" "resume=UUID=swap-uuid" "$(_grub partition /dev/zz3)"
assert_eq "zram: nowhere, and elogind does not offer it" "noresume" "$(_grub zram "")"
assert_eq "no swap: nowhere" "noresume" "$(_grub none "")"
assert_eq "a partition nobody can find at the start: nowhere" "noresume" "$(_grub partition /dev/zz9)"
assert_eq "a partition left from an earlier choice, zram now: nowhere" "noresume" "$(_grub zram /dev/zz3)"
# The saved memory has the key to the encrypted disk in it, and this partition is open
assert_eq "an open swap partition next to an encrypted system: nowhere, and it still starts" \
    "root=/dev/mapper/cryptroot noresume" "$(_grub partition /dev/zz3 yes)"

# _sdboot <SWAP_TYPE> <SWAP_PARTITION> [LUKS_ENABLED] — The same for gen-systemd-boot, which reads this file
# also when a new kernel is installed. The phase runs twice, as after an interruption.
_sdboot() {
    local R; R=$(_new_root); mkdir -p "${R}/etc/default" "${R}/boot"; echo "#SD_BOOT_CMDLINE=" > "${R}/etc/default/systemd-boot"
    for _ in 1 2; do SWAP_TYPE="$1" SWAP_PARTITION="$2" LUKS_ENABLED="${3:-no}" ESP_PARTITION=/dev/zz1 _install_systemd_boot >/dev/null 2>&1; done
    ( unset SD_BOOT_CMDLINE; source "${R}/etc/default/systemd-boot"; echo "${SD_BOOT_CMDLINE:-} $(grep -c '^SD_BOOT_CMDLINE=' "${R}/etc/default/systemd-boot")" )
}
echo "=== systemd-boot ==="
assert_eq "a swap partition of our own: the start looks there" "resume=UUID=swap-uuid 1" "$(_sdboot partition /dev/zz3)"
assert_eq "zram: nowhere" "noresume 1" "$(_sdboot zram "")"
assert_eq "an open swap partition next to an encrypted system: nowhere" "noresume 1" "$(_sdboot partition /dev/zz3 yes)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
