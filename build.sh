#!/bin/bash
set -e

# ==========================================================
# Neonatox Live Boot Builder - your distro to bootable iso
# BIOS + UEFI + GRUB
# ==========================================================

PATH=$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
NLB_VERSION="v0.10"

# ---------------------------------------------
# Default values (safe fallback)
# ---------------------------------------------

ISO_NAME="nlb-linux-live"
VERSION="1"
ARCH="$(uname -m)"
LABEL="NLB_LINUX_LIVE"

# ---------------------------------------------
# Override only if /etc/os-release exists
# ---------------------------------------------
if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release

    # Base name (lowercase, ISO filename)
    if [ -n "${ID:-}" ]; then
        BASE_NAME="$(printf '%s\n' "$ID" | tr '[:upper:]' '[:lower:]')"
    elif [ -n "${NAME:-}" ]; then
        BASE_NAME="$(printf '%s\n' "$NAME" \
            | tr '[:upper:]' '[:lower:]' \
            | tr ' ' '-' )"
    else
        BASE_NAME="linux"
    fi


    ISO_NAME="${BASE_NAME}-live"

    # Version
    if [ -n "${VERSION_ID:-}" ]; then
        VERSION="$VERSION_ID"
    fi

    # LABEL always uppercase
    LABEL="$(printf '%s_LIVE\n' "$BASE_NAME" | tr '[:lower:]' '[:upper:]')"
else
    # fallback consistency
    ISO_NAME="nlb-linux-live"
    LABEL="NLB_LINUX_LIVE"
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
# shellcheck disable=SC1091
. "$SCRIPT_DIR/tools/lib-toolmap.sh"

# Function to check available space 
check_tmp_space() {  
    local required_gb=5  
    local tmp_space_kb
    tmp_space_kb=$(df -P /tmp | awk 'NR==2 {print $4}')  
    tmp_space_kb=${tmp_space_kb:-0}  
    local tmp_space_gb=$((tmp_space_kb / 1024 / 1024))  
      
    if [ "$tmp_space_gb" -lt "$required_gb" ]; then  
        echo -e "${YELLOW}[WARN]${NC} /tmp tiene solo ${tmp_space_gb}GB (< ${required_gb}GB)"  
        local var_space_kb  
        var_space_kb=$(df -P /var/tmp | awk 'NR==2 {print $4}')  
        var_space_kb=${var_space_kb:-0}  
        local var_space_gb=$((var_space_kb / 1024 / 1024))  
        if [ "$var_space_gb" -ge "$required_gb" ]; then  
            echo -e "${YELLOW}[INFO]${NC} Usando ruta alternativa: /var/tmp/neonatox-live"  
            WORKDIR="/var/tmp/neonatox-live"  
        else  
            echo -e "${RED}[ERROR]${NC} /var/tmp también insuficiente (${var_space_gb}GB)"  
            echo -e "${YELLOW}[INFO]${NC} Se necesita al menos ${required_gb}GB libres en /tmp o /var/tmp"  
            exit 1  
        fi  
    else  
        WORKDIR="/tmp/neonatox-live"  
    fi  
}

OUTDIR="$SCRIPT_DIR/output"

# ---------------------------------------------
# Artifact permissions
# ---------------------------------------------
# build.sh runs as root, so everything it creates in output/ ends up
# root:root (0755/0644) and a normal user cannot copy, delete or clean
# the artifacts. Relax them to world read/write; X only applies to
# directories and files that are already executable.
relax_perms() {
    for p in "$@"; do
        [ -e "$p" ] || continue
        chmod -R a+rwX "$p" 2>/dev/null || true
    done
}

# ----------------------------------------------------------
# find_mkinitramfs: locate the mkinitramfs script.
# ----------------------------------------------------------
find_mkinitramfs() {
    local cand help
    for cand in \
        "$SCRIPT_DIR/mkinitramfs/src/mkinitramfs" \
        "$SCRIPT_DIR/../mkinitramfs/src/mkinitramfs" \
        /usr/sbin/mkinitramfs \
        /usr/bin/mkinitramfs; do
        [ -x "$cand" ] || continue
        help="$("$cand" --help 2>/dev/null || true)"
        if printf '%s\n' "$help" | grep -q -- '--profile' && \
           printf '%s\n' "$help" | grep -q -- '--hooks-dir' && \
           printf '%s\n' "$help" | grep -q -- '--neonatox-dir'; then
            echo "$cand"
            return 0
        fi
        echo -e "${YELLOW}[WARN]${NC} $cand no soporta --profile/--hooks-dir/--neonatox-dir; ignorando" >&2
    done
    return 1
}

# ----------------------------------------------------------
# ensure_tool <tool> <binary-path>
# Mode auto: fetch primero, compila si falla.
# Mode fetch/compile: solo una vía.
# ----------------------------------------------------------
ensure_tool() {
    local tool="$1" bin="$2"
    [ -f "$bin" ] && return 0
    echo -e "${YELLOW}[INFO]${NC} $tool not found at $bin"
    case "$TOOLS_MODE" in
        compile)
            "$SCRIPT_DIR/build-tools.sh" "--$tool" || true
            ;;
        fetch)
            "$SCRIPT_DIR/build-tools.sh" --fetch "$tool" || true
            ;;
        *)
            "$SCRIPT_DIR/build-tools.sh" --fetch "$tool" && [ -f "$bin" ] && return 0
            "$SCRIPT_DIR/build-tools.sh" "--$tool" || true
            ;;
    esac
    if [ ! -f "$bin" ]; then
        echo -e "${RED}[FATAL]${NC} $tool still missing after ensure_tool"
        return 1
    fi
    echo -e "${GREEN}[OK]${NC} $tool ready"
}

# ----------------------------------------------------------
# ensure_profile_tools <profile> <tools-dir> [cross-arch]
# Reads PROFILE_REQUIRES from initramfs/lib/init-<profile>.sh so the
# tool list lives in one place. With cross-arch it never auto-builds:
# it fails with the build-tools hint.
# ----------------------------------------------------------
ensure_profile_tools() {
    local profile="$1" tools_dir="$2" cross_arch="${3:-}" bin tool
    local lib requires
    case "$profile" in
        netinstall) lib="$SCRIPT_DIR/initramfs/lib/init-net.sh" ;;
        *)          lib="$SCRIPT_DIR/initramfs/lib/init-$profile.sh" ;;
    esac
    if [ ! -f "$lib" ]; then
        echo -e "${RED}[ERROR]${NC} ${profile}: no existe $lib" >&2
        return 1
    fi
    requires=$(sed -n 's/^PROFILE_REQUIRES="\(.*\)"$/\1/p' "$lib")
    for bin in $requires; do
        [ -f "$tools_dir/$bin" ] && continue
        tool=$(bin_to_tool "$bin")
        if [ -z "$tool" ]; then
            echo -e "${RED}[ERROR]${NC} ${profile}: binario requerido '$bin' sin tool asociado (tools/lib-toolmap.sh)" >&2
            return 1
        fi
        if [ -n "$cross_arch" ]; then
            echo -e "${RED}[ERROR]${NC} ${profile}: falta $tools_dir/$bin" >&2
            echo -e "${YELLOW}[HINT]${NC} Ejecute: ./build-tools.sh --target $(echo "$cross_arch" | tr '[:lower:]' '[:upper:]') --$tool (y --all)" >&2
            return 1
        fi
        echo -e "${YELLOW}[INFO]${NC} ${profile}: ensuring $tool ($bin)..."
        ensure_tool "$tool" "$tools_dir/$bin" || return 1
    done
}

# ----------------------------------------------------------
# generate_ssh_hostkeys <dest-dir>
# Genera host keys dropbear POR IMAGEN con dropbearkey nativo.
# ----------------------------------------------------------
generate_ssh_hostkeys() {
    local dest="$1"
    local native_dropbearkey="$SCRIPT_DIR/tools/output/dropbearkey"
    if [ ! -f "$native_dropbearkey" ]; then
        ensure_tool dropbear "$native_dropbearkey" || {
            echo -e "${RED}[ERROR]${NC} dropbearkey nativo no disponible" >&2
            return 1
        }
    fi
    [ -f "$native_dropbearkey" ] || {
        echo -e "${RED}[ERROR]${NC} dropbearkey nativo no disponible" >&2
        return 1
    }
    echo -e "${YELLOW}[INFO]${NC} Generando dropbear host keys POR IMAGEN..."
    mkdir -p "$dest"
    rm -f "$dest"/*
    "$native_dropbearkey" -t ed25519 -f "$dest/dropbear_ed25519_host_key" >/dev/null 2>&1 || {
        echo -e "${RED}[ERROR]${NC} dropbearkey ed25519 falló" >&2; return 1; }
    "$native_dropbearkey" -t rsa -s 2048 -f "$dest/dropbear_rsa_host_key" >/dev/null 2>&1 || {
        echo -e "${RED}[ERROR]${NC} dropbearkey rsa falló" >&2; return 1; }
    chmod 0600 "$dest"/*
    return 0
}

# ----------------------------------------------------------
# make_iso <output.iso>: pack $ISO_DIR into a hybrid BIOS+UEFI ISO.
# ----------------------------------------------------------
make_iso() {
    local out="$1"
    xorriso -as mkisofs \
      -iso-level 3 \
      -o "$out" \
      -V "$LABEL" \
      -b boot/grub/i386-pc/eltorito.img \
        -no-emul-boot -boot-load-size 4 -boot-info-table \
      -eltorito-catalog boot/grub/i386-pc/boot.cat \
      -eltorito-alt-boot \
         -e EFI/BOOT/BOOTX64.EFI \
         -no-emul-boot \
      "$ISO_DIR"
}

BG_IMG="$SCRIPT_DIR/iso/background.png"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ----------------------------------------------------------
# ERROR HANDLING (section-aware)
# ----------------------------------------------------------
CURRENT_SECTION="initialization"

trap 'echo -e "${RED}[FATAL]${NC} error in section: $CURRENT_SECTION (line $LINENO)"; echo "Command: $BASH_COMMAND"; exit 99' ERR

# ----------------------------------------------------------
# ARGUMENT PARSER
# ----------------------------------------------------------

NETINSTALL_MODE=false
SYSTEM_MUSL=false
EMBEDDED_MODE=false
EMBED_TARGET=""
WITHOUT_MAKE_ISO=false
MAKE_ISO_ONLY=false
DO_CLEAN=false
DO_CLEAN_ALL=false
COMPRESSION="zstd"
COMPRESS_SET=false
DECOMPRESS_MODULES=true
DECOMPRESS_SET=false
TOOLS_MODE="auto"

show_help() {
    cat <<EOF
Uso: sudo ./build.sh [OPCIONES]

Opciones:
  --make-netinstall        Generar ISO netinstall (sin squashfs, con herramientas de red)
  --make-embedded          Generar sysroot embebido (output/neonatox-sysroot-<arch>) en vez de ISO
  --target ARCH            (embedded) arquitectura del sysroot: ARMHF (omitir = host)
  --system-musl            (netinstall) nhopkg con soporte musl (repo-arch=x86_64-musl)
  --without-make-iso       Preparar artefactos sin empaquetar la ISO
  --make-iso               Solo empaquetar ISO desde artefactos existentes
  --clean                  Limpiar directorio de trabajo
  --clean-all              Limpiar workdir, fuentes de tools (tools/src) e ISOs generadas
  --compress FORMAT        Compresión initramfs: zstd (default, rápido) o xz (lento, menor tamaño)
  --decompress-kernel-modules     Descomprimir módulos .ko.zst/.ko.gz/.ko.xz (default)
  --no-decompress-kernel-modules  Mantener módulos comprimidos (requiere soporte del kernel)
  --fetch-tools            Solo descargar tools precompiladas (nunca compilar)
  --compile-tools          Solo compilar tools (nunca descargar)
  --version                Muestra la version
  --help, -h               Mostrar esta ayuda

Sin argumentos: build completo + ISO live (comportamiento actual)
EOF
}

show_ver(){
echo "Neonatox Live Boot - ${NLB_VERSION} Carlos Sanchez - 2007-2026"
}

require_value() {
    local opt="$1" val="${2:-}"
    if [[ -z "$val" || "$val" == -* ]]; then
        echo -e "${RED}[ERROR]${NC} $opt requiere un valor" >&2
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --make-netinstall) NETINSTALL_MODE=true ;;
        --make-embedded) EMBEDDED_MODE=true ;;
        --target)
            require_value "$1" "${2:-}"
            EMBED_TARGET="$2"
            shift
            ;;
        --system-musl) SYSTEM_MUSL=true ;;
        --without-make-iso) WITHOUT_MAKE_ISO=true ;;
        --make-iso) MAKE_ISO_ONLY=true ;;
        --clean) DO_CLEAN=true ;;
        --clean-all) DO_CLEAN_ALL=true ;;
        --compress)
            require_value "$1" "${2:-}"
            COMPRESSION="$2"
            COMPRESS_SET=true
            shift
            ;;
        --decompress-kernel-modules) DECOMPRESS_MODULES=true; DECOMPRESS_SET=true ;;
        --no-decompress-kernel-modules) DECOMPRESS_MODULES=false; DECOMPRESS_SET=true ;;
        --fetch-tools) FETCH_TOOLS=true ;;
        --compile-tools) COMPILE_TOOLS=true ;;
        --version|-v) show_ver; exit 0 ;;
        --help|-h) show_help; exit 0 ;;
        *) echo -e "${RED}[ERROR]${NC} Argumento desconocido: $1" >&2; show_help; exit 1 ;;
    esac
    shift
done

# Root requerido para todo menos embedded (que no toca squashfs/grub/xorriso)
if [ "$(id -u)" -ne 0 ]; then
    if [ "$EMBEDDED_MODE" != true ]; then
        echo "Error: This script must be run as root" >&2
        exit 1
    fi
    echo "[INFO] Modo embedded: no requiere root"
fi

# Validaciones entre flags
if [ "$MAKE_ISO_ONLY" = true ] && [ "$WITHOUT_MAKE_ISO" = true ]; then
    echo -e "${RED}[ERROR]${NC} --make-iso y --without-make-iso son contradictorios" >&2
    exit 1
fi

if [ "$FETCH_TOOLS" = true ] && [ "$COMPILE_TOOLS" = true ]; then
    echo -e "${RED}[ERROR]${NC} --fetch-tools y --compile-tools son contradictorios" >&2
    exit 1
fi
if [ "$FETCH_TOOLS" = true ]; then
    TOOLS_MODE="fetch"
elif [ "$COMPILE_TOOLS" = true ]; then
    TOOLS_MODE="compile"
fi

# --clean y --clean-all tienen prioridad y salen
if [ "$DO_CLEAN" = true ] || [ "$DO_CLEAN_ALL" = true ]; then
    echo -e "${YELLOW}[CLEAN]${NC} Limpiando workdir..."
    rm -rf /tmp/neonatox-live /var/tmp/neonatox-live
    if [ "$DO_CLEAN_ALL" = true ]; then
        echo -e "${YELLOW}[CLEAN]${NC} Limpiando fuentes de tools (tools/src)..."
        rm -rf "$SCRIPT_DIR/tools/src"/* 2>/dev/null || true
        echo -e "${YELLOW}[CLEAN]${NC} Limpiando ISOs generadas..."
        rm -f "$OUTDIR"/*.iso 2>/dev/null || true
    fi
    echo -e "${GREEN}[OK]${NC} Limpieza completada"
    exit 0
fi

# --make-netinstall: ajustar modo
if [ "$NETINSTALL_MODE" = true ]; then
    echo -e "${YELLOW}[INFO]${NC} Modo netinstall activado"
fi

# --system-musl solo tiene sentido en modo netinstall
if [ "$SYSTEM_MUSL" = true ] && [ "$NETINSTALL_MODE" = false ]; then
    echo -e "${RED}[ERROR]${NC} --system-musl solo es válido junto con --make-netinstall" >&2
    exit 1
fi

# --make-embedded es excluyente con --make-netinstall
if [ "$EMBEDDED_MODE" = true ] && [ "$NETINSTALL_MODE" = true ]; then
    echo -e "${RED}[ERROR]${NC} --make-embedded y --make-netinstall son excluyentes" >&2
    exit 1
fi

# --make-embedded no empaqueta ISO ni usa mkinitramfs con compresión/módulos
if [ "$EMBEDDED_MODE" = true ]; then
    if [ "$WITHOUT_MAKE_ISO" = true ] || [ "$MAKE_ISO_ONLY" = true ]; then
        echo -e "${RED}[ERROR]${NC} --make-embedded no es compatible con --without-make-iso/--make-iso" >&2
        exit 1
    fi
    if [ "$COMPRESS_SET" = true ] || [ "$DECOMPRESS_SET" = true ]; then
        echo -e "${RED}[ERROR]${NC} --make-embedded no usa --compress ni --(no-)decompress-kernel-modules" >&2
        exit 1
    fi
fi

# --target solo tiene sentido junto a --make-embedded
if [ -n "$EMBED_TARGET" ] && [ "$EMBEDDED_MODE" = false ]; then
    echo -e "${RED}[ERROR]${NC} --target solo es válido junto con --make-embedded" >&2
    exit 1
fi

case "$COMPRESSION" in
    zst|zstd) COMPRESSION="zstd" ;;
    xz) ;;
    gz) ;;
    *) echo -e "${RED}[ERROR]${NC} Compresión no soportada: $COMPRESSION (zstd, xz, gz)" >&2; exit 1 ;;
esac

# Prefijo del nombre de ISO (compartido entre build normal y --make-iso)
if [ "$NETINSTALL_MODE" = true ]; then
    ISO_PREFIX="${BASE_NAME}-netinstall"
else
    ISO_PREFIX="${BASE_NAME}-live"
fi
if [ "$SYSTEM_MUSL" = true ]; then
    ISO_PREFIX="${ISO_PREFIX}-musl"
fi

check_tmp_space
ISO_DIR="$WORKDIR/iso"
INITRAMFS_STAGING="$WORKDIR/initramfs"
BOOT_DIR="$ISO_DIR/boot"
GRUB_DIR="$BOOT_DIR/grub"
EFI_DIR="$ISO_DIR/EFI/BOOT"
SQUASHFS="$ISO_DIR/rootfs.squashfs"
INITRAMFS_IMG="$BOOT_DIR/initramfs.img"

# ----------------------------------------------------------
# MODO EMBEDDED: perfil mkinitramfs → output/neonatox-sysroot-<arch>
# Espejo estructural de netinstall, pero vierta el árbol en vez de cpio,
# sin kernel, sin squashfs, sin grub/xorriso.
# ----------------------------------------------------------
if [ "$EMBEDDED_MODE" = true ]; then
    CURRENT_SECTION="embedded sysroot"

    # Resolución de arquitectura / dir de tools
    if [ -n "$EMBED_TARGET" ]; then
        EMBED_ARCH="$(echo "$EMBED_TARGET" | tr 'A-Z' 'a-z')"
        if [ "$EMBED_ARCH" != "armhf" ]; then
            echo -e "${RED}[ERROR]${NC} --target solo soporta ARMHF (fase 1)" >&2
            exit 1
        fi
        TOOLS_ARCH_DIR="$SCRIPT_DIR/tools/output/armhf"
    else
        EMBED_ARCH="$(uname -m)"
        TOOLS_ARCH_DIR="$SCRIPT_DIR/tools/output"
    fi

    SYSROOT_DIR="$OUTDIR/neonatox-sysroot-$EMBED_ARCH"
    EXTRA_DIR="$WORKDIR/extra"
    EMBED_PROFILE_BINS="$(sed -n 's/^PROFILE_REQUIRES="\(.*\)"$/\1/p' "$SCRIPT_DIR/initramfs/lib/init-embedded.sh")"
    rm -rf "$SYSROOT_DIR"
    mkdir -p "$EXTRA_DIR" "$SYSROOT_DIR"

    echo -e "${YELLOW}[INFO]${NC} Modo embedded ($EMBED_ARCH): $SYSROOT_DIR"
    echo -e "${YELLOW}[INFO]${NC} Sysroot SIN kernel: el usuario aporta kernel y módulos"

    # Busybox del arch, obligatorio
    BUSYBOX_BIN="$TOOLS_ARCH_DIR/busybox"
    if [ ! -f "$BUSYBOX_BIN" ]; then
        if [ "$EMBED_ARCH" = "armhf" ]; then
            echo -e "${RED}[ERROR]${NC} $BUSYBOX_BIN no existe" >&2
            echo -e "${YELLOW}[HINT]${NC} Ejecute: ./build-tools.sh --target ARMHF --busybox (y --all)" >&2
            exit 1
        fi
        echo -e "${YELLOW}[INFO]${NC} Embedded: buscando busybox nativo..."
        ensure_tool busybox "$BUSYBOX_BIN" || {
            echo -e "${RED}[ERROR]${NC} busybox no disponible" >&2; exit 1; }
    fi
    # Busybox del arch, obligatorio. Validación POR ARCH:
    #   nativo: se ejecuta (check funcional);
    #   cross (armhf): no es ejecutable en el host x86, se valida con file(1)
    #   que sea un ELF ARM estático (ejecutarlo daría "Exec format error").
    if [ "$EMBED_ARCH" = "armhf" ]; then
        file "$BUSYBOX_BIN" | grep -qE "ARM.*statically linked" || {
            echo -e "${RED}[ERROR]${NC} no es un ELF ARM estático: $BUSYBOX_BIN" >&2; exit 1; }
    else
        [ -x "$BUSYBOX_BIN" ] && "$BUSYBOX_BIN" --help >/dev/null 2>&1 || {
            echo -e "${RED}[ERROR]${NC} busybox no funcional en $BUSYBOX_BIN" >&2; exit 1; }
    fi
    echo -e "${GREEN}[OK]${NC} busybox ready ($BUSYBOX_BIN)"

    # Tools del perfil: la lista vive en init-embedded.sh (PROFILE_REQUIRES).
    # nativo: respeta TOOLS_MODE (auto/fetch/compile); armhf: nunca se
    # auto-construye (toolchain externo), error claro.
    if [ "$EMBED_ARCH" = "armhf" ]; then
        ensure_profile_tools embedded "$TOOLS_ARCH_DIR" armhf || exit 1
    else
        ensure_profile_tools embedded "$TOOLS_ARCH_DIR" || exit 1
    fi
    echo -e "${GREEN}[OK]${NC} tools del perfil ready ($TOOLS_ARCH_DIR)"

    # EXTRA_DIR (espejo de netinstall) + host keys POR IMAGEN + marcador de modo
    [ -f "$SCRIPT_DIR/initramfs/wifi-wizard.sh" ] && \
        cp "$SCRIPT_DIR/initramfs/wifi-wizard.sh" "$EXTRA_DIR/"
    [ -f "$SCRIPT_DIR/initramfs/wifi-config.sh" ] && \
        cp "$SCRIPT_DIR/initramfs/wifi-config.sh" "$EXTRA_DIR/"
    [ -f "$SCRIPT_DIR/initramfs/disk-wizard.sh" ] && \
        cp "$SCRIPT_DIR/initramfs/disk-wizard.sh" "$EXTRA_DIR/"

    generate_ssh_hostkeys "$EXTRA_DIR/ssh-hostkeys" || exit 1
    echo "embedded" > "$EXTRA_DIR/neonatox-mode"
    echo -e "${GREEN}[OK]${NC} keys + marcador listos (ganan los que trae la imagen)"

    # mkinitramfs --profile embedded → vierta el árbol
    MKINITRAMFS="$(find_mkinitramfs)" || {
        echo -e "${RED}[ERROR]${NC} mkinitramfs no encontrado"
        echo "Esperado en $SCRIPT_DIR/mkinitramfs/src/mkinitramfs"
        exit 1
    }

    export EXTRA_DIR="$EXTRA_DIR"
    echo -e "${YELLOW}[INFO]${NC} Running mkinitramfs --profile embedded..."

    "$MKINITRAMFS" \
        --profile embedded \
        --output "$SYSROOT_DIR" \
        --tools-dir "$TOOLS_ARCH_DIR" \
        --neonatox-dir "$SCRIPT_DIR/initramfs" \
        --hooks-dir "$SCRIPT_DIR/initramfs/hooks"

    echo -e "${GREEN}[OK]${NC} sysroot vierto..."

    # Verificación estructural (sin kernel, sin .ko, perfil correcto)
    echo -e "${YELLOW}[CHECK]${NC} verificando sysroot..."
    if [ ! -x "$SYSROOT_DIR/init" ]; then
        echo -e "${RED}[ERROR]${NC} falta /init en la sysroot" >&2; exit 1
    fi
    if [ "$(cat "$SYSROOT_DIR/etc/neonatox-mode" 2>/dev/null)" != "embedded" ]; then
        echo -e "${RED}[ERROR]${NC} marcador /etc/neonatox-mode no es 'embedded'" >&2; exit 1
    fi
    if [ -n "$(find "$SYSROOT_DIR" -name 'vmlinuz*' -o -name '*.ko' 2>/dev/null)" ]; then
        echo -e "${RED}[ERROR]${NC} la sysroot embedio kernel/módulos (contrato 'sin kernel')" >&2; exit 1
    fi

    echo "============================================"
    echo -e "${YELLOW}SYSROOT READY${NC}:"
    echo -e "${GREEN}$SYSROOT_DIR${NC}"
    echo "  arch    : $EMBED_ARCH"
    echo "  perfil  : embedded ($(cat "$SYSROOT_DIR/etc/neonatox-mode"))"
    echo "  init    : $(readlink -f "$SYSROOT_DIR/init")"
    echo "  bins    : busybox ${EMBED_PROFILE_BINS}"
    echo "  ssh keys: generadas por imagen (fingerprint estable entre boots)"
    echo "  kernel  : NO incluido (añade el tuyo)"
    echo "============================================"

    # world rw (recursive): the sysroot is built as root
    relax_perms "$OUTDIR"
    exit 0
fi

# ----------------------------------------------------------
# PRE-CHECKS
# ----------------------------------------------------------
CURRENT_SECTION="pre-checks"

echo -e "${YELLOW}[CHECK]${NC} validating environment..."

if [ "$MAKE_ISO_ONLY" = true ]; then
    # --make-iso solo empaqueta artefactos existentes: solo requiere xorriso
    REQUIRED_BINS="xorriso"
else
    # Binarios siempre requeridos
    REQUIRED_BINS="
grub-mkimage
grub-mkstandalone
cpio
sha256sum
depmod
modprobe
mknod
realpath
tools/output/busybox
"

    # Compresor del initramfs según --compress
    case "$COMPRESSION" in
        zstd) REQUIRED_BINS="$REQUIRED_BINS
zstd" ;;
        xz)   REQUIRED_BINS="$REQUIRED_BINS
xz" ;;
        gz)   REQUIRED_BINS="$REQUIRED_BINS
gzip" ;;
    esac

    # Descompresores de módulos del kernel solo si se van a descomprimir
    if [ "$DECOMPRESS_MODULES" = true ]; then
        REQUIRED_BINS="$REQUIRED_BINS
unzstd
gunzip
unxz"
    fi

    # mksquashfs no necesario en modo netinstall
    if [ "$NETINSTALL_MODE" = false ]; then
        REQUIRED_BINS="$REQUIRED_BINS
mksquashfs"
    fi

    # xorriso no necesario solo con --without-make-iso
    if [ "$WITHOUT_MAKE_ISO" = false ]; then
        REQUIRED_BINS="$REQUIRED_BINS
xorriso"
    fi
fi

for bin in $REQUIRED_BINS; do
    # tools/output/busybox es un archivo, no un comando en PATH
    if [ "$bin" = "tools/output/busybox" ]; then
        if [ ! -f "$SCRIPT_DIR/$bin" ]; then
            # Si busybox está en PATH del host, copiarlo
            if command -v busybox >/dev/null 2>&1; then
                mkdir -p "$SCRIPT_DIR/tools/output"
                cp "$(command -v busybox)" "$SCRIPT_DIR/$bin"
            else
                echo -e "${RED}[ERROR]${NC} missing required binary: $bin"
                echo -e "${YELLOW}[HINT]${NC} Install busybox or run: ./build-tools.sh --busybox"
                exit 10
            fi
        fi
    elif ! command -v "$bin" >/dev/null 2>&1; then
        echo -e "${RED}[ERROR]${NC} missing required binary: $bin"
        exit 10
    fi
done

if [ "$MAKE_ISO_ONLY" = false ]; then
    REQUIRED_DIRS="
/boot
/usr/lib/grub
/lib/modules
"

    for dir in $REQUIRED_DIRS; do
        if [ ! -d "$dir" ]; then
            echo -e "${RED}[ERROR]${NC} missing required directory: $dir"
            exit 11
        fi
    done
fi

[ -f "$BG_IMG" ] || {
    if [ "$MAKE_ISO_ONLY" = true ]; then
        echo -e "${YELLOW}[WARN]${NC} background image not found (not needed for --make-iso)"
    else
        echo -e "${RED}[ERROR]${NC} background image not found: $BG_IMG"
        exit 12
    fi
}

echo -e "${GREEN}[OK]${NC} environment valid"

# ----------------------------------------------------------
# MAKE ISO ONLY (skip build, repackage from existing artifacts)
# ----------------------------------------------------------
if [ "$MAKE_ISO_ONLY" = true ]; then
    echo -e "${YELLOW}[INFO]${NC} Modo solo empaquetado ISO"
    ISO_FILE="$OUTDIR/${ISO_PREFIX}-${VERSION}-${ARCH}.iso"
    ISO_ARTIFACTS="$INITRAMFS_IMG $GRUB_DIR/grub.cfg $GRUB_DIR/i386-pc/eltorito.img $EFI_DIR/BOOTX64.EFI"
    if [ "$NETINSTALL_MODE" = false ]; then
        ISO_ARTIFACTS="$SQUASHFS $ISO_DIR/rootfs.sha256 $ISO_ARTIFACTS"
    fi
    for f in $ISO_ARTIFACTS; do
        if [ ! -f "$f" ]; then
            echo -e "${RED}[ERROR]${NC} Artefacto faltante: $f" >&2
            echo -e "${RED}[ERROR]${NC} Ejecute ./build.sh --without-make-iso primero" >&2
            exit 1
        fi
    done

    echo -e "${YELLOW}[INFO]${NC} Building final ISO..."
    make_iso "$ISO_FILE"

    echo "============================================"
    echo -e "${YELLOW}ISO READY${NC}:"
    echo -e "${GREEN}$ISO_FILE${NC}"
    echo "============================================"

    # world rw (recursive): the ISO is built as root
    relax_perms "$OUTDIR"
    exit 0
fi

# ----------------------------------------------------------
# CLEANUP + CREATE DIRS
# ----------------------------------------------------------
CURRENT_SECTION="cleanup and directory setup"

rm -rf "$WORKDIR"
mkdir -p "$ISO_DIR" "$OUTDIR" "$BOOT_DIR" "$GRUB_DIR" "$EFI_DIR"

# output/ is created by root: make it writable by any user even if the
# build fails halfway (a previous run may have left root-owned files).
relax_perms "$OUTDIR"

THEME_DIR="$GRUB_DIR/theme"
mkdir -p "$THEME_DIR"

cp "$BG_IMG" "$THEME_DIR/background.png"

# ----------------------------------------------------------
# MAKE ROOTFS SQUASHFS
# ----------------------------------------------------------
if [ "$NETINSTALL_MODE" = false ]; then
CURRENT_SECTION="rootfs squashfs"

clear
echo -e "${YELLOW}========${NC} ${GREEN}Neonatox Live Boot - ${NLB_VERSION} Carlos Sanchez - 2007-2026 ${YELLOW}========${NC}"
echo -e "${YELLOW}==========${NC} https://github.com/cargabsj175/neonatox-live-boot ${YELLOW}=========${NC}"

EXCLUDES_FILE="$SCRIPT_DIR/EXCLUDES"

if [ ! -f "$EXCLUDES_FILE" ]; then
    echo -e "${RED}[ERROR]${NC} excludes file not found: $EXCLUDES_FILE"
    exit 1
fi

echo -e "${GREEN}[OK]${NC} Using excludes from $EXCLUDES_FILE"

echo -e "${YELLOW}[INFO]${NC} Creating squashfs rootfs..."

# Create pseudo file to recreate home/root dirs with original permissions
# and populate them with /etc/skel contents
PSEUDO_FILE=$(mktemp /tmp/squashfs-pseudo.XXXXXXXXXX)
trap 'rm -f "$PSEUDO_FILE"' EXIT

populate_skel() {
  local target="$1"
  local uid="$2"
  local gid="$3"
  [ -d /etc/skel ] || return 0
  find /etc/skel -mindepth 1 | while read -r src; do
    rel="${src#/etc/skel}"
    dest="$target$rel"
    if [ -d "$src" ]; then
      echo "${dest#/} d $(stat -c "%a" "$src") $uid $gid" >> "$PSEUDO_FILE"
    elif [ -f "$src" ]; then
      # f type executes a command; use cat to source the file content
      echo "${dest#/} f $(stat -c "%a" "$src") $uid $gid cat $src" >> "$PSEUDO_FILE"
    elif [ -L "$src" ]; then
      link=$(readlink "$src")
      echo "${dest#/} l $link" >> "$PSEUDO_FILE"
    fi
  done
}

for dir in /home /root; do
  [ -d "$dir" ] || continue
  ls -1 "$dir" | while read -r entry; do
    full="$dir/$entry"
    [ -d "$full" ] || continue
    mode=$(stat -c "%a" "$full")
    uid=$(stat -c "%u" "$full")
    gid=$(stat -c "%g" "$full")
    echo "${full#/} d $mode $uid $gid" >> "$PSEUDO_FILE"
    populate_skel "$full" "$uid" "$gid"
  done
done

mksquashfs / "$SQUASHFS" -ef "$EXCLUDES_FILE" -pf "$PSEUDO_FILE" \
  -comp xz -b 1024K -Xbcj x86 -always-use-fragments -no-xattrs -wildcards
echo -e "${GREEN}[OK]${NC} Squashfs rootfs created"    

echo -e "${YELLOW}[INFO]${NC} generating rootfs checksum..."
ROOTFS_HASH_FILE="$ISO_DIR/rootfs.sha256"

CURRENT_SECTION="rootfs checksum"
sha256sum "$SQUASHFS" | awk '{print $1}' > "$ROOTFS_HASH_FILE"
echo -e "${GREEN}[OK]${NC} rootfs checksum generated"
fi

# ----------------------------------------------------------
# CHOOSE KERNEL
# ----------------------------------------------------------
CURRENT_SECTION="kernel selection"

echo -e "${YELLOW}[INFO]${NC} Detecting running kernel from /proc/cmdline..."

VMLINUX=""
BOOT_IMAGE=""

# Extract BOOT_IMAGE
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        BOOT_IMAGE=*)
            BOOT_IMAGE="${arg#BOOT_IMAGE=}"
            break
            ;;
    esac
done

if [ -z "$BOOT_IMAGE" ]; then
    echo -e "${RED}[ERROR]${NC} BOOT_IMAGE not found in /proc/cmdline"
    exit 1
fi

# Resolve kernel path
if [ -f "$BOOT_IMAGE" ]; then
    VMLINUX="$BOOT_IMAGE"
elif [ -f "/boot$BOOT_IMAGE" ]; then
    VMLINUX="/boot$BOOT_IMAGE"
elif [ -f "/boot/$(basename "$BOOT_IMAGE")" ]; then
    VMLINUX="/boot/$(basename "$BOOT_IMAGE")"
else
    echo -e "${RED}[ERROR]${NC} Kernel image not found"
    echo "Tried:"
    echo "  $BOOT_IMAGE"
    echo "  /boot$BOOT_IMAGE"
    echo "  /boot/$(basename "$BOOT_IMAGE")"
    exit 1
fi

# Kernel real version
KVER="$(uname -r)"
# Kernel image (only name)
K_IMG_NAME=$(basename $BOOT_IMAGE)


if [ ! -d "/lib/modules/$KVER" ]; then
    echo -e "${RED}[ERROR]${NC} Kernel modules not found: /lib/modules/$KVER"
    exit 1
fi

echo -e "${GREEN}[OK]${NC} Kernel detected:"
echo "  BOOT_IMAGE : $K_IMG_NAME"
echo "  Kernel     : $VMLINUX"
echo "  Version    : $KVER"
echo "  Modules    : /lib/modules/$KVER"

# ----------------------------------------------------------
# KERNEL COPY
# ----------------------------------------------------------
CURRENT_SECTION="kernel copy"

cp "$VMLINUX" "$BOOT_DIR/${K_IMG_NAME}" || exit 1
chmod 0644 "$BOOT_DIR/${K_IMG_NAME}"

FULLVER="$KVER"

echo -e "${GREEN}[OK]${NC} Kernel copied to ISO"

# ----------------------------------------------------------
# INITRAMFS BUILD (using mkinitramfs)
# ----------------------------------------------------------
CURRENT_SECTION="initramfs build"

echo -e "${YELLOW}[INFO]${NC} Building initramfs..."

BUSYBOX_BIN="$SCRIPT_DIR/tools/output/busybox"
BASH_BIN="$SCRIPT_DIR/tools/output/bash"
BUILD_TOOLS="$SCRIPT_DIR/build-tools.sh"

# ----------------------------------------------------------
# 1. Ensure + validate busybox
# ----------------------------------------------------------
if [ ! -f "$BUSYBOX_BIN" ]; then
    ensure_tool busybox "$BUSYBOX_BIN" || exit 1
fi

if [ ! -x "$BUSYBOX_BIN" ]; then
    echo -e "${RED}[ERROR]${NC} busybox exists but is not executable"
    exit 1
fi
if ! "$BUSYBOX_BIN" --help >/dev/null 2>&1; then
    echo -e "${RED}[ERROR]${NC} busybox binary is not functional"
    exit 1
fi
if ! "$BUSYBOX_BIN" --list | grep -q "^switch_root$"; then
    echo -e "${RED}[FATAL]${NC} busybox was built without switch_root support"
    echo "Rebuild busybox with CONFIG_SWITCH_ROOT=y"
    exit 1
fi
echo -e "${GREEN}[OK]${NC} busybox validated"

# ----------------------------------------------------------
# 2. Auto-build profile tools if needed (list from PROFILE_REQUIRES)
# ----------------------------------------------------------
if [ "$NETINSTALL_MODE" = true ]; then
    ensure_profile_tools netinstall "$SCRIPT_DIR/tools/output" || exit 1
else
    ensure_profile_tools live "$SCRIPT_DIR/tools/output" || exit 1
fi

# ----------------------------------------------------------
# 3. Populate EXTRA_DIR for hooks
# ----------------------------------------------------------
EXTRA_DIR="$WORKDIR/extra"
mkdir -p "$EXTRA_DIR"

# wifi-wizard (all modes), disk-wizard (netinstall), wifi-config.sh (netinstall fallback)
[ -f "$SCRIPT_DIR/initramfs/wifi-wizard.sh" ] && \
    cp "$SCRIPT_DIR/initramfs/wifi-wizard.sh" "$EXTRA_DIR/"

if [ "$NETINSTALL_MODE" = true ]; then
    [ -f "$SCRIPT_DIR/initramfs/wifi-config.sh" ] && \
        cp "$SCRIPT_DIR/initramfs/wifi-config.sh" "$EXTRA_DIR/"
    [ -f "$SCRIPT_DIR/initramfs/disk-wizard.sh" ] && \
        cp "$SCRIPT_DIR/initramfs/disk-wizard.sh" "$EXTRA_DIR/"

    # Host keys SSH por imagen (fingerprint estable entre boots)
    generate_ssh_hostkeys "$EXTRA_DIR/ssh-hostkeys" || exit 1

    # nhopkg (clone + meson install)
    echo -e "${YELLOW}[INFO]${NC} Cloning nhopkg..."
    rm -rf /tmp/nhopkg 2>/dev/null || true
    git clone https://github.com/cargabsj175/neonatox-nhopkg.git /tmp/nhopkg 2>/dev/null || {
            echo -e "${RED}[ERROR]${NC} nhopkg clone failed" >&2
            exit 1
        }
    echo -e "${YELLOW}[INFO]${NC} Installing nhopkg..."
    (
        cd /tmp/nhopkg
        sed -i 's/^NHOPKG_GETTEXT=.*/NHOPKG_GETTEXT=no/' src/nhopkg.conf.in 2>/dev/null || true
        if [ "$SYSTEM_MUSL" = true ]; then
            meson setup build \
                -D binlocate=plocate \
                -D repo-version=n27 \
                -D repo-arch=x86_64-musl \
                -D libc=musl \
                -D git-branch=musl \
                -D static-busybox=no \
                -D static-zstd=no \
                -D use-busybox=no 2>/dev/null || true
        else
            meson setup build \
                -D static-busybox=no \
                -D static-zstd=no \
                -D use-busybox=no 2>/dev/null || true
        fi
        cd build 2>/dev/null || exit 1
        DESTDIR="$PWD/DESTDIR" ninja install 2>/dev/null || true
        [ -d "$PWD/DESTDIR" ] && { mkdir -p "$EXTRA_DIR/nhopkg-install" && cp -r "$PWD/DESTDIR"/* "$EXTRA_DIR/nhopkg-install/" 2>/dev/null || true; }
    )
    echo -e "${GREEN}[OK]${NC} nhopkg installed"

    # neonatox-bootstrap (clone)
    echo -e "${YELLOW}[INFO]${NC} Cloning neonatox-bootstrap..."
    rm -rf /tmp/neonatox-bootstrap 2>/dev/null || true
    git clone https://github.com/cargabsj175/neonatox-bootstrap.git /tmp/neonatox-bootstrap 2>/dev/null || {
        echo -e "${YELLOW}[WARN]${NC} neonatox-bootstrap clone failed (non-fatal)"
    }
    if [ -d /tmp/neonatox-bootstrap ]; then
        cp -r /tmp/neonatox-bootstrap "$EXTRA_DIR/neonatox-bootstrap" 2>/dev/null || true
        echo -e "${GREEN}[OK]${NC} neonatox-bootstrap copied"
    fi
else
    # live-config.sh + rootfs.sha256
    [ -f "$SCRIPT_DIR/initramfs/live-config.sh" ] && \
        cp "$SCRIPT_DIR/initramfs/live-config.sh" "$EXTRA_DIR/"
    [ -f "$ROOTFS_HASH_FILE" ] && \
        cp "$ROOTFS_HASH_FILE" "$EXTRA_DIR/rootfs.sha256"
fi

# ----------------------------------------------------------
# 4. Call mkinitramfs
# ----------------------------------------------------------
MKINITRAMFS="$(find_mkinitramfs)" || {
    echo -e "${RED}[ERROR]${NC} mkinitramfs not found"
    echo "Expected at $SCRIPT_DIR/mkinitramfs/src/mkinitramfs"
    echo "or installed system-wide (mkinitramfs)"
    exit 1
}

export EXTRA_DIR="$EXTRA_DIR"

PROFILE="live"
[ "$NETINSTALL_MODE" = true ] && PROFILE="netinstall"

echo -e "${YELLOW}[INFO]${NC} Running mkinitramfs --profile $PROFILE..."

MKINITRAMFS_ARGS=(
    --profile "$PROFILE"
    --kernel "$KVER"
    --compress "$COMPRESSION"
    --output "$INITRAMFS_IMG"
    --staging "$INITRAMFS_STAGING"
    --tools-dir "$SCRIPT_DIR/tools/output"
    --neonatox-dir "$SCRIPT_DIR/initramfs"
    --hooks-dir "$SCRIPT_DIR/initramfs/hooks"
)
[ "$COMPRESSION" = xz ] && MKINITRAMFS_ARGS+=(--xz-extreme)
if [ "$DECOMPRESS_MODULES" = true ]; then
    MKINITRAMFS_ARGS+=(--decompress-kernel-modules)
else
    MKINITRAMFS_ARGS+=(--no-decompress-kernel-modules)
fi

"$MKINITRAMFS" "${MKINITRAMFS_ARGS[@]}"

echo -e "${GREEN}[OK]${NC} initramfs ready..."


# ----------------------------------------------------------
# GRUB CONFIG
# ----------------------------------------------------------
CURRENT_SECTION="grub configuration"

echo -e "${YELLOW}[INFO]${NC} Generating GRUB config..."
# Buscar .pf2 ya existente en ubicaciones comunes
unicode_pf2=""
for dir in /usr/share/grub /usr/share/grub/* /usr/share/fonts; do
    if [ -f "$dir/unicode.pf2" ]; then
        unicode_pf2="$dir/unicode.pf2"
        break
    fi
done

if [ -n "$unicode_pf2" ] && cp "$unicode_pf2" "$GRUB_DIR/font.pf2" 2>/dev/null; then
    echo -e "${GREEN}[OK]${NC} Found existing unicode.pf2"
else
    # Si no hay .pf2, buscar .pcf y convertir
    if [ -f "/usr/share/fonts/unifont/unifont.pcf" ]; then
        if command -v grub-mkfont >/dev/null 2>&1; then
            echo -e "${BLUE}[INFO]${NC} Converting unifont.pcf to pf2..."
            if grub-mkfont /usr/share/fonts/unifont/unifont.pcf -o "$GRUB_DIR/font.pf2" 2>/dev/null; then
                echo -e "${GREEN}[OK]${NC} Font converted successfully"
            else
                echo -e "${RED}[ERROR]${NC} Conversion failed"
            fi
        else
            echo -e "${YELLOW}[WARN]${NC} grub-mkfont not installed. Install grub-common"
        fi
    else
        echo -e "${YELLOW}[WARN]${NC} No font found (non-fatal)"
    fi
fi

cat > "$GRUB_DIR/grub.cfg" <<EOF
set default=0
set timeout=15

# Configurar resolución de pantalla
set gfxmode=1024x768,800x600,auto
set gfxpayload=keep

insmod all_video
insmod png
insmod vbe
insmod video_bochs
insmod video_cirrus

# Si se pudo copiar la fuente unicode.pf2 usamos interfaz gráfica
# Si no, se cae a consola VGA para evitar los @@@@@@@ en pantalla
# (la fuente no se genera en musl porque grub-mkfont necesita freetype + unifont.pcf)
if [ -f /boot/grub/font.pf2 ]; then
  insmod gfxterm
  loadfont /boot/grub/font.pf2
  terminal_output gfxterm
  background_image /boot/grub/theme/background.png
fi

if [ "$NETINSTALL_MODE" = true ]; then

menuentry "${ISO_NAME%-live} Net Install" {
    linux /boot/${K_IMG_NAME} quiet netinstall=1 loglevel=3
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} Net Install (Failsafe graphics)" {
    linux /boot/${K_IMG_NAME} quiet netinstall=1 loglevel=3 nomodeset vga=normal
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} Net Install (Debug)" {
    linux /boot/${K_IMG_NAME} netinstall=1 debug=1 loglevel=7
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} Net Install (Initramfs debug)" {
    linux /boot/${K_IMG_NAME} quiet netinstall=1 initrd_debug=1
    initrd /boot/initramfs.img
}

else

menuentry "${ISO_NAME%-live} ${VERSION} live" {
    linux /boot/${K_IMG_NAME} quiet loglevel=3 zram=1
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} ${VERSION} live (Language & Live User Config)" {
    linux /boot/${K_IMG_NAME} quiet neoconfig=1 zram=1
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} ${VERSION} live (Failsafe graphics)" {
    linux /boot/${K_IMG_NAME} quiet nomodeset vga=normal zram=1
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} ${VERSION} live (DEBUG)" {
    linux /boot/${K_IMG_NAME} debug=1 loglevel=7 zram=1
    initrd /boot/initramfs.img
}

menuentry "${ISO_NAME%-live} ${VERSION} live (Initramfs debug)" {
    linux /boot/${K_IMG_NAME} quiet initrd_debug=1 zram=1
    initrd /boot/initramfs.img
}

fi

EOF
echo -e "${GREEN}[OK]${NC} GRUB config ready"

# ----------------------------------------------------------
# EFI STANDALONE
# ----------------------------------------------------------
CURRENT_SECTION="grub efi build"

echo -e "${YELLOW}[INFO]${NC} building UEFI bootloader..."
grub-mkstandalone \
  -O x86_64-efi \
  -d /usr/lib/grub/x86_64-efi \
  -o "$EFI_DIR/BOOTX64.EFI" \
  "boot/grub/grub.cfg=$GRUB_DIR/grub.cfg"

echo -e "${GREEN}[OK]${NC} UEFI bootloader ready"
# ----------------------------------------------------------
# BIOS ENTRY
# ----------------------------------------------------------
CURRENT_SECTION="grub bios build"

echo -e "${YELLOW}[INFO]${NC} Building BIOS bootloader..."
mkdir -p "$GRUB_DIR/i386-pc"

cp -r /usr/lib/grub/i386-pc/* "$GRUB_DIR/i386-pc/" 2>/dev/null

grub-mkimage \
  -O i386-pc \
  -d /usr/lib/grub/i386-pc \
  -p /boot/grub \
  -o "$GRUB_DIR/i386-pc/core.img" \
  biosdisk iso9660 part_msdos normal search search_label configfile

cat \
  /usr/lib/grub/i386-pc/cdboot.img \
  "$GRUB_DIR/i386-pc/core.img" \
    > "$GRUB_DIR/i386-pc/eltorito.img"

echo -e "${GREEN}[OK]${NC} BIOS bootloader ready"
# ----------------------------------------------------------
# FINAL ISO BUILD
# ----------------------------------------------------------
if [ "$WITHOUT_MAKE_ISO" = false ]; then
CURRENT_SECTION="final iso build"

echo -e "${YELLOW}[INFO]${NC} Building final ISO..."

ISO_FILE="$OUTDIR/${ISO_PREFIX}-${VERSION}-${ARCH}.iso"
make_iso "$ISO_FILE"

echo "============================================"
echo -e "${YELLOW}ISO READY${NC}:"
echo -e "${GREEN}$ISO_FILE${NC}"
echo "============================================"

# world rw (recursive): the ISO is built as root
relax_perms "$OUTDIR"
fi
