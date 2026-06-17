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

skip_confirm() {
    read -rp "$(echo -e "${YELLOW}$* [Y/n]: ${RESET}")" ans
    [[ "${ans,,}" != "n" ]]
}

# Must not run as root
[[ "$EUID" -ne 0 ]] || error "Run this script as your regular user (not root)."

section "Arch Linux Post-Install"

section "7.1 · Install Yay (AUR Helper)"
if command -v yay &>/dev/null; then
    success "Yay is already installed, skipping."
else
    if skip_confirm "Install Yay?"; then
        sudo pacman -S --needed --noconfirm git base-devel
        TMPDIR=$(mktemp -d)
        git clone https://aur.archlinux.org/yay.git "$TMPDIR/yay"
        (cd "$TMPDIR/yay" && makepkg -si --noconfirm)
        rm -rf "$TMPDIR"
        success "Yay installed."
    fi
fi

section "7.2 · TRIM Support"
if skip_confirm "Check and enable TRIM?"; then
    DISC_GRAN=$(lsblk --discard -o DISC-GRAN | grep -v DISC-GRAN | grep -v '0B' | head -1 || true)
    if [[ -n "$DISC_GRAN" ]]; then
        sudo systemctl enable --now fstrim.timer
        success "TRIM enabled via fstrim.timer."
    else
        warn "No TRIM-capable disks detected. Skipping."
    fi
fi

section "7.3 · Limine Pacman Hook"
HOOK_PATH="/etc/pacman.d/hooks/99-limine.hook"
if [[ -f "$HOOK_PATH" ]]; then
    success "Limine hook already exists at $HOOK_PATH, skipping."
else
    warn "Limine hook not found (expected if you ran the installer script — it creates it automatically)."
    if confirm "Create it now?"; then
        echo "Limine EFI placement:"
        echo "  1) Standard  — /boot/EFI/limine/"
        echo "  2) Fallback  — /boot/EFI/BOOT/"
        read -rp "$(echo -e "${CYAN}Choice [1/2]: ${RESET}")" LHOOK
        if [[ "$LHOOK" == "2" ]]; then
            LIMINE_HOOK_DEST="/boot/EFI/BOOT/"
        else
            LIMINE_HOOK_DEST="/boot/EFI/limine/"
        fi
        sudo mkdir -p /etc/pacman.d/hooks
        sudo tee "$HOOK_PATH" >/dev/null <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = limine

[Action]
Description = Deploying Limine after upgrade...
When = PostTransaction
Exec = /usr/bin/cp /usr/share/limine/BOOTX64.EFI ${LIMINE_HOOK_DEST}
EOF
        success "Limine hook created."
    fi
fi

section "7.4 · Swap and Hibernation"
if [[ -f /swap/swapfile ]]; then
    success "Swapfile already exists at /swap/swapfile, skipping."
elif confirm "Create a swapfile for hibernation?"; then
    read -rp "$(echo -e "${CYAN}Swapfile size (e.g. 16g, 32g): ${RESET}")" SWAP_SIZE
    sudo btrfs subvolume create /swap
    sudo btrfs filesystem mkswapfile --size "$SWAP_SIZE" --uuid clear /swap/swapfile
    sudo swapon -p 0 /swap/swapfile
    echo "/swap/swapfile none swap defaults,pri=0 0 0" | sudo tee -a /etc/fstab
    sudo mkinitcpio -P

    # Compute physical offset for BTRFS swapfile resume.
    RESUME_OFFSET=$(sudo btrfs inspect-internal map-swapfile -r /swap/swapfile 2>/dev/null | head -1)
    if [[ -n "$RESUME_OFFSET" ]]; then
        # Find limine.conf and patch every cmdline entry
        LIMINE_CONF=""
        for f in /boot/EFI/limine/limine.conf /boot/EFI/BOOT/limine.conf /boot/limine.conf; do
            [[ -f "$f" ]] && {
                LIMINE_CONF="$f"
                break
            }
        done
        if [[ -n "$LIMINE_CONF" ]]; then
            sudo sed -i "s|\(cmdline:.*rootfstype=btrfs\)|\1 resume=/dev/mapper/root resume_offset=${RESUME_OFFSET}|" "$LIMINE_CONF"
            success "Hibernation: resume=/dev/mapper/root resume_offset=${RESUME_OFFSET} written to $LIMINE_CONF"
        else
            warn "limine.conf not found. Add manually to cmdline:"
            warn "  resume=/dev/mapper/root resume_offset=${RESUME_OFFSET}"
        fi
    else
        warn "Could not compute swap offset automatically."
        warn "Run: sudo btrfs inspect-internal map-swapfile -r /swap/swapfile"
        warn "Then add resume=/dev/mapper/root resume_offset=<value> to your limine.conf cmdline."
    fi

    success "Swapfile created ($SWAP_SIZE)."
fi

section "7.5 · Snapper (BTRFS Snapshots)"
if skip_confirm "Install and configure Snapper?"; then
    sudo pacman -Syu --noconfirm snapper
    yay -S --noconfirm limine-snapper-sync limine-mkinitcpio-hook

    # Create configs (ignore error if already exists)
    sudo snapper -c root create-config / 2>/dev/null || warn "root config already exists."
    sudo snapper -c home create-config /home 2>/dev/null || warn "home config already exists."

    # Tune limits — patterns replace the whole line regardless of current value,
    # so they survive Snapper config template changes across versions.
    for cfg in root home; do
        sudo sed -i 's/^TIMELINE_CREATE=.*/TIMELINE_CREATE="no"/' /etc/snapper/configs/"$cfg"
        sudo sed -i 's/^NUMBER_LIMIT=.*/NUMBER_LIMIT="5"/' /etc/snapper/configs/"$cfg"
        sudo sed -i 's/^NUMBER_LIMIT_IMPORTANT=.*/NUMBER_LIMIT_IMPORTANT="5"/' /etc/snapper/configs/"$cfg"
    done

    # Limine entry tool config
    sudo cp /etc/limine-entry-tool.conf /etc/default/limine 2>/dev/null ||
        warn "/etc/limine-entry-tool.conf not found — skipping copy."

    # Set ROOT_SNAPSHOTS_PATH automatically rather than leaving it as a manual TODO.
    if [[ -f /etc/default/limine ]]; then
        sudo sed -i 's|^ROOT_SNAPSHOTS_PATH=.*|ROOT_SNAPSHOTS_PATH="/@snapshots"|' /etc/default/limine
        # If the key doesn't exist yet, append it.
        grep -q '^ROOT_SNAPSHOTS_PATH=' /etc/default/limine ||
            echo 'ROOT_SNAPSHOTS_PATH="/@snapshots"' | sudo tee -a /etc/default/limine >/dev/null
        success "ROOT_SNAPSHOTS_PATH set to /@snapshots in /etc/default/limine"
    else
        warn "/etc/default/limine not found — skipping ROOT_SNAPSHOTS_PATH."
    fi

    # Add //Snapshots to limine.conf if not already present
    LIMINE_CONF=""
    for f in /boot/EFI/limine/limine.conf /boot/EFI/BOOT/limine.conf /boot/limine.conf; do
        [[ -f "$f" ]] && {
            LIMINE_CONF="$f"
            break
        }
    done

    if [[ -n "$LIMINE_CONF" ]]; then
        if ! grep -q '//Snapshots' "$LIMINE_CONF"; then
            # Append //Snapshots after the last cmdline line
            sudo sed -i '/^\s*cmdline:.*rootfstype=btrfs/a \\n  \/\/Snapshots' "$LIMINE_CONF"
            success "//Snapshots entry added to $LIMINE_CONF"
        else
            success "//Snapshots already present in $LIMINE_CONF"
        fi
    else
        warn "limine.conf not found — add '//Snapshots' manually after your last cmdline entry."
    fi

    sudo limine-snapper-sync &&
        sudo systemctl enable --now limine-snapper-sync.service &&
        success "limine-snapper-sync enabled." ||
        warn "limine-snapper-sync encountered an error — check config and retry."

    echo ""
    info "Useful Snapper commands:"
    echo "  limine-snapper-list    — list snapshots"
    echo "  limine-snapper-sync    — sync snapshots to Limine"
    echo "  limine-snapper-info    — snapshot details"
    echo "  limine-snapper-restore — restore from a snapshot"
    echo "  limine-snapper-remove  — remove a snapshot"
fi

section "7.6 · Automatic Firmware Upgrades"
if skip_confirm "Install fwupd and check for firmware updates?"; then
    sudo pacman -Syu --noconfirm fwupd
    fwupdmgr get-devices
    fwupdmgr refresh || warn "Refresh failed (may be normal on first run)."
    fwupdmgr get-updates || warn "No updates found (or metadata not ready yet)."
    if confirm "Apply firmware updates now?"; then
        fwupdmgr update
    fi
    sudo systemctl enable --now fwupd-refresh.timer
    success "fwupd configured."
fi

section "7.7 · Hyprland Desktop"
if skip_confirm "Install Hyprland and desktop packages?"; then
    sudo pacman -S --noconfirm \
        hyprland hyprlang hyprpaper \
        hyprlock hypridle hyprpolkitagent \
        hyprshot kitty waybar swaync \
        thunar thunar-volman gvfs ttf-jetbrains-mono-nerd \
        zip unzip unrar tumbler xdg-user-dirs xdg-desktop-portal-hyprland \
        ripgrep pavucontrol npm python nodejs tree-sitter-cli \
        libreoffice-fresh firefox btop gdu

    if command -v yay &>/dev/null; then
        yay -S --noconfirm walker elephant elephant-desktopapplications
        success "Walker and Elephant installed from AUR."
    else
        warn "Yay not found — skipping Walker and Elephant (AUR packages)."
    fi

    success "Hyprland packages installed."
    info "New to Hyprland? Start here: https://wiki.hypr.land/Getting-Started/Master-Tutorial/"
fi

section "8 · Quality of Life"
if skip_confirm "Install nwg-look for GTK dark theme (Adwaita-dark)?"; then
    sudo pacman -S --noconfirm nwg-look
    success "nwg-look installed. Run 'nwg-look' and select Adwaita-dark."
fi

section "Post-Install Complete"
echo -e "${GREEN}Everything is set up. A few reminders:${RESET}"
echo ""
echo "  • Run 'nwg-look' to apply Adwaita-dark GTK theme"
echo "  • Start Hyprland with: start-hyprland"
echo "  • Refer to https://wiki.hypr.land for Hyprland configuration"
echo ""
success "Enjoy your Arch Linux system!"
