#!/usr/bin/env bash
# tui/filesystem_select.sh — Filesystem selection: ext4 / btrfs / XFS + LUKS
source "${LIB_DIR}/protection.sh"

screen_filesystem_select() {
    # In manual mode, auto-detect filesystem from existing partition
    if [[ "${PARTITION_SCHEME:-}" == "manual" && -n "${ROOT_PARTITION:-}" ]]; then
        local detected_fs
        detected_fs=$(blkid -o value -s TYPE "${ROOT_PARTITION}" 2>/dev/null) || true
        if [[ -n "${detected_fs}" && "${detected_fs}" =~ ^(ext4|btrfs|xfs)$ ]]; then
            FILESYSTEM="${detected_fs}"
            export FILESYSTEM
            einfo "Auto-detected filesystem: ${FILESYSTEM} on ${ROOT_PARTITION}"

            # The partition is the user's: ask before creating anything on it
            if [[ "${FILESYSTEM}" == "btrfs" ]]; then
                BTRFS_SUBVOLUMES=""
                local create=0
                dialog_yesno "Btrfs Subvolumes" \
                    "Detected btrfs on ${ROOT_PARTITION}.\n\n\
Create default subvolumes?\n\n\
  @           -> /\n\
  @home       -> /home\n\
  @var-log    -> /var/log\n\
  @snapshots  -> /.snapshots\n\n\
Select No to skip subvolume creation. An existing @ is still used." || create=$?
                if [[ ${create} -gt 1 ]]; then return "${TUI_BACK}"; fi
                if [[ ${create} -eq 0 ]]; then BTRFS_SUBVOLUMES="${BTRFS_DEFAULT_SUBVOLUMES}"; fi
                export BTRFS_SUBVOLUMES
            fi

            # Skip LUKS for manual (already set up or not)
            LUKS_ENABLED="${LUKS_ENABLED:-no}"
            export LUKS_ENABLED
            return "${TUI_NEXT}"
        fi
    fi

    local current="${FILESYSTEM:-ext4}"
    local on_ext4="off" on_btrfs="off" on_xfs="off"
    case "${current}" in
        ext4)  on_ext4="on" ;;
        btrfs) on_btrfs="on" ;;
        xfs)   on_xfs="on" ;;
    esac

    local choice
    choice=$(dialog_radiolist "Root Filesystem" \
        "ext4"  "ext4 — stable, proven, recommended for beginners" "${on_ext4}" \
        "btrfs" "btrfs — snapshots, subvolumes, compression" "${on_btrfs}" \
        "xfs"   "XFS — high performance, good for large files" "${on_xfs}") \
        || return "${TUI_BACK}"

    if [[ -z "${choice}" ]]; then
        return "${TUI_BACK}"
    fi

    FILESYSTEM="${choice}"
    export FILESYSTEM

    # Btrfs subvolumes configuration
    if [[ "${FILESYSTEM}" == "btrfs" ]]; then
        BTRFS_SUBVOLUMES="${BTRFS_DEFAULT_SUBVOLUMES}"

        dialog_yesno "Btrfs Subvolumes" \
            "The following btrfs subvolumes will be created:\n\n\
  @           -> /\n\
  @home       -> /home\n\
  @var-log    -> /var/log\n\
  @snapshots  -> /.snapshots\n\n\
Use these defaults?" || {
            local custom
            custom=$(dialog_inputbox "Custom Subvolumes" \
                "Enter subvolumes (format: name:mountpoint pairs, colon-separated):\n\
Example: @:/:@home:/home:@var-log:/var/log" \
                "${BTRFS_SUBVOLUMES}") || return "${TUI_BACK}"
            BTRFS_SUBVOLUMES="${custom}"
        }

        export BTRFS_SUBVOLUMES
    else
        BTRFS_SUBVOLUMES=""
        export BTRFS_SUBVOLUMES
    fi

    # LUKS encryption option
    LUKS_ENABLED="${LUKS_ENABLED:-no}"
    local answer=0
    dialog_yesno "LUKS Encryption" \
        "Would you like to encrypt the root partition with LUKS?\n\n\
This adds full disk encryption for security.\n\
You will be asked for a passphrase during boot." || answer=$?
    # Esc goes back. It used to mean "do not encrypt".
    if [[ ${answer} -gt 1 ]]; then return "${TUI_BACK}"; fi
    if [[ ${answer} -eq 0 ]]; then LUKS_ENABLED="yes"; else LUKS_ENABLED="no"; fi
    export LUKS_ENABLED

    einfo "Filesystem: ${FILESYSTEM}, LUKS: ${LUKS_ENABLED}"
    return "${TUI_NEXT}"
}
