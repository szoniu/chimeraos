#!/usr/bin/env bash
# system.sh — timezone, locale, hostname, keymap, fstab, users, finalization
source "${LIB_DIR}/protection.sh"

# --- Timezone ---

# _windows_keeps_the_clock — Is there a Windows that starts on this computer?
#
# A BitLocker volume alone does not say so: nobody can look into it, and it can be a stick or a
# disk with data. A Windows that starts has its loader on an EFI partition.
_windows_keeps_the_clock() {
    if [[ "${WINDOWS_DETECTED:-0}" != "1" ]]; then return 1; fi
    if [[ -n "${WINDOWS_ESP:-}" || -d "${MOUNTPOINT}/boot/efi/EFI/Microsoft/Boot" || -d "${MOUNTPOINT}/boot/EFI/Microsoft/Boot" ]]; then return 0; fi
    local name locked=0
    for name in "${DETECTED_OSES[@]}"; do
        case "${name}" in
            *BitLocker*) locked=1 ;;
            *Windows*)   return 0 ;;
        esac
    done
    [[ ${locked} -eq 0 ]]
}

system_set_timezone() {
    local tz="${TIMEZONE:-UTC}"

    # Validate timezone
    if [[ ! -f "/usr/share/zoneinfo/${tz}" ]] && [[ ! -f "${MOUNTPOINT}/usr/share/zoneinfo/${tz}" ]]; then
        ewarn "Invalid timezone '${tz}', falling back to UTC"
        tz="UTC"
    fi

    einfo "Setting timezone: ${tz}"

    try "Setting timezone" \
        chroot_exec "ln -sf /usr/share/zoneinfo/${tz} /etc/localtime"

    # Hardware clock (UTC by default, localtime for dual-boot with Windows)
    if _windows_keeps_the_clock; then
        chroot_exec "echo localtime > /etc/hwclock" || true
        ewarn "Hardware clock set to localtime for Windows dual-boot"
    fi
}

# --- Locale ---

system_set_locale() {
    local locale="${LOCALE:-en_US.UTF-8}"
    einfo "Setting locale: ${locale}"

    # /etc/locale.conf — read by SDDM, elogind, and PAM
    chroot_exec "cat > /etc/locale.conf << LOCEOF
LANG=${locale}
LOCEOF"

    # /etc/profile.d/locale.sh — fallback for console/SSH sessions (dinit doesn't read locale.conf)
    chroot_exec "mkdir -p /etc/profile.d"
    chroot_exec "cat > /etc/profile.d/locale.sh << LOCEOF
export LANG=${locale}
LOCEOF"

    # Install musl-locales for locale data (musl has minimal built-in locale support)
    apk_install_if_available musl-locales

    einfo "Locale set to ${locale}"
}

# --- Hostname ---

system_set_hostname() {
    local hostname="${HOSTNAME:-chimera}"

    # Validate hostname (RFC 1123)
    if [[ ! "${hostname}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        ewarn "Invalid hostname '${hostname}', falling back to 'chimera'"
        hostname="chimera"
    fi

    einfo "Setting hostname: ${hostname}"

    chroot_exec "echo '${hostname}' > /etc/hostname"

    # Update /etc/hosts
    chroot_exec "cat > /etc/hosts << HOSTSEOF
# /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${hostname}.localdomain ${hostname}
HOSTSEOF"
}

# --- Keymap ---

system_set_keymap() {
    local keymap="${KEYMAP:-us}"
    einfo "Setting keymap: ${keymap}"

    # Chimera uses console-setup from Debian
    chroot_exec "mkdir -p /etc/default"
    chroot_exec "cat > /etc/default/keyboard << 'KBEOF'
XKBMODEL=\"pc105\"
XKBLAYOUT=\"${keymap}\"
XKBVARIANT=\"\"
XKBOPTIONS=\"\"
KBEOF"
}

# --- fstab ---

generate_fstab() {
    einfo "Generating /etc/fstab..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would generate fstab"
        return 0
    fi

    # Use genfstab if available (Chimera provides this)
    if command -v genfstab &>/dev/null; then
        try "Generating fstab with genfstab" _append_genfstab "${MOUNTPOINT}/etc/fstab"
    else
        # Manual fstab generation
        _generate_fstab_manual
    fi

    einfo "fstab generated"
}

# _append_genfstab <file> — Add what genfstab prints, nothing when it fails
_append_genfstab() {
    local printed
    printed=$(genfstab -U "${MOUNTPOINT}") || return 1
    # The EFI partition is mounted with sync only for the installation (_mount_esp)
    printed=$(sed -E '/^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+vfat[[:space:]]/ { s/([[:space:],])sync,/\1/; s/,sync([[:space:]])/\1/; }' <<< "${printed}")
    _fstab_escapes <<< "${printed}" >> "$1"
}

# _fstab_escapes — Turn \xNN into what fstab knows, from stdin to stdout
#
# genfstab copies the output of `findmnt -r`: a space is \x20 there and, without a UTF-8
# locale, so is every byte of "ł". In fstab only octal counts, so a subvolume with such a
# name was not mounted. Letters go in as they are, what would break the line as \NNN.
_fstab_escapes() {
    local line code char
    local LC_ALL=C     # byte by byte: half of a letter is no character in UTF-8
    while IFS= read -r line; do
        while [[ "${line}" =~ \\x([0-9a-fA-F]{2}) ]]; do
            code=$(( 16#${BASH_REMATCH[1]} ))
            if (( code <= 32 || code == 92 )); then
                printf -v char '\\%03o' "${code}"
            else
                printf -v char '%b' "\\x${BASH_REMATCH[1]}"
            fi
            line="${line/"${BASH_REMATCH[0]}"/"${char}"}"
        done
        printf '%s\n' "${line}" || return 1
    done
}

# --- crypttab ---

generate_crypttab() {
    if [[ "${LUKS_ENABLED:-no}" != "yes" ]]; then
        return 0
    fi

    einfo "Generating /etc/crypttab..."

    local luks_uuid
    luks_uuid=$(get_uuid "${LUKS_PARTITION}")

    if [[ -z "${luks_uuid}" ]]; then
        eerror "Cannot determine UUID for LUKS partition ${LUKS_PARTITION}"
        return 1
    fi

    echo "cryptroot UUID=${luks_uuid} none luks" > "${MOUNTPOINT}/etc/crypttab"

    einfo "crypttab generated for ${LUKS_PARTITION} (UUID=${luks_uuid})"
}

_generate_fstab_manual() {
    local fstab="${MOUNTPOINT}/etc/fstab"
    local fs="${FILESYSTEM:-ext4}"

    {
        echo "# /etc/fstab"
        echo "# Generated by ${INSTALLER_NAME} v${INSTALLER_VERSION}"
        echo "#"
        echo "# <fs>                                  <mountpoint>  <type>  <opts>                                  <dump/pass>"

        # Root filesystem
        local root_dev="${ROOT_PARTITION}"
        if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
            root_dev="/dev/mapper/cryptroot"
        fi
        local root_uuid
        root_uuid=$(get_uuid "${root_dev}")

        if [[ -n "${root_uuid}" ]]; then
            case "${fs}" in
                btrfs)
                    local root_opts="compress=zstd,noatime,defaults"
                    if btrfs_root_on_subvolume; then
                        root_opts="subvol=@,${root_opts}"
                    fi
                    echo "UUID=${root_uuid}   /             btrfs   ${root_opts}  0 1"
                    if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
                        local IFS=':'
                        local -a parts
                        read -ra parts <<< "${BTRFS_SUBVOLUMES}"
                        local idx
                        for (( idx = 0; idx < ${#parts[@]}; idx += 2 )); do
                            local subvol="${parts[$idx]}"
                            local mpoint="${parts[$((idx + 1))]}"
                            [[ "${subvol}" == "@" ]] && continue
                            echo "UUID=${root_uuid}   ${mpoint}          btrfs   subvol=${subvol// /\\040},compress=zstd,noatime,defaults  0 2"
                        done
                    fi
                    ;;
                ext4)
                    echo "UUID=${root_uuid}   /             ext4    noatime,defaults        0 1"
                    ;;
                xfs)
                    echo "UUID=${root_uuid}   /             xfs     noatime,defaults        0 1"
                    ;;
            esac
        else
            echo "${root_dev}              /             ${fs}     noatime,defaults        0 1"
        fi

        # ESP
        local esp_uuid
        esp_uuid=$(get_uuid "${ESP_PARTITION}")
        local esp_mount="/boot/efi"
        [[ "${BOOTLOADER_TYPE:-grub}" == "systemd-boot" ]] && esp_mount="/boot"

        if [[ -n "${esp_uuid}" ]]; then
            echo "UUID=${esp_uuid}   ${esp_mount}          vfat    noatime,defaults        0 2"
        else
            echo "${ESP_PARTITION}              ${esp_mount}          vfat    noatime,defaults        0 2"
        fi

        # Swap partition
        if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]]; then
            local swap_uuid
            swap_uuid=$(get_uuid "${SWAP_PARTITION}")
            if [[ -n "${swap_uuid}" ]]; then
                echo "UUID=${swap_uuid}   none          swap    sw              0 0"
            else
                echo "${SWAP_PARTITION}              none          swap    sw              0 0"
            fi
        fi

        echo "tmpfs                                   /tmp          tmpfs   defaults,nosuid,nodev   0 0"

    } > "${fstab}"
}

# --- Kernel ---

# make_initramfs — The image, from a list of kernel modules made just before
#
# The list can be empty after a power cut. That is no error to the tool that makes the
# image: it leaves the modules out.
make_initramfs() {
    local dir
    for dir in "${MOUNTPOINT}"/lib/modules/*/kernel; do
        [[ -d "${dir}" ]] || continue
        dir="${dir%/kernel}"
        chroot_exec "depmod ${dir##*/}" || return 1
    done
    chroot_exec "update-initramfs -c -k all"
}

# check_initramfs [driver...] — Can the image reach the root filesystem?
# With the driver has to come what it needs itself: made from an empty list of modules the
# image can have btrfs.ko, and nothing that btrfs.ko cannot be loaded without.
check_initramfs() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    local image list need name needs missing="" dir deps builtin
    local -a drivers=("${FILESYSTEM:-ext4}" "$@")
    for image in "${MOUNTPOINT}"/boot/initrd.img-*; do
        [[ -f "${image}" ]] || { eerror "There is no initramfs in /boot"; return 1; }
        list=$(chroot_exec "lsinitramfs /boot/${image##*/}" 2>/dev/null) || list=""
        # Cut off while it was written it is empty, or ends in the middle
        if [[ -z "${list}" ]]; then eerror "${image##*/} is empty or damaged. The system would not start"; return 1; fi
        # The kernel starts a script in there, and a script needs a shell
        if ! grep -E '(^|/)bin/(sh|busybox)$' <<< "${list}" >/dev/null; then eerror "${image##*/} has no shell. The system would not start"; return 1; fi
        # The kernel this image is for; another one has other modules
        deps="" builtin=""
        dir="${MOUNTPOINT}/lib/modules/${image##*/initrd.img-}"
        if [[ -s "${dir}/modules.dep" ]]; then deps=$(cat "${dir}/modules.dep"); fi
        if [[ -s "${dir}/modules.builtin" ]]; then builtin=$(cat "${dir}/modules.builtin"); fi
        for need in "${drivers[@]}"; do
            needs=$(sed -n "/^[^:]*\\/${need}[.]ko[^:\\/]*:/{s/://;p;}" <<< "${deps}" | \
                tr ' ' '\n' | sed '/^$/d; s|.*/||; s|[.]ko.*||' | sort -u)
            for name in ${needs:-${need}}; do
                # In the image, or in the kernel itself
                if grep -E "/${name}[.]ko" <<< "${list}"$'\n'"${builtin}" >/dev/null; then continue; fi
                missing+=" ${name}"
            done
        done
        if [[ -n "${missing}" ]]; then eerror "${image##*/} has no driver for:${missing}. The system would not start"; return 1; fi
    done
}

kernel_install() {
    local kernel_type="${KERNEL_TYPE:-lts}"
    einfo "Installing kernel: linux-${kernel_type}"

    case "${kernel_type}" in
        lts)
            apk_install "Installing LTS kernel" linux-lts
            ;;
        stable)
            apk_install "Installing stable kernel" linux-stable
            ;;
    esac

    # Install firmware meta-package (pulls in hardware-specific firmware subpackages)
    apk_install "Installing firmware" firmware-linux-meta

    # CPU microcode
    local ucode_pkg
    ucode_pkg=$(get_microcode_package "${CPU_VENDOR:-}")
    if [[ -n "${ucode_pkg}" ]]; then
        apk_install "Installing CPU microcode" "${ucode_pkg}"
    fi

    # cryptsetup-scripts: required for initramfs to pick up /etc/crypttab (LUKS boot)
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        apk_install "Installing cryptsetup scripts" cryptsetup-scripts
    fi

    # Generate initramfs
    try "Generating initramfs" make_initramfs
    try "Checking the initramfs" check_initramfs

    einfo "Kernel installed"
}

# --- Networking ---

install_networking() {
    einfo "Installing networking..."

    apk_install "Installing NetworkManager" networkmanager

    # Enable NetworkManager via dinit
    try "Enabling NetworkManager" \
        chroot_exec "dinitctl -o enable networkmanager"

    einfo "Networking configured"
}

# --- Users ---

# _drop_account_leftovers — What a power cut leaves behind useradd and chpasswd
#
# They write a new /etc/shadow next to the old one (shadow.cioXXXXXX) and rename it. Cut in
# between, the finished system would keep a copy with password hashes for good. Nobody else
# changes accounts in there, so a lock is a leftover, too, and with the number of a living
# process in it useradd would refuse to work.
_drop_account_leftovers() {
    # Ours, from a run that ended between writing the hash and handing it over
    rm -f "${MOUNTPOINT:?}"/tmp/.pw_hash_*
    local file left
    for file in passwd shadow group gshadow subuid subgid; do
        for left in "${MOUNTPOINT}/etc/${file}".cio?????? "${MOUNTPOINT}/etc/${file}+" "${MOUNTPOINT}/etc/${file}".[0-9]* "${MOUNTPOINT}/etc/${file}.lock"; do
            # A lock has the number of a process: passwd.4711. passwd.20261230 or shadow.1.bak
            # is a copy somebody has made.
            if [[ "${left##*/}" =~ \.[0-9] && ! "${left##*/}" =~ \.[0-9]{1,7}$ ]]; then continue; fi
            if [[ -f "${left}" || -L "${left}" ]]; then try "Removing ${left}" rm -f "${left}"; fi
        done
    done
}

system_create_users() {
    einfo "Creating users..."
    _drop_account_leftovers

    # Set root password (chpasswd -e avoids exposing hash in process list)
    if [[ -n "${ROOT_PASSWORD_HASH:-}" ]]; then
        # Write hash to temp file to avoid shell expansion of $ in hash
        ( umask 077; echo "root:${ROOT_PASSWORD_HASH}" > "${MOUNTPOINT}/tmp/.pw_hash_$$" )
        try "Setting root password" \
            chroot_exec "chpasswd -e < /tmp/.pw_hash_$$ && rm -f /tmp/.pw_hash_$$"
        rm -f "${MOUNTPOINT}/tmp/.pw_hash_$$" 2>/dev/null
    fi

    # Create regular user
    if [[ -n "${USERNAME:-}" ]]; then
        local groups="${USER_GROUPS:-wheel,audio,video,input,plugdev}"

        # Filter out groups that don't exist on the target system
        local valid_groups=""
        local g
        IFS=',' read -ra _groups <<< "${groups}"
        for g in "${_groups[@]}"; do
            if chroot_exec "getent group ${g}" &>/dev/null; then
                valid_groups+="${valid_groups:+,}${g}"
            else
                ewarn "Group '${g}' does not exist, skipping"
            fi
        done
        groups="${valid_groups:-wheel}"

        # Install bash (not in base-full) and use it as login shell
        apk_install_if_available bash

        local user_shell="/bin/sh"
        if chroot_exec "test -x /bin/bash" 2>/dev/null; then
            user_shell="/bin/bash"
        fi

        # After a power cut in this phase the account is there, perhaps half-made. One of
        # the system (games, nobody) is not ours: useradd refuses it, and says so.
        local uid home="/home/${USERNAME}"
        uid=$(chroot_exec "id -u ${USERNAME}" 2>/dev/null) || uid=""
        if [[ "${uid}" =~ ^[0-9]+$ && ${uid} -ge 1000 && ${uid} -lt 60000 ]]; then
            try "Completing user ${USERNAME}" \
                chroot_exec "{ getent group \$(id -g ${USERNAME}) >/dev/null || groupadd -g \$(id -g ${USERNAME}) ${USERNAME}; } && usermod -s ${user_shell} -aG ${groups} ${USERNAME} && mkdir -p ${home} && { [ ! -d /etc/skel ] || [ -n \"\$(ls -A ${home})\" ] || cp -a /etc/skel/. ${home}/; } && chown -R ${USERNAME}:\$(id -g ${USERNAME}) ${home} && chmod 700 ${home}"
        else
            try "Creating user ${USERNAME}" \
                chroot_exec "useradd -m -G ${groups} -s ${user_shell} ${USERNAME}"
        fi

        if [[ -n "${USER_PASSWORD_HASH:-}" ]]; then
            # Write hash to temp file to avoid shell expansion of $ in hash
            ( umask 077; echo "${USERNAME}:${USER_PASSWORD_HASH}" > "${MOUNTPOINT}/tmp/.pw_hash_$$" )
            try "Setting user password" \
                chroot_exec "chpasswd -e < /tmp/.pw_hash_$$ && rm -f /tmp/.pw_hash_$$"
            rm -f "${MOUNTPOINT}/tmp/.pw_hash_$$" 2>/dev/null
        fi

        # Setup doas (Chimera uses doas instead of sudo by default)
        chroot_exec "mkdir -p /etc"
        chroot_exec "echo 'permit persist :wheel' > /etc/doas.conf"
        chroot_exec "chmod 0400 /etc/doas.conf"

        einfo "User ${USERNAME} created with groups: ${groups}"
    fi

    # SSH
    if [[ "${ENABLE_SSH:-no}" == "yes" ]]; then
        apk_install "Installing OpenSSH" openssh

        try "Enabling sshd" \
            chroot_exec "dinitctl -o enable sshd"

        einfo "SSH server enabled"
    fi
}

# --- Finalization ---

# _install_gum_to_target — gum on the installed system, for dotfiles and scripts
# (it is not in the Chimera repos)
#
# Always out of the archive: it used to be copied from a directory in /tmp, with
# whatever had been planted there (chimeraos#7). Never a reason to stop the installation.
_install_gum_to_target() {
    local archive="${DATA_DIR:-}/gum.tar.gz" target="${MOUNTPOINT}/usr/local/bin/gum" tmp
    [[ -f "${archive}" ]] || return 0
    if tmp=$(mktemp -d) && \
       tar xzf "${archive}" -C "${tmp}" --strip-components=1 "gum_${GUM_VERSION}_Linux_x86_64/gum" 2>/dev/null && \
       mkdir -p "${target%/*}" && cp "${tmp}/gum" "${target}" && chmod 755 "${target}"; then
        einfo "Installed gum to /usr/local/bin/gum"
    else
        rm -f "${target}" || true    # half of a program is worse than none
        ewarn "gum was not installed to /usr/local/bin"
    fi
    if [[ -n "${tmp}" ]]; then rm -rf "${tmp}" || true; fi
}

system_finalize() {
    einfo "Finalizing system..."

    # Enable syslog
    try "Enabling syslog" \
        chroot_exec "dinitctl -o enable syslog-ng" 2>/dev/null || true

    # Generate machine-id
    chroot_exec "dbus-uuidgen --ensure=/etc/machine-id" 2>/dev/null || true

    # Set correct date/time inside chroot if possible
    chroot_exec "hwclock --systohc" 2>/dev/null || true

    _install_gum_to_target

    # Checkpoints and the config stay for now: without them a crash here would leave a
    # finished system that the next run formats. See _execute_phase.

    einfo "System finalization complete"
}
