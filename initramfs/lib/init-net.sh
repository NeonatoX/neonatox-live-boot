# init-net.sh — netinstall profile: DHCP, WiFi, NTP, Dropbear
PROFILE_NAME="netinstall"
PROFILE_REQUIRES="bash dropbear dropbearkey wpa_supplicant wpa_cli wpa_passphrase zstd btrfs mkfs.btrfs mkfs.ext4 fsck.ext4"
PROFILE_TITLE="NET INSTALL - NEONATOX LIVE BOOT"

. /lib/init-common-net.sh

show_guide() {
    echo ""
    echo -e "${BLUE}════════════════════════════════════════════${NC}"
    echo -e "${GREEN}   NEONATOX NET INSTALL - QUICK GUIDE${NC}"
    echo -e "${BLUE}════════════════════════════════════════════${NC}"
    echo ""
    echo " 1. Prepare target disk:"
    echo "      fdisk /dev/sda            (partition)"
    echo "      mkfs.ext4 /dev/sda1       (format)"
    echo "      mount /dev/sda1 /mnt      (mount)"
    echo " 2. Run base installer:"
    echo "      neonatox-bootstrap -L /mnt core"
    echo " 3. (Optional) Install desktop:"
    echo "      neonatox-bootstrap -L /mnt -p mypassword xfce"
    echo ""
    echo -e " ${YELLOW}Docs:${NC} https://github.com/cargabsj175/neonatox-bootstrap"
    echo ""
    echo -e "${YELLOW}[INFO]${NC} WiFi: only ath5k/ath9k without firmware included"
    echo -e "${YELLOW}[INFO]${NC} For other chipsets, load modules manually after install"
    echo ""
}
