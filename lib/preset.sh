#!/usr/bin/env bash
# preset.sh — Export/import presets with hardware overlay
source "${LIB_DIR}/protection.sh"

# Hardware-specific variables that should be re-detected, not imported
readonly -a PRESET_HW_VARS=(
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    TARGET_DISK
    ESP_PARTITION
    ROOT_PARTITION
    SWAP_PARTITION
    ESP_REUSE
    LUKS_PARTITION
    ROOT_UUID
    ESP_UUID
    SWAP_UUID
)

# preset_export — Save configuration as a portable preset
preset_export() {
    local file="$1"
    local dir
    dir="$(dirname "${file}")"
    mkdir -p "${dir}" || return 1

    # It carries password hashes: a new file (mktemp makes it 0600) in place of the old
    # one, which may belong to somebody else and stay readable for them.
    # A directory is no place for it: mv would put it inside, under a random name.
    local new
    if [[ -d "${file}" ]]; then eerror "${file} is a directory"; return 1; fi
    new=$(mktemp "${file}.XXXXXX") || return 1

    {
        echo "#!/usr/bin/env bash"
        echo "# Chimera Linux TUI Installer Preset"
        echo "# Exported: $(date -Iseconds)"
        echo "# Version: ${INSTALLER_VERSION}"
        echo "# Host: $(hostname 2>/dev/null || echo unknown)"
        echo "#"
        echo "# Hardware-specific values (will be re-detected on import):"
        local hw_var
        for hw_var in "${PRESET_HW_VARS[@]}"; do
            if [[ -n "${!hw_var+x}" ]]; then
                echo "# ${hw_var}=${!hw_var@Q}"
            fi
        done
        echo ""
        echo "# --- Portable configuration ---"

        local var
        for var in "${CONFIG_VARS[@]}"; do
            local is_hw=0
            for hw_var in "${PRESET_HW_VARS[@]}"; do
                if [[ "${var}" == "${hw_var}" ]]; then
                    is_hw=1
                    break
                fi
            done
            [[ ${is_hw} -eq 1 ]] && continue

            if [[ -n "${!var+x}" ]]; then
                echo "${var}=${!var@Q}"
            fi
        done
        # Written last: on a full disk this line fails, and with it the whole block. The
        # loop alone ends well when the last variable of the list is not set.
        echo "# --- End ---"
    } > "${new}" && mv -f "${new}" "${file}" || { rm -f "${new}"; return 1; }

    einfo "Preset exported to ${file}"
}

# preset_import — Load a preset and re-detect hardware
preset_import() {
    local file="$1"

    if [[ ! -f "${file}" ]]; then
        eerror "Preset file not found: ${file}"
        return 1
    fi

    # Save current hardware values
    local -A saved_hw=()
    local hw_var
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${!hw_var+x}" ]]; then
            saved_hw["${hw_var}"]="${!hw_var}"
        fi
    done

    # Load preset (only non-hardware values)
    config_load "${file}" || return 1

    # Restore hardware values (re-detected values take priority)
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${saved_hw[${hw_var}]+x}" ]]; then
            printf -v "${hw_var}" '%s' "${saved_hw[${hw_var}]}"
            export "${hw_var}"
        fi
    done

    einfo "Preset imported from ${file}"
    einfo "Hardware-specific values preserved from current detection"
}

# preset_compare — Compare preset with current config
preset_compare() {
    local file="$1"
    local -A preset_vals=()

    while IFS='=' read -r key value; do
        [[ "${key}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${key}" ]] && continue
        key="${key%%[[:space:]]*}"
        preset_vals["${key}"]="${value}"
    done < "${file}"

    local var
    for var in "${CONFIG_VARS[@]}"; do
        local current="${!var:-}"
        local preset="${preset_vals[${var}]:-}"

        if [[ "${current}" != "${preset}" ]]; then
            echo "DIFF: ${var}: preset='${preset}' current='${current}'"
        fi
    done
}
