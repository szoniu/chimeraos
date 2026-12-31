#!/usr/bin/env bash
# tui/user_config.sh — Root password, user, groups, SSH
source "${LIB_DIR}/protection.sh"

screen_user_config() {
    # Root password
    local root_pw1 root_pw2
    while true; do
        root_pw1=$(dialog_passwordbox "Root Password" \
            "Enter the root password:") || return "${TUI_BACK}"

        if [[ -z "${root_pw1}" ]]; then
            dialog_msgbox "Error" "Password cannot be empty."
            continue
        fi

        root_pw2=$(dialog_passwordbox "Root Password" \
            "Confirm the root password:") || return "${TUI_BACK}"

        if [[ "${root_pw1}" != "${root_pw2}" ]]; then
            dialog_msgbox "Error" "Passwords do not match. Please try again."
            continue
        fi

        break
    done

    ROOT_PASSWORD_HASH=$(generate_password_hash "${root_pw1}")
    export ROOT_PASSWORD_HASH

    # Username
    local username
    while true; do
        username=$(dialog_inputbox "Create User" \
            "Enter the username for your regular user account:" \
            "${USERNAME:-user}") || return "${TUI_BACK}"

        if [[ -z "${username}" ]]; then
            username="user"
        fi

        # Validate: POSIX username — lowercase, digits, underscore, hyphen; max 32 chars
        if [[ ! "${username}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
            dialog_msgbox "Invalid Username" \
                "Username must start with a lowercase letter or underscore,\ncontain only lowercase letters, digits, underscores, hyphens,\nand be at most 32 characters long.\n\nYou entered: '${username}'"
            continue
        fi

        break
    done

    USERNAME="${username}"
    export USERNAME

    # User password
    local user_pw1 user_pw2
    while true; do
        user_pw1=$(dialog_passwordbox "User Password" \
            "Enter the password for ${USERNAME}:") || return "${TUI_BACK}"

        if [[ -z "${user_pw1}" ]]; then
            dialog_msgbox "Error" "Password cannot be empty."
            continue
        fi

        user_pw2=$(dialog_passwordbox "User Password" \
            "Confirm the password for ${USERNAME}:") || return "${TUI_BACK}"

        if [[ "${user_pw1}" != "${user_pw2}" ]]; then
            dialog_msgbox "Error" "Passwords do not match. Please try again."
            continue
        fi

        break
    done

    USER_PASSWORD_HASH=$(generate_password_hash "${user_pw1}")
    export USER_PASSWORD_HASH

    # Groups
    # Groups from a preset (or an earlier visit) win over the defaults
    local groups_now=",${USER_GROUPS:-wheel,audio,video,input,plugdev},"
    _group_state() { [[ "${groups_now}" == *",$1,"* ]] && echo "on" || echo "off"; }
    # Those that are not on the list, or Enter would lose them
    local group
    local -a others=()
    for group in ${groups_now//,/ }; do
        case "${group}" in
            wheel|audio|video|input|plugdev|kvm|docker) ;;
            *) others+=("${group}" "From the loaded settings" on) ;;
        esac
    done
    local groups
    groups=$(dialog_checklist "User Groups" \
        "wheel"   "Administrator (doas/sudo)" "$(_group_state wheel)" \
        "audio"   "Audio devices"             "$(_group_state audio)" \
        "video"   "Video devices"             "$(_group_state video)" \
        "input"   "Input devices"             "$(_group_state input)" \
        "plugdev" "Removable devices"         "$(_group_state plugdev)" \
        "kvm"     "Virtual machines"          "$(_group_state kvm)" \
        "docker"  "Docker containers"         "$(_group_state docker)" \
        "${others[@]}") \
        || return "${TUI_BACK}"

    # Convert quoted list to comma-separated
    USER_GROUPS=$(echo "${groups}" | tr -d '"' | tr ' ' ',')
    export USER_GROUPS

    # SSH
    local answer=0 cursor=""
    if [[ "${ENABLE_SSH:-}" == "no" ]]; then cursor=defaultno; fi
    dialog_yesno "SSH Server" \
        "Enable SSH server for remote access?" "${cursor}" || answer=$?
    if [[ ${answer} -gt 1 ]]; then return "${TUI_BACK}"; fi
    if [[ ${answer} -eq 0 ]]; then ENABLE_SSH="yes"; else ENABLE_SSH="no"; fi
    export ENABLE_SSH

    einfo "User: ${USERNAME}, Groups: ${USER_GROUPS}, SSH: ${ENABLE_SSH}"
    return "${TUI_NEXT}"
}
