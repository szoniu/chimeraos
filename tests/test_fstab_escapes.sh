#!/usr/bin/env bash
# tests/test_fstab_escapes.sh — spaces and letters like "ł" in fstab, written so that mount reads them
#
# genfstab copies what `findmnt -r` prints: a space as \x20 and, without a UTF-8 locale,
# every byte of "ł" as \xNN. fstab knows only octal (\040), so the subvolume was not
# mounted after the restart and dinit reported a failed target.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"; mkdir -p "${MOUNTPOINT}/etc" "${T}/bin"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/system.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# What genfstab of Chimera has printed in a virtual machine, and a few more characters
cat > "${T}/printed" <<'P'
UUID=6c9bbc0a / btrfs rw,noatime,subvolid=256,subvol=/@ 0 0
UUID=6c9bbc0a /srv/\xc5\xbc\xc3\xb3\xc5\x82te btrfs rw,noatime,subvolid=259,subvol=/@\xc5\xbc\xc3\xb3\xc5\x82te\x20dane 0 0
UUID=6c9bbc0a /srv/my\x20data btrfs rw,subvol=/@a\x5cb\x26c 0 0
UUID=E751-174E /boot/efi vfat rw,fmask=0022 0 2
P
printf '#!/bin/sh\ncat "%s/printed"\n' "${T}" > "${T}/bin/genfstab"; chmod +x "${T}/bin/genfstab"
echo "# the file of the package, \\x20 in it" > "${MOUNTPOINT}/etc/fstab"
_line() { sed -n "$1p" "${MOUNTPOINT}/etc/fstab"; }

for _locale in C C.UTF-8; do
    echo "=== ${_locale} ==="
    echo "# the file of the package, \\x20 in it" > "${MOUNTPOINT}/etc/fstab"
    rc=0; ( export LC_ALL="${_locale}" PATH="${T}/bin:${PATH}"; generate_fstab ) > /dev/null 2>&1 || rc=$?
    assert_eq "no error" "0" "${rc}"
    assert_eq "what was there stays" "# the file of the package, \\x20 in it" "$(_line 1)"
    assert_eq "a line without such characters is not touched" "UUID=6c9bbc0a / btrfs rw,noatime,subvolid=256,subvol=/@ 0 0" "$(_line 2)"
    assert_eq "letters as they are, a space as \\040" 'UUID=6c9bbc0a /srv/żółte btrfs rw,noatime,subvolid=259,subvol=/@żółte\040dane 0 0' "$(_line 3)"
    assert_eq "a backslash stays written, & does not have to" 'UUID=6c9bbc0a /srv/my\040data btrfs rw,subvol=/@a\134b&c 0 0' "$(_line 4)"
    assert_eq "all lines are there" "5" "$(wc -l < "${MOUNTPOINT}/etc/fstab" | tr -d ' ')"
done

echo "=== genfstab that fails ==="
cp "${MOUNTPOINT}/etc/fstab" "${T}/before"; printf '#!/bin/sh\necho half; exit 1\n' > "${T}/bin/genfstab"
rc=0; ( PATH="${T}/bin:${PATH}"; _append_genfstab "${MOUNTPOINT}/etc/fstab" ) > /dev/null 2>&1 || rc=$?
assert_eq "an error, and the file as it was" "1 same" "${rc} $(cmp -s "${T}/before" "${MOUNTPOINT}/etc/fstab" && echo same || echo changed)"

echo "=== What is only for the installation ==="
# The EFI partition is mounted with sync to hear of write errors, and genfstab copies what it sees
printf '#!/bin/sh\nprintf "UUID=1 / ext4 rw,sync,noatime 0 1\\nUUID=2 /boot/efi vfat rw,relatime,sync,fmask=0022 0 2\\nUUID=3 /a vfat rw,sync 0 2\\nUUID=4 /b\\tvfat\\tsync,rw 0 2\\n"\n' > "${T}/bin/genfstab"
: > "${T}/new"; ( PATH="${T}/bin:${PATH}"; _append_genfstab "${T}/new" ) > /dev/null 2>&1
assert_eq "no sync on the EFI partition of the new system" "rw,relatime,fmask=0022 rw rw" "$(awk '$3 == "vfat" { print $4 }' "${T}/new" | paste -sd' ' -)"
assert_eq "…what somebody has chosen for another one stays" "rw,sync,noatime" "$(awk '$3 == "ext4" { print $4 }' "${T}/new")"

echo "=== What the tools of the system read from it ==="
if command -v findmnt &>/dev/null; then
    assert_eq "the mount point" "/srv/my data" "$(findmnt --tab-file "${MOUNTPOINT}/etc/fstab" -n -o TARGET --target "/srv/my data" 2>/dev/null | head -1)"
else
    echo "  SKIP: no findmnt here"
fi

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
