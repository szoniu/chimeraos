#!/usr/bin/env bash
# tests/e2e/apk-repair.sh — a cut-off package installation against the real apk, in a
# Docker container: no disk, no root on the host, one or two minutes
#
# The container plays the live system and /target the disk. Files written by the
# interrupted phase are emptied, as ext4 leaves them after a power cut, and the
# installer's own functions have to bring the system back (void#57).
set -Eeuo pipefail
shopt -s inherit_errexit
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ "${1:-}" != inside ]]; then
    exec docker run --rm --name "${NAME:-chimeraos-apk-repair}" --cpus 4 --cpu-shares 200 --memory 3g \
        -v "${REPO}:/repo:ro" chimeralinux/chimera:latest \
        /bin/sh -c 'apk add -q bash >/dev/null 2>&1; exec bash /repo/tests/e2e/apk-repair.sh inside'
fi

export _CHIMERA_INSTALLER=1 LIB_DIR=/repo/lib DATA_DIR=/repo/data TUI_DIR=/repo/tui SCRIPT_DIR=/repo
export MOUNTPOINT=/target DRY_RUN=0 NON_INTERACTIVE=1 LOG_FILE=/tmp/log SKIPPED_LOG=/tmp/skipped
export CHECKPOINT_DIR=/target/tmp/checkpoints KERNEL_TYPE=stable FILESYSTEM=btrfs LUKS_ENABLED=no
: > "${LOG_FILE}"; mkdir -p "${CHECKPOINT_DIR}"
for m in constants logging utils resume dialog config hardware disk swap bootstrap system chroot hooks; do source "${LIB_DIR}/${m}.sh"; done
trap 'echo "=== stopped at line ${LINENO}"' ERR
exec 3>&1; trap 'if [[ -z "${DONE:-}" ]]; then { echo "=== end of the log:"; tail -25 "${LOG_FILE}"; } >&3; exit 1; fi' EXIT
BAD=0
check() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; else echo "  FAIL: $1 — expected '$2', got '$3'"; BAD=1; fi; }
# Hundreds of megabytes that say nothing here
apk_install_if_available() { :; }; get_microcode_package() { :; }
eval "$(declare -f apk_install | sed '1s/apk_install/_apk_install/')"; apk_install() { [[ "$2" == firmware-linux-meta ]] || _apk_install "$@"; }
# damage <file with the time> <file of the target...> — empty half of what was written since, and these
damage() {
    local since="$1" f; shift
    find /target/etc /target/usr -xdev -type f 2>/dev/null | sed 's|^/target/||' | _newer_than "${since}" | grep -v 'apk/db/' | sort > /tmp/written
    awk 'NR % 2' /tmp/written > /tmp/victims
    ( cd /target
      for f in "$@"; do ls ${f} 2>/dev/null || true; done >> /tmp/victims
      while read -r f; do : > "${f}"; done < /tmp/victims )
    echo "  emptied $(wc -l < /tmp/victims) of $(wc -l < /tmp/written) files, in /etc: $(grep '^etc/' /tmp/victims | head -4 | paste -sd' ' -)"
}
damaged() { apk --root /target audit --system | grep -v ' etc/' || true; }
empty_conf() { apk --root /target audit | sed -n "s/^U etc/etc/p" | while read -r f; do if [[ ! -s "/target/${f}" ]]; then echo "${f}"; fi; done; }
modules() { chroot /target /bin/sh -c 'for i in /boot/initrd.img-*; do lsinitramfs "$i"; done' 2>/dev/null | grep -c '[.]ko' || true; }
# How many files the image has, and a sum of their names
image_files() { chroot "${MOUNTPOINT}" /bin/sh -c 'for i in /boot/initrd.img-*; do lsinitramfs $i; done' 2>/dev/null | sort > /tmp/image; echo "$(md5sum < /tmp/image | cut -c1-12) of $(wc -l < /tmp/image | tr -d " ")"; }
now() { sleep 1; touch /tmp/since; sleep 1; echo /tmp/since; }

echo "=== The system up to the kernel phase ==="
mkdir -p /target/etc/apk /target/usr/lib/apk; cp -R /etc/apk/keys /target/etc/apk/; cp -R /usr/lib/apk/repositories.d /target/usr/lib/apk/
apk --root /target --initdb --repositories-file /dev/null --repository https://repo.chimera-linux.org/current/main add -q base-bootstrap chimera-repo-main base-kernel ca-certificates initramfs-tools >/dev/null 2>&1
# Made at the installation with the help of /proc, which cannot be mounted here
mkdir -p /target/var/tmp /target/tmp
cp -R /etc/ssl/certs /etc/ssl/certs.pem /target/etc/ssl/
cp -L /etc/resolv.conf /target/etc/resolv.conf
for c in preflight disks bootstrap chroot_setup apk_update; do checkpoint_set "${c}" >/dev/null; done
echo "=== Cut off in the kernel phase ==="
# First the way it was in the virtual machine, on a copy of the system: the files are there,
# empty, and apk has not written down yet that it has installed anything
cp -a /target /copy; mkdir /db; for d in lib/apk usr/lib/apk etc/apk; do if [[ -d "/copy/${d}" ]]; then mkdir -p "/db/${d}"; cp -a "/copy/${d}/." "/db/${d}/"; fi; done
export MOUNTPOINT=/copy CHECKPOINT_DIR=/copy/tmp/checkpoints
t=$(now); kernel_install >/dev/null 2>&1; good=$(image_files)
find /copy/etc -xdev -type f | sed 's|^/copy/||' | _newer_than "${t}" | grep -v '^etc/apk/' > /tmp/victims || true
echo "  emptied in /etc: $(wc -l < /tmp/victims)"; while read -r f; do : > "/copy/${f}"; done < /tmp/victims
for d in lib/apk usr/lib/apk etc/apk; do if [[ -d "/db/${d}" ]]; then cp -a "/db/${d}/." "/copy/${d}/"; fi; done
sleep 1; checkpoint_set preflight >/dev/null
apk_repair_interrupted >/dev/null 2>&1; kernel_install >/dev/null 2>&1
check "cut off before apk has written its database: the same files in the image" "${good}" "$(image_files)"
check "…and no configuration of a package lies next to an incomplete one" "" "$(find /copy/etc -name '*.apk-new')"
export MOUNTPOINT=/target CHECKPOINT_DIR=/target/tmp/checkpoints
t=$(now)
kernel_install >/dev/null 2>&1
all=$(modules); echo "  modules in a good image: ${all}"
damage "${t}" "usr/lib/modules/*/modules.dep" "usr/lib/modules/*/modules.dep.bin" "usr/lib/modules/*/modules.alias" "usr/lib/modules/*/modules.alias.bin"
# Only simulated: with an empty world it would remove the rest of the system
check "without the repair it is broken, and apk does not mind" "0 yes" "$(apk --root /target add --simulate linux-stable initramfs-tools >/dev/null 2>&1; echo $?) $([[ -n "$(damaged)" ]] && echo yes || echo no)"
sleep 1; checkpoint_set preflight >/dev/null    # as --resume does, before anything else
apk_repair_interrupted >/dev/null 2>&1; kernel_install >/dev/null 2>&1
check "every package is whole" "" "$(damaged)"
check "no empty configuration of a package" "" "$(empty_conf)"
check "the image has all its modules" "${all}" "$(modules)"

echo "=== Cut off in a later phase ==="
changed=$(find /target/usr/share -type f -size +0 | sort | sed -n 1p); echo x >> "${changed}"     # a setting made by a finished step
kept=$(damaged)
sleep 1; checkpoint_set kernel >/dev/null; t=$(now)
apk_install "Something" openssh opendoas >/dev/null 2>&1
damage "${t}" "usr/lib/modules/*/modules.dep" "usr/lib/modules/*/modules.dep.bin" "usr/lib/libapk.so.*"
: > /target/etc/apk/world; : > /target/etc/apk/arch
count=$(apk --root /target info -q 2>/dev/null | wc -l)
check "apk in there does not start" "no" "$(chroot /target apk --version >/dev/null 2>&1 && echo yes || echo no)"
apk_repair_interrupted >/dev/null 2>&1; apk_install "Something" openssh opendoas >/dev/null 2>&1
check "every package is whole, except the one changed by a finished step" "${kept}" "$(damaged)"
check "no empty configuration of a package" "" "$(empty_conf)"
check "the list of modules is there, and an image made from it" "yes ${all}" "$([[ -z "$(_damaged_module_lists)" ]] && echo yes) $(modules)"
check "the list of packages was empty: nothing was removed" "${count}" "$(apk --root /target info -q 2>/dev/null | wc -l)"
check "nothing to do: nothing is done" "" "$(apk_repair_interrupted 2>&1 | grep -i 'reinstall\|damaged' || true)"
echo "=== The database of packages is empty ==="
sleep 1; checkpoint_set users >/dev/null; sleep 1
for f in /target/lib/apk/db/installed /target/usr/lib/apk/db/installed; do if [[ -s "${f}" ]]; then : > "${f}"; fi; done
: > /target/usr/bin/doas
check "the audit does not mind, so this can tell" "0" "$(apk --root /target audit --system 2>/dev/null | wc -l | tr -d ' ')"
apk_repair_interrupted >/dev/null 2>&1
check "every package is back" "${count}" "$(apk --root /target info -q 2>/dev/null | wc -l)"
check "…and whole" "" "$(damaged)"
echo "=== The database is cut off, a directory is gone ==="
sleep 1; checkpoint_set users >/dev/null; sleep 1
# In the middle of a checksum: between two lines it would only be a shorter list
head -c "$(LC_ALL=C awk '/^Z:/ && ++n == 200 { print at + 10; exit } { at += length($0) + 1 }' /target/lib/apk/db/installed)" /target/lib/apk/db/installed > /tmp/cut
cat /tmp/cut > /target/lib/apk/db/installed
check "apk refuses to do anything" "no" "$(apk --root /target info -q >/dev/null 2>&1 && echo yes || echo no)"
apk_repair_interrupted >/dev/null 2>&1
check "every package is back" "${count}" "$(apk --root /target info -q 2>/dev/null | wc -l)"
dir=$(awk '/^F:/ { f = substr($0, 3) } /^R:/ { n[f]++ } END { for (f in n) if (f ~ /^usr\/(share|libexec|lib)\/.*\//) print f }' /target/lib/apk/db/installed | LC_ALL=C sort | sed -n 1p)
files=$(ls -A "/target/${dir}" | sort | paste -sd' ' -); mv "/target/${dir}" /tmp/gone
check "a directory of a package is gone (${dir}), and the audit is silent" "" "$(damaged | grep "${dir}" || true)"
apk_repair_interrupted >/dev/null 2>&1
check "…it is back with its files" "${files}" "$(ls -A "/target/${dir}" 2>/dev/null | sort | paste -sd' ' -)"
echo "=== An image made from an empty list of modules ==="
for f in /target/lib/modules/*/modules.dep /target/lib/modules/*/modules.dep.bin; do cp "${f}" "${f}.good"; : > "${f}"; done
chroot_exec "update-initramfs -c -k all" >/dev/null 2>&1
check "the tool ends with success" "0" "$?"
for f in /target/lib/modules/*/modules.dep /target/lib/modules/*/modules.dep.bin; do mv "${f}.good" "${f}"; done
check "…and the check does not let it pass" "no" "$(check_initramfs >/dev/null 2>&1 && echo yes || echo no)"
make_initramfs >/dev/null 2>&1
check "a good one does" "yes" "$(check_initramfs >/dev/null 2>&1 && echo yes || echo no)"
check "nothing skipped" "no" "$([[ -s /tmp/skipped ]] && echo yes || echo no)"
DONE=1; if [[ ${BAD} -eq 0 ]]; then echo "ALL PASSED"; else tail -15 "${LOG_FILE}"; echo "FAILED"; exit 1; fi
