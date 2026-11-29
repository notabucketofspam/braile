#!/usr/bin/sh
set -e

cleanup() {
    exit_code=$?
    if [ "$exit_code" -ne 0 ]; then
        echo "Error: Installation failed (exit code $exit_code). Cleaning up..." >&2
        umount -R /mnt 2>/dev/null || true
    fi
}
trap cleanup EXIT

BOOT_MODE="uefi"
PART_TABLE="gpt"
USE_QEMU=0
ROOT_PASS=""
USER_PASS=""
HOSTNAME="archbtw"
USERNAME="opc"

usage() {
    echo "Usage: $0 -r <root_password> -p <user_password> [-H <hostname>] [-u <username>] [-m uefi|bios] [-t gpt|mbr] [-q]"
    echo "  -r  Root password (required)"
    echo "  -p  User password (required)"
    echo "  -H  Hostname (default: archbtw)"
    echo "  -u  Username (default: opc)"
    echo "  -m  Boot mode: 'uefi' (default) or 'bios'"
    echo "  -t  Partition table: 'gpt' (default) or 'mbr' (bios only)"
    echo "  -q  Install and enable qemu-guest-agent (omit for bare-metal)"
    echo "  -h  Show this help message"
    exit 1
}

while getopts "r:p:H:u:m:t:qh" opt; do
    case "$opt" in
        r) ROOT_PASS="$OPTARG" ;;
        p) USER_PASS="$OPTARG" ;;
        H) HOSTNAME="$OPTARG" ;;
        u) USERNAME="$OPTARG" ;;
        m) BOOT_MODE="$OPTARG" ;;
        t) PART_TABLE="$OPTARG" ;;
        q) USE_QEMU=1 ;;
        h|*) usage ;;
    esac
done
shift $((OPTIND - 1))

if [ -z "$ROOT_PASS" ] || [ -z "$USER_PASS" ]; then
    echo "Error: Both -r (root password) and -p (user password) are required."
    usage
fi

case "$BOOT_MODE" in
    uefi|bios) ;;
    *)
        echo "Error: Invalid boot mode '$BOOT_MODE'. Use 'uefi' or 'bios'."
        exit 1
        ;;
esac

case "$PART_TABLE" in
    gpt|mbr) ;;
    *)
        echo "Error: Invalid partition table '$PART_TABLE'. Use 'gpt' or 'mbr'."
        exit 1
        ;;
esac

if [ "$BOOT_MODE" = "uefi" ] && [ "$PART_TABLE" = "mbr" ]; then
    echo "Error: UEFI boot mode requires a GPT partition table."
    exit 1
fi

timedatectl set-ntp true
pacman -Sy --noconfirm archlinux-keyring

wipefs -a /dev/sda

if [ "$BOOT_MODE" = "uefi" ]; then
    # UEFI + GPT: 512M EFI System Partition (ef00) + root (8300)
    printf "n\n\n\n+512M\nef00\nn\n\n\n\n8300\nw\ny\n" | gdisk /dev/sda
    mkfs.fat -F32 /dev/sda1
    mkfs.ext4 -F /dev/sda2
    mount /dev/sda2 /mnt
    mount --mkdir /dev/sda1 /mnt/boot
elif [ "$PART_TABLE" = "gpt" ]; then
    # BIOS + GPT: 1M BIOS boot partition (ef02) + root (8300)
    printf "n\n\n\n+1M\nef02\nn\n\n\n\n8300\nw\ny\n" | gdisk /dev/sda
    mkfs.ext4 -F /dev/sda2
    mount /dev/sda2 /mnt
else
    # BIOS + MBR: single bootable Linux partition
    printf "label: dos\n,,83,*\n" | sfdisk /dev/sda
    mkfs.ext4 -F /dev/sda1
    mount /dev/sda1 /mnt
fi

PKGS="base linux linux-firmware sudo vim nano networkmanager openssh grub tmux"
[ "$BOOT_MODE" = "uefi" ] && PKGS="$PKGS efibootmgr"
[ "$USE_QEMU" -eq 1 ] && PKGS="$PKGS qemu-guest-agent"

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

if [ "$BOOT_MODE" = "uefi" ]; then
    grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable
else
    grub-install --target=i386-pc /dev/sda
fi
grub-mkconfig -o /boot/grub/grub.cfg

cat << "EOF" > /etc/ssh/sshd_config.d/10-hardening.conf
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
EOF
' _ "$ROOT_PASS" "$USER_PASS" "$HOSTNAME" "$USERNAME" "$BOOT_MODE" "$USE_QEMU"

umount -R /mnt && poweroff
