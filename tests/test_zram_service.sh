#!/usr/bin/env bash
# tests/test_zram_service.sh — the zram service as dinit reads it
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/swap.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
# The commands go to a shell, as in the chroot, with /etc moved to the test directory
chroot_exec() { local c="$*"; [[ "${c}" == dinitctl* ]] || sh -c "${c//\/etc\//${T}/etc/}"; }
SWAP_TYPE=zram swap_setup > /dev/null 2>&1

echo "=== zram service ==="
for key in command stop-command; do
    line=$(sed -n "s/^${key} = //p" "${T}/etc/dinit.d/zram-swap")
    # dinit splits at spaces and knows double quotes only
    readarray -t words < <(python3 -c 'import shlex,sys; l=shlex.shlex(sys.argv[1], posix=True); l.quotes="\""; l.whitespace_split=True; l.commenters=""; print("\n".join(l))' "${line}")
    assert_eq "${key}: sh gets the whole script as one word" "3 /bin/sh -c" "${#words[@]} ${words[0]} ${words[1]}"
    assert_eq "${key}: and can read it" "0" "$(sh -n -c "${words[2]}" > /dev/null 2>&1 && echo 0 || echo "$?")"
done
assert_eq "it ends with the swap turned on" "yes" "$(grep -q '&& swapon -p 100 /dev/zram0"$' "${T}/etc/dinit.d/zram-swap" && echo yes || echo no)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
