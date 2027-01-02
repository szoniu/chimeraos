#!/usr/bin/env bash
# utils.sh — Utility functions: try (interactive recovery), countdown, dependency checks
source "${LIB_DIR}/protection.sh"

# btrfs_root_on_subvolume — is the root filesystem the @ subvolume?
#
# Only an explicitly empty layout means "no subvolumes"; an unset one was never
# chosen and gets the default (config_load), which has @.
btrfs_root_on_subvolume() {
    [[ "${FILESYSTEM:-}" == "btrfs" && -n "${BTRFS_SUBVOLUMES-@}" ]]
}

# try — Execute a command with interactive recovery on failure
# Usage: try "description" command [args...]
# LIVE_OUTPUT=1 → show output on terminal via tee (for long-running phases)
try() {
    local desc="$1"
    shift

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would execute: $*"
        return 0
    fi

    while true; do
        einfo "Running: ${desc}"
        elog "Command: $*"

        local exit_code=0
        if [[ "${LIVE_OUTPUT:-0}" == "1" ]]; then
            # Show output on terminal AND log to file (pipeline, not process substitution)
            "$@" 2>&1 | tee -a "${LOG_FILE}" || exit_code=$?
        else
            "$@" >> "${LOG_FILE}" 2>&1 || exit_code=$?
        fi

        if [[ ${exit_code} -eq 0 ]]; then
            einfo "Success: ${desc}"
            return 0
        fi
        eerror "Failed (exit ${exit_code}): ${desc}"
        eerror "Command: $*"

        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            die "Non-interactive mode — aborting on failure: ${desc}"
        fi

        # Restore stderr for dialog UI if it was redirected (fd 4 saved by screen_progress)
        local _stderr_redirected=0
        if { true >&4; } 2>/dev/null; then
            exec 2>&4
            _stderr_redirected=1
        fi

        local choice

        # TRY_NO_CONTINUE=1: what comes next would do harm without this step, so it cannot be
        # skipped. After a filesystem that did not shrink its entry in the table would be cut.
        local -a skip=("continue" "Skip this step and continue")
        local hint="  | (c)ontinue" letters="r/s/c/a"
        if [[ "${TRY_NO_CONTINUE:-0}" == "1" ]]; then skip=() hint="" letters="r/s/a"; fi

        if command -v "${DIALOG_CMD:-dialog}" &>/dev/null; then
            # Full dialog UI available
            choice=$(dialog_menu "Command Failed: ${desc}" \
                "retry"    "Retry the command" \
                "shell"    "Drop to a shell (type 'exit' to return)" \
                ${skip[@]+"${skip[@]}"} \
                "log"      "View last 50 lines of log" \
                "abort"    "Abort installation") || choice="abort"
        else
            # No dialog (e.g. inside chroot) — simple text menu
            echo "" >&2
            echo "=== FAILED: ${desc} ===" >&2
            echo "  (r)etry  | (s)hell${hint}  | (a)bort" >&2
            local _reply=""
            read -r -p "Choice [${letters}]: " _reply < /dev/tty || _reply="a"
            case "${_reply}" in
                r*) choice="retry" ;;
                s*) choice="shell" ;;
                c*) choice="continue" ;;
                *)  choice="abort" ;;
            esac
        fi

        case "${choice}" in
            retry)
                ewarn "Retrying: ${desc}"
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            shell)
                ewarn "Dropping to shell. Type 'exit' to return to installer."
                PS1="(chimera-installer rescue) \w \$ " bash --norc --noprofile || true
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            continue)
                if [[ "${TRY_NO_CONTINUE:-0}" == "1" ]]; then
                    ewarn "This step cannot be skipped: ${desc}"
                    [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                    continue
                fi
                ewarn "Skipping: ${desc} (user chose to continue)"
                # Rejestr, żeby pominięcie nie zniknęło razem z logiem.
                # Faza i tak ustawi checkpoint, więc bez tego niekompletna
                # instalacja wygląda na kompletną.
                skipped_step_record "${desc}"
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                return 0
                ;;
            log)
                local _tmplog
                _tmplog=$(mktemp) && tail -50 "${LOG_FILE}" > "${_tmplog}" 2>/dev/null
                dialog_textbox "Log (last 50 lines)" "${_tmplog}" || true
                rm -f "${_tmplog}" 2>/dev/null
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            abort)
                die "Aborted by user after failure: ${desc}"
                ;;
        esac
    done
}

# countdown — Display a countdown timer
# Usage: countdown <seconds> <message>
countdown() {
    local seconds="${1:-${COUNTDOWN_DEFAULT}}"
    local msg="${2:-Continuing in}"

    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi

    local i
    for ((i = seconds; i > 0; i--)); do
        printf "\r%s %d seconds... " "${msg}" "${i}" >&2
        sleep 1
    done
    printf "\r%s\n" "$(printf '%-60s' '')" >&2
}

# Tool-to-package mapping for apk
_tool_to_pkg() {
    case "$1" in
        mkfs.ext4|resize2fs) echo "e2fsprogs" ;;
        ntfsresize) echo "ntfs-3g" ;;
        mkfs.vfat)  echo "dosfstools" ;;
        mkfs.btrfs) echo "btrfs-progs" ;;
        mkfs.xfs)   echo "xfsprogs" ;;
        sfdisk)     echo "sfdisk" ;;
        partprobe)  echo "parted" ;;
        blkid)      echo "util-linux" ;;
        lsblk)      echo "util-linux" ;;
        dialog)     echo "dialog" ;;
        chimera-bootstrap) echo "chimera-install-scripts" ;;
        *)          echo "$1" ;;
    esac
}

# shrink_tool <filesystem> — The program that makes such a filesystem smaller
shrink_tool() {
    case "$1" in
        ntfs)  echo ntfsresize ;;
        ext4)  echo resize2fs ;;
        btrfs) echo mkfs.btrfs ;;   # comes with btrfs(8)
    esac
}

# get_shrink_tool <filesystem> — Is that program here? If not, install it; 1 when that fails.
# The live medium has no ntfsresize, and Windows is what usually is to be shrunk. Tried once for
# every filesystem (_NO_SHRINK_TOOL): a Windows has several NTFS partitions.
_NO_SHRINK_TOOL=""
get_shrink_tool() {
    local tool package
    tool=$(shrink_tool "$1")
    if command -v "${tool}" &>/dev/null; then return 0; fi
    if [[ "${DRY_RUN:-0}" == "1" || " ${_NO_SHRINK_TOOL} " == *" $1 "* ]]; then return 1; fi
    package=$(_tool_to_pkg "${tool}")
    dialog_infobox "Shrink a Partition" "Installing ${package}, which the live medium does not have..." || true
    apk add --no-interactive "${package}" < /dev/null >> "${LOG_FILE}" 2>&1 || true
    if command -v "${tool}" &>/dev/null; then return 0; fi
    _NO_SHRINK_TOOL+=" $1"
    return 1
}

# ensure_dependencies — Install missing tools automatically via apk
ensure_dependencies() {
    local -a required_tools=(
        mkfs.ext4
        mkfs.vfat
        sfdisk
        partprobe
        blkid
        lsblk
        bc
    )

    # Missing, it would be missed only after the disk has been erased
    case "${FILESYSTEM:-}" in btrfs|xfs) required_tools+=("mkfs.${FILESYSTEM}") ;; esac
    # --resume does not know the filesystem yet, and needs btrfs(8) to mount subvolumes
    if [[ "${MODE:-}" == "resume" && -z "${FILESYSTEM:-}" ]]; then required_tools+=("mkfs.btrfs"); fi

    # dialog or whiptail (need at least one)
    local has_dialog=0
    command -v dialog &>/dev/null && has_dialog=1
    command -v whiptail &>/dev/null && has_dialog=1
    command -v gum &>/dev/null && has_dialog=1

    # A file that says what to shrink; the wizard gets the program by itself (get_shrink_tool)
    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        local shrink_with
        shrink_with=$(shrink_tool "${SHRINK_PARTITION_FSTYPE:-}")
        if [[ -n "${shrink_with}" ]]; then required_tools+=("${shrink_with}"); fi
    fi

    local -a missing_tools=()
    local -a missing_pkgs=()
    local dep pkg

    for dep in "${required_tools[@]}"; do
        if ! command -v "${dep}" &>/dev/null; then
            missing_tools+=("${dep}")
            pkg=$(_tool_to_pkg "${dep}")
            # Avoid duplicate packages
            local already=0
            local p
            for p in "${missing_pkgs[@]+"${missing_pkgs[@]}"}"; do
                [[ "${p}" == "${pkg}" ]] && already=1
            done
            [[ ${already} -eq 0 ]] && missing_pkgs+=("${pkg}")
        fi
    done

    if [[ ${has_dialog} -eq 0 ]]; then
        missing_tools+=("dialog")
        missing_pkgs+=("dialog")
    fi

    if ! command -v chimera-bootstrap &>/dev/null; then
        missing_tools+=("chimera-bootstrap")
        missing_pkgs+=("chimera-install-scripts")
    fi

    # Before the first question about a passphrase, and before the disk is partitioned
    if ! command -v cryptsetup &>/dev/null && \
       { [[ "${LUKS_ENABLED:-no}" == "yes" ]] || [[ "${MODE:-}" == "resume" && -n "$(_closed_luks_partitions)" ]]; }; then
        missing_tools+=("cryptsetup")
        missing_pkgs+=("cryptsetup")
    fi

    if [[ ${#missing_pkgs[@]} -eq 0 ]]; then
        einfo "All dependencies satisfied"
        return 0
    fi

    einfo "Installing missing dependencies: ${missing_pkgs[*]}"
    if [[ "${DRY_RUN}" != "1" ]]; then
        # Chimera's apk asks before it installs, whenever it has a terminal
        apk add --no-interactive "${missing_pkgs[@]}" || {
            eerror "Failed to install: ${missing_pkgs[*]}"
            eerror "Missing tools: ${missing_tools[*]}"
            return 1
        }
    else
        einfo "[DRY-RUN] Would run: apk add ${missing_pkgs[*]}"
    fi

    einfo "Dependencies installed successfully"
    return 0
}

# is_efi — Check if booted in EFI mode
is_efi() {
    [[ -d /sys/firmware/efi ]]
}

# is_root — Check if running as root
is_root() {
    [[ "$(id -u)" -eq 0 ]]
}

# is_supported_arch — This installer is hardwired for x86_64. chimera-bootstrap,
# the apk packages, grub-x86_64-efi target and bundled x86_64 gum binary are all
# x86_64-only. On any other arch (e.g. aarch64 — Microsoft Surface Laptop 7 /
# Snapdragon X, ARM laptops/SBCs) it would bootstrap an x86_64 system, WIPE THE
# DISK, then die on the first chroot exec. Refuse before anything destructive.
# NOT bypassable: an x86_64 install cannot succeed on a non-x86_64 CPU.
is_supported_arch() {
    case "$(uname -m 2>/dev/null)" in
        x86_64|amd64) return 0 ;;
        *) return 1 ;;
    esac
}

# ensure_dns — Add fallback nameserver if DNS resolution fails
ensure_dns() {
    if ! ping -c 1 -W 3 chimera-linux.org &>/dev/null && ! ping -c 1 -W 3 google.com &>/dev/null; then
        if ping -c 1 -W 3 8.8.8.8 &>/dev/null; then
            ewarn "DNS resolution failed, adding fallback nameserver 8.8.8.8"
            if ! grep -q '8.8.8.8' /etc/resolv.conf 2>/dev/null; then
                echo "nameserver 8.8.8.8" >> /etc/resolv.conf
            fi
        fi
    fi
}

# has_terminal — Is there anybody to ask? The terminal and not stdin: the dialogs read from it
has_terminal() { { : < /dev/tty; } 2>/dev/null; }

# has_network — Check basic network connectivity
#
# Ping is dropped in many networks. So port 443 of the server the installation needs: without
# curl, which a live medium may not have, and without TLS, which fails when the clock is wrong.
# The clock is set after this.
has_network() {
    ping -c 1 -W 3 chimera-linux.org &>/dev/null && return 0
    ping -c 1 -W 3 google.com &>/dev/null && return 0
    timeout 8 bash -c 'exec 3<>/dev/tcp/repo.chimera-linux.org/443' &>/dev/null && return 0
    # Through a proxy only what downloads gets out, and that has settings of its own for it
    repository_answers
}

# repository_answers — The repository itself, not a page to log in to the network
#
# With certificates, so only once the clock is set. The Base ISO has no curl and no wget.
repository_answers() {
    fetch -q -T 10 -o /dev/null https://repo.chimera-linux.org/ &>/dev/null
}

# mount_untouched <partition> <fstype> <dir> [option] — Look at a filesystem of
# somebody else without writing to it (void#56). The option is a subvolume, as in
# "subvol=@". Always followed by release_untouched <dir>.
#
# "ro" alone does write: after an unclean shutdown ext4, xfs, f2fs and btrfs replay their
# journal first, read-only mount or not. Under a system that is only hibernated that
# destroys the filesystem. ext4 also finishes deleting files that were still open, with
# "noload" as well, and notes errors it meets while reading; only a device that is
# read-only itself keeps it from doing so. So the device stays read-only until the
# filesystem is unmounted.
#
# Without a filesystem type the journal is not skipped, see journal_is_empty.
#
# What is seen can be older than what the journal knows. Never take "nothing there" for
# an answer that allows formatting.
mount_untouched() {
    local opts="ro" rc=0 was
    # In use: whoever mounted it has replayed the journal, and their writes must not fail
    if _device_in_use "$1"; then
        mount -o "ro${4:+,$4}" "$1" "$3" 2>/dev/null || return
        return 0
    fi
    case "$2" in
        ext3|ext4) opts+=",noload" ;;
        xfs|f2fs)  opts+=",norecovery" ;;
        btrfs)     opts+=",rescue=nologreplay" ;;
    esac
    was=$(blockdev --getro "$1" 2>/dev/null) || was=""
    case "${was}" in
        0) # Noted first, so that cleanup can give it back after Ctrl+C. In a file,
           # because many looks are taken in a subshell.
           if [[ -z "${UNTOUCHED_LIST:-}" ]]; then UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/chimera-untouched.XXXXXX") || return 1; fi
           echo "$1 $3" >> "${UNTOUCHED_LIST}" || return 1
           blockdev --setro "$1" 2>/dev/null || rc=1 ;;
        1) ;;
        *) return 1 ;;    # no way to protect it
    esac
    if [[ ${rc} -eq 0 ]]; then
        mount -o "${opts}${4:+,$4}" "$1" "$3" 2>/dev/null || rc=$?
        # Before Linux 5.9 it was called so
        if [[ ${rc} -ne 0 && "$2" == "btrfs" ]]; then rc=0; mount -o "ro,nologreplay${4:+,$4}" "$1" "$3" 2>/dev/null || rc=$?; fi
    fi
    if [[ ${rc} -ne 0 ]]; then _unlock_untouched "$3"; fi
    return "${rc}"
}

# journal_is_empty <partition> <fstype> <dir> — Is what one sees without the journal all
# there is? Nothing may be mounted from it. Fails also when that cannot be told.
#
# The kernel refuses to mount a read-only device with something in the journal, so the
# mount is the answer. Not for btrfs: it can have a second disk, which is not locked, and
# the log would be replayed through that one. There the superblock says it: log_root, 8
# bytes at 96, is 0 without a log.
#
# Nor for f2fs: with something to recover it is mounted read-only all the same, and only
# the log of the kernel says "skipping recovery" (6.12). So nobody can tell.
journal_is_empty() {
    if [[ "$2" == "f2fs" ]]; then return 1; fi
    if [[ "$2" == "btrfs" ]]; then
        [[ "$(od -An -tu8 -j $(( 65536 + 96 )) -N 8 "$1" 2>/dev/null | tr -d ' ')" == "0" ]]
        return
    fi
    mount_untouched "$1" "" "$3" || return 1
    # Still open from the look before, it was not asked anything
    release_untouched "$3"
}

# fstype_on <partition> [what it is said to be] — The filesystem it has now
# blkid of busybox knows no options and prints a whole line: that is no answer.
fstype_on() {
    local real
    real=$(blkid -p -s TYPE -o value "$1" 2>/dev/null) || real=""
    if [[ "${real}" =~ ^[A-Za-z0-9_]+$ ]]; then echo "${real}"; else echo "${2:-}"; fi
}

# journal_knows_more <partition> <fstype> — Can there be files a look without the journal
# does not show? Then "nothing is there" is not true yet.
journal_knows_more() {
    local dir rc=0
    # Whoever has mounted it has replayed the journal
    if _device_in_use "$1"; then return 1; fi
    dir=$(mktemp -d "${TMPDIR:-/tmp}/journal.XXXXXX") || return 0
    journal_is_empty "$1" "$2" "${dir}" || rc=$?
    rmdir "${dir}" 2>/dev/null || true
    [[ ${rc} -ne 0 ]]
}

# release_untouched <dir> — Unmount it and let the device be written to again
# Fails when it was busy and could only be detached: the filesystem is then still open
# in the kernel, and mounting it once more would show the same view of it.
release_untouched() {
    local rc=0
    umount "$1" 2>/dev/null || { rc=1; umount -l "$1" 2>/dev/null || true; }
    _unlock_untouched "$1"
    return "${rc}"
}

# release_all_untouched — For cleanup: what a look has left behind when it was stopped
release_all_untouched() {
    [[ -n "${UNTOUCHED_LIST:-}" && -f "${UNTOUCHED_LIST}" ]] || return 0
    local dir
    while read -r _ dir; do
        if [[ -z "${dir}" ]]; then continue; fi
        umount "${dir}" 2>/dev/null || umount -l "${dir}" 2>/dev/null || true
        _unlock_untouched "${dir}"
        rmdir "${dir}" 2>/dev/null || true
    done <<< "$(cat "${UNTOUCHED_LIST}")"
    rm -f "${UNTOUCHED_LIST}"
}

# _unlock_untouched <dir> — The devices mount_untouched has locked for this directory
_unlock_untouched() {
    local dev dir rest=""
    [[ -n "${UNTOUCHED_LIST:-}" && -f "${UNTOUCHED_LIST}" ]] || return 0
    while read -r dev dir; do
        if [[ -z "${dev}" ]]; then continue; fi
        if [[ "${dir}" != "$1" ]]; then rest+="${dev} ${dir}"$'\n'; continue; fi
        blockdev --setrw "${dev}" 2>/dev/null || ewarn "${dev} stays read-only until a restart (blockdev --setrw ${dev})"
    done <<< "$(cat "${UNTOUCHED_LIST}")"
    printf '%s' "${rest}" > "${UNTOUCHED_LIST}"
}

# _device_in_use — Is the device part of something that is mounted or open?
#
# findmnt names one device of a btrfs, although others can belong to it: those are in
# sysfs, for as long as it is mounted. Holders are LUKS, LVM and RAID on top of it.
_device_in_use() {
    local name sys="${SYSFS_ROOT:-/sys}"
    findmnt -rn -S "$1" >/dev/null 2>&1 && return 0
    name=$(readlink -f "$1") || return 1
    # A small live system may not have findmnt, and that is not "not mounted": a device
    # made read-only under its user loses what they write
    if ! command -v findmnt >/dev/null 2>&1; then
        local dev rest
        while read -r dev rest; do
            if [[ "${dev}" == /dev/* && "$(readlink -f "${dev}")" == "${name}" ]]; then return 0; fi
        done < "${PROC_MOUNTS:-/proc/mounts}"
    fi
    name="${name##*/}"
    compgen -G "${sys}/fs/btrfs/*/devices/${name}" >/dev/null || compgen -G "${sys}/class/block/${name}/holders/*" >/dev/null
}

# _sync_esp <directory> <phase> — To the disk with what the phase has written to the ESP
#
# Stops when the device refuses: the boot loader may be incomplete. Going on ended with a system
# that does not start and with the checkpoint `finalize`, after which --resume does nothing.
# "I/O error" is what musl calls it. A sync that knows no -f is no error.
_sync_esp() {
    local why
    if why=$(LC_ALL=C sync -f "$1" 2>&1); then return 0; fi
    sync
    if [[ "${why}" != *"nput/output error"* && "${why}" != *"I/O error"* && "${why}" != *"o space left"* && "${why}" != *"ead-only file system"* ]]; then return 0; fi
    die "The EFI partition could not be written in the phase \"$2\" (${why##*: }), so the boot loader on it may be incomplete. What is installed so far is kept. Check the disk, then run ./install.sh --resume: it repeats this phase."
}

# checkpoint_set — Mark a phase as completed
#
# What the checkpoint stands for goes to the disk first. After a power cut the
# checkpoint could be there while files of its phase were still empty, and --resume
# would skip that phase. The ESP is a filesystem of its own.
checkpoint_set() {
    local name="$1" esp
    mkdir -p "${CHECKPOINT_DIR}"
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        local world="${MOUNTPOINT}/etc/apk/world" copy="${MOUNTPOINT}${WORLD_ON_TARGET}"
        # Not one that an earlier run has left half-written. And not at the start of a run:
        # the list has not been looked at yet.
        rm -f "${copy}.new"
        if [[ "${name}" != "preflight" && -s "${world}" && "${CHECKPOINT_DIR}" == "${MOUNTPOINT}"/* ]]; then cp "${world}" "${copy}.new"; fi
        sync -f "${CHECKPOINT_DIR}" 2>/dev/null || sync
        # Renamed when it is on the disk, so there is always a whole one
        if [[ -s "${copy}.new" ]]; then mv -f "${copy}.new" "${copy}"; fi
        for esp in "${MOUNTPOINT}/boot/efi" "${MOUNTPOINT}/boot"; do
            if [[ -d "${esp}" ]]; then _sync_esp "${esp}" "${name}"; fi
        done
    fi
    touch "${CHECKPOINT_DIR}/${name}"
    checkpoint_settle
    # What comes now has to have a later time, see _newer_than
    if [[ "${DRY_RUN:-0}" != "1" && "${CHECKPOINT_DIR}" == "${MOUNTPOINT}"/* ]]; then sleep "${CHECKPOINT_PAUSE:-1}"; fi
    einfo "Checkpoint set: ${name}"
}

# checkpoint_settle — Put the checkpoints in their place on the disk, not only in the journal
#
# --resume looks for an interrupted installation without replaying a journal
# (mount_untouched). xfs keeps what sync has written in the journal for up to half a
# minute; freezing it puts everything in its place. After every checkpoint: the directory
# with them has just changed, and half a change cannot be read at all (void#57).
checkpoint_settle() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    sync -f "${CHECKPOINT_DIR}" 2>/dev/null || sync
    # Only the target with the checkpoints on it, not what an earlier run has left there:
    # fsfreeze takes any directory and freezes what it lies on.
    # Ctrl+C must not come in between, everything would hang.
    # By the filesystem that is there: in the manual scheme the config can be wrong.
    local fstype
    fstype=$(findmnt -nro FSTYPE "${MOUNTPOINT}" 2>/dev/null | tail -1) || fstype=""
    if [[ "${CHECKPOINT_DIR}" == "${MOUNTPOINT%/}"/* ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null && [[ "${fstype:-${FILESYSTEM:-}}" == "xfs" ]]; then
        ( trap '' INT TERM HUP; if fsfreeze -f "${MOUNTPOINT}" 2>/dev/null; then fsfreeze -u "${MOUNTPOINT}"; fi ) || \
            die "Cannot thaw ${MOUNTPOINT}: fsfreeze -u ${MOUNTPOINT}"
    fi
}

# checkpoint_reached — Check if a phase is already completed
checkpoint_reached() {
    local name="$1"
    [[ -f "${CHECKPOINT_DIR}/${name}" ]]
}

# checkpoint_clear — Remove all checkpoints
checkpoint_clear() {
    rm -rf "${CHECKPOINT_DIR}"
    einfo "All checkpoints cleared"
}

# checkpoint_drop_from — Forget phase $1 and every later one
#
# Called when the target is emptied for the base system: the kernel, the accounts and
# the rest go with it, and their checkpoints must not say otherwise.
checkpoint_drop_from() {
    local cp_name seen=0
    for cp_name in "${CHECKPOINTS[@]}"; do
        if [[ "${cp_name}" == "$1" ]]; then seen=1; fi
        if [[ ${seen} -eq 1 ]]; then rm -f "${CHECKPOINT_DIR:?}/${cp_name:?}"; fi
    done
}

# remove_config_copies — Delete the configs with password hashes from the system in root $1
#
# The one for --resume, what an interrupted config_save has left next to it, and those
# copied along with the installer, whatever their names.
remove_config_copies() {
    local file
    rm -f "$1${CONFIG_ON_TARGET}" "$1${CONFIG_ON_TARGET}".?????? "$1${WORLD_ON_TARGET}" "$1${WORLD_ON_TARGET}.new"
    [[ -n "${CHROOT_INSTALLER_DIR:-}" && -d "$1${CHROOT_INSTALLER_DIR:-}" ]] || return 0
    while IFS= read -r file; do
        rm -f "${file}"
    done < <(grep -rlE '^(ROOT|USER)_PASSWORD_HASH=' "$1${CHROOT_INSTALLER_DIR}" 2>/dev/null || true)
}

# checkpoint_validate — Check if a checkpoint's artifact actually exists
# Returns 0 if checkpoint is valid, 1 if it should be re-run
checkpoint_validate() {
    local name="$1"
    case "${name}" in
        preflight)
            return 1 ;;  # always re-run (fast)
        disks)
            [[ -b "${ROOT_PARTITION:-}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null ;;
        bootstrap)
            [[ -f "${MOUNTPOINT}/usr/lib/os-release" ]] ;;
        kernel)
            ls "${MOUNTPOINT}/boot/vmlinuz-"* &>/dev/null 2>&1 || ls /boot/vmlinuz-* &>/dev/null 2>&1 ;;
        *)
            return 0 ;;  # trust checkpoint for the rest
    esac
}

# checkpoint_migrate_to_target — Move checkpoints from /tmp to target disk
# Called after mounting filesystems so checkpoints survive reformat
#
# The set in CHECKPOINT_DIR is the one that counts. With --resume it is a copy of
# what the target has, without those that failed validation: left on the target, they
# came back here and their phases were skipped after all.
checkpoint_migrate_to_target() {
    local target_dir="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" f
    [[ "${CHECKPOINT_DIR}" == "${target_dir}" ]] && return 0
    mkdir -p "${target_dir}" "${CHECKPOINT_DIR}"
    if cp -a "${CHECKPOINT_DIR}/." "${target_dir}/" 2>/dev/null; then
        for f in "${target_dir}"/*; do
            if [[ -f "${f}" && ! -e "${CHECKPOINT_DIR}/${f##*/}" ]]; then rm -f "${f}"; fi
        done
        rm -rf "${CHECKPOINT_DIR}"
    else
        ewarn "Failed to copy checkpoints to target — keeping originals in ${CHECKPOINT_DIR}"
        return 0
    fi
    CHECKPOINT_DIR="${target_dir}"
    export CHECKPOINT_DIR
}

# cleanup_target_disk — defined in lib/disk.sh (richer version with LUKS/fuser support)

# --- Config inference from installed partition ---

# _partition_to_disk — Strip partition suffix to get disk device
# /dev/sda2 -> /dev/sda, /dev/nvme0n1p3 -> /dev/nvme0n1, /dev/mmcblk0p1 -> /dev/mmcblk0
# By name only: the device may not exist (a config written on another boot).
_partition_to_disk() {
    local part="$1"
    if [[ "${part}" =~ ^(/dev/[a-z]+[0-9]([a-z0-9]*[0-9])?)p[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "${part}" =~ ^/dev/(mmcblk|loop|nbd|pmem|md)[0-9]+$ ]]; then
        echo "${part}"
    elif [[ "${part}" =~ ^(/dev/[a-z]+)[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "${part}"
    fi
}

# _partition_path — Device path of partition number $2 on disk $1
_partition_path() {
    if [[ "$1" =~ [0-9]$ ]]; then echo "$1p$2"; else echo "$1$2"; fi
}

# whole_disk_of — The disk an existing device is on, through LUKS and LVM too
whole_disk_of() {
    local disk
    disk=$(lsblk -nsrpo NAME,TYPE "$1" 2>/dev/null | awk '$2 == "disk" { print $1; exit }') || true
    if [[ -n "${disk}" ]]; then echo "${disk}"; else _partition_to_disk "$1"; fi
}

# is_on_partition — is device $1 the partition $2, or built on it (LUKS, LVM)?
is_on_partition() {
    [[ -n "$1" && -n "$2" ]] || return 1
    same_device "$1" "$2" || \
        lsblk -nsrpo NAME "$1" 2>/dev/null | grep -xF -- "$2" >/dev/null
}

# same_device — do two paths name the same device?
same_device() {
    local first
    # A path that leads nowhere is not the same device as another such path
    first=$(readlink -f "$1" 2>/dev/null) || return 1
    [[ -n "${first}" && "${first}" == "$(readlink -f "$2" 2>/dev/null)" ]]
}

# luks_backing_device — The partition under an open mapping (empty if not open)
luks_backing_device() {
    # status exits non-zero for a closed mapping; "not open" is an answer here
    { cryptsetup status "$1" 2>/dev/null || true; } | \
        sed -n 's/^[[:space:]]*device:[[:space:]]*//p' | head -1
}

# _resolve_uuid — Resolve UUID to device path
_resolve_uuid() {
    blkid -U "$1" 2>/dev/null || true
}

# _infer_from_fstab — Parse /etc/fstab for partition and filesystem info
_infer_from_fstab() {
    SUBVOLUMES_LEFT_ALONE=""     # where they were mounted; said before the installation goes on
    local mp="$1"
    local fstab="${mp}/etc/fstab"
    [[ -f "${fstab}" ]] || return 0

    local line dev mpoint fstype opts rest
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue

        read -r dev mpoint fstype opts rest <<< "${line}" || true
        [[ -z "${dev}" || -z "${mpoint}" ]] && continue

        # Resolve UUID= to device path
        if [[ "${dev}" =~ ^UUID=(.+)$ ]]; then
            local uuid="${BASH_REMATCH[1]}"
            local resolved
            resolved=$(_resolve_uuid "${uuid}")
            [[ -n "${resolved}" ]] && dev="${resolved}"
        fi

        case "${mpoint}" in
            /)
                if [[ -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
                    ROOT_PARTITION="${dev}"
                    export ROOT_PARTITION
                fi
                case "${fstype}" in
                    ext4|xfs)
                        FILESYSTEM="${fstype}"
                        export FILESYSTEM
                        ;;
                    btrfs)
                        FILESYSTEM="btrfs"
                        export FILESYSTEM
                        if [[ "${opts}" =~ subvol=/?([^,:]+) ]]; then
                            # The layout itself. A bare "yes" was read by
                            # mount_filesystems as a subvolume of that name.
                            BTRFS_SUBVOLUMES="${BASH_REMATCH[1]}:/"
                        else
                            # Installed without subvolumes. Left unset, config_load
                            # would fill in the default layout and fstab would
                            # point at a @ that is not there.
                            BTRFS_SUBVOLUMES=""
                        fi
                        export BTRFS_SUBVOLUMES
                        ;;
                esac
                ;;
            /boot/efi|/boot|/efi)
                if [[ "${fstype}" == "vfat" && -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
                    ESP_PARTITION="${dev}"
                    export ESP_PARTITION
                fi
                # Infer bootloader type from ESP mount point
                if [[ "${mpoint}" == "/boot" ]]; then
                    BOOTLOADER_TYPE="systemd-boot"
                    export BOOTLOADER_TYPE
                elif [[ "${mpoint}" == "/boot/efi" ]]; then
                    BOOTLOADER_TYPE="grub"
                    export BOOTLOADER_TYPE
                fi
                ;;
        esac

        # The other btrfs subvolumes
        if [[ "${fstype}" == "btrfs" && "${mpoint}" != "/" && -n "${BTRFS_SUBVOLUMES:-}" && \
              "${opts}" =~ subvol=/?([^,:]+) && "${mpoint}" == /* && "/${mpoint}/" != */../* && "${mpoint}" != *:* ]]; then
            local subvol="${BASH_REMATCH[1]//\\040/ }"
            if subvolume_fits "${subvol}:${mpoint}"; then
                BTRFS_SUBVOLUMES+=":${subvol}:${mpoint}"
            else
                SUBVOLUMES_LEFT_ALONE+=" ${mpoint//\\040/ }"
                ewarn "Subvolume '${subvol}' (${mpoint}) is left alone: with a name or a place like this it cannot be put into the new system"
            fi
        fi

        # Swap detection by fstype
        if [[ "${fstype}" == "swap" && -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
            SWAP_PARTITION="${dev}"
            SWAP_TYPE="partition"
            export SWAP_PARTITION SWAP_TYPE
        fi
    done < "${fstab}"
}

# _infer_from_hostname — Read hostname from system config
_infer_from_hostname() {
    local mp="$1"

    if [[ -f "${mp}/etc/hostname" ]]; then
        local h
        h=$(sed -n '/^[[:space:]]*$/d; /^[[:space:]]*#/d; p; q' "${mp}/etc/hostname") || true
        h="${h%%[[:space:]]*}"
        if [[ -n "${h}" ]]; then
            HOSTNAME="${h}"
            export HOSTNAME
            return 0
        fi
    fi
}

# _infer_from_timezone — Read timezone
_infer_from_timezone() {
    local mp="$1"

    # Chimera: /etc/localtime symlink → zoneinfo
    if [[ -L "${mp}/etc/localtime" ]]; then
        local target
        target=$(readlink "${mp}/etc/localtime" 2>/dev/null) || true
        if [[ "${target}" == *zoneinfo/* ]]; then
            TIMEZONE="${target#*zoneinfo/}"
            export TIMEZONE
            return 0
        fi
    fi

    # Fallback: /etc/timezone file
    if [[ -f "${mp}/etc/timezone" ]]; then
        local tz
        tz=$(sed -n '/^[[:space:]]*$/d; /^[[:space:]]*#/d; p; q' "${mp}/etc/timezone") || true
        tz="${tz%%[[:space:]]*}"
        if [[ -n "${tz}" ]]; then
            TIMEZONE="${tz}"
            export TIMEZONE
            return 0
        fi
    fi
}

# _infer_from_keymap — Read keymap from /etc/default/keyboard or vconsole.conf
_infer_from_keymap() {
    local mp="$1"

    # Chimera uses console-setup (/etc/default/keyboard)
    if [[ -f "${mp}/etc/default/keyboard" ]]; then
        local km
        km=$(sed -n 's/^XKBLAYOUT="\{0,1\}\([^"]*\)"\{0,1\}/\1/p' "${mp}/etc/default/keyboard" | head -1 | tr -d "'") || true
        km="${km%%[[:space:]]*}"
        if [[ -n "${km}" ]]; then
            KEYMAP="${km}"
            export KEYMAP
            return 0
        fi
    fi

    # Fallback: vconsole.conf (other distros)
    if [[ -f "${mp}/etc/vconsole.conf" ]]; then
        local km
        km=$(sed -n "s/^KEYMAP=[\"']*\([^\"']*\).*/\1/p" "${mp}/etc/vconsole.conf" | head -1) || true
        km="${km%%[[:space:]]*}"
        if [[ -n "${km}" ]]; then
            KEYMAP="${km}"
            export KEYMAP
            return 0
        fi
    fi
}

# _infer_from_locale — Read LANG from locale.conf or profile.d
_infer_from_locale() {
    local mp="$1"

    # /etc/locale.conf
    if [[ -f "${mp}/etc/locale.conf" ]]; then
        local lang
        lang=$(sed -n 's/^LANG=\(.*\)/\1/p' "${mp}/etc/locale.conf" | head -1 | tr -d "\"'") || true
        lang="${lang%%[[:space:]]*}"
        if [[ -n "${lang}" ]]; then
            LOCALE="${lang}"
            export LOCALE
            return 0
        fi
    fi

    # Fallback: /etc/profile.d/locale.sh
    if [[ -f "${mp}/etc/profile.d/locale.sh" ]]; then
        local lang
        lang=$(sed -n 's/^export LANG=\(.*\)/\1/p' "${mp}/etc/profile.d/locale.sh" | head -1 | tr -d "\"'") || true
        lang="${lang%%[[:space:]]*}"
        if [[ -n "${lang}" ]]; then
            LOCALE="${lang}"
            export LOCALE
            return 0
        fi
    fi
}

# _infer_swap_type — Detect swap type if fstab didn't have swap partition
_infer_swap_type() {
    local mp="$1"

    # Already set from fstab?
    [[ -n "${SWAP_TYPE:-}" ]] && return 0

    # zram-generator config (dinit service), or the service swap_setup_zram makes
    if [[ -f "${mp}/etc/default/zram" ]] || [[ -f "${mp}/etc/dinit.d/zram" ]] || [[ -f "${mp}/etc/dinit.d/zram-swap" ]]; then
        SWAP_TYPE="zram"
        export SWAP_TYPE
        return 0
    fi

    # swap file
    if [[ -f "${mp}/var/swapfile" ]] || [[ -f "${mp}/swapfile" ]]; then
        SWAP_TYPE="file"
        export SWAP_TYPE
        return 0
    fi

    # Nothing there yet is not "none": before the swap phase it is only not known
    checkpoint_reached "swap_setup" || return 0
    SWAP_TYPE="none"
    export SWAP_TYPE
}

# _infer_luks — Detect LUKS from crypttab
_infer_luks() {
    local mp="$1"

    if [[ -f "${mp}/etc/crypttab" ]]; then
        local line
        while IFS= read -r line; do
            [[ "${line}" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue
            LUKS_ENABLED="yes"
            export LUKS_ENABLED
            return 0
        done < "${mp}/etc/crypttab"
    fi
}

# _infer_partition_scheme — Determine if auto or dual-boot
# By the disk of the ESP. Another system on the same disk: scheme_from_neighbours.
_infer_partition_scheme() {
    local esp_disk="" root_disk=""

    if [[ -n "${ESP_PARTITION:-}" ]]; then
        esp_disk=$(_partition_to_disk "${ESP_PARTITION}")
    fi
    if [[ -n "${TARGET_DISK:-}" ]]; then
        root_disk="${TARGET_DISK}"
    fi

    if [[ -n "${esp_disk}" && -n "${root_disk}" && "${esp_disk}" != "${root_disk}" ]]; then
        PARTITION_SCHEME="dual-boot"
        ESP_REUSE="yes"
        export PARTITION_SCHEME ESP_REUSE
    else
        PARTITION_SCHEME="auto"
        export PARTITION_SCHEME
    fi
}

# _infer_sufficient_config — Check if inferred config has minimum required vars
_infer_sufficient_config() {
    [[ -n "${ROOT_PARTITION:-}" ]] || return 1
    [[ -n "${ESP_PARTITION:-}" ]] || return 1
    [[ -n "${FILESYSTEM:-}" ]] || return 1
    [[ -n "${TARGET_DISK:-}" ]] || return 1
    return 0
}

# _infer_all — Run every reader against one root directory
_infer_all() {
    local mp="$1"
    # Each one is defensive: a missing file means "nothing learned"
    _infer_from_fstab "${mp}"
    _infer_from_hostname "${mp}"
    _infer_from_locale "${mp}"
    _infer_from_timezone "${mp}"
    _infer_from_keymap "${mp}"
    _infer_swap_type "${mp}"
    _infer_luks "${mp}"
    return 0
}

# _drop_unfit_values — Forget what was read off the disk and no config could hold
#
# Whoever had the disk can have written these files, and the values go into commands for
# the shell of the new system, just like those from a config. So they pass the same check.
# Only what has a default: without the layout or a partition the installation would go on
# somewhere else. Those stay, and whoever uses them stops.
_drop_unfit_values() {
    local var plain full="Cannot write to ${TMPDIR:-/tmp}, is it full? ${RESUME_CHANGED:-Nothing was changed.}"
    plain=$(mktemp "${TMPDIR:-/tmp}/config-check.XXXXXX") || die "${full}"
    for var in HOSTNAME LOCALE TIMEZONE KEYMAP; do
        if [[ -z "${!var+x}" ]]; then continue; fi
        # An empty file would pass
        if ! printf '%s=%s\n' "${var}" "${!var@Q}" > "${plain}"; then rm -f "${plain}"; die "${full}"; fi
        if ! _config_values_fit "${plain}" >/dev/null 2>&1; then
            ewarn "${var}: what the installed system says is not a plain value, so it is not used"
            unset "${var}"
        fi
    done
    rm -f "${plain}"
}

# infer_config_from_partition — Read config from an installed system's files
# Usage: infer_config_from_partition /dev/sdX2 ext4
# Returns: 0 = sufficient config inferred, 1 = insufficient
infer_config_from_partition() {
    local part="$1" fstype="$2"

    # Set direct values from arguments
    ROOT_PARTITION="${part}"
    FILESYSTEM="${fstype}"

    with_installed_root "${part}" "${fstype}" _infer_all || true
    _drop_unfit_values

    # crypttab may not be there yet, or may not name the partition. An open
    # container under the root does.
    luks_from_mapping "${part}" || true

    # With LUKS the root is /dev/mapper/<name>; the disk is under the container
    TARGET_DISK=$(whole_disk_of "${LUKS_PARTITION:-${ROOT_PARTITION}}")
    export ROOT_PARTITION FILESYSTEM TARGET_DISK
    _infer_partition_scheme

    if _infer_sufficient_config; then
        einfo "Config inference: sufficient configuration inferred from ${part}"
        return 0
    else
        ewarn "Config inference: insufficient data from ${part}"
        return 1
    fi
}

# bytes_to_human — Convert bytes to human readable
bytes_to_human() {
    local bytes="$1"
    if ((bytes >= 1073741824)); then
        printf "%.1f GiB" "$(echo "scale=1; ${bytes}/1073741824" | bc)"
    elif ((bytes >= 1048576)); then
        printf "%.1f MiB" "$(echo "scale=1; ${bytes}/1048576" | bc)"
    elif ((bytes >= 1024)); then
        printf "%.1f KiB" "$(echo "scale=1; ${bytes}/1024" | bc)"
    else
        printf "%d B" "${bytes}"
    fi
}

# get_cpu_count — Number of CPUs
get_cpu_count() {
    nproc 2>/dev/null || echo 4
}

# generate_password_hash — Create SHA-512 password hash
generate_password_hash() {
    local password="$1"
    local hash

    hash=$(LC_ALL=C.UTF-8 openssl passwd -6 -stdin <<< "${password}" 2>/dev/null) && [[ -n "${hash}" ]] && { echo "${hash}"; return 0; }
    hash=$(mkpasswd -m sha-512 --stdin <<< "${password}" 2>/dev/null) && [[ -n "${hash}" ]] && { echo "${hash}"; return 0; }

    die "Cannot generate password hash — neither openssl nor mkpasswd available"
}
