#!/usr/bin/env bash
# tests/test_empty_configs.sh — configuration files emptied by a power cut
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/bootstrap.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
E="${MOUNTPOINT}/etc/initramfs-tools"
# apk as it is after a power cut: keeps the empty file, puts the real one next to it
chroot_exec() {
    echo "$*" >> "${T}/calls"
    [[ "$*" == "apk add"* || "$*" == "apk upgrade"* ]] || return 0
    mkdir -p "${E}"; : > "${E}/initramfs.conf"; echo "COMPRESS=zstd" > "${E}/initramfs.conf.apk-new"
}
_left() { find "${MOUNTPOINT}/etc" -name '*.apk-new' | wc -l | tr -d ' '; }

echo "=== Every way packages are installed ==="
apk_install "Installing" initramfs-tools > /dev/null 2>&1
assert_eq "apk_install: the file has its contents" "COMPRESS=zstd" "$(cat "${E}/initramfs.conf")"
assert_eq "…and nothing is left next to it" 0 "$(_left)"
apk_install_if_available initramfs-tools > /dev/null 2>&1
assert_eq "apk_install_if_available: the same" "COMPRESS=zstd 0" "$(cat "${E}/initramfs.conf") $(_left)"
apk_update > /dev/null 2>&1
assert_eq "apk_update: the same" "COMPRESS=zstd 0" "$(cat "${E}/initramfs.conf") $(_left)"

echo "=== What is not touched ==="
echo "COMPRESS=gzip" > "${E}/initramfs.conf"; echo "COMPRESS=zstd" > "${E}/initramfs.conf.apk-new"
: > "${E}/modules"; : > "${E}/modules.apk-new"; : > "${E}/.empty"
_restore_empty_configs > /dev/null 2>&1
assert_eq "a file with contents stays" "COMPRESS=gzip" "$(cat "${E}/initramfs.conf")"
assert_eq "…and its new version waits next to it" "COMPRESS=zstd" "$(cat "${E}/initramfs.conf.apk-new")"
assert_eq "empty by design: nothing happens" yes "$([[ -e "${E}/modules.apk-new" && -e "${E}/.empty" ]] && echo yes || echo no)"
rm -rf "${MOUNTPOINT:?}/etc"; rc=0; _restore_empty_configs || rc=$?
assert_eq "no /etc yet: no error" 0 "${rc}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
