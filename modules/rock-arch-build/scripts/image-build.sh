#!/usr/bin/env bash
# Radxa Rock 5B Arch Linux ARM UEFI image builder.
# Workflow: configure (varcache) -> build (cache/ + out/{<image>.img, config/}) -> write-device.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_NAME="rock-arch-build"
# shellcheck source=../../../core/lib/common.sh
source "${SCRIPT_DIR}/../../../core/lib/common.sh"

MODULE_DIR="$(infra_module_dir "$MODULE_NAME")"
TEMPLATES_DIR="${MODULE_DIR}/templates"
BUILD_DIR="$(infra_module_build_dir "$MODULE_NAME")"
CACHE_DIR="${BUILD_DIR}/cache"
OUT_DIR="${BUILD_DIR}/out"
OUT_CONFIG_DIR="${OUT_DIR}/config"

declare -A BUILD_VARS=()
BUILD_VAR_KEYS=()

IMAGE_PATH=""
TARGET_DEVICE=""
MOUNT_DIR=""
_IN_CLEANUP=0

usage() {
    cat <<EOF
Usage: $(basename "$0") <command> [options]

Commands:
  configure [opts]       Create or review module varcache (runs core/module-configure.sh in module dir)
  review                 Show resolved varcache settings, config preview, and check host tools
  build [--yes]          Build the Rock 5B Arch Linux ARM image into build/out/
  write-device [--keep-partitions] [dev]
                         Write built image from build/out/ to a block device
                         (--keep-partitions overwrites only p1/p2/p3, keeping GPT & p4+ intact)
  spi-flash              Flash the EDK2 UEFI bootloader (cached in build/cache/) to SPI flash
  -h, --help             Show this help message

Workflow:
  1. Configure varcache:  $(basename "$0") configure
  2. Review settings:     $(basename "$0") review
  3. Build image:         $(basename "$0") build
  4. Inspect outputs:     ls -la ${OUT_DIR} ${OUT_CONFIG_DIR}
  5. Flash to media:      $(basename "$0") write-device /dev/sdX
EOF
}

# --- Config Loading, Preview & Rendering ---

load_build_vars() {
    BUILD_VARS=()
    BUILD_VAR_KEYS=()
    infra_load_module_varcache "$MODULE_NAME" BUILD_VARS BUILD_VAR_KEYS

    local k
    for k in "${BUILD_VAR_KEYS[@]}"; do
        export "${k}=${BUILD_VARS[$k]}"
    done

    IMAGE_PATH="${OUT_DIR}/${INFRA_ROCK5B_ARCH_IMAGE_NAME}"
}

render_static_configs() {
    local dest_dir="$1"
    mkdir -p "$dest_dir"

    render_template \
        "${TEMPLATES_DIR}/25-wireless.network.tmpl" \
        "${dest_dir}/25-wireless.network" \
        "${BUILD_VAR_KEYS[@]}"

    render_template \
        "${TEMPLATES_DIR}/authorized_keys.tmpl" \
        "${dest_dir}/authorized_keys" \
        "${BUILD_VAR_KEYS[@]}"

    cp -p "${TEMPLATES_DIR}/loader.conf" "${dest_dir}/loader.conf"

    save_env_from_assoc \
        "${dest_dir}/vars.snapshot.env" \
        BUILD_VARS BUILD_VAR_KEYS \
        "# Resolved varcache snapshot used for this build (read-only reference)"
}

render_arch_conf() {
    local dest_file="$1"
    local root_uuid="$2"

    RUNTIME_ROOT_UUID="$root_uuid" \
        render_template \
            "${TEMPLATES_DIR}/arch.conf.tmpl" \
            "$dest_file" \
            "${BUILD_VAR_KEYS[@]}" RUNTIME_ROOT_UUID
}

print_build_summary() {
    local ssh_key_status="not set (SSH password auth will remain enabled)"
    if [[ -n "${INFRA_AUTH_PUBLIC_KEY:-}" ]]; then
        ssh_key_status="configured (${INFRA_AUTH_PUBLIC_KEY:0:48}...)"
    fi

    log_section "Resolved Image Build Settings (from varcache)"
    cat >&2 <<EOF
  Module varcache     : $(infra_module_varcache "$MODULE_NAME")
  Host-wide varcache  : $(infra_global_varcache)
  Download cache dir  : ${CACHE_DIR}
  Build output dir    : ${OUT_DIR}
  Output image        : ${IMAGE_PATH} (${INFRA_ROCK5B_ARCH_IMAGE_SIZE})
  Hostname            : ${INFRA_ROCK5B_ARCH_HOSTNAME}
  Username / Shell    : ${INFRA_ROCK5B_ARCH_USERNAME} (${INFRA_ROCK5B_ARCH_USER_SHELL})
  Locale / Keymap     : ${INFRA_ROCK5B_ARCH_LOCALE} / ${INFRA_ROCK5B_ARCH_KEYMAP}
  UEFI Bootloader URL : ${BOOTLOADER_UEFI_URL}
  Boot entry title    : ${BOOTLOADER_ENTRY_TITLE}
  Kernel / Initrd     : /${BOOTLOADER_KERNEL_IMAGE_PATH} | /${BOOTLOADER_INITRD_IMAGE_PATH}
  Device Tree (DTB)   : /${BOOTLOADER_DTB_PATH}
  Kernel options      : root=UUID=<runtime> ${BOOTLOADER_KERNEL_OPTIONS}
  External repos      : ${INFRA_ROCK5B_ARCH_EXTERNAL_REPOS:-<none>}
  Custom kernel pkgs  : ${INFRA_ROCK5B_ARCH_KERNEL_PKGS:-<default linux-aarch64>}
  Extra packages      : ${INFRA_ROCK5B_ARCH_EXTRA_PKGS:-<none>}
  Wireless network    : ${INFRA_ROCK5B_ARCH_WLAN_IFACE} -> ${INFRA_ROCK5B_ARCH_WLAN_ADDRESS} (gw ${INFRA_ROCK5B_ARCH_WLAN_GATEWAY}, dns ${INFRA_ROCK5B_ARCH_WLAN_DNS_PRIMARY}, ${INFRA_ROCK5B_ARCH_WLAN_DNS_SECONDARY})
  SSH authorized_keys : ${ssh_key_status}
EOF
}

check_disk_space() {
    local check_path="$BUILD_DIR"
    while [[ ! -e "$check_path" && "$check_path" != "/" ]]; do
        check_path="$(dirname "$check_path")"
    done

    local fs_dev fs_mount total_h avail_h use_pct
    read -r fs_dev fs_mount total_h avail_h use_pct < <(
        df -h --output=source,target,size,avail,pcent "$check_path" | tail -n 1
    )

    local avail_bytes img_bytes needed_bytes needed_h
    avail_bytes="$(df -B1 --output=avail "$check_path" | tail -n 1 | tr -d '[:space:]')"
    img_bytes="$(numfmt --from=iec "$INFRA_ROCK5B_ARCH_IMAGE_SIZE" 2>/dev/null || echo 0)"
    needed_bytes=$(( img_bytes + 1073741824 ))
    needed_h="$(numfmt --to=iec-i --suffix=B "$needed_bytes" 2>/dev/null || echo "${INFRA_ROCK5B_ARCH_IMAGE_SIZE} + 1GiB")"

    log_section "Disk Space Check"
    cat >&2 <<EOF
  Target build dir  : ${BUILD_DIR}
  Filesystem        : ${fs_dev} mounted on ${fs_mount}
  Available / Total : ${avail_h} free / ${total_h} total (${use_pct} used)
  Estimated needed  : ~${needed_h} (image ${INFRA_ROCK5B_ARCH_IMAGE_SIZE} + ~1GiB cache headroom)
EOF

    if [[ "$avail_bytes" =~ ^[0-9]+$ ]] && (( img_bytes > 0 && avail_bytes < needed_bytes )); then
        log_warn "Low disk space on ${fs_mount}: ${avail_h} available, estimated ~${needed_h} needed."
        return 1
    fi
    return 0
}

check_build_prereqs() {
    require_files \
        "${TEMPLATES_DIR}/arch.conf.tmpl" \
        "${TEMPLATES_DIR}/loader.conf" \
        "${TEMPLATES_DIR}/25-wireless.network.tmpl" \
        "${TEMPLATES_DIR}/authorized_keys.tmpl"

    require_commands \
        sudo curl truncate losetup dd sgdisk parted \
        mkfs.vfat mkfs.ext4 blkid bsdtar arch-chroot mountpoint
}

# --- Asset & Device Helpers ---

download_asset() {
    local url="$1"
    local dest="$2"
    mkdir -p "$(dirname "$dest")"
    if [[ -f "$dest" ]]; then
        log_info "Using cached asset: ${dest}"
        return 0
    fi
    log_info "Downloading ${url} -> ${dest}"
    curl -fsSL -o "${dest}.part" "$url"
    mv "${dest}.part" "$dest"
    require_files "$dest"
}

get_bootloader_image() {
    local filename
    filename="$(basename "$BOOTLOADER_UEFI_URL")"
    local dest="${CACHE_DIR}/${filename}"
    download_asset "$BOOTLOADER_UEFI_URL" "$dest"
    printf '%s\n' "$dest"
}

device_check() {
    local dev="$1"
    if [[ ! -b "$dev" ]]; then
        log_error "Device '${dev}' does not exist or is not a block device."
        return 1
    fi
}

device_info() {
    local dev="${1:-$TARGET_DEVICE}"
    log_info "Device layout: ${dev}"
    sudo parted -s "$dev" print || true
    lsblk "$dev" || true
    sudo blkid "${dev}"* || true
}

partition_path() {
    local dev="$1"
    local num="$2"
    if [[ "$dev" == *loop* || "$dev" == *nvme* || "$dev" == *mmcblk* ]]; then
        printf '%sp%s\n' "$dev" "$num"
    else
        printf '%s%s\n' "$dev" "$num"
    fi
}

cleanup() {
    (( _IN_CLEANUP == 1 )) && return 0
    _IN_CLEANUP=1
    trap - EXIT INT TERM

    log_section "Cleanup"
    if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
        if mountpoint -q "$MOUNT_DIR"; then
            log_info "Unmounting ${MOUNT_DIR}..."
            sudo umount -R "$MOUNT_DIR" || true
        fi
        rmdir "$MOUNT_DIR" 2>/dev/null || true
    fi

    if [[ -n "$TARGET_DEVICE" && "$TARGET_DEVICE" == /dev/loop* ]]; then
        log_info "Detaching loop device ${TARGET_DEVICE}..."
        sudo losetup -d "$TARGET_DEVICE" || true
        TARGET_DEVICE=""
    fi
}

# --- Build Steps ---

step_prepare_output() {
    log_section "Prepare Build Output & Intermediate Configs"
    mkdir -p "$CACHE_DIR"

    if [[ -d "$OUT_DIR" ]] && [[ -n "$(ls -A "$OUT_DIR" 2>/dev/null)" ]]; then
        prompt_confirm "Previous build output exists (${OUT_DIR}). Replace?" "n" || return 1
        rm -rf "$OUT_DIR"
    fi

    mkdir -p "$OUT_DIR" "$OUT_CONFIG_DIR"
    render_static_configs "$OUT_CONFIG_DIR"
    log_ok "Rendered intermediate configs into ${OUT_CONFIG_DIR}"
}

step_image_setup() {
    log_section "Image Setup"
    log_info "Creating sparse image: ${IMAGE_PATH} (${INFRA_ROCK5B_ARCH_IMAGE_SIZE})"
    truncate -s "$INFRA_ROCK5B_ARCH_IMAGE_SIZE" "$IMAGE_PATH"

    log_info "Attaching loop device..."
    TARGET_DEVICE="$(sudo losetup --show -fP "$IMAGE_PATH")"
    if [[ -z "$TARGET_DEVICE" ]]; then
        log_error "Failed to attach loop device."
        return 1
    fi
    log_ok "Loop device: ${TARGET_DEVICE}"
}

step_bootloader_write() {
    log_section "Write EDK2 UEFI Bootloader"
    local uefi_path
    uefi_path="$(get_bootloader_image)"
    sudo dd if="$uefi_path" of="$TARGET_DEVICE" bs=1M conv=fsync
    sync
    # Relocate backup GPT header to the end of the image
    sudo sgdisk -e "$TARGET_DEVICE"
}

step_partition_and_format() {
    log_section "Partition & Format"
    sudo parted -s "$TARGET_DEVICE" \
        mkpart primary fat32 16MiB 512MiB \
        set 2 esp on \
        mkpart primary ext4 512MiB 100%

    sudo partprobe "$TARGET_DEVICE" 2>/dev/null || true
    command -v udevadm >/dev/null 2>&1 && sudo udevadm settle || sleep 1

    local p2 p3
    p2="$(partition_path "$TARGET_DEVICE" 2)"
    p3="$(partition_path "$TARGET_DEVICE" 3)"

    device_info "$TARGET_DEVICE"

    sudo mkfs.vfat -F32 "$p2"
    sudo mkfs.ext4 -F "$p3"
}

step_mount() {
    log_section "Mount Partitions"
    local p2 p3
    p2="$(partition_path "$TARGET_DEVICE" 2)"
    p3="$(partition_path "$TARGET_DEVICE" 3)"

    MOUNT_DIR="$(mktemp -d /tmp/rock5b-arch-mnt.XXXXXX)"
    sudo mount "$p3" "$MOUNT_DIR"
    sudo mkdir -p "${MOUNT_DIR}/boot"
    sudo mount "$p2" "${MOUNT_DIR}/boot"
    log_ok "Mounted ${p3} -> ${MOUNT_DIR} and ${p2} -> ${MOUNT_DIR}/boot"
}

step_extract_rootfs() {
    log_section "Extract ArchLinuxARM Rootfs"
    local tarball_url="http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz"
    local tarball_path="${CACHE_DIR}/$(basename "$tarball_url")"
    download_asset "$tarball_url" "$tarball_path"
    sudo bsdtar -xpf "$tarball_path" -C "$MOUNT_DIR"
}

step_chroot_base_config() {
    log_section "Chroot Base Configuration"
    printf '%s\n' "$INFRA_ROCK5B_ARCH_HOSTNAME" | sudo tee "${MOUNT_DIR}/etc/hostname" >/dev/null
    printf '%s UTF-8\n' "$INFRA_ROCK5B_ARCH_LOCALE" | sudo tee "${MOUNT_DIR}/etc/locale.gen" >/dev/null
    sudo arch-chroot "$MOUNT_DIR" locale-gen
    printf 'LANG=%s\n' "$INFRA_ROCK5B_ARCH_LOCALE" | sudo tee "${MOUNT_DIR}/etc/locale.conf" >/dev/null
    # Ensure vconsole.conf exists for systemd/mkinitcpio
    printf 'KEYMAP=%s\n' "$INFRA_ROCK5B_ARCH_KEYMAP" | sudo tee "${MOUNT_DIR}/etc/vconsole.conf" >/dev/null
}

step_chroot_pacman_init() {
    log_section "Chroot Pacman & Repositories"
    if [[ "${INFRA_ROCK5B_ARCH_DISABLE_PACMAN_SANDBOX:-0}" == "1" ]]; then
        log_warn "Enabling DisableSandbox in chroot pacman.conf"
        sudo sed -i 's/^#DisableSandbox/DisableSandbox/' "${MOUNT_DIR}/etc/pacman.conf"
    fi

    sudo arch-chroot "$MOUNT_DIR" pacman-key --init
    sudo arch-chroot "$MOUNT_DIR" pacman-key --populate archlinuxarm

    if [[ -n "$INFRA_ROCK5B_ARCH_EXTERNAL_REPOS" ]]; then
        local repos=()
        read -ra repos <<< "$INFRA_ROCK5B_ARCH_EXTERNAL_REPOS"
        local repo_url repo_name
        for repo_url in "${repos[@]}"; do
            repo_name="$(printf '%s\n' "$repo_url" | awk -F'/' '{print $4}')"
            log_info "Adding pacman repository '${repo_name}': ${repo_url}"
            sudo tee -a "${MOUNT_DIR}/etc/pacman.conf" >/dev/null <<EOF

[${repo_name}]
Server = ${repo_url}
SigLevel = Optional TrustAll
EOF
            retry_cmd 3 3 sudo arch-chroot "$MOUNT_DIR" pacman -Syy
            sudo arch-chroot "$MOUNT_DIR" pacman -Sl "$repo_name" | grep -q linux || log_warn "No 'linux*' package seen in repo ${repo_name}"
        done
    fi
}

step_chroot_kernel_and_packages() {
    log_section "Chroot System Upgrade, Kernel & Packages"
    retry_cmd 3 3 sudo arch-chroot "$MOUNT_DIR" pacman -Syy
    retry_cmd 3 3 sudo arch-chroot "$MOUNT_DIR" pacman -Syu --noconfirm

    if [[ -n "$INFRA_ROCK5B_ARCH_KERNEL_PKGS" ]]; then
        local kernel_pkgs=()
        read -ra kernel_pkgs <<< "$INFRA_ROCK5B_ARCH_KERNEL_PKGS"
        log_info "Replacing default linux-aarch64 with: ${kernel_pkgs[*]}"
        sudo arch-chroot "$MOUNT_DIR" pacman -R --noconfirm linux-aarch64
        retry_cmd 3 3 sudo arch-chroot "$MOUNT_DIR" pacman -S --noconfirm "${kernel_pkgs[@]}"
    fi

    if [[ -n "$INFRA_ROCK5B_ARCH_EXTRA_PKGS" ]]; then
        local extra_pkgs=()
        read -ra extra_pkgs <<< "$INFRA_ROCK5B_ARCH_EXTRA_PKGS"
        log_info "Installing extra packages: ${extra_pkgs[*]}"
        retry_cmd 3 3 sudo arch-chroot "$MOUNT_DIR" pacman -S --noconfirm "${extra_pkgs[@]}"
    fi
}

step_chroot_boot_config() {
    log_section "Chroot Bootloader Configuration (systemd-boot)"
    sudo arch-chroot "$MOUNT_DIR" bootctl --no-variables install

    local p3
    p3="$(partition_path "$TARGET_DEVICE" 3)"
    local root_uuid
    root_uuid="$(sudo blkid -s UUID -o value "$p3")"
    if [[ -z "$root_uuid" ]]; then
        log_error "Failed to determine UUID for root partition ${p3}"
        return 1
    fi
    log_info "Discovered runtime ROOT_UUID=${root_uuid}"

    # Verify kernel, initrd, and DTB exist under /boot
    require_files \
        "${MOUNT_DIR}/boot/${BOOTLOADER_KERNEL_IMAGE_PATH}" \
        "${MOUNT_DIR}/boot/${BOOTLOADER_INITRD_IMAGE_PATH}" \
        "${MOUNT_DIR}/boot/${BOOTLOADER_DTB_PATH}"

    # Render final arch.conf directly into build/out/config/ in a single pass
    render_arch_conf "${OUT_CONFIG_DIR}/arch.conf" "$root_uuid"

    sudo cp "${OUT_CONFIG_DIR}/arch.conf" "${MOUNT_DIR}/boot/loader/entries/arch.conf"
    sudo cp "${OUT_CONFIG_DIR}/loader.conf" "${MOUNT_DIR}/boot/loader/loader.conf"

    log_info "Installed /boot/loader/entries/arch.conf:"
    cat "${OUT_CONFIG_DIR}/arch.conf" >&2
}

step_chroot_post_setup() {
    log_section "Chroot Services, Network & Sudoers"
    sudo arch-chroot "$MOUNT_DIR" systemctl enable iwd
    sudo arch-chroot "$MOUNT_DIR" systemctl enable systemd-networkd

    sudo mkdir -p "${MOUNT_DIR}/etc/systemd/network"
    sudo cp "${OUT_CONFIG_DIR}/25-wireless.network" "${MOUNT_DIR}/etc/systemd/network/25-wireless.network"

    # Enable wheel group in sudoers
    sudo sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' "${MOUNT_DIR}/etc/sudoers"
}

step_chroot_user_and_ssh() {
    log_section "Chroot User & SSH Setup"
    local username="$INFRA_ROCK5B_ARCH_USERNAME"

    if [[ "$username" != "alarm" ]]; then
        sudo arch-chroot "$MOUNT_DIR" usermod -l "$username" alarm
        sudo arch-chroot "$MOUNT_DIR" groupmod -n "$username" alarm
        sudo arch-chroot "$MOUNT_DIR" usermod -d "/home/${username}" -m "$username"
    fi

    sudo arch-chroot "$MOUNT_DIR" usermod -aG wheel "$username"
    sudo arch-chroot "$MOUNT_DIR" chsh -s "$INFRA_ROCK5B_ARCH_USER_SHELL" "$username"

    if [[ "${INFRA_AUTO_CONFIRM:-0}" != "1" ]]; then
        log_info "Setting password for user '${username}'..."
        retry_cmd 3 1 sudo arch-chroot "$MOUNT_DIR" passwd "$username"
        log_info "Setting password for 'root'..."
        retry_cmd 3 1 sudo arch-chroot "$MOUNT_DIR" passwd root
    else
        log_warn "Non-interactive mode: skipping interactive passwd prompts."
    fi

    if [[ -n "$(tr -d '[:space:]' < "${OUT_CONFIG_DIR}/authorized_keys")" ]]; then
        local ssh_dir="/home/${username}/.ssh"
        sudo mkdir -p "${MOUNT_DIR}${ssh_dir}"
        sudo cp "${OUT_CONFIG_DIR}/authorized_keys" "${MOUNT_DIR}${ssh_dir}/authorized_keys"
        sudo chmod 700 "${MOUNT_DIR}${ssh_dir}"
        sudo chmod 600 "${MOUNT_DIR}${ssh_dir}/authorized_keys"
        sudo arch-chroot "$MOUNT_DIR" chown -R "${username}:${username}" "$ssh_dir"

        # Disable password auth only when an authorized key is present
        sudo sed -i 's/^#PasswordAuthentication yes/PasswordAuthentication no/' "${MOUNT_DIR}/etc/ssh/sshd_config"
        sudo sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' "${MOUNT_DIR}/etc/ssh/sshd_config"
        sudo sed -i 's/^#PubkeyAuthentication yes/PubkeyAuthentication yes/' "${MOUNT_DIR}/etc/ssh/sshd_config"
        log_ok "Installed SSH authorized_keys and disabled SSH password authentication."
    else
        log_warn "authorized_keys is empty; leaving SSH password authentication unchanged."
    fi
}

# --- Subcommands ---

cmd_configure() {
    cd "$MODULE_DIR"
    exec "${INFRA_CORE_DIR}/module-configure.sh" "$@"
}

cmd_review() {
    load_build_vars
    print_build_summary

    local preview_dir
    preview_dir="$(mktemp -d /tmp/rock5b-preview.XXXXXX)"
    trap 'rm -rf "${preview_dir:-}"' RETURN

    render_static_configs "$preview_dir"
    render_arch_conf "${preview_dir}/arch.conf" "<RUNTIME_ROOT_UUID>"

    log_section "Preview: arch.conf"
    cat "${preview_dir}/arch.conf" >&2
    log_section "Preview: 25-wireless.network"
    cat "${preview_dir}/25-wireless.network" >&2

    check_disk_space || true

    log_section "Prerequisites Check"
    if check_build_prereqs; then
        log_ok "All required templates and host commands are present."
    else
        log_warn "Some build prerequisites are missing (see errors above)."
        return 1
    fi
}

cmd_build() {
    load_build_vars
    check_build_prereqs
    print_build_summary

    local confirm_default="y"
    if ! check_disk_space; then
        confirm_default="n"
    fi

    if ! prompt_confirm "Continue with building image?" "$confirm_default"; then
        log_info "Build cancelled. To adjust settings, run: $(basename "$0") configure"
        return 0
    fi

    trap cleanup EXIT INT TERM

    step_prepare_output
    step_image_setup
    step_bootloader_write
    step_partition_and_format
    step_mount
    step_extract_rootfs
    step_chroot_base_config
    step_chroot_pacman_init
    step_chroot_kernel_and_packages
    step_chroot_boot_config
    step_chroot_post_setup
    step_chroot_user_and_ssh

    log_ok "Image built successfully: ${IMAGE_PATH}"
    log_info "Review generated configs in: ${OUT_CONFIG_DIR}"
    log_info "Write to media with: $(basename "$0") write-device /dev/sdX"
}

cmd_write_device() {
    load_build_vars
    require_files "$IMAGE_PATH"

    local keep_partitions=0
    local target_dev=""
    while (( $# > 0 )); do
        case "$1" in
            --keep-partitions) keep_partitions=1 ;;
            -*)
                log_error "Unknown option for write-device: $1"
                return 1
                ;;
            *)
                if [[ -n "$target_dev" ]]; then
                    log_error "Unexpected argument: $1"
                    return 1
                fi
                target_dev="$1"
                ;;
        esac
        shift
    done

    if (( keep_partitions == 1 )); then
        require_commands sudo lsblk dd losetup blockdev blkid findmnt e2fsck resize2fs
    else
        require_commands sudo lsblk dd sgdisk parted findmnt e2fsck resize2fs
    fi

    log_section "Write Image to Block Device"
    lsblk -d -o NAME,SIZE,TYPE,MOUNTPOINT,MODEL | grep -E 'disk|NAME' >&2
    target_dev="$(prompt_var "Target device (e.g. /dev/sdX or /dev/nvme0n1)" "$target_dev")"

    device_check "$target_dev"
    device_info "$target_dev"

    if (( keep_partitions == 1 )); then
        local tp1 tp2 tp3
        tp1="$(partition_path "$target_dev" 1)"
        tp2="$(partition_path "$target_dev" 2)"
        tp3="$(partition_path "$target_dev" 3)"

        local p
        for p in "$tp1" "$tp2" "$tp3"; do
            if [[ ! -b "$p" ]]; then
                log_error "Expected existing partition not found: ${p}"
                log_info "Run write-device without --keep-partitions on an unpartitioned disk."
                return 1
            fi
        done

        # Verify target disk matches expected Rock 5B layout (p2=vfat /boot, p3=ext4 /)
        local tp2_type tp3_type
        tp2_type="$(sudo blkid -s TYPE -o value "$tp2" 2>/dev/null || true)"
        tp3_type="$(sudo blkid -s TYPE -o value "$tp3" 2>/dev/null || true)"
        if [[ "$tp2_type" != "vfat" || "$tp3_type" != "ext4" ]]; then
            log_error "Unexpected target layout on ${target_dev}: ${tp2}='${tp2_type:-unknown}' (expected vfat), ${tp3}='${tp3_type:-unknown}' (expected ext4). Aborting."
            return 1
        fi

        trap cleanup EXIT INT TERM
        TARGET_DEVICE="$(sudo losetup --show -fP "$IMAGE_PATH")"
        if [[ -z "$TARGET_DEVICE" ]]; then
            log_error "Failed to attach loop device for ${IMAGE_PATH}."
            return 1
        fi
        command -v udevadm >/dev/null 2>&1 && sudo udevadm settle || sleep 1

        # Verify each target partition is at least as large as the source partition in the image
        local n src_p dst_p src_sz dst_sz
        for n in 1 2 3; do
            src_p="$(partition_path "$TARGET_DEVICE" "$n")"
            dst_p="$(partition_path "$target_dev" "$n")"
            if [[ ! -b "$src_p" ]]; then
                log_error "Source partition missing in image: ${src_p}"
                return 1
            fi
            src_sz="$(sudo blockdev --getsize64 "$src_p")"
            dst_sz="$(sudo blockdev --getsize64 "$dst_p")"
            if (( dst_sz < src_sz )); then
                log_error "Target ${dst_p} (${dst_sz} B) is smaller than image partition ${n} (${src_sz} B). Aborting."
                return 1
            fi
            log_info "Partition ${n} size check OK: image=${src_sz} B <= target ${dst_p}=${dst_sz} B"
        done

        prompt_confirm "Overwrite ONLY partitions ${tp1}, ${tp2}, ${tp3} (keeping GPT table and p4+ intact)?" "n" || return 1

        # Unmount only OS partitions p1/p2/p3 (leave p4+ untouched) and abort if any remain mounted
        local mnt_target
        for p in "$tp1" "$tp2" "$tp3"; do
            sudo umount "$p" 2>/dev/null || true
            mnt_target="$(findmnt -rn -o TARGET -S "$p" 2>/dev/null || true)"
            if [[ -n "$mnt_target" ]]; then
                log_error "Partition ${p} is still mounted at '${mnt_target}'. Cannot overwrite a live/busy partition. Aborting."
                return 1
            fi
        done

        log_info "Writing UEFI bootloader (${tp1})..."
        sudo dd if="$(partition_path "$TARGET_DEVICE" 1)" of="$tp1" bs=1M conv=fsync
        log_info "Writing /boot ESP (${tp2})..."
        sudo dd if="$(partition_path "$TARGET_DEVICE" 2)" of="$tp2" bs=1M conv=fsync
        log_info "Writing rootfs (${tp3})..."
        sudo dd if="$(partition_path "$TARGET_DEVICE" 3)" of="$tp3" bs=4M status=progress conv=fsync
        sync

        # Detach loop device cleanly before fsck/resize
        cleanup

        # Expand ext4 filesystem to fill existing p3 partition
        local fsck_rc=0
        sudo e2fsck -f -y "$tp3" || fsck_rc=$?
        if (( fsck_rc > 1 )); then
            log_error "e2fsck failed on ${tp3} (exit code ${fsck_rc})."
            return "$fsck_rc"
        fi
        sudo resize2fs "$tp3"

        log_ok "OS partitions updated on ${target_dev} (GPT table and p4+ preserved)."
        log_info "Reminder: re-add any extra mounts (e.g. /data on p4) to /etc/fstab on ${tp3} if needed."
        return 0
    fi

    prompt_confirm "Write ${IMAGE_PATH} to ${target_dev}? THIS WILL DESTROY ALL DATA." "n" || return 1

    # Unmount any mounted partitions on the target device and abort if any remain busy
    local part mnt_target
    for part in "${target_dev}"?*; do
        [[ -b "$part" ]] || continue
        sudo umount "$part" 2>/dev/null || true
        mnt_target="$(findmnt -rn -o TARGET -S "$part" 2>/dev/null || true)"
        if [[ -n "$mnt_target" ]]; then
            log_error "Partition ${part} is still mounted at '${mnt_target}'. Cannot overwrite a live/busy disk. Aborting."
            return 1
        fi
    done

    sudo dd if="$IMAGE_PATH" of="$target_dev" bs=4M status=progress conv=fsync
    sync

    # Relocate backup GPT header to end of physical disk and inform kernel
    sudo sgdisk -e "$target_dev"
    sudo partprobe "$target_dev" 2>/dev/null || true

    if prompt_confirm "Resize root partition (partition 3) on ${target_dev}?" "y"; then
        sudo parted -s "$target_dev" print >&2 || true
        local part3_end
        part3_end="$(prompt_var "New end for partition 3 (e.g. 100%, 64GiB, 50%)" "100%")"
        sudo parted -s "$target_dev" resizepart 3 "$part3_end"
        sudo partprobe "$target_dev" 2>/dev/null || true
        command -v udevadm >/dev/null 2>&1 && sudo udevadm settle || sleep 1

        local root_part
        root_part="$(partition_path "$target_dev" 3)"
        # e2fsck returns 0 (clean) or 1 (errors fixed); both are safe to proceed
        local fsck_rc=0
        sudo e2fsck -f -y "$root_part" || fsck_rc=$?
        if (( fsck_rc > 1 )); then
            log_error "e2fsck failed on ${root_part} (exit code ${fsck_rc})."
            return "$fsck_rc"
        fi
        sudo resize2fs "$root_part"
    fi

    log_ok "Image written to ${target_dev}."
}

cmd_spi_flash() {
    load_build_vars
    log_section "Flash EDK2 UEFI Bootloader to SPI"
    local uefi_path
    uefi_path="$(get_bootloader_image)"

    local method
    method="$(prompt_select "Select SPI flash method" "flashcp" "dd")"

    local target_spi
    case "$method" in
        flashcp)
            target_spi="/dev/mtd0"
            require_commands sudo flashcp
            prompt_confirm "DANGEROUS: Run 'sudo flashcp -v ${uefi_path} ${target_spi}'?" "n" || return 1
            sudo flashcp -v "$uefi_path" "$target_spi"
            ;;
        dd)
            target_spi="/dev/mtdblock0"
            sudo modprobe mtdblock 2>/dev/null || true
            device_check "$target_spi"
            prompt_confirm "DANGEROUS: Run 'sudo dd if=${uefi_path} of=${target_spi} bs=1M conv=fsync'?" "n" || return 1
            sudo dd if="$uefi_path" of="$target_spi" bs=1M conv=fsync
            sync
            ;;
    esac

    log_ok "Bootloader written to SPI flash (${target_spi})."
}

# --- Entrypoint ---

COMMAND="${1:-}"
shift || true

case "$COMMAND" in
    configure)
        cmd_configure "$@"
        ;;
    review)
        cmd_review "$@"
        ;;
    build)
        if [[ "${1:-}" == "--yes" ]]; then
            INFRA_AUTO_CONFIRM=1
            shift
        fi
        cmd_build "$@"
        ;;
    write-device)
        cmd_write_device "$@"
        ;;
    spi-flash)
        cmd_spi_flash "$@"
        ;;
    -h|--help|"")
        usage
        ;;
    *)
        log_error "Unknown command: ${COMMAND}"
        usage >&2
        exit 1
        ;;
esac
