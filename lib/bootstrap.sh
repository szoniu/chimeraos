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
    if has_network; then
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
