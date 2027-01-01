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
    ( command() { if [[ "$1" == -v && "$2" == mkfs.@(btrfs|xfs) ]]; then return 1; elif [[ "$1" == -v ]]; then return 0; fi; builtin command "$@"; }
      blkid() { echo "blkid from util-linux"; }; apk() { echo "$*"; }
      LUKS_ENABLED=no MODE="${_mode:-install}" FILESYSTEM="$1" ensure_dependencies 2>/dev/null | grep '^add' || true )
}
shopt -s extglob
assert_eq "btrfs" yes "$([[ "$(_missing btrfs)" == *btrfs-progs* ]] && echo yes || echo no)"
assert_eq "xfs" yes "$([[ "$(_missing xfs)" == *xfsprogs* ]] && echo yes || echo no)"
assert_eq "ext4: nothing to install" "" "$(_missing ext4)"
assert_eq "--resume: btrfs, the filesystem is not known yet" "add btrfs-progs" "$(_mode=resume _missing "" | sed 's/--no-interactive //')"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
