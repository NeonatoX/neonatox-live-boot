#!/bin/sh
# init-embedded.sh — embedded profile: red, SSH, shell y tools de fs (base netinstall)
PROFILE_NAME="embedded"
PROFILE_REQUIRES="bash dropbear dropbearkey wpa_supplicant wpa_cli wpa_passphrase zstd btrfs mkfs.btrfs mkfs.ext4 fsck.ext4"
PROFILE_TITLE="NEONATOX EMBEDDED - SYSROOT"

. /lib/init-common-net.sh

show_guide() {
    echo ""
    echo -e "${BLUE}════════════════════════════════════════════${NC}"
    echo -e "${GREEN}   NEONATOX EMBEDDED - QUICK GUIDE${NC}"
    echo -e "${BLUE}════════════════════════════════════════════${NC}"
    echo ""
    echo " Este esqueleto es una BASE arrancable sin kernel:"
    echo "   - red (DHCP), SSH (dropbear), shell y tools de fs"
    echo "   - añade TU kernel y módulos sobre esta sysroot"
    echo "   - sustituye /init por tu propio PID 1 / servicios"
    echo ""
    echo -e " ${YELLOW}Docs:${NC} https://github.com/cargabsj175/neonatox-live-boot"
    echo ""
}
