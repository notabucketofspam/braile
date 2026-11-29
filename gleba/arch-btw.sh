#!/usr/bin/sh
set -e

cleanup() {
    exit_code=$?
    if [ "$exit_code" -ne 0 ]; then
        echo "Error: Installation failed (exit code $exit_code). Unmounting /mnt..." >&2
        umount -R /mnt 2>/dev/null || true
    fi
}
trap cleanup EXIT

DISK="/dev/sda"
BOOT_MODE="uefi"
PART_TABLE="gpt"
USE_QEMU=0
ROOT_PASS=""
USER_PASS=""
HOSTNAME="archbtw"
USERNAME="opc"
SSH_KEY=""

usage() {
    echo "Usage: $0 -r <root_pass> -p <user_pass> [-d <disk>] [-H <hostname>] [-u <username>] [-k <pubkey_or_file>] [-m uefi|bios] [-t gpt|mbr] [-q]"
    echo "  -r  Root password (required)"
    echo "  -p  User password (required)"
    echo "  -d  Target disk (default: /dev/sda)"
    echo "  -H  Hostname (default: archbtw)"
    echo "  -u  Username (default: opc)"
    echo "  -k  SSH public key string or path to .pub file (recommended; password SSH is disabled)"
    echo "  -m  Boot mode: 'uefi' (default) or 'bios'"
    echo "  -t  Partition table: 'gpt' (default) or 'mbr' (bios only)"
    echo "  -q  Install and enable qemu-guest-agent (omit for bare-metal)"
    echo "  -h  Show this help message"
    exit 1
}

while getopts "r:p:d:H:u:k:m:t:qh" opt; do
    case "$opt" in
        r) ROOT_PASS="$OPTARG" ;;
        p) USER_PASS="$OPTARG" ;;
        d) DISK="$OPTARG" ;;
        H) HOSTNAME="$OPTARG" ;;
        u) USERNAME="$OPTARG" ;;
        k) SSH_KEY="$OPTARG" ;;
        m) BOOT_MODE="$OPTARG" ;;
        t) PART_TABLE="$OPTARG" ;;
        q) USE_QEMU=1 ;;
        h|*) usage ;;
    esac
done
shift $((OPTIND - 1))

# Pre-flight checks
if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run as root." >&2
    exit 1
fi

prompt_pass() {
    label="$1"
    stty -echo
    printf "%s: " "$label" >&2
    IFS= read -r pass
    stty echo
    printf "\n" >&2
    printf "%s" "$pass"
}

if [ -z "$ROOT_PASS" ]; then
    ROOT_PASS="$(prompt_pass "Enter root password")"
fi

if [ -z "$USER_PASS" ]; then
    USER_PASS="$(prompt_pass "Enter password for $USERNAME")"
fi

if [ ! -b "$DISK" ]; then
    echo "Error: Target disk '$DISK' is not a valid block device." >&2
    exit 1
fi

case "$BOOT_MODE" in
    uefi|bios) ;;
    *)
        echo "Error: Invalid boot mode '$BOOT_MODE'. Use 'uefi' or 'bios'." >&2
        exit 1
        ;;
esac

case "$PART_TABLE" in
    gpt|mbr) ;;
    *)
        echo "Error: Invalid partition table '$PART_TABLE'. Use 'gpt' or 'mbr'." >&2
        exit 1
        ;;
esac

if [ "$BOOT_MODE" = "uefi" ] && [ "$PART_TABLE" = "mbr" ]; then
    echo "Error: UEFI boot mode requires a GPT partition table." >&2
    exit 1
fi

# Resolve SSH key if a file path was provided
SSH_PUBKEY=""
if [ -n "$SSH_KEY" ]; then
    if [ -f "$SSH_KEY" ]; then
        SSH_PUBKEY="$(cat "$SSH_KEY")"
    else
        SSH_PUBKEY="$SSH_KEY"
    fi
else
    echo "Warning: No SSH key (-k) provided. Password SSH is disabled, so you will need local console access to add one later." >&2
fi

# Handle NVMe/MMC/loop partition naming (e.g., nvme0n1p1 vs sda1)
case "$DISK" in
    *nvme*|*mmcblk*|*loop*) PART_PREFIX="${DISK}p" ;;
    *) PART_PREFIX="$DISK" ;;
esac

timedatectl set-ntp true
pacman -Sy --noconfirm archlinux-keyring

wipefs -a "$DISK"

if [ "$BOOT_MODE" = "uefi" ]; then
    # UEFI + GPT: 512M EFI System Partition (ef00) + root (8300)
    sgdisk -Z "$DISK"
    sgdisk -n 1:0:+512M -t 1:ef00 -n 2:0:0 -t 2:8300 "$DISK"
    partprobe "$DISK" && udevadm settle
    mkfs.fat -F32 "${PART_PREFIX}1"
    mkfs.ext4 -F "${PART_PREFIX}2"
    mount "${PART_PREFIX}2" /mnt
    mount --mkdir "${PART_PREFIX}1" /mnt/boot
elif [ "$PART_TABLE" = "gpt" ]; then
    # BIOS + GPT: 1M BIOS boot partition (ef02) + root (8300)
    sgdisk -Z "$DISK"
    sgdisk -n 1:0:+1M -t 1:ef02 -n 2:0:0 -t 2:8300 "$DISK"
    partprobe "$DISK" && udevadm settle
    mkfs.ext4 -F "${PART_PREFIX}2"
    mount "${PART_PREFIX}2" /mnt
else
    # BIOS + MBR: single bootable Linux partition
    printf "label: dos\n,,83,*\n" | sfdisk "$DISK"
    partprobe "$DISK" && udevadm settle
    mkfs.ext4 -F "${PART_PREFIX}1"
    mount "${PART_PREFIX}1" /mnt
fi

PKGS="base linux linux-firmware sudo vim nano networkmanager openssh grub tmux"
[ "$BOOT_MODE" = "uefi" ] && PKGS="$PKGS efibootmgr"
[ "$USE_QEMU" -eq 1 ] && PKGS="$PKGS qemu-guest-agent"

# Auto-detect CPU microcode on bare-metal installs
if [ "$USE_QEMU" -eq 0 ]; then
    if grep -q "AuthenticAMD" /proc/cpuinfo; then
        PKGS="$PKGS amd-ucode"
    elif grep -q "GenuineIntel" /proc/cpuinfo; then
        PKGS="$PKGS intel-ucode"
    fi
fi

# shellcheck disable=SC2086
pacstrap -K /mnt $PKGS
genfstab -U /mnt >> /mnt/etc/fstab

arch-chroot /mnt /bin/bash -c '
set -e
ROOT_PASS="$1"
USER_PASS="$2"
HOSTNAME="$3"
USERNAME="$4"
BOOT_MODE="$5"
USE_QEMU="$6"
DISK="$7"
SSH_PUBKEY="$8"

ln -sf /usr/share/zoneinfo/America/New_York /etc/localtime
hwclock --systohc
echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "$HOSTNAME" > /etc/hostname

systemctl enable NetworkManager sshd
if [ "$USE_QEMU" -eq 1 ]; then
    systemctl enable qemu-guest-agent
fi

useradd -m -G wheel -s /usr/bin/bash "$USERNAME"
printf "%s:%s\n" "root" "$ROOT_PASS" | chpasswd
printf "%s:%s\n" "$USERNAME" "$USER_PASS" | chpasswd
sed -i "s/^# %wheel ALL=(ALL:ALL) NOPASSWD: ALL/%wheel ALL=(ALL:ALL) NOPASSWD: ALL/" /etc/sudoers

if [ -n "$SSH_PUBKEY" ]; then
    mkdir -p "/home/$USERNAME/.ssh"
    printf "%s\n" "$SSH_PUBKEY" > "/home/$USERNAME/.ssh/authorized_keys"
    chmod 700 "/home/$USERNAME/.ssh"
    chmod 600 "/home/$USERNAME/.ssh/authorized_keys"
    chown -R "$USERNAME:$USERNAME" "/home/$USERNAME/.ssh"
fi

if [ "$BOOT_MODE" = "uefi" ]; then
    grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable
else
    grub-install --target=i386-pc "$DISK"
fi
grub-mkconfig -o /boot/grub/grub.cfg

cat << "EOF" > /etc/ssh/sshd_config.d/10-hardening.conf
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
EOF
' _ "$ROOT_PASS" "$USER_PASS" "$HOSTNAME" "$USERNAME" "$BOOT_MODE" "$USE_QEMU" "$DISK" "$SSH_PUBKEY"

umount -R /mnt && poweroff
