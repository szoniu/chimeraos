#!/usr/bin/env bash
# tui/preset_save.sh — Optional preset export
source "${LIB_DIR}/protection.sh"

screen_preset_save() {
    # "No" skips the export, ESC goes back. Treating both as "next" left no way
    # out of a summary that reported configuration errors.
    local yn_rc=0
    dialog_yesno "Save Preset" \
        "Would you like to save your configuration as a preset?\n\n\
This allows you to reuse it on other machines.\n\
Hardware-specific values will be re-detected on import.\n\n\
No = continue without saving, ESC = go back." || yn_rc=$?
    case "${yn_rc}" in
        0) ;;
        1) return "${TUI_NEXT}" ;;
        *) return "${TUI_BACK}" ;;  # 128 from gum, 255 from dialog
    esac

    local file
    file="${SCRIPT_DIR}/presets/custom-$(date +%Y%m%d).conf"
    while true; do
        file=$(dialog_inputbox "Preset Path" \
            "Enter the path to save the preset:" \
            "${file}") || return "${TUI_BACK}"

        if [[ -z "${file}" ]]; then
            return "${TUI_NEXT}"
        fi

        if preset_export "${file}"; then break; fi
        dialog_msgbox "Preset Not Saved" \
            "The preset could not be saved to:\n${file}\n\n\
Give the path of a file, in a directory that can be written to." || return "${TUI_BACK}"
    done
    dialog_msgbox "Preset Saved" "Preset exported to:\n${file}"

    return "${TUI_NEXT}"
}
