#!/usr/bin/env bash
# constants.sh — Global constants for the Chimera Linux installer
source "${LIB_DIR}/protection.sh"

readonly INSTALLER_VERSION="1.1.0"
readonly INSTALLER_NAME="Chimera Linux TUI Installer"

# Paths (use defaults, allow override from environment)
: "${MOUNTPOINT:=/media/root}"
: "${CHROOT_INSTALLER_DIR:=/tmp/chimera-installer}"
: "${LOG_FILE:=/tmp/chimera-installer.log}"
: "${CHECKPOINT_DIR:=/tmp/chimera-installer-checkpoints}"
: "${CHECKPOINT_DIR_SUFFIX:=/tmp/chimera-installer-checkpoints}"
: "${CONFIG_FILE:=/tmp/chimera-installer.conf}"
# The copy on the disk being installed, for --resume. A fixed name: with
# `--config my.conf` it was saved as my.conf and --resume never found it.
: "${CONFIG_ON_TARGET:=/tmp/chimera-installer.conf}"
# …and the list of packages as it was at the last checkpoint, see restore_apk_world
: "${WORLD_ON_TARGET:=/tmp/chimera-installer.world}"
# Name of the encrypted root. Fixed: the installed system is configured with it.
LUKS_NAME="cryptroot"
# Where to look whether a name is taken. Tests use a directory of their own: the
# machine they run on may have a cryptroot, and it must neither be seen nor touched.
MAPPER_DIR="/dev/mapper"

# Partition sizes (MiB)
readonly ESP_SIZE_MIB=512
readonly SWAP_DEFAULT_SIZE_MIB=4096
: "${CHIMERA_MIN_SIZE_MIB:=8192}"

# Gum TUI backend
: "${GUM_VERSION:=0.17.0}"
: "${GUM_CACHE_DIR:=/tmp/chimera-installer-gum}"

# GPT partition type GUIDs (for sfdisk)
readonly GPT_TYPE_EFI="C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
readonly GPT_TYPE_LINUX="0FC63DAF-8483-4772-8E79-3D69D8477DE4"
readonly GPT_TYPE_SWAP="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"

# GPU vendor PCI IDs
readonly GPU_VENDOR_NVIDIA="10de"
readonly GPU_VENDOR_AMD="1002"
readonly GPU_VENDOR_INTEL="8086"

# Timeouts
readonly COUNTDOWN_DEFAULT=10
readonly DIALOG_TIMEOUT=0

# Exit codes for TUI screens
readonly TUI_NEXT=0
readonly TUI_BACK=1
readonly TUI_ABORT=2

# Checkpoint names
readonly -a CHECKPOINTS=(
    "preflight"
    "disks"
    "bootstrap"
    "chroot_setup"
    "apk_update"
    "kernel"
    "fstab"
    "system_config"
    # users MUSI iść przed bootloader/desktop. Wcześniej stało za "desktop",
    # czyli za najdłuższą i najbardziej awaryjną fazą instalacji: gdy desktop
    # padał, users nigdy nie ruszało i system wstawał z rootem na zablokowanym
    # hashu "*" z bootstrapu, bez konta użytkownika — nikt się nie logował
    # (greeter bez usera, SSH root zablokowany). Efekt uboczny na plus:
    # konfiguracje pisane przez fazę desktop do /etc/skel mają dokąd trafić.
    "users"
    "bootloader"
    "swap_setup"
    "networking"
    "desktop"
    "extras"
    "umpc_quirks"
    "finalize"
)

# Default btrfs layout. Offered by the filesystem screen and filled in by
# config_load when a btrfs config never set one.
readonly BTRFS_DEFAULT_SUBVOLUMES="@:/:@home:/home:@var-log:/var/log:@snapshots:/.snapshots"

# What screen_user_config collects and a preset may lack. Read by
# validate_config (required) and by the preset skip in run_wizard (which
# stops at the password screen when any of these is empty) — one list, so the
# skip cannot jump past something the summary then rejects.
readonly -a ACCOUNT_VARS=(USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH)

# Configuration variable names (for save/load)
readonly -a CONFIG_VARS=(
    DESKTOP_ENV
    TARGET_DISK
    PARTITION_SCHEME
    FILESYSTEM
    BTRFS_SUBVOLUMES
    LUKS_ENABLED
    LUKS_PARTITION
    SWAP_TYPE
    SWAP_SIZE_MIB
    HOSTNAME
    LOCALE
    TIMEZONE
    KEYMAP
    KERNEL_TYPE
    BOOTLOADER_TYPE
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    HYBRID_GPU
    IGPU_VENDOR
    IGPU_DEVICE_NAME
    DGPU_VENDOR
    DGPU_DEVICE_NAME
    DESKTOP_EXTRAS
    ENABLE_FLATPAK
    ENABLE_PRINTING
    ENABLE_BLUETOOTH
    BLUETOOTH_DETECTED
    FINGERPRINT_DETECTED
    ENABLE_FINGERPRINT
    THUNDERBOLT_DETECTED
    ENABLE_THUNDERBOLT
    SENSORS_DETECTED
    ENABLE_SENSORS
    WEBCAM_DETECTED
    WWAN_DETECTED
    ENABLE_WWAN
    ROOT_PASSWORD_HASH
    USERNAME
    USER_PASSWORD_HASH
    USER_GROUPS
    ENABLE_SSH
    ENABLE_HYPRLAND
    ENABLE_GAMING
    EXTRA_PACKAGES
    ESP_PARTITION
    ESP_REUSE
    ROOT_PARTITION
    SWAP_PARTITION
    ROOT_UUID       # recorded after partitioning: whose configuration this is,
    ESP_UUID        # and how --resume knows an ESP or swap on another disk
    SWAP_UUID       # after the device names changed
    WINDOWS_DETECTED
    LINUX_DETECTED
    DETECTED_OSES_SERIALIZED
    SHRINK_PARTITION
    SHRINK_PARTITION_FSTYPE
    SHRINK_NEW_SIZE_MIB
    UMPC_DETECTED
    UMPC_VENDOR
    UMPC_MODEL
    UMPC_PANEL_ORIENTATION
    UMPC_VIDEO_CONNECTOR
    UMPC_FBCON_ROTATE
    UMPC_ALC287_QUIRK
    UMPC_GPD_FAN
)
