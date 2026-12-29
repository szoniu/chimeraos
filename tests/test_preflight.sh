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
# _net <ping> <https> <client> — 0 works, 1 does not; the client is the only one there is
_net() {
    mkdir -p "${T}/bin-$3"; rm -f "${T}/asked"
    printf '#!/bin/sh\nexit %s\n' "$1" > "${T}/bin-$3/ping"
    printf '#!/bin/sh\necho "$*" > "%s"\nexit %s\n' "${T}/asked" "$2" > "${T}/bin-$3/$3"
    chmod +x "${T}/bin-$3/ping" "${T}/bin-$3/$3"
    local rc=0
    PATH="${T}/bin-$3" has_network || rc=1
    echo "${rc}"
}
echo "=== A network that drops ping ==="
assert_eq "ping works" 0 "$(_net 0 1 fetch)"
assert_eq "ping dropped, fetch gets through (all the Base ISO has)" 0 "$(_net 1 0 fetch)"
assert_eq "…with a time limit" yes "$([[ "$(cat "${T}/asked")" == *"-T 5"*https://* ]] && echo yes || echo no)"
assert_eq "nothing works" 1 "$(_net 1 1 fetch)"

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
