#!/bin/sh
# ==========================================================
# Neonatox tools: tool <-> binary mapping (single source of truth)
# Shared by build.sh, lib-pack.sh and publish.sh. No side effects.
# ==========================================================

# Binaries shipped per tool (names inside OUT_DIR)
tool_binaries() {
    case "$1" in
        busybox)        echo "busybox" ;;
        bash)           echo "bash" ;;
        e2fsprogs)      echo "mkfs.ext4 fsck.ext4" ;;
        dropbear)       echo "dropbear dropbearkey" ;;
        btrfsprogs)     echo "btrfs mkfs.btrfs" ;;
        wpa_supplicant) echo "wpa_supplicant wpa_cli wpa_passphrase" ;;
        zstd)           echo "zstd" ;;
        *)              echo "" ;;
    esac
}

# Map a required binary to its tools/*.sh builder
bin_to_tool() {
    _bin="$1"
    for _tool in busybox bash e2fsprogs dropbear btrfsprogs wpa_supplicant zstd; do
        case " $(tool_binaries "$_tool") " in
            *" $_bin "*) echo "$_tool"; return 0 ;;
        esac
    done
    echo ""
}
