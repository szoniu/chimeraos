#!/usr/bin/env bash
# bootloader.sh — GRUB or systemd-boot installation
source "${LIB_DIR}/protection.sh"

# bootloader_install — Install and configure bootloader
bootloader_install() {
    local boot_type="${BOOTLOADER_TYPE:-grub}"

    case "${boot_type}" in
        grub)
            _install_grub
            ;;
        systemd-boot)
            _install_systemd_boot
            ;;
    esac
}

# _efi_entries_here — Boot entries of the firmware that point to THIS ESP and are used
# Returns 1 when that cannot be found out.
_efi_entries_here() {
    local partuuid entries here order line number
    partuuid=$(blkid -s PARTUUID -o value "${ESP_PARTITION:-}" 2>/dev/null) || partuuid=""
    # Before version 18 the paths are shown only with -v
    entries=$(chroot_exec "efibootmgr -v" 2>/dev/null) || entries=""
    if [[ -z "${partuuid}" || -z "${entries}" ]]; then return 1; fi
    # On a disk with an MBR blkid says 1234abcd-01 and efibootmgr HD(1,MBR,0x1234abcd,...
    here="${partuuid}"
    if [[ "${partuuid}" =~ ^([0-9A-Fa-f]{8})-([0-9A-Fa-f]{2})$ ]]; then
        here="HD($(( 16#${BASH_REMATCH[2]} )),MBR,0x${BASH_REMATCH[1]},"
    fi
    order=$(sed -n 's/^BootOrder: *//p' <<< "${entries}")
    while IFS= read -r line; do
        # Without the star it is switched off, and one that is not in the order is not tried
        [[ "${line}" =~ ^Boot([0-9A-Fa-f]{4})\* ]] || continue
        number="${BASH_REMATCH[1]}"
        if [[ -n "${order}" && ",${order^^}," != *",${number^^},"* ]]; then continue; fi
        if grep -iF "${here}" <<< "${line}" >/dev/null; then printf '%s\n' "${line}"; fi
    done <<< "${entries}"
}

# _ensure_efi_entry — An entry of the firmware that points to THIS partition
#
# grub-install 2.16 looks at the path only: with an entry left by an earlier
# installation it says "already registered" and adds nothing. That one names a
# partition which is gone, and the new system does not start. Entries of others stay:
# there may be a second Chimera on another disk.
_ensure_efi_entry() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    local ESP_PARTITION="${ESP_PARTITION:-}"
    local loader='\EFI\chimera\grubx64.efi' number entries
    number=$(cat "${SYSFS:-/sys}/class/block/$(basename "$(readlink -f "${ESP_PARTITION}")")/partition" 2>/dev/null) || number=""
    if [[ -z "${number}" ]] || ! entries=$(_efi_entries_here); then
        ewarn "Cannot check the UEFI boot entry. If the system does not start, add ${loader} in the firmware setup."
        return 0
    fi
    if grep -iF "${loader}" <<< "${entries}" >/dev/null; then return 0; fi
    try "Adding the UEFI boot entry" \
        chroot_exec "efibootmgr -q -c -d '$(whole_disk_of "${ESP_PARTITION}")' -p ${number} -L chimera -l '${loader}'"
}

# _hibernation_param — Where the start looks for a saved session: resume=, or noresume
#
# elogind sees a swap partition and offers hibernation. Without resume= it then fails, and
# with noresume it knows that nothing would come back: the desktop does not offer it, nor
# choose it by itself on an empty battery. Not next to an encrypted system: the key to it
# would lie in the open.
_hibernation_param() {
    local uuid=""
    if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" && "${LUKS_ENABLED:-no}" != "yes" ]]; then
        uuid=$(get_uuid "${SWAP_PARTITION}") || uuid=""
    fi
    if [[ -n "${uuid}" ]]; then echo "resume=UUID=${uuid}"; else echo "noresume"; fi
}

# _install_grub — Install GRUB for x86_64 EFI
_install_grub() {
    einfo "Installing GRUB bootloader..."

    apk_install "Installing GRUB" grub-x86_64-efi

    # Ensure ESP is mounted (chimera-chroot cleanup or resume may have lost it)
    local efi_dir="/boot/efi"
    if [[ -n "${ESP_PARTITION:-}" ]] && ! mountpoint -q "${MOUNTPOINT}${efi_dir}" 2>/dev/null; then
        einfo "Re-mounting ESP at ${efi_dir}..."
        mkdir -p "${MOUNTPOINT}${efi_dir}"
        try "Mounting ESP" mount "${ESP_PARTITION}" "${MOUNTPOINT}${efi_dir}"
    fi

    # UMPC portrait-panel quirk: fbcon for early console + panel_orientation
    # for KMS-aware compositors (KWin, Mutter). Without this the first boot
    # (GRUB -> console -> SDDM/GDM -> Plasma/GNOME) shows the image rotated
    # because the panel is mounted physically rotated relative to the casing.
    local default_params="quiet"
    if [[ "${UMPC_DETECTED:-0}" == "1" ]] && [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
        default_params="${default_params} fbcon=rotate:${UMPC_FBCON_ROTATE} video=${UMPC_VIDEO_CONNECTOR}:panel_orientation=${UMPC_PANEL_ORIENTATION}"
        einfo "UMPC panel rotation applied to GRUB_CMDLINE_LINUX_DEFAULT"
    fi

    # Configure /etc/default/grub BEFORE grub-install (LUKS requires CRYPTODISK=y at install time)
    chroot_exec "mkdir -p /etc/default"
    chroot_exec "cat > /etc/default/grub << 'GRUBEOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
GRUB_DISTRIBUTOR=\"Chimera\"
GRUB_CMDLINE_LINUX_DEFAULT=\"${default_params}\"
GRUBEOF"

    local resume
    resume=$(_hibernation_param)
    if [[ "${LUKS_ENABLED:-no}" != "yes" ]]; then
        chroot_exec "echo 'GRUB_CMDLINE_LINUX=\"${resume}\"' >> /etc/default/grub"
    fi
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        chroot_exec "cat >> /etc/default/grub << 'GRUBEOF'

# LUKS encryption support
GRUB_CMDLINE_LINUX=\"root=/dev/mapper/cryptroot ${resume}\"
GRUB_ENABLE_CRYPTODISK=y
GRUBEOF"
    fi

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]]; then
        apk_install_if_available os-prober
        chroot_exec "echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub" || true
    fi

    # Install GRUB to ESP with unique bootloader-id (avoid overwriting other OS entries)
    try "Installing GRUB to ${efi_dir}" \
        chroot_exec "grub-install --efi-directory=${efi_dir} --bootloader-id=chimera"
    _ensure_efi_entry

    # Regenerate initramfs with LUKS support if needed (crypttab written in fstab phase)
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        try "Regenerating initramfs with LUKS support" \
            make_initramfs
        try "Checking the initramfs" check_initramfs dm-crypt
    fi

    # Generate GRUB config
    try "Generating GRUB configuration" \
        chroot_exec "update-grub"

    einfo "GRUB installed"
}

# _install_systemd_boot — Install systemd-boot
_install_systemd_boot() {
    einfo "Installing systemd-boot bootloader..."

    apk_install "Installing systemd-boot" systemd-boot

    # Ensure ESP is mounted at /boot (systemd-boot uses /boot, not /boot/efi)
    if [[ -n "${ESP_PARTITION:-}" ]] && ! mountpoint -q "${MOUNTPOINT}/boot" 2>/dev/null; then
        einfo "Re-mounting ESP at /boot..."
        mkdir -p "${MOUNTPOINT}/boot"
        try "Mounting ESP" mount "${ESP_PARTITION}" "${MOUNTPOINT}/boot"
    fi

    # Install bootloader
    try "Installing systemd-boot" \
        chroot_exec "bootctl install"

    # UMPC portrait-panel quirk: fbcon for early console + panel_orientation
    # for KMS-aware compositors. Drop a cmdline fragment so gen-systemd-boot
    # picks it up when it generates the entry options.
    if [[ "${UMPC_DETECTED:-0}" == "1" ]] && [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
        local umpc_cmdline="fbcon=rotate:${UMPC_FBCON_ROTATE} video=${UMPC_VIDEO_CONNECTOR}:panel_orientation=${UMPC_PANEL_ORIENTATION}"
        chroot_exec "mkdir -p /etc/cmdline.d"
        chroot_exec "printf '%s\n' '${umpc_cmdline}' > /etc/cmdline.d/10-umpc-rotation.conf"
        einfo "UMPC panel rotation written to /etc/cmdline.d/10-umpc-rotation.conf"
    fi

    # gen-systemd-boot reads it for every entry, also when a new kernel is installed
    local resume
    resume=$(_hibernation_param)
    # No sed -i: the one of Chimera is from BSD and takes the next word for a suffix
    chroot_exec "mkdir -p /etc/default; f=/etc/default/systemd-boot; touch \$f; { grep -v '^SD_BOOT_CMDLINE=' \$f; echo 'SD_BOOT_CMDLINE=\"${resume}\"'; } > \$f.new; cat \$f.new > \$f; rm -f \$f.new"

    # Generate boot entries
    try "Generating boot entries" \
        chroot_exec "gen-systemd-boot"

    # Belt-and-suspenders: ensure the rotation params are present in the
    # generated entry options (in case gen-systemd-boot ignores /etc/cmdline.d).
    if [[ "${UMPC_DETECTED:-0}" == "1" ]] && [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
        local umpc_params="fbcon=rotate:${UMPC_FBCON_ROTATE} video=${UMPC_VIDEO_CONNECTOR}:panel_orientation=${UMPC_PANEL_ORIENTATION}"
        chroot_exec "for f in /boot/loader/entries/*.conf; do [ -f \"\$f\" ] || continue; grep -q 'panel_orientation=' \"\$f\" && continue; if grep -q '^options ' \"\$f\"; then sed -i \"s|^options .*|& ${umpc_params}|\" \"\$f\"; else printf 'options %s\n' '${umpc_params}' >> \"\$f\"; fi; done" || true
        einfo "UMPC panel rotation applied to systemd-boot entry options"
    fi

    # LUKS support: regenerate initramfs with crypttab, regenerate boot entries
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        try "Regenerating initramfs with LUKS support" \
            make_initramfs
        try "Checking the initramfs" check_initramfs dm-crypt
        try "Regenerating boot entries with LUKS" \
            chroot_exec "gen-systemd-boot"
    fi

    einfo "systemd-boot installed"
}
