#!/bin/bash
# =============================================================================
#  Arch Linux - Script d'installation automatisé
#  Stack : LUKS + LVM + ext4 + Sway (Wayland) + Waybar + Foot + Firefox + Vim
# =============================================================================
set -euo pipefail

# ─────────────────────────────────────────────
#  COULEURS & HELPERS
# ─────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET} $*"; }
success() { echo -e "${GREEN}[OK]${RESET}   $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET} $*"; }
error()   { echo -e "${RED}[ERR]${RESET}  $*"; exit 1; }
step()    { echo -e "\n${BOLD}═══ $* ═══${RESET}"; }

# ─────────────────────────────────────────────
#  CONFIGURATION — À MODIFIER AVANT LANCEMENT
# ─────────────────────────────────────────────
DISK=""                     # ex: /dev/sda ou /dev/nvme0n1  (laissé vide = détection auto)
HOSTNAME="archlinux"
TIMEZONE="Europe/Paris"
LOCALE="fr_FR.UTF-8"
KEYMAP="fr"                 # Disposition clavier console
USERNAME=""                 # Laissé vide = demandé à l'exécution
LUKS_LABEL="cryptlvm"
VG_NAME="vg0"
SWAP_SIZE="4G"              # Mettre "0" pour désactiver le swap
ROOT_SIZE="100%FREE"        # Tout l'espace restant pour /

# Packages supplémentaires
EXTRA_PACKAGES="firefox waybar foot vim swaybg"

# Fond d'écran — laisser vide pour désactiver
WALLPAPER_URL=""             # ex: https://example.com/wallpaper.jpg
WALLPAPER_PATH="/home/${USERNAME:-user}/.config/sway/wallpaper.jpg"  # destination

# ─────────────────────────────────────────────
#  VÉRIFICATIONS PRÉLIMINAIRES
# ─────────────────────────────────────────────
check_requirements() {
    step "Vérifications préliminaires"

    # Mode UEFI ?
    [[ -d /sys/firmware/efi/efivars ]] || error "Mode UEFI non détecté. Ce script requiert UEFI."
    success "Mode UEFI confirmé"

    # Connexion internet ?
    ping -c 1 archlinux.org &>/dev/null || error "Pas de connexion internet."
    success "Connexion internet OK"

    # Synchronisation de l'heure
    timedatectl set-ntp true
    success "NTP activé"
}

# ─────────────────────────────────────────────
#  SÉLECTION DU DISQUE
# ─────────────────────────────────────────────
select_disk() {
    step "Sélection du disque"

    if [[ -z "$DISK" ]]; then
        echo ""
        info "Disques disponibles :"
        lsblk -d -o NAME,SIZE,MODEL | grep -v "loop\|sr"
        echo ""
        read -rp "Entrez le disque cible (ex: /dev/sda) : " DISK
    fi

    [[ -b "$DISK" ]] || error "Disque '$DISK' introuvable."

    echo ""
    warn "⚠️  ATTENTION : le disque $DISK va être EFFACÉ COMPLÈTEMENT !"
    warn "Contenu actuel :"
    lsblk "$DISK"
    echo ""
    read -rp "Confirmer l'effacement de $DISK ? [oui/NON] : " CONFIRM
    [[ "$CONFIRM" == "oui" ]] || error "Installation annulée par l'utilisateur."

    # Détermine le préfixe de partition (nvme → p1/p2, sda → 1/2)
    if [[ "$DISK" == *"nvme"* ]]; then
        PART_PREFIX="${DISK}p"
    else
        PART_PREFIX="${DISK}"
    fi

    PART_EFI="${PART_PREFIX}1"
    PART_BOOT="${PART_PREFIX}2"
    PART_LVM="${PART_PREFIX}3"
}

# ─────────────────────────────────────────────
#  SAISIE DES INFORMATIONS UTILISATEUR
# ─────────────────────────────────────────────
get_user_info() {
    step "Informations utilisateur"

    if [[ -z "$USERNAME" ]]; then
        read -rp "Nom d'utilisateur : " USERNAME
        [[ -n "$USERNAME" ]] || error "Le nom d'utilisateur ne peut pas être vide."
    fi

    echo ""
    info "Mot de passe pour root :"
    read -rs ROOT_PASS; echo ""
    read -rs -p "Confirmer : " ROOT_PASS2; echo ""
    [[ "$ROOT_PASS" == "$ROOT_PASS2" ]] || error "Les mots de passe root ne correspondent pas."

    echo ""
    info "Mot de passe pour $USERNAME :"
    read -rs USER_PASS; echo ""
    read -rs -p "Confirmer : " USER_PASS2; echo ""
    [[ "$USER_PASS" == "$USER_PASS2" ]] || error "Les mots de passe utilisateur ne correspondent pas."

    echo ""
    info "Passphrase LUKS (chiffrement disque) :"
    read -rs LUKS_PASS; echo ""
    read -rs -p "Confirmer : " LUKS_PASS2; echo ""
    [[ "$LUKS_PASS" == "$LUKS_PASS2" ]] || error "Les passphrases LUKS ne correspondent pas."

    success "Informations saisies"
}

# ─────────────────────────────────────────────
#  PARTITIONNEMENT
# ─────────────────────────────────────────────
partition_disk() {
    step "Partitionnement du disque"

    # Efface les signatures existantes
    wipefs -af "$DISK"
    sgdisk --zap-all "$DISK"

    # Table GPT avec 3 partitions :
    #   1 → EFI  (512 MiB)
    #   2 → /boot (1 GiB, non chiffrée pour GRUB)
    #   3 → LUKS (reste du disque)
    sgdisk -n 1:0:+512MiB  -t 1:ef00 -c 1:"EFI"   "$DISK"
    sgdisk -n 2:0:+1GiB    -t 2:8300 -c 2:"boot"  "$DISK"
    sgdisk -n 3:0:0        -t 3:8e00 -c 3:"LVM"   "$DISK"

    partprobe "$DISK"
    sleep 2
    success "Partitions créées"
}

# ─────────────────────────────────────────────
#  CHIFFREMENT LUKS
# ─────────────────────────────────────────────
setup_luks() {
    step "Configuration LUKS"

    echo -n "$LUKS_PASS" | cryptsetup luksFormat \
        --type luks2 \
        --cipher aes-xts-plain64 \
        --key-size 512 \
        --hash sha256 \
        --iter-time 2000 \
        "$PART_LVM" -

    echo -n "$LUKS_PASS" | cryptsetup open "$PART_LVM" "$LUKS_LABEL" -
    success "LUKS ouvert sur /dev/mapper/$LUKS_LABEL"
}

# ─────────────────────────────────────────────
#  LVM
# ─────────────────────────────────────────────
setup_lvm() {
    step "Configuration LVM"

    pvcreate /dev/mapper/"$LUKS_LABEL"
    vgcreate "$VG_NAME" /dev/mapper/"$LUKS_LABEL"

    if [[ "$SWAP_SIZE" != "0" ]]; then
        lvcreate -L "$SWAP_SIZE" "$VG_NAME" -n swap
        success "LV swap créé ($SWAP_SIZE)"
    fi

    lvcreate -l 100%FREE "$VG_NAME" -n root
    success "LV root créé (espace restant)"
}

# ─────────────────────────────────────────────
#  FORMATAGE & MONTAGE
# ─────────────────────────────────────────────
format_and_mount() {
    step "Formatage et montage"

    mkfs.fat -F32 -n EFI   "$PART_EFI"
    mkfs.ext4 -L boot      "$PART_BOOT"
    mkfs.ext4 -L root      /dev/"$VG_NAME"/root

    if [[ "$SWAP_SIZE" != "0" ]]; then
        mkswap -L swap /dev/"$VG_NAME"/swap
        swapon /dev/"$VG_NAME"/swap
    fi

    mount /dev/"$VG_NAME"/root /mnt
    mkdir -p /mnt/boot
    mount "$PART_BOOT" /mnt/boot
    mkdir -p /mnt/boot/efi
    mount "$PART_EFI" /mnt/boot/efi

    success "Partitions montées"
}

# ─────────────────────────────────────────────
#  INSTALLATION DE BASE
# ─────────────────────────────────────────────
install_base() {
    step "Installation du système de base"

    pacstrap -K /mnt \
        base base-devel linux linux-firmware linux-headers \
        lvm2 cryptsetup \
        networkmanager \
        grub efibootmgr \
        $EXTRA_PACKAGES

    success "Système de base installé"
}

# ─────────────────────────────────────────────
#  GÉNÉRATION DU FSTAB
# ─────────────────────────────────────────────
generate_fstab() {
    step "Génération du fstab"
    genfstab -U /mnt >> /mnt/etc/fstab
    success "fstab généré"
}

# ─────────────────────────────────────────────
#  CONFIGURATION DANS LE CHROOT
# ─────────────────────────────────────────────
configure_system() {
    step "Configuration du système (chroot)"

    # UUID de la partition LUKS pour GRUB
    LUKS_UUID=$(blkid -s UUID -o value "$PART_LVM")

    arch-chroot /mnt /bin/bash <<CHROOT
set -euo pipefail

# ── Heure & locale ──────────────────────────
ln -sf /usr/share/zoneinfo/${TIMEZONE} /etc/localtime
hwclock --systohc

sed -i "s/#${LOCALE} UTF-8/${LOCALE} UTF-8/" /etc/locale.gen
locale-gen
echo "LANG=${LOCALE}" > /etc/locale.conf
echo "KEYMAP=${KEYMAP}" > /etc/vconsole.conf

# ── Hostname ─────────────────────────────────
echo "${HOSTNAME}" > /etc/hostname
cat >> /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

# ── Mkinitcpio (hooks LUKS + LVM) ────────────
sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block encrypt lvm2 filesystems fsck)/' /etc/mkinitcpio.conf
mkinitcpio -P

# ── GRUB avec LUKS ───────────────────────────
sed -i 's|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX="cryptdevice=UUID=${LUKS_UUID}:${LUKS_LABEL} root=/dev/${VG_NAME}/root rw quiet loglevel=3"|' /etc/default/grub
sed -i 's/#GRUB_ENABLE_CRYPTODISK=y/GRUB_ENABLE_CRYPTODISK=y/' /etc/default/grub

grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB
grub-mkconfig -o /boot/grub/grub.cfg

# ── Utilisateurs ─────────────────────────────
echo "root:${ROOT_PASS}" | chpasswd
useradd -m -G wheel,video,input,audio -s /bin/bash "${USERNAME}"
echo "${USERNAME}:${USER_PASS}" | chpasswd
sed -i 's/# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# ── Services ─────────────────────────────────
systemctl enable NetworkManager

# ── Config Sway minimale ─────────────────────
mkdir -p /home/${USERNAME}/.config/sway
cp /etc/sway/config /home/${USERNAME}/.config/sway/config 2>/dev/null || \
    curl -sL https://raw.githubusercontent.com/swaywm/sway/master/config.in \
    -o /home/${USERNAME}/.config/sway/config 2>/dev/null || true

# Modification : terminal par défaut → foot, launcher → wofi
if [[ -f /home/${USERNAME}/.config/sway/config ]]; then
    sed -i 's/set \$term .*/set \$term foot/' /home/${USERNAME}/.config/sway/config
    sed -i 's/set \$menu .*/set \$menu wofi --show run/' /home/${USERNAME}/.config/sway/config
fi

# Fond d'écran — téléchargement
WALLPAPER_DEST="/home/${USERNAME}/.config/sway/wallpaper.jpg"
if [[ -n "${WALLPAPER_URL}" ]]; then
    curl -sL "${WALLPAPER_URL}" -o "${WALLPAPER_DEST}" \
        && echo "Fond d'écran téléchargé : ${WALLPAPER_DEST}" \
        || echo "Impossible de télécharger le fond d'écran (URL invalide ?)"
fi

# Autostart dans la config Sway
if [[ -f /home/${USERNAME}/.config/sway/config ]]; then
    {
        echo ""
        echo "# Autostart"
        echo "exec waybar"
        if [[ -n "${WALLPAPER_URL}" ]]; then
            echo "exec swaybg -m fill -i ~/.config/sway/wallpaper.jpg"
        fi
    } >> /home/${USERNAME}/.config/sway/config
fi

# Variables d'environnement Wayland
cat >> /home/${USERNAME}/.bashrc <<'ENVEOF'
# Wayland
export XDG_SESSION_TYPE=wayland
export MOZ_ENABLE_WAYLAND=1       # Firefox Wayland
export QT_QPA_PLATFORM=wayland
ENVEOF

chown -R ${USERNAME}:${USERNAME} /home/${USERNAME}/.config /home/${USERNAME}/.bashrc

CHROOT

    success "Système configuré"
}

# ─────────────────────────────────────────────
#  FINALISATION
# ─────────────────────────────────────────────
finalize() {
    step "Finalisation"

    umount -R /mnt
    cryptsetup close "$LUKS_LABEL"

    echo ""
    echo -e "${GREEN}╔══════════════════════════════════════════╗${RESET}"
    echo -e "${GREEN}║  Installation terminée avec succès ! 🎉  ║${RESET}"
    echo -e "${GREEN}╚══════════════════════════════════════════╝${RESET}"
    echo ""
    info "Tu peux maintenant retirer le support d'installation et redémarrer."
    info "Après le boot : lance Sway depuis le TTY avec la commande  ${BOLD}sway${RESET}"
    echo ""
    read -rp "Redémarrer maintenant ? [oui/NON] : " REBOOT
    [[ "$REBOOT" == "oui" ]] && reboot
}

# ─────────────────────────────────────────────
#  POINT D'ENTRÉE
# ─────────────────────────────────────────────
main() {
    clear
    echo -e "${BOLD}"
    echo "  ╔═══════════════════════════════════════════╗"
    echo "  ║   Arch Linux Installer — Sway / LUKS+LVM  ║"
    echo "  ╚═══════════════════════════════════════════╝"
    echo -e "${RESET}"

    check_requirements
    get_user_info
    select_disk
    partition_disk
    setup_luks
    setup_lvm
    format_and_mount
    install_base
    generate_fstab
    configure_system
    finalize
}

main "$@"
