#!/bin/bash

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

info() { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error() {
    echo -e "${RED}[ERROR]${RESET} $*"
    exit 1
}
section() { echo -e "\n${BOLD}${GREEN}══ $* ══${RESET}\n"; }

confirm() {
    read -rp "$(echo -e "${YELLOW}$* [y/N]: ${RESET}")" ans
    [[ "${ans,,}" == "y" ]]
}

# Repeat an interactive command (e.g. after a password typo) until it succeeds
retry() {
    until "$@"; do
        confirm "That did not work. Try again?" || error "Aborted."
    done
}

# Release the target disk if the installation fails, so it can be re-run
cleanup() {
    if mountpoint -q /mnt; then
        umount -R /mnt || warn "Could not unmount /mnt."
    fi
    if [[ -e /dev/mapper/root ]]; then
        cryptsetup close root || warn "Could not close /dev/mapper/root."
    fi
}

section "Arch Linux Interactive Installer"
echo "This script will guide you through a full Arch Linux installation."
echo "BTRFS on LUKS, Limine bootloader, no desktop environment."
echo ""
warn "ALL DATA on the selected disk will be DESTROYED."
echo ""

if mountpoint -q /mnt || [[ -e /dev/mapper/root ]]; then
    error "/mnt or /dev/mapper/root is in use. Run: umount -R /mnt; cryptsetup close root"
fi

# Disk
echo "Available disks:"
lsblk -d -o NAME,SIZE,MODEL | grep -v loop
echo ""
read -rp "$(echo -e "${CYAN}Enter disk name (e.g. nvme0n1, sda): ${RESET}")" DISK
[[ -b "/dev/$DISK" ]] || error "Disk /dev/$DISK not found."

# Hostname
read -rp "$(echo -e "${CYAN}Hostname: ${RESET}")" HOSTNAME
[[ -n "$HOSTNAME" ]] || error "Hostname cannot be empty."

# Username
read -rp "$(echo -e "${CYAN}Username: ${RESET}")" USERNAME
[[ -n "$USERNAME" ]] || error "Username cannot be empty."

# Timezone
read -rp "$(echo -e "${CYAN}Timezone (e.g. Europe/Istanbul): ${RESET}")" TIMEZONE
[[ -f "/usr/share/zoneinfo/$TIMEZONE" ]] || error "Timezone '$TIMEZONE' not found."

# Locale
read -rp "$(echo -e "${CYAN}Primary locale (e.g. tr_TR.UTF-8): ${RESET}")" PRIMARY_LOCALE
read -rp "$(echo -e "${CYAN}System language (e.g. en_US.UTF-8): ${RESET}")" LANG_LOCALE
read -rp "$(echo -e "${CYAN}Keymap (e.g. trq, us, de): ${RESET}")" KEYMAP

# CPU microcode
echo ""
echo "CPU microcode:"
echo "  1) intel-ucode"
echo "  2) amd-ucode"
echo "  3) None"
read -rp "$(echo -e "${CYAN}Choice [1/2/3]: ${RESET}")" CPU_CHOICE
case "$CPU_CHOICE" in
1) UCODE="intel-ucode" ;;
2) UCODE="amd-ucode" ;;
*) UCODE="" ;;
esac

# GPU driver
echo ""
echo "GPU driver:"
echo "  1) nvidia-open (NVIDIA, open kernel module)"
echo "  2) xf86-video-amdgpu"
echo "  3) None / other (add manually later)"
read -rp "$(echo -e "${CYAN}Choice [1/2/3]: ${RESET}")" GPU_CHOICE
case "$GPU_CHOICE" in
1) GPU_PKG="nvidia-open" ;;
2) GPU_PKG="xf86-video-amdgpu" ;;
*) GPU_PKG="" ;;
esac

# Limine: compliant vs non-compliant motherboard
echo ""
echo "Limine EFI placement:"
echo "  1) Standard  — /EFI/limine/BOOTX64.EFI  (most boards)"
echo "  2) Fallback  — /EFI/BOOT/BOOTX64.EFI    (non-compliant boards, e.g. some MSI)"
read -rp "$(echo -e "${CYAN}Choice [1/2]: ${RESET}")" LIMINE_CHOICE
if [[ "$LIMINE_CHOICE" == "2" ]]; then
    LIMINE_DIR="EFI/BOOT"
    LIMINE_EFI_PATH='\EFI\BOOT\BOOTX64.EFI'
else
    LIMINE_DIR="EFI/limine"
    LIMINE_EFI_PATH='\EFI\limine\BOOTX64.EFI'
fi

# zstd compression
echo ""
read -rp "$(echo -e "${CYAN}Enable zstd:1 compression on BTRFS? [Y/n]: ${RESET}")" COMP_ANS
BTRFS_OPTS="noatime"
[[ "${COMP_ANS,,}" != "n" ]] && BTRFS_OPTS="compress=zstd:1,noatime"

# Swap / hibernation
read -rp "$(echo -e "${CYAN}Create a swapfile for hibernation? [y/N]: ${RESET}")" SWAP_ANS
CREATE_SWAP=false
if [[ "${SWAP_ANS,,}" == "y" ]]; then
    CREATE_SWAP=true
    read -rp "$(echo -e "${CYAN}Swapfile size (e.g. 16g, 32g): ${RESET}")" SWAP_SIZE
fi

# Summary
section "Installation Summary"
echo -e "  Disk         : ${BOLD}/dev/$DISK${RESET}"
echo -e "  Hostname     : ${BOLD}$HOSTNAME${RESET}"
echo -e "  Username     : ${BOLD}$USERNAME${RESET}"
echo -e "  Timezone     : ${BOLD}$TIMEZONE${RESET}"
echo -e "  Locale       : ${BOLD}$PRIMARY_LOCALE / $LANG_LOCALE${RESET}"
echo -e "  Keymap       : ${BOLD}$KEYMAP${RESET}"
echo -e "  Microcode    : ${BOLD}${UCODE:-none}${RESET}"
echo -e "  GPU driver   : ${BOLD}${GPU_PKG:-none}${RESET}"
echo -e "  Limine dir   : ${BOLD}$LIMINE_DIR${RESET}"
echo -e "  BTRFS opts   : ${BOLD}$BTRFS_OPTS${RESET}"
echo -e "  Swap         : ${BOLD}$CREATE_SWAP${RESET}"
echo ""

confirm "Proceed? This will ERASE /dev/$DISK." || error "Aborted."

section "Step 0 · Console Setup"
setfont ter-132b 2>/dev/null || true
loadkeys "$KEYMAP" || warn "Could not load keymap '$KEYMAP', continuing."
success "Console configured."

section "Step 1 · Internet Connectivity"
if ! ping -c2 archlinux.org &>/dev/null; then
    warn "No internet detected."
    echo "To connect via WiFi run: iwctl station <device> connect <SSID>"
    echo "Re-run this script once connected."
    exit 1
fi
pacman -Syy --noconfirm archlinux-keyring
success "Internet OK, keyring updated."

section "Step 2 · Disk Partitioning & Encryption"
# Disks whose name ends in a digit (nvme0n1, mmcblk0) use a "p" separator
PART_PREFIX="/dev/${DISK}"
[[ "$DISK" =~ [0-9]$ ]] && PART_PREFIX+="p"
PART1="${PART_PREFIX}1" # EFI
PART2="${PART_PREFIX}2" # LUKS

info "Wiping $DISK..."
sgdisk --zap-all "/dev/$DISK"

info "Creating partitions..."
parted --script "/dev/$DISK" \
    mklabel gpt \
    mkpart ESP fat32 1MiB 2049MiB \
    set 1 esp on \
    mkpart Linux btrfs 2050MiB 100%

info "Formatting EFI partition..."
mkfs.fat -F 32 "$PART1"

trap cleanup EXIT
info "Setting up LUKS encryption on $PART2..."
echo "You will be prompted to set your disk encryption passphrase."
retry cryptsetup luksFormat "$PART2"
echo "Now enter your passphrase to open the container."
retry cryptsetup open "$PART2" root

info "Formatting BTRFS on /dev/mapper/root..."
mkfs.btrfs /dev/mapper/root
mount /dev/mapper/root /mnt

info "Creating BTRFS subvolumes..."
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@var_log
btrfs subvolume create /mnt/@var_cache
umount /mnt

info "Mounting subvolumes..."
mount -o "${BTRFS_OPTS},subvol=@" /dev/mapper/root /mnt
mount --mkdir -o "${BTRFS_OPTS},subvol=@home" /dev/mapper/root /mnt/home
mount --mkdir -o "${BTRFS_OPTS},subvol=@var_log" /dev/mapper/root /mnt/var/log
mount --mkdir -o "${BTRFS_OPTS},subvol=@var_cache" /dev/mapper/root /mnt/var/cache
mount --mkdir "$PART1" /mnt/boot

success "Partitions ready."

section "Step 3 · Installing Base Packages"
PKGS=(
    # Base (never remove)
    base linux linux-firmware base-devel btrfs-progs efibootmgr limine
    networkmanager iwd dhcpcd cryptsetup util-linux
    # Extras
    git bash-completion avahi acpi acpi_call acpid alsa-utils neovim
    vim pipewire pipewire-alsa pipewire-pulse pipewire-jack wireplumber
    sof-firmware firewalld bluez bluez-utils cups openssh snap-pac
    reflector man sudo rsync udisks2 rtkit
)
[[ -n "$UCODE" ]] && PKGS+=("$UCODE")
[[ -n "$GPU_PKG" ]] && PKGS+=("$GPU_PKG")

pacstrap -K /mnt "${PKGS[@]}"
success "Base packages installed."

section "Step 4 · Generating fstab & Chroot Configuration"
genfstab -U /mnt >>/mnt/etc/fstab
success "fstab generated."

# Get LUKS UUID before entering chroot
LUKS_UUID=$(cryptsetup luksUUID "$PART2")
info "LUKS UUID: $LUKS_UUID"

# Write a chroot script that will be executed inside arch-chroot
cat >/mnt/root/chroot-setup.sh <<CHROOT_EOF
#!/bin/bash
set -euo pipefail

TIMEZONE="${TIMEZONE}"
PRIMARY_LOCALE="${PRIMARY_LOCALE}"
LANG_LOCALE="${LANG_LOCALE}"
KEYMAP="${KEYMAP}"
HOSTNAME="${HOSTNAME}"
USERNAME="${USERNAME}"
LUKS_UUID="${LUKS_UUID}"
LIMINE_DIR="${LIMINE_DIR}"
LIMINE_EFI_PATH="${LIMINE_EFI_PATH}"
DISK="${DISK}"
CREATE_SWAP="${CREATE_SWAP}"
SWAP_SIZE="${SWAP_SIZE:-}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RESET='\033[0m'
info()    { echo -e "\${CYAN}[INFO]\${RESET}  \$*"; }
success() { echo -e "\${GREEN}[OK]\${RESET}    \$*"; }
warn()    { echo -e "\${YELLOW}[WARN]\${RESET}  \$*"; }

retry() {
    until "\$@"; do
        read -rp "That did not work. Try again? [y/N]: " ans
        [[ "\${ans,,}" == "y" ]] || exit 1
    done
}

# Timezone & clock
ln -sf "/usr/share/zoneinfo/\${TIMEZONE}" /etc/localtime
hwclock --systohc
success "Timezone set to \$TIMEZONE"

# Locale
echo -e "\${PRIMARY_LOCALE} UTF-8\n\${LANG_LOCALE} UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=\${LANG_LOCALE}" > /etc/locale.conf
echo "KEYMAP=\${KEYMAP}" > /etc/vconsole.conf
success "Locale configured."

# Hostname
echo "\${HOSTNAME}" > /etc/hostname
success "Hostname set to \$HOSTNAME"

# Root password
echo ""
echo "Set the ROOT password:"
retry passwd

# Create user
useradd -mg wheel "\${USERNAME}"
echo ""
echo "Set password for \${USERNAME}:"
retry passwd "\${USERNAME}"

# sudoers
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers
success "sudo configured for wheel group."

# mkinitcpio
cat > /etc/mkinitcpio.conf << 'MKINIT'
MODULES=(btrfs)
BINARIES=(/usr/bin/btrfs)
FILES=()
HOOKS=(base udev autodetect microcode modconf kms keyboard keymap block encrypt filesystems resume fsck)
MKINIT
mkinitcpio -P
success "initramfs generated."

# Limine
mkdir -p "/boot/\${LIMINE_DIR}"
cp /usr/share/limine/BOOTX64.EFI "/boot/\${LIMINE_DIR}/"

efibootmgr --create --disk "/dev/\${DISK}" --part 1 \
    --label "Arch Linux Limine" \
    --loader "\${LIMINE_EFI_PATH}" --unicode
success "Limine EFI entry created."

# Kernel cmdline, also read by limine-mkinitcpio-hook when it generates entries
CMDLINE="cryptdevice=UUID=\${LUKS_UUID}:root:allow-discards root=/dev/mapper/root rw rootflags=subvol=@ rootfstype=btrfs"
mkdir -p /etc/kernel
echo "\${CMDLINE}" > /etc/kernel/cmdline

# Limine config. Keep it at the ESP root: the limine-* tools only manage that
# file, and a limine.conf next to the EFI binary would take precedence over it.
# The machine-id and the //linux sub-entry let the tools update it in place.
systemd-machine-id-setup
MACHINE_ID=\$(cat /etc/machine-id)
LIMINE_CONF="/boot/limine.conf"
cat > "\${LIMINE_CONF}" << LIMCONF
timeout: 3
default_entry: 2

/+Arch Linux
    comment: machine-id=\${MACHINE_ID}

    //linux
        protocol: linux
        path: boot():/vmlinuz-linux
        cmdline: \${CMDLINE}
        module_path: boot():/initramfs-linux.img
LIMCONF
success "limine.conf written to \${LIMINE_CONF}"

# Pacman hook for Limine
mkdir -p /etc/pacman.d/hooks
cat > /etc/pacman.d/hooks/99-limine.hook << HOOK
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = limine

[Action]
Description = Deploying Limine after upgrade...
When = PostTransaction
Exec = /usr/bin/cp /usr/share/limine/BOOTX64.EFI /boot/\${LIMINE_DIR}/
HOOK
success "Limine pacman hook created."

# Swap
if [[ "\${CREATE_SWAP}" == "true" ]]; then
    btrfs subvolume create /swap
    btrfs filesystem mkswapfile --size "\${SWAP_SIZE}" --uuid clear /swap/swapfile
    # Not activated here: active swap would block unmounting /mnt. fstab does it.
    echo "/swap/swapfile none swap defaults,pri=0 0 0" >> /etc/fstab

    # Compute physical offset required for BTRFS swapfile resume.
    # btrfs inspect-internal map-swapfile returns the physical block offset
    # that the kernel needs in resume_offset= (not the file offset from filefrag).
    RESUME_OFFSET=\$(btrfs inspect-internal map-swapfile -r /swap/swapfile 2>/dev/null | head -1 || true)
    if [[ -z "\${RESUME_OFFSET}" ]]; then
        warn "Could not compute swap offset — hibernation cmdline NOT updated."
        warn "After boot, run: btrfs inspect-internal map-swapfile -r /swap/swapfile"
        warn "Then add resume=/dev/mapper/root resume_offset=<value> to limine.conf manually."
    else
        # Add resume parameters to both copies of the kernel cmdline
        sed -i "s|rootfstype=btrfs|& resume=/dev/mapper/root resume_offset=\${RESUME_OFFSET}|" "\${LIMINE_CONF}" /etc/kernel/cmdline
        success "Hibernation: resume=/dev/mapper/root resume_offset=\${RESUME_OFFSET} added to limine.conf"
    fi

    mkinitcpio -P   # Rebuild with resume hook active
    success "Swapfile created at /swap/swapfile (\${SWAP_SIZE})"
fi

# Use iwd for Wi-Fi. NetworkManager starts it, so iwd.service is not enabled below.
mkdir -p /etc/NetworkManager/conf.d
printf '[device]\nwifi.backend=iwd\n' > /etc/NetworkManager/conf.d/wifi_backend.conf
success "NetworkManager set to use iwd."

# Enable Services
SERVICES=(NetworkManager systemd-resolved bluetooth cups avahi-daemon
          firewalld acpid reflector.timer)
for svc in "\${SERVICES[@]}"; do
    if systemctl enable "\${svc}"; then
        echo "  enabled \${svc}"
    else
        warn "Could not enable \${svc}."
    fi
done
success "Service setup finished."

echo ""
echo -e "\${GREEN}Chroot configuration complete.\${RESET}"
CHROOT_EOF

chmod +x /mnt/root/chroot-setup.sh
info "Running configuration inside chroot..."
arch-chroot /mnt /root/chroot-setup.sh
rm /mnt/root/chroot-setup.sh
trap - EXIT

section "Step 6 · Finalizing"
success "Installation complete!"
echo ""
echo "Next steps:"
echo "  1. Remove the USB/ISO."
echo "  2. Reboot, unlock your disk and log in."
echo ""
confirm "Unmount and reboot now?" && {
    umount -R /mnt
    cryptsetup close root
    reboot
}
