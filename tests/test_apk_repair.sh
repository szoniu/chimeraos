#!/usr/bin/env bash
# tests/test_apk_repair.sh — what a power cut leaves behind apk (void#57)
#
# apk is a stub with the answers of the real one. The real one: tests/e2e/apk-repair.sh.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _CHIMERA_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0
export CHECKPOINT_PAUSE=0
export MOUNTPOINT="${T}/mnt" CHECKPOINT_DIR="${T}/mnt/tmp/cp"
: > "${LOG_FILE}"
for _m in constants logging utils bootstrap system; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
M="${MOUNTPOINT}"
_fresh() {
    rm -rf "${M}"; mkdir -p "${M}"/{etc/apk,tmp/cp,boot,usr/bin,lib/apk/db,lib/modules/6.1/kernel}
    printf 'base\nkernel\n' > "${M}/etc/apk/world"; echo x > "${M}/lib/modules/6.1/modules.dep"; echo x > "${M}/lib/modules/6.1/modules.dep.bin"
    AUDIT="" AUDIT_ETC="" INSTALLED="base kernel"
}
# _after <checkpoints...> — reached a minute ago; what is written from now on is later
_after() { for c in "$@"; do checkpoint_set "${c}" >/dev/null; done; touch -d '-1 minute' "${CHECKPOINT_DIR}"/*; }
# _repair — prints the calls that change something
_repair() {
    ( : > "${T}/calls"
      apk() {
          shift 2    # --root <target>
          case "$1 ${2:-}" in
              "audit --system") printf '%b' "${AUDIT}" ;;
              "audit ")         printf '%b' "${AUDIT_ETC}" ;;
              "info -q")        [[ -z "${CUT:-}" || ! -s "${M}/lib/apk/db/installed" ]] || return 99; printf '%s\n' ${INSTALLED} ;;
              "info --who-owns") local rc=0; for f in "${@:3}"; do if [[ "${f}" == */tool.d/* ]]; then rc=1; else echo "${f} is owned by $(basename "${f}" | tr . -)-pkg-1.2_p3-r4"; fi; done; return "${rc}" ;;
              "fix "*|"upgrade "*) echo "apk $* [world: $(paste -sd' ' - < "${M}/etc/apk/world")]" >> "${T}/calls"
                  # "fix" skips what the repository does not have any more
                  if [[ "$1" != fix || -z "${MOVED_ON:-}" ]]; then AUDIT="${STAYS:-}"; fi ;;
              *) echo "apk $* [world: $(paste -sd' ' - < "${M}/etc/apk/world")]" >> "${T}/calls" ;;
          esac
      }
      # xargs starts a program, not a function
      xargs() { local -a a=(); if [[ "$2" == apk ]]; then readarray -d '' -t a; [[ ${#a[@]} -eq 0 ]] || apk "${@:3}" "${a[@]}"; else command xargs "$@"; fi; }
      chroot_exec() { case "$1" in depmod*) echo "$1" >> "${T}/calls"; echo x > "${M}/lib/modules/6.1/modules.dep"; echo x > "${M}/lib/modules/6.1/modules.dep.bin" ;;
                                   *lsinitramfs*|*cpio*) [[ -n "${BAD_IMAGE:-}" && ! -s "${T}/calls" ]] || printf "%s\n" usr/bin/sh /ext4.ko ;; *) echo "image" >> "${T}/calls" ;; esac; }
      try() { shift; "$@"; }
      touch "${M}/boot/initrd.img-6.1"
      apk_repair_interrupted ) >"${T}/out" 2>&1 || echo "CODE $?" >> "${T}/calls"
    paste -sd'|' "${T}/calls"
}

echo "=== The list of packages ==="
_fresh; _after bootstrap apk_update; : > "${M}/etc/apk/world"
assert_eq "empty after the cut: put back before apk does anything" "" "$(_repair)"
assert_eq "…from the last checkpoint" "base kernel" "$(paste -sd' ' "${M}/etc/apk/world")"
_fresh; _after bootstrap; printf 'base\nkernel\nnew\n' > "${M}/etc/apk/world"; _repair >/dev/null
assert_eq "a longer one is left as it is" "base kernel new" "$(paste -sd' ' "${M}/etc/apk/world")"
_fresh; _after bootstrap; printf 'ba' > "${M}/etc/apk/world"; _repair >/dev/null
assert_eq "cut in half: what is missing comes back, and a name that is none does not stay" "base kernel" "$(paste -sd' ' "${M}/etc/apk/world")"
_fresh; _after bootstrap; printf 'base\nkernel\nnew\nplas' > "${M}/etc/apk/world"; INSTALLED="base kernel new"; _repair >/dev/null
assert_eq "cut in a new name: that one goes, a new package that is installed stays" "base kernel new" "$(paste -sd' ' "${M}/etc/apk/world")"
_fresh; _after bootstrap; printf 'broken' > "${M}${WORLD_ON_TARGET}.new"; checkpoint_set preflight >/dev/null
assert_eq "a copy left half-written does not replace the good one" "base kernel" "$(paste -sd' ' "${M}${WORLD_ON_TARGET}")"
_fresh; _after bootstrap; printf 'ba\n' > "${M}/etc/apk/world"; checkpoint_set preflight >/dev/null
assert_eq "…nor does the list before it has been looked at" "base kernel" "$(paste -sd' ' "${M}${WORLD_ON_TARGET}")"
_fresh; _after bootstrap; rm "${M}${WORLD_ON_TARGET}"; : > "${M}/etc/apk/world"; _repair >/dev/null
assert_eq "no copy (an older installer): everything that is installed" "base kernel" "$(paste -sd' ' "${M}/etc/apk/world")"
_fresh; _after bootstrap; rm "${M}${WORLD_ON_TARGET}"; : > "${M}/etc/apk/world"; INSTALLED=""
assert_eq "nothing to put back: stop, apk would remove the system" "CODE 1" "$(_repair)"
_fresh; _after bootstrap; : > "${M}/etc/apk/arch"; _repair >/dev/null
assert_eq "an empty architecture is worse than none" "gone" "$([[ -e "${M}/etc/apk/arch" ]] && echo there || echo gone)"
_fresh; : > "${M}/etc/apk/world"; printf 'base\n' > "${M}${WORLD_ON_TARGET}"; checkpoint_set apk_update >/dev/null
assert_eq "an empty list never replaces the copy" "base" "$(cat "${M}${WORLD_ON_TARGET}")"
_fresh; checkpoint_set finalize >/dev/null; remove_config_copies "${M}"
assert_eq "the finished system does not keep it" "" "$(find "${M}/tmp" -name '*world*')"

echo "=== The database of packages ==="
_fresh; _after bootstrap apk_update; INSTALLED=""
assert_eq "empty after the cut, and the audit is silent: everything on the list again" "apk add --update-cache [world: base kernel]" "$(_repair)"
_fresh; _after bootstrap apk_update; INSTALLED="base"
assert_eq "cut in half: the same" "apk add --update-cache [world: base kernel]" "$(_repair)"
_fresh; _after bootstrap apk_update; INSTALLED=""; echo 'P:ba' > "${M}/lib/apk/db/installed"
assert_eq "cut off in the middle: apk refuses every command, so an empty one is better" "apk add --update-cache [world: base kernel] 0" "$(CUT=1 _repair) $(stat -c %s "${M}/lib/apk/db/installed")"
_fresh; printf '%s\n' 'base>1.2' '!nano' 'cmd:vi' kernel > "${M}/etc/apk/world"; _after bootstrap apk_update
assert_eq "a version, a ban and a command are no missing packages" "" "$(_repair)"
_fresh; _after apk_update kernel; INSTALLED=""
assert_eq "after the kernel phase the image is made again, too" "apk add --update-cache [world: base kernel]|depmod 6.1|image" "$(_repair)"

echo "=== Damaged packages ==="
_fresh; _after bootstrap apk_update; : > "${M}/usr/bin/tool"; : > "${M}/usr/bin/other"; AUDIT='U usr/bin/tool\nX usr/bin/gone\nX etc/removed\nA usr/bin/mine\n'
assert_eq "changed after the last checkpoint, or gone: installed again" \
    "apk fix --update-cache --reinstall gone-pkg tool-pkg [world: base kernel]" "$(_repair)"
_fresh; _after bootstrap apk_update; : > "${M}/usr/bin/tool"; AUDIT='U usr/bin/tool\n'; sleep 1.1; checkpoint_set preflight >/dev/null
assert_eq "the checks at the start, just done again, do not count as the last step" "apk fix --update-cache --reinstall tool-pkg [world: base kernel]" "$(_repair)"
_fresh; _after bootstrap apk_update; AUDIT='e usr/bin/tool\n'
assert_eq "one that cannot be read" "apk fix --update-cache --reinstall tool-pkg [world: base kernel]" "$(_repair)"
_fresh; _after bootstrap apk_update; printf '%s\n' P:whole F:usr/bin R:x '' P:part F:usr/bin F:usr/share/part R:y F:etc/part F:dev F: '' > "${M}/lib/apk/db/installed"
assert_eq "a whole directory is gone, and the audit does not mind" "apk fix --update-cache --reinstall part [world: base kernel]" "$(_repair)"
_fresh; : > "${M}/usr/bin/tool"; sleep 1.1; checkpoint_set apk_update >/dev/null; AUDIT='U usr/bin/tool\n'
assert_eq "changed by a finished step: left alone" "" "$(_repair)"
_fresh; _after apk_update; : > "${M}/etc/login.defs"; echo mine > "${M}/etc/hosts"; AUDIT_ETC='U etc/login.defs\nU etc/hosts\n'
assert_eq "in /etc only an empty file is damage" "apk fix --update-cache --reinstall login-defs-pkg [world: base kernel]" "$(_repair)"
assert_eq "…it is out of the way, and what we have written stays" "gone mine" "$([[ -e "${M}/etc/login.defs" ]] && echo there || echo gone) $(cat "${M}/etc/hosts")"
# The scripts of a package add lines to its files: then they are not empty any more, and apk keeps them
_fresh; mkdir -p "${M}/etc/tool.d"; : > "${M}/etc/old-empty"; touch -d '-2 minutes' "${M}/etc/old-empty"; sleep 1.1; _after apk_update; touch "${CHECKPOINT_DIR}"/*
sleep 1.1; : > "${M}/etc/tool.d/base.files"; echo mine > "${M}/etc/tool.d/mine"; : > "${M}/usr/bin/tool"; AUDIT='U usr/bin/tool\n'
assert_eq "a file no package knows does not hide the damaged ones" "apk fix --update-cache --reinstall tool-pkg [world: base kernel]" "$(_repair)"
assert_eq "a package apk does not know yet: its empty file is out of the way before apk starts" "gone mine" "$([[ -e "${M}/etc/tool.d/base.files" ]] && echo there || echo gone) $(cat "${M}/etc/tool.d/mine")"
assert_eq "…an empty one from before the last checkpoint is meant to be empty" "there" "$([[ -e "${M}/etc/old-empty" ]] && echo there || echo gone)"
_fresh; _after bootstrap apk_update; : > "${M}/usr/bin/tool"; AUDIT='U usr/bin/tool\n'
assert_eq "the repository has only a newer version: updated" "apk fix --update-cache --reinstall tool-pkg [world: base kernel]|apk upgrade --update-cache [world: base kernel]" "$(MOVED_ON=1 _repair)"
_fresh; _after bootstrap apk_update; : > "${M}/usr/bin/tool"; AUDIT='U usr/bin/tool\n'; : > "${SKIPPED_LOG}"; STAYS="${AUDIT}" _repair >/dev/null
assert_eq "still damaged after all of it: said at the end of the installation" "Repairing packages: tool-pkg" "$(cut -f2 "${SKIPPED_LOG}")"
_fresh; _after bootstrap apk_update; : > "${M}/etc/shadow.lock"; _repair >/dev/null
assert_eq "a package was cut off while it made an account: its lock goes" gone "$([[ -e "${M}/etc/shadow.lock" ]] && echo there || echo gone)"
_fresh; assert_eq "no checkpoint: nothing to compare with" "" "$(_repair)"

echo "=== The list of kernel modules ==="
_fresh; _after apk_update kernel; : > "${M}/lib/modules/6.1/modules.dep.bin"
assert_eq "empty: made again, and the image from it" "depmod 6.1|image" "$(_repair)"
_fresh; _after apk_update; : > "${M}/lib/modules/6.1/modules.dep.bin"
assert_eq "before the kernel phase is done it makes the image itself" "" "$(_repair)"
_fresh; _after apk_update kernel
assert_eq "all is well: nothing is done" "" "$(_repair)"
assert_eq "the kernel phase does not trust the list either" "1" "$(sed -n '/^kernel_install()/,/^}/p' "${LIB_DIR}/system.sh" | grep -c 'try "Generating initramfs" make_initramfs')"

echo "=== The image ==="
# _image <what is in it> <built into the kernel> [driver...] — can the system start from it?
_image() { ( _fresh; [[ "$1" == none ]] || touch "${M}/boot/initrd.img-6.1"; echo "$2" > "${M}/lib/modules/6.1/modules.builtin"; LIST="$1"
             printf '%s\n' 'kernel/fs/xfs/xfs.ko.zst:' 'kernel/fs/btrfs/btrfs.ko.zst: kernel/crypto/xor.ko.zst kernel/lib/raid6/raid6_pq.ko.zst' 'kernel/fs/btrfs/not-btrfs.ko: kernel/x/nothing.ko' > "${M}/lib/modules/6.1/modules.dep"
             chroot_exec() { [[ -z "${LIST}" ]] || printf '%b' "${NOSH-usr/bin/sh\n}${LIST}"; }; FILESYSTEM="${FS:-xfs}"; if check_initramfs "${@:3}" >/dev/null 2>&1; then echo starts; else echo no; fi ); }
assert_eq "with the driver of the root filesystem" "starts" "$(_image 'lib/modules/6.1/kernel/fs/xfs/xfs.ko.zst\n' '')"
assert_eq "without any module: said, although the tool that made it did not mind" "no" "$(_image 'usr/bin/sh\n' '')"
assert_eq "the driver is in the kernel itself" "starts" "$(_image 'usr/bin/sh\n' 'kernel/fs/xfs/xfs.ko')"
assert_eq "encrypted, and nothing to open it with" "no" "$(_image 'kernel/fs/xfs/xfs.ko\n' '' dm-crypt)"
assert_eq "encrypted, complete" "starts" "$(_image 'kernel/fs/xfs/xfs.ko\nkernel/drivers/md/dm-crypt.ko\n' '' dm-crypt)"
assert_eq "btrfs without the modules it needs: found in the image, but it cannot be loaded" "no" "$(FS=btrfs _image 'kernel/fs/btrfs/btrfs.ko.zst\n' '')"
assert_eq "…with them, unpacked in the image" "starts" "$(FS=btrfs _image 'kernel/fs/btrfs/btrfs.ko\nkernel/crypto/xor.ko\nkernel/lib/raid6/raid6_pq.ko\n' '')"
assert_eq "…or one of them in the kernel" "starts" "$(FS=btrfs _image 'kernel/fs/btrfs/btrfs.ko\nkernel/lib/raid6/raid6_pq.ko\n' 'kernel/crypto/xor.ko')"
assert_eq "no shell in it: the kernel would find no init" "no" "$(NOSH="" _image 'kernel/fs/xfs/xfs.ko\n' '')"
assert_eq "there is no image" "no" "$(_image none '')"
assert_eq "empty or damaged: said" "no" "$(_image '' '')"
_fresh; _after apk_update kernel
assert_eq "the power went out while it was written: made again, although every package is whole" "depmod 6.1|image" "$(BAD_IMAGE=1 _repair)"
# chroot_exec puts LIVE_OUTPUT before the command: before a { that was a syntax error, the
# list came back empty, and in a real installation every image was fine
assert_eq "the command that looks into it is one a shell can read" "ok" "$( source "${LIB_DIR}/chroot.sh"; MOUNTPOINT=/x; chroot() { shift 3; if /bin/sh -n -c "$1" 2>/dev/null; then echo ok > "${T}/parsed"; fi; }
    _fresh() { :; }; mkdir -p "${T}/y/boot"; touch "${T}/y/boot/initrd.img-6.1"; MOUNTPOINT="${T}/y"; LIVE_OUTPUT=1; check_initramfs >/dev/null 2>&1 || true; cat "${T}/parsed" )"
# Two kernels: the image of one is not judged by the modules of the other
_two() { ( _fresh; for k in aa bb; do mkdir -p "${M}/lib/modules/${k}/kernel"; done; touch "${M}/boot/initrd.img-aa"; echo 'kernel/fs/xfs/xfs.ko: kernel/lib/old.ko' > "${M}/lib/modules/bb/modules.dep"; echo 'kernel/fs/xfs/xfs.ko:' > "${M}/lib/modules/aa/modules.dep"
          echo "$2" > "${M}/lib/modules/bb/modules.builtin"; chroot_exec() { printf 'usr/bin/sh\n%b' "${LIST}"; }; LIST="$1"; FILESYSTEM=xfs; if check_initramfs >/dev/null 2>&1; then echo starts; else echo no; fi ); }
assert_eq "what only the other kernel needs is not missing" "starts" "$(_two 'kernel/fs/xfs/xfs.ko\n' '')"
assert_eq "what is built into the other one is" "no" "$(_two '' 'kernel/fs/xfs/xfs.ko')"
# Both in the same second: what a finished step has left empty on purpose is no damage
_fresh; ( unset CHECKPOINT_PAUSE; : > "${M}/etc/on-purpose"; checkpoint_set apk_update >/dev/null; : > "${M}/etc/later" ); _repair >/dev/null
assert_eq "written right before the checkpoint: stays; right after it: goes" "there gone" "$(for f in on-purpose later; do [[ -e "${M}/etc/${f}" ]] && echo there || echo gone; done | paste -sd' ')"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
