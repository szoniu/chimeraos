#!/usr/bin/env bash
# tests/test_preflight.sh — is there a network, also when it drops ping
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

echo "=== Tools for the chosen filesystem, before the disk is erased ==="
# _missing <filesystem> — what is installed on a live system that has everything else
_missing() {
    ( command() { if [[ "$1" == -v && "$2" == @(mkfs.btrfs|mkfs.xfs|resize2fs|ntfsresize) ]]; then return 1; elif [[ "$1" == -v ]]; then return 0; fi; builtin command "$@"; }
      blkid() { if [[ $# -eq 0 ]]; then echo "/dev/x2: UUID=\"1\" TYPE=\"${ON_DISK:-swap}\""; else echo "blkid from util-linux"; fi; }; apk() { echo "$*"; }
      LUKS_ENABLED=no MODE="${_mode:-install}" FILESYSTEM="$1" ensure_dependencies 2>/dev/null | grep '^add' || true )
}
shopt -s extglob
assert_eq "btrfs" yes "$([[ "$(_missing btrfs)" == *btrfs-progs* ]] && echo yes || echo no)"
assert_eq "xfs" yes "$([[ "$(_missing xfs)" == *xfsprogs* ]] && echo yes || echo no)"
assert_eq "ext4: nothing to install" "" "$(_missing ext4)"
assert_eq "--resume: btrfs, the filesystem is not known yet" "add btrfs-progs" "$(_mode=resume _missing "" | sed 's/--no-interactive //')"
# The medium has no ntfsresize: the wizard left a Windows out without a word, --install stopped at "command not found"
_add() { sed 's/--no-interactive //'; }
assert_eq "the wizard, NTFS on some disk: what it takes to shrink it" "add ntfs-3g" "$(_mode=full ON_DISK=ntfs _missing "" | _add)"
assert_eq "…ext4" "add e2fsprogs" "$(_mode=full ON_DISK=ext4 _missing "" | _add)"
assert_eq "…neither: nothing" "" "$(_mode=full _missing "" | _add)"
assert_eq "a file that says what to shrink" "add ntfs-3g" "$(SHRINK_PARTITION=/dev/x2 SHRINK_PARTITION_FSTYPE=ntfs _missing ext4 | _add)"
assert_eq "…btrfs" "add btrfs-progs" "$(SHRINK_PARTITION=/dev/x2 SHRINK_PARTITION_FSTYPE=btrfs _missing ext4 | _add)"
assert_eq "…nothing to shrink: nothing" "" "$(ON_DISK=ntfs _missing ext4 | _add)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
