#!/usr/bin/env bash
# Build (without root, via `mke2fs -d`) and optionally boot a persistent
# Alpine Linux ext4 rootfs image for `balloon`'s `virtio-blk` device.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Defaults match src/main.zig, scripts/demo-linux-balloon.sh, and scripts/setup-net.sh verbatim.
VIRTIO_MMIO_CMDLINE="virtio_mmio.device=4K@0xd0000000:5 virtio_mmio.device=4K@0xd0001000:6 virtio_mmio.device=4K@0xd0002000:7 virtio_mmio.device=4K@0xd0003000:8"
MAX_IMAGE_BYTES=$((256 * 1024 * 1024))

WORKDIR="${WORKDIR:-${REPO_ROOT}/.balloon-demo}"
BALLOON_BIN="${BALLOON_BIN:-${REPO_ROOT}/zig-out/bin/balloon}"
SIZE_MB=256
ALPINE_VERSION="${ALPINE_VERSION:-3.20}"
ALPINE_URL="${ALPINE_URL:-}"
OUT=""
TARBALL=""
KERNEL=""
MEMORY_MIB=256
CPUS=""
TAP=""
API_SOCK="/tmp/balloon.sock"
CMDLINE=""
DISK_RO=0
DO_FETCH=0
DO_BOOT=0
FORCE=0

GUEST_IP="${GUEST_IP:-172.16.0.2}"
GUEST_NETMASK="${GUEST_NETMASK:-255.255.255.252}"
HOST_IP="${HOST_IP:-172.16.0.1}"
DNS_SERVER="${DNS_SERVER:-1.1.1.1}"

STAGE_DIR=""
IMG_TMP=""

cleanup() {
    if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
    if [[ -n "$IMG_TMP" && -f "$IMG_TMP" ]]; then
        rm -f "$IMG_TMP"
    fi
}
trap cleanup EXIT

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Build a persistent Alpine Linux ext4 rootfs image for \`balloon --disk\`
without requiring root (using \`mke2fs -d\` from e2fsprogs), and optionally
boot it directly via \`virtio-blk\` (0xd0001000, IRQ 6).

Options:
  --dir <path>             Working directory for downloads/defaults (default: .balloon-demo)
  --size-mb <MiB>          ext4 image size in MiB (default: ${SIZE_MB})
  --alpine-version <ver>   Alpine x86_64 release branch or version (default: ${ALPINE_VERSION})
  --out <path>             Output ext4 image path (default: <dir>/alpine-rootfs.ext4)
  --tarball <path>         Use an existing Alpine minirootfs tarball
  --fetch                  Download Alpine minirootfs tarball if missing
  --force                  Rebuild --out even if it already exists
  --boot                   Boot --out with \`balloon --kernel ... --disk <out>\`
  --kernel <path>          Uncompressed x86_64 ELF64 vmlinux (default: <dir>/vmlinux)
  --balloon-bin <path>     Path to balloon binary (default: ${BALLOON_BIN})
  --memory <MiB>           Guest RAM size in MiB for --boot (default: ${MEMORY_MIB})
  --cpus <N>               Number of guest vCPUs (1..16) for --boot
  --tap <ifname>           Attach Linux TAP device as virtio-net (0xd0003000, IRQ 8)
  --disk-ro                Attach --disk read-only and boot with \`ro\`
  --api-sock <path>        UNIX control socket path for --boot (default: ${API_SOCK})
  --cmdline <string>       Override kernel command line for --boot
  -h, --help               Show this message

Environment overrides:
  ALPINE_URL               Explicit URL for the Alpine x86_64 minirootfs tarball
  ALPINE_VERSION           Same as --alpine-version
  WORKDIR                  Same as --dir
  BALLOON_BIN              Same as --balloon-bin
  GUEST_IP                 Guest IPv4 written to /etc/network/interfaces (default: ${GUEST_IP})
  GUEST_NETMASK            Guest netmask for /etc/network/interfaces (default: ${GUEST_NETMASK})
  HOST_IP                  Gateway IPv4 for /etc/network/interfaces (default: ${HOST_IP})
  DNS_SERVER               Nameserver written to /etc/resolv.conf (default: ${DNS_SERVER})

Examples:
  # Download Alpine minirootfs and build .balloon-demo/alpine-rootfs.ext4:
  $(basename "$0") --fetch

  # Build (if missing) and boot immediately with an existing vmlinux:
  $(basename "$0") --fetch --boot --memory 256 --cpus 2

  # Reboot an existing persistent rootfs image with host TAP networking:
  $(basename "$0") --boot --tap tap0

  # Boot read-only (refuses writes at the virtio-blk layer):
  $(basename "$0") --boot --disk-ro
EOF
}

die() {
    echo "error: $*" >&2
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

validate_positive_int() {
    local val="$1"
    local label="$2"
    [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val > 0 )) || die "${label} must be a positive integer (got: ${val})"
}

find_mke2fs() {
    local candidate
    if candidate="$(command -v mke2fs 2>/dev/null)"; then
        echo "$candidate"
        return 0
    fi
    for candidate in /sbin/mke2fs /usr/sbin/mke2fs; do
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

require_mke2fs() {
    local mke2fs_bin
    if ! mke2fs_bin="$(find_mke2fs)"; then
        cat >&2 <<'EOF'
error: mke2fs not found (checked PATH, /sbin/mke2fs, and /usr/sbin/mke2fs).
hint:  install e2fsprogs so this script can build ext4 images without root:
         Debian/Ubuntu: sudo apt install e2fsprogs
         Fedora/RHEL:   sudo dnf install e2fsprogs
         Arch Linux:    sudo pacman -S e2fsprogs
         Alpine Linux:  apk add e2fsprogs
EOF
        exit 1
    fi

    local mke2fs_usage
    mke2fs_usage="$("$mke2fs_bin" -h 2>&1 || true)"
    if [[ "$mke2fs_usage" != *"[-d root-directory"* ]]; then
        cat >&2 <<EOF
error: ${mke2fs_bin} does not appear to support \`-d <root-directory>\`.
hint:  upgrade e2fsprogs to 1.43 or newer so ext4 images can be populated without root.
EOF
        exit 1
    fi

    echo "$mke2fs_bin"
}

resolve_alpine_url() {
    if [[ -n "$ALPINE_URL" ]]; then
        echo "$ALPINE_URL"
        return 0
    fi

    local branch filename releases_url
    if [[ "$ALPINE_VERSION" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
        branch="${BASH_REMATCH[1]}"
        echo "https://dl-cdn.alpinelinux.org/alpine/v${branch}/releases/x86_64/alpine-minirootfs-${ALPINE_VERSION}-x86_64.tar.gz"
        return 0
    fi

    if [[ "$ALPINE_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
        branch="$ALPINE_VERSION"
        releases_url="https://dl-cdn.alpinelinux.org/alpine/v${branch}/releases/x86_64/latest-releases.yaml"
        require_cmd curl
        filename="$(
            curl -fsSL "$releases_url" \
                | awk '/file:[[:space:]]*alpine-minirootfs-.*-x86_64\.tar\.gz$/ { print $2; exit }'
        )"
        [[ -n "$filename" ]] || die "could not resolve minirootfs filename from ${releases_url} (set ALPINE_URL explicitly)"
        echo "https://dl-cdn.alpinelinux.org/alpine/v${branch}/releases/x86_64/${filename}"
        return 0
    fi

    die "invalid --alpine-version '${ALPINE_VERSION}' (expected e.g. 3.20 or 3.20.3, or set ALPINE_URL)"
}

fetch_tarball() {
    local dest="$1"
    mkdir -p "$(dirname "$dest")"

    if [[ -s "$dest" ]]; then
        echo "[rootfs] keeping existing tarball: ${dest}"
        return 0
    fi

    require_cmd curl
    local url
    url="$(resolve_alpine_url)"
    echo "[rootfs] downloading Alpine minirootfs from ${url}"
    curl -fL --progress-bar -o "${dest}.tmp" "$url"
    mv "${dest}.tmp" "$dest"
}

write_guest_config() {
    local root="$1"

    mkdir -p \
        "${root}/etc/network" \
        "${root}/proc" \
        "${root}/sys" \
        "${root}/dev/pts" \
        "${root}/dev/shm" \
        "${root}/run" \
        "${root}/tmp" \
        "${root}/root"
    chmod 1777 "${root}/tmp" "${root}/dev/shm"
    chmod 0700 "${root}/root"

    cat > "${root}/etc/fstab" <<'EOF'
# <fs>      <mountpoint>  <type>  <opts>          <dump> <pass>
/dev/vda    /             ext4    rw,relatime     0      1
proc        /proc         proc    defaults        0      0
sysfs       /sys          sysfs   defaults        0      0
devpts      /dev/pts      devpts  gid=5,mode=620  0      0
tmpfs       /dev/shm      tmpfs   nosuid,nodev    0      0
EOF

    printf 'balloon\n' > "${root}/etc/hostname"

    cat > "${root}/etc/hosts" <<'EOF'
127.0.0.1 localhost balloon
::1       localhost balloon
EOF

    printf 'nameserver %s\n' "$DNS_SERVER" > "${root}/etc/resolv.conf"

    cat > "${root}/etc/network/interfaces" <<EOF
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address ${GUEST_IP}
    netmask ${GUEST_NETMASK}
    gateway ${HOST_IP}
EOF

    cat > "${root}/etc/inittab" <<'EOF'
# /etc/inittab — BusyBox init configuration for balloon Alpine microVM
::sysinit:/bin/mount -t devtmpfs devtmpfs /dev
::sysinit:/bin/mkdir -p /dev/pts /dev/shm /run /tmp
::sysinit:/bin/mount -a
::sysinit:/bin/sh -c 'mount -o remount,rw / 2>/dev/null || true'
::sysinit:/bin/hostname -F /etc/hostname
::sysinit:/bin/sh -c 'if [ -d /sys/class/net/eth0 ]; then /sbin/ifup -a; else /sbin/ifup lo; fi'

ttyS0::respawn:/sbin/getty -L -n -l /bin/sh 115200 ttyS0 vt100

::ctrlaltdel:/sbin/reboot
::shutdown:/bin/umount -a -r
::restart:/sbin/init
EOF
}

build_image() {
    local tarball="$1"
    local out="$2"
    local size_mb="$3"

    require_cmd tar
    local mke2fs_bin
    mke2fs_bin="$(require_mke2fs)"

    [[ -f "$tarball" ]] || die "Alpine minirootfs tarball not found: ${tarball} (pass --fetch or --tarball)"

    mkdir -p "$WORKDIR" "$(dirname "$out")"

    STAGE_DIR="$(mktemp -d "${WORKDIR}/alpine-stage.XXXXXX")"
    IMG_TMP="${out}.tmp.$$"

    # Prefer `truncate` for a fast sparse image; fall back to `dd`.
    if command -v truncate >/dev/null 2>&1; then
        truncate -s "${size_mb}M" "$IMG_TMP"
    else
        require_cmd dd
        dd if=/dev/zero of="$IMG_TMP" bs=1M count="$size_mb" status=none
    fi

    if (( EUID != 0 )) && command -v fakeroot >/dev/null 2>&1; then
        echo "[rootfs] extracting minirootfs and building ${size_mb} MiB ext4 image (fakeroot + mke2fs -d)"
        export _BALLOON_TARBALL="$tarball"
        export _BALLOON_STAGE="$STAGE_DIR"
        export _BALLOON_IMG="$IMG_TMP"
        export _BALLOON_SIZE_MB="$size_mb"
        export _BALLOON_MKE2FS="$mke2fs_bin"
        export GUEST_IP GUEST_NETMASK HOST_IP DNS_SERVER
        local config_fn
        config_fn="$(declare -f write_guest_config)"
        fakeroot -- bash -euo pipefail -c "
            ${config_fn}
            tar -xzpf \"\$_BALLOON_TARBALL\" -C \"\$_BALLOON_STAGE\" --exclude=\"./dev/*\" --exclude=\"dev/*\"
            write_guest_config \"\$_BALLOON_STAGE\"
            \"\$_BALLOON_MKE2FS\" -q -F -t ext4 -L alpine -E root_owner=0:0 -d \"\$_BALLOON_STAGE\" \"\$_BALLOON_IMG\" \"\${_BALLOON_SIZE_MB}M\"
        "
    else
        echo "[rootfs] extracting minirootfs and building ${size_mb} MiB ext4 image (mke2fs -d)"
        tar -xzf "$tarball" -C "$STAGE_DIR" --no-same-owner --exclude='./dev/*' --exclude='dev/*'
        write_guest_config "$STAGE_DIR"
        "$mke2fs_bin" -q -F -t ext4 -L alpine -E root_owner=0:0 -d "$STAGE_DIR" "$IMG_TMP" "${size_mb}M"
    fi

    mv "$IMG_TMP" "$out"
    IMG_TMP=""
    rm -rf "$STAGE_DIR"
    STAGE_DIR=""
    echo "[rootfs] created ${out} (${size_mb} MiB ext4)"
}

check_elf64_image() {
    local path="$1"
    local label="$2"
    [[ -f "$path" ]] || die "${label} not found: ${path} (pass --kernel or fetch with ./scripts/demo-linux-balloon.sh --fetch)"
    local size
    size="$(wc -c < "$path")"
    (( size > 0 )) || die "${label} is empty: ${path}"
    if (( size > MAX_IMAGE_BYTES )); then
        die "${label} exceeds balloon MAX_IMAGE_BYTES (256 MiB): ${path} (${size} bytes)"
    fi
    if command -v od >/dev/null 2>&1; then
        local hdr
        hdr="$(od -An -tx1 -N6 "$path" | tr -d ' \n')"
        if [[ "$hdr" != "7f454c460201" ]]; then
            die "${label} must be an uncompressed little-endian ELF64 vmlinux (got header 0x${hdr})."
        fi
    fi
}

boot_image() {
    local out="$1"
    local kernel="$2"

    [[ -x "$BALLOON_BIN" ]] || die "balloon binary not found or not executable: ${BALLOON_BIN} (run \`zig build\` first)"
    check_elf64_image "$kernel" "kernel"
    [[ -f "$out" ]] || die "rootfs image not found: ${out} (run with --fetch first)"
    [[ -e /dev/kvm ]] || die "/dev/kvm not found. Is KVM / nested virtualization enabled?"
    if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
        die "permission denied on /dev/kvm. Run \`sudo usermod -aG kvm \$USER\` (then re-login or \`newgrp kvm\`)."
    fi

    local root_mode="rw"
    if (( DISK_RO )); then
        root_mode="ro"
    fi

    local effective_cmdline="${CMDLINE:-console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ${root_mode} rootwait init=/sbin/init ${VIRTIO_MMIO_CMDLINE}}"

    local -a args=(
        --kernel "$kernel"
        --disk "$out"
        --memory "$MEMORY_MIB"
        --api-sock "$API_SOCK"
        --cmdline "$effective_cmdline"
    )

    if (( DISK_RO )); then
        args+=(--disk-ro)
    fi
    if [[ -n "$TAP" ]]; then
        args+=(--tap "$TAP")
    fi
    if [[ -n "$CPUS" ]]; then
        args+=(--cpus "$CPUS")
    fi

    echo "[rootfs] control socket: ${API_SOCK}"
    echo "[rootfs] launching: ${BALLOON_BIN} ${args[*]}"
    exec "$BALLOON_BIN" "${args[@]}"
}

while (( $# > 0 )); do
    case "$1" in
        --dir)
            [[ $# -ge 2 ]] || die "--dir requires a value"
            WORKDIR="$2"
            shift 2
            ;;
        --size-mb)
            [[ $# -ge 2 ]] || die "--size-mb requires a value"
            SIZE_MB="$2"
            shift 2
            ;;
        --alpine-version)
            [[ $# -ge 2 ]] || die "--alpine-version requires a value"
            ALPINE_VERSION="$2"
            shift 2
            ;;
        --out)
            [[ $# -ge 2 ]] || die "--out requires a value"
            OUT="$2"
            shift 2
            ;;
        --tarball)
            [[ $# -ge 2 ]] || die "--tarball requires a value"
            TARBALL="$2"
            shift 2
            ;;
        --fetch)
            DO_FETCH=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --boot)
            DO_BOOT=1
            shift
            ;;
        --kernel)
            [[ $# -ge 2 ]] || die "--kernel requires a value"
            KERNEL="$2"
            shift 2
            ;;
        --balloon-bin)
            [[ $# -ge 2 ]] || die "--balloon-bin requires a value"
            BALLOON_BIN="$2"
            shift 2
            ;;
        --memory)
            [[ $# -ge 2 ]] || die "--memory requires a value"
            MEMORY_MIB="$2"
            shift 2
            ;;
        --cpus)
            [[ $# -ge 2 ]] || die "--cpus requires a value"
            CPUS="$2"
            shift 2
            ;;
        --tap)
            [[ $# -ge 2 ]] || die "--tap requires a value"
            TAP="$2"
            shift 2
            ;;
        --disk-ro)
            DISK_RO=1
            shift
            ;;
        --api-sock)
            [[ $# -ge 2 ]] || die "--api-sock requires a value"
            API_SOCK="$2"
            shift 2
            ;;
        --cmdline)
            [[ $# -ge 2 ]] || die "--cmdline requires a value"
            CMDLINE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1 (try --help)"
            ;;
    esac
done

validate_positive_int "$SIZE_MB" "--size-mb"
validate_positive_int "$MEMORY_MIB" "--memory"
if [[ -n "$CPUS" ]]; then
    validate_positive_int "$CPUS" "--cpus"
    (( 10#$CPUS <= 16 )) || die "--cpus must be between 1 and 16 (got: ${CPUS})"
fi

OUT="${OUT:-${WORKDIR}/alpine-rootfs.ext4}"
KERNEL="${KERNEL:-${WORKDIR}/vmlinux}"
TARBALL="${TARBALL:-${WORKDIR}/alpine-minirootfs-${ALPINE_VERSION}-x86_64.tar.gz}"

if (( DO_FETCH )); then
    if [[ ! -f "$OUT" || "$FORCE" -eq 1 ]]; then
        fetch_tarball "$TARBALL"
    else
        echo "[rootfs] keeping existing image: ${OUT} (pass --force to rebuild)"
    fi
fi

if [[ ! -f "$OUT" || "$FORCE" -eq 1 ]]; then
    build_image "$TARBALL" "$OUT" "$SIZE_MB"
elif (( ! DO_BOOT )); then
    echo "[rootfs] keeping existing image: ${OUT} (pass --force to rebuild)"
fi

if (( DO_BOOT )); then
    boot_image "$OUT" "$KERNEL"
fi
