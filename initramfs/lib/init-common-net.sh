# init-common-net.sh — shared network/SSH helpers for netinstall and embedded
# profiles. Sourced by init-net.sh and init-embedded.sh.
# The caller must set PROFILE_NAME and PROFILE_REQUIRES before sourcing.

ROOT_PASS_SOURCE="neonatox"

show_ip() {
    local p iface IP FIRST_IP=""
    echo ""
    echo -e "${BLUE}═════════════════════════════════════════${NC}"
    echo -e "${GREEN}   ${PROFILE_TITLE:-NEONATOX}${NC}"
    echo -e "${BLUE}═════════════════════════════════════════${NC}"
    echo ""
    echo -e "${YELLOW}Network interfaces:${NC}"
    for p in /sys/class/net/*; do
        [ -e "$p" ] || continue
        iface="${p##*/}"
        [ "$iface" = "lo" ] && continue
        IP=$(ip -4 addr show "$iface" 2>/dev/null | grep 'inet ' | awk '{print $2}' | head -1)
        if [ -n "$IP" ]; then
            echo -e "  ${GREEN}$iface${NC}: $IP"
            [ -z "$FIRST_IP" ] && FIRST_IP="${IP%/*}"
        else
            echo -e "  ${YELLOW}$iface${NC}: no DHCP"
        fi
    done
    echo ""
    if [ -n "$FIRST_IP" ]; then
        echo -e "  ${YELLOW}SSH:${NC} ssh root@${FIRST_IP}"
    else
        echo -e "  ${YELLOW}SSH:${NC} ssh root@<guest-ip> (no DHCP lease detected)"
    fi
    echo -e "  ${YELLOW}Pass:${NC} ${ROOT_PASS_SOURCE:-neonatox}"
}

dhcp_all() {
    local p iface
    echo -e "${YELLOW}[INFO]${NC} Bringing up network (DHCP)..."
    for p in /sys/class/net/*; do
        [ -e "$p" ] || continue
        iface="${p##*/}"
        [ "$iface" = "lo" ] && continue
        # Skip WiFi (handled by wifi_config). Also skip interfaces
        # whose name starts with wl (predictable naming) or wlan
        case "$iface" in wl*|wlan*|Wi-Fi*) continue ;; esac
        ip link set "$iface" up 2>/dev/null || true
        # udhcpc -n: exit if no lease, -q: quit after lease
        udhcpc -i "$iface" -s /usr/share/udhcpc/default.script -n -q -t 3 -T 2 2>/dev/null || true
        if ip -4 addr show "$iface" | grep -q 'inet '; then
            echo -e "  ${GREEN}[OK]${NC} $iface has IP"
        else
            echo -e "  ${RED}[FAIL]${NC} $iface no DHCP lease"
        fi
    done
}

wifi_config() {
    HAS_DHCP="$(ip -4 addr | grep 'inet ' | grep -v 127.0.0.1 | head -1)"
    if [ -z "$HAS_DHCP" ] && [ -x /wifi-config.sh ]; then
        echo -e "${YELLOW}[INFO]${NC} No DHCP via cable, starting WiFi config..."
        /wifi-config.sh
    fi
}

ntp_sync() {
    HAS_IP="$(ip -4 addr | grep 'inet ' | grep -v 127.0.0.1 | head -1)"
    if [ -n "$HAS_IP" ]; then
        echo -e "${YELLOW}[INFO]${NC} Setting time via NTP..."
        ntpd -n -q -p pool.ntp.org 2>/dev/null && echo -e "${GREEN}[OK]${NC} time synced" || \
            echo -e "${YELLOW}[WARN]${NC} NTP sync failed (non-fatal)"
    fi
}

setup_ssh() {
    mkdir -p /etc /root /etc/dropbear
    # passwd/group/shadow horneados por imagen (hook 20-passwd-shadow).
    # NO se pisan en runtime: solo se asegura la entrada root y su hash.
    if [ -s /etc/passwd ]; then
        grep -q '^root:' /etc/passwd || echo "root:x:0:0:root:/root:/bin/sh" >> /etc/passwd
    else
        echo "root:x:0:0:root:/root:/bin/sh" > /etc/passwd
    fi
    if [ -s /etc/group ]; then
        grep -q '^root:' /etc/group || echo "root:x:0:" >> /etc/group
    else
        echo "root:x:0:" > /etc/group
    fi
    if [ -s /etc/shadow ] && grep -q '^root:' /etc/shadow; then
        ROOT_PASS_SOURCE="from baked /etc/shadow"
        echo -e "${GREEN}[OK]${NC} root password: from baked /etc/shadow"
    else
        ROOT_HASH="$(printf '%s' 'neonatox' | cryptpw -m sha512)"
        if [ -s /etc/shadow ]; then
            echo "root:$ROOT_HASH:1:0:99999:7:::" >> /etc/shadow
        else
            echo "root:$ROOT_HASH:1:0:99999:7:::" > /etc/shadow
        fi
        ROOT_PASS_SOURCE="neonatox"
        echo -e "${GREEN}[OK]${NC} root password: neonatox"
    fi
    chmod 0600 /etc/shadow 2>/dev/null || true
    # Host keys horneadas por imagen (hook pre-pack/55-ssh-hostkeys).
    # Solo se regeneran como fallback si la imagen no las trae.
    if [ ! -f /etc/dropbear/dropbear_ed25519_host_key ]; then
        echo -e "${YELLOW}[WARN]${NC} no baked host key, generating..."
        dropbearkey -t ed25519 -f /etc/dropbear/dropbear_ed25519_host_key > /dev/null 2>&1
    fi
    if [ ! -f /etc/dropbear/dropbear_rsa_host_key ]; then
        dropbearkey -t rsa -s 2048 -f /etc/dropbear/dropbear_rsa_host_key > /dev/null 2>&1
    fi
    dropbear 2>/dev/null && echo -e "${GREEN}[OK]${NC} dropbear running" || \
        echo -e "${RED}[ERROR]${NC} dropbear failed to start"
}
