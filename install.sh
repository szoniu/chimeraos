#!/usr/bin/env bash
# install.sh — Main entry point for the Chimera Linux TUI Installer
#
# Usage:
#   ./install.sh              — Run full installation (TUI wizard + install)
#   ./install.sh --configure  — Run only the TUI wizard (generate config)
#   ./install.sh --install    — Run only the installation (using existing config)
#   ./install.sh --resume     — Resume interrupted installation (scan disks)
#   ./install.sh --dry-run    — Run wizard + simulate installation
#
set -euo pipefail
shopt -s inherit_errexit

# Mark as the Chimera installer (used by protection.sh)
export _CHIMERA_INSTALLER=1

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"

# --- Source library modules ---
source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/hardware.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/bootstrap.sh"
source "${LIB_DIR}/chroot.sh"
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/bootloader.sh"
source "${LIB_DIR}/desktop.sh"
source "${LIB_DIR}/swap.sh"
source "${LIB_DIR}/umpc.sh"
source "${LIB_DIR}/hooks.sh"
source "${LIB_DIR}/preset.sh"

# --- Source TUI screens ---
source "${TUI_DIR}/welcome.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/hw_detect.sh"
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/filesystem_select.sh"
source "${TUI_DIR}/swap_config.sh"
source "${TUI_DIR}/network_config.sh"
source "${TUI_DIR}/locale_config.sh"
source "${TUI_DIR}/bootloader_select.sh"
source "${TUI_DIR}/kernel_select.sh"
source "${TUI_DIR}/gpu_config.sh"
source "${TUI_DIR}/desktop_config.sh"
source "${TUI_DIR}/user_config.sh"
source "${TUI_DIR}/extra_packages.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/summary.sh"
source "${TUI_DIR}/progress.sh"

# --- Source data files ---
source "${DATA_DIR}/gpu_database.sh"

# --- One instance at a time ---
# Two installers share the log, the config, the checkpoints and the mount point (gentoo#28)
_LOCK_HELD=0
if [[ ${EUID} -eq 0 ]]; then
    : "${LOCK_FILE:=/run/chimera-installer.pid}"
else
    : "${LOCK_FILE:=${TMPDIR:-/tmp}/chimera-installer-${UID}.pid}"
fi
# Until main knows that there is no other one, the log may be that of the other one
_LOG_FILE="${LOG_FILE}"
LOG_FILE=/dev/null

# take_lock — Stop here when another installer is at work
take_lock() {
    local other="" fd=""
    local -a words=()
    if { : >> "${LOCK_FILE}"; } 2>/dev/null; then
        # Of two started in the same moment, the second has to read the number of the first
        exec {fd}>>"${LOCK_FILE}"
        flock "${fd}" 2>/dev/null || true
        read -r other < "${LOCK_FILE}" || true
    else
        echo "Cannot write ${LOCK_FILE}: a second installer would not be noticed." >&2
    fi
    # A number left by one that was killed stops nobody
    if [[ "${other}" =~ ^[0-9]+$ && "${other}" != "$$" ]]; then
        mapfile -d '' -t words 2>/dev/null < "/proc/${other}/cmdline" || true
    fi
    if [[ "${words[*]}" == *install.sh* ]]; then
        echo "The installer is already running (process ${other}). Nothing was changed. Go back to its window, or end it there with Ctrl-C." >&2
        exit 1
    fi
    if [[ -n "${fd}" ]]; then
        echo "$$" > "${LOCK_FILE}"
        _LOCK_HELD=1
        exec {fd}>&-
    fi
}

release_lock() {
    # Emptied, not removed: somebody may be waiting for this very file
    if [[ ${_LOCK_HELD} -eq 1 ]]; then : > "${LOCK_FILE}" || true; _LOCK_HELD=0; fi
}

# --- Cleanup trap ---
cleanup() {
    local rc=$?

    restore_terminal
    remove_bundled_gum || true

    # Restore stderr if it was redirected to log file (fd 4 saved by screen_progress)
    if { true >&4; } 2>/dev/null; then
        exec 2>&4
        exec 4>&-
    fi

    # Only mounts this process has made. Looking at the mount point alone, a second
    # `./install.sh --help` took /proc and /dev away from a running installation.
    if [[ "${_CHROOT_MOUNTED:-0}" == "1" ]]; then
        ewarn "Cleaning up chroot mount points..."
        chroot_teardown || true
    fi

    release_all_untouched || true
    if [[ -n "${_DRY_DIR:-}" ]]; then rm -rf "${_DRY_DIR}"; fi
    if [[ -n "${_RESUME_DIR:-}" ]]; then rm -rf "${_RESUME_DIR}"; fi

    # Unmount filesystems and close LUKS on failure
    if [[ ${rc} -ne 0 ]]; then
        # Only what this process has mounted or opened: a second run that ends with
        # an error must not take the target away from the first one.
        if [[ -n "${_BOOTSTRAP_STASH:-}" ]]; then _bootstrap_unstash || true; fi
        if [[ "${_TARGET_MOUNTED:-0}" == "1" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
            ewarn "Cleaning up filesystems..."
            unmount_filesystems || true
        elif [[ "${_LUKS_OPENED:-0}" == "1" ]]; then
            luks_close    # opened, but never mounted
        fi
        eerror "Installer exited with code ${rc}"
        if [[ "${LOG_FILE}" != /dev/null ]]; then eerror "Log file: ${LOG_FILE}"; fi
    fi
    release_lock
    return ${rc}
}
trap cleanup EXIT
trap 'trap - EXIT; cleanup; exit 130' INT
trap 'trap - EXIT; cleanup; exit 143' TERM

# A dry run keeps everything it would write here
_DRY_DIR=""
# …and --resume what it has copied off the disk. Under the usual names in /tmp such
# a copy outlived a refused resume, and the next run took it for its own progress.
_RESUME_DIR=""
# Partitions that are read-only while they are looked at: cleanup gives them back
UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/chimera-untouched.XXXXXX") || UNTOUCHED_LIST=""

# --- Parse arguments ---
MODE="full"
CONFIG_GIVEN=0
DRY_RUN=0
FORCE=0
NON_INTERACTIVE=0
export DRY_RUN FORCE NON_INTERACTIVE

usage() {
    cat <<'EOF'
Chimera Linux TUI Installer

Usage:
  install.sh [OPTIONS] [COMMAND]

Commands:
  (default)       Run full installation (wizard + install)
  --configure     Run only the TUI configuration wizard
  --install       Run only the installation phase (requires config)
  --resume        Resume interrupted installation (scan disks for checkpoints)

Options:
  --config FILE   Use specified config file
  --dry-run       Simulate installation without destructive operations
  --force         Continue past failed prerequisite checks
  --non-interactive  Abort on any error (no recovery menu)
  --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --configure)
            MODE="configure"
            shift
            ;;
        --install)
            MODE="install"
            shift
            ;;
        --resume)
            MODE="resume"
            shift
            ;;
        --config)
            CONFIG_FILE="$2"
            CONFIG_GIVEN=1
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            eerror "Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
done

if [[ "${MODE}" == "resume" && ${CONFIG_GIVEN} -eq 1 ]]; then
    # It would overwrite that file with the config it finds on the disk
    die "--resume reads the configuration from the disk; it cannot be combined with --config"
fi

# --- Main functions ---

run_configuration_wizard() {
    init_dialog
    if [[ "${MODE}" == "resume" ]]; then resume_remember; fi

    register_wizard_screens \
        screen_welcome \
        screen_preset_load \
        screen_hw_detect \
        screen_disk_select \
        screen_filesystem_select \
        screen_swap_config \
        screen_network_config \
        screen_locale_config \
        screen_bootloader_select \
        screen_kernel_select \
        screen_gpu_config \
        screen_desktop_config \
        screen_user_config \
        screen_extra_packages \
        screen_preset_save \
        screen_summary

    run_wizard

    # --resume may have opened this wizard to fill in what it could not read. It
    # goes on with the installation it found only when that partition was kept;
    # any other choice is a new installation.
    if [[ "${MODE}" == "resume" ]] && ! resuming_in_wizard; then
        resume_abandon
    fi

    config_save "${CONFIG_FILE}"
    einfo "Configuration complete. Saved to ${CONFIG_FILE}"
}

run_post_install() {
    einfo "=== Post-installation ==="

    # Both before unmounting: the list lies on the disk of the new system
    local left_out
    left_out=$(left_out_note)
    skipped_steps_report || true

    chroot_teardown
    unmount_filesystems

    dialog_msgbox "Installation Complete" \
        "Chimera Linux has been successfully installed!${left_out}\n\n\
You can now reboot into your new system.\n\n\
Remember to remove the installation media.\n\n\
Log file saved to: ${LOG_FILE}"

    if dialog_yesno "Reboot" "Would you like to reboot now?"; then
        einfo "Rebooting..."
        if [[ "${DRY_RUN}" != "1" ]]; then
            reboot
        else
            einfo "[DRY-RUN] Would reboot now"
        fi
    else
        einfo "You can reboot manually when ready."
        einfo "Log file: ${LOG_FILE}"
    fi
}

preflight_checks() {
    einfo "Running preflight checks..."

    if [[ "${DRY_RUN}" != "1" ]]; then
        is_root || die "Must run as root"
        is_efi || die "UEFI boot mode required"
        ensure_dns
        has_network || die "Network connectivity required"
    fi

    ensure_dependencies

    # Sync clock if possible
    if command -v chronyd &>/dev/null && [[ "${DRY_RUN}" != "1" ]]; then
        try "Syncing system clock" chronyd -q || true
    elif command -v ntpd &>/dev/null && [[ "${DRY_RUN}" != "1" ]]; then
        try "Syncing system clock" ntpd -q -g || true
    fi

    einfo "Preflight checks passed"
}

# _adopt_found_installation — Tie the recovered config to what was found, or stop
_adopt_found_installation() {
    if ! rebase_on_found_partition; then
        die "The recovered configuration does not match the disks, so it is not safe to continue. Nothing was changed. Connect the disks the installation was started with and run --resume again, or run ./install.sh to install from scratch."
    fi
    refresh_detected_oses || ewarn "Could not look for other operating systems again"
    config_save "${CONFIG_FILE}"
}

# require_account <what has none> — --install and --resume go past the screen that asks for it
#
# A preset has no passwords unless they were asked for, and one written by hand has none as a
# rule. The disk would be erased, and then nobody could log in. What is answered here stays
# in memory and in the copy on the new system: the file is somebody's preset.
require_account() {
    if [[ "${DRY_RUN}" == "1" ]] || ! _account_vars_missing; then return 0; fi
    # Without a terminal every question would answer itself
    if [[ "${NON_INTERACTIVE:-0}" == "1" ]] || ! has_terminal; then
        die "$1 has no account in it (${ACCOUNT_VARS[*]}), so nobody could log in to the new system. Nothing was changed. On a terminal, without --non-interactive, the installer asks for it."
    fi
    dialog_msgbox "No Account in This File" \
        "$1\nhas no passwords, or no user. Presets are saved without passwords.\n\nThe next questions are about that. Nothing is changed on the disk before they are answered." || true
    local tries
    for tries in 1 2 3; do
        screen_user_config || die "Without an account nobody could log in. Nothing was changed."
        # Enter in an empty field leaves it empty
        if ! _account_vars_missing; then return 0; fi
    done
    die "There is still no password for root or the user. The reason may be in ${LOG_FILE}. Nothing was changed."
}

# --- Entry point ---
main() {
    # A dry run may go on next to a real installation: it has files of its own. Only
    # --configure writes the usual config in either case.
    if [[ "${DRY_RUN}" != "1" || "${MODE}" == "configure" ]]; then take_lock; fi
    LOG_FILE="${_LOG_FILE}"

    # A dry run must not touch the checkpoints, the config, the log or the mount point
    # of a real installation, not even of one that was interrupted.
    if [[ "${DRY_RUN}" == "1" ]]; then
        _DRY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/chimera-dry-run.XXXXXX")
        MOUNTPOINT="${_DRY_DIR}/target"
        CHECKPOINT_DIR="${_DRY_DIR}/checkpoints"
        SKIPPED_LOG="${_DRY_DIR}/skipped.log"
        # Stays, there may be something to read in it
        if [[ "${LOG_FILE}" != /dev/null ]]; then LOG_FILE="${LOG_FILE%.log}-dry-run.log"; fi
        # --install reads its config, --configure is run to get one
        if [[ "${MODE}" == "full" || "${MODE}" == "resume" ]]; then CONFIG_FILE="${_DRY_DIR}/config"; fi
    elif [[ "${MODE}" == "resume" ]]; then
        _RESUME_DIR=$(mktemp -d "${TMPDIR:-/tmp}/chimera-resume-data.XXXXXX")
        _PLAIN_CHECKPOINT_DIR="${CHECKPOINT_DIR}" _PLAIN_CONFIG_FILE="${CONFIG_FILE}"
        CHECKPOINT_DIR="${_RESUME_DIR}/checkpoints"
        CONFIG_FILE="${_RESUME_DIR}/chimera-installer.conf"
        export CHECKPOINT_DIR
    fi

    init_logging

    einfo "========================================="
    einfo "${INSTALLER_NAME} v${INSTALLER_VERSION}"
    einfo "========================================="
    einfo "Mode: ${MODE}"
    [[ "${DRY_RUN}" == "1" ]] && ewarn "DRY-RUN mode enabled"

    case "${MODE}" in
        full)
            run_configuration_wizard
            screen_progress
            run_post_install
            ;;
        configure)
            run_configuration_wizard
            ;;
        install)
            if [[ ${CONFIG_GIVEN} -eq 0 ]]; then require_own_config; fi
            config_load "${CONFIG_FILE}"
            init_dialog
            require_account "${CONFIG_FILE}"
            screen_progress
            run_post_install
            ;;
        resume)
            # As a user every mount fails, and the answer would be "nothing found"
            if [[ "${DRY_RUN}" != "1" ]]; then is_root || die "Must run as root"; fi
            local resume_rc=0
            # First, because an encrypted disk needs its passphrase
            init_dialog
            # The scan needs tools the live system may lack; preflight comes too late
            if [[ "${DRY_RUN}" != "1" ]]; then ensure_dependencies || ewarn "Some tools are missing"; fi
            try_resume_from_disk || resume_rc=$?
            local not_looked_into=""
            if [[ -n "${RESUME_UNREADABLE}" ]]; then not_looked_into="\n\nNot looked into, cannot be mounted: ${RESUME_UNREADABLE}"; fi

            case ${resume_rc} in
                0)
                    # Config + checkpoints recovered
                    config_load "${CONFIG_FILE}"
                    _adopt_found_installation
                    # Of the disk, not of /tmp: these checkpoints were copied off it
                    if ! checkpoint_reached "users"; then require_account "The interrupted installation"; fi

                    local completed_list=""
                    local cp_name
                    for cp_name in "${CHECKPOINTS[@]}"; do
                        if checkpoint_reached "${cp_name}"; then
                            completed_list+="  - ${cp_name}\n"
                        fi
                    done
                    dialog_msgbox "Resume: Data Recovered" \
                        "Found previous installation on ${RESUME_FOUND_PARTITION}.\n\nDisk: ${TARGET_DISK}\nEFI:  ${ESP_PARTITION:-?}\nHost: ${HOSTNAME:-?}${not_looked_into}\n\nRecovered config and checkpoints:\n\n${completed_list}\nResuming installation..." || true

                    screen_progress
                    run_post_install
                    ;;
                1)
                    # Only checkpoints, no config — try inference

                    local infer_rc=0
                    infer_config_from_partition "${RESUME_FOUND_PARTITION}" "${RESUME_FOUND_FSTYPE}" || infer_rc=$?
                    if [[ -n "${SUBVOLUMES_LEFT_ALONE:-}" ]]; then
                        not_looked_into+="\n\nThe name or the place of a subvolume cannot be written down. Nothing happens to it,\nbut it will not be mounted:${SUBVOLUMES_LEFT_ALONE}"
                    fi

                    if [[ ${infer_rc} -eq 0 ]]; then
                        _adopt_found_installation
                        resume_adopt_swap
                        SWAP_TYPE="${SWAP_TYPE:-zram}"   # not known: what the wizard offers first
                        export SWAP_TYPE
                        config_save "${CONFIG_FILE}"
                        if ! checkpoint_reached "users"; then require_account "The interrupted installation"; fi

                        local inferred_summary=""
                        inferred_summary+="Partition: ${ROOT_PARTITION:-?}\n"
                        inferred_summary+="Disk: ${TARGET_DISK:-?}\n"
                        inferred_summary+="Filesystem: ${FILESYSTEM:-?}\n"
                        inferred_summary+="ESP: ${ESP_PARTITION:-?}\n"
                        inferred_summary+="Swap: ${SWAP_TYPE}\n"
                        [[ -n "${HOSTNAME:-}" ]] && inferred_summary+="Hostname: ${HOSTNAME}\n"
                        [[ -n "${TIMEZONE:-}" ]] && inferred_summary+="Timezone: ${TIMEZONE}\n"
                        [[ -n "${BOOTLOADER_TYPE:-}" ]] && inferred_summary+="Bootloader: ${BOOTLOADER_TYPE}\n"

                        local completed_list=""
                        local cp_name
                        for cp_name in "${CHECKPOINTS[@]}"; do
                            if checkpoint_reached "${cp_name}"; then
                                completed_list+="  - ${cp_name}\n"
                            fi
                        done

                        dialog_msgbox "Resume: Config Inferred" \
                            "Found checkpoints on ${RESUME_FOUND_PARTITION} (no config file).${not_looked_into}\n\nInferred configuration:\n${inferred_summary}\nCompleted phases:\n${completed_list}\nResuming installation..." || true

                        screen_progress
                        run_post_install
                    else
                        # Nobody is there to fill in the wizard
                        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
                            die "Found an interrupted installation on ${RESUME_FOUND_PARTITION}, but not all of its settings, and --non-interactive leaves nobody to ask. ${RESUME_CHANGED:-Nothing was changed.} Run ./install.sh --resume without it."
                        fi
                        dialog_msgbox "Resume: Partial Recovery" \
                            "Found checkpoints on ${RESUME_FOUND_PARTITION} but could not fully infer configuration.\n\nSome fields have been pre-filled from the installed system.\nPlease complete the wizard. Completed phases will be skipped automatically.${not_looked_into}" || true

                        run_configuration_wizard
                        screen_progress
                        run_post_install
                    fi
                    ;;
                2)
                    # Not a reason to offer a new installation: --resume never gets
                    # to partitioning, whatever it finds
                    die "No interrupted installation was found on any connected disk. ${RESUME_CHANGED:-Nothing was changed.} To install, run ./install.sh"
                    ;;
                3)
                    die "${RESUME_PROBLEM} ${RESUME_CHANGED:-Nothing was changed.} To install from scratch, run ./install.sh"
                    ;;
            esac
            ;;
        *)
            die "Unknown mode: ${MODE}"
            ;;
    esac

    einfo "Done."
}

main "$@"
