#!/usr/bin/env bash
# tests/test_users.sh — the accounts phase, also when it is run a second time
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
mkdir -p "${MOUNTPOINT}/tmp"; : > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/system.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
# _phase <is the account there> — what the phase does to it. useradd refuses an
# account that exists, and that opened the recovery menu.
_phase() {
    ( ROOT_PASSWORD_HASH="" USERNAME=jan USER_PASSWORD_HASH=x USER_GROUPS=wheel ENABLE_SSH=no THERE="$1"
      apk_install() { :; }; apk_install_if_available() { :; }
      chroot_exec() {
          case "$*" in
              "id -u jan") [[ "${DRY_RUN}" != 1 ]] || return 0    # as the real one: it says so and prints nothing
                           case "${THERE}" in no) return 1 ;; system) echo 33 ;; nobody) echo 65534 ;; *) echo 1000 ;; esac ;;
              *usermod*)   printf 'completed ' >&3; printf '%s\n' "$*" > "${T}/completed" ;;
              useradd*)    printf 'useradd ' >&3 ;;
              chpasswd*)   printf 'password' >&3 ;;
          esac
      }
      try() { shift; "$@"; }
      system_create_users ) 3>&1 >/dev/null 2>&1
}

echo "=== The accounts phase ==="
assert_eq "a new account: made, then its password" "useradd password" "$(_phase no)"
assert_eq "cut off after that and run again: what is missing, then the password" "completed password" "$(_phase yes)"
assert_eq "…groups, shell and home, in a command the shell can read" "1 0" \
    "$(grep -c 'groupadd -g .* jan; } && usermod -s [^ ]*sh -aG wheel jan && .*/home/jan' "${T}/completed") $(rc=0; sh -n "${T}/completed" || rc=$?; echo "${rc}")"
assert_eq "nobody is not one of ours, whatever its number" "useradd password" "$(_phase nobody)"
assert_eq "an account of the system by that name: useradd is to refuse it" "useradd password" "$(_phase system)"
mkdir -p "${MOUNTPOINT}/etc"; touch "${MOUNTPOINT}"/etc/{shadow.ciomTZntL,passwd.cioABCDEF,shadow+,gshadow.lock,passwd.812,passwd.20261230,shadow.1.bak,passwd,passwd-,shadow.new,shadow.cio}
_phase no >/dev/null
assert_eq "copies of the hashes and locks of an interrupted useradd or chpasswd go, nothing else does" "passwd passwd- passwd.20261230 shadow.1.bak shadow.cio shadow.new" \
    "$(find "${MOUNTPOINT}/etc" -mindepth 1 ! -name '*doas*' | sed 's|.*/||' | LC_ALL=C sort | paste -sd' ' -)"
assert_eq "a dry run shows the account being made" "useradd password" "$(DRY_RUN=1 _phase yes)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
