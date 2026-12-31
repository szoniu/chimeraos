#!/usr/bin/env bash
# bootstrap.sh — chimera-bootstrap and apk operations
source "${LIB_DIR}/protection.sh"

_BOOTSTRAP_STASH=""

# _bootstrap_stash — Take what the disks phase has put on the target out of the way
#
# The target has to be empty for the bootstrap, and by then it holds the checkpoints,
# the config for --resume and the log. Deleted along with the rest, the log took the
# installer down: its directory was gone, and the next message could not be written.
_bootstrap_stash() {
    local stash
    stash=$(mktemp -d "${TMPDIR:-/tmp}/chimera-stash.XXXXXX") || die "Cannot create a temporary directory"
    _BOOTSTRAP_STASH="${stash}"
    if [[ "${CHECKPOINT_DIR}" == "${MOUNTPOINT}"/* ]]; then
        mkdir -p "${stash}/checkpoints"
        cp -a "${CHECKPOINT_DIR}/." "${stash}/checkpoints/" 2>/dev/null || true
        CHECKPOINT_DIR="${stash}/checkpoints"
        export CHECKPOINT_DIR
        checkpoint_drop_from bootstrap
    fi
    local var
    for var in LOG_FILE SKIPPED_LOG; do
        [[ "${!var:-}" == "${MOUNTPOINT}"/* ]] || continue
        cat "${!var}" > "${stash}/${var}" 2>/dev/null || true
        printf -v "${var}" '%s' "${stash}/${var}"
        export "${var?}"
    done
}

# _bootstrap_unstash — Put it back, and mount what the cleanup has unmounted
#
# The other subvolumes of a btrfs too: without them /home was written into @, where
# the empty @home hides it from the first boot on.
_bootstrap_unstash() {
    mount_filesystems
    # With /var/log on a subvolume of its own both logs are still there; the copy has it all
    if [[ -n "${_BOOTSTRAP_STASH:-}" ]]; then rm -f "${MOUNTPOINT}/var/log/chimera-installer.log" "${MOUNTPOINT}/var/log/chimera-installer-skipped.log"; fi
    if [[ -s "${SKIPPED_LOG:-}" && "${SKIPPED_LOG}" != "${MOUNTPOINT}"/* ]]; then
        mkdir -p "${MOUNTPOINT}/var/log"
        cat "${SKIPPED_LOG}" >> "${MOUNTPOINT}/var/log/chimera-installer-skipped.log" || true
    fi
    log_relocate_to_target
    checkpoint_migrate_to_target
    _save_config_to_target
    # Written anew, on xfs they are in the journal only, and the longest download comes next
    checkpoint_settle
    if [[ -n "${_BOOTSTRAP_STASH:-}" ]]; then rm -rf "${_BOOTSTRAP_STASH}"; _BOOTSTRAP_STASH=""; fi
}

# bootstrap_install — Install base Chimera Linux system
bootstrap_install() {
    einfo "Installing Chimera Linux base system..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would run chimera-bootstrap ${MOUNTPOINT}"
        return 0
    fi

    # chimera-bootstrap requires an empty directory
    # If retrying after a failed attempt, or ESP/config created dirs, clean up
    if [[ -d "${MOUNTPOINT}" ]] && [[ -n "$(ls -A "${MOUNTPOINT}" 2>/dev/null)" ]]; then
        ewarn "Target directory ${MOUNTPOINT} is not empty — cleaning up"
        _bootstrap_stash

        # Unmount ALL nested mounts (including ESP — will re-mount after bootstrap)
        local -a nested_mounts
        readarray -t nested_mounts < <(awk -v mp="${MOUNTPOINT}" \
            '$2 ~ "^"mp"/" {print $2}' \
            "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null | sort -r)
        local m
        for m in "${nested_mounts[@]}"; do
            [[ -z "${m}" ]] && continue
            umount -l "${m}" 2>/dev/null || true
        done

        # rm goes through whatever is still mounted: a shared ESP, @home
        if awk -v mp="${MOUNTPOINT}" '$2 ~ "^"mp"/" { found = 1 } END { exit !found }' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null; then
            die "Something under ${MOUNTPOINT} cannot be unmounted — nothing was deleted. Reboot the live system and run --resume."
        fi

        # Remove ALL contents (chimera-bootstrap needs a truly empty directory)
        find "${MOUNTPOINT}" -mindepth 1 -maxdepth 1 \
            -exec rm -rf {} + 2>/dev/null || true
    fi

    # Back at once, when chimera-bootstrap accepts a target with files in it: it needs
    # the network more than any other phase, and without this a failure left nothing
    # for --resume to find. An older one gets them after it is done, or on the way out
    # (cleanup in install.sh).
    local -a force=()
    if chimera-bootstrap -h 2>&1 | grep -E '^ *-f ' >/dev/null; then
        force=(-f)
        _bootstrap_unstash
    fi

    # chimera-bootstrap installs base-full by default
    # -l flag = local (from live ISO, offline)
    # without -l = network install (downloads latest)
    if has_network && repository_answers; then
        try "Bootstrap Chimera Linux (network)" \
            chimera-bootstrap "${force[@]}" "${MOUNTPOINT}"
    else
        try "Bootstrap Chimera Linux (local/offline)" \
            chimera-bootstrap "${force[@]}" -l "${MOUNTPOINT}"
    fi

    if [[ ${#force[@]} -eq 0 ]]; then _bootstrap_unstash; fi

    einfo "Base system installed to ${MOUNTPOINT}"
}

# apk_update — Update package database and upgrade
apk_update() {
    einfo "Updating package database..."

    try "Updating apk index" \
        chroot_exec "apk update"

    try "Upgrading packages" \
        chroot_exec "apk upgrade --available"

    # Essential tools not in base-full (needed for daily use, building from source, etc.)
    einfo "Installing essential tools..."
    apk_install "Installing essential tools" \
        curl wget git

    einfo "Packages up to date"
}

# _restore_empty_configs — Put back configuration files that a power cut has emptied
#
# Cut off in the middle of a package, its files in /etc can be there with nothing
# inside. After --resume apk takes them for files changed by the user, keeps them and
# leaves the real ones next to them as .apk-new. An empty initramfs.conf was the end
# of the installation.
_restore_empty_configs() {
    local new old
    while IFS= read -r -d '' new; do
        old="${new%.apk-new}"
        if [[ -f "${old}" && ! -s "${old}" && -s "${new}" ]]; then
            ewarn "${old#"${MOUNTPOINT}"} was empty after an interrupted installation, restoring it"
            mv -f "${new}" "${old}"
        fi
    done < <(find "${MOUNTPOINT}/etc" -type f -name '*.apk-new' -print0 2>/dev/null)
}

# _newer_than <file> — Of the paths on stdin, below the target, those changed after it
# Whole seconds: checkpoint_set waits for the next one, so what was written before the
# checkpoint is never taken for later.
# By the time of the change: apk gives files the date of their package. Two kinds of stat:
# busybox and coreutils, or the one of BSD (Chimera).
_newer_than() {
    local since how=(-c "%Z %n")
    if stat -c %Y "$1" >/dev/null 2>&1; then since=$(stat -c %Y "$1"); else since=$(stat -f %m "$1") || return 0; how=(-f "%c %N"); fi
    ( cd "${MOUNTPOINT}" && tr '\n' '\0' | xargs -0 stat "${how[@]}" 2>/dev/null ) | \
        awk -v since="${since}" '$1 > since { sub(/^[0-9]+ /, ""); print }' || true
}

# _target_apk — apk working on the target, but the one of the live system: after a power
# cut the one in there may be damaged itself
_target_apk() { apk --root "${MOUNTPOINT}" "$@"; }

# restore_apk_world — Put back the list of packages a power cut has emptied
#
# /etc/apk/world names the packages the system is made of. apk writes a new one and never
# waits for the disk. With an empty one the next "apk add" removes everything that is not
# on its command line: the whole system, and it ends with 0.
restore_apk_world() {
    local world="${MOUNTPOINT}/etc/apk/world" copy="${MOUNTPOINT}${WORLD_ON_TARGET}" wanted have="" line lost=""
    # The architecture, written the same way. Without the file apk takes its own; with an
    # empty one there is not a single package for it.
    if [[ -e "${world%world}arch" && ! -s "${world%world}arch" ]]; then rm -f "${world%world}arch"; fi
    have=$(cat "${world}" 2>/dev/null) || have=""
    # An installation started by an older version has no copy
    if [[ -s "${copy}" ]]; then wanted=$(cat "${copy}")
    elif [[ -z "${have}" ]]; then wanted=$(_target_apk info -q 2>/dev/null) || wanted=""
    else return 0; fi
    while IFS= read -r line; do
        if [[ -n "${line}" && $'\n'"${have}"$'\n' != *$'\n'"${line}"$'\n'* ]]; then lost+="${line}"$'\n'; fi
    done <<< "${wanted}"
    # Cut off in the middle of a name it wants a package that does not exist, and apk
    # refuses to do anything at all. Of what only the damaged list has, installed packages
    # stay; the others are asked for again by the step that has not finished.
    if [[ -n "${lost}" || ( -s "${world}" && -n "$(tail -c 1 "${world}")" ) ]]; then
        local installed kept="" name
        installed=$'\n'$(_target_apk info -q 2>/dev/null)$'\n' || installed=$'\n'
        while IFS= read -r line; do
            name="${line%%[<>=~@]*}"
            if [[ $'\n'"${wanted}"$'\n' == *$'\n'"${line}"$'\n'* || "${installed}" == *$'\n'"${name}"$'\n'* ]]; then kept+="${line}"$'\n'; fi
        done <<< "${have}"
        ewarn "The list of installed packages was damaged by the interruption, restoring it"
        printf '%s\n' "${kept}" "${lost}" | sed '/^$/d' | LC_ALL=C sort -u > "${world}.new"
        mv -f "${world}.new" "${world}"
    fi
    [[ -s "${world}" ]] || die "/etc/apk/world of the new system is empty: apk would remove everything. Nothing was changed. To install again, run ./install.sh"
}

# _damaged_files <checkpoint> — Files of packages that are not what they have to be
# U: not what the package has brought. One changed before the checkpoint is a setting of a
# finished step. X: gone; in /etc somebody may have removed it on purpose. e: it cannot
# be read.
_damaged_files() {
    local all
    all=$(_target_apk audit --system 2>/dev/null) || true
    sed -n 's/^U //p' <<< "${all}" | _newer_than "$1"
    sed -n 's/^[Xe] //p' <<< "${all}" | grep -v '^etc/' || true
}

# _without_a_directory — Packages with a whole directory gone. The audit does not say so.
_without_a_directory() {
    local pkg dir
    awk '/^P:/ { p = substr($0, 3) } /^F:./ { print p, substr($0, 3) }' "${MOUNTPOINT}/lib/apk/db/installed" 2>/dev/null | \
        while read -r pkg dir; do
            case "${dir}" in etc|etc/*|dev|dev/*|proc|proc/*|run|run/*|sys|sys/*|tmp|tmp/*) continue ;; esac
            if [[ ! -d "${MOUNTPOINT}/${dir}" ]]; then echo "${pkg}"; fi
        done | sort -u
}

# _owners — The packages of the files on stdin, on one line
_owners() {
    # A file no package knows makes it end with an error, after it has answered for the others
    sed '/^$/d; s|^|/|' | tr '\n' '\0' | \
        { xargs -0 apk --root "${MOUNTPOINT}" info --who-owns 2>/dev/null || true; } | \
        sed -n 's/.* is owned by \(.*\)-[^-]*-r[0-9]*$/\1/p' | sort -u | paste -sd' ' -
}

# apk_repair_interrupted — Make good what an interrupted phase has left behind
#
# Runs when an installation is entered again. Everything up to the last checkpoint is on
# the disk, checkpoint_set waits for it. What was written later may be there by name only,
# as an empty file. For apk such a package is installed: "apk add" ends with 0 and leaves
# it alone. An empty list of kernel modules is the worst of them. The image made from it
# has no driver, nobody says a word, and the finished system does not start.
apk_repair_interrupted() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    local cp_name last="" file empty="" owners left
    for cp_name in "${CHECKPOINTS[@]}"; do
        # Every run does this one again, so it is always the newest and says nothing
        if [[ "${cp_name}" == "preflight" ]]; then continue; fi
        if checkpoint_reached "${cp_name}" && [[ -z "${last}" || "${CHECKPOINT_DIR}/${cp_name}" -nt "${last}" ]]; then
            last="${CHECKPOINT_DIR}/${cp_name}"
        fi
    done
    [[ -n "${last}" ]] || return 0

    einfo "Checking the packages after the last finished step..."
    restore_apk_world
    # A package can bring an account of its own: cut off there, it leaves a lock, and the
    # next one is not made, without an error
    _drop_account_leftovers
    # What is in /etc is ours or the user's, and only an empty file is damage. Out of the
    # way before apk starts: it would keep the file and put the right one next to it. And a
    # package can add a line to its own file, then nobody sees any more that it was empty:
    # an initramfs came out of that without a shell. apk itself does not know these files
    # when it was cut off before it wrote its database.
    while IFS= read -r file; do
        [[ -n "${file}" ]] || continue
        rm -f "${MOUNTPOINT}/${file}"; empty+="${file}"$'\n'
    done <<< "$(cd "${MOUNTPOINT}" && find etc -xdev -type f -size 0 ! -path 'etc/apk/*' 2>/dev/null | _newer_than "${last}")"
    # Cut off in the middle the database is worse than empty: apk refuses every command.
    local database="${MOUNTPOINT}/lib/apk/db/installed"
    if [[ -s "${database}" ]] && ! _target_apk info -q >/dev/null 2>&1; then : > "${database}"; fi
    # The database can be the empty file: then nothing is installed, and an audit of
    # nothing finds no damage. "add" without a name brings back what is on the list.
    local lost=""
    if [[ -n "$(_missing_from_database)" ]]; then
        ewarn "The database of installed packages was damaged by the interruption, installing them again"
        try "Installing the packages again" _target_apk add --update-cache
        _restore_empty_configs
        lost=yes
    fi
    owners=$({ _damaged_files "${last}"; printf '%s\n' "${empty}"; } | _owners)
    owners=$({ tr ' ' '\n' <<< "${owners}"; _without_a_directory; } | sed '/^$/d' | sort -u | paste -sd' ' -)

    if [[ -n "${owners}" ]]; then
        local -a list
        read -ra list <<< "${owners}"
        ewarn "Damaged by the interruption: ${list[*]}"
        try "Reinstalling ${#list[@]} damaged packages" _target_apk fix --update-cache --reinstall "${list[@]}"
        _restore_empty_configs
        # The repository keeps only the newest version. When it has moved on since then,
        # "fix" skips the package, and that is no error to it.
        if [[ -n "$(_damaged_files "${last}")" ]]; then
            try "Updating the packages" _target_apk upgrade --update-cache
            _restore_empty_configs
            left=$(_damaged_files "${last}" | _owners)
            if [[ -n "${left}" ]]; then
                ewarn "Still damaged: ${left}"
                printf '%s\t%s\tcmd: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "Repairing packages: ${left}" \
                    "apk fix --reinstall ${left}" >> "${SKIPPED_LOG}" || true
            fi
        fi
    fi
    # Before that phase is done it makes the image itself. The image belongs to no package:
    # whether it is whole, only a look into it can tell.
    if checkpoint_reached "kernel"; then
        # dm-crypt not before that phase: crypttab may not have been there yet
        local -a drivers=()
        if [[ "${LUKS_ENABLED:-no}" == "yes" ]] && checkpoint_reached "bootloader"; then drivers=("dm-crypt"); fi
        if [[ -n "${owners}${lost}" || -n "$(_damaged_module_lists)" ]] || ! check_initramfs "${drivers[@]}" >/dev/null 2>&1; then
            try "Generating initramfs" make_initramfs
            try "Checking the initramfs" check_initramfs "${drivers[@]}"
        fi
    fi
    # The next power cut must not undo it
    sync -f "${MOUNTPOINT}" 2>/dev/null || sync
}

# _missing_from_database — Packages on the list that apk does not know to be installed
_missing_from_database() {
    local installed name
    installed=$'\n'$(_target_apk info -q 2>/dev/null)$'\n' || installed=$'\n'
    while IFS= read -r name || [[ -n "${name}" ]]; do
        name="${name%%[<>=~@]*}"
        # "!name" must not be there, "cmd:name" is no name of a package
        [[ -n "${name}" && "${name}" != "!"* && "${name}" != *:* ]] || continue
        if [[ "${installed}" != *$'\n'"${name}"$'\n'* ]]; then echo "${name}"; fi
    done < "${MOUNTPOINT}/etc/apk/world"
}

# _damaged_module_lists — Kernels whose list of modules is empty or missing
_damaged_module_lists() {
    local dir
    for dir in "${MOUNTPOINT}"/lib/modules/*/kernel; do
        dir="${dir%/kernel}"
        if [[ -d "${dir}" && ( ! -s "${dir}/modules.dep" || ! -s "${dir}/modules.dep.bin" ) ]]; then echo "${dir##*/}"; fi
    done
}

# apk_install — Install packages via apk inside chroot
# Usage: apk_install "description" pkg1 pkg2 ...
apk_install() {
    local desc="$1"
    shift
    local -a pkgs=("$@")

    if [[ ${#pkgs[@]} -eq 0 ]]; then
        return 0
    fi

    try "${desc}" \
        chroot_exec "apk add ${pkgs[*]}"
    _restore_empty_configs
}

# apk_install_if_available — Install package only if it exists in repo
apk_install_if_available() {
    local pkg="$1"

    if chroot_exec "apk search -e ${pkg}" >> "${LOG_FILE}" 2>&1; then
        try "Installing ${pkg}" chroot_exec "apk add ${pkg}"
        _restore_empty_configs
    else
        ewarn "Package ${pkg} not found in repositories, skipping"
    fi
}

# enable_user_repo — Enable the user repository
enable_user_repo() {
    einfo "Enabling user repository..."
    try "Enabling chimera-repo-user" \
        chroot_exec "apk add chimera-repo-user"
    try "Updating repos" \
        chroot_exec "apk update"
}

# --- Peripheral install functions ---

# install_fingerprint_tools — Install fingerprint reader support
install_fingerprint_tools() {
    if [[ "${ENABLE_FINGERPRINT:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing fingerprint reader support..."
    apk_install "Installing fprintd" fprintd libfprint
    einfo "Fingerprint support installed"
}

# install_thunderbolt_tools — Install Thunderbolt device manager
install_thunderbolt_tools() {
    if [[ "${ENABLE_THUNDERBOLT:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing Thunderbolt support..."
    apk_install "Installing bolt" bolt
    einfo "Thunderbolt support installed"
}

# install_sensor_tools — Install IIO sensor proxy
install_sensor_tools() {
    if [[ "${ENABLE_SENSORS:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing IIO sensor support..."
    apk_install "Installing iio-sensor-proxy" iio-sensor-proxy
    einfo "IIO sensor support installed"
}

# install_wwan_tools — Install WWAN/LTE modem support
install_wwan_tools() {
    if [[ "${ENABLE_WWAN:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing WWAN/LTE support..."
    apk_install "Installing ModemManager" modemmanager libmbim libqmi
    einfo "WWAN/LTE support installed"
}
