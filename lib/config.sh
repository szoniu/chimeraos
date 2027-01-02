#!/usr/bin/env bash
# config.sh — Save/load configuration using ${VAR@Q} quoting
source "${LIB_DIR}/protection.sh"

# config_save — Serialize all CONFIG_VARS to a sourceable bash file
config_save() {
    local file="${1:-${CONFIG_FILE}}"
    local dir
    dir="$(dirname "${file}")"
    mkdir -p "${dir}"

    # A new file put in place of the old one: this may be the only copy on the disk
    # being installed, and a crash in the middle of writing would leave half of it.
    # mktemp makes it 0600 — it contains password hashes.
    local new
    new=$(mktemp "${file}.XXXXXX") || return 1
    (
        {
            echo "#!/usr/bin/env bash"
            echo "# Chimera Linux TUI Installer configuration"
            echo "# Generated: $(date -Iseconds)"
            echo "# Version: ${INSTALLER_VERSION}"
            echo ""

            local var
            for var in "${CONFIG_VARS[@]}"; do
                if [[ -n "${!var+x}" ]]; then
                    echo "${var}=${!var@Q}"
                fi
            done
        } > "${new}"
    )
    sync "${new}" 2>/dev/null || sync
    mv -f "${new}" "${file}"

    einfo "Configuration saved to ${file}"
}

# _config_plain_lines <file> — Its assignments to known variables, safe to source
#
# The file can be somebody else's preset and the installer runs as root, so the value
# must be text and nothing else: what config_save writes ('…' and $'…'), "…" with
# nothing to expand in it, or a plain word. Checking the name alone let
# HOSTNAME="$(command)" through (void#40). Returns 1 when any line is not like that, 2 when
# they could not be written.
#
# Blank means space and tab here, not [[:space:]]: to bash a CR is part of the word, so
# after it "#" starts no comment. Comments are not passed on at all.
_config_plain_lines() {
    local file="$1" line name text bad=0 line_num=0
    local q="'" value assignment
    value="([[:alnum:]_@%+=:,./^-]|\\\\${q}|${q}[^${q}]*${q}|[\$]${q}([^${q}\\\\]|\\\\.)*${q}|\"[^\"\$\`\\\\]*\")*"
    assignment="^[ "$'\t'"]*(export[ "$'\t'"]+)?([A-Z_][A-Z0-9_]*)=(${value})([ "$'\t'"]+#.*)?[ "$'\t'"]*\$"

    while IFS= read -r line || [[ -n "${line}" ]]; do
        (( line_num++ )) || true
        line="${line%$'\r'}"     # a file saved on Windows
        if [[ "${line}" =~ ^[[:space:]]*(#|$) ]]; then continue; fi

        name="${line#"${line%%[![:space:]]*}"}"
        if [[ "${name}" =~ ^export[[:space:]]+(.*)$ ]]; then name="${BASH_REMATCH[1]}"; fi
        name="${name%%[!A-Za-z0-9_]*}"
        if [[ " ${CONFIG_VARS[*]} " != *" ${name} "* ]]; then
            ewarn "Unknown variable at line ${line_num}: ${name} (skipping)"
        elif [[ "${line}" =~ ${assignment} ]]; then
            name="${BASH_REMATCH[2]}" text="${BASH_REMATCH[3]}"
            # Older versions saved these with the quotes whiptail puts around every item.
            # Taken out only of one '…': anywhere else they are what holds the value together.
            if [[ "${name}" =~ ^(EXTRA_PACKAGES|DESKTOP_EXTRAS)$ && "${text}" == "${q}"*"${q}" && "${text//[^${q}]/}" == "${q}${q}" ]]; then
                text="${text//\"/}"
            fi
            # A line that is missing is a setting nobody would miss before it is too late
            if ! printf '%s=%s\n' "${name}" "${text}"; then
                eerror "Cannot write to ${TMPDIR:-/tmp}, is it full?"
                return 2
            fi
        else
            eerror "Line ${line_num} of ${file}: the value of ${name} is not plain text. Write it on one line, in single quotes, without \$( ) and variables"
            bad=1
        fi
    done < "${file}"
    return "${bad}"
}

# subvolume_fits <name, or a whole layout> — Can it be mounted and written down?
#
# It goes into the options of mount and into fstab, never into a shell. A double quote
# starts a quoted part there, and a backslash an escape.
subvolume_fits() {
    [[ "$1" != *[\"\\[:cntrl:]]* ]]
}

# _config_values_fit <plain lines> — Do the values stay text where they are used?
#
# Sizes are compared as numbers, and bash works those out, a command in an index
# included. A hash goes to chpasswd as "user:hash", where a second line would set the
# password of root. The rest is put into commands for the shell of the new system. So:
# digits, one plain word, or nothing a shell would act on. Free text (names of systems
# and devices) only has to stay on its line.
_config_values_fit() (
    bad=0
    # shellcheck disable=SC1090  # assignments of plain text only, and in a subshell
    source "$1"
    while IFS='=' read -r name _; do
        value="${!name}"
        # A word starting with "-" is an option to the package manager, another
        # repository for instance
        if [[ "${name}" =~ ^(EXTRA_PACKAGES|DESKTOP_EXTRAS)$ && " ${value}" == *[[:space:]]-* ]]; then
            eerror "${name} must not contain options, only names"
            bad=1; continue
        fi
        case "${name}" in
            SWAP_SIZE_MIB|SHRINK_NEW_SIZE_MIB)
                if [[ "${value}" =~ ^(0|[1-9][0-9]*)?$ ]]; then continue; fi
                eerror "${name} has to be a number" ;;
            *_PASSWORD_HASH)
                if [[ "${value}" =~ ^[]A-Za-z0-9./\$=,\!*_[-]*$ ]]; then continue; fi
                eerror "${name} has to be a password hash" ;;
            UMPC_PANEL_ORIENTATION|UMPC_VIDEO_CONNECTOR|UMPC_FBCON_ROTATE|USERNAME)
                if [[ "${value}" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*)?$ ]]; then continue; fi
                eerror "${name} has to be one plain word" ;;
            TARGET_DISK|*_PARTITION)
                if [[ "${value}" =~ ^(/[A-Za-z0-9_./:@+=,-]+)?$ ]]; then continue; fi
                eerror "${name} has to be the path of a device" ;;
            BTRFS_SUBVOLUMES)     # names found on the disk may have brackets in them
                if subvolume_fits "${value}"; then continue; fi
                eerror "${name} must not contain double quotes, \\ or control characters" ;;
            DETECTED_OSES_SERIALIZED|*_DEVICE_NAME|UMPC_MODEL|UMPC_VENDOR)
                if [[ "${value}" != *[$'\n\r']* ]]; then continue; fi
                eerror "${name} has to be a single line" ;;
            *)  if [[ "${value}" != *[][\$\`\"\\\'\;\&\|\<\>\(\)\{\}*?#[:cntrl:]]* ]]; then continue; fi
                eerror "${name} must not contain quotes, brackets, control characters or any of \$ \` \\ ; & | < > * ? #" ;;
        esac
        bad=1
    done < "$1"
    exit "${bad}"
)

# config_is_safe <file> — Would config_load take it?
#
# Returns 2 when there was no room to look it through: that says nothing about the file.
config_is_safe() {
    local plain rc=0
    plain=$(mktemp "${TMPDIR:-/tmp}/config-check.XXXXXX") || return 2
    _config_plain_lines "$1" > "${plain}" || rc=$?
    if [[ ${rc} -eq 0 ]]; then _config_values_fit "${plain}" || rc=1; fi
    rm -f "${plain}"
    return "${rc}"
}

# config_is_ours <file> — Was it put there by root, or by whoever runs this?
#
# The file of a fixed name in /tmp can be anybody's, and plain values are enough for harm:
# another disk, the hash of somebody else's password. sudo and doas say who has asked, so
# --configure as a user and then "sudo ./install.sh --install" works. ls, because every
# system has its own stat.
config_is_ours() {
    local mode owner asked="${SUDO_UID:-}"
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r mode _ owner _ <<< "$(command ls -ldn "$1" 2>/dev/null)" || return 1
    if [[ "${mode:5:1}" == "w" || "${mode:8:1}" == "w" ]]; then return 1; fi     # others can write to it
    if [[ -z "${asked}" && -n "${DOAS_USER:-}" ]]; then asked=$(id -u "${DOAS_USER}" 2>/dev/null) || asked=""; fi
    [[ "${owner}" == "0" || "${owner}" == "${EUID}" ]] || [[ "${EUID}" == "0" && -n "${asked}" && "${owner}" == "${asked}" ]]
}

# require_own_config — Stop at a config nobody has named and somebody else has written
#
# At one that is not there, too: somebody could put it there before it is read. Once it is
# ours, nobody else can replace it: /tmp is sticky.
require_own_config() {
    if config_is_ours "${CONFIG_FILE}"; then return 0; fi
    if [[ ! -e "${CONFIG_FILE}" && ! -L "${CONFIG_FILE}" ]]; then
        die "Configuration file not found: ${CONFIG_FILE}. Make one with ./install.sh --configure, or name yours: --config FILE"
    fi
    die "${CONFIG_FILE} was not written by root or by you, or others can change it. Nothing was changed. If it is the one you want, look into it and name it: ./install.sh --install --config ${CONFIG_FILE}"
}

# config_load — Load configuration from file
config_load() {
    local file="${1:-${CONFIG_FILE}}"

    if [[ ! -f "${file}" ]]; then
        eerror "Configuration file not found: ${file}"
        return 1
    fi

    # Only what has passed the check is sourced, and nothing of the file is taken when
    # a single line has not: half a configuration is worse than none.
    local safe_file
    safe_file=$(mktemp "${TMPDIR:-/tmp}/chimera-config-safe.XXXXXX") || return 1
    if ! _config_plain_lines "${file}" > "${safe_file}" || ! _config_values_fit "${safe_file}"; then
        rm -f "${safe_file}"
        eerror "Nothing was loaded from ${file}"
        return 1
    fi
    # shellcheck disable=SC1090
    source "${safe_file}"
    rm -f "${safe_file}"

    # A btrfs config that never set a layout (a hand-written preset, or the preset
    # skip jumping over the filesystem screen) would reach mount_filesystems with
    # no subvolumes and fail on `mount -o subvol=@` right after mkfs. Unset means
    # "never chosen", so take the default; an explicit empty value is kept.
    if [[ "${FILESYSTEM:-}" == "btrfs" && -z "${BTRFS_SUBVOLUMES+x}" ]]; then
        BTRFS_SUBVOLUMES="${BTRFS_DEFAULT_SUBVOLUMES}"
        export BTRFS_SUBVOLUMES
        einfo "No btrfs subvolume layout in ${file} — using the default"
    fi

    einfo "Configuration loaded from ${file}"
}

# config_get — Get a config variable value
config_get() {
    local var="$1"
    echo "${!var:-}"
}

# config_set — Set a config variable
config_set() {
    local var="$1" value="$2"

    local found=0
    local known_var
    for known_var in "${CONFIG_VARS[@]}"; do
        if [[ "${var}" == "${known_var}" ]]; then
            found=1
            break
        fi
    done

    if [[ ${found} -eq 0 ]]; then
        ewarn "Setting unknown config variable: ${var}"
    fi

    printf -v "${var}" '%s' "${value}"
    export "${var}"
}

# config_dump — Print current configuration to stdout
config_dump() {
    local var
    for var in "${CONFIG_VARS[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            echo "${var}=${!var@Q}"
        fi
    done
}

# config_diff — Compare two config files
config_diff() {
    local file1="$1" file2="$2"
    diff --unified=0 \
        <(sort "${file1}" | grep -v '^#' | grep -v '^$') \
        <(sort "${file2}" | grep -v '^#' | grep -v '^$') || true
}

# validate_config — Check configuration consistency before installation
# Prints error messages to stdout. Returns 0 if valid, 1 if errors found.
validate_config() {
    local -a errors=()

    # --- Required variables (must be non-empty) ---
    local -a required=(
        TARGET_DISK FILESYSTEM HOSTNAME TIMEZONE
        KERNEL_TYPE GPU_VENDOR "${ACCOUNT_VARS[@]}"
    )
    local var
    for var in "${required[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            errors+=("${var} is required but not set")
        fi
    done

    # --- Enum validation ---
    if [[ -n "${PARTITION_SCHEME:-}" ]] && \
       [[ "${PARTITION_SCHEME}" != "auto" && "${PARTITION_SCHEME}" != "dual-boot" && "${PARTITION_SCHEME}" != "manual" ]]; then
        errors+=("PARTITION_SCHEME='${PARTITION_SCHEME}' — must be auto, dual-boot, or manual")
    fi

    if [[ -n "${FILESYSTEM:-}" ]] && \
       [[ "${FILESYSTEM}" != "ext4" && "${FILESYSTEM}" != "btrfs" && "${FILESYSTEM}" != "xfs" ]]; then
        errors+=("FILESYSTEM='${FILESYSTEM}' — must be ext4, btrfs, or xfs")
    fi

    if [[ -n "${SWAP_TYPE:-}" ]] && \
       [[ "${SWAP_TYPE}" != "zram" && "${SWAP_TYPE}" != "partition" && "${SWAP_TYPE}" != "file" && "${SWAP_TYPE}" != "none" ]]; then
        errors+=("SWAP_TYPE='${SWAP_TYPE}' — must be zram, partition, file, or none")
    fi

    if [[ -n "${KERNEL_TYPE:-}" ]] && \
       [[ "${KERNEL_TYPE}" != "lts" && "${KERNEL_TYPE}" != "stable" ]]; then
        errors+=("KERNEL_TYPE='${KERNEL_TYPE}' — must be lts or stable")
    fi

    if [[ -n "${BOOTLOADER_TYPE:-}" ]] && \
       [[ "${BOOTLOADER_TYPE}" != "grub" && "${BOOTLOADER_TYPE}" != "systemd-boot" ]]; then
        errors+=("BOOTLOADER_TYPE='${BOOTLOADER_TYPE}' — must be grub or systemd-boot")
    fi

    if [[ -n "${GPU_VENDOR:-}" ]] && \
       [[ "${GPU_VENDOR}" != "nvidia" && "${GPU_VENDOR}" != "amd" && "${GPU_VENDOR}" != "intel" && "${GPU_VENDOR}" != "none" && "${GPU_VENDOR}" != "unknown" ]]; then
        errors+=("GPU_VENDOR='${GPU_VENDOR}' — must be nvidia, amd, intel, none, or unknown")
    fi

    if [[ -n "${DESKTOP_ENV:-}" ]] && \
       [[ "${DESKTOP_ENV}" != "kde" && "${DESKTOP_ENV}" != "gnome" ]]; then
        errors+=("DESKTOP_ENV='${DESKTOP_ENV}' — must be kde or gnome")
    fi

    # --- Format validation ---
    # Hostname: RFC 1123
    if [[ -n "${HOSTNAME:-}" ]] && \
       [[ ! "${HOSTNAME}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        errors+=("HOSTNAME='${HOSTNAME}' — invalid (RFC 1123: alphanumeric + hyphens, 1-63 chars)")
    fi

    # --- Block device checks (skip in DRY_RUN) ---
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        if [[ -n "${TARGET_DISK:-}" && "${PARTITION_SCHEME:-auto}" != "manual" ]] && \
           [[ ! -b "${TARGET_DISK}" ]]; then
            errors+=("TARGET_DISK='${TARGET_DISK}' — block device does not exist")
        fi

        if [[ "${PARTITION_SCHEME:-}" == "dual-boot" && "${ESP_REUSE:-no}" == "yes" ]] && \
           [[ -n "${ESP_PARTITION:-}" && ! -b "${ESP_PARTITION}" ]]; then
            errors+=("ESP_PARTITION='${ESP_PARTITION}' — block device does not exist")
        fi

        if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]] && \
           [[ -n "${ROOT_PARTITION:-}" && ! -b "${ROOT_PARTITION}" ]]; then
            errors+=("ROOT_PARTITION='${ROOT_PARTITION}' — block device does not exist")
        fi
    fi

    # --- Cross-field logic ---
    # One that exists has its size
    if [[ "${SWAP_TYPE:-}" == "partition" && -z "${SWAP_PARTITION:-}" ]] && \
       [[ -z "${SWAP_SIZE_MIB:-}" || "${SWAP_SIZE_MIB:-0}" -le 0 ]]; then
        errors+=("SWAP_TYPE=partition requires SWAP_SIZE_MIB > 0")
    fi

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]] && \
       [[ -z "${ESP_PARTITION:-}" ]]; then
        errors+=("PARTITION_SCHEME=dual-boot requires ESP_PARTITION to be set")
    fi

    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        # Empty as well: only the entry in the partition table would be made smaller then
        if [[ "${SHRINK_PARTITION_FSTYPE:-}" != "ntfs" && "${SHRINK_PARTITION_FSTYPE:-}" != "ext4" && "${SHRINK_PARTITION_FSTYPE:-}" != "btrfs" ]]; then
            errors+=("SHRINK_PARTITION_FSTYPE='${SHRINK_PARTITION_FSTYPE:-}' — must be ntfs, ext4, or btrfs")
        fi
        if [[ -z "${SHRINK_NEW_SIZE_MIB:-}" || "${SHRINK_NEW_SIZE_MIB:-0}" -le 0 ]]; then
            errors+=("SHRINK_PARTITION set requires SHRINK_NEW_SIZE_MIB > 0")
        fi
    fi

    # --- ESP free space check (dual-boot: shared ESP must have enough room) ---
    if [[ "${DRY_RUN:-0}" != "1" ]] && \
       [[ "${PARTITION_SCHEME:-}" == "dual-boot" && "${ESP_REUSE:-no}" == "yes" ]] && \
       [[ -n "${ESP_PARTITION:-}" && -b "${ESP_PARTITION:-}" ]]; then
        local _esp_tmp="/tmp/chimera-esp-check-$$"
        # FAT only: with a journal "ro" would write to it
        if mkdir -p "${_esp_tmp}" && mount -t vfat -o ro "${ESP_PARTITION}" "${_esp_tmp}" 2>/dev/null; then
            local _esp_free_mib
            _esp_free_mib=$(df -BM "${_esp_tmp}" 2>/dev/null | awk 'NR==2 {gsub(/M/,"",$4); print $4}')
            umount "${_esp_tmp}" 2>/dev/null
            rmdir "${_esp_tmp}" 2>/dev/null
            if [[ -n "${_esp_free_mib}" ]] && [[ "${_esp_free_mib}" -lt 64 ]]; then
                errors+=("ESP ${ESP_PARTITION} has only ${_esp_free_mib} MiB free — need at least 64 MiB for bootloader + kernel")
            fi
        else
            rmdir "${_esp_tmp}" 2>/dev/null
        fi
    fi

    # --- Can it be read back? ---
    # --install and --resume take the saved file only when every value fits. Found out
    # there, it would be too late to go back to the screen where it was typed.
    local plain line
    if plain=$(mktemp "${TMPDIR:-/tmp}/config-check.XXXXXX"); then
        config_dump > "${plain}" || true
        while IFS= read -r line; do
            if [[ "${line}" == *"[ERROR]"* ]]; then errors+=("${line#*"[ERROR] "}"); fi
        done < <(_config_values_fit "${plain}" 2>&1 || true)
        rm -f "${plain}"
    fi

    # --- Output ---
    if [[ ${#errors[@]} -gt 0 ]]; then
        local err
        for err in "${errors[@]}"; do
            echo "- ${err}"
        done
        return 1
    fi

    return 0
}
