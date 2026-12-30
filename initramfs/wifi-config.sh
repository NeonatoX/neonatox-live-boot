#!/bin/sh
# /wifi-config.sh
# WiFi configuration for netinstall mode
# Requires: wpa_supplicant, wpa_cli, wpa_passphrase, udhcpc
# No iw dependency — interface detection via sysfs, scanning via wpa_cli

# --------------------------------------------------
# Colors
# --------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

WIFI_IFACE=""
WPA_CONF="/tmp/wpa.conf"
WPA_CTRL="/var/run/wpa_supplicant"

# --------------------------------------------------
# Core functions
# --------------------------------------------------
emergency_shell() {
    echo -e "${RED}[EMERGENCY]${NC} Dropping to shell"
    exec sh
}

# --------------------------------------------------
# Find WiFi interface
# --------------------------------------------------
find_wifi_iface() {
    for p in /sys/class/net/*/wireless; do
        [ -d "$p" ] || continue
        WIFI_IFACE="${p%/wireless}"
        WIFI_IFACE="${WIFI_IFACE##*/}"
        return 0
    done
    return 1
}

wpa_stop() {
    wpa_cli -i "$WIFI_IFACE" terminate >/dev/null 2>&1 || true
    rm -f "$WPA_CTRL/$WIFI_IFACE" 2>/dev/null || true
    sleep 1
}

# --------------------------------------------------
# Scan networks
# --------------------------------------------------
scan_networks() {
    echo -e "${YELLOW}[INFO]${NC} Scanning WiFi networks..."
    mkdir -p "$WPA_CTRL"
    wpa_stop

    cat > "$WPA_CONF" <<EOF
ctrl_interface=$WPA_CTRL
update_config=1
EOF
    if ! wpa_supplicant -B -i "$WIFI_IFACE" -c "$WPA_CONF" >/dev/null 2>&1; then
        echo -e "${RED}[ERROR]${NC} Failed to start wpa_supplicant"
        return 1
    fi

    local waited=0
    while [ ! -S "$WPA_CTRL/$WIFI_IFACE" ] && [ "$waited" -lt 10 ]; do
        sleep 1; waited=$((waited + 1))
    done

    wpa_cli -i "$WIFI_IFACE" scan >/dev/null 2>&1
    sleep 5
    wpa_cli -i "$WIFI_IFACE" scan_results 2>/dev/null | \
        grep -E '^[0-9a-f]{2}(:[0-9a-f]{2}){5}[[:space:]]' | \
        awk -F'\t' '$5 != "" {print $5}' | sort -u

    wpa_stop
}

# --------------------------------------------------
# Connect to WPA/WPA2 network
# --------------------------------------------------
connect_wpa() {
    SSID="$1"
    PSK="$2"

    if [ -z "$PSK" ]; then
        echo -e "${RED}[ERROR]${NC} Password required for WPA network"
        return 1
    fi

    # Prefer wpa_passphrase if available, fall back to wpa_cli
    mkdir -p "$WPA_CTRL"
    wpa_stop
    if command -v wpa_passphrase >/dev/null 2>&1; then
        if ! wpa_passphrase "$SSID" "$PSK" > "$WPA_CONF" 2>/dev/null || [ ! -s "$WPA_CONF" ]; then
            echo -e "${RED}[ERROR]${NC} Failed to generate WPA config for $SSID"
            return 1
        fi
        echo "ctrl_interface=$WPA_CTRL" >> "$WPA_CONF"
        echo "update_config=1" >> "$WPA_CONF"
        wpa_supplicant -B -i "$WIFI_IFACE" -c "$WPA_CONF" 2>/dev/null || {
            echo -e "${RED}[ERROR]${NC} Failed to start wpa_supplicant"
            return 1
        }
    else
        # Use wpa_cli (wpa_supplicant does PSK hashing internally)
        wpa_supplicant -B -i "$WIFI_IFACE" -C "$WPA_CTRL" 2>/dev/null || {
            echo -e "${RED}[ERROR]${NC} Failed to start wpa_supplicant"
            return 1
        }
        sleep 1
        wpa_cli -i "$WIFI_IFACE" add_network >/dev/null 2>&1
        wpa_cli -i "$WIFI_IFACE" set_network 0 ssid "\"$SSID\"" >/dev/null 2>&1
        wpa_cli -i "$WIFI_IFACE" set_network 0 psk "\"$PSK\"" >/dev/null 2>&1
        wpa_cli -i "$WIFI_IFACE" enable_network 0 >/dev/null 2>&1
    fi

    echo -e "${YELLOW}[INFO]${NC} Waiting for association..."
    local waited=0 wpa_state=""
    while [ "$waited" -lt 20 ]; do
        wpa_state=$(wpa_cli -i "$WIFI_IFACE" status 2>/dev/null | grep 'wpa_state=' | cut -d= -f2)
        [ "$wpa_state" = "COMPLETED" ] && break
        sleep 1; waited=$((waited + 1))
    done
    echo -e "${YELLOW}[INFO]${NC} wpa_state=$wpa_state"

    udhcpc -i "$WIFI_IFACE" -q -t 10 -T 2 2>/dev/null
    sleep 2

    if ip -4 addr show "$WIFI_IFACE" | grep -q 'inet '; then
        echo -e "${GREEN}[OK]${NC} WiFi connected: $SSID"
        return 0
    else
        echo -e "${RED}[ERROR]${NC} Failed to get IP on $SSID"
        return 1
    fi
}

# --------------------------------------------------
# Interactive mode
# --------------------------------------------------
interactive() {
    echo ""
    echo -e "${BLUE}═════════════════════════════════════════${NC}"
    echo -e "${GREEN}       CONFIGURACION WIFI${NC}"
    echo -e "${BLUE}═════════════════════════════════════════${NC}"

    if ! find_wifi_iface; then
        echo -e "${RED}[ERROR]${NC} No WiFi interface found"
        emergency_shell
    fi

    ip link set "$WIFI_IFACE" up 2>/dev/null
    echo -e "${YELLOW}[INFO]${NC} Interface: $WIFI_IFACE"

    echo ""
    echo -e "${YELLOW}Redes disponibles:${NC}"
    scan_networks
    echo ""

    printf "SSID: "; read -r SSID
    printf "Password: "; read -r -s PSK
    echo ""

    [ -z "$SSID" ] && { echo -e "${RED}[ERROR]${NC} SSID required"; return 1; }

    connect_wpa "$SSID" "$PSK"
}

# --------------------------------------------------
# Main
# --------------------------------------------------
interactive "$@"
